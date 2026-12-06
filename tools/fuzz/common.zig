//! What every format's fuzzing shares (tools/fuzz.zig): the run as asked for, the loop
//! that makes each input and runs it, a watchdog that ends the run on an input taking
//! longer than `Run.input_ms_max`, and the input being run, saved to a file when it
//! crashes, hangs or is too slow, so it can be read again alone (`replay`).
//!
//! A format is a type with `make(f, alloc, random, corpus) ![]const u8`, an input made
//! in `alloc` (one of the corpus's files changed, when there are any, or one of its own),
//! and `check(f, input) void`, the input run through noface's real entry points: any
//! error they return is the input's, a crash or a hang is noface's.
//!
//! An input's time is the processor time the run takes, not the time on the clock, so a
//! busy computer (the gates build and test many things at once) makes nothing slow.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;

pub const Error = error{ OutOfMemory, TooSlow, SystemResources };

/// The run as asked for on the command line.
pub const Run = struct {
    io: std.Io,
    /// The format's name, as asked for: in what's printed and saved's file name.
    format: []const u8,
    iterations: u64,
    seed: u64,
    /// Files whose bytes inputs are made from, besides the format's own.
    corpus: []const []const u8,
    /// The longest an input may take, all of noface's entry points it's run through.
    input_ms_max: u64,
    /// Whether to say how it goes as it runs: not in the unit tests.
    verbose: bool,
};

/// How often the watchdog looks at the input being run.
const watch_poll_ms = 50;
/// The number the first of a format's kept inputs is run under.
const kept_first = 1 << 62;
/// How often a long run says how far it's got, in inputs.
const progress_every = 10_000;

/// The input being run, for the watchdog and the crash handler to save: written before
/// each input starts, read only once it has gone wrong.
pub const Current = struct {
    format: []const u8 = "",
    seed: u64 = 0,
    index: u64 = 0,
    input: []const u8 = "",
    /// The processor time when it started, in microseconds: 0 between inputs.
    started_us: std.atomic.Value(u64) = .init(0),
};

pub var current: Current = .{};

/// Writes the input being run to `fuzz-<format>-<why>.bin` in the folder the run is in,
/// and says where: for a crash's handler or the watchdog, so nothing here may fail.
pub fn save_current(why: []const u8) void {
    assert(why.len > 0);
    var name_buffer: [256]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buffer, "fuzz-{s}-{s}.bin", .{
        current.format, why,
    }, 0) catch return; // Ignored: a name too long for the buffer is saved under none
    assert(name.len > why.len);
    const saved = current.input.len > 0 and core.file.write_small(name, current.input);
    std.debug.print("fuzz {s}: {s} at input {d} of seed {d}, {d} bytes{s}{s}\n", .{
        current.format,          why,               current.index,
        current.seed,            current.input.len, if (saved) ", saved to " else "",
        if (saved) name else "",
    });
}

/// The processor time the run has taken, in microseconds.
fn cpu_us(io: std.Io) u64 {
    const ns = std.Io.Clock.cpu_process.now(io).nanoseconds;
    assert(ns >= 0);
    return @intCast(@divFloor(ns, std.time.ns_per_us));
}

/// Ends the run when an input has taken longer than `limit_us`, as an input that hangs
/// never returns for its time to be looked at.
const Watchdog = struct {
    io: std.Io,
    limit_us: u64,
    stop: std.atomic.Value(bool) = .init(false),

    fn watch(w: *Watchdog) void {
        assert(w.limit_us > 0);
        while (!w.stop.load(.acquire)) {
            core.os.sleep_ms(watch_poll_ms);
            const started = current.started_us.load(.acquire);
            if (started == 0) continue;
            if (cpu_us(w.io) -| started <= w.limit_us) continue;
            save_current("hang");
            std.process.exit(1);
        }
        assert(w.stop.load(.acquire)); // Told to, as the run ended
    }
};

/// Runs `kept`, the format's inputs that once broke noface, then makes `run.iterations`
/// inputs of `format` and runs each, each made from the run's seed and its own number
/// alone, so any is made again without the ones before it. `TooSlow` for one that
/// finishes but past the time allowed, which a watchdog ends the run for when it
/// doesn't finish at all.
pub fn drive(
    run: *const Run,
    comptime Format: type,
    format: *Format,
    kept: []const []const u8,
) Error!void {
    assert(run.input_ms_max > 0);
    assert(run.format.len > 0);
    var watchdog: Watchdog = .{ .io = run.io, .limit_us = run.input_ms_max * std.time.us_per_ms };
    const thread = std.Thread.spawn(.{}, Watchdog.watch, .{&watchdog}) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SystemResources, error.ThreadQuotaExceeded => error.SystemResources,
            error.LockedMemoryLimitExceeded, error.Unexpected => error.SystemResources,
        };
    };
    defer {
        watchdog.stop.store(true, .release);
        thread.join();
    }
    current = .{ .format = run.format, .seed = run.seed };
    // Numbered past any input a run makes, so a regression's number says it's one
    for (kept, 0..) |input, index| try check_one(run, Format, format, input, kept_first + index);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    for (0..run.iterations) |index| {
        _ = arena.reset(.retain_capacity);
        var prng = std.Random.DefaultPrng.init(input_seed(run.seed, index));
        var random = prng.random();
        const input = try format.make(arena.allocator(), &random, run.corpus);
        try check_one(run, Format, format, input, index);
        if (run.verbose and (index + 1) % progress_every == 0) {
            std.debug.print("fuzz {s}: {d} inputs\n", .{ run.format, index + 1 });
        }
    }
}

/// Runs `input`, numbered `index`, timed: `TooSlow`, saved, when it took too long.
pub fn check_one(
    run: *const Run,
    comptime Format: type,
    format: *Format,
    input: []const u8,
    index: u64,
) Error!void {
    assert(current.started_us.load(.acquire) == 0); // One input at a time
    assert(run.input_ms_max > 0);
    current.index = index;
    current.input = input;
    const started = @max(1, cpu_us(run.io)); // Never 0, which says none is running
    current.started_us.store(started, .release);
    format.check(input);
    const took_us = cpu_us(run.io) -| started;
    current.started_us.store(0, .release);
    if (took_us > run.input_ms_max * std.time.us_per_ms) {
        save_current("slow");
        return error.TooSlow;
    }
}

/// The seed input `index` of a run seeded `seed` is made from: the two mixed, so near
/// numbers make inputs nothing alike.
fn input_seed(seed: u64, index: u64) u64 {
    var mixed = seed ^ (index *% 0x9e3779b97f4a7c15); // The golden ratio's bits, spread
    mixed ^= mixed >> 31;
    mixed *%= 0xbf58476d1ce4e5b9; // SplitMix64's mixing constant
    mixed ^= mixed >> 27;
    return mixed;
}

test "inputs are seeded by the run's seed and their number, each unlike its neighbour" {
    try std.testing.expectEqual(input_seed(7, 3), input_seed(7, 3));
    try std.testing.expect(input_seed(7, 3) != input_seed(7, 4));
    try std.testing.expect(input_seed(7, 3) != input_seed(8, 3));
}
