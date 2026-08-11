const std = @import("std");
const t = std.testing;
const ZEBus = @import("ZEBus");

const SpawnEvents = struct {
    pub const onSpawn = fn (kind: u8) void;
};
const SpawnBus = ZEBus.Bus(SpawnEvents, .{ .queued = true });
const SpawnByIdBus = ZEBus.Bus(SpawnEvents, .{
    .address = .{ .by_id = u32 },
    .queued = true,
});

const Spawner = struct {
    spawned: [8]u8 = undefined,
    count: usize = 0,
    handler: SpawnBus.Handler(Spawner) = undefined,

    pub fn onSpawn(self: *Spawner, kind: u8) void {
        self.spawned[self.count] = kind;
        self.count += 1;
    }
};

const IdSpawner = struct {
    count: usize = 0,
    handler: SpawnByIdBus.Handler(IdSpawner) = undefined,

    pub fn onSpawn(self: *IdSpawner, kind: u8) void {
        _ = kind;
        self.count += 1;
    }
};

/// Queues a follow-up spawn while the queue is executing.
const ChainSpawner = struct {
    bus: *SpawnBus,
    count: usize = 0,
    handler: SpawnBus.Handler(ChainSpawner) = undefined,

    pub fn onSpawn(self: *ChainSpawner, kind: u8) void {
        self.count += 1;
        if (kind == 'a') self.bus.queueBroadcast(.onSpawn, .{'b'}) catch unreachable;
    }
};

test "queued events run only when executeQueuedEvents is called" {
    var bus = SpawnBus.init(t.allocator);
    defer bus.deinit();
    var spawner: Spawner = .{};
    spawner.handler = .init(&spawner);
    bus.connect(&spawner.handler, .{});

    try bus.queueBroadcast(.onSpawn, .{'x'});
    try bus.queueBroadcast(.onSpawn, .{'y'});
    try t.expectEqual(0, spawner.count);

    bus.executeQueuedEvents();
    try t.expectEqualStrings("xy", spawner.spawned[0..spawner.count]);

    // The queue drained; running again delivers nothing new.
    bus.executeQueuedEvents();
    try t.expectEqual(2, spawner.count);
}

test "a queued targeted event remembers its address id" {
    var bus = SpawnByIdBus.init(t.allocator);
    defer bus.deinit();
    var north: IdSpawner = .{};
    var south: IdSpawner = .{};
    north.handler = .init(&north);
    south.handler = .init(&south);
    try bus.connect(&north.handler, 1, .{});
    try bus.connect(&south.handler, 2, .{});

    try bus.queueEvent(1, .onSpawn, .{'x'});
    try bus.queueBroadcast(.onSpawn, .{'x'});
    bus.executeQueuedEvents();

    try t.expectEqual(2, north.count); // targeted + broadcast
    try t.expectEqual(1, south.count); // broadcast only
}

test "events queued during execution run on the next execute call" {
    var bus = SpawnBus.init(t.allocator);
    defer bus.deinit();
    var chain: ChainSpawner = .{ .bus = &bus };
    chain.handler = .init(&chain);
    bus.connect(&chain.handler, .{});

    try bus.queueBroadcast(.onSpawn, .{'a'});
    bus.executeQueuedEvents();
    try t.expectEqual(1, chain.count);

    bus.executeQueuedEvents();
    try t.expectEqual(2, chain.count);
}
