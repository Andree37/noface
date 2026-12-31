//! Runs noface and watches it: pauses the device's own screens, starts noface with its
//! output in noface.log, ends it if it hangs with the device awake (its heartbeat stale),
//! and puts the device's screens back however it ends. The launcher (src/launch.zig) runs
//! this in a process of its own, so nothing that happens to noface can stop it.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
const log = std.log.scoped(.supervisor);
const own_paths = @import("../sys/paths.zig");
const heartbeat = @import("../sys/heartbeat.zig");
const power = @import("../model/power.zig");
const process = @import("../sys/process.zig");
const service = @import("../sys/service.zig");
const calls = @import("../sys/calls.zig");
const linux = calls;
const file = @import("../sys/file.zig");
const os = @import("../sys/os.zig");

const failed = os.failed;
const Folders = own_paths.Folders;

/// The paths of a run, from its folders, made once as it starts.
const Paths = struct {
    buffers: [6][file.own_path_bytes_max]u8 = undefined,
    log: [:0]const u8 = "",
    log_old: [:0]const u8 = "",
    attempts: [:0]const u8 = "",
    library: [:0]const u8 = "",
    data: [:0]const u8 = "",
    /// `own_paths.test_documents_env`=<folder>: a test's books.
    documents_env: ?[:0]const u8 = null,

    fn make(p: *Paths, folders: Folders) !void {
        assert(folders.data.len > 0);
        const b = &p.buffers;
        const names = own_paths.data;
        p.log = try path_in(&b[0], folders.data, names.log);
        p.log_old = try path_in(&b[1], folders.data, names.log_old);
        p.attempts = try path_in(&b[2], folders.data, names.boot_attempts);
        p.library = try std.fmt.bufPrintSentinel(&b[3], "{s}", .{folders.library}, 0);
        p.data = try std.fmt.bufPrintSentinel(&b[4], "{s}", .{folders.data}, 0);
        if (folders.documents) |d| {
            const env = own_paths.test_documents_env ++ "={s}";
            p.documents_env = try std.fmt.bufPrintSentinel(&b[5], env, .{d}, 0);
        }
        assert(std.mem.startsWith(u8, p.log, folders.data));
    }
};

/// This run's paths: one run a process.
var run_paths: Paths = .{};

/// The command line noface reads with (src/main.zig): the program at `reader`, then
/// each argument by its name, and the null that ends it for execve.
fn reader_command(
    reader: [*:0]const u8,
    p: *const Paths,
) [own_paths.reader_args_count:null]?[*:0]const u8 {
    var argv: [own_paths.reader_args_count:null]?[*:0]const u8 = @splat(null);
    argv[0] = reader;
    for (std.enums.values(own_paths.ReaderArg)) |arg| {
        argv[@backingInt(arg)] = switch (arg) {
            .library => p.library,
            .data => p.data,
        };
    }
    for (argv) |given| assert(given != null);
    assert(argv[argv.len] == null);
    return argv;
}

/// The most variables kept from the launcher's environment for noface's.
const environment_max = 256;

/// Past this, the log starts over, keeping one old copy.
const log_bytes_max = 512 << 10;
/// Running this long, noface started well: the boot crash guard (boot_guard.zig) is reset.
const good_start_ms = 60_000;
/// How often the watchdog looks.
const watch_every_ms = 30_000;
/// Looks in a row, the device awake, that find the heartbeat stale before noface is ended:
/// one can land as the device wakes from a long lock, before noface has beaten again.
const stale_looks_max = 2;
/// The longest the watchdog waits for the device to say whether it's awake (the
/// family's `Power.awake_argv` asks it), as long as a device's services wait.
const power_check_ms = 3_000;
/// While that question is out, the loop looks for its answer this often.
const power_poll_ms = 50;
const exit_not_started = process.exit_not_started;

