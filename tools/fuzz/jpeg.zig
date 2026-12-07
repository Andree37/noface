//! JPEG pictures made to break noface's decoder: the starting files damaged byte by
//! byte, or segment by segment (dropped, repeated, swapped), decoded at every scale to
//! their own size or any other, straight and through the picture layer the app draws
//! with. A picture decoded must have the size its header gives, read the same way.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const mutate = @import("mutate.zig");
const pictures = @import("pictures.zig");
const regressions = @import("jpeg_regressions.zig");
const Allocator = std.mem.Allocator;
const Reading = pictures.Reading;

/// A JPEG's tables and frame are in its first few hundred bytes: half the damage goes
/// there, where it reaches the most of the decoder.
const head_bytes = 700;
/// The most segments a picture is cut into to be put together again: more than any
/// starting file has.
const pieces_max = 64;
/// The most segments dropped, repeated or swapped in one picture.
const moves_max = 3;

/// A marker's first byte, the start and end of the picture, a scan's start, and the
/// markers that stand alone, without a length (B.1.1.3): the restarts, and TEM.
const prefix = 0xff;
const start_of_image = [_]u8{ prefix, 0xd8 };
const end_of_image = [_]u8{ prefix, 0xd9 };
const scan_code = 0xda;
const restart_first = 0xd0;
const restart_last = 0xd7;
const temporary = 0x01;

pub const Format = struct {
    memory: common.Memory,
    tally: common.Tally = .{},

    pub fn init(f: *Format) !void {
        f.* = .{ .memory = undefined };
        try f.memory.init();
        assert(f.memory.decoders.live == 0);
        assert(f.tally.counts.get(.read) == 0);
    }

    pub fn deinit(f: *Format) void {
        f.memory.deinit();
    }

    /// A starting file damaged: byte by byte, or by its segments.
    pub fn make(
        f: *Format,
        alloc: Allocator,
        random: *std.Random,
        corpus: []const []const u8,
    ) error{OutOfMemory}![]const u8 {
        assert(f.memory.decoders.live == 0);
        const files = common.starting_files(corpus, &core.fuzz_corpus.jpegs);
        const source = files[random.uintLessThan(u32, @intCast(files.len))];
        assert(source.len <= std.math.maxInt(u32));
        if (random.uintLessThan(u8, 3) == 0) return restructured(alloc, random, source);
        return mutate.damaged(alloc, random, source, head_bytes);
    }

    /// `input` decoded straight, then through the picture layer, at a scale and sizes
    /// chosen from its bytes.
    pub fn check(f: *Format, input: []const u8) void {
        assert(input.len <= std.math.maxInt(u32));
        f.memory.begin();
        defer f.memory.end();
        var prng = common.input_random(input);
        const random = prng.random();
        const gpa = f.memory.gpa();
        f.tally.note(decoded(gpa, random, input));
        _ = pictures.through_image(gpa, random, input) catch |err| {
            std.debug.panic("fuzz jpeg: {t}", .{err});
        };
        assert(f.memory.decoders.live == 0); // The picture layer's memory given back
    }
};

pub fn fuzz(run: *const common.Run) common.Error!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    _ = try common.fuzz_format(Format, run, try regressions.all(arena.allocator()));
}

pub fn replay(input: []const u8) common.Error!void {
    return common.replay_format(Format, input);
}

fn decode(work: Allocator, data: []const u8, sink: *core.rows.Sink, reading: Reading) bool {
    core.jpeg.decode_rows(work, data, sink, reading.scale, reading.colour) catch return false;
    return true;
}

/// `input` decoded at a random scale, its components read in any of the ways asked of
/// the decoder, to its own size there or any other.
fn decoded(gpa: Allocator, random: std.Random, input: []const u8) common.Outcome {
    const reading = Reading{
        .scale = random.enumValue(core.cover.Scale),
        .colour = random.enumValue(core.jpeg.ColourReading),
    };
    const own = core.jpeg.frame_size(input);
    const size = pictures.own_or_any(random, own, reading.scale);
    assert(size.width > 0);
    const picture = pictures.decoded_at(gpa, decode, input, reading, size) orelse {
        return .refused;
    };
    gpa.free(picture.pixels);
    // A picture decoded has the size its header gives, read the same way: its rows
    // came at that size at its scale, whatever size they were made
    const whole = own.?;
    const scaled = pictures.at_scale(whole, reading.scale);
    assert(picture.source.width == scaled.width);
    assert(picture.source.height == scaled.height);
    return .read;
}

