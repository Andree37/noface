//! Running other programs, with a deadline so a stuck one can't freeze the reader.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.process);
const linux = @import("calls.zig");
const os = @import("os.zig");
const failed = os.failed;

pub const Child = struct { pid: i32, out: i32 };

/// Set by the scenario tests: no program is started at all, and `answer` says what it
/// would have printed (null for "didn't run"). The self-test runs on the reader's own
/// device, and must never change it: no airplane mode, no sync, no catalog export.
pub const Fake = struct {
    ctx: *anyopaque,
    answer: *const fn (ctx: *anyopaque, argv: []const []const u8, out: []u8) ?u32,
    /// A device file's contents (sysfs.zig), into `out`; null for none there.
    read: *const fn (ctx: *anyopaque, path: []const u8, out: []u8) ?u32,
    /// The file that stands for the device's own at a path, one followed as it grows
    /// (`device_file`); null for none there.
    file: *const fn (ctx: *anyopaque, path: []const u8) ?[:0]const u8,
    /// The names in a device folder (sysfs.zig): none there gives none.
    list: *const fn (ctx: *anyopaque, dir: []const u8) []const []const u8,
    /// A program `spawn` would have started (a watcher, a helper): none starts. The
    /// exit code it came to at once, as a fetch from the scenario's web does; null for
    /// one that would have kept running, which `spawn` gives as not started.
    spawned: *const fn (ctx: *anyopaque, argv: []const []const u8) ?u32,
};
pub var fake: ?Fake = null;

/// Where the device's own file at `path` is to be read: there, or, under the scenario
/// tests' fake, in the file standing for it; null where the fake has none.
pub fn device_file(path: [:0]const u8) ?[:0]const u8 {
    assert(path[0] == '/');
    const f = fake orelse return path;
    const standing = f.file(f.ctx, path) orelse return null;
    assert(standing[0] == '/');
    return standing;
}

/// The children the fake ran to their end at once, each its exit code till `exited`
/// reads it, by its number less `fake_pid_first`: as many as are looked at in turn.
var fake_exits: [fake_children_max]?u32 = @splat(null);
var fake_next: u32 = 0;
const fake_children_max = 8;
/// The first number a fake child is given, past any real process's.
const fake_pid_first: i32 = 1 << 30;

/// A child the fake ran to its end with exit `code`: a number of its own, its output
/// none, read by `exited` and `stop` as a real one's would be.
fn fake_child(code: u32) Child {
    const index = fake_next % fake_children_max;
    fake_next += 1;
    fake_exits[index] = code;
    const child: Child = .{ .pid = fake_pid_first + @as(i32, @intCast(index)), .out = -1 };
    assert(child.pid >= fake_pid_first);
    return child;
}

/// The fake child `pid`'s slot.
fn fake_index(pid: i32) u32 {
    assert(pid >= fake_pid_first);
    const index: u32 = @intCast(pid - fake_pid_first);
    assert(index < fake_children_max);
    return index;
}

/// The most arguments a fake is shown; a command with more is cut short.
const fake_arguments_max = 12;

/// The most commands `run_all` runs at once.
const run_all_commands_max = 16;

/// Room for what the fake answers a command `start` makes, never read: a set's answer.
const fake_answer_bytes = 32;

/// How often a child that hasn't exited is looked at again.
const reap_poll_ms = 5;

/// Longest any command may take. A stuck call to the device's own software (a service
/// or its database) must not freeze the reader.
const command_timeout_ms = 15_000;

comptime {
    assert(reap_poll_ms < command_timeout_ms);
}

fn answer_fake(f: Fake, argv: [*:null]const ?[*:0]const u8, out: []u8) ?u32 {
    assert(argv[0] != null); // A command names its program
    var arguments: [fake_arguments_max][]const u8 = undefined;
    const printed = f.answer(f.ctx, fake_arguments(argv, &arguments), out);
    if (printed) |count| assert(count <= out.len); // A fake prints into `out` too
    return printed;
}

/// `argv` as the fake is shown it, in `into`: at most `fake_arguments_max` of them.
fn fake_arguments(
    argv: [*:null]const ?[*:0]const u8,
    into: *[fake_arguments_max][]const u8,
) []const []const u8 {
    assert(argv[0] != null); // A command names its program
    var count: u32 = 0;
    for (into, 0..) |*argument, index| {
        const text = argv[index] orelse break;
        argument.* = std.mem.sliceTo(text, 0);
        count += 1;
    }
    assert(count > 0);
    return into[0..count];
}

