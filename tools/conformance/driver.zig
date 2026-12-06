//! Runs commands in child processes, several at once, each with a time limit: a test
//! file opened in a child of this program, or a download. A child that crashes or
//! hangs takes only its own test with it; the run goes on to the next.
const std = @import("std");
const core = @import("core");
const common = @import("common.zig");
const assert = std.debug.assert;

/// The most commands run at once, however many the computer could.
pub const workers_max = 32;
/// Progress is printed each time this many more commands have ended.
const progress_every = 25;
/// Most of what a child prints on its error output that's kept: a panic's message and
/// where it happened come first.
const stderr_kept_max = 16 << 10;

comptime {
    assert(workers_max > 0);
    assert(progress_every > 0);
}

pub const Job = struct {
    argv: []const []const u8,
    timeout_ms: u32,
    /// The folder it runs in, null for this one's.
    cwd: ?[]const u8 = null,
};

/// How a child ended: by itself (with its exit code), killed by a signal (a crash:
/// a panic aborts, a bad address faults), out of time (killed for it), or never
/// started.
pub const Ending = enum { exited, signalled, timed_out, not_started };

pub const Outcome = struct {
    ending: Ending = .not_started,
    /// The exit code, or the signal's number.
    code: u32 = 0,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    ms: u64 = 0,

    /// Whether it ran and exited with 0.
    pub fn succeeded(o: *const Outcome) bool {
        assert(o.stdout.len <= std.math.maxInt(u32));
        return o.ending == .exited and o.code == 0;
    }
};

/// What the workers share: the jobs, where each one's outcome goes, and counters.
const Shared = struct {
    ctx: *const common.Context,
    label: []const u8,
    jobs: []const Job,
    outcomes: []Outcome,
    next: std.atomic.Value(u32) = .init(0),
    done: std.atomic.Value(u32) = .init(0),
};

/// Runs every job, `ctx.workers` at a time, and puts how each ended in `outcomes`.
/// `label` names them in the progress printed.
pub fn run_all(
    ctx: *const common.Context,
    label: []const u8,
    jobs: []const Job,
    outcomes: []Outcome,
) !void {
    assert(jobs.len == outcomes.len);
    assert(ctx.workers > 0);
    if (jobs.len == 0) return;
    var shared: Shared = .{ .ctx = ctx, .label = label, .jobs = jobs, .outcomes = outcomes };
    var threads: [workers_max]std.Thread = undefined;
    const count = @min(@min(ctx.workers, workers_max), jobs.len);
    for (threads[0..count]) |*thread| thread.* = try std.Thread.spawn(.{}, work, .{&shared});
    for (threads[0..count]) |thread| thread.join();
    assert(shared.done.load(.monotonic) == jobs.len);
}

/// One worker: takes the next job not yet taken until none are left.
fn work(shared: *Shared) void {
    assert(shared.jobs.len == shared.outcomes.len);
    const total: u32 = @intCast(shared.jobs.len);
    for (0..total) |_| {
        const index = shared.next.fetchAdd(1, .monotonic);
        if (index >= total) return;
        shared.outcomes[index] = run_one(shared.ctx, &shared.jobs[index]);
        const done = shared.done.fetchAdd(1, .monotonic) + 1;
        if (done % progress_every == 0 or done == total) {
            std.debug.print("{s}: {d}/{d}\n", .{ shared.label, done, total });
        }
    }
}

/// Runs one job to its end or its time limit, collecting what it prints.
pub fn run_one(ctx: *const common.Context, job: *const Job) Outcome {
    assert(job.argv.len > 0);
    assert(job.timeout_ms > 0);
    const limit_ms: i64 = @as(i64, job.timeout_ms) * ctx.timeout_scale;
    const timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromMilliseconds(limit_ms), .clock = .awake },
    };
    const started = core.os.now_us();
    const result = std.process.run(ctx.gpa, ctx.io, .{
        .argv = job.argv,
        .cwd = if (job.cwd) |dir| .{ .path = dir } else .inherit,
        .timeout = timeout.toDeadline(ctx.io),
    }) catch |err| {
        const ending: Ending = if (err == error.Timeout) .timed_out else .not_started;
        const ms = (core.os.now_us() - started) / std.time.us_per_ms;
        return .{ .ending = ending, .stderr = @errorName(err), .ms = ms };
    };
    var outcome: Outcome = .{
        .stdout = result.stdout,
        .stderr = result.stderr[0..@min(result.stderr.len, stderr_kept_max)],
        .ms = (core.os.now_us() - started) / std.time.us_per_ms,
    };
    switch (result.term) {
        .exited => |code| outcome = with_ending(outcome, .exited, code),
        .signal, .stopped => |signal| {
            outcome = with_ending(outcome, .signalled, @backingInt(signal));
        },
        .unknown => |status| outcome = with_ending(outcome, .signalled, status),
    }
    assert(outcome.ending != .not_started);
    return outcome;
}