/// `source` cut into its segments, each scan with its coded data, and put together
/// again with a few of them dropped, repeated or swapped.
fn restructured(alloc: Allocator, random: *std.Random, source: []const u8) ![]const u8 {
    var pieces: [pieces_max][]const u8 = undefined;
    const count = segments(source, &pieces);
    if (count < 2) return mutate.damaged(alloc, random, source, head_bytes);
    var order: [pieces_max]u8 = undefined;
    for (order[0..count], 0..) |*place, index| place.* = @intCast(index);
    var length = count;
    for (0..1 + random.uintLessThan(u32, moves_max)) |_| {
        const first = random.uintLessThan(u32, length);
        const second = random.uintLessThan(u32, length);
        switch (random.uintLessThan(u8, 3)) {
            0 => if (length > 1) {
                std.mem.copyForwards(u8, order[first .. length - 1], order[first + 1 .. length]);
                length -= 1;
            },
            1 => if (length < pieces_max) {
                order[length] = order[first];
                length += 1;
            },
            else => std.mem.swap(u8, &order[first], &order[second]),
        }
    }
    assert(length >= 1);
    assert(length <= pieces_max);
    return joined(alloc, order[0..length], &pieces);
}

/// The picture's segments after its start marker, as far as its end marker or the
/// first byte that starts none: a scan's coded data kept with its header.
fn segments(source: []const u8, pieces: *[pieces_max][]const u8) u32 {
    assert(source.len <= std.math.maxInt(u32));
    if (!std.mem.startsWith(u8, source, &start_of_image)) return 0;
    var count: u32 = 0;
    var at: u32 = start_of_image.len;
    // Each turn takes a segment of at least two bytes
    while (at + 4 <= source.len and count < pieces_max) {
        if (source[at] != prefix) break;
        const code = source[at + 1];
        if (code == end_of_image[1]) break;
        const length = std.mem.readInt(u16, source[at + 2 ..][0..2], .big);
        var end: u32 = at + 2 + length;
        if (end > source.len) break;
        if (code == scan_code) end = coded_end(source, end);
        pieces[count] = source[at..end];
        count += 1;
        at = end;
    }
    assert(count <= pieces_max);
    return count;
}

/// Where a scan's coded data from `start` ends: at a marker that's neither a stuffed
/// zero nor a restart.
fn coded_end(source: []const u8, start: u32) u32 {
    assert(start <= source.len);
    assert(source.len <= std.math.maxInt(u32));
    var at = start;
    // Each turn moves a byte on
    while (at + 1 < source.len) : (at += 1) {
        if (source[at] != prefix) continue;
        const code = source[at + 1];
        const restart = code >= restart_first and code <= restart_last;
        if (code != 0 and code != prefix and !restart and code != temporary) return at;
    }
    return @intCast(source.len);
}

/// The pieces in `order`, between a start and an end marker, in `alloc`.
fn joined(alloc: Allocator, order: []const u8, pieces: *const [pieces_max][]const u8) ![]u8 {
    assert(order.len <= pieces_max);
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(alloc, &start_of_image);
    for (order) |index| try bytes.appendSlice(alloc, pieces[index]);
    try bytes.appendSlice(alloc, &end_of_image);
    assert(bytes.items.len >= start_of_image.len + end_of_image.len);
    return bytes.items;
}

test "a picture cut into its segments and joined again in order is itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (core.fuzz_corpus.jpegs) |source| {
        var pieces: [pieces_max][]const u8 = undefined;
        const count = segments(source, &pieces);
        try std.testing.expect(count >= 3);
        var order: [pieces_max]u8 = undefined;
        for (order[0..count], 0..) |*place, index| place.* = @intCast(index);
        const again = try joined(arena.allocator(), order[0..count], &pieces);
        try std.testing.expectEqualSlices(u8, source, again);
    }
}

test "a short run of damaged JPEGs and every regression: none crashes, hangs or leaks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const kept = try regressions.all(arena.allocator());
    const tally = try common.fuzz_format(Format, &test_run, kept);
    try std.testing.expect(tally.counts.get(.read) > 0);
    try std.testing.expect(tally.counts.get(.refused) > 0);
}

const test_run: common.Run = .{
    .io = std.testing.io,
    .format = "jpeg",
    .iterations = 300,
    .seed = 0x6a706567,
    .corpus = &.{},
    .input_ms_max = 2000,
    .verbose = false,
};
