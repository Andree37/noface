//! What every format's fuzzing shares (tools/fuzz.zig): the run as asked for, the loop that
//! makes each input and runs it, a watchdog for hangs, and the input being run, saved when
//! it breaks noface. What a format gives it is in docs/DEVELOPING.md, "Fuzzing".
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
    /// processor time.
    input_ms_max: u64,
    /// Whether to say how it goes as it runs: not in the unit tests.
    verbose: bool,
};

/// The longest the device may take to draw a page: what a format's inputs are allowed here,
/// where they run faster, as a hang detector's limit.
pub const page_ms: u64 = core.device.page_draw_ms_max(core.device.target);

comptime {
    assert(page_ms > watch_poll_ms);
}

/// How often the watchdog looks at the input being run.
const watch_poll_ms = 50;
/// The number the first of a format's kept inputs is run under, past any input a run makes,
/// so that a regression's number says it's one.
const kept_first = 1 << 62;
/// How often a long run says how far it's got, in inputs.
const progress_every = 10_000;

/// The input being run, for the watchdog and the crash handler to save: written before
/// each input starts, read only once it has gone wrong.
pub const Current = struct {
    /// The folder the run is in, where an input is saved: its whole path, as `core.file`
    /// syncs the folder a file's path names.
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

/// Writes the input being run to `fuzz-<format>-<why>.bin` in the folder the run is in, and
/// says where. For a crash's handler or the watchdog: what it can't save, it says unsaved.
pub fn save_current(why: []const u8) void {
    assert(why.len > 0);
    var file_buffer: [core.file.path_bytes_max]u8 = undefined;
    var name_buffer: [core.file.path_bytes_max]u8 = undefined;
    const file = std.fmt.bufPrint(&file_buffer, "fuzz-{s}-{s}.bin", .{ current.format, why }) catch
        "";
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
        assert(w.stop.load(.acquire));
    }
};

/// Runs `kept`, the format's inputs that once broke noface, then makes `run.iterations`
/// inputs, each from the run's seed and its own number alone: `TooSlow` for one too slow.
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
    const folder_len = std.process.currentPath(run.io, &folder_buffer) catch
        return error.SystemResources;
    current = .{ .folder = folder_buffer[0..folder_len], .format = run.format, .seed = run.seed };
    assert(current.folder[0] == '/');
    var slowest: Slowest = .{};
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
        current.index = index;
        const not_made_yet = "";
        current.input = not_made_yet;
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
    const none_running = 0;
    assert(current.started_us.load(.acquire) == none_running);
    assert(run.input_ms_max > 0);
    current.index = index;
    current.input = input;
    const started = @max(none_running + 1, cpu_us(run.io));
    current.started_us.store(started, .release);
    format.check(input);
    const took_us = cpu_us(run.io) -| started;
    current.started_us.store(none_running, .release);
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

/// What a format's checks take memory from, checked after every input, as a leak is a finding
/// like a crash: an allocator, and the decoders' budget, each to hold what it held before.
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

/// How a format's inputs came out: read as files of their kind, or refused. Either is right
/// for a damaged file.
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

/// A format whose inputs are its starting files, `Kind.corpus`, changed by `Kind.made`, each
/// checked by `Kind.checked` in the fuzzer's `Memory`, which must be left as it was.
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
            assert(f.memory.decoders.live == 0);
        }
    };
}

/// A format's run as `fuzz` asks it: its regressions `kept`, then its inputs, checked by a
/// `Format` that counts them in its `tally`.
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
    const golden_ratio_bits = 0x9e3779b97f4a7c15;
    const splitmix64_constant = 0xbf58476d1ce4e5b9;
    var mixed = seed ^ (index *% golden_ratio_bits);
    mixed ^= mixed >> 31;
    mixed *%= splitmix64_constant;
    mixed ^= mixed >> 27;
    return mixed;
}

test "inputs are seeded by the run's seed and their number, each unlike its neighbour" {
    try std.testing.expectEqual(input_seed(7, 3), input_seed(7, 3));
    try std.testing.expect(input_seed(7, 3) != input_seed(7, 4));
    try std.testing.expect(input_seed(7, 3) != input_seed(8, 3));
}
