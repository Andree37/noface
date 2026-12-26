//! The system calls noface makes, under Linux's names. On Linux (the devices, and the
//! tests on GitHub) they are Linux's own, made directly, exactly as before. Anywhere
//! else (a Mac running the tests) the same names go through the C library, and
//! report errors the way Linux does: as values in the top 4096 of the range, so
//! `os.failed` reads both alike. Only what noface uses is here.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const test_paths = @import("test_paths.zig");
const linux = std.os.linux;
const c = std.c;
const os = @import("os.zig");
const failed = os.failed;

pub const is_linux = builtin.os.tag == .linux;

const portable = @import("calls_portable.zig");

const chosen = if (is_linux) linux else portable;

pub const open = chosen.open;
pub const close = chosen.close;
pub const read = chosen.read;
pub const write = chosen.write;
pub const pread = chosen.pread;
pub const pwrite = chosen.pwrite;
pub const off_t = chosen.off_t;
pub const SEEK = chosen.SEEK;
/// 32-bit Linux seeks with llseek; 64-bit Linux has only lseek, which is wide enough.
pub const llseek = if (!is_linux or builtin.target.ptrBitWidth() == 32) chosen.llseek else lseek64;

/// The lseek call under llseek's signature, for 64-bit Linux.
// usize: Linux's syscall ABI
fn lseek64(fd: i32, offset: u64, result: *linux.off_t, whence: usize) usize {
    assert(whence == SEEK.SET or whence == SEEK.CUR or whence == SEEK.END);
    const rc = linux.lseek(fd, @bitCast(offset), @intCast(whence));
    if (failed(rc)) return rc;
    result.* = @intCast(rc);
    assert(result.* >= 0); // An offset is never before the file's start
    return 0;
}
pub const mmap = chosen.mmap;
pub const munmap = chosen.munmap;
pub const timespec = chosen.timespec;
pub const clock_gettime = chosen.clock_gettime;
pub const nanosleep = chosen.nanosleep;
pub const fork = chosen.fork;
pub const execve = chosen.execve;
pub const exit = chosen.exit;
pub const pipe2 = chosen.pipe2;
pub const dup = chosen.dup;
pub const dup2 = chosen.dup2;
pub const setpgid = chosen.setpgid;
pub const W = chosen.W;
pub const O = chosen.O;
pub const waitpid = chosen.waitpid;
pub const SIG = chosen.SIG;
pub const kill = chosen.kill;
pub const pollfd = chosen.pollfd;
pub const POLL = chosen.POLL;
pub const poll = chosen.poll;
pub const F = chosen.F;
pub const fcntl = chosen.fcntl;

/// Makes reads of `fd` return at once when nothing's there, instead of waiting: false
/// when it couldn't be (its flags unread, or not set).
pub fn set_nonblocking(fd: i32) bool {
    assert(fd >= 0);
    const flags = fcntl(fd, F.GETFL, 0);
    if (failed(flags)) return false; // Unknown flags aren't set over
    const nonblocking: u32 = if (is_linux)
        @bitCast(linux.O{ .NONBLOCK = true })
    else
        @bitCast(std.c.O{ .NONBLOCK = true });
    assert(nonblocking != 0);
    return !failed(fcntl(fd, F.SETFL, flags | nonblocking));
}
pub const unlink = chosen.unlink;
pub const rename = chosen.rename;
pub const fsync = chosen.fsync;
pub const symlink = chosen.symlink;
pub const mkdir = chosen.mkdir;
pub const getpid = chosen.getpid;
pub const getuid = chosen.getuid;
pub const ioctl = chosen.ioctl;
pub const Sigaction = chosen.Sigaction;
pub const sigaction = chosen.sigaction;

/// The signals a thread blocks, as `block_signals` hands them back to restore.
pub const SignalMask = if (is_linux) linux.sigset_t else portable.SignalMask;

