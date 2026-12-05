//! What touches and the device become for the screens: taps, holds, strokes, ticks and
//! the device's own news, and the steps a scenario plays. Plain values, on any device.
const std = @import("std");
const assert = std.debug.assert;

/// A tap: where, when the finger touched (microseconds on the monotonic clock), and,
/// for one that waited for the finger to lift, how long it stayed on the glass, by the
/// panel's own clock: null for a tap taken as it touched.
pub const Tap = struct {
    x: i32,
    y: i32,
    us: u64,
    held_us: ?u64 = null,

    pub fn touch(t: Tap) Touch {
        return .{ .touched_us = t.us, .held_us = t.held_us };
    }
};

/// A sideways stroke that lifted: `direction` 1 is on (leftwards), -1 back. `us` is
/// when the finger landed, as a tap's, so a turn by swipe is timed as one by tap, and
/// `held_us` how long it stayed on the glass, by the panel's own clock.
pub const Swipe = struct {
    direction: i32,
    us: u64,
    held_us: u64,

    pub fn touch(s: Swipe) Touch {
        return .{ .touched_us = s.us, .held_us = s.held_us };
    }
};

/// What a turn is timed from: when the finger touched, and how long it stayed before
/// it was taken (null when taken as it touched), so what the finger took can be told
/// from what noface took after it lifted.
pub const Touch = struct {
    touched_us: u64,
    held_us: ?u64 = null,

    /// What a turn this touch asked for took, its refresh queued at `queued_us` and
    /// done at `done_us`: the same numbers in every screen's log line, so turns read
    /// alike wherever they're made.
    pub fn took(t: Touch, queued_us: u64, done_us: u64) Took {
        assert(done_us >= queued_us); // Both on noface's own clock
        const result: Took = .{
            .to_queued_us = queued_us -| t.touched_us,
            .to_done_ms = (done_us -| t.touched_us) / std.time.us_per_ms,
            .held_ms = if (t.held_us) |held| held / std.time.us_per_ms else null,
            .lift_to_queued_us = if (t.held_us) |held| queued_us -| (t.touched_us + held) else null,
        };
        assert((result.held_ms == null) == (result.lift_to_queued_us == null));
        return result;
    }
};

/// A turn's time from its touch: to its refresh queued and done, and for a touch taken
/// as the finger lifted, how long it rested and noface's own part after (null for one
/// taken as it landed).
pub const Took = struct {
    to_queued_us: u64,
    to_done_ms: u64,
    held_ms: ?u64,
    lift_to_queued_us: ?u64,
};

pub const Action = union(enum) {
    tap: Tap,
    hold: struct { x: i32, y: i32 },
    pull,
    drag: Point, // Where a finger being followed is
    swipe: Swipe,
    drag_end,
    tick,
    charger, // A charger came or went: the status bar's bolt follows
    lock,
    unlock,
    computer, // Plugged into a computer for file transfer: the device's own screens take over
    stop,

    /// Whether a finger on the glass made it, so it was aimed at what the screen showed
    /// as it touched: not the device's own news, nor noface's clock.
    pub fn by_finger(action: Action) bool {
        return switch (action) {
            .tap, .hold, .pull, .drag, .swipe, .drag_end => true,
            .tick, .charger, .lock, .unlock, .computer, .stop => false,
        };
    }
};

/// What a scenario test does, in order: an action as the reader's finger or the power
/// button would give it, one made at the same moment as the one before (a second tap
/// while the app was still answering the first), or a wait on the virtual clock
/// (os.fake_us).
pub const Step = union(enum) { act: Action, act_queued: Action, wait_ms: u64 };

/// A finger watched from where it touched: its slot, where and when it touched, and
/// whether it has moved off that place since.
pub const Press = struct { slot: u32, x: i32, y: i32, us: u64, moved: bool = false };

/// A place on the screen, in its pixels.
pub const Point = struct { x: i32, y: i32 };

/// An area of the screen, in screen pixels.
pub const Zone = struct { x: i32, y: i32, w: i32, h: i32 };

test "a turn's time splits into the finger's part and noface's once it lifted" {
    const lifted: Touch = .{ .touched_us = 1_000_000, .held_us = 60_000 };
    const took = lifted.took(1_080_000, 1_500_000);
    try std.testing.expectEqual(@as(u64, 80_000), took.to_queued_us);
    try std.testing.expectEqual(@as(u64, 500), took.to_done_ms);
    try std.testing.expectEqual(@as(?u64, 60), took.held_ms);
    try std.testing.expectEqual(@as(?u64, 20_000), took.lift_to_queued_us);
    // Taken as it landed: no hold, and no part after a lift
    const landed: Touch = .{ .touched_us = 1_000_000 };
    const at_once = landed.took(1_080_000, 1_500_000);
    try std.testing.expectEqual(@as(?u64, null), at_once.held_ms);
    try std.testing.expectEqual(@as(?u64, null), at_once.lift_to_queued_us);
}
