//! Work done beside the event loop: one job at a time, on a thread of its own where the
//! device has a core to give it, else on the event loop's own thread as it's posted. The
//! job is the worker's from `post` until it's taken back: what it reads and writes is
//! its own (copied into it, or memory lent to it alone), and its poster leaves it be
//! meanwhile, so nothing is touched by both threads.
//!
//! On its own thread, a job runs as the event loop waits, and says it's done with a byte
//! down a pipe (`wake_fd`), so a wait that polls ends as it does. On the event loop's
//! thread, a job is done as `post` returns. Either way it's taken back with `take`, or
//! waited for with `finish`: one code path serves both, only when the job ran differs.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("calls.zig");
const failed = @import("os.zig").failed;

/// Where a worker runs its jobs: on a thread of its own, or on the event loop's.
pub const Runs = enum { beside, in_turn };

/// How a device's jobs run: beside the event loop where the device has more than one
/// core, both the cores its model has (model/device.zig `cores`) and those it has
/// online now, as a device may turn one off; in turn where either says one.
pub fn runs_on(model_cores: u32, online_cores: u32) Runs {
    assert(model_cores > 0);
    assert(online_cores > 0); // At least the one this runs on
    return if (@min(model_cores, online_cores) > 1) .beside else .in_turn;
}

/// A job: what it works on, and what it does with it. What it reads and writes is all
/// behind `context`, which its poster lends the worker until it's taken back.
pub const Job = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque) void,
};

/// The thread's stack: the standard library's own size, only reserved, touched as deep
/// as a job goes (epd/screen.zig's waiter takes the same, for the same C library).
const stack_bytes = std.Thread.SpawnConfig.default_stack_size;

pub const StartError = std.Thread.SpawnError || error{WakePipe};

