//! What touches and the device become for the screens: taps, holds, strokes, ticks and
//! the device's own news, and the steps a scenario plays. Plain values, on any device.
const std = @import("std");
const assert = std.debug.assert;
const geometry = @import("../base/geometry.zig");

/// A tap: where, when the finger touched, on the monotonic clock, and how long it stayed
/// on the glass, by the panel's clock: null for a tap taken as it touched.
pub const Tap = struct {
    x: i32,
    y: i32,
    us: u64,
    held_us: ?u64 = null,

    pub fn touch(t: Tap) Touch {
        return .{ .touched_us = t.us, .held_us = t.held_us };
    }
};

/// A sideways stroke that lifted: `direction` 1 is on (leftwards), -1 back. Its times are
/// a tap's: when the finger landed, and how long it stayed.
pub const Swipe = struct {
    direction: i32,
    us: u64,
    held_us: u64,

    pub fn touch(s: Swipe) Touch {
        return .{ .touched_us = s.us, .held_us = s.held_us };
    }
};

/// A page-turn key pressed (platform/contracts.zig `Events`): `direction` 1 is on, -1 back,
/// `us` when it went down, on the monotonic clock.
pub const PageKey = struct {
    direction: i32,
    us: u64,

    pub fn touch(k: PageKey) Touch {
        assert(k.direction == 1 or k.direction == -1);
        return .{ .touched_us = k.us };
    }
};

/// What a turn is timed from: when the finger touched, and how long it stayed before it
/// was taken, null when taken as it touched.
pub const Touch = struct {
    touched_us: u64,
    held_us: ?u64 = null,

    /// What a turn this touch asked for took, its refresh queued at `queued_us` and done
    /// at `done_us`, on noface's clock.
    pub fn took(t: Touch, queued_us: u64, done_us: u64) Took {
        assert(done_us >= queued_us);
        const how: Took.How = if (t.held_us) |held| .{ .lifted = .{
            .held_ms = held / std.time.us_per_ms,
            .lift_to_queued_us = queued_us -| (t.touched_us + held),
        } } else .landed;
        const result: Took = .{
            .to_queued_us = queued_us -| t.touched_us,
            .to_done_ms = (done_us -| t.touched_us) / std.time.us_per_ms,
            .how = how,
        };
        assert(result.to_done_ms * std.time.us_per_ms <= done_us -| t.touched_us);
        return result;
    }
};

/// A turn's time from its touch to its refresh queued and done.
pub const Took = struct {
    to_queued_us: u64,
    to_done_ms: u64,
    how: How,

    /// Taken as the finger landed, or as it lifted: how long it rested, and noface's part
    /// after.
    pub const How = union(enum) {
        landed,
        lifted: struct { held_ms: u64, lift_to_queued_us: u64 },
    };

    /// Its numbers as every screen's log line of a turn says them.
    pub fn format(took: Took, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(took.to_queued_us / std.time.us_per_ms <= took.to_done_ms);
        if (took.how == .lifted) assert(took.how.lifted.lift_to_queued_us <= took.to_queued_us);
        const to = "touch to queued {d} us, touch to done {d} ms";
        try w.print(to, .{ took.to_queued_us, took.to_done_ms });
        switch (took.how) {
            .landed => {},
            .lifted => |lifted| {
                const after = ", held {d} ms, lift to queued {d} us";
                try w.print(after, .{ lifted.held_ms, lifted.lift_to_queued_us });
            },
        }
    }
};

/// Where a turn and those waiting behind it lead (input.zig `take_turn`): the page, null
/// when it's the one already shown, and whether their sum ran on past the last.
pub const PageTurn = struct { to: ?u32, past_last: bool };

/// A screen's page turns, as input.zig `take_turn` takes them: its own functions, and
/// `Error`, what laying out pages up to one asked for may fail with.
pub fn Turns(comptime Error: type) type {
    comptime assert(@typeInfo(Error) == .error_set);
    comptime assert(@typeInfo(Action) == .@"union");
    return struct {
        context: *anyopaque,
        /// 1 (on), -1 (back), or null for an action that isn't a turn.
        turn_of: *const fn (context: *anyopaque, action: Action) ?i32,
        /// The last page there is, laid out as far as `page` first.
        last_page: *const fn (context: *anyopaque, page: u32) Error!u32,
    };
}

/// A finger held where it touched, and when it touched.
pub const Hold = struct { x: i32, y: i32, us: u64 };

pub const Action = union(enum) {
    tap: Tap,
    hold: Hold,
    pull,
    /// Where a finger being followed is.
    drag: Point,
    swipe: Swipe,
    page_key: PageKey,
    drag_end,
    tick,
    /// A charger came or went.
    charger,
    lock,
    unlock,
    /// Plugged into a computer, which the device's own screens then answer.
    computer,
    stop,

    /// Whether a finger on the glass made it, aimed at what the screen showed as it touched.
    pub fn by_finger(action: Action) bool {
        return switch (action) {
            .tap, .hold, .pull, .drag, .swipe, .drag_end => true,
            .page_key, .tick, .charger, .lock, .unlock, .computer, .stop => false,
        };
    }
};

/// What a scenario does, in order: an action, one made at the same moment as the one
/// before, or a wait on the virtual clock (`os.fake_us`).
pub const Step = union(enum) {
    act: Action,
    act_queued: Action,
    wait_ms: u64,
    /// A finger on the panel itself, its gesture told from its touches as a real one's is.
    finger: Finger,
};

/// The finger in `slot` landing at (`x`, `y`), moving there, or lifting from it.
pub const Finger = struct { slot: u8, how: enum { down, move, up }, x: i32, y: i32 };

/// A finger watched from where it touched, whether it may become a hold, and whether it has
/// moved off that place since.
pub const Press = struct {
    slot: u32,
    x: i32,
    y: i32,
    us: u64,
    holds: bool,
    moved: bool = false,
};

/// A place on the screen, in its pixels.
pub const Point = geometry.Point;

test "a turn's time splits into the finger's part and noface's once it lifted" {
    const lifted: Touch = .{ .touched_us = 1_000_000, .held_us = 60_000 };
    const took = lifted.took(1_080_000, 1_500_000);
    try std.testing.expectEqual(@as(u64, 80_000), took.to_queued_us);
    try std.testing.expectEqual(@as(u64, 500), took.to_done_ms);
    try std.testing.expectEqual(@as(u64, 60), took.how.lifted.held_ms);
    try std.testing.expectEqual(@as(u64, 20_000), took.how.lifted.lift_to_queued_us);
    var line: [128]u8 = undefined;
    const said = try std.fmt.bufPrint(&line, "{f}", .{took});
    const lifted_line = "touch to queued 80000 us, touch to done 500 ms, held 60 ms, " ++
        "lift to queued 20000 us";
    try std.testing.expectEqualStrings(lifted_line, said);
}

test "a turn taken as the finger landed has no hold, and no part after a lift" {
    var line: [128]u8 = undefined;
    const landed: Touch = .{ .touched_us = 1_000_000 };
    const at_once = landed.took(1_080_000, 1_500_000);
    try std.testing.expect(at_once.how == .landed);
    const landed_said = try std.fmt.bufPrint(&line, "{f}", .{at_once});
    const landed_line = "touch to queued 80000 us, touch to done 500 ms";
    try std.testing.expectEqualStrings(landed_line, landed_said);
}
