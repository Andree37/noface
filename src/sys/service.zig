//! What the launcher (src/launch.zig) needs from Linux beyond what the app uses: leaving
//! its caller behind, starting a program with its output in a file, waking for signals,
//! and finding processes by name, as busybox's `killall` and `pidof` do. Linux only, so
//! only the pure helpers here are tested on a computer.
const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const os = @import("os.zig");
const calls = @import("calls.zig");
const file = @import("file.zig");

const process = @import("process.zig");
const pipe_bytes = @import("wake_pipe.zig").pipe_bytes;

const log = std.log.scoped(.service);
const failed = os.failed;

pub const Side = enum { parent, child };

/// The most processes looked at by name: a device runs a couple of hundred.
const processes_max = 4096;
/// How much of a process's command line is read: its program and first arguments.
const cmdline_bytes_max = 1024;
/// The kernel keeps a process's name to 15 characters (`comm`).
const comm_length_max = 15;

comptime {
    assert(cmdline_bytes_max > comm_length_max);
}

/// Forks. The child leaves its caller's session and terminal, reads nothing, and appends
/// what it writes to `log_path`. The parent carries on as the caller.
pub fn detach(log_path: [*:0]const u8) !Side {
    assert(log_path[0] == '/');
    const pid = linux.fork();
    if (failed(pid)) return error.ForkFailed;
    if (pid != 0) return .parent;
    if (failed(linux.setsid())) log.info("still in its caller's session", .{});
    redirect(0, "/dev/null", false);
    redirect(1, log_path, true);
    redirect(2, log_path, true);
    assert(linux.getpid() > 0);
    return .child;
}

/// Points `target` (0, 1 or 2) at `path`: read, or appended to. Falls back to
/// /dev/null, as the caller's, a pipe it may close, would end this on its next write.
fn redirect(target: i32, path: [*:0]const u8, append: bool) void {
    assert(target >= 0);
    assert(target <= 2);
    const flags: linux.O = if (append)
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }
    else
        .{ .ACCMODE = .RDONLY };
    var rc = linux.open(path, flags, 0o644);
    if (failed(rc)) rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (failed(rc)) {
        log.info("{d} still its caller's: {s} not opened", .{ target, path });
        return;
    }
    const fd: i32 = @intCast(rc);
    if (fd == target) return;
    if (failed(linux.dup2(fd, target))) log.info("{d} still its caller's", .{target});
    os.close(fd);
}

/// Starts `argv` with `envp`, its output appended to (or written over) the file at
/// `output`, its errors too when `errors_too`. Null when it couldn't be started.
pub fn spawn_to_file(
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    output: [*:0]const u8,
    how: enum { append, replace },
    errors_too: bool,
) ?i32 {
    assert(argv[0] != null);
    assert(output[0] == '/');
    const flags: linux.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = how == .append,
        .TRUNC = how == .replace,
        .CLOEXEC = true,
    };
    const opened = linux.open(output, flags, 0o644);
    if (failed(opened)) return null;
    const fd: i32 = @intCast(opened);
    const pid = linux.fork();
    if (pid == 0) {
        keep_as(fd, 1);
        if (errors_too) keep_as(fd, 2);
        process.become(argv, envp);
    }
    os.close(fd);
    if (failed(pid)) return null;
    assert(pid > 0);
    assert(pid <= std.math.maxInt(i32));
    return @intCast(pid);
}

/// Makes `target` the file open on `fd`, left open as the program starts: a copy dup2
/// makes is, and the file itself is only once it's no longer closed on exec.
fn keep_as(fd: i32, target: i32) void {
    assert(fd >= 0);
    assert(target == 1 or target == 2);
    const no_flags = 0;
    const kept = if (fd == target)
        linux.fcntl(target, linux.F.SETFD, no_flags)
    else
        linux.dup2(fd, target);
    if (failed(kept)) log.info("a program's {d} isn't in its file", .{target});
}

/// The pipe a caught signal writes a byte to and `wait_for_wake` polls, so one arriving
/// just before a wait still ends it: null when it couldn't be made.
var wake_pipe: ?[2]i32 = null;
/// Set by a signal whose byte couldn't be written, so the next wait doesn't sleep.
var wake_unwritten = std.atomic.Value(bool).init(false);
/// Whether signals are caught, from `listen_for_signals` on.
var listening = false;
/// Set by INT, TERM or HUP; read and cleared by `take_stop_request`.
var stop_requested = std.atomic.Value(bool).init(false);

fn on_signal(signal: linux.SIG) callconv(.c) void {
    if (signal != .CHLD) stop_requested.store(true, .release);
    const pipe = wake_pipe orelse return;
    const byte = [1]u8{0};
    if (failed(linux.write(pipe[1], &byte, 1))) wake_unwritten.store(true, .release);
}

/// Catches INT, TERM and HUP (a request to stop) and CHLD (a child ended), for
/// `take_stop_request`, and `wait_for_wake` too when true: false without a wake-up pipe.
pub fn listen_for_signals() bool {
    assert(!listening);
    assert(wake_pipe == null);
    var pipe: [2]i32 = undefined;
    const piped = !failed(linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }));
    if (piped) wake_pipe = pipe;
    var action = std.mem.zeroes(linux.Sigaction);
    action.handler = .{ .handler = on_signal };
    action.flags = linux.SA.NOCLDSTOP | linux.SA.RESTART;
    for ([_]linux.SIG{ .CHLD, .INT, .TERM, .HUP }) |signal| {
        const rc = linux.sigaction(signal, &action, null);
        assert(!failed(rc));
    }
    listening = true;
    return piped;
}

