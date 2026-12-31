//! What noface says in its log, in a test run, once every action it read is handled and
//! the screens they opened are shown: "idle: lifted at 81234567", with when the last finger
//! it read lifted, on the monotonic clock. The device tests (tools/e2e.zig) touch only then,
//! as noface drops a touch made before its screen is shown (screens/screen.zig `route`).
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.idle);

const prefix = "idle: lifted at ";

/// Says in the log that noface is waiting, everything before handled, the last finger
/// it read having lifted at `lifted_us` (0 when none has yet).
pub fn say(lifted_us: u64) void {
    log.info(prefix ++ "{d}", .{lifted_us});
}

/// Whether a log's text says noface went idle after reading a finger that lifted at
/// `lifted_us_min` or later: it had then read that lift, and done all it asked.
pub fn since(log_text: []const u8, lifted_us_min: u64) bool {
    comptime assert(std.mem.endsWith(u8, prefix, " "));
    var lines = std.mem.splitScalar(u8, log_text, '\n');
    while (lines.next()) |line| {
        const start = std.mem.indexOf(u8, line, prefix) orelse continue;
        assert(start + prefix.len <= line.len);
        const rest = std.mem.trimEnd(u8, line[start + prefix.len ..], "\r");
        const lifted_us = std.fmt.parseInt(u64, rest, 10) catch continue;
        if (lifted_us >= lifted_us_min) return true;
    }
    return false;
}

test "idle is found only once noface has read a lift at or after the one asked for" {
    const text =
        \\screen: Reader opened
        \\idle: lifted at 1000
        \\tap 10,20
        \\idle: lifted at 2000
        \\idle: lifted at 30
    ;
    try std.testing.expect(since(text, 0));
    try std.testing.expect(since(text, 2000));
    try std.testing.expect(!since(text, 2001));
    try std.testing.expect(!since("idle: lifted at 99", 100));
}

test "a line cut short as the log is written says nothing yet" {
    try std.testing.expect(!since("idle: lifted at ", 0));
    try std.testing.expect(!since("idle: lif", 0));
    try std.testing.expect(!since("", 0));
}

test "a line said is one found" {
    var buffer: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, prefix ++ "{d}", .{@as(u64, 4242)});
    try std.testing.expect(since(line, 4242));
    try std.testing.expect(!since(line, 4243));
}
