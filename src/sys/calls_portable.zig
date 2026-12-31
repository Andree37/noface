//! The system calls noface makes, on systems other than Linux: through the C library,
//! under Linux's names and signatures (std.os.linux), and reporting errors Linux's way,
//! so calls.zig can pick either set. A descriptor may be -1, for a device a computer
//! doesn't have.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const c = std.c;
const os = @import("os.zig");

const log = std.log.scoped(.calls);

comptime {
    if (builtin.os.tag != .linux) {
        assert(SEEK.SET == c.SEEK.SET);
        assert(SEEK.CUR == c.SEEK.CUR);
        assert(SEEK.END == c.SEEK.END);
        assert(W.NOHANG == c.W.NOHANG);
        for (@typeInfo(SIG).@"enum".field_names) |name| {
            assert(@backingInt(@field(SIG, name)) == @backingInt(@field(c.SIG, name)));
        }
    }
}

/// Linux reports an error as its number negated: a value in the top 4096 of the range.
const errno_max = 4095;
/// The most bytes a C call reads or writes at once: it returns their count signed.
const c_count_max = std.math.maxInt(isize);

/// A C result as Linux reports it: the value, or the negated errno wrapped around.
fn linux_result(rc: anytype) usize {
    if (rc >= 0) return @intCast(rc);
    const errno: u32 = @intCast(c._errno().*);
    assert(errno > 0);
    assert(errno <= errno_max);
    return @bitCast(-@as(isize, errno));
}

pub const ACCMODE = enum { RDONLY, WRONLY, RDWR };
pub const O = struct {
    ACCMODE: ACCMODE = .RDONLY,
    CREAT: bool = false,
    /// With CREAT: fails when the file is there.
    EXCL: bool = false,
    TRUNC: bool = false,
    APPEND: bool = false,
    CLOEXEC: bool = false,
    DIRECTORY: bool = false,
    NONBLOCK: bool = false,
};

fn c_flags(options: O) c.O {
    if (options.CREAT) assert(options.ACCMODE != .RDONLY);
    if (options.TRUNC) assert(options.ACCMODE != .RDONLY);
    if (options.EXCL) assert(options.CREAT);
    if (options.DIRECTORY) assert(options.ACCMODE == .RDONLY);
    var flags: c.O = .{};
    flags.ACCMODE = switch (options.ACCMODE) {
        .RDONLY => .RDONLY,
        .WRONLY => .WRONLY,
        .RDWR => .RDWR,
    };
    flags.CREAT = options.CREAT;
    flags.EXCL = options.EXCL;
    flags.TRUNC = options.TRUNC;
    flags.APPEND = options.APPEND;
    flags.CLOEXEC = options.CLOEXEC;
    flags.DIRECTORY = options.DIRECTORY;
    flags.NONBLOCK = options.NONBLOCK;
    return flags;
}

