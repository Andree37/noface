//! Work done beside the event loop: one job at a time, on a thread of its own where the
//! device has a core to give it, else on the event loop's own as it's posted. What a job
//! works on is the worker's alone from `post` until it's taken back (`take`, `finish`), so
//! nothing is touched by both threads.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("calls.zig");
const wake_pipe = @import("wake_pipe.zig");
const WakePipe = wake_pipe.WakePipe;

/// Where a worker runs its jobs: on a thread of its own, or on the event loop's.
pub const Runs = enum { beside, in_turn };

/// How a device's jobs run: beside the event loop where both the cores its model has
/// (model/device.zig `cores`) and those it has online now are more than one, else in turn.
pub fn runs_on(model_cores: u32, online_cores: u32) Runs {
    assert(model_cores > 0);
    assert(online_cores > 0);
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

pub const StartError = std.Thread.SpawnError || wake_pipe.Error;

pub const Worker = struct {
    runs: Runs,
    job: ?Job = null,
    /// Where the job is: written by `post` and `take` on the event loop's thread, and by
    /// the worker's thread as a job is done. What the thread sleeps on.
    stage: std.atomic.Value(u32) = .init(idle),
    thread: ?std.Thread = null,
    /// A byte written to it as each job is done, before `stage` says so, so a poll on its
    /// read end ends then. Only on a thread of its own.
    wake: WakePipe = .none,
    /// Whether the byte the job done wrote has been read (`catch_up`, `take`): till it is, a
    /// wait still polls the pipe. Used on the event loop's thread alone.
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
        assert(w.thread == null);
        assert(w.stage.load(.monotonic) == idle);
        if (w.runs == .in_turn) return;
        w.wake = try .open();
        errdefer w.wake.close();
        const event_loops_signals = linux.block_signals();
        defer linux.restore_signals(event_loops_signals);
        const config: std.Thread.SpawnConfig = .{ .stack_size = stack_bytes };
        w.thread = try std.Thread.spawn(config, run_each, .{w});
        assert(w.wake.read_end() >= 0);
    }

    /// Ends the worker's thread, once its job is taken back: as noface exits, and for a
    /// test.
    pub fn stop(w: *Worker) void {
        assert(!w.busy());
        const thread = w.thread orelse return;
        w.stage.store(stopping, .release);
        linux.futex_wake(&w.stage);
        thread.join();
        w.wake.close();
        w.thread = null;
        w.stage.store(idle, .monotonic);
        assert(w.job == null);
    }

    /// Whether a job is posted and not taken back yet.
    pub fn busy(w: *const Worker) bool {
        const stage = w.stage.load(.acquire);
        assert(stage != stopping);
        return stage != idle;
    }

    /// Whether the job posted is done, not taken back yet: a `take` would take it.
    pub fn done(w: *const Worker) bool {
        return w.stage.load(.acquire) == finished;
    }

    /// Lends `job` to the worker: run beside, or now, in turn. What it works on is the
    /// worker's until it's taken back (`take`, `finish`).
    pub fn post(w: *Worker, job: Job) void {
        assert(!w.busy());
        assert(w.job == null);
        if (w.runs == .beside) assert(w.thread != null);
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

    /// Whether the job posted is done, and if so takes it back: what it worked on is its
    /// poster's again. False while it runs, or with none posted.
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
        while (!w.done()) linux.futex_wait(&w.stage, posted);
        const taken = w.take();
        assert(taken);
    }

    /// The pipe's read end from a job's posting beside till its byte is read, for a wait to
    /// end as it's done, or at once if it was done since the event loop last looked.
    pub fn wake_fd(w: *const Worker) ?i32 {
        if (w.runs == .in_turn) return null;
        const byte_to_come = switch (w.stage.load(.acquire)) {
            posted => true,
            finished => !w.byte_read,
            else => false,
        };
        return if (byte_to_come) w.wake.read_end() else null;
    }

    /// Reads the byte a job done wrote, so a wait isn't ended by it again: each turn of the
    /// event loop, whichever screen is in front and whoever takes the job back.
    pub fn catch_up(w: *Worker) void {
        if (w.stage.load(.acquire) != finished) return;
        w.empty_wake();
        assert(w.done());
    }

    /// Reads every byte the thread wrote, so the next poll waits again.
    fn empty_wake(w: *Worker) void {
        w.byte_read = true;
        if (w.runs == .in_turn) return;
        w.wake.drain();
    }

    /// The thread's loop: each job posted run in turn, until `stop`.
    fn run_each(w: *Worker) void {
        assert(w.runs == .beside);
        var stage = w.stage.load(.acquire);
        while (stage != stopping) : (stage = w.stage.load(.acquire)) {
            switch (stage) {
                posted => w.run_posted(),
                idle, finished => linux.futex_wait(&w.stage, stage),
                else => unreachable,
            }
        }
    }

    /// Runs the job posted, on the worker's thread, and says it's done: its byte first, so
    /// whoever sees it `finished` reads that too, and none is left to end a later wait.
    fn run_posted(w: *Worker) void {
        assert(w.stage.load(.monotonic) == posted);
        const job = w.job.?;
        job.run(job.context);
        w.wake.signal();
        w.stage.store(finished, .release);
        linux.futex_wake(&w.stage);
    }
};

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
    while (!w.done()) linux.futex_wait(&w.stage, Worker.posted);
}

/// Whether `w`'s pipe, whatever `wake_fd` says of it, has a byte to read by `timeout_ms`,
/// without a limit when it's -1.
fn test_has_byte(w: *const Worker, timeout_ms: i32) bool {
    const fd = w.wake.read_end();
    var fds = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    return linux.poll(&fds, fds.len, timeout_ms) == 1;
}

test "a job waited for leaves no byte to end the next wait" {
    var w: Worker = .{ .runs = .beside };
    try w.start();
    defer w.stop();
    for (0..8) |_| {
        var t: TestSum = .{ .numbers = .{ 1, 2, 3, 4 } };
        w.post(t.job());
        w.finish();
        try std.testing.expect(!test_has_byte(&w, 0));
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
        try std.testing.expect(test_has_byte(&w, -1));
        test_wait_done(&w);
        try std.testing.expect(w.take());
        try std.testing.expectEqual(4 * base, t.sum);
        try std.testing.expectEqual(@as(?i32, null), w.wake_fd());
    }
}

test "a job done and not taken back ends one wait, and none after its byte is read" {
    var w: Worker = .{ .runs = .beside };
    try w.start();
    defer w.stop();
    var t: TestSum = .{ .numbers = .{ 1, 1, 1, 1 } };
    w.post(t.job());
    try std.testing.expect(test_has_byte(&w, -1));
    test_wait_done(&w);
    try std.testing.expect(w.done());
    try std.testing.expectEqual(@as(?i32, w.wake.read_end()), w.wake_fd());
    w.catch_up();
    try std.testing.expectEqual(@as(?i32, null), w.wake_fd());
    try std.testing.expect(!test_has_byte(&w, 0));
    try std.testing.expect(w.take());
    try std.testing.expectEqual(@as(u32, 4), t.sum);
}

test "jobs run beside where the model has more than one core, and more than one is on" {
    try std.testing.expectEqual(Runs.beside, runs_on(2, 2));
    try std.testing.expectEqual(Runs.beside, runs_on(4, 2));
    try std.testing.expectEqual(Runs.in_turn, runs_on(2, 1));
    try std.testing.expectEqual(Runs.in_turn, runs_on(1, 4));
}