/// Starts a command whose answer isn't waited for: its child, to reap with `exited` or
/// end with `stop`. Under the scenario tests' fake it's answered at once, as `run_until`
/// is, so what it asked is recorded, and there's no child.
pub fn start(argv: [*:null]const ?[*:0]const u8) ?Child {
    assert(argv[0] != null); // A command names its program
    const f = fake orelse return spawn(argv);
    var unread: [fake_answer_bytes]u8 = undefined;
    _ = answer_fake(f, argv, &unread); // Its answer is never waited for
    return null;
}

/// Starts a program with its output on a pipe, in a process group of its own so
/// everything it starts can be killed together.
pub fn spawn(argv: [*:null]const ?[*:0]const u8) ?Child {
    assert(argv[0] != null); // A command names its program
    if (fake) |f| {
        // Watchers and helpers don't start under test: the fake is told what would have
        var arguments: [fake_arguments_max][]const u8 = undefined;
        const code = f.spawned(f.ctx, fake_arguments(argv, &arguments)) orelse return null;
        return fake_child(code);
    }
    var fds: [2]i32 = undefined;
    // Close-on-exec, so later children don't inherit this pipe. dup2 below clears it on
    // the child's own stdout.
    if (failed(linux.pipe2(&fds, .{ .CLOEXEC = true }))) return null;
    const pid = linux.fork();
    if (failed(pid)) {
        _ = linux.close(fds[0]); // Ignored: nothing was started: only the pipe to give back
        _ = linux.close(fds[1]); // Ignored: likewise
        return null;
    }
    if (pid == 0) spawn_child(argv, fds);
    _ = linux.close(fds[1]); // Ignored: the child's end: the child holds its own copy
    const child = Child{ .pid = @intCast(pid), .out = fds[0] };
    assert(child.pid > 0);
    assert(child.out >= 0);
    return child;
}

/// In the child: makes the pipe its output and runs the program, never returning.
fn spawn_child(argv: [*:null]const ?[*:0]const u8, fds: [2]i32) noreturn {
    assert(fds[0] >= 0);
    assert(fds[1] >= 0);
    // Each failure here shows as the program's failure, through its exit status.
    // Ignored: a group of its own only lets it be stopped with its children
    _ = linux.setpgid(0, 0);
    // Ignored: without its output, the parent reads nothing and says so
    _ = linux.dup2(fds[1], 1);
    // Ignored: the pipe's ends, copied above: the program needs neither
    _ = linux.close(fds[0]);
    // Ignored: as above
    _ = linux.close(fds[1]);
    const envp = [_:null]?[*:0]const u8{};
    _ = linux.execve(argv[0].?, argv, &envp); // Ignored: returns only on failure
    linux.exit(127);
}

/// Runs a command, collecting what it prints. Null when it can't start or runs too long,
/// in which case it is killed.
pub fn run(argv: [*:null]const ?[*:0]const u8, out: []u8) ?u32 {
    assert(argv[0] != null);
    const printed = run_until(argv, out, os.now_us() + command_timeout_ms * 1000);
    if (printed) |count| assert(count <= out.len);
    return printed;
}

/// Like `run`, but must be done by `deadline` (microseconds on the monotonic clock).
pub fn run_until(argv: [*:null]const ?[*:0]const u8, out: []u8, deadline: u64) ?u32 {
    assert(argv[0] != null);
    assert(out.len <= std.math.maxInt(u32)); // A command's output is read into a small buffer
    if (fake) |f| return answer_fake(f, argv, out);
    if (os.now_us() >= deadline) return null;
    const child = spawn(argv) orelse return null;
    var total: u32 = 0; // Bytes read into `out`
    // Bounded by the deadline, and by `out`, which each read fills further
    while (total < out.len) {
        const now = os.now_us();
        if (now >= deadline) break;
        var ready = [_]linux.pollfd{.{ .fd = child.out, .events = linux.POLL.IN, .revents = 0 }};
        const waited = linux.poll(&ready, 1, @intCast((deadline - now) / 1000 + 1));
        if (failed(waited)) continue; // Interrupted by a signal
        if (waited == 0) break;
        const got = linux.read(child.out, out[total..].ptr, out.len - total);
        if (failed(got) or got == 0) break;
        total += @intCast(got); // At most what was left of `out`
        assert(total <= out.len);
    }
    // Closing first means a child with more to say gets SIGPIPE instead of blocking.
    _ = linux.close(child.out); // Ignored: our end of the pipe: nothing to do if it fails
    if (wait_until(child.pid, deadline) == null) {
        log.info("command timed out: {s}", .{std.mem.sliceTo(argv[0].?, 0)});
        return null;
    }
    return total;
}

