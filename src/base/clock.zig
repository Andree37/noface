//! Local time for the clocks noface draws.
const std = @import("std");
const assert = std.debug.assert;

/// Turns date's "+0100" (its `%z`) into seconds east of UTC; null for anything else,
/// so a reading without one keeps the offset it had.
pub fn parse_offset(zone: []const u8) ?i64 {
    if (zone.len != "+hhmm".len) return null;
    const east = switch (zone[0]) {
        '+' => true,
        '-' => false,
        else => return null,
    };
    const hours = std.fmt.parseUnsigned(u8, zone[1..3], 10) catch return null;
    const minutes = std.fmt.parseUnsigned(u8, zone[3..5], 10) catch return null;
    if (minutes >= 60) return null;
    const seconds = @as(i64, hours) * std.time.s_per_hour + @as(i64, minutes) * 60;
    // Two digits each way: whatever date said, the offset is whole minutes within days
    assert(@mod(seconds, 60) == 0);
    assert(seconds < 100 * std.time.s_per_hour);
    return if (east) seconds else -seconds;
}

/// "HH:MM" for a Unix time.
pub fn format_clock(buffer: []u8, unix: i64, offset: i64) []const u8 {
    assert(buffer.len >= "HH:MM".len);
    const minutes: u32 = @intCast(@divFloor(@mod(unix + offset, std.time.s_per_day), 60));
    assert(minutes < 24 * 60);
    const hours_minutes = .{ minutes / 60, minutes % 60 };
    // Can't fail: the buffer holds "HH:MM", as asserted
    const text = std.fmt.bufPrint(buffer, "{d:0>2}:{d:0>2}", hours_minutes) catch return "";
    assert(text.len == "HH:MM".len);
    return text;
}

/// Now by both clocks, read together: the time since the device booted, sleep included,
/// which nobody can set and every moment is kept by, and the wall clock, by which a moment
/// is shown as a time of day. Shown so, it's as long ago, or as far off, as it is, whatever
/// the wall clock was set to since.
pub const Now = struct {
    boot_s: u64,
    unix_s: u64,
    utc_offset_s: i64,

    /// "HH:MM" for the moment `at_s` since the device booted.
    pub fn format(now: *const Now, buffer: *["HH:MM".len]u8, at_s: u64) []const u8 {
        const off_s = @as(i64, @intCast(at_s)) - @as(i64, @intCast(now.boot_s));
        return format_clock(buffer, @as(i64, @intCast(now.unix_s)) + off_s, now.utc_offset_s);
    }

    /// The most `format_when` writes.
    pub const when_bytes_max = std.fmt.count("{d} days ago", .{std.math.maxInt(u64)});

    /// When the moment `at_s`, come already, was, as a sentence goes on with it: "at 15:31"
    /// the same day, "yesterday at 15:31", then "3 days ago".
    pub fn format_when(now: *const Now, buffer: *[when_bytes_max]u8, at_s: u64) []const u8 {
        comptime assert(when_bytes_max >= "yesterday at HH:MM".len);
        assert(at_s <= now.boot_s);
        const day = std.time.s_per_day;
        // Since the midnight before now, where the reader is
        const today_s: u64 = @intCast(@mod(@as(i64, @intCast(now.unix_s)) + now.utc_offset_s, day));
        const ago_s = now.boot_s - at_s;
        const days = (ago_s + day - 1 - today_s) / day;
        var time_buffer: ["HH:MM".len]u8 = undefined;
        const time = now.format(&time_buffer, at_s);
        assert(time.len == time_buffer.len);
        // Can't fail: the buffer holds the longest of them, as asserted
        if (days > 1) return std.fmt.bufPrint(buffer, "{d} days ago", .{days}) catch "";
        if (days == 1) return std.fmt.bufPrint(buffer, "yesterday at {s}", .{time}) catch "";
        return std.fmt.bufPrint(buffer, "at {s}", .{time}) catch "";
    }
};

test "when something was is told by its day" {
    var buf: [Now.when_bytes_max]u8 = undefined;
    const day = std.time.s_per_day;
    const boot_s = 10 * day;
    var now: Now = .{ .boot_s = boot_s, .unix_s = 100 * day + 60, .utc_offset_s = 0 };
    try std.testing.expectEqualStrings("at 00:01", now.format_when(&buf, boot_s));
    try std.testing.expectEqualStrings("at 00:00", now.format_when(&buf, boot_s - 60));
    const yesterday = "yesterday at 23:59";
    try std.testing.expectEqualStrings(yesterday, now.format_when(&buf, boot_s - 61));
    const midnight = now.format_when(&buf, boot_s - 60 - day);
    try std.testing.expectEqualStrings("yesterday at 00:00", midnight);
    try std.testing.expectEqualStrings("2 days ago", now.format_when(&buf, boot_s - day - 61));
    // The same moment, an hour east
    now.utc_offset_s = std.time.s_per_hour;
    try std.testing.expectEqualStrings("at 00:59", now.format_when(&buf, boot_s - 61));
}

test "a moment is shown by how long ago it was, wherever the wall clock was set to" {
    var buf: ["HH:MM".len]u8 = undefined;
    const minute = std.time.s_per_min;
    // Half an hour ago and ten minutes off, at 00:15 an hour east; then set to 1970
    var now: Now = .{ .boot_s = 9000, .unix_s = 86_400 - 45 * minute, .utc_offset_s = 3600 };
    try std.testing.expectEqualStrings("23:45", now.format(&buf, 9000 - 30 * minute));
    try std.testing.expectEqualStrings("00:25", now.format(&buf, 9000 + 10 * minute));
    now.unix_s = 0;
    now.utc_offset_s = 0;
    try std.testing.expectEqualStrings("23:30", now.format(&buf, 9000 - 30 * minute));
}

test "clock formats local time" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("00:00", format_clock(&buf, 0, 0));
    try std.testing.expectEqualStrings("01:05", format_clock(&buf, 300, 3600));
    try std.testing.expectEqualStrings("23:30", format_clock(&buf, 0, -1800));
}

test "zone offsets parse, and anything else is none" {
    try std.testing.expectEqual(@as(?i64, 3600), parse_offset("+0100"));
    try std.testing.expectEqual(@as(?i64, -19800), parse_offset("-0530"));
    try std.testing.expectEqual(@as(?i64, 0), parse_offset("+0000"));
    try std.testing.expectEqual(@as(?i64, null), parse_offset(""));
    try std.testing.expectEqual(@as(?i64, null), parse_offset("2026"));
    try std.testing.expectEqual(@as(?i64, null), parse_offset("+01:0"));
}
