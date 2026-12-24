//! Runs noface's readers of outside files on inputs made to break them, and stops at
//! the first that crashes noface, takes longer than it may, leaks, or reads a file
//! wrong: a file of any bytes must be read or refused, never take the reader down or
//! hang it, and a file written another way the format allows must read the same. Each
//! format is a module of its own in fuzz/, which makes its inputs from its starting
//! files (src/testdata/fuzz.zig, or a corpus folder's) or whole, and runs them through
//! noface's real entry points with the device's memory; fuzz/common.zig is what they
//! share: the run, a watchdog for hangs, the memory checked after every input, and the
//! input being run, saved to a file in the folder the run is in when it fails
//! (`fuzz-<format>-<crash|hang|slow>.bin`). Plain damage is fuzz/mutate.zig's, for
//! every format; damage of a format's own shape is its module's.
//!
//! Usage (`zig build fuzz -- <format> [iterations] [seed] [corpus folder] [input ms]`):
//!   fuzz jpeg 300000 7
//!   fuzz pdf 200000 7 ~/.cache/noface-conformance/pdfjs
//!   fuzz pdf replay fuzz-pdf-crash.bin
//! Each input is made from the seed and its own number alone, so a run with the same
//! seed makes the same inputs. A format's inputs that once broke a reader
//! (fuzz/<format>_regressions.zig) run first, every time. `replay` runs one saved input
//! alone. A short run of each format is a unit test, which `zig build test` runs.
const std = @import("std");
const core = @import("core");
const common = @import("fuzz/common.zig");
const ccitt = @import("fuzz/ccitt.zig");
const epub = @import("fuzz/epub.zig");
const jpeg = @import("fuzz/jpeg.zig");
const jbig2 = @import("fuzz/jbig2.zig");
const jpx = @import("fuzz/jpx.zig");
const pdf = @import("fuzz/pdf.zig");
const png = @import("fuzz/png.zig");
const svg = @import("fuzz/svg.zig");
const webp = @import("fuzz/webp.zig");
const zip = @import("fuzz/zip.zig");
const assert = std.debug.assert;

/// A format fuzzed: the name it's asked for by, its run, and the longest one of its
/// inputs may take unless asked, in processor time (common.zig `Run`).
const Format = struct {
    name: []const u8,
    fuzz: *const fn (run: *const common.Run) common.Error!void,
    replay: *const fn (input: []const u8) common.Error!void,
    input_ms_max: u64,
};

/// Every format fuzzed: one more is a module in fuzz/ and its row here.
const formats = [_]Format{
    .{
        .name = "ccitt",
        .fuzz = ccitt.fuzz,
        .replay = ccitt.replay,
        .input_ms_max = ccitt.input_ms_max,
    },
    .{
        .name = "epub",
        .fuzz = epub.fuzz,
        .replay = epub.replay,
        .input_ms_max = epub.input_ms_max,
    },
    .{
        .name = "jpeg",
        .fuzz = jpeg.Picture.fuzz,
        .replay = jpeg.Picture.replay,
        .input_ms_max = jpeg.input_ms_max,
    },
    .{
        .name = "jbig2",
        .fuzz = jbig2.fuzz,
        .replay = jbig2.replay,
        .input_ms_max = jbig2.input_ms_max,
    },
    .{
        .name = "jpx",
        .fuzz = jpx.Picture.fuzz,
        .replay = jpx.Picture.replay,
        .input_ms_max = jpx.input_ms_max,
    },
    .{
        .name = "pdf",
        .fuzz = pdf.fuzz,
        .replay = pdf.replay,
        .input_ms_max = pdf.input_ms_max,
    },
    .{
        .name = "png",
        .fuzz = png.Picture.fuzz,
        .replay = png.Picture.replay,
        .input_ms_max = png.input_ms_max,
    },
    .{
        .name = "svg",
        .fuzz = svg.fuzz,
        .replay = svg.replay,
        .input_ms_max = svg.input_ms_max,
    },
    .{
        .name = "webp",
        .fuzz = webp.Picture.fuzz,
        .replay = webp.Picture.replay,
        .input_ms_max = webp.input_ms_max,
    },
    .{
        .name = "zip",
        .fuzz = zip.fuzz,
        .replay = zip.replay,
        .input_ms_max = zip.input_ms_max,
    },
};

