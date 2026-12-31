//! How long the battery will last, from how fast it has drained lately: between two notes of
//! its level, both unplugged and the level not risen, is real use (reading, and asleep in
//! between). Plain data, no drawing.
const std = @import("std");
const stats_model = @import("stats.zig");
const assert = std.debug.assert;
const line_of = @import("../text/line.zig").of;

pub const Sample = struct { time: u64, level: u32, plugged: bool };

/// Drain from these days back counts: recent enough to follow how it's used now.
pub const window_s: u64 = 14 * std.time.s_per_day;
/// Less than this to go on, and the estimate would be noise.
const min_span_s: u64 = 12 * 3600;
const min_drop = 3;
const level_max = 100;
/// The longest line `format_line` writes.
const line_size_max = "18446744073709551615 4294967295 u\n".len;
/// The longest text `describe` writes: "About " and " weeks" around a u64.
const describe_size_max = "About ".len + 20 + " weeks".len;

comptime {
    assert(min_span_s < window_s);
    assert(min_drop > 0);
    assert(min_drop < level_max);
}

/// "1793990000 87 u": time, level, plugged ("p") or unplugged ("u").
pub fn parse_line(line: []const u8) ?Sample {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const time = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const level = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const plug = it.next() orelse return null;
    if (level > level_max) return null;
    const sample: Sample = .{ .time = time, .level = level, .plugged = std.mem.eql(u8, plug, "p") };
    assert(sample.level <= level_max);
    assert(sample.time == time);
    return sample;
}

/// Room for a line of the log.
pub const Line = [line_size_max]u8;

pub fn format_line(buf: *Line, s: Sample) []const u8 {
    const plug = if (s.plugged) "p" else "u";
    const line = line_of(buf, "{d} {d} {s}\n", .{ s.time, s.level, plug });
    assert(line.len > 0);
    assert(line[line.len - 1] == '\n');
    return line;
}

/// Seconds the battery has left at `level`, at the drain seen in `log` (oldest first).
/// Null while there isn't enough unplugged use to tell.
pub fn seconds_left(log: []const Sample, now: u64, level: u32) ?u64 {
    var drop: u64 = 0;
    var span: u64 = 0;
    if (log.len < 2) return null;
    const since = now -| window_s;
    for (log[0 .. log.len - 1], log[1..]) |a, b| {
        const in_window = a.time >= since and plausible(a.time, now) and plausible(b.time, now);
        if (!in_window or b.time <= a.time) continue;
        const charged_between = a.plugged or b.plugged or b.level > a.level;
        if (charged_between) continue;
        assert(b.time > a.time);
        assert(b.level <= a.level);
        drop += a.level - b.level;
        span += b.time - a.time;
    }
    if (span < min_span_s or drop < min_drop) return null;
    assert(drop >= min_drop);
    assert(span >= min_span_s);
    return @as(u64, level) * span / drop;
}

pub const plausible = stats_model.plausible;

/// Room for how long a charge lasts, in words: "About 2 weeks", "About 20 hours".
pub const Description = [describe_size_max]u8;

pub fn describe(buf: *Description, seconds: u64) []const u8 {
    const hours = seconds / 3600;
    const day = std.time.s_per_day;
    const days = (seconds + day / 2) / day;
    const week_from_day = 4;
    const weeks = (seconds + (7 - week_from_day) * day) / (7 * day);
    assert(days >= hours / 24);
    if (hours < 2) return "Less than 2 hours";
    if (hours < 36) return line_of(buf, "About {d} hours", .{hours});
    if (days < 14) return line_of(buf, "About {d} days", .{days});
    return line_of(buf, "About {d} weeks", .{weeks});
}

test "lines read back as written" {
    var buf: Line = undefined;
    const s = Sample{ .time = 1793990000, .level = 87, .plugged = false };
    const line = format_line(&buf, s);
    try std.testing.expectEqualStrings("1793990000 87 u\n", line);
    try std.testing.expectEqual(s, parse_line(std.mem.trimEnd(u8, line, "\n")).?);
    try std.testing.expect(parse_line("12 300 u") == null);
    try std.testing.expect(parse_line("junk") == null);
}

test "drain counts only unplugged time, and charging breaks it" {
    const t = 1_790_000_000;
    const d = 86400;
    const log = [_]Sample{
        .{ .time = t, .level = 100, .plugged = false },
        .{ .time = t + d, .level = 95, .plugged = false },
        .{ .time = t + d + 3600, .level = 96, .plugged = true },
        .{ .time = t + 2 * d, .level = 100, .plugged = false },
        .{ .time = t + 3 * d, .level = 95, .plugged = false },
    };
    const percent_a_day = 5;
    const days_left = 95 / percent_a_day;
    try std.testing.expectEqual(@as(u64, days_left * d), seconds_left(&log, t + 3 * d, 95).?);
}

test "too little to go on says nothing" {
    const t = 1_790_000_000;
    const log = [_]Sample{
        .{ .time = t, .level = 100, .plugged = false },
        .{ .time = t + 3600, .level = 99, .plugged = false },
    };
    try std.testing.expect(seconds_left(&log, t + 3600, 99) == null);
    try std.testing.expect(seconds_left(log[0..1], t, 100) == null);
}

test "drain of a bad day a month ago falls out of the window" {
    const t = 1_790_000_000;
    const d = 86400;
    const log = [_]Sample{
        .{ .time = t, .level = 100, .plugged = false },
        .{ .time = t + d, .level = 50, .plugged = false },
        .{ .time = t + 30 * d, .level = 100, .plugged = false },
        .{ .time = t + 32 * d, .level = 90, .plugged = false },
    };
    try std.testing.expectEqual(@as(u64, 18 * d), seconds_left(&log, t + 32 * d, 90).?);
}

test "times read naturally, in weeks from two of them on" {
    var buf: Description = undefined;
    try std.testing.expectEqualStrings("About 20 hours", describe(&buf, 20 * 3600));
    try std.testing.expectEqualStrings("Less than 2 hours", describe(&buf, 3000));
    try std.testing.expectEqualStrings("About 5 days", describe(&buf, 5 * 86400));
    try std.testing.expectEqualStrings("About 13 days", describe(&buf, 13 * 86400));
    try std.testing.expectEqualStrings("About 2 weeks", describe(&buf, 17 * 86400));
    try std.testing.expectEqualStrings("About 3 weeks", describe(&buf, 18 * 86400));
}

test "a gap of two months doesn't run the estimate: only the last day's drain counts" {
    const t = 1_790_000_000;
    const d = 86400;
    const gap = [_]Sample{
        .{ .time = t, .level = 100, .plugged = false },
        .{ .time = t + 60 * d, .level = 95, .plugged = false },
        .{ .time = t + 61 * d, .level = 90, .plugged = false },
    };
    try std.testing.expectEqual(@as(u64, 18 * d), seconds_left(&gap, t + 61 * d, 90).?);
}

test "times of a clock reset to 1970 or a damaged line are passed over, none overflowing" {
    const t = 1_790_000_000;
    const d = 86400;
    const reset = [_]Sample{
        .{ .time = 5, .level = 100, .plugged = false },
        .{ .time = t, .level = 95, .plugged = false },
        .{ .time = t + d, .level = 90, .plugged = false },
        .{ .time = std.math.maxInt(u64), .level = 80, .plugged = false },
    };
    try std.testing.expectEqual(@as(u64, 18 * d), seconds_left(&reset, t + d, 90).?);
}