/// Blocks every signal on the calling thread alone but the faults its own code raises
/// (`faults`), and returns those it blocked before, for `restore_signals`. A thread
/// started meanwhile starts with them blocked, as a new thread takes its starter's: for
/// a thread that must never be cut short, from its first instruction, a signal then
/// going to a thread that takes it (the main one, which handles it). A fault is the
/// faulting thread's alone, and blocked the kernel ends the process with no handler
/// run, so no crash report: it's left to the handler.
pub const block_signals = if (is_linux) block_signals_linux else portable.block_signals;

/// Sets the calling thread's blocked signals back to `before`, as `block_signals`
/// returned them.
pub const restore_signals = if (is_linux) restore_signals_linux else portable.restore_signals;

/// A write to a pipe nobody reads fails with an error from then on, rather than ending
/// the process: for a program whose printing is only to be seen, by a reader that may
/// go away before it's done.
pub const ignore_broken_pipe = if (is_linux)
    ignore_broken_pipe_linux
else
    portable.ignore_broken_pipe;

fn ignore_broken_pipe_linux() void {
    var action = std.mem.zeroes(linux.Sigaction);
    action.handler = .{ .handler = linux.SIG.IGN };
    const rc = linux.sigaction(linux.SIG.PIPE, &action, null);
    assert(!failed(rc)); // PIPE may be ignored, and the action is a valid one
}

/// The signals a thread's own code raises, at the instruction that faults: a bad
/// address, a mapped file cut short under it, a bad instruction, a division, a trap.
const faults = [_]linux.SIG{ .SEGV, .BUS, .ILL, .FPE, .TRAP };

fn block_signals_linux() SignalMask {
    var all = linux.sigfillset();
    for (faults) |fault| linux.sigdelset(&all, fault);
    var before = linux.sigemptyset();
    const rc = linux.sigprocmask(linux.SIG.BLOCK, &all, &before);
    assert(!failed(rc)); // A full set, of the kernel's own size: never refused
    return before;
}

fn restore_signals_linux(before: SignalMask) void {
    const rc = linux.sigprocmask(linux.SIG.SETMASK, &before, null);
    assert(!failed(rc)); // A set the kernel gave: never refused
}

/// Sleeps while `word` holds `expected`, until a `futex_wake` on it: the caller looks
/// again, as a wake may come for nothing. Linux's futex; elsewhere the C library's own.
pub const futex_wait = if (is_linux) futex_wait_linux else portable.futex_wait;

/// Wakes every thread sleeping on `word` in `futex_wait`.
pub const futex_wake = if (is_linux) futex_wake_linux else portable.futex_wake;

fn futex_wait_linux(word: *const std.atomic.Value(u32), expected: u32) void {
    const op: linux.FUTEX_OP = .{ .cmd = .WAIT, .private = true };
    // Ignored: woken, the word changed before it slept, or a signal: the caller looks
    // again whichever it was
    _ = linux.futex_4arg(&word.raw, op, expected, null);
}

fn futex_wake_linux(word: *const std.atomic.Value(u32)) void {
    const op: linux.FUTEX_OP = .{ .cmd = .WAKE, .private = true };
    const woken = linux.futex_3arg(&word.raw, op, std.math.maxInt(i32));
    assert(!failed(woken)); // A word of this process's own, always there
}

pub const Facts = portable.Facts;

/// The size and change time of the file open on `fd`, or null if it can't be read.
pub const facts = if (is_linux) facts_linux else portable.facts;

/// The size and change time of the file at `path`, or null if it isn't there: read
/// without opening it, which on the user drive's FUSE file system costs a round trip.
pub const facts_at = if (is_linux) facts_at_linux else portable.facts_at;

fn facts_linux(fd: i32) ?Facts {
    assert(fd >= 0);
    return statx_facts(fd, "", linux.AT.EMPTY_PATH);
}

fn facts_at_linux(path: [*:0]const u8) ?Facts {
    assert(path[0] != 0);
    return statx_facts(linux.AT.FDCWD, path, 0);
}