comptime {
    for (formats, 0..) |format, index| {
        for (formats[index + 1 ..]) |other| assert(!std.mem.eql(u8, format.name, other.name));
    }
}

const iterations_default = 10_000;
/// The most a corpus's file may hold to be read in: larger ones are passed over.
const corpus_file_bytes_max = 8 << 20;

const usage =
    \\usage: fuzz <format> [iterations] [seed] [corpus folder] [input ms]
    \\       fuzz <format> replay <file>
    \\formats:
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 2) return fail_usage();
    const format = for (formats) |f| {
        if (std.mem.eql(u8, f.name, args[1])) break f;
    } else return fail_usage();
    assert(format.name.len > 0);
    if (args.len == 4 and std.mem.eql(u8, args[2], "replay")) {
        return format.replay(try core.file.map(args[3]));
    }
    const iterations = if (args.len > 2)
        try std.fmt.parseInt(u64, args[2], 10)
    else
        iterations_default;
    const seed = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else 1;
    const corpus = if (args.len > 4) try read_corpus(init.io, gpa, args[4]) else &.{};
    const ms = if (args.len > 5) try std.fmt.parseInt(u64, args[5], 10) else format.input_ms_max;
    const run: common.Run = .{
        .io = init.io,
        .format = format.name,
        .iterations = iterations,
        .seed = seed,
        .corpus = corpus,
        .input_ms_max = @max(1, ms),
        .verbose = true,
    };
    assert(run.format.len > 0);
    std.debug.print("fuzz {s}: {d} inputs, seed {d}, {d} corpus files\n", .{
        run.format, run.iterations, run.seed, corpus.len,
    });
    try format.fuzz(&run);
    std.debug.print("fuzz {s}: none crashed or hung\n", .{run.format});
}

fn fail_usage() noreturn {
    std.debug.print("{s}", .{usage});
    for (formats) |f| std.debug.print("  {s}\n", .{f.name});
    std.process.exit(2);
}

/// Every file in `folder` no larger than `corpus_file_bytes_max`, in `gpa`.
fn read_corpus(io: std.Io, gpa: std.mem.Allocator, folder: []const u8) ![]const []const u8 {
    assert(folder.len > 0);
    var dir = try std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
    defer dir.close(io);
    var files: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const limit: std.Io.Limit = .limited(corpus_file_bytes_max);
        const data = dir.readFileAlloc(io, entry.name, gpa, limit) catch |err| switch (err) {
            error.StreamTooLong => continue, // Too large to fuzz quickly: passed over
            else => return err,
        };
        try files.append(gpa, data);
    }
    assert(files.items.len <= std.math.maxInt(u32));
    return files.items;
}

/// Whether a crash's input has been saved: a crash in the saving itself goes straight to
/// Zig's report, never round its handler again.
var crashed: std.atomic.Value(bool) = .init(false);

/// A crash says which input it was, and saves it, before Zig's own report.
pub const panic = std.debug.FullPanic(struct {
    fn on_panic(msg: []const u8, first: ?usize) noreturn { // usize: Zig's panic handler signature
        if (!crashed.swap(true, .acq_rel)) common.save_current("crash");
        std.debug.defaultPanic(msg, first);
    }
}.on_panic);

/// A bad read or a stack run out (a crash, not a panic) says which input it was too.
pub const debug = struct {
    // Assertions: a crash's own handler, where one failing would only hide the crash
    pub fn handleSegfault(
        addr: ?usize, // usize: Zig's signal handler signature
        name: []const u8,
        registers: ?std.debug.CpuContextPtr,
    ) noreturn {
        if (!crashed.swap(true, .acq_rel)) common.save_current("crash");
        std.debug.defaultHandleSegfault(addr, name, registers);
    }
};

test {
    _ = common;
    _ = ccitt;
    _ = @import("fuzz/mutate.zig");
    _ = @import("fuzz/deflate.zig");
    _ = epub;
    _ = jpeg;
    _ = jbig2;
    _ = jpx;
    _ = pdf;
    _ = png;
    _ = svg;
    _ = webp;
    _ = zip;
}
