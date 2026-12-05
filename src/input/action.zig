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
pub const Touch = struct { touched_us: u64, held_us: ?u64 = null };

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
