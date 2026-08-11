const std = @import("std");
const t = std.testing;
const ZEBus = @import("ZEBus");

const CombatEvents = struct {
    pub const onDamage = fn (amount: f32) void;
    pub const onHeal = fn (amount: f32) void;
    pub const getHealth = fn () f32;
};
const CombatBus = ZEBus.Bus(CombatEvents, .{});

const Enemy = struct {
    hp: f32 = 100,
    handler: CombatBus.Handler(Enemy) = undefined,

    pub fn onDamage(self: *Enemy, amount: f32) void {
        self.hp -= amount;
    }
    pub fn onHeal(self: *Enemy, amount: f32) void {
        self.hp += amount;
    }
    pub fn getHealth(self: *Enemy) f32 {
        return self.hp;
    }
};

/// Implements onDamage only — the bus must never try to deliver the rest.
const DamageSiren = struct {
    triggered: u32 = 0,
    handler: CombatBus.Handler(DamageSiren) = undefined,

    pub fn onDamage(self: *DamageSiren, amount: f32) void {
        _ = amount;
        self.triggered += 1;
    }
};

const CallLog = struct {
    entries: [16]u8 = undefined,
    len: usize = 0,

    fn push(log: *CallLog, tag: u8) void {
        log.entries[log.len] = tag;
        log.len += 1;
    }
    fn slice(log: *const CallLog) []const u8 {
        return log.entries[0..log.len];
    }
};

const Recorder = struct {
    tag: u8,
    log: *CallLog,
    handler: CombatBus.Handler(Recorder) = undefined,

    pub fn onDamage(self: *Recorder, amount: f32) void {
        _ = amount;
        self.log.push(self.tag);
    }
};

/// Disconnects a victim handler (possibly its own) while an event is in flight.
const Saboteur = struct {
    bus: *CombatBus,
    victim: *CombatBus.Handler(Recorder),
    log: *CallLog,
    handler: CombatBus.Handler(Saboteur) = undefined,

    pub fn onDamage(self: *Saboteur, amount: f32) void {
        _ = amount;
        self.log.push('S');
        self.bus.disconnect(self.victim);
    }
};

/// Disconnects itself while running.
const OneShot = struct {
    fired: u32 = 0,
    bus: *CombatBus,
    handler: CombatBus.Handler(OneShot) = undefined,

    pub fn onDamage(self: *OneShot, amount: f32) void {
        _ = amount;
        self.fired += 1;
        self.bus.disconnect(&self.handler);
    }
};

/// Re-enters the bus mid-dispatch: converts damage into a heal broadcast.
const Vampire = struct {
    bus: *CombatBus,
    handler: CombatBus.Handler(Vampire) = undefined,

    pub fn onDamage(self: *Vampire, amount: f32) void {
        self.bus.broadcast(.onHeal, .{amount / 2});
    }
};

test "a handler receives a broadcast after connecting" {
    var bus = CombatBus.init();
    defer bus.deinit();
    var enemy: Enemy = .{};
    enemy.handler = .init(&enemy);

    bus.broadcast(.onDamage, .{25.0});
    try t.expectEqual(100, enemy.hp);

    bus.connect(&enemy.handler, .{});
    try t.expect(bus.isConnected(&enemy.handler));
    bus.broadcast(.onDamage, .{25.0});
    try t.expectEqual(75, enemy.hp);
}

test "a handler stops receiving events after disconnecting" {
    var bus = CombatBus.init();
    defer bus.deinit();
    var enemy: Enemy = .{};
    enemy.handler = .init(&enemy);

    bus.connect(&enemy.handler, .{});
    bus.broadcast(.onDamage, .{10.0});
    bus.disconnect(&enemy.handler);
    bus.broadcast(.onDamage, .{10.0});
    try t.expectEqual(90, enemy.hp);
    try t.expect(!bus.isConnected(&enemy.handler));
}

test "a handler type may implement only a subset of the bus events" {
    var bus = CombatBus.init();
    defer bus.deinit();
    var siren: DamageSiren = .{};
    siren.handler = .init(&siren);

    bus.connect(&siren.handler, .{});
    bus.broadcast(.onDamage, .{5.0});
    bus.broadcast(.onHeal, .{5.0});
    bus.broadcast(.onDamage, .{5.0});
    try t.expectEqual(2, siren.triggered);
    try t.expectEqual(null, bus.broadcastFirst(.getHealth, .{}));
}