pub fn open(path: [*:0]const u8, flags: O, mode: u32) usize {
    assert(path[0] != 0);
    assert(mode <= 0o7777);
    if (!flags.CREAT) assert(mode == 0);
    return linux_result(c.open(path, c_flags(flags), @as(c.mode_t, @intCast(mode))));
}
pub fn close(fd: i32) usize {
    return linux_result(c.close(fd));
}
pub fn read(fd: i32, buffer: [*]u8, count: usize) usize {
    assert(count <= c_count_max);
    const rc = c.read(fd, buffer, count);
    assert(rc <= count);
    return linux_result(rc);
}
pub fn write(fd: i32, buffer: [*]const u8, count: usize) usize {
    assert(count <= c_count_max);
    const rc = c.write(fd, buffer, count);
    assert(rc <= count);
    return linux_result(rc);
}
pub fn pread(fd: i32, buffer: [*]u8, count: usize, offset: off_t) usize {
    assert(count <= c_count_max);
    assert(offset >= 0);
    return linux_result(c.pread(fd, buffer, count, offset));
}
pub fn pwrite(fd: i32, buffer: [*]const u8, count: usize, offset: off_t) usize {
    assert(count <= c_count_max);
    assert(offset >= 0);
    return linux_result(c.pwrite(fd, buffer, count, offset));
}
pub const off_t = i64;
pub const SEEK = struct {
    pub const SET = 0;
    pub const CUR = 1;
    pub const END = 2;
};
pub fn llseek(fd: i32, offset: u64, result: *off_t, whence: usize) usize {
    assert(whence == SEEK.SET or whence == SEEK.CUR or whence == SEEK.END);
    const rc = c.lseek(fd, @bitCast(offset), @intCast(whence));
    if (rc < 0) return linux_result(rc);
    result.* = rc;
    return 0;
}
pub const PROT = struct { READ: bool = false, WRITE: bool = false };
pub const MAP = struct { TYPE: enum { PRIVATE, SHARED } = .PRIVATE };
pub fn mmap(
    address: ?[*]u8,
    len: usize,
    protection: PROT,
    flags: MAP,
    fd: i32,
    offset: i64,
) usize {
    assert(address == null);
    assert(len > 0);
    assert(offset >= 0);
    var c_protection: c.PROT = .{};
    c_protection.READ = protection.READ;
    c_protection.WRITE = protection.WRITE;
    var c_map: c.MAP = .{ .TYPE = if (flags.TYPE == .PRIVATE) .PRIVATE else .SHARED };
    _ = &c_map;
    const mapped = c.mmap(@ptrCast(@alignCast(address)), len, c_protection, c_map, fd, offset);
    if (mapped == c.MAP_FAILED) return linux_result(@as(isize, -1));
    return @intFromPtr(mapped);
}
pub fn munmap(address: [*]const u8, len: usize) usize {
    assert(len > 0);
    assert(std.mem.isAligned(@intFromPtr(address), std.heap.page_size_min));
    return linux_result(c.munmap(@ptrCast(@alignCast(@constCast(address))), len));
}
pub const timespec = c.timespec;
pub const CLOCK = enum { MONOTONIC, BOOTTIME, REALTIME };
/// The clock that goes on through sleep, as Linux's BOOTTIME: a Mac's monotonic one does.
const clock_through_sleep = c.CLOCK.MONOTONIC;
pub fn clock_gettime(clock: CLOCK, time: *timespec) usize {
    const id = switch (clock) {
        .MONOTONIC => c.CLOCK.MONOTONIC,
        .BOOTTIME => clock_through_sleep,
        .REALTIME => c.CLOCK.REALTIME,
    };
    const result = linux_result(c.clock_gettime(id, time));
    if (result == 0) assert(time.sec >= 0);
    if (result == 0) assert(time.nsec >= 0);
    if (result == 0) assert(time.nsec < std.time.ns_per_s);
    return result;
}
pub fn nanosleep(request: *const timespec, remaining: ?*timespec) usize {
    assert(request.sec >= 0);
    assert(request.nsec >= 0);
    assert(request.nsec < std.time.ns_per_s);
    return linux_result(c.nanosleep(request, remaining));
}
pub fn fork() usize {
    return linux_result(c.fork());
}
pub fn execve(
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) usize {
    assert(path[0] != 0);
    assert(argv[0] != null);
    return linux_result(c.execve(path, argv, envp));
}
pub fn exit(code: i32) noreturn {
    assert(code >= 0);
    assert(code <= std.math.maxInt(u8));
    c._exit(code);
}
pub fn pipe2(fds: *[2]i32, flags: O) usize {
    assert(flags.ACCMODE == .RDONLY);
    assert(!flags.NONBLOCK);
    const rc = c.pipe(fds);
    if (rc < 0) return linux_result(rc);
    assert(fds[0] != fds[1]);
    if (flags.CLOEXEC) {
        for (fds) |fd| {
            const set = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            if (set == 0) continue;
            const failure = linux_result(set);
            for (fds) |end| os.close(end);
            return failure;
        }
    }
    return 0;
}
pub fn dup(fd: i32) usize {
    return linux_result(c.dup(fd));
}
pub fn dup2(old: i32, new: i32) usize {
    assert(new >= 0);
    return linux_result(c.dup2(old, new));
}
pub fn setpgid(pid: i32, pgid: i32) usize {
    assert(pid >= 0);
    assert(pgid >= 0);
    return linux_result(c.setpgid(pid, pgid));
}
pub const W = struct {
    pub const NOHANG = 1;
    /// Whether the process ended by exiting, which alone gives an `EXITSTATUS`.
    pub fn IFEXITED(status: u32) bool {
        return status & 0x7f == 0;
    }
    pub fn EXITSTATUS(status: u32) u8 {
        assert(IFEXITED(status));
        return @intCast((status >> 8) & 0xff);
    }
};
pub fn waitpid(pid: i32, status: *i32, flags: u32) usize {
    assert(pid != 0);
    assert(flags & ~@as(u32, W.NOHANG) == 0);
    var c_status: c_int = 0;
    const rc = c.waitpid(pid, &c_status, @intCast(flags));
    status.* = c_status;
    return linux_result(rc);
}
pub const SIG = enum(u32) { HUP = 1, INT = 2, KILL = 9, TERM = 15 };
pub fn kill(pid: i32, signal: SIG) usize {
    assert(pid != 0);
    assert(pid != -1);
    return linux_result(c.kill(pid, @fromBackingInt(@intCast(@backingInt(signal)))));
}
pub const pollfd = c.pollfd;
pub const POLL = struct {
    pub const IN = c.POLL.IN;
};
pub fn poll(fds: [*]pollfd, count: usize, timeout: i32) usize {
    const without_limit = -1;
    assert(count > 0);
    assert(timeout >= without_limit);
    return linux_result(c.poll(fds, @intCast(count), timeout));
}
pub const F = struct {
    pub const GETFL = c.F.GETFL;
    pub const SETFL = c.F.SETFL;
};
pub fn fcntl(fd: i32, command: i32, argument: usize) usize {
    assert(command == F.GETFL or command == F.SETFL);
    return linux_result(c.fcntl(fd, command, argument));
}
pub fn unlink(path: [*:0]const u8) usize {
    assert(path[0] != 0);
    return linux_result(c.unlink(path));
}
pub fn rename(old: [*:0]const u8, new: [*:0]const u8) usize {
    assert(old[0] != 0);
    assert(new[0] != 0);
    return linux_result(c.rename(old, new));
}
pub fn fsync(fd: i32) usize {
    return linux_result(c.fsync(fd));
}
pub fn symlink(existing: [*:0]const u8, new: [*:0]const u8) usize {
    assert(existing[0] != 0);
    assert(new[0] != 0);
    return linux_result(c.symlink(existing, new));
}
pub fn mkdir(path: [*:0]const u8, mode: u32) usize {
    assert(path[0] != 0);
    assert(mode <= 0o7777);
    return linux_result(c.mkdir(path, @intCast(mode)));
}
/// What noface reads of an open file: its size and when it last changed (calls.zig).
pub const Facts = struct {
    size: u64,
    modified_s: i64,
    /// Within its second, so two writes in one second still differ.
    modified_ns: u32 = 0,
};