/// Read with statx, which the kernel lays out the same on every architecture (Linux
/// 4.11 and later; the Kindle runs 5.15), so nothing here depends on which one.
fn statx_facts(fd: i32, path: [*:0]const u8, flags: u32) ?Facts {
    var st: linux.Statx = undefined;
    const mask: linux.STATX = .{ .SIZE = true, .MTIME = true, .INO = true };
    const rc = linux.statx(fd, path, flags, mask, &st);
    if (failed(rc)) return null;
    const result: Facts = .{
        .size = st.size,
        .modified_s = st.mtime.sec,
        .modified_ns = st.mtime.nsec,
        .inode = st.ino,
    };
    assert(result.size == st.size);
    return result;
}

test "a file's size and change time" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "facts");
    const rc = open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expect(!failed(rc));
    const fd: i32 = @intCast(rc);
    defer _ = unlink(path);
    defer _ = close(fd);
    try std.testing.expectEqual(@as(usize, 5), write(fd, "hello", 5));
    const got = facts(fd) orelse return error.NoFacts;
    try std.testing.expectEqual(@as(u64, 5), got.size);
    try std.testing.expectEqual(got, facts_at(path) orelse return error.NoFacts);
    // Written just now: within a day of the clock, whatever the file system's rounding
    var now: timespec = undefined;
    _ = clock_gettime(.REALTIME, &now);
    try std.testing.expect(@abs(got.modified_s - now.sec) < 86400);
}

/// The most names read from one folder. noface's folders hold far fewer: a folder
/// with more is listed only this far.
const entries_max = 1 << 20;

/// How much of a folder `each_entry` listed: all of it; none or part, for a reason that
/// lasts while the folder stays so (`unreadable`: gone, not a folder, not noface's to
/// read, or more names than are read); or part, for one that passes (`cut_short`: out
/// of descriptors or memory, the drive failing), to be listed again.
pub const Listing = enum { whole, unreadable, cut_short };

/// What a folder's open or read failing with `errno` says of its listing: only its
/// being gone, not a folder, or not noface's to read lasts.
pub fn listing_after(errno: std.posix.E) Listing {
    const result: Listing = switch (errno) {
        .ACCES, .NOTDIR, .NOENT => .unreadable,
        else => .cut_short,
    };
    assert(result != .whole); // A failure lists nothing whole
    return result;
}

test "a folder gone, not one, or not readable is unreadable; one that ran out is cut short" {
    try std.testing.expectEqual(Listing.unreadable, listing_after(.ACCES));
    try std.testing.expectEqual(Listing.unreadable, listing_after(.NOTDIR));
    try std.testing.expectEqual(Listing.unreadable, listing_after(.NOENT));
    // Out of descriptors, memory, or the drive failing: to be listed again
    try std.testing.expectEqual(Listing.cut_short, listing_after(.MFILE));
    try std.testing.expectEqual(Listing.cut_short, listing_after(.NFILE));
    try std.testing.expectEqual(Listing.cut_short, listing_after(.NOMEM));
    try std.testing.expectEqual(Listing.cut_short, listing_after(.IO));
    try std.testing.expectEqual(Listing.cut_short, listing_after(.INTR));
    // As the system says them, through each way it can fail to list
    const Nothing = struct {
        fn entry(_: *u32, _: []const u8, _: bool) void {}
    };
    var unused: u32 = 0;
    const missing = each_entry("/nonexistent-noface-folder", &unused, Nothing.entry);
    try std.testing.expectEqual(Listing.unreadable, missing);
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "listing");
    const rc = open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expect(!failed(rc));
    _ = close(@intCast(rc));
    defer _ = unlink(path);
    try std.testing.expectEqual(Listing.unreadable, each_entry(path, &unused, Nothing.entry));
    try std.testing.expectEqual(Listing.whole, each_entry("/tmp", &unused, Nothing.entry));
}

/// The names in a folder, each passed to `each` with whether it's a folder (without
/// "." and ".."). Linux reads them with getdents64; elsewhere the C library's readdir.
/// How much was listed (`Listing`): a caller that acts on what's missing from a folder
/// must not take one not listed whole for empty.
pub fn each_entry(
    dir: [*:0]const u8,
    context: anytype,
    comptime each: fn (@TypeOf(context), []const u8, bool) void,
) Listing {
    assert(dir[0] != 0);
    // `each` keeps what it's given through the context, so it must point somewhere
    comptime assert(@typeInfo(@TypeOf(context)) == .pointer);
    if (is_linux) return each_entry_linux(dir, context, each);
    return each_entry_libc(dir, context, each);
}