/// Runs several commands at once, collecting what each prints into its own buffer:
/// together they take about as long as the slowest, not the sum. `lens[i]` is how much
/// command i printed, or null when it didn't start or wasn't done by `deadline`.
pub fn run_all(
    argvs: []const [*:null]const ?[*:0]const u8,
    outs: [][]u8,
    lens: []?u32,
    deadline: u64,
) void {
    var batch: Batch = undefined;
    batch.start(argvs, outs, lens, deadline);
    // Bounded by the deadline: each step waits for output till then, or it's all in
    while (batch.step(deadline)) {}
    batch.finish();
}

/// Several commands run at once, what each prints collected a step at a time
/// (`step`), so a caller with other work can look at them now and then instead of
/// waiting: `run_all` waits through the steps. The outputs and lengths are the
/// caller's, lent to the batch from `start` to `finish`.
pub const Batch = struct {
    children: [run_all_commands_max]?Child = @splat(null),
    open: [run_all_commands_max]bool = @splat(false),
    count: u32 = 0,
    outs: [][]u8 = &.{},
    lens: []?u32 = &.{},
    deadline: u64 = 0,

    /// Every command of `argvs` started, printing into `outs`, how much in `lens`, by
    /// `deadline`; under the scenario tests' fake, each answered at once.
    pub fn start(
        b: *Batch,
        argvs: []const [*:null]const ?[*:0]const u8,
        outs: [][]u8,
        lens: []?u32,
        deadline: u64,
    ) void {
        assert(argvs.len <= run_all_commands_max);
        assert(outs.len == argvs.len);
        assert(lens.len == argvs.len);
        b.* = .{ .count = @intCast(argvs.len), .outs = outs, .lens = lens, .deadline = deadline };
        if (fake) |f| {
            for (argvs, outs, lens) |argv, out, *len| len.* = answer_fake(f, argv, out);
            return; // Nothing started, nothing open: done
        }
        for (argvs, 0..) |argv, index| {
            lens[index] = null;
            b.children[index] = spawn(argv);
            if (b.children[index] != null) {
                b.open[index] = true;
                lens[index] = 0;
            }
        }
    }

    /// What's been printed read, waiting for more until `wait_until_us` at most (now,
    /// for a look that never waits): true while any command may print more before the
    /// deadline, false once all are done printing or time has run out. What was printed by
    /// then is read, however long after it's looked at.
    pub fn step(b: *Batch, wait_until_us: u64) bool {
        assert(b.count <= run_all_commands_max);
        const until = @min(wait_until_us, b.deadline);
        const n = b.count;
        var read = run_all_read(b.children[0..n], b.open[0..n], b.outs, b.lens, until);
        // And all that's there with it, its end too. Bounded: each pass that read took some
        // of the room left in the buffers, or closed one
        while (read) read = run_all_read(b.children[0..n], b.open[0..n], b.outs, b.lens, 0);
        const printing = std.mem.indexOfScalar(bool, b.open[0..n], true) != null;
        return printing and os.now_us() < b.deadline;
    }

    /// Every command reaped, one still running killed, so none is left behind: a
    /// command not done printing, or not ended, by the deadline counts as unread.
    pub fn finish(b: *Batch) void {
        for (0..b.count) |index| {
            const child = b.children[index] orelse continue;
            _ = linux.close(child.out); // Ignored: our end of the pipe: nothing to do if it fails
            // Reaped whether or not it finished printing: one still running at the deadline
            // is killed here, so none is left behind as a zombie
            const reaped = wait_until(child.pid, b.deadline) != null;
            if (b.open[index] or !reaped) b.lens[index] = null; // Not finished in time
            if (b.lens[index]) |count| assert(count <= b.outs[index].len);
        }
        b.count = 0;
    }
};