test "handlers run in priority order with ties in connection order" {
    var bus = CombatBus.init();
    defer bus.deinit();
    var log: CallLog = .{};
    var a: Recorder = .{ .tag = 'a', .log = &log };
    var b: Recorder = .{ .tag = 'b', .log = &log };
    var c: Recorder = .{ .tag = 'c', .log = &log };
    var d: Recorder = .{ .tag = 'd', .log = &log };
    a.handler = .init(&a);
    b.handler = .init(&b);
    c.handler = .init(&c);
    d.handler = .init(&d);

    bus.connect(&a.handler, .{ .priority = 0 });
    bus.connect(&b.handler, .{ .priority = 10 });
    bus.connect(&c.handler, .{ .priority = 0 });
    bus.connect(&d.handler, .{ .priority = -5 });

    bus.broadcast(.onDamage, .{1.0});
    try t.expectEqualStrings("bacd", log.slice());
}

test "a handler can disconnect itself during dispatch" {
    var bus = CombatBus.init();
    defer bus.deinit();
    var shot: OneShot = .{ .bus = &bus };
    shot.handler = .init(&shot);

    bus.connect(&shot.handler, .{});
    bus.broadcast(.onDamage, .{1.0});
    bus.broadcast(.onDamage, .{1.0});
    try t.expectEqual(1, shot.fired);
    try t.expect(!bus.isConnected(&shot.handler));
}

test "a handler can disconnect the next handler during dispatch" {
    var bus = CombatBus.init();
    defer bus.deinit();
    var log: CallLog = .{};
    var victim: Recorder = .{ .tag = 'v', .log = &log };
    victim.handler = .init(&victim);
    var sab: Saboteur = .{ .bus = &bus, .victim = &victim.handler, .log = &log };
    sab.handler = .init(&sab);

    // Saboteur runs first and removes the victim before it is reached.
    bus.connect(&sab.handler, .{ .priority = 1 });
    bus.connect(&victim.handler, .{ .priority = 0 });

    bus.broadcast(.onDamage, .{1.0});
    try t.expectEqualStrings("S", log.slice());
}

test "a handler can dispatch on the same bus from within a handler" {
    var bus = CombatBus.init();
    defer bus.deinit();
    var enemy: Enemy = .{};
    enemy.handler = .init(&enemy);
    var vamp: Vampire = .{ .bus = &bus };
    vamp.handler = .init(&vamp);

    bus.connect(&enemy.handler, .{});
    bus.connect(&vamp.handler, .{});

    // Enemy takes 20 damage, Vampire re-broadcasts a 10-point heal.
    bus.broadcast(.onDamage, .{20.0});
    try t.expectEqual(90, enemy.hp);
}

test "broadcastFirst returns the first handler's result by priority" {
    var bus = CombatBus.init();
    defer bus.deinit();
    var weak: Enemy = .{ .hp = 10 };
    var strong: Enemy = .{ .hp = 200 };
    weak.handler = .init(&weak);
    strong.handler = .init(&strong);

    try t.expectEqual(null, bus.broadcastFirst(.getHealth, .{}));

    bus.connect(&weak.handler, .{ .priority = 0 });
    bus.connect(&strong.handler, .{ .priority = 5 });
    try t.expectEqual(200, bus.broadcastFirst(.getHealth, .{}));
}

test "broadcastReduce folds results from every connected handler" {
    var bus = CombatBus.init();
    defer bus.deinit();
    var a: Enemy = .{ .hp = 10 };
    var b: Enemy = .{ .hp = 30 };
    var c: Enemy = .{ .hp = 2 };
    a.handler = .init(&a);
    b.handler = .init(&b);
    c.handler = .init(&c);

    bus.connect(&a.handler, .{});
    bus.connect(&b.handler, .{});
    bus.connect(&c.handler, .{});

    try t.expectEqual(42, bus.broadcastReduce(.getHealth, .{}, 0, ZEBus.add(f32)));

    const max = struct {
        fn f(acc: f32, item: f32) f32 {
            return @max(acc, item);
        }
    }.f;
    try t.expectEqual(30, bus.broadcastReduce(.getHealth, .{}, 0, max));
}

test "disconnecting a handler twice is a harmless no-op" {
    var bus = CombatBus.init();
    defer bus.deinit();
    var enemy: Enemy = .{};
    enemy.handler = .init(&enemy);

    bus.connect(&enemy.handler, .{});
    bus.disconnect(&enemy.handler);
    bus.disconnect(&enemy.handler);
    bus.broadcast(.onDamage, .{10.0});
    try t.expectEqual(100, enemy.hp);
}

test "a single address unqueued bus needs no allocator" {
    comptime t.expect(@TypeOf(CombatBus.init) == fn () CombatBus) catch unreachable;
    var bus = CombatBus.init();
    defer bus.deinit();
    var enemy: Enemy = .{};
    enemy.handler = .init(&enemy);
    bus.connect(&enemy.handler, .{});
    bus.broadcast(.onDamage, .{1.0});
    try t.expectEqual(99, enemy.hp);
}
