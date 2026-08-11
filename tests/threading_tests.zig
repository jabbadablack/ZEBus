const std = @import("std");
const t = std.testing;
const ZEBus = @import("ZEBus");

const ScoreEvents = struct {
    pub const onScore = fn (points: u32) void;
    pub const onCombo = fn () void;
};
const ScoreBus = ZEBus.Bus(ScoreEvents, .{ .lock = .mutex });

const Scoreboard = struct {
    // Plain (non-atomic) fields on purpose: under .mutex the bus lock is held
    // while handlers run, so handler calls are serialized by the bus.
    total: u64 = 0,
    combos: u64 = 0,
    handler: ScoreBus.Handler(Scoreboard) = undefined,

    pub fn onScore(self: *Scoreboard, points: u32) void {
        self.total += points;
    }
    pub fn onCombo(self: *Scoreboard) void {
        self.combos += 1;
    }
};

/// Re-enters the bus while holding its lock: only a recursive lock survives.
const ComboScorer = struct {
    bus: *ScoreBus,
    handler: ScoreBus.Handler(ComboScorer) = undefined,

    pub fn onScore(self: *ComboScorer, points: u32) void {
        if (points >= 100) self.bus.broadcast(.onCombo, .{});
    }
};

test "a mutex bus survives concurrent broadcasts and connects" {
    var bus = ScoreBus.init();
    defer bus.deinit();
    var board: Scoreboard = .{};
    board.handler = .init(&board);
    bus.connect(&board.handler, .{});

    const broadcasts_per_thread = 1000;
    const Worker = struct {
        fn run(b: *ScoreBus) void {
            // Each thread churns its own transient handler while scoring, so
            // connects, disconnects, and dispatches interleave across threads.
            var local: Scoreboard = .{};
            local.handler = .init(&local);
            for (0..broadcasts_per_thread) |i| {
                if (i % 10 == 0) b.connect(&local.handler, .{});
                b.broadcast(.onScore, .{1});
                if (i % 10 == 9) b.disconnect(&local.handler);
            }
            b.disconnect(&local.handler);
        }
    };

    var threads: [4]std.Thread = undefined;
    for (&threads) |*th| th.* = try std.Thread.spawn(.{}, Worker.run, .{&bus});
    for (threads) |th| th.join();

    // The persistent scoreboard saw every broadcast from every thread.
    try t.expectEqual(4 * broadcasts_per_thread, board.total);
}

test "a mutex bus allows dispatch from within a handler" {
    var bus = ScoreBus.init();
    defer bus.deinit();
    var board: Scoreboard = .{};
    var combo: ComboScorer = .{ .bus = &bus };
    board.handler = .init(&board);
    combo.handler = .init(&combo);
    bus.connect(&board.handler, .{});
    bus.connect(&combo.handler, .{});

    bus.broadcast(.onScore, .{150});
    try t.expectEqual(150, board.total);
    try t.expectEqual(1, board.combos);
}
