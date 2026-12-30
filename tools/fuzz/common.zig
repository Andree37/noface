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
//! computer busy with other work (the gates build and test many things at once) waits
//! without it counting. Sharing a processor's core still slows the run's own work, as a
//! slower computer does, so what an input may take is no time of this computer's but
//! one the device states (`page_ms`), whose processor is slower than any.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;

pub const Error = error{ OutOfMemory, TooSlow, SystemResources };

/// The words in a book's drawings found in `scratch`, as they are when it opens
/// (formats.zig `open_epub`): each some of its paragraph's text, in a box in its picture.
pub fn words_found(
    alloc: std.mem.Allocator,
    scratch: *core.memory.Region,
    paragraphs: []core.book.Paragraph,
) error{OutOfMemory}!void {
    assert(scratch.empty());
    const limit = scratch.bytes.len;
    var budget: core.memory.Budget = .{ .name = "words", .region = scratch, .limit = limit };
    try core.svg_words.find_all(alloc, &budget, paragraphs);
    assert(scratch.empty());
    for (paragraphs) |*paragraph| {
        const picture = if (paragraph.image) |*image| image else continue;
        for (picture.words) |word| {
            assert(word.start < word.end);
            assert(word.end <= paragraph.text.len);
            assert(word.left >= 0);
            assert(word.left <= word.right);
            assert(word.right <= 1);
            assert(word.top >= 0);
            assert(word.top <= word.bottom);
            assert(word.bottom <= 1);
        }
    }
}

/// The run as asked for on the command line.
pub const Run = struct {
    io: std.Io,
    /// The format's name, as asked for: in what's printed and saved's file name.
    format: []const u8,
    iterations: u64,
    seed: u64,
    /// Files whose bytes inputs are made from, besides the format's own.
    corpus: []const []const u8,
    /// The longest an input may take, all of noface's entry points it's run through, in
    /// processor time: its format's `input_ms_max`, unless asked.
    input_ms_max: u64,
    /// Whether to say how it goes as it runs: not in the unit tests.
    verbose: bool,
};

/// The longest the device may take to draw a page (model/device.zig `page_draw_ms_max`):
/// what a format's inputs are allowed, as a hang detector's limit. Every computer the
/// fuzzer runs on is faster than the device's processor, so an input past it here is
/// past it on the device too, but only one way: an input is caught once it takes some
/// times the device's page time on the device, as fast as this computer is to it. It
/// catches hangs and gross slowness, never an input slow only on the device.
pub const page_ms: u64 = core.device.page_draw_ms_max(core.device.target);

comptime {
    assert(page_ms > watch_poll_ms); // The watchdog looks at an input many times
}

/// How often the watchdog looks at the input being run.
const watch_poll_ms = 50;
/// The number the first of a format's kept inputs is run under.
const kept_first = 1 << 62;
/// How often a long run says how far it's got, in inputs.
const progress_every = 10_000;

/// The input being run, for the watchdog and the crash handler to save: written before
/// each input starts, read only once it has gone wrong.
pub const Current = struct {
    /// The folder the run is in, its whole path: where an input is saved, named whole as
    /// `core.file` writes a file (it syncs the folder its path names).
    folder: []const u8 = "",
    format: []const u8 = "",
    seed: u64 = 0,
    index: u64 = 0,
    input: []const u8 = "",
    /// The processor time when it started, in microseconds: 0 between inputs.
    started_us: std.atomic.Value(u64) = .init(0),
};

pub var current: Current = .{};
/// What `current.folder` is kept in.
var folder_buffer: [core.file.path_bytes_max]u8 = undefined;