/// One command run beside other work: started, then looked at now and then without
/// waiting for it (`look`). What it prints goes in a buffer of its own, lent to the
/// command, so it stays where it is from `begin` until it has ended.
pub const Running = struct {
    out: [printed_bytes_max]u8,
    outs: [1][]u8,
    lengths: [1]?u32,
    batch: Batch,

    /// The most kept of what it prints.
    const printed_bytes_max = 512;

    /// How it ended: done, with what it printed, or not started or not done in time, and
    /// ended here.
    pub const Ended = union(enum) { printed: []const u8, failed };

    /// Starts `argv`, to be done by `deadline`.
    pub fn begin(r: *Running, argv: [*:null]const ?[*:0]const u8, deadline: u64) void {
        assert(argv[0] != null); // A command names its program
        r.outs = .{&r.out};
        r.batch.start(&.{argv}, &r.outs, &r.lengths, deadline);
        assert(r.batch.count == 1);
    }

    /// How it ended; null while it's under way, never once its deadline has passed. What
    /// it printed is this one's, till it begins another.
    pub fn look(r: *Running) ?Ended {
        assert(r.batch.count == 1); // Begun, and not ended yet
        if (r.batch.step(os.now_us())) return null;
        r.batch.finish();
        assert(r.batch.count == 0);
        const printed = r.lengths[0] orelse return .failed;
        return .{ .printed = r.out[0..printed] };
    }
};

/// Reads once what the commands still `open` have printed, waited for till `until`:
/// whether there was any, or an end.
fn run_all_read(
    children: []const ?Child,
    open: []bool,
    outs: [][]u8,
    lens: []?u32,
    until: u64,
) bool {
    assert(children.len <= run_all_commands_max);
    assert(open.len == children.len);
    var fds: [run_all_commands_max]linux.pollfd = undefined;
    var which: [run_all_commands_max]u32 = undefined;
    var fds_count: u32 = 0;
    for (children, open, 0..) |child, is_open, index| {
        if (!is_open) continue;
        fds[fds_count] = .{ .fd = child.?.out, .events = linux.POLL.IN, .revents = 0 };
        which[fds_count] = @intCast(index);
        fds_count += 1;
    }
    if (fds_count == 0) return false;
    // Waited for till `until`, rounded up to the poll's milliseconds; not at all once
    // it's passed, which a look that never waits asks
    const now = os.now_us();
    const wait_ms: i32 = if (until > now) @intCast((until - now) / 1000 + 1) else 0;
    const waited = linux.poll(&fds, fds_count, wait_ms);
    if (failed(waited)) return false; // Interrupted by a signal: looked at again by the caller
    if (waited == 0) return false;
    for (fds[0..fds_count], which[0..fds_count]) |f, index| {
        if (f.revents == 0) continue;
        const buffer = outs[index][lens[index].?..];
        const got = if (buffer.len == 0) 0 else linux.read(f.fd, buffer.ptr, buffer.len);
        if (failed(got) or got == 0) {
            open[index] = false;
            continue;
        }
        lens[index] = lens[index].? + @as(u32, @intCast(got)); // At most the buffer left
        assert(lens[index].? <= outs[index].len);
    }
    return true;
}

/// Waits for a child to end until `deadline` (microseconds, monotonic): its exit code,
/// or null when it ran out of time and was killed, with its group (for `sh -c`, the
/// stuck program is the shell's child), and reaped.
pub fn wait_until(pid: i32, deadline: u64) ?u32 {
    assert(pid > 0); // So -pid is its group, not every process
    var status: i32 = 0;
    // A look first, even past the deadline, so a child already done counts as done;
    // then one look every few milliseconds until the deadline
    const now = os.now_us();
    const looks: u64 = (deadline -| now) / (reap_poll_ms * 1000) + 1;
    const looks_max: u32 = @intCast(@min(looks, std.math.maxInt(u32)));
    for (0..looks_max) |look| {
        const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
        if (rc == @as(u32, @intCast(pid))) return exit_code(@bitCast(status));
        if (failed(rc)) return null; // Not our child, or gone already: nothing to wait for
        if (look + 1 < looks_max) os.sleep_ms(reap_poll_ms);
    }
    _ = linux.kill(-pid, linux.SIG.KILL); // Ignored: not a group's leader: no such group
    _ = linux.kill(pid, linux.SIG.KILL); // Ignored: gone already: nothing to stop
    _ = linux.waitpid(pid, &status, 0); // Ignored: reaped, whatever its status
    return null;
}