/// The size and change time of the file open on `fd`, or null if it can't be read.
pub fn facts(fd: i32) ?Facts {
    assert(fd >= 0);
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0) return null;
    if (st.size < 0) return null;
    const mtime = st.mtime();
    const result: Facts = .{
        .size = @intCast(st.size),
        .modified_s = mtime.sec,
        .modified_ns = @intCast(mtime.nsec),
    };
    assert(result.size == st.size);
    return result;
}

/// The size and change time of the file at `path`, or null if it isn't there.
pub fn facts_at(path: [*:0]const u8) ?Facts {
    assert(path[0] != 0);
    var st: c.Stat = undefined;
    if (c.stat(path, &st) != 0) return null;
    if (st.size < 0) return null;
    const mtime = st.mtime();
    const result: Facts = .{
        .size = @intCast(st.size),
        .modified_s = mtime.sec,
        .modified_ns = @intCast(mtime.nsec),
    };
    assert(result.size == st.size);
    return result;
}

pub fn getpid() i32 {
    const pid = c.getpid();
    assert(pid > 0);
    return pid;
}

/// The user this process runs as: 0 for root.
pub fn getuid() u32 {
    return c.getuid();
}
pub fn ioctl(fd: i32, request: u32, argument: usize) usize {
    assert(request != 0);
    return linux_result(c.ioctl(fd, @intCast(request), argument));
}
/// Sleeps while `word` holds `expected`, until a `futex_wake` on it (Darwin's ulock, as
/// the standard library's own futex there): the caller looks again.
pub fn futex_wait(word: *const std.atomic.Value(u32), expected: u32) void {
    comptime assert(builtin.os.tag.isDarwin());
    const op: c.UL = .{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true };
    const without_limit = 0;
    const rc = c.__ulock_wait(op, &word.raw, expected, without_limit);
    if (rc >= 0) return;
    const reason: std.posix.E = @fromBackingInt(@intCast(-rc));
    const ended_early = reason == .INTR or reason == .FAULT;
    if (!ended_early) log.info("word not waited on: error {d}", .{-rc});
}