pub const Worker = struct {
    runs: Runs,
    job: ?Job = null,
    /// Where the job is: written by `post` and `take` on the event loop's thread, and by
    /// the worker's thread as a job is done. What the thread sleeps on.
    stage: std.atomic.Value(u32) = .init(idle),
    thread: ?std.Thread = null,
    /// A pipe, both ends non-blocking: a byte written to it as each job is done, before
    /// `stage` says so, so a poll on its read end ends then. Only on a thread of its own.
    wake: [2]i32 = .{ -1, -1 },
    /// Whether the byte the job done wrote has been read (`catch_up`, `take`): until it
    /// is, a wait still polls the pipe, which ends it at once. Written on the event
    /// loop's thread alone.
    byte_read: bool = false,

    /// No job: one may be posted.
    const idle: u32 = 0;
    /// A job posted, not done yet.
    const posted: u32 = 1;
    /// The job done, not taken back yet.
    const finished: u32 = 2;
    /// Posted to end the thread (`stop`): no job.
    const stopping: u32 = 3;

    /// Starts the worker's thread, where it runs beside: before memory is sealed, as a
    /// thread's stack is memory asked of the system.
    pub fn start(w: *Worker) StartError!void {
        assert(w.thread == null); // Once
        assert(w.stage.load(.monotonic) == idle);
        if (w.runs == .in_turn) return;
        var wake: [2]i32 = undefined;
        if (failed(linux.pipe2(&wake, .{ .CLOEXEC = true }))) return error.WakePipe;
        errdefer close_wake(&wake);
        // Neither end blocks: the thread never waits on a full pipe, nor a read on an
        // empty one
        for (wake) |end| {
            if (!linux.set_nonblocking(end)) return error.WakePipe;
        }
        w.wake = wake; // Before the thread, which writes to it
        errdefer w.wake = .{ -1, -1 };
        // Signals go to the event loop's thread, which handles them: the worker's starts
        // with them blocked, as a thread takes its starter's, all but its own faults
        const before = linux.block_signals();
        defer linux.restore_signals(before);
        const config: std.Thread.SpawnConfig = .{ .stack_size = stack_bytes };
        w.thread = try std.Thread.spawn(config, run_each, .{w});
        assert(w.wake[0] >= 0);
    }

    /// Ends the worker's thread, once its job is taken back: as noface exits, and for a
    /// test.
    pub fn stop(w: *Worker) void {
        assert(!w.busy()); // Nothing left half done
        const thread = w.thread orelse return; // In turn: no thread
        w.stage.store(stopping, .release);
        linux.futex_wake(&w.stage);
        thread.join();
        close_wake(&w.wake);
        w.thread = null;
        w.wake = .{ -1, -1 };
        w.stage.store(idle, .monotonic);
        assert(w.job == null);
    }

    /// Whether a job is posted and not taken back yet.
    pub fn busy(w: *const Worker) bool {
        const stage = w.stage.load(.acquire);
        assert(stage != stopping); // Only `stop` posts it, and waits for its end
        return stage != idle;
    }

    /// Whether the job posted is done, not taken back yet: a `take` would take it.
    pub fn done(w: *const Worker) bool {
        return w.stage.load(.acquire) == finished;
    }

    /// Lends `job` to the worker: run beside, or now, in turn. What it works on is the
    /// worker's until it's taken back (`take`, `finish`).
    pub fn post(w: *Worker, job: Job) void {
        assert(!w.busy()); // One at a time
        assert(w.job == null);
        if (w.runs == .beside) assert(w.thread != null); // Started
        w.job = job;
        w.byte_read = false;
        switch (w.runs) {
            .in_turn => {
                job.run(job.context);
                w.stage.store(finished, .monotonic);
            },
            .beside => {
                w.stage.store(posted, .release);
                linux.futex_wake(&w.stage);
            },
        }
        assert(w.busy());
    }

    /// Whether the job posted is done, and if so takes it back: what it worked on, and
    /// made, is its poster's again, the worker never touching it after. False while it
    /// runs, or with none posted.
    pub fn take(w: *Worker) bool {
        if (w.stage.load(.acquire) != finished) return false;
        assert(w.job != null);
        w.empty_wake();
        w.job = null;
        w.stage.store(idle, .release);
        assert(!w.busy());
        return true;
    }

    /// The job posted, waited for until it's done, and taken back: for a poster that needs
    /// what it lent before it goes on.
    pub fn finish(w: *Worker) void {
        assert(w.busy());
        assert(w.job != null);
        // Unbounded: the job ends, as every job's work is bounded, and says so then; each
        // wake looks again, as one may come for nothing
        while (true) {
            const stage = w.stage.load(.acquire);
            if (stage == finished) break;
            assert(stage == posted);
            linux.futex_wait(&w.stage, stage);
        }
        const taken = w.take();
        assert(taken);
    }

    /// The pipe's read end while a job runs beside, for a wait to end as it's done, and
    /// once it's done until its byte is read: a job done after the event loop last
    /// looked (`catch_up`), before it decided how long to wait, still ends the wait.
    /// Null with none running: none posted, one done and its byte read (by `catch_up`,
    /// whoever takes it back and whenever), or in turn, where a job is done before
    /// `post` returns. A job done and caught up never keeps a wait from waiting.
    pub fn wake_fd(w: *const Worker) ?i32 {
        if (w.runs == .in_turn) return null;
        switch (w.stage.load(.acquire)) {
            posted => {},
            finished => if (w.byte_read) return null,
            else => return null, // Idle, or stopping, which `stop` waits out
        }
        assert(w.wake[0] >= 0);
        return w.wake[0];
    }

    /// Reads the byte a job done wrote, so a wait isn't ended by it again: each turn of
    /// the event loop, before it waits, as the screen in front may not be the one that
    /// takes the job back (a sheet over the library, say).
    pub fn catch_up(w: *Worker) void {
        if (w.stage.load(.acquire) != finished) return;
        w.empty_wake();
        assert(w.done());
    }

    /// Reads every byte the thread wrote, so the next poll waits again.
    fn empty_wake(w: *Worker) void {
        w.byte_read = true; // Written before `finished`: read with the rest below
        if (w.runs == .in_turn) return;
        assert(w.wake[0] >= 0);
        var bytes: [8]u8 = undefined;
        // Bounded: a byte for each job, one job at a time
        for (0..bytes.len) |_| {
            const n = linux.read(w.wake[0], &bytes, bytes.len);
            if (failed(n) or n == 0) break;
        }
    }

    /// The thread's loop: each job posted run in turn, until `stop`.
    fn run_each(w: *Worker) void {
        assert(w.runs == .beside);
        // Every signal but its own faults blocked from its start (`start`)
        // Unbounded: as long as noface runs, each job posted run, until `stopping`
        while (true) {
            const stage = w.stage.load(.acquire);
            switch (stage) {
                stopping => return,
                posted => w.run_posted(),
                idle, finished => linux.futex_wait(&w.stage, stage),
                else => unreachable, // Only the four above are stored
            }
        }
    }

    /// Runs the job posted, on the worker's thread, and says it's done.
    fn run_posted(w: *Worker) void {
        assert(w.stage.load(.monotonic) == posted);
        const job = w.job.?; // Written before `posted`
        job.run(job.context);
        // The byte before `finished`: a `take` from then on reads it, so none is left
        // to end a later wait for nothing. A wait it ends early polls again.
        const byte = [1]u8{0};
        // Ignored: a full pipe has a wake-up waiting already, all a byte says
        _ = linux.write(w.wake[1], &byte, 1);
        w.stage.store(finished, .release);
        linux.futex_wake(&w.stage);
    }
};

