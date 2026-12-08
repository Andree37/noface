//! JPEG 2000 pictures made to break noface's decoder: the starting files damaged byte
//! by byte, or a codestream's marker segments (its main header's, and each tile-part
//! whole) dropped, repeated and swapped, decoded at every scale to their own size or
//! any other, straight and through the picture layer the app draws with: its components
//! taken as a PDF may ask (a colour space, an index, its opacity), and its work held to
//! a budget of any size. A picture decoded must have given its rows at no more than its
//! header's size at that scale.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const mutate = @import("mutate.zig");
const pictures = @import("pictures.zig");
const Allocator = std.mem.Allocator;
const Reading = pictures.Reading;

/// A codestream's main header is in its first few hundred bytes: half the damage goes
/// there, where it reaches the most of the decoder.
const head_bytes = 300;
/// The most pieces a codestream is cut into to be put together again: more than any
/// starting file has.
const pieces_max = 64;
/// The most pieces dropped, repeated or swapped in one picture.
const moves_max = 3;
/// A codestream's start (SOC), and the marker of a tile-part's start (SOT).
const start_of_codestream = [_]u8{ 0xff, 0x4f };
const start_of_tile = 0xff90;
/// SOT's own bytes past its marker before Psot, its length from SOT's start (A.4.2).
const psot_at = 2 + 2 + 2;

pub const Format = common.FileFormat(struct {
    pub const name = "jpx";
    pub const corpus = &core.fuzz_corpus.jpxs;

    /// A starting file damaged: byte by byte, or by its marker segments.
    // Assertions: its source's bounds are FileFormat.make's, past this one
    pub fn made(
        alloc: Allocator,
        random: *std.Random,
        source: []const u8,
    ) error{OutOfMemory}![]const u8 {
        if (random.uintLessThan(u8, 3) == 0) return restructured(alloc, random, source);
        return mutate.damaged(alloc, random, source, head_bytes);
    }

    /// `input` decoded straight, then through the picture layer, at a scale and sizes
    /// chosen from its bytes.
    pub fn checked(gpa: Allocator, input: []const u8) !common.Outcome {
        var prng = common.input_random(input);
        const random = prng.random();
        const outcome = decoded(gpa, random, input);
        _ = try pictures.through_image(gpa, random, input);
        return outcome;
    }
});

pub fn fuzz(run: *const common.Run) common.Error!void {
    _ = try common.fuzz_format(Format, run, &.{});
}

pub fn replay(input: []const u8) common.Error!void {
    return common.replay_format(Format, input);
}

fn decode(work: Allocator, data: []const u8, sink: *core.rows.Sink, reading: Reading) bool {
    // The input's own bytes choose what its components are taken as, and how much
    // work it may do: as a PDF asks, and down to none
    assert(data.len <= std.math.maxInt(u32));
    assert(sink.mode == .waiting);
    var prng = common.input_random(data);
    const random = prng.random();
    var table: [256]u8 = undefined;
    random.bytes(&table);
    const components: core.jpx.Components = switch (random.uintLessThan(u8, 6)) {
        0 => .gray,
        1 => .rgb,
        2 => .cmyk,
        3 => .{ .indexed = &table },
        4 => .opacity,
        else => .own,
    };
    const most = std.math.maxInt(u64);
    var budget: core.jpx.Budget = .{
        .left = if (random.boolean()) most else random.uintLessThan(u64, work_most),
    };
    const jpx_reading: core.jpx.Reading = .{
        .colour = reading.colour,
        .components = components,
        .budget = &budget,
    };
    core.jpx.decode_rows(work, data, sink, reading.scale, jpx_reading) catch return false;
    return true;
}

/// The most work a budget is given at random: as much as a small picture's decoding
/// takes, so both ends are met.
const work_most = 1 << 20;

/// `input` decoded at a random scale, its components read in any of the ways asked of
/// the decoder, to its own size there or any other.
fn decoded(gpa: Allocator, random: std.Random, input: []const u8) common.Outcome {
    const reading = Reading{
        .scale = random.enumValue(core.cover.Scale),
        .colour = random.enumValue(core.jpeg.ColourReading),
    };
    const own = core.jpx.frame_size(input);
    const size = pictures.own_or_any(random, own, reading.scale);
    assert(size.width > 0);
    const picture = pictures.decoded_at(gpa, decode, input, reading, size) orelse {
        return .refused;
    };
    gpa.free(picture.pixels);
    // Its rows came at its size at the scale, on the reference grid's corner a little
    // more or less: one sample either way of the whole picture divided
    const scaled = pictures.at_scale(own.?, reading.scale);
    assert(picture.source.width <= scaled.width + 1);
    assert(picture.source.height <= scaled.height + 1);
    return .read;
}

/// A codestream cut into its marker segments, each tile-part whole, and put together
/// again with a few of them dropped, repeated or swapped. A JP2 file is damaged instead.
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
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(alloc, &start_of_codestream);
    for (order[0..length]) |index| try bytes.appendSlice(alloc, pieces[index]);
    return bytes.items;
}

/// The codestream's pieces after SOC: each marker segment of its main header, then each
/// tile-part by its Psot, the rest of the file the last; none for a file that isn't a
/// codestream, or one whose lengths run past it.
fn segments(source: []const u8, pieces: *[pieces_max][]const u8) u32 {
    assert(source.len <= std.math.maxInt(u32));
    if (!std.mem.startsWith(u8, source, &start_of_codestream)) return 0;
    var count: u32 = 0;
    var at: u32 = start_of_codestream.len;
    while (count < pieces_max and at + 4 <= source.len) {
        const code = std.mem.readInt(u16, source[at..][0..2], .big);
        var end: u64 = at + 2 + @as(u64, std.mem.readInt(u16, source[at + 2 ..][0..2], .big));
        if (code == start_of_tile) {
            if (at + psot_at + 4 > source.len) break;
            const psot = std.mem.readInt(u32, source[at + psot_at ..][0..4], .big);
            end = if (psot == 0) source.len else @as(u64, at) + psot;
        }
        if (end > source.len or end <= at) break;
        pieces[count] = source[at..@intCast(end)];
        count += 1;
        at = @intCast(end);
    }
    if (at < source.len and count < pieces_max) {
        pieces[count] = source[at..];
        count += 1;
    }
    assert(count <= pieces_max);
    return count;
}

test "a codestream cut into its pieces and joined again in order is itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cut: u32 = 0;
    for (core.fuzz_corpus.jpxs) |source| {
        var pieces: [pieces_max][]const u8 = undefined;
        const count = segments(source, &pieces);
        if (count == 0) continue; // A JP2 file
        cut += 1;
        try std.testing.expect(count >= 3);
        var joined: std.ArrayList(u8) = .empty;
        try joined.appendSlice(arena.allocator(), &start_of_codestream);
        for (pieces[0..count]) |piece| try joined.appendSlice(arena.allocator(), piece);
        try std.testing.expectEqualSlices(u8, source, joined.items);
    }
    try std.testing.expect(cut > 0);
}

test "a short run of damaged JPEG 2000 pictures: none crashes, hangs or leaks" {
    const tally = try common.fuzz_format(Format, &test_run, &.{});
    try std.testing.expect(tally.counts.get(.read) > 0);
    try std.testing.expect(tally.counts.get(.refused) > 0);
}

const test_run: common.Run = .{
    .io = std.testing.io,
    .format = "jpx",
    .iterations = 300,
    .seed = 0x6a7078,
    .corpus = &.{},
    .input_ms_max = 2000,
    .verbose = false,
};