/// The status a shell's `$?` gives for a wait status: the exit code, or 128 plus the
/// signal that ended it.
pub fn exit_code(status: u32) u32 {
    // The low seven bits are the signal that ended it, on Linux and elsewhere alike
    const ended_itself = linux.W.IFEXITED(status);
    const code: u32 = if (ended_itself) linux.W.EXITSTATUS(status) else 128 + (status & 0x7f);
    assert(code < 256);
    return code;
}

/// The code given for a child that can't be asked about (not ours, or reaped already),
/// past any a shell's `$?` gives.
pub const lost_code: u32 = 256;

/// A spawned child's state, without waiting: null while it runs, then its exit code as
/// a shell's `$?` gives it (`exit_code`), 0 for a clean exit, or `lost_code`. Reaps it
/// once it's done.
pub fn exited(pid: i32) ?u32 {
    assert(pid > 0);
    if (fake != null and pid >= fake_pid_first) {
        const index = fake_index(pid);
        const code = fake_exits[index] orelse return lost_code;
        fake_exits[index] = null; // Reaped
        return code;
    }
    var status: i32 = 0;
    const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
    if (rc == 0) return null;
    if (failed(rc)) return lost_code;
    assert(rc == @as(u32, @intCast(pid))); // The child asked about
    const code = exit_code(@bitCast(status));
    assert(code < lost_code);
    return code;
}

/// Stops a spawned child and everything it started, and reaps it.
pub fn stop(pid: i32) void {
    assert(pid > 0); // So -pid is its group, not every process
    if (fake != null and pid >= fake_pid_first) {
        fake_exits[fake_index(pid)] = null; // Ended already, as the fake ran it
        return;
    }
    _ = linux.kill(-pid, linux.SIG.KILL); // Ignored: already gone: then there's nothing to stop
    // And the child itself, in case it hadn't made its group yet: the wait below must
    // never be for a child still running
    _ = linux.kill(pid, linux.SIG.KILL); // Ignored: already gone, with its group: nothing to do
    // Reaped, whatever its status, though a signal cut the wait short: noface's own
    // stop signals are caught without restarting calls
    var status: i32 = 0;
    for (0..stop_waits_max) |_| {
        if (!os.interrupted(linux.waitpid(pid, &status, 0))) break;
    }
}

/// Waits `stop` makes again after a signal cut one short: a signal each, which only
/// noface's stop and a few others send.
const stop_waits_max = 8;

/// How long `survives` lets a check run before it's called a failure.
const survives_timeout_ms = 5_000;

/// Runs `check(ctx)` in a child process and says whether it returned true there. For
/// trying something that could crash (a font file of unknown quality, say): only the
/// child dies. Under the scenario tests' fake, it runs here instead.
pub fn survives(ctx: anytype, comptime check: fn (@TypeOf(ctx)) bool) bool {
    return survives_within(ctx, check, survives_timeout_ms);
}

/// `survives`, with a check that runs longer than `timeout_ms` killed and a failure.
fn survives_within(
    ctx: anytype,
    comptime check: fn (@TypeOf(ctx)) bool,
    timeout_ms: u32,
) bool {
    assert(timeout_ms > reap_poll_ms);
    assert(timeout_ms <= command_timeout_ms);
    if (fake != null) return check(ctx);
    const pid = linux.fork();
    if (failed(pid)) return false;
    if (pid == 0) {
        _ = linux.setpgid(0, 0); // Ignored: its own group, so stop() ends whatever it starts too
        linux.exit(if (check(ctx)) 0 else 1);
    }
    assert(pid <= std.math.maxInt(i32)); // A process id
    const deadline = os.now_us() + @as(u64, timeout_ms) * 1000;
    while (os.now_us() < deadline) {
        if (exited(@intCast(pid))) |code| return code == 0;
        os.sleep_ms(reap_poll_ms);
    }
    stop(@intCast(pid));
    return false;
}

