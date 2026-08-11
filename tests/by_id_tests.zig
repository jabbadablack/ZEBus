const std = @import("std");
const t = std.testing;
const ZEBus = @import("ZEBus");

const EntityEvents = struct {
    pub const onDamage = fn (amount: f32) void;
    pub const getHealth = fn () f32;
};
const EntityBus = ZEBus.Bus(EntityEvents, .{ .address = .{ .by_id = u32 } });

const Enemy = struct {
    hp: f32 = 100,
    handler: EntityBus.Handler(Enemy) = undefined,

    pub fn onDamage(self: *Enemy, amount: f32) void {
        self.hp -= amount;
    }
    pub fn getHealth(self: *Enemy) f32 {
        return self.hp;
    }
};

test "an event reaches only handlers connected to that id" {
    var bus = EntityBus.init(t.allocator);
    defer bus.deinit();
    var goblin: Enemy = .{};
    var troll: Enemy = .{};
    goblin.handler = .init(&goblin);
    troll.handler = .init(&troll);

    try bus.connect(&goblin.handler, 1, .{});
    try bus.connect(&troll.handler, 2, .{});

    bus.event(1, .onDamage, .{30.0});
    try t.expectEqual(70, goblin.hp);
    try t.expectEqual(100, troll.hp);

    // Targeting an id nobody is connected to is a quiet no-op.
    bus.event(999, .onDamage, .{30.0});
    try t.expectEqual(70, goblin.hp);
    try t.expectEqual(100, troll.hp);
}

test "a broadcast on an id bus reaches handlers on every address" {
    var bus = EntityBus.init(t.allocator);
    defer bus.deinit();
    var goblin: Enemy = .{};
    var troll: Enemy = .{};
    goblin.handler = .init(&goblin);
    troll.handler = .init(&troll);

    try bus.connect(&goblin.handler, 1, .{});
    try bus.connect(&troll.handler, 2, .{});

    bus.broadcast(.onDamage, .{10.0});
    try t.expectEqual(90, goblin.hp);
    try t.expectEqual(90, troll.hp);
    try t.expectEqual(180, bus.broadcastReduce(.getHealth, .{}, 0, ZEBus.add(f32)));
}

test "an address is reclaimed after its last handler disconnects" {
    // t.allocator fails the test on leak, so reclamation is directly observable.
    var bus = EntityBus.init(t.allocator);
    defer bus.deinit();
    var a: Enemy = .{};
    var b: Enemy = .{};
    a.handler = .init(&a);
    b.handler = .init(&b);

    try bus.connect(&a.handler, 7, .{});
    try bus.connect(&b.handler, 7, .{});
    bus.disconnect(&a.handler);
    bus.event(7, .onDamage, .{5.0});
    try t.expectEqual(95, b.hp);
    bus.disconnect(&b.handler);

    // The address is gone; a fresh connect to the same id recreates it.
    bus.event(7, .onDamage, .{5.0});
    try t.expectEqual(95, b.hp);
    try bus.connect(&b.handler, 7, .{});
    bus.event(7, .onDamage, .{5.0});
    try t.expectEqual(90, b.hp);
}

test "eventFirst queries a single address for a result" {
    var bus = EntityBus.init(t.allocator);
    defer bus.deinit();
    var goblin: Enemy = .{ .hp = 40 };
    var troll: Enemy = .{ .hp = 250 };
    goblin.handler = .init(&goblin);
    troll.handler = .init(&troll);

    try bus.connect(&goblin.handler, 1, .{});
    try bus.connect(&troll.handler, 2, .{});

    try t.expectEqual(40, bus.eventFirst(1, .getHealth, .{}));
    try t.expectEqual(250, bus.eventFirst(2, .getHealth, .{}));
    try t.expectEqual(null, bus.eventFirst(3, .getHealth, .{}));
}

test "a handler reconnecting to a new id moves addresses" {
    var bus = EntityBus.init(t.allocator);
    defer bus.deinit();
    var goblin: Enemy = .{};
    goblin.handler = .init(&goblin);

    try bus.connect(&goblin.handler, 1, .{});
    try bus.connect(&goblin.handler, 2, .{});

    bus.event(1, .onDamage, .{10.0});
    try t.expectEqual(100, goblin.hp);
    bus.event(2, .onDamage, .{10.0});
    try t.expectEqual(90, goblin.hp);
}