/// Whether a request to stop is kept for `take_stop_request`, rather than ending this.
pub fn stop_requests_kept() bool {
    return listening;
}

/// Waits up to `timeout_ms` for a signal, then empties the wake-up pipe.
pub fn wait_for_wake(timeout_ms: u32) void {
    const pipe = wake_pipe.?;
    assert(timeout_ms <= std.math.maxInt(i32));
    var fds = [_]linux.pollfd{.{ .fd = pipe[0], .events = linux.POLL.IN, .revents = 0 }};
    const wait_ms = if (wake_unwritten.swap(false, .acq_rel)) 0 else timeout_ms;
    const timed_out = linux.poll(&fds, 1, @intCast(wait_ms)) == 0;
    if (timed_out) return;
    var drain: [64]u8 = undefined;
    const reads_when_full = pipe_bytes / drain.len;
    for (0..reads_when_full) |_| {
        const got = linux.read(pipe[0], &drain, drain.len);
        const empty = failed(got) or got < drain.len;
        if (empty) break;
    }
}

/// Whether a stop was asked for since the last look.
pub fn take_stop_request() bool {
    return stop_requested.swap(false, .acq_rel);
}

/// Whether a process is the program `name`: its kernel name (`comm`, cut to 15
/// characters) or the last part of its first argument, as busybox's killall decides.
pub fn is_named(comm: []const u8, cmdline: []const u8, name: []const u8) bool {
    assert(name.len > 0);
    assert(std.mem.indexOfScalar(u8, name, '/') == null);
    const short = name[0..@min(name.len, comm_length_max)];
    if (std.mem.eql(u8, std.mem.trimEnd(u8, comm, "\n"), short)) return true;
    const program = std.mem.sliceTo(cmdline, 0);
    const slash = std.mem.lastIndexOfScalar(u8, program, '/');
    const base = if (slash) |at| program[at + 1 ..] else program;
    return std.mem.eql(u8, base, name);
}

/// The process ids listed in /proc, apart from our own.
const Pids = struct {
    ids: [processes_max]i32 = undefined,
    count: u32 = 0,
    own: i32,

    fn add(pids: *Pids, name: []const u8, is_dir: bool) void {
        assert(pids.count <= processes_max);
        if (!is_dir or pids.count == processes_max) return;
        const id = std.fmt.parseInt(i32, name, 10) catch return;
        if (id <= 0 or id == pids.own) return;
        pids.ids[pids.count] = id;
        pids.count += 1;
    }
};

/// A process's command line, its arguments split by zero bytes, as much as fits.
pub fn read_cmdline(pid: i32, buffer: []u8) []const u8 {
    assert(pid > 0);
    assert(buffer.len > 0);
    var path_buffer: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/cmdline", .{pid}, 0) catch
        return "";
    return file.read_system(path, buffer);
}

/// Calls `each(context, pid, cmdline)` for every running process named `name`, but
/// this one. Returns how many there were.
pub fn each_named(
    name: []const u8,
    context: anytype,
    comptime each: fn (@TypeOf(context), i32, []const u8) void,
) u32 {
    assert(name.len > 0);
    var pids: Pids = .{ .own = linux.getpid() };
    const listing = calls.each_entry("/proc", &pids, Pids.add);
    if (listing != .whole) log.info("/proc only partly listed, for {s}", .{name});
    var found: u32 = 0;
    for (pids.ids[0..pids.count]) |pid| {
        var comm_buffer: [32]u8 = undefined;
        var path_buffer: [32]u8 = undefined;
        const comm_path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/comm", .{pid}, 0) catch
            continue;
        const comm = file.read_system(comm_path, &comm_buffer);
        var cmdline_buffer: [cmdline_bytes_max]u8 = undefined;
        const cmdline = read_cmdline(pid, &cmdline_buffer);
        if (!is_named(comm, cmdline, name)) continue;
        each(context, pid, cmdline);
        found += 1;
    }
    assert(found <= pids.count);
    return found;
}

/// Sends `signal` to every process named `name`, as `killall -SIGNAL name`.
pub fn signal_named(name: []const u8, signal: linux.SIG) u32 {
    assert(name.len > 0);
    const send = struct {
        fn send(wanted: *const linux.SIG, pid: i32, _: []const u8) void {
            assert(pid > 0);
            const rc = linux.kill(pid, wanted.*);
            if (!failed(rc)) return;
            const ended_since = os.errno_of(rc) == .SRCH;
            if (ended_since) return;
            log.info("{d} not signalled: error {d}", .{ pid, os.errno_number(rc) });
        }
    }.send;
    const count = each_named(name, &signal, send);
    assert(count <= processes_max);
    return count;
}

test "processes are found by their kernel name or their program's, never an argument's" {
    try std.testing.expect(is_named("awesome\n", "awesome\x00-c\x00x", "awesome"));
    try std.testing.expect(is_named("x\n", "/usr/bin/jobman\x00", "jobman"));
    try std.testing.expect(is_named("lipc-wait-event\n", "", "lipc-wait-event"));
    try std.testing.expect(!is_named("awesome-x\n", "/bin/awesome-x\x00", "awesome"));
    try std.testing.expect(!is_named("sh\n", "sh\x00/mnt/us/awesome\x00", "awesome"));
}