/// When the watchdog looks, and how long it waits for an answer. The test runs it faster.
const Timing = struct { good_start_ms: u32, watch_every_ms: u32, power_check_ms: u32 };
const timing_device: Timing = .{
    .good_start_ms = good_start_ms,
    .watch_every_ms = watch_every_ms,
    .power_check_ms = power_check_ms,
};

/// How long after its last beat a stuck noface is ended at the latest.
const stuck_ended_after_ms = heartbeat.stale_s * 1000 + stale_looks_max * watch_every_ms;
/// How soon after its start a noface that has never beaten, whose beat may read as stale
/// at once, can be ended: the look at a good start asks nothing.
const never_beaten_ended_after_ms = good_start_ms + stale_looks_max * watch_every_ms;

comptime {
    const looks_before_stale = heartbeat.stale_s * 1000 / watch_every_ms;
    assert(looks_before_stale >= 4);
    assert(good_start_ms > watch_every_ms);
    const answers_before_next_look = watch_every_ms / power_check_ms;
    assert(answers_before_next_look >= 4);
    assert(power_poll_ms < power_check_ms);
    assert(stale_looks_max > 1);
    assert(stuck_ended_after_ms <= 4 * std.time.ms_per_min);
    assert(never_beaten_ended_after_ms >= heartbeat.stale_s * 1000);
}