/// Writes the input being run to `fuzz-<format>-<why>.bin` in the folder the run is in,
/// and says where: for a crash's handler or the watchdog, so nothing here may fail.
pub fn save_current(why: []const u8) void {
    assert(why.len > 0);
    var file_buffer: [core.file.path_bytes_max]u8 = undefined;
    var name_buffer: [core.file.path_bytes_max]u8 = undefined;
    // A name or a path too long for a file's is said, unsaved
    const file = std.fmt.bufPrint(&file_buffer, "fuzz-{s}-{s}.bin", .{ current.format, why }) catch
        "";
    // An input is run only in a run's `drive`, which names its folder
    if (current.input.len > 0) assert(current.folder[0] == '/');
    const saving = current.input.len > 0 and file.len > 0;
    const name: [:0]const u8 = if (saving)
        core.path.path_in(&name_buffer, current.folder, file) catch ""
    else
        "";
    const saved = name.len > 0 and core.file.write_small(name, current.input);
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
/// doesn't finish at all. A run that says how it goes says its slowest input too, and
/// its time against the time allowed.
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
    const folder_len = std.process.currentPath(run.io, &folder_buffer) catch {
        return error.SystemResources; // A folder whose path can't be had, inputs unsaved
    };
    current = .{ .folder = folder_buffer[0..folder_len], .format = run.format, .seed = run.seed };
    assert(current.folder[0] == '/');
    var slowest: Slowest = .{};
    // Numbered past any input a run makes, so a regression's number says it's one
    for (kept, 0..) |input, index| {
        const numbered = kept_first + index;
        slowest.note(numbered, try check_one(run, Format, format, input, numbered));
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    for (0..run.iterations) |index| {
        _ = arena.reset(.retain_capacity);
        var prng = std.Random.DefaultPrng.init(input_seed(run.seed, index));
        var random = prng.random();
        // A crash in the making is this input's, though there's none yet to save
        current.index = index;
        current.input = "";
        const input = try format.make(arena.allocator(), &random, run.corpus);
        slowest.note(index, try check_one(run, Format, format, input, index));
        if (run.verbose and (index + 1) % progress_every == 0) {
            std.debug.print("fuzz {s}: {d} inputs\n", .{ run.format, index + 1 });
        }
    }
    assert(slowest.us <= run.input_ms_max * std.time.us_per_ms);
    if (run.verbose) {
        std.debug.print("fuzz {s}: slowest input {d}, {d} ms of the {d} ms allowed\n", .{
            run.format, slowest.index, slowest.us / std.time.us_per_ms, run.input_ms_max,
        });
    }
}

/// The input of a run that took longest, by its number, and its processor time.
const Slowest = struct {
    index: u64 = 0,
    us: u64 = 0,

    fn note(slowest: *Slowest, index: u64, us: u64) void {
        if (us < slowest.us) return;
        slowest.* = .{ .index = index, .us = us };
        assert(slowest.us == us);
    }
};

/// Runs `input`, numbered `index`, timed: its processor time in microseconds, or
/// `TooSlow`, saved, when it took too long.
fn check_one(
    run: *const Run,
    comptime Format: type,
    format: *Format,
    input: []const u8,
    index: u64,
) Error!u64 {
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
    return took_us;
}

/// The files a format's inputs start from: the run's corpus folder's when it named one,
/// else the format's own, built in (src/testdata/fuzz.zig).
pub fn starting_files(
    corpus: []const []const u8,
    own: []const []const u8,
) []const []const u8 {
    assert(own.len > 0);
    assert(corpus.len <= std.math.maxInt(u32));
    return if (corpus.len > 0) corpus else own;
}

/// What a format's checks take memory from, checked after every input: an allocator
/// that knows each block still held, which must come back to what it held before the
/// input, and the decoders' budget the app's pictures and glyphs are decoded in, whose
/// live bytes must come back to none. A leak is a finding as a crash is.
pub const Memory = struct {
    debug_allocator: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init,
    decoders: *core.memory.Budget,
    /// What the allocator held before the input being run.
    held_before: u64 = 0,

    pub fn init(m: *Memory) !void {
        m.* = .{ .decoders = try core.setup.decoders() };
        core.decoder_memory.use(m.decoders);
        assert(m.decoders.live == 0);
    }

    pub fn gpa(m: *Memory) std.mem.Allocator {
        assert(m.decoders.limit > 0);
        return m.debug_allocator.allocator();
    }

    /// Before an input: what's held now is what it must leave.
    pub fn begin(m: *Memory) void {
        assert(m.decoders.live == 0);
        m.held_before = m.debug_allocator.total_requested_bytes;
    }

    /// After an input: everything it took given back.
    pub fn end(m: *const Memory) void {
        assert(m.decoders.live == 0);
        assert(m.debug_allocator.total_requested_bytes == m.held_before);
    }

    pub fn deinit(m: *Memory) void {
        assert(m.decoders.live == 0);
        assert(m.debug_allocator.deinit() == .ok);
    }
};

/// How a format's inputs came out: read as files of their kind, or refused. Either is
/// right for a damaged file; a crash, a hang, a leak or a wrong answer is what's looked
/// for.
pub const Outcome = enum { read, refused };

pub const Tally = struct {
    counts: std.EnumArray(Outcome, u64) = .initFill(0),

    pub fn note(tally: *Tally, outcome: Outcome) void {
        tally.counts.getPtr(outcome).* += 1;
        assert(tally.counts.get(outcome) > 0);
    }

    pub fn print(tally: *const Tally, format: []const u8) void {
        assert(format.len > 0);
        const read = tally.counts.get(.read);
        const refused = tally.counts.get(.refused);
        std.debug.print("fuzz {s}: read {d}, refused {d}\n", .{ format, read, refused });
    }
};

/// A format whose inputs are its starting files changed by `Kind.made`, each checked by
/// `Kind.checked` in the fuzzer's `Memory`, which it must leave as it found it, its
/// outcome tallied. `Kind` declares its `name`, its own starting files (`corpus`), and:
///   made(alloc, random, source) error{OutOfMemory}![]const u8: an input from a file;
///   checked(gpa, input) !Outcome: the input through noface's entry points, an error
///     only for the check's own memory running out, never the input's.
/// The pictures' and archives' fuzzers are one.
pub fn FileFormat(comptime Kind: type) type {
    comptime assert(Kind.name.len > 0);
    comptime assert(Kind.corpus.len > 0);
    return struct {
        memory: Memory,
        tally: Tally = .{},

        const Self = @This();

        pub fn init(f: *Self) !void {
            f.* = .{ .memory = undefined };
            try f.memory.init();
            assert(f.memory.decoders.live == 0);
            assert(f.tally.counts.get(.read) == 0);
        }

        pub fn deinit(f: *Self) void {
            f.memory.deinit();
        }

        /// One of the starting files, the corpus's when there are any, changed.
        pub fn make(
            f: *Self,
            alloc: std.mem.Allocator,
            random: *std.Random,
            corpus: []const []const u8,
        ) error{OutOfMemory}![]const u8 {
            assert(f.memory.decoders.live == 0);
            const files = starting_files(corpus, Kind.corpus);
            const source = files[random.uintLessThan(u32, @intCast(files.len))];
            assert(source.len <= std.math.maxInt(u32));
            return Kind.made(alloc, random, source);
        }

        pub fn check(f: *Self, input: []const u8) void {
            assert(input.len <= std.math.maxInt(u32));
            f.memory.begin();
            defer f.memory.end();
            const outcome = Kind.checked(f.memory.gpa(), input) catch |err| {
                std.debug.panic("fuzz {s}: {t}", .{ Kind.name, err });
            };
            f.tally.note(outcome);
            assert(f.memory.decoders.live == 0); // The picture layer's memory given back
        }
    };
}

/// A format's run as `fuzz` asks it, for a format whose `Format` is set up by `init`,
/// counts its outcomes in `tally` and lets go of its memory by `deinit`: its regressions
/// `kept`, then its inputs.
pub fn fuzz_format(
    comptime Format: type,
    run: *const Run,
    kept: []const []const u8,
) Error!Tally {
    assert(run.input_ms_max > 0);
    var f: Format = undefined;
    f.init() catch return error.OutOfMemory;
    defer f.deinit();
    try drive(run, Format, &f, kept);
    const counted = f.tally.counts.get(.read) + f.tally.counts.get(.refused);
    assert(counted == run.iterations + kept.len);
    if (run.verbose) f.tally.print(run.format);
    return f.tally;
}

/// `input` alone, as a run would check it: a saved one read again.
pub fn replay_format(comptime Format: type, input: []const u8) Error!void {
    var f: Format = undefined;
    f.init() catch return error.OutOfMemory;
    defer f.deinit();
    f.check(input);
    f.tally.print("replay");
}

/// What makes one of a format's regressions, in the allocator it's given.
pub const Maker = *const fn (std.mem.Allocator) error{OutOfMemory}![]const u8;

/// The inputs `makers` make, in order, in `alloc`: a format's regressions.
pub fn made_all(
    alloc: std.mem.Allocator,
    makers: []const Maker,
) error{OutOfMemory}![]const []const u8 {
    assert(makers.len <= std.math.maxInt(u32));
    const inputs = try alloc.alloc([]const u8, makers.len);
    for (makers, inputs) |maker, *input| input.* = try maker(alloc);
    assert(inputs.len == makers.len);
    return inputs;
}

/// A random source for the choices a check makes (a size, a scale), from the input
/// alone, so a saved input is checked again exactly as it was.
pub fn input_random(input: []const u8) std.Random.DefaultPrng {
    return .init(std.hash.Wyhash.hash(0, input));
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
