//! How a screen takes touches while it's open, and everything else about taking input
//! it sets for itself: plain values the screens give and the input reads.
const std = @import("std");
const assert = std.debug.assert;
const Rect = @import("../base/geometry.zig").Rect;

pub const Modes = struct {
    grips: bool,
    deferred: bool,
    edge_zones: bool,
    /// Typing: a press is a key however it ends, and a second finger landing types the
    /// first's at once.
    rolls_over: bool = false,

    /// A sheet, card or list over the page: every touch counts, along the edges too, and
    /// taps act as they land, on what was there.
    pub const sheet = Modes{ .grips = false, .deferred = false, .edge_zones = true };
    /// A screen whose rows are held as well as tapped, as the library's books are.
    pub const held = Modes{ .grips = false, .deferred = true, .edge_zones = true };

    comptime {
        assert(!sheet.grips);
        assert(!sheet.deferred);
        assert(held.deferred);
    }
};

/// Everything about taking input that a screen sets for itself while it's open.
pub const Scope = struct {
    modes: Modes,
    /// How often it ticks, null for never.
    tick_us: ?u64,
    /// A control inside the grip zones where touches count.
    grip_exempt: ?Rect = null,
    /// A control held as well as tapped: a tap on it waits for the lift.
    held_zone: ?Rect = null,
    /// Whether the device is asleep under it, as under the lock screen.
    locked: bool = false,
};