/// Runs noface, the program at `reader`, until it ends, and puts the device's screens
/// (`Home`) back, flashed by `flash`. Returns its exit code, as a shell's `$?` gives it.
pub fn run(
    comptime Home: type,
    comptime Power: type,
    reader: [*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    folders: Folders,
    flash: *const fn () void,
) u32 {
    assert(!Home.paused());
    run_paths.make(folders) catch return exit_not_started;
    const p = &run_paths;
    os.make_folder(p.data);
    const reader_argv = reader_command(reader, p);
    var environment: [environment_max + 2:null]?[*:0]const u8 = undefined;
    const reader_envp = with_documents(envp, p.documents_env, &environment);
    const listening = service.listen_for_signals();
    const a_stop_request_ends_noface_not_this = service.stop_requests_kept();
    assert(a_stop_request_ends_noface_not_this);
    Home.pause();
    rotate_log();
    const code = if (service.spawn_to_file(&reader_argv, reader_envp, p.log, .append, true)) |pid|
        watch(Power, heartbeat, pid, listening, timing_device, heartbeat.path)
    else
        exit_not_started;
    var line: [32]u8 = undefined;
    const said = std.fmt.bufPrint(&line, "exit code {d}\n", .{code}) catch "exit\n";
    file.append_file(p.log, said);
    const left_on_purpose = code == 0;
    if (left_on_purpose) os.remove(p.attempts);
    Home.restore(flash);
    assert(!Home.paused());
    return code;
}

/// `envp`, its first `environment_max` where there are more, with `documents_env` added
/// when it's set, into `out`: noface's environment.
fn with_documents(
    envp: [*:null]const ?[*:0]const u8,
    documents_env: ?[:0]const u8,
    out: *[environment_max + 2:null]?[*:0]const u8,
) [*:null]const ?[*:0]const u8 {
    const added = documents_env orelse return envp;
    var count: u32 = 0;
    while (envp[count]) |variable| : (count += 1) {
        if (count == environment_max) break;
        out[count] = variable;
    }
    out[count] = added.ptr;
    out[count + 1] = null;
    assert(count <= environment_max);
    return out;
}

/// Keeps the log small: once it passes `log_bytes_max` it starts over, keeping one old copy.
fn rotate_log() void {
    const size = file.size_of(run_paths.log);
    if (size <= log_bytes_max) return;
    if (failed(calls.rename(run_paths.log, run_paths.log_old))) {
        log.info("log: couldn't set aside {s}", .{run_paths.log});
    }
    assert(size > log_bytes_max);
}

/// Waits for noface to end, passing on a request to stop and running the watchdog on the
/// heartbeat at `beat_path`, as `Beat` reads it (heartbeat.zig). Returns its exit code.
fn watch(
    comptime Power: type,
    comptime Beat: type,
    pid: i32,
    listening: bool,
    timing: Timing,
    beat_path: [*:0]const u8,
) u32 {
    assert(pid > 0);
    assert(timing.power_check_ms < timing.watch_every_ms);
    var next_look_us = os.now_us() + @as(u64, timing.good_start_ms) * std.time.us_per_ms;
    var good_start_noted = false;
    var check: ?PowerCheck = null;
    var stale_looks: u32 = 0;
    var ended = process.exited(pid);
    while (ended == null) : (ended = process.exited(pid)) {
        if (service.take_stop_request()) process.signal(pid, .TERM);
        const now_us = os.now_us();
        if (check) |c| {
            const answer = c.answer(Power, now_us);
            if (answer != .waiting) {
                check = null;
                const stale_awake = answer == .awake and Beat.stale_at(beat_path);
                stale_looks = if (stale_awake) stale_looks + 1 else 0;
                if (stale_looks >= stale_looks_max) stop_stuck(pid);
            }
        }
        if (now_us >= next_look_us) {
            if (!good_start_noted) os.remove(run_paths.attempts);
            const last_answered = check == null;
            if (good_start_noted and last_answered) {
                const deadline_us = now_us + @as(u64, timing.power_check_ms) * 1000;
                check = PowerCheck.ask(Power.awake_argv, deadline_us);
            }
            good_start_noted = true;
            next_look_us = now_us + @as(u64, timing.watch_every_ms) * std.time.us_per_ms;
            continue;
        }
        const until_look_ms = (next_look_us - now_us) / 1000 + 1;
        var wait_ms: u32 = @intCast(@min(until_look_ms, timing.watch_every_ms));
        if (check != null) wait_ms = @min(wait_ms, power_poll_ms);
        if (listening) service.wait_for_wake(wait_ms) else os.sleep_ms(@min(wait_ms, 1000));
    }
    if (check) |c| c.give_up();
    const not_our_child = ended.? == process.lost_code;
    return if (not_our_child) exit_not_started else ended.?;
}

/// The watchdog's question to the device, running beside the supervisor's loop, so a slow
/// or stuck answer never holds up a stop request or noface's exit.
const PowerCheck = struct {
    child: process.Child,
    deadline_us: u64,

    const Answer = enum { waiting, awake, unknown };

    /// Starts asking, to be answered by `deadline_us`. Null when it can't start.
    fn ask(argv: [*:null]const ?[*:0]const u8, deadline_us: u64) ?PowerCheck {
        assert(argv[0] != null);
        assert(deadline_us > 0);
        const child = process.spawn(argv) orelse return null;
        return .{ .child = child, .deadline_us = deadline_us };
    }

    /// Whether the device has said it's awake, as `Power` reads its answer, without
    /// waiting. Once it isn't `waiting`, the check is over, its program and pipe gone.
    fn answer(c: PowerCheck, comptime Power: type, now_us: u64) Answer {
        assert(c.child.pid > 0);
        assert(c.child.out >= 0);
        if (process.exited(c.child.pid) == null) {
            if (now_us < c.deadline_us) return .waiting;
            c.give_up();
            return .unknown;
        }
        var said: [64]u8 = undefined;
        const out = c.child.out;
        var ready = [_]linux.pollfd{.{ .fd = out, .events = linux.POLL.IN, .revents = 0 }};
        const all_said_ms = 0;
        const waited = linux.poll(&ready, 1, all_said_ms);
        const got = if (failed(waited) or waited == 0) 0 else linux.read(out, &said, said.len);
        os.close(out);
        if (failed(got) or got == 0) return .unknown;
        const text = std.mem.trimEnd(u8, said[0..got], "\n");
        return if (Power.state_of(text) == power.PowerState.awake) .awake else .unknown;
    }

    /// Ends the question unanswered: its program stopped and reaped, its pipe closed.
    fn give_up(c: PowerCheck) void {
        assert(c.child.pid > 0);
        assert(c.child.out >= 0);
        process.stop(c.child.pid);
        os.close(c.child.out);
    }
};

/// Ends noface, found stuck by the watchdog.
fn stop_stuck(pid: i32) void {
    assert(pid > 0);
    const said = std.fmt.comptimePrint("watchdog: no heartbeat for {d} s, stopping noface\n", .{
        heartbeat.stale_s,
    });
    file.append_file(run_paths.log, said);
    process.signal(pid, .KILL);
}

/// A device for the watchdog's tests, asked by `argv`: "active" is awake, as its power
/// service says it, and anything else unknown.
fn TestPower(comptime argv: [*:null]const ?[*:0]const u8) type {
    return struct {
        pub const awake_argv: [*:null]const ?[*:0]const u8 = argv;
        pub fn state_of(text: []const u8) ?power.PowerState {
            return if (std.mem.eql(u8, text, "active")) .awake else null;
        }
    };
}

/// A noface for the watchdog's tests whose beat is stale at every look, as one missing
/// isn't on a machine up for less than `heartbeat.stale_s`: that reads as a beat at boot.
const NeverBeats = struct {
    pub fn stale_at(at: [*:0]const u8) bool {
        assert(at[0] == '/');
        return true;
    }
};

/// A noface for the watchdog's tests, running for `seconds`: its process.
fn test_noface(seconds: [*:0]const u8) !i32 {
    const child = process.spawn(&.{ "/bin/sleep", seconds }) orelse return error.NotStarted;
    os.close(child.out);
    try run_paths.make(.{ .data = "/tmp/noface-supervisor-test", .library = "/tmp/none" });
    return child.pid;
}

test "the watchdog's question, unanswered, never holds up noface's exit, and is ended" {
    const noface = try test_noface("1");
    const Hung = TestPower(&[_:null]?[*:0]const u8{ "/bin/sleep", "10" });
    const timing: Timing = .{ .good_start_ms = 10, .watch_every_ms = 100, .power_check_ms = 50 };
    const started = os.now_us();
    const code = watch(Hung, NeverBeats, noface, false, timing, "/tmp/noface-supervisor-none");
    try std.testing.expectEqual(@as(u32, 0), code);
    try std.testing.expect(os.now_us() - started < 1_800_000);
    var status: i32 = 0;
    const no_child_left = failed(linux.waitpid(-1, &status, linux.W.NOHANG));
    try std.testing.expect(no_child_left);
}

test "the watchdog ends a noface awake and without a heartbeat on its second look, not first" {
    const noface = try test_noface("10");
    const Awake = TestPower(&[_:null]?[*:0]const u8{ "/bin/echo", "active" });
    const timing: Timing = .{ .good_start_ms = 10, .watch_every_ms = 300, .power_check_ms = 100 };
    const started = os.now_us();
    const code = watch(Awake, NeverBeats, noface, false, timing, "/tmp/noface-supervisor-none");
    const took_us = os.now_us() - started;
    const killed = 128 + 9;
    try std.testing.expectEqual(@as(u32, killed), code);
    const second_look_us = 600_000;
    try std.testing.expect(took_us >= second_look_us);
    try std.testing.expect(took_us < 5_000_000);
}

test "noface's command line names every argument, and ends in the null execve reads to" {
    const p: Paths = .{ .library = "/l", .data = "/d" };
    const argv = reader_command("/r", &p);
    try std.testing.expectEqual(@as(usize, own_paths.reader_args_count), argv.len);
    const as_c: [*:null]const ?[*:0]const u8 = &argv;
    try std.testing.expectEqual(@as(?[*:0]const u8, null), as_c[own_paths.reader_args_count]);
    const data = argv[@backingInt(own_paths.ReaderArg.data)].?;
    try std.testing.expectEqualStrings("/d", std.mem.span(data));
}
