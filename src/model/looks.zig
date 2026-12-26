//! Looking at something of the device's every so often, for a while: at once, then as
//! often as the caller says, the last look at the end of the while. Wi-Fi waited for
//! (wifi_pause.zig `SyncWait`) and downloads watched (screens/online.zig `watch_downloads`) are
//! both looked at so, by the screen loop. Touches nothing of the device's: the loop asks
//! `due`, looks, then says so with `next`, or ends it.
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

    /// How long from `now_us` until the next look, a tick's least when it's due; null
    /// with none to come.
    pub fn wait_us(l: *const Looks, now_us: u64) ?u64 {
        _ = l.until_us orelse return null;
        const result = if (now_us < l.at_us) l.at_us - now_us else 1;
        assert(result > 0); // A tick, when there is one, takes time
        return result;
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

test "looks are made at once, then every so often, and the last at the end" {
    var l: Looks = .{};
    try std.testing.expectEqual(@as(?u64, null), l.wait_us(0));
    try std.testing.expect(!l.due(0));
    l.start(10, 5);
    try std.testing.expectEqual(@as(?u64, 1), l.wait_us(10));
    try std.testing.expect(!l.last(10));
    l.next(10, 3);
    try std.testing.expect(!l.due(12));
    try std.testing.expectEqual(@as(?u64, 1), l.wait_us(12));
    l.next(13, 3); // Cut short at the end
    try std.testing.expectEqual(@as(u64, 15), l.at_us);
    try std.testing.expect(l.last(15));
    // Started again while going on: never a shorter while
    l.start(14, 1);
    try std.testing.expectEqual(@as(?u64, 15), l.until_us);
}
