//! The heartbeat: noface writes the time to a file in RAM while its loop turns, and the
//! launcher's watchdog (supervisor.zig) reads it, ending a noface whose beat has gone
//! stale with the device awake. Both sides' timing and the stamp's format are here, so
//! a change to one side can't end a healthy noface mid-book.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("file.zig");
const os = @import("os.zig");
const calls = @import("calls.zig");
const test_paths = @import("test_paths.zig");
const paths = @import("paths.zig");

/// Where the beat is written: in RAM, as a write every beat to the user drive would wear
/// it for nothing.
pub const path = paths.heartbeat;
/// How often noface beats. The stamp is whole seconds, so the timing is too.
pub const every_s = 30;
/// A beat older than this, with the device awake, means noface is stuck.
pub const stale_s = 120;

/// Beats that may be late (a long layout) before noface is called stuck.
const beats_late_max = 3;
/// Every digit of a time, and its newline.
const stamp_bytes_max = std.fmt.count("{d}\n", .{std.math.maxInt(u64)});

comptime {
    assert(stale_s >= (1 + beats_late_max) * every_s);
    assert(std.mem.startsWith(u8, path, "/tmp/"));
}

/// Writes the beat at `at`: the time now, by the boot clock, which nothing sets. One that
/// can't be written is a beat missed, for the watchdog to judge.
pub fn beat_to(at: [*:0]const u8) void {
    var stamp: [stamp_bytes_max]u8 = undefined;
    const digits = std.fmt.printInt(&stamp, os.boot_s(), 10, .lower, .{});
    assert(digits > 0);
    assert(digits < stamp.len);
    stamp[digits] = '\n';
    _ = file.write_small(at, stamp[0 .. digits + 1]);
}

/// Beats at `at` if the last beat, at `last_us` on the monotonic clock, was a beat's
/// interval ago: the loop's cadence, and a long job's, which keeps its own `last_us`.
pub fn beat_when_due(at: [*:0]const u8, last_us: *u64) void {
    const now = os.now_us();
    if (now <= last_us.* + every_s * std.time.us_per_s) return;
    last_us.* = now;
    beat_to(at);
}

/// The beats of a long job: where they're written, null in the tests, and when the last was,
/// or the job began.
pub const Beats = struct {
    at: ?[*:0]const u8,
    last_us: u64,

    pub fn start(at: ?[*:0]const u8) Beats {
        return .{ .at = at, .last_us = os.now_us() };
    }

    /// Beats if the last beat was a beat's interval ago.
    pub fn when_due(beats: *Beats) void {
        if (beats.at) |at| beat_when_due(at, &beats.last_us);
    }
};

/// One look by the watchdog: whether the beat at `at` is stale.
pub fn stale_at(at: [*:0]const u8) bool {
    assert(at[0] == '/');
    var beat_buffer: [32]u8 = undefined;
    const beat = file.read_system(at, &beat_buffer);
    assert(beat.len <= beat_buffer.len);
    return stuck(os.boot_s(), beat);
}

/// Whether noface's last beat (seconds on the boot clock, as text; none reads as 0) is
/// over `stale_s` before `now`, on that clock too.
pub fn stuck(now: u64, beat_text: []const u8) bool {
    const trimmed = std.mem.trim(u8, beat_text, " \n");
    const beat = std.fmt.parseInt(u64, trimmed, 10) catch 0;
    return now -| beat > stale_s;
}

test "noface is stuck only once its beat is past stale" {
    try std.testing.expect(!stuck(1000, "900\n"));
    try std.testing.expect(!stuck(1000, std.fmt.comptimePrint("{d}\n", .{1000 - stale_s})));
    try std.testing.expect(stuck(1000, std.fmt.comptimePrint("{d}\n", .{1000 - stale_s - 1})));
    try std.testing.expect(stuck(1000, ""));
}

test "a beat of this second, or by an older noface's wall clock, is no sign of being stuck" {
    try std.testing.expect(!stuck(1000, "1000\n"));
    const wall_clock_beat = "1794700800\n";
    try std.testing.expect(!stuck(1000, wall_clock_beat));
}

test "a beat isn't stale when the network steps the wall clock, only once its boot clock is" {
    var path_buffer: [64]u8 = undefined;
    const at = try test_paths.file_path(&path_buffer, "beat-stepped");
    defer _ = calls.unlink(at);
    const clock_was = os.fake_us;
    defer os.fake_us = clock_was;
    os.fake_us = 1000 * std.time.us_per_s;
    beat_to(at);
    os.fake_us.? += std.time.us_per_s;
    const wall_clock_past_stale = os.unix_time() > os.boot_s() + stale_s;
    try std.testing.expect(wall_clock_past_stale);
    try std.testing.expect(!stale_at(at));
    var stamp_buffer: [24]u8 = undefined;
    const stamp = file.read_system(at, &stamp_buffer);
    const beat_s = try std.fmt.parseInt(u64, stamp[0 .. stamp.len - 1], 10);
    try std.testing.expectEqual(os.boot_s() - 1, beat_s);
    os.fake_us.? += stale_s * std.time.us_per_s;
    try std.testing.expect(stale_at(at));
}

test "a long job beats once a beat's interval has passed since its start or its last beat" {
    var path_buffer: [64]u8 = undefined;
    const at = try test_paths.file_path(&path_buffer, "beat");
    defer _ = calls.unlink(at);
    const clock_was = os.fake_us;
    defer os.fake_us = clock_was;
    os.fake_us = 1000;
    var last_us: u64 = os.now_us();
    beat_when_due(at, &last_us);
    try std.testing.expect(!file.exists(at));
    os.fake_us.? += every_s * std.time.us_per_s + 1;
    beat_when_due(at, &last_us);
    try std.testing.expect(file.exists(at));
    try std.testing.expectEqual(os.fake_us.?, last_us);
    var stamp_buffer: [24]u8 = undefined;
    const stamp = file.read_system(at, &stamp_buffer);
    const beat_s = try std.fmt.parseInt(u64, stamp[0 .. stamp.len - 1], 10);
    try std.testing.expectEqual(os.boot_s(), beat_s);
    os.remove(at);
    beat_when_due(at, &last_us);
    try std.testing.expect(!file.exists(at));
}
