//! JPEG pictures made to break noface's decoder: the starting files damaged byte by
//! byte, or segment by segment (dropped, repeated, swapped), decoded at every scale a
//! JPEG decodes at itself (to an eighth: smaller, the picture layer scales its rows) to
//! their own size or any other, straight and through the picture layer the app draws
//! with. A picture decoded must have the size its header gives, read the same way.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const mutate = @import("mutate.zig");
const pictures = @import("pictures.zig");
const regressions_made = @import("jpeg_regressions.zig");
const Allocator = std.mem.Allocator;
const Workspace = core.workspace.Workspace;
const Reading = pictures.Reading;

/// A JPEG's tables and frame are in its first few hundred bytes: half the damage goes
/// there, where it reaches the most of the decoder.
const head_bytes = 700;
/// The most segments a picture is cut into to be put together again: more than any
/// starting file has.
const pieces_max = 64;

/// The start and end of the picture, the markers its segments are put between.
const start_of_image = [_]u8{ 0xff, 0xd8 };
const end_of_image = [_]u8{ 0xff, 0xd9 };
const frame: mutate.Frame = .{ .head = &start_of_image, .tail = &end_of_image };

pub const Picture = pictures.PictureFormat(struct {
    pub const name = "jpeg";
    pub const corpus = &core.fuzz_corpus.jpegs;
    pub const regressions = &regressions_made.makers;
    /// A starting file damaged: byte by byte, or by its segments.
    pub const made = pictures.RestructuredOrDamaged(head_bytes, restructured).made;
    pub const frame_size = core.jpeg.frame_size;

    pub fn decode(
        work: *Workspace,
        data: []const u8,
        sink: *core.rows.Sink,
        reading: Reading,
    ) bool {
        assert(data.len <= std.math.maxInt(u32));
        assert(sink.mode == .waiting);
        core.jpeg.decode_rows(work, data, sink, reading.scale, reading.colour) catch return false;
        return true;
    }

    /// At a random scale a JPEG decodes at itself, its components read in any of the
    /// ways asked of the decoder.
    pub fn reading_chosen(random: std.Random) Reading {
        const eighth = @backingInt(core.decoded.Scale.eighth);
        return .{
            .scale = @fromBackingInt(random.uintAtMost(u3, eighth)),
            .colour = random.enumValue(core.decoded.ColourReading),
        };
    }

    /// A picture decoded has the size its header gives, read the same way: its rows
    /// came at that size at its scale, whatever size they were made.
    pub fn answered(straight: *const pictures.Straight) error{OutOfMemory}!void {
        const picture = straight.picture orelse return;
        const scaled = pictures.at_scale(straight.own.?, straight.reading.scale);
        assert(picture.source.width == scaled.width);
        assert(picture.source.height == scaled.height);
    }
});
const Format = Picture.Format;

/// `source` cut into its segments, each scan with its coded data, and put together
/// again with a few of them dropped, repeated or swapped.
fn restructured(
    alloc: Allocator,
    random: *std.Random,
    source: []const u8,
) error{OutOfMemory}![]const u8 {
    var pieces: [pieces_max][]const u8 = undefined;
    const count = segments(source, &pieces);
    if (count < 2) return mutate.damaged(alloc, random, source, head_bytes);
    const again = try mutate.reassembled(alloc, random, frame, &pieces, count);
    assert(again.count >= 1);
    assert(again.bytes.len >= start_of_image.len + end_of_image.len);
    return again.bytes;
}

/// The picture's segments after its start marker as the decoder meets them
/// (`core.jpeg.Pieces`), as far as its end marker or where its walk stops: a scan's
/// coded data kept with its header.
fn segments(source: []const u8, pieces: *[pieces_max][]const u8) u32 {
    assert(source.len <= std.math.maxInt(u32));
    var walk = core.jpeg.Pieces.init(source) orelse return 0;
    var count: u32 = 0;
    while (count < pieces_max) {
        const piece = walk.next() orelse break;
        pieces[count] = source[piece.start..piece.end];
        count += 1;
    }
    assert(count <= pieces_max);
    return count;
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
        const again = try mutate.joined(arena.allocator(), frame, &pieces, order[0..count]);
        try std.testing.expectEqualSlices(u8, source, again);
    }
}

test "a short run of damaged JPEGs and every regression: none crashes, hangs or leaks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const kept = try common.made_all(arena.allocator(), &regressions_made.makers);
    const tally = try common.fuzz_format(Format, &test_run, kept);
    try std.testing.expect(tally.counts.get(.read) > 0);
    try std.testing.expect(tally.counts.get(.refused) > 0);
}

/// The longest one input may take, in processor time: a page's time on the device,
/// as a hang detector's limit (common.zig `page_ms`).
pub const input_ms_max = common.page_ms;

const test_run: common.Run = .{
    .io = std.testing.io,
    .format = "jpeg",
    .iterations = 300,
    .seed = 0x6a706567,
    .corpus = &.{},
    .input_ms_max = input_ms_max,
    .verbose = false,
};