fn with_ending(outcome: Outcome, ending: Ending, code: u32) Outcome {
    var ended = outcome;
    ended.ending = ending;
    ended.code = code;
    return ended;
}

/// Runs a command that must succeed, here and now, printing what it said when it
/// didn't: a step of the downloads.
pub fn must(ctx: *const common.Context, job: Job) !void {
    assert(job.argv.len > 0);
    assert(job.timeout_ms > 0);
    const outcome = run_one(ctx, &job);
    if (outcome.succeeded()) return;
    std.debug.print("failed ({t} {d}): {s}\n{s}\n", .{
        outcome.ending, outcome.code, job.argv[0], outcome.stderr,
    });
    return error.CommandFailed;
}

/// Where a crash happened, read from the trace Zig prints as a child dies: its message
/// (a panic's, or the fault's), and the first frame in noface's own code.
pub const Crash = struct {
    why: []const u8 = "",
    /// The file under src/, its line and column.
    at: []const u8 = "",
    function: []const u8 = "",

    pub fn of_stderr(stderr: []const u8) Crash {
        assert(stderr.len <= std.math.maxInt(u32));
        var crash: Crash = .{};
        var lines = std.mem.splitScalar(u8, stderr, '\n');
        for (0..stderr_kept_max) |_| {
            const line = lines.next() orelse break;
            if (crash.why.len == 0 and says_why(line)) crash.why = line;
            if (crash.at.len == 0 and in_noface(line)) crash = with_frame(crash, line);
        }
        assert(crash.why.len <= stderr.len);
        return crash;
    }

    fn says_why(line: []const u8) bool {
        const marks = [_][]const u8{
            "panic:",              "Segmentation fault",  "Bus error",
            "Illegal instruction", "reached unreachable", "integer overflow",
        };
        for (marks) |mark| {
            if (std.mem.indexOf(u8, line, mark) != null) return true;
        }
        return false;
    }

    /// A frame of noface's own code: a file under its src/, not the standard library's
    /// nor this tool's.
    fn in_noface(line: []const u8) bool {
        if (std.mem.indexOf(u8, line, ".zig:") == null) return false;
        if (std.mem.indexOf(u8, line, "/lib/std/") != null) return false;
        return std.mem.indexOf(u8, line, "/src/") != null;
    }

    /// `crash` with the place and function of a frame line
    /// (`/r/src/pdf/walk.zig:12:5: 0x1 in f (exe)`): the address between them is the
    /// build's own, and left out.
    fn with_frame(crash: Crash, line: []const u8) Crash {
        assert(in_noface(line));
        const from = line[std.mem.lastIndexOf(u8, line, "/src/").? + "/src/".len ..];
        var found = crash;
        const colon = std.mem.indexOf(u8, from, ": 0x") orelse from.len;
        found.at = from[0..colon];
        if (std.mem.indexOfPos(u8, from, colon, " in ")) |name| {
            const end = std.mem.indexOfPos(u8, from, name, " (") orelse from.len;
            found.function = from[name + " in ".len .. end];
        }
        assert(found.at.len > 0);
        return found;
    }
};

test "a crash is read from a Zig trace: why, and where in noface" {
    const trace =
        \\thread 1 panic: index out of bounds: index 9, len 4
        \\/x/lib/std/debug.zig:10:5: 0x1 in panic (conformance)
        \\/r/src/pdf/walk.zig:120:17: 0x2 in walk_op (conformance)
        \\/r/tools/conformance/pdf_suite.zig:5:1: 0x3 in main (conformance)
    ;
    const crash = Crash.of_stderr(trace);
    const why = "thread 1 panic: index out of bounds: index 9, len 4";
    try std.testing.expectEqualStrings(why, crash.why);
    try std.testing.expectEqualStrings("pdf/walk.zig:120:17", crash.at);
    try std.testing.expectEqualStrings("walk_op", crash.function);
}
