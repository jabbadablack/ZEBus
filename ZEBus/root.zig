//! ZEBus — an event bus in the spirit of O3DE's EBus, with no RTTI and no
//! vtables. An interface is a comptime struct of function types; `Bus`
//! generates one intrusive subscriber list per event, so dispatching an event
//! walks exactly the handlers that implement it, one indirect call each.
//!
//! ```zig
//! const ZEBus = @import("ZEBus");
//!
//! const CombatEvents = struct {
//!     pub const onDamage  = fn (amount: f32) void;
//!     pub const getHealth = fn () f32;
//! };
//! const CombatBus = ZEBus.Bus(CombatEvents, .{});
//!
//! const Enemy = struct {
//!     hp: f32 = 100,
//!     handler: CombatBus.Handler(Enemy) = undefined,
//!     pub fn onDamage(self: *Enemy, amount: f32) void { self.hp -= amount; }
//!     pub fn getHealth(self: *Enemy) f32 { return self.hp; }
//! };
//!
//! var bus = CombatBus.init();
//! var enemy: Enemy = .{};
//! enemy.handler = .init(&enemy);
//! bus.connect(&enemy.handler, .{});
//! bus.broadcast(.onDamage, .{25.0});
//! const total = bus.broadcastReduce(.getHealth, .{}, 0, ZEBus.add(f32));
//! ```
//!
//! A handler implements the events it cares about (matched by method name,
//! `self: *T` first parameter); unimplemented events are simply never
//! delivered to it. Connect and disconnect never allocate — the subscription
//! nodes live inside the `Handler` value, which the caller owns and must keep
//! alive (and in place) while connected.
//!
//! Re-entrancy: from inside a handler it is legal to dispatch on the same
//! bus, to disconnect any handler (including the one running and the one
//! scheduled next), and to connect new handlers. A handler connected during a
//! dispatch is only guaranteed to receive subsequent events. With
//! `.lock = .mutex` the bus lock is recursive and held while handlers run:
//! bus operations are thread-safe, but a handler must not block waiting on
//! another thread that needs this bus, and handler-owned state is only
//! protected to the extent that all access to it happens through this bus.
//!
//! Source-drop friendly: copy the `ZEBus/` folder into a project and
//! `@import("ZEBus/root.zig")`.

const std = @import("std");
const list = @import("list.zig");
const interface = @import("interface.zig");
const queue = @import("queue.zig");

pub const LockPolicy = enum {
    /// No synchronization compiles in; the bus must be externally synchronized
    /// if shared across threads.
    none,
    /// A recursive lock guards every bus operation (recursive so handlers may
    /// use the bus mid-dispatch without deadlocking).
    mutex,
};

pub const AddressPolicy = union(enum) {
    /// One address; every connected handler sees every event.
    single,
    /// Multiple addresses keyed by this Id type (must be auto-hashable: ints,
    /// enums, packed structs). `event(id, ...)` targets one address,
    /// `broadcast(...)` reaches all of them.
    by_id: type,
};

pub const Config = struct {
    address: AddressPolicy = .single,
    lock: LockPolicy = .none,
    /// Enables queueBroadcast/queueEvent/executeQueuedEvents.
    queued: bool = false,
};

/// A ready-made reducer for `broadcastReduce`: sums results.
pub fn add(comptime T: type) fn (T, T) T {
    return struct {
        fn f(acc: T, item: T) T {
            return acc + item;
        }
    }.f;
}

