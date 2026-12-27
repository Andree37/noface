//! Looking at something of the device's every so often, for a while: at once, then as
//! often as the caller says, the last look at the end of the while. Wi-Fi waited for
//! (wifi_pause.zig `SyncWait`) and downloads watched (screens/online.zig
//! `watch_downloads`) are both looked at so, by the screen loop. Touches nothing of the
//! device's: the loop asks `due`, looks, then says so with `next`, or ends it.
const std = @import("std");
const assert = std.debug.assert;

pub const Looks = struct {
    until_us: ?u64 = null, // The last look is then, on the monotonic clock; null for none
    at_us: u64 = 0, // When the next look is

    /// Looks from `now_us`, the first at once, for `for_us`; those already going on, for
    /// as long again.
    pub fn start(l: *Looks, now_us: u64, for_us: u64) void {
        assert(for_us > 0);
        l.until_us = @max(l.until_us orelse 0, now_us + for_us);
        l.at_us = now_us;
        assert(l.due(now_us));
    }

    /// When the next look is; null with none to come.
    pub fn next_look_us(l: *const Looks) ?u64 {
        const until = l.until_us orelse return null;
        assert(l.at_us <= until); // The last is at the end
        return l.at_us;
    }

    /// Whether it's time for a look.
    pub fn due(l: *const Looks, now_us: u64) bool {
        _ = l.until_us orelse return false;
        return now_us >= l.at_us;
    }

    /// Whether the look due at `now_us` is the last.
    pub fn last(l: *const Looks, now_us: u64) bool {
        assert(l.due(now_us));
        return now_us >= l.until_us.?;
    }

    /// Looked at `now_us`, not for the last time: again `every_us` later, never past the
    /// end.
    pub fn next(l: *Looks, now_us: u64, every_us: u64) void {
        assert(every_us > 0);
        assert(!l.last(now_us));
        l.at_us = @min(now_us + every_us, l.until_us.?);
        assert(l.at_us > now_us);
    }
};

/// Looking at something for as long as someone's there to see it, spaced out while
/// nothing changes: each look that finds nothing new twice as long after as the one
/// before, up to a longest; back to the shortest once something is.
pub const Spaced = struct {
    at_us: u64 = 0, // When the next look is: the first at once
    every_us: u64 = 0, // How long after the last it was set, 0 before any

    pub fn due(s: *const Spaced, now_us: u64) bool {
        return now_us >= s.at_us;
    }

    /// Looked at `now_us`: again `min_us` later if it `found` something new, else after
    /// twice the last wait, `max_us` at most.
    pub fn looked(s: *Spaced, now_us: u64, found: bool, min_us: u64, max_us: u64) void {
        assert(min_us > 0);
        assert(min_us <= max_us);
        s.every_us = if (found) min_us else std.math.clamp(2 * s.every_us, min_us, max_us);
        s.at_us = now_us + s.every_us;
        assert(!s.due(now_us));
    }
};

test "looks nobody bounds are spaced out while nothing's new, and close again once it is" {
    var s: Spaced = .{};
    try std.testing.expect(s.due(0));
    var now: u64 = 0;
    for ([_]u64{ 5, 10, 20, 30, 30 }) |after| {
        s.looked(now, false, 5, 30);
        try std.testing.expectEqual(now + after, s.at_us);
        now = s.at_us;
    }
    s.looked(now, true, 5, 30);
    try std.testing.expectEqual(now + 5, s.at_us);
}

test "looks are made at once, then every so often, and the last at the end" {
    var l: Looks = .{};
    try std.testing.expectEqual(@as(?u64, null), l.next_look_us());
    try std.testing.expect(!l.due(0));
    l.start(10, 5);
    try std.testing.expectEqual(@as(?u64, 10), l.next_look_us());
    try std.testing.expect(!l.last(10));
    l.next(10, 3);
    try std.testing.expect(!l.due(12));
    try std.testing.expectEqual(@as(?u64, 13), l.next_look_us());
    l.next(13, 3); // Cut short at the end
    try std.testing.expectEqual(@as(u64, 15), l.at_us);
    try std.testing.expect(l.last(15));
    // Started again while going on: never a shorter while
    l.start(14, 1);
    try std.testing.expectEqual(@as(?u64, 15), l.until_us);
}
