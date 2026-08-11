//! Intrusive doubly-linked handler lists, ordered by priority. Nodes live in
//! handler memory; insert and remove never allocate. Removal repairs every
//! iterator currently walking the list, which is what makes disconnecting a
//! handler (any handler, including the next one) from inside a dispatch safe.

const std = @import("std");

/// One subscription of one handler to one event. The thunk pointer is type
/// erased; the bus casts it back to the exact per-event signature at dispatch,
/// which is safe because a node is only ever linked into that event's list.
pub const Node = struct {
    prev: ?*Node = null,
    next: ?*Node = null,
    /// Higher priority runs first; ties keep connection order.
    priority: i32 = 0,
    ctx: *anyopaque = undefined,
    /// Actually `*const fn (*anyopaque, Args) Return` for the owning event.
    call: *const anyopaque = undefined,
};

/// A live walk over a list. Stack-allocated by dispatch and registered on the
/// list so `remove` can redirect it past nodes that vanish mid-walk.
pub const Iterator = struct {
    next: ?*Node,
    prev_iter: ?*Iterator,
};

pub const List = struct {
    head: ?*Node = null,
    tail: ?*Node = null,
    /// Stack of live iterations; more than one entry means recursive dispatch.
    active: ?*Iterator = null,

    pub fn isEmpty(l: *const List) bool {
        return l.head == null;
    }

    /// Inserts before the first node with lower priority, so equal priorities
    /// keep connection order. O(n); handler lists are expected to be short.
    pub fn insertByPriority(l: *List, n: *Node) void {
        var cursor = l.head;
        while (cursor) |c| : (cursor = c.next) {
            if (c.priority < n.priority) {
                n.prev = c.prev;
                n.next = c;
                if (c.prev) |p| p.next = n else l.head = n;
                c.prev = n;
                return;
            }
        }
        n.prev = l.tail;
        n.next = null;
        if (l.tail) |t| t.next = n else l.head = n;
        l.tail = n;
    }

    /// Unlinks `n`, first redirecting every live iterator that was about to
    /// visit it. The node may be reused (reconnected) immediately after.
    pub fn remove(l: *List, n: *Node) void {
        var iter = l.active;
        while (iter) |it| : (iter = it.prev_iter) {
            if (it.next == n) it.next = n.next;
        }
        if (n.prev) |p| p.next = n.next else l.head = n.next;
        if (n.next) |x| x.prev = n.prev else l.tail = n.prev;
        n.prev = null;
        n.next = null;
    }

    /// Begins a dispatch-safe walk. The caller owns `it` (stack memory), must
    /// cache `it.next` before running user code, and must call `endIter`
    /// (normally via `defer`) when done.
    pub fn beginIter(l: *List, it: *Iterator) void {
        it.* = .{ .next = l.head, .prev_iter = l.active };
        l.active = it;
    }

    pub fn endIter(l: *List, it: *Iterator) void {
        l.active = it.prev_iter;
    }
};
