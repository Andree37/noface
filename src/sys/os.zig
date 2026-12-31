//! Small helpers over raw Linux syscalls, shared across the app.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("calls.zig");

const log = std.log.scoped(.os);

/// Raw syscalls return errors as values in the top 4096 of the range.
pub fn failed(rc: usize) bool {
    return rc > std.math.maxInt(usize) - 4096;
}

/// Whether a failed call says there's nothing at the path (ENOENT), unlike a file that's
/// there but can't be read, which would be lost if taken for none and written over.
pub fn not_found(rc: usize) bool {
    return rc == not_found_rc;
}

/// Whether a failed call was cut short by a signal (EINTR), to be made again.
pub fn interrupted(rc: usize) bool {
    return rc == interrupted_rc;
}

/// The error a failed call reports: the system's own number, negated in its result,
/// as calls_portable reports it too.
pub fn errno_of(rc: usize) std.posix.E {
    assert(failed(rc));
    const negated: isize = @bitCast(rc);
    assert(negated < 0);
    const Number = @typeInfo(std.posix.E).@"enum".tag_type;
    return @fromBackingInt(@intCast(@as(Number, @intCast(-negated))));
}

const interrupted_rc: usize = @bitCast(-@as(isize, @backingInt(std.posix.E.INTR)));

const not_found_rc: usize = @bitCast(-@as(isize, @backingInt(std.posix.E.NOENT)));

/// The number of the error a failed call reports, for the log.
pub fn errno_number(rc: usize) u32 {
    return @backingInt(errno_of(rc));
}

/// Closes `fd`, a file only read or a pipe's end, whose closing can lose nothing: one
/// that fails is logged.
pub fn close(fd: i32) void {
    const rc = linux.close(fd);
    if (failed(rc)) log.info("descriptor {d} not closed: error {d}", .{ fd, errno_number(rc) });
}

/// Makes the folder at `path`, if it isn't there: one that can't be is logged.
pub fn make_folder(path: [*:0]const u8) void {
    assert(path[0] != 0);
    const rc = linux.mkdir(path, 0o755);
    if (!failed(rc) or errno_of(rc) == .EXIST) return;
    log.info("folder not made: {s}: error {d}", .{ path, errno_number(rc) });
}

/// Removes the file at `path`, if it's there: one left is logged.
pub fn remove(path: [*:0]const u8) void {
    assert(path[0] != 0);
    const rc = linux.unlink(path);
    if (!failed(rc) or not_found(rc)) return;
    log.info("not removed: {s}: error {d}", .{ path, errno_number(rc) });
}

/// Set, the clock tests run on, moved forward by them alone, so a wait takes no time:
/// what `now_us` and `boot_s` read, and `unix_time` counts from `fake_day_unix`.
pub var fake_us: ?u64 = null;

/// The day the test clock starts on, 15 Nov 2026 at 00:00 UTC, in seconds since 1970.
const fake_day_unix = 1_794_700_800;

comptime {
    assert(fake_day_unix % std.time.s_per_day == 0);
    assert(failed(not_found_rc));
    assert(failed(interrupted_rc));
}

/// Microseconds on the monotonic clock, which stops while the device sleeps.
pub fn now_us() u64 {
    if (fake_us) |t| return t;
    var time: linux.timespec = undefined;
    const rc = linux.clock_gettime(.MONOTONIC, &time);
    assert(!failed(rc));
    assert(time.nsec < std.time.ns_per_s);
    return @as(u64, @intCast(time.sec)) * std.time.us_per_s +
        @as(u64, @intCast(time.nsec)) / std.time.ns_per_us;
}

/// Seconds since the device booted, sleep included, on a clock nothing sets: what two
/// programs compare times by when the wall clock may be stepped between their looks.
pub fn boot_s() u64 {
    if (fake_us) |t| return t / std.time.us_per_s;
    var time: linux.timespec = undefined;
    const rc = linux.clock_gettime(.BOOTTIME, &time);
    assert(!failed(rc));
    assert(time.sec >= 0);
    return @intCast(time.sec);
}

/// Seconds since 1970, for dates people see and that survive a restart.
pub fn unix_time() u64 {
    if (fake_us) |t| {
        const fake_unix = fake_day_unix + t / std.time.us_per_s;
        assert(fake_unix >= fake_day_unix);
        return fake_unix;
    }
    var time: linux.timespec = undefined;
    const rc = linux.clock_gettime(.REALTIME, &time);
    assert(!failed(rc));
    return @intCast(time.sec);
}

/// Sleeps `duration_ms`, or till a signal.
pub fn sleep_ms(duration_ms: u64) void {
    if (fake_us) |*t| {
        t.* += duration_ms * std.time.us_per_ms;
        return;
    }
    const wait = linux.timespec{
        .sec = @intCast(duration_ms / std.time.ms_per_s),
        .nsec = @intCast((duration_ms % std.time.ms_per_s) * std.time.ns_per_ms),
    };
    assert(wait.nsec >= 0);
    assert(wait.nsec < std.time.ns_per_s);
    const rc = linux.nanosleep(&wait, null);
    if (!failed(rc) or interrupted(rc)) return;
    log.info("slept no {d} ms: error {d}", .{ duration_ms, errno_number(rc) });
}

test "error codes are told from results: a count, a descriptor, nothing" {
    const first_error: usize = @bitCast(-@as(isize, @backingInt(std.posix.E.PERM)));
    try std.testing.expect(failed(first_error));
    try std.testing.expect(!failed(3));
    try std.testing.expect(!failed(0));
}

test "a path there that can't be opened is told from none there" {
    const loop: usize = @bitCast(-@as(isize, @backingInt(std.posix.E.LOOP)));
    try std.testing.expect(failed(loop));
    try std.testing.expect(!not_found(loop));
    try std.testing.expect(!not_found(3));
    try std.testing.expectEqual(@backingInt(std.posix.E.LOOP), errno_number(loop));
}

test "the test clock starts at midnight on 15 Nov 2026" {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = fake_day_unix };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    try std.testing.expectEqual(@as(u16, 2026), year_day.year);
    try std.testing.expectEqual(@as(u4, 11), month_day.month.numeric());
    try std.testing.expectEqual(@as(u5, 15), month_day.day_index + 1);
    try std.testing.expectEqual(@as(u64, 0), epoch.getDaySeconds().secs);
}
