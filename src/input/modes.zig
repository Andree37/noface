//! How a screen takes touches while it's open, and everything else about taking input
//! it sets for itself: plain values the screens give and the input reads.
const std = @import("std");
const assert = std.debug.assert;
const Rect = @import("../base/geometry.zig").Rect;

pub const Modes = struct {
    grips: bool,
    deferred: bool,
    edge_zones: bool,
    /// Typing: a press is a key however it ends. A second finger landing types the
    /// first's at once, as thumbs typing fast overlap, and a press that slides
    /// still types where it landed, never a swipe.
    rolls_over: bool = false,

    /// A sheet, card or list over the page: every touch counts, even along the
    /// bottom edge where its buttons sit, and taps act as they land (nothing on it
    /// becomes a hold, and a tap kept for the lift could reach whatever replaces it).
    pub const sheet = Modes{ .grips = false, .deferred = false, .edge_zones = true };
    /// A screen whose rows are held as well as tapped, as the library's books are: a
    /// touch is known for which only once it lifts or has been held long enough.
    pub const held = Modes{ .grips = false, .deferred = true, .edge_zones = true };

    comptime {
        assert(!sheet.grips);
        assert(!sheet.deferred);
        assert(held.deferred); // A hold is told from a tap only by waiting
    }
};

/// Everything about taking input that a screen sets for itself while it's open:
/// how touches are taken, how often it ticks (null: never), a control exempt from the
/// grip zones, a control that is held as well as tapped where the others act as they're
/// touched (a tap on it waits for the lift, as a `deferred` one does), and whether the
/// device is asleep under it (the lock screen).
pub const Scope = struct {
    modes: Modes,
    tick_us: ?u64,
    grip_exempt: ?Rect = null,
    held_zone: ?Rect = null,
    locked: bool = false,
};