/// Wakes every thread sleeping on `word` in `futex_wait`.
pub fn futex_wake(word: *const std.atomic.Value(u32)) void {
    comptime assert(builtin.os.tag.isDarwin());
    const op: c.UL = .{ .op = .COMPARE_AND_WAIT, .WAKE_ALL = true, .NO_ERRNO = true };
    const rc = c.__ulock_wake(op, &word.raw, 0);
    if (rc >= 0) return;
    const none_asleep = @as(std.posix.E, @fromBackingInt(@intCast(-rc))) == .NOENT;
    if (!none_asleep) log.info("no thread woken: error {d}", .{-rc});
}
/// Only stopping signals are caught, so a plain handler is all there is.
pub const Sigaction = struct {
    handler: struct { handler: ?*const fn (i32) callconv(.c) void = null } = .{},
};
/// The signals a thread blocks (calls.zig `SignalMask`).
pub const SignalMask = c.sigset_t;

/// Blocks every signal on the calling thread alone but the faults its own code raises,
/// and returns those it blocked before (calls.zig `block_signals`).
pub fn block_signals() SignalMask {
    var all: c.sigset_t = std.math.maxInt(c.sigset_t);
    for ([_]c.SIG{ .SEGV, .BUS, .ILL, .FPE, .TRAP }) |fault| {
        const removed = c.sigdelset(&all, fault);
        assert(removed == 0);
    }
    var before: c.sigset_t = 0;
    const rc = c.pthread_sigmask(c.SIG.BLOCK, &all, &before);
    assert(rc == 0);
    return before;
}

/// Sets the calling thread's blocked signals back to `before` (calls.zig
/// `restore_signals`).
pub fn restore_signals(before: SignalMask) void {
    var replaced: c.sigset_t = 0;
    const rc = c.pthread_sigmask(c.SIG.SETMASK, &before, &replaced);
    assert(rc == 0);
}

/// Whether `mask` has `signal`.
pub fn has_signal(mask: *const SignalMask, signal: SIG) bool {
    const c_signal: c.SIG = @fromBackingInt(@intCast(@backingInt(signal)));
    const rc = c.sigismember(mask, c_signal);
    assert(rc == 0 or rc == 1);
    return rc == 1;
}

/// As calls.zig `ignore_broken_pipe` says.
pub fn ignore_broken_pipe() void {
    var c_action: c.Sigaction = std.mem.zeroes(c.Sigaction);
    c_action.handler = .{ .handler = c.SIG.IGN };
    const rc = c.sigaction(c.SIG.PIPE, &c_action, null);
    assert(rc == 0);
}

pub fn sigaction(signal: SIG, action: *const Sigaction, old: ?*Sigaction) usize {
    assert(old == null);
    assert(signal != .KILL);
    var c_action: c.Sigaction = std.mem.zeroes(c.Sigaction);
    c_action.handler = .{ .handler = action.handler.handler };
    const c_signal: c.SIG = @fromBackingInt(@intCast(@backingInt(signal)));
    return linux_result(c.sigaction(c_signal, &c_action, null));
}