pub fn Bus(comptime Events: type, comptime config: Config) type {
    interface.validate(Events);
    return struct {
        const Self = @This();

        const is_by_id = config.address == .by_id;
        const needs_allocator = is_by_id or config.queued;
        const event_count = @typeInfo(Event).@"enum".fields.len;

        /// One tag per event of the interface, used to select the event in
        /// every dispatch call: `bus.broadcast(.onDamage, .{25.0})`.
        pub const Event = std.meta.DeclEnum(Events);
        pub const Id = switch (config.address) {
            .single => void,
            .by_id => |T| T,
        };

        pub fn EventFn(comptime ev: Event) type {
            return @field(Events, @tagName(ev));
        }
        /// The argument tuple of an event, e.g. `.{25.0}`.
        pub fn Args(comptime ev: Event) type {
            return std.meta.ArgsTuple(EventFn(ev));
        }
        pub fn Return(comptime ev: Event) type {
            return @typeInfo(EventFn(ev)).@"fn".return_type.?;
        }

        pub const ConnectOptions = struct {
            /// Higher priority runs first; ties run in connection order.
            priority: i32 = 0,
        };

        const Lock = switch (config.lock) {
            .none => struct {
                fn acquire(_: *@This()) void {}
                fn release(_: *@This()) void {}
            },
            .mutex => struct {
                // Recursive spin lock (std.Thread.Mutex is gone in 0.16 and
                // std.Io.Mutex would drag an Io instance into the API). The
                // owner id is only ever our own id while we hold the lock, so
                // the unsynchronized-looking depth field is owner-private.
                inner: std.atomic.Mutex = .unlocked,
                owner: std.Thread.Id = 0,
                depth: u32 = 0,

                fn acquire(l: *@This()) void {
                    const me = std.Thread.getCurrentId();
                    if (@atomicLoad(std.Thread.Id, &l.owner, .acquire) == me) {
                        l.depth += 1;
                        return;
                    }
                    while (!l.inner.tryLock()) std.atomic.spinLoopHint();
                    @atomicStore(std.Thread.Id, &l.owner, me, .release);
                    l.depth = 1;
                }

                fn release(l: *@This()) void {
                    l.depth -= 1;
                    if (l.depth == 0) {
                        @atomicStore(std.Thread.Id, &l.owner, 0, .release);
                        l.inner.unlock();
                    }
                }
            },
        };

        /// One bus address: created when the first handler connects to its id,
        /// reclaimed when the last one disconnects (deferred while a dispatch
        /// is touching it). Heap-allocated so pointers survive map rehashes.
        const Address = struct {
            id: Id,
            prev: ?*Address = null,
            next: ?*Address = null,
            lists: [event_count]list.List = @splat(.{}),
            /// Live dispatches currently touching this address.
            busy: u32 = 0,
        };
        const AddrIterator = struct {
            next: ?*Address,
            prev_iter: ?*AddrIterator,
        };

        const Payload = queue.PayloadUnion(Event, Events);
        const QueueEntry = struct {
            /// null targets every address (a queued broadcast).
            target: if (is_by_id) ?Id else void,
            payload: Payload,
        };
        const QueueState = struct {
            pending: std.ArrayList(QueueEntry) = .empty,
            executing: std.ArrayList(QueueEntry) = .empty,
            running: bool = false,
        };

        lists: [if (is_by_id) 0 else event_count]list.List = @splat(.{}),
        map: if (is_by_id) std.AutoHashMapUnmanaged(Id, *Address) else void = if (is_by_id) .empty else {},
        addr_head: if (is_by_id) ?*Address else void = if (is_by_id) null else {},
        addr_tail: if (is_by_id) ?*Address else void = if (is_by_id) null else {},
        addr_active: if (is_by_id) ?*AddrIterator else void = if (is_by_id) null else {},
        gpa: if (needs_allocator) std.mem.Allocator else void = undefined,
        q: if (config.queued) QueueState else void = if (config.queued) .{} else {},
        lock: Lock = .{},

        /// `init()` for a plain bus; `init(gpa)` when the config needs storage
        /// (`.by_id` address table, `.queued` event queue).
        pub const init = if (needs_allocator) initAlloc else initBare;

        fn initBare() Self {
            return .{};
        }

        fn initAlloc(gpa: std.mem.Allocator) Self {
            return .{ .gpa = gpa };
        }

        /// Frees bus-owned storage. Connected handlers are not notified; their
        /// Handler values simply become stale and must not be disconnected
        /// against a dead bus.
        pub fn deinit(self: *Self) void {
            if (config.queued) {
                self.q.pending.deinit(self.gpa);
                self.q.executing.deinit(self.gpa);
            }
            if (is_by_id) {
                var a = self.addr_head;
                while (a) |addr| {
                    a = addr.next;
                    self.gpa.destroy(addr);
                }
                self.map.deinit(self.gpa);
            }
            self.* = undefined;
        }

        /// The intrusive glue between a context value `*T` and this bus. The
        /// value owns one subscription node per implemented event; keep it
        /// alive and in place while connected (a handler that stores it as a
        /// field must not be moved/copied after connecting).
        pub fn Handler(comptime T: type) type {
            const impl = interface.implementedEvents(Events, Event, T);
            return struct {
                /// Marker so connect() can reject handlers of another bus.
                pub const zebus_bus = Self;
                const implemented = impl;

                ctx: *T,
                id: if (is_by_id) Id else void = undefined,
                connected: bool = false,
                nodes: [impl.len]list.Node = undefined,

                pub fn init(ctx: *T) @This() {
                    var h: @This() = .{ .ctx = ctx };
                    inline for (impl, 0..) |ev, i| {
                        h.nodes[i] = .{
                            .ctx = @ptrCast(ctx),
                            .call = interface.thunk(T, @tagName(ev), EventFn(ev)),
                        };
                    }
                    return h;
                }
            };
        }

        fn HandlerType(comptime P: type) type {
            const pi = @typeInfo(P);
            if (pi != .pointer or pi.pointer.size != .one or pi.pointer.is_const)
                @compileError("ZEBus: expected a mutable pointer to a Handler of this bus, got " ++ @typeName(P));
            const H = pi.pointer.child;
            if (@typeInfo(H) != .@"struct" or !@hasDecl(H, "zebus_bus") or H.zebus_bus != Self)
                @compileError("ZEBus: " ++ @typeName(H) ++ " is not a Handler of this bus");
            return H;
        }

        /// `connect(&handler, .{})` on a single-address bus;
        /// `try connect(&handler, id, .{})` on a `.by_id` bus (creating an
        /// address can allocate). Connecting a connected handler moves it
        /// (disconnects first). Mid-dispatch connects are legal; delivery of
        /// the in-flight event to the newcomer is not guaranteed.
        pub const connect = if (is_by_id) connectById else connectSingle;

        fn connectSingle(self: *Self, handler: anytype, opts: ConnectOptions) void {
            const H = HandlerType(@TypeOf(handler));
            self.lock.acquire();
            defer self.lock.release();
            if (handler.connected) self.disconnectInner(handler);
            inline for (H.implemented, 0..) |ev, i| {
                handler.nodes[i].priority = opts.priority;
                self.lists[@intFromEnum(ev)].insertByPriority(&handler.nodes[i]);
            }
            handler.connected = true;
        }

        fn connectById(self: *Self, handler: anytype, id: Id, opts: ConnectOptions) std.mem.Allocator.Error!void {
            const H = HandlerType(@TypeOf(handler));
            self.lock.acquire();
            defer self.lock.release();
            if (handler.connected) self.disconnectInner(handler);
            const gop = try self.map.getOrPut(self.gpa, id);
            if (!gop.found_existing) {
                const addr = self.gpa.create(Address) catch |err| {
                    _ = self.map.remove(id);
                    return err;
                };
                addr.* = .{ .id = id, .prev = self.addr_tail };
                if (self.addr_tail) |t| t.next = addr else self.addr_head = addr;
                self.addr_tail = addr;
                gop.value_ptr.* = addr;
            }
            const addr = gop.value_ptr.*;
            handler.id = id;
            inline for (H.implemented, 0..) |ev, i| {
                handler.nodes[i].priority = opts.priority;
                addr.lists[@intFromEnum(ev)].insertByPriority(&handler.nodes[i]);
            }
            handler.connected = true;
        }

        /// Legal at any time, including from inside a handler during a
        /// dispatch (even on the handler currently running, or the one
        /// scheduled next). Disconnecting a disconnected handler is a no-op.
        pub fn disconnect(self: *Self, handler: anytype) void {
            _ = HandlerType(@TypeOf(handler));
            self.lock.acquire();
            defer self.lock.release();
            self.disconnectInner(handler);
        }

        fn disconnectInner(self: *Self, handler: anytype) void {
            const H = HandlerType(@TypeOf(handler));
            if (!handler.connected) return;
            if (is_by_id) {
                const addr = self.map.get(handler.id).?;
                inline for (H.implemented, 0..) |ev, i| {
                    addr.lists[@intFromEnum(ev)].remove(&handler.nodes[i]);
                }
                handler.connected = false;
                self.maybeReclaim(addr);
            } else {
                inline for (H.implemented, 0..) |ev, i| {
                    self.lists[@intFromEnum(ev)].remove(&handler.nodes[i]);
                }
                handler.connected = false;
            }
        }

        pub fn isConnected(self: *const Self, handler: anytype) bool {
            _ = HandlerType(@TypeOf(handler));
            _ = self;
            return handler.connected;
        }

        fn maybeReclaim(self: *Self, addr: *Address) void {
            if (addr.busy != 0) return;
            inline for (0..event_count) |i| {
                if (!addr.lists[i].isEmpty()) return;
            }
            var it = self.addr_active;
            while (it) |ai| : (it = ai.prev_iter) {
                if (ai.next == addr) ai.next = addr.next;
            }
            if (addr.prev) |p| p.next = addr.next else self.addr_head = addr.next;
            if (addr.next) |x| x.prev = addr.prev else self.addr_tail = addr.prev;
            _ = self.map.remove(addr.id);
            self.gpa.destroy(addr);
        }

        fn CallFn(comptime ev: Event) type {
            return *const fn (*anyopaque, Args(ev)) Return(ev);
        }

        fn dispatchList(l: *list.List, comptime ev: Event, args: Args(ev)) void {
            var it: list.Iterator = undefined;
            l.beginIter(&it);
            defer l.endIter(&it);
            while (it.next) |node| {
                it.next = node.next;
                const f: CallFn(ev) = @ptrCast(@alignCast(node.call));
                _ = f(node.ctx, args);
            }
        }

        fn reduceList(
            l: *list.List,
            comptime ev: Event,
            args: Args(ev),
            acc: *Return(ev),
            comptime reducer: fn (Return(ev), Return(ev)) Return(ev),
        ) void {
            var it: list.Iterator = undefined;
            l.beginIter(&it);
            defer l.endIter(&it);
            while (it.next) |node| {
                it.next = node.next;
                const f: CallFn(ev) = @ptrCast(@alignCast(node.call));
                acc.* = reducer(acc.*, f(node.ctx, args));
            }
        }

        fn firstInList(l: *list.List, comptime ev: Event, args: Args(ev)) ?Return(ev) {
            var it: list.Iterator = undefined;
            l.beginIter(&it);
            defer l.endIter(&it);
            if (it.next) |node| {
                it.next = node.next;
                const f: CallFn(ev) = @ptrCast(@alignCast(node.call));
                return f(node.ctx, args);
            }
            return null;
        }

        /// Calls every subscriber of `ev` (on every address, for `.by_id`),
        /// in priority order. Results are discarded — use broadcastReduce or
        /// broadcastFirst to collect them.
        pub fn broadcast(self: *Self, comptime ev: Event, args: Args(ev)) void {
            self.lock.acquire();
            defer self.lock.release();
            self.broadcastInner(ev, args);
        }

        fn broadcastInner(self: *Self, comptime ev: Event, args: Args(ev)) void {
            if (is_by_id) {
                var it = AddrIterator{ .next = self.addr_head, .prev_iter = self.addr_active };
                self.addr_active = &it;
                defer self.addr_active = it.prev_iter;
                while (it.next) |addr| {
                    it.next = addr.next;
                    addr.busy += 1;
                    dispatchList(&addr.lists[@intFromEnum(ev)], ev, args);
                    addr.busy -= 1;
                    self.maybeReclaim(addr);
                }
            } else {
                dispatchList(&self.lists[@intFromEnum(ev)], ev, args);
            }
        }

        /// The highest-priority subscriber's result, or null when nobody is
        /// listening. For `.by_id`, addresses are visited in creation order
        /// and the first address with a subscriber for `ev` answers.
        pub fn broadcastFirst(self: *Self, comptime ev: Event, args: Args(ev)) ?Return(ev) {
            self.lock.acquire();
            defer self.lock.release();
            if (is_by_id) {
                var it = AddrIterator{ .next = self.addr_head, .prev_iter = self.addr_active };
                self.addr_active = &it;
                defer self.addr_active = it.prev_iter;
                while (it.next) |addr| {
                    it.next = addr.next;
                    addr.busy += 1;
                    const r = firstInList(&addr.lists[@intFromEnum(ev)], ev, args);
                    addr.busy -= 1;
                    self.maybeReclaim(addr);
                    if (r != null) return r;
                }
                return null;
            } else {
                return firstInList(&self.lists[@intFromEnum(ev)], ev, args);
            }
        }

        /// Folds every subscriber's result into `seed` with `reducer`, in
        /// dispatch order (see `add` for a ready-made sum).
        pub fn broadcastReduce(
            self: *Self,
            comptime ev: Event,
            args: Args(ev),
            seed: Return(ev),
            comptime reducer: fn (Return(ev), Return(ev)) Return(ev),
        ) Return(ev) {
            self.lock.acquire();
            defer self.lock.release();
            var acc = seed;
            if (is_by_id) {
                var it = AddrIterator{ .next = self.addr_head, .prev_iter = self.addr_active };
                self.addr_active = &it;
                defer self.addr_active = it.prev_iter;
                while (it.next) |addr| {
                    it.next = addr.next;
                    addr.busy += 1;
                    reduceList(&addr.lists[@intFromEnum(ev)], ev, args, &acc, reducer);
                    addr.busy -= 1;
                    self.maybeReclaim(addr);
                }
            } else {
                reduceList(&self.lists[@intFromEnum(ev)], ev, args, &acc, reducer);
            }
            return acc;
        }

        /// Targeted dispatch: subscribers connected to `id` only. A `.by_id`
        /// bus only — on a single-address bus, use broadcast().
        pub const event = if (is_by_id)
            eventImpl
        else
            @compileError("ZEBus: event() requires .address = .{ .by_id = ... }; use broadcast() on a single-address bus");
        pub const eventFirst = if (is_by_id)
            eventFirstImpl
        else
            @compileError("ZEBus: eventFirst() requires .address = .{ .by_id = ... }; use broadcastFirst() on a single-address bus");
        pub const eventReduce = if (is_by_id)
            eventReduceImpl
        else
            @compileError("ZEBus: eventReduce() requires .address = .{ .by_id = ... }; use broadcastReduce() on a single-address bus");

        fn eventImpl(self: *Self, id: Id, comptime ev: Event, args: Args(ev)) void {
            self.lock.acquire();
            defer self.lock.release();
            self.eventInner(id, ev, args);
        }

        fn eventInner(self: *Self, id: Id, comptime ev: Event, args: Args(ev)) void {
            const addr = self.map.get(id) orelse return;
            addr.busy += 1;
            dispatchList(&addr.lists[@intFromEnum(ev)], ev, args);
            addr.busy -= 1;
            self.maybeReclaim(addr);
        }

        fn eventFirstImpl(self: *Self, id: Id, comptime ev: Event, args: Args(ev)) ?Return(ev) {
            self.lock.acquire();
            defer self.lock.release();
            const addr = self.map.get(id) orelse return null;
            addr.busy += 1;
            const r = firstInList(&addr.lists[@intFromEnum(ev)], ev, args);
            addr.busy -= 1;
            self.maybeReclaim(addr);
            return r;
        }

        fn eventReduceImpl(
            self: *Self,
            id: Id,
            comptime ev: Event,
            args: Args(ev),
            seed: Return(ev),
            comptime reducer: fn (Return(ev), Return(ev)) Return(ev),
        ) Return(ev) {
            self.lock.acquire();
            defer self.lock.release();
            var acc = seed;
            const addr = self.map.get(id) orelse return acc;
            addr.busy += 1;
            reduceList(&addr.lists[@intFromEnum(ev)], ev, args, &acc, reducer);
            addr.busy -= 1;
            self.maybeReclaim(addr);
            return acc;
        }

        /// Stores the event for the next executeQueuedEvents() call. Args are
        /// stored by value: pointer or slice arguments must stay valid until
        /// the queue is executed. Results of queued events are discarded.
        pub const queueBroadcast = if (config.queued)
            queueBroadcastImpl
        else
            @compileError("ZEBus: queueBroadcast() requires .queued = true in the bus config");
        pub const queueEvent = if (config.queued and is_by_id)
            queueEventImpl
        else
            @compileError("ZEBus: queueEvent() requires .queued = true and .address = .{ .by_id = ... } in the bus config");
        /// Dispatches everything queued so far. Events queued while executing
        /// (by handlers) run on the *next* call, and a nested call from inside
        /// a handler is a no-op — one drain at a time, no unbounded loops.
        pub const executeQueuedEvents = if (config.queued)
            executeImpl
        else
            @compileError("ZEBus: executeQueuedEvents() requires .queued = true in the bus config");

        fn queueBroadcastImpl(self: *Self, comptime ev: Event, args: Args(ev)) std.mem.Allocator.Error!void {
            self.lock.acquire();
            defer self.lock.release();
            try self.q.pending.append(self.gpa, .{
                .target = if (is_by_id) null else {},
                .payload = @unionInit(Payload, @tagName(ev), args),
            });
        }

        fn queueEventImpl(self: *Self, id: Id, comptime ev: Event, args: Args(ev)) std.mem.Allocator.Error!void {
            self.lock.acquire();
            defer self.lock.release();
            try self.q.pending.append(self.gpa, .{
                .target = id,
                .payload = @unionInit(Payload, @tagName(ev), args),
            });
        }

        fn executeImpl(self: *Self) void {
            self.lock.acquire();
            defer self.lock.release();
            if (self.q.running) return;
            self.q.running = true;
            defer self.q.running = false;
            std.mem.swap(std.ArrayList(QueueEntry), &self.q.pending, &self.q.executing);
            for (self.q.executing.items) |entry| {
                switch (entry.payload) {
                    inline else => |args, tag| {
                        if (is_by_id) {
                            if (entry.target) |id|
                                self.eventInner(id, tag, args)
                            else
                                self.broadcastInner(tag, args);
                        } else {
                            self.broadcastInner(tag, args);
                        }
                    },
                }
            }
            self.q.executing.clearRetainingCapacity();
        }
    };
}