test "a check that crashes only ends its child" {
    const ok = struct {
        fn check(_: void) bool {
            return true;
        }
    }.check;
    const crashes = struct {
        fn check(_: void) bool {
            _ = linux.close(2); // Crash quietly: no stack trace in the test output
            const p: ?*volatile u8 = null;
            return p.?.* == 0; // A read through nothing, as a damaged font can cause
        }
    }.check;
    try std.testing.expect(survives({}, ok));
    try std.testing.expect(!survives({}, crashes));
}

test "a command still printing at the deadline is killed and reaped" {
    var status: i32 = 0;
    // No child of this test process is left over from another test
    try std.testing.expect(failed(linux.waitpid(-1, &status, linux.W.NOHANG)));
    const argvs = [_][*:null]const ?[*:0]const u8{
        &.{ "/bin/sleep", "5" },
        &.{ "/bin/echo", "done" },
    };
    var buffers: [2][16]u8 = undefined;
    var outs = [_][]u8{ &buffers[0], &buffers[1] };
    var lens: [2]?u32 = undefined;
    const started = os.now_us();
    run_all(&argvs, &outs, &lens, started + 300 * 1000);
    try std.testing.expect(os.now_us() - started < 2_000_000);
    try std.testing.expectEqual(@as(?u32, null), lens[0]);
    try std.testing.expectEqualStrings("done\n", buffers[1][0..lens[1].?]);
    // The sleeper is gone, not left running or as a zombie
    try std.testing.expect(failed(linux.waitpid(-1, &status, linux.W.NOHANG)));
}

test "a command run beside is looked at without waiting, and ended at its deadline" {
    var running: Running = undefined;
    const says = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "echo done" };
    running.begin(&says, os.now_us() + 10 * std.time.us_per_s);
    const said = for (0..10_000) |_| {
        if (running.look()) |ended| break ended;
        os.sleep_ms(1);
    } else return error.NeverEnded;
    try std.testing.expectEqualStrings("done\n", said.printed);
    // Done in its time, but looked at long after it
    running.begin(&says, os.now_us() + 5 * std.time.us_per_s);
    os.sleep_ms(6 * std.time.ms_per_s);
    try std.testing.expectEqualStrings("done\n", running.look().?.printed);
    // One that hangs: each look comes back at once, till its time is over
    const hangs = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "sleep 60" };
    const deadline = os.now_us() + 200 * std.time.us_per_ms;
    running.begin(&hangs, deadline);
    const looked_us = os.now_us();
    const none: ?Running.Ended = null;
    if (looked_us < deadline) try std.testing.expectEqual(none, running.look());
    os.sleep_ms(200);
    try std.testing.expectEqual(Running.Ended.failed, running.look().?);
    try std.testing.expect(os.now_us() < looked_us + 30 * std.time.us_per_s);
}

test "a check that hangs is ended at its deadline" {
    const hangs = struct {
        fn check(_: void) bool {
            os.sleep_ms(3_000);
            return true;
        }
    }.check;
    const started = os.now_us();
    try std.testing.expect(!survives_within({}, hangs, 200));
    try std.testing.expect(os.now_us() - started < 1_500_000);
    var status: i32 = 0;
    try std.testing.expect(failed(linux.waitpid(-1, &status, linux.W.NOHANG))); // Reaped
}

test "a child started is reaped once it's done, or stopped, and none is left behind" {
    const done = start(&.{ "/bin/sh", "-c", "exit 0" }) orelse return error.NotStarted;
    defer _ = linux.close(done.out); // Ignored: our end of its pipe, never read
    // Looked at until it's ended, as the input loop looks at the last nudge
    for (0..command_timeout_ms / reap_poll_ms) |_| {
        if (exited(done.pid)) |code| {
            try std.testing.expectEqual(@as(u32, 0), code);
            break;
        }
        os.sleep_ms(reap_poll_ms);
    } else return error.NeverEnded;
    const stuck = start(&.{ "/bin/sleep", "10" }) orelse return error.NotStarted;
    defer _ = linux.close(stuck.out); // Ignored: as above
    try std.testing.expectEqual(@as(?u32, null), exited(stuck.pid));
    stop(stuck.pid);
    // Every child reaped: nothing left to wait for
    var status: i32 = 0;
    try std.testing.expect(os.failed(linux.waitpid(-1, &status, linux.W.NOHANG)));
}