/// A struct linux_dirent64, as getdents64 writes them: its inode (u64), offset (i64),
/// record length (u16), type (u8), then its name.
const dirent_reclen_at = 16;
const dirent_type_at = 18;
const dirent_name_at = 19;
/// A folder's type in a dirent (DT_DIR), on Linux and the C libraries alike.
const dirent_type_folder = 4;
/// What one getdents64 call reads into: many names, at least one.
const dirents_bytes = 4096;

comptime {
    assert(dirent_name_at == dirent_type_at + 1);
    assert(dirent_type_at == dirent_reclen_at + 2);
}

fn each_entry_linux(
    dir: [*:0]const u8,
    context: anytype,
    comptime each: fn (@TypeOf(context), []const u8, bool) void,
) Listing {
    comptime assert(is_linux);
    assert(dir[0] != 0);
    const rc = linux.open(dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (failed(rc)) return listing_after(os.errno_of(rc));
    const fd: i32 = @intCast(rc);
    // Ignored: only read
    defer _ = linux.close(fd);
    var buffer: [dirents_bytes]u8 align(8) = undefined;
    // Each read gives at least one name, so this many reads list every name allowed
    for (0..entries_max) |_| {
        const got = linux.getdents64(fd, &buffer, buffer.len);
        if (got == 0) return .whole; // The end: every name passed on
        if (failed(got)) return listing_after(os.errno_of(got));
        assert(got <= buffer.len);
        // A record the kernel wrote damaged: read again, it may not be
        if (!each_entry_linux_records(buffer[0..got], context, each)) return .cut_short;
    }
    return .unreadable; // More names than are read, at every listing
}

/// Passes on each name in what getdents64 read. False when a record is damaged.
fn each_entry_linux_records(
    records: []const u8,
    context: anytype,
    comptime each: fn (@TypeOf(context), []const u8, bool) void,
) bool {
    assert(records.len > 0);
    assert(records.len <= dirents_bytes);
    var at: u32 = 0;
    while (at < records.len) {
        if (at + dirent_name_at > records.len) return false;
        const record_len = std.mem.readInt(u16, records[at + dirent_reclen_at ..][0..2], .little);
        if (record_len < dirent_name_at or at + record_len > records.len) return false;
        const is_dir = records[at + dirent_type_at] == dirent_type_folder;
        const name = std.mem.sliceTo(records[at + dirent_name_at .. at + record_len], 0);
        at += record_len;
        if (is_listed(name)) each(context, name, is_dir);
    }
    assert(at == records.len);
    return true;
}

fn each_entry_libc(
    dir: [*:0]const u8,
    context: anytype,
    comptime each: fn (@TypeOf(context), []const u8, bool) void,
) Listing {
    comptime assert(!is_linux);
    assert(dir[0] != 0);
    const stream = c.opendir(dir) orelse return listing_after(c_errno());
    // Ignored: only read from: a close that fails loses nothing
    defer _ = c.closedir(stream);
    for (0..entries_max) |_| {
        // Its end and an error both read as none: told apart by errno, cleared first
        std.c._errno().* = 0;
        const entry = c.readdir(stream) orelse {
            // Not the whole listing: why says whether it lasts
            if (std.c._errno().* != 0) return listing_after(c_errno());
            break;
        };
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
        if (is_listed(name)) each(context, name, entry.type == dirent_type_folder);
    } else return .unreadable; // More names than are read, at every listing
    return .whole;
}

/// The C library's errno, as the system's error.
fn c_errno() std.posix.E {
    const number = std.c._errno().*;
    assert(number > 0); // Set by the call that failed
    const Number = @typeInfo(std.posix.E).@"enum".tag_type;
    return @fromBackingInt(@intCast(@as(Number, @intCast(number))));
}

/// Whether a folder's entry is a name to pass on: not "." or "..".
fn is_listed(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".")) return false;
    if (std.mem.eql(u8, name, "..")) return false;
    return true;
}