/// Closes both ends of a worker's pipe.
fn close_wake(wake: *const [2]i32) void {
    assert(wake[0] >= 0);
    assert(wake[1] >= 0);
    for (wake) |end| _ = linux.close(end); // Ignored: only bytes saying a job is done pass
}

/// A test's job: sums the numbers it was given.
const TestSum = struct {
    numbers: [4]u32,
    sum: u32 = 0,

    fn job(t: *TestSum) Job {
        return .{ .context = t, .run = run };
    }

    fn run(context: *anyopaque) void {
        const t: *TestSum = @ptrCast(@alignCast(context));
        for (t.numbers) |n| t.sum += n;
    }
};

test "a job run beside and one run in turn give back the same" {
    var sums: [2]u32 = undefined;
    for ([_]Runs{ .beside, .in_turn }, &sums) |runs, *sum| {
        var w: Worker = .{ .runs = runs };
        try w.start();
        defer w.stop();
        var t: TestSum = .{ .numbers = .{ 1, 2, 3, 4 } };
        w.post(t.job());
        w.finish();
        sum.* = t.sum;
        try std.testing.expect(!w.busy());
        try std.testing.expect(!w.take());
    }
    try std.testing.expectEqual(@as(u32, 10), sums[0]);
    try std.testing.expectEqual(sums[0], sums[1]);
}

/// Waits out the moment between a job's byte and its stage saying it's done, as the
/// event loop does by polling again.
fn test_wait_done(w: *Worker) void {
    // Unbounded: the job's stage moves on right after its byte
    while (true) {
        const stage = w.stage.load(.acquire);
        if (stage != Worker.posted) break;
        linux.futex_wait(&w.stage, stage);
    }
    assert(w.done());
}

test "a job waited for leaves no byte to end the next wait" {
    var w: Worker = .{ .runs = .beside };
    try w.start();
    defer w.stop();
    for (0..8) |_| {
        var t: TestSum = .{ .numbers = .{ 1, 2, 3, 4 } };
        w.post(t.job());
        w.finish();
        var fds = [1]linux.pollfd{.{ .fd = w.wake[0], .events = linux.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 0), linux.poll(&fds, fds.len, 0));
    }
}

test "a job beside ends a poll on its pipe as it's done" {
    var w: Worker = .{ .runs = .beside };
    try w.start();
    defer w.stop();
    for (0..3) |round| {
        const base: u32 = @intCast(round);
        var t: TestSum = .{ .numbers = .{ base, base, base, base } };
        w.post(t.job());
        // Its pipe itself: the job may be done already, `wake_fd` then saying none
        var fds = [1]linux.pollfd{.{ .fd = w.wake[0], .events = linux.POLL.IN, .revents = 0 }};
        // Ignored: the poll's own count; the job taken back says it's done
        _ = linux.poll(&fds, fds.len, -1);
        test_wait_done(&w);
        try std.testing.expect(w.take());
        try std.testing.expectEqual(4 * base, t.sum);
        try std.testing.expectEqual(@as(?i32, null), w.wake_fd());
    }
}

test "a job done and not taken back ends no wait after its byte is read" {
    var w: Worker = .{ .runs = .beside };
    try w.start();
    defer w.stop();
    var t: TestSum = .{ .numbers = .{ 1, 1, 1, 1 } };
    w.post(t.job());
    var fds = [1]linux.pollfd{.{ .fd = w.wake[0], .events = linux.POLL.IN, .revents = 0 }};
    // Ignored: the poll's own count; the job's stage says it's done
    _ = linux.poll(&fds, fds.len, -1);
    test_wait_done(&w);
    try std.testing.expect(w.done());
    // Done since the event loop last looked: its wait still ends at once on the byte
    try std.testing.expectEqual(@as(?i32, w.wake[0]), w.wake_fd());
    w.catch_up();
    // Done, not taken back: nothing to wait on, and its pipe empty for the next job
    try std.testing.expectEqual(@as(?i32, null), w.wake_fd());
    try std.testing.expectEqual(@as(usize, 0), linux.poll(&fds, fds.len, 0));
    try std.testing.expect(w.take());
    try std.testing.expectEqual(@as(u32, 4), t.sum);
}

test "jobs run beside where both the model and the device have more than one core" {
    try std.testing.expectEqual(Runs.beside, runs_on(2, 2));
    try std.testing.expectEqual(Runs.beside, runs_on(4, 2));
    try std.testing.expectEqual(Runs.in_turn, runs_on(2, 1)); // One turned off
    try std.testing.expectEqual(Runs.in_turn, runs_on(1, 4)); // A single-core model
}
