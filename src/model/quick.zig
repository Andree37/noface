//! What the quick panel and status bar show: light, warmth, wireless, Bluetooth, battery, time.
const std = @import("std");
const assert = std.debug.assert;
const device = @import("device.zig");

/// The highest levels of this model's lights (model/device.zig).
pub const max_brightness = device.light_levels(device.target).brightness_max;

pub const max_warmth = device.light_levels(device.target).warmth_max;

/// The battery's level when full, in percent.
pub const battery_full = 100;

/// How far a light's - and + buttons move its level.
pub const level_step = 2;

comptime {
    assert(level_step > 0);
    assert(level_step <= max_brightness);
    const has_warm_light = max_warmth > 0;
    if (has_warm_light) assert(level_step <= max_warmth);
    const steps_reach_brightest = max_brightness % level_step == 0;
    const steps_reach_warmest = max_warmth % level_step == 0;
    assert(steps_reach_brightest);
    assert(steps_reach_warmest);
}

pub const Quick = struct {
    brightness: u32 = 0,
    warmth: u32 = 0,
    schedule: bool = false,
    airplane: bool = false,
    /// Airplane mode is noface's own, turned on a while into a book to save the battery
    /// (src/wifi_saver.zig), not the reader's.
    wifi_paused: bool = false,
    bluetooth: bool = false,
    syncing: bool = false,
    battery: u32 = 0,
    /// On a charger or a computer: the status bar shows a bolt.
    plugged: bool = false,
    /// Connected.
    wifi_on: bool = false,
    /// The signal, 0 to `wifi_bars_max`, for while connected (`wifi_shown`).
    wifi_bars: u32 = 0,
    /// The name of the network connected to, read when the panel opens; empty when not
    /// connected.
    network: [network_bytes_max]u8 = undefined,
    network_len: u32 = 0,
    clock: [clock_bytes_max]u8 = undefined,
    clock_len: u32 = 0,
    /// Seconds east of UTC, read from the zone, else with the clock: the one source of local
    /// time, for the clock, the journal's days and the library's alike.
    utc_offset_s: i64 = 0,

    pub const network_bytes_max = 32;
    /// The Wi-Fi icon's arcs, each a step of the signal.
    pub const wifi_bars_max = 3;
    /// The clock as a device writes it, "12:34 PM" and its like, with room to spare.
    pub const clock_bytes_max = 40;

    pub fn network_text(q: *const Quick) []const u8 {
        assert(q.network_len <= q.network.len);
        return q.network[0..q.network_len];
    }

    pub fn clock_text(q: *const Quick) []const u8 {
        assert(q.clock_len <= q.clock.len);
        return q.clock[0..q.clock_len];
    }

    /// The time alone, without the AM or PM after it: as the status bars show it.
    pub fn clock_time(q: *const Quick) []const u8 {
        const clock = q.clock_text();
        const time = clock[0 .. std.mem.indexOfScalar(u8, clock, ' ') orelse clock.len];
        assert(time.len <= clock.len);
        return time;
    }

    /// The Wi-Fi bars drawn: the signal while connected, null while not.
    pub fn wifi_shown(q: *const Quick) ?u32 {
        assert(q.wifi_bars <= wifi_bars_max);
        return if (q.wifi_on) q.wifi_bars else null;
    }

    /// Whether two readings show the same in a status strip along a screen's top (ui/icons.zig
    /// `status_cluster`), so one drawn from the first needs no redraw for the second.
    pub fn same_strip(a: *const Quick, b: *const Quick) bool {
        assert(a.clock_len <= a.clock.len);
        assert(b.clock_len <= b.clock.len);
        if (a.battery != b.battery) return false;
        if (a.plugged != b.plugged) return false;
        if (a.wifi_shown() != b.wifi_shown()) return false;
        return std.mem.eql(u8, a.clock_time(), b.clock_time());
    }

    /// Whether two readings would draw the same, by every field: a screen drawn from the first
    /// needs no redraw for the second.
    pub fn same(a: *const Quick, b: *const Quick) bool {
        assert(a.clock_len <= a.clock.len);
        assert(b.clock_len <= b.clock.len);
        inline for (@typeInfo(Quick).@"struct".field_names) |name| {
            const as_drawn = comptime std.mem.eql(u8, name, "clock") or
                std.mem.eql(u8, name, "clock_len") or std.mem.eql(u8, name, "wifi_bars") or
                std.mem.eql(u8, name, "network") or std.mem.eql(u8, name, "network_len");
            if (as_drawn) continue;
            if (@field(a, name) != @field(b, name)) return false;
        }
        if (a.wifi_shown() != b.wifi_shown()) return false;
        if (!std.mem.eql(u8, a.network_text(), b.network_text())) return false;
        return std.mem.eql(u8, a.clock_text(), b.clock_text());
    }
};

test "a status strip shows the clock, the battery and Wi-Fi, not the light" {
    const first: Quick = .{ .battery = 50, .wifi_on = true, .wifi_bars = 2 };
    var shown = first;
    var lit = shown;
    lit.brightness += 1;
    lit.warmth += 1;
    try std.testing.expect(shown.same_strip(&lit));
    try std.testing.expect(!shown.same(&lit));
    lit.battery -= 1;
    try std.testing.expect(!shown.same_strip(&lit));
    const later = "9:42 PM";
    @memcpy(shown.clock[0..later.len], later);
    shown.clock_len = later.len;
    try std.testing.expect(!shown.same_strip(&first));
}

test "the time is shown without its AM or PM, a 24-hour one whole" {
    var q = Quick{};
    const twelve = "9:41 PM";
    @memcpy(q.clock[0..twelve.len], twelve);
    q.clock_len = twelve.len;
    try std.testing.expectEqualStrings("9:41", q.clock_time());
    const day = "21:41";
    @memcpy(q.clock[0..day.len], day);
    q.clock_len = day.len;
    try std.testing.expectEqualStrings("21:41", q.clock_time());
}

test "readings compare by what they show" {
    var a = Quick{ .battery = 80 };
    a.clock_len = 5;
    @memcpy(a.clock[0..5], "21:15");
    var b = a;
    try std.testing.expect(a.same(&b));
    b.battery = 79;
    try std.testing.expect(!a.same(&b));
    b = a;
    @memcpy(b.clock[0..5], "21:16");
    try std.testing.expect(!a.same(&b));
}

test "the signal counts only while connected" {
    var a = Quick{ .wifi_bars = 2 };
    var b = a;
    b.wifi_bars = 3;
    try std.testing.expect(a.same(&b));
    a.wifi_on = true;
    b.wifi_on = true;
    try std.testing.expect(!a.same(&b));
}

/// Steps a light's level, brightness or warmth, stopping at 0 and at that light's
/// `max`, so each row's buttons stop where its own slider ends.
pub fn step_level(level: u32, up: bool, max: u32) u32 {
    assert(max >= level_step);
    if (up) {
        const higher = @min(level + level_step, max);
        assert(higher <= max);
        assert(higher >= @min(level, max));
        return higher;
    }
    const lower = level -| level_step;
    assert(lower <= level);
    return lower;
}

test "a light's level stops at both ends, each light at its own" {
    try std.testing.expectEqual(@as(u32, 24), step_level(23, true, max_brightness));
    try std.testing.expectEqual(@as(u32, 0), step_level(1, false, max_brightness));
    try std.testing.expectEqual(@as(u32, 12), step_level(10, true, max_brightness));
    const shorter_range = 10;
    try std.testing.expectEqual(@as(u32, 10), step_level(9, true, shorter_range));
    try std.testing.expectEqual(@as(u32, 10), step_level(10, true, shorter_range));
}
