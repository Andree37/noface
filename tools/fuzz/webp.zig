//! WebP pictures made to break noface's decoder: the starting files damaged byte by
//! byte, or their RIFF chunks dropped, repeated and swapped, one chunk's size made
//! another, and the file's own size left as it was or made right, decoded to their own
//! size or any other, straight and through the picture layer the app draws with. A
//! picture decoded must have given its rows at its header's size: its canvas's.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const mutate = @import("mutate.zig");
const pictures = @import("pictures.zig");
const Allocator = std.mem.Allocator;
const Reading = pictures.Reading;

/// The chunk headers and a bitstream's own header are in a file's first bytes: half the
/// damage goes there.
const head_bytes = 64;
/// The file header (RFC 9649, 2.4) and a chunk's (2.3).
const file_header_bytes = 12;
const chunk_header_bytes = 8;
/// The most chunks a file is cut into to be put together again: more than any starting
/// file has.
const pieces_max = 32;

pub const Format = common.FileFormat(struct {
    pub const name = "webp";
    pub const corpus = &core.fuzz_corpus.webps;

    /// A starting file damaged: byte by byte, or by its chunks.
    // Assertions: its source's bounds are FileFormat.make's, past this one
    pub fn made(
        alloc: Allocator,
        random: *std.Random,
        source: []const u8,
    ) error{OutOfMemory}![]const u8 {
        if (random.uintLessThan(u8, 3) == 0) return restructured(alloc, random, source);
        return mutate.damaged(alloc, random, source, head_bytes);
    }

    /// `input` decoded straight, then through the picture layer, at sizes chosen from
    /// its bytes.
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
    assert(reading.scale == .whole); // A WebP is decoded whole, made smaller by the sink
    assert(sink.mode == .waiting);
    core.webp.decode_rows(work, data, sink) catch return false;
    return true;
}

/// A WebP is decoded whole, its samples as they are: no other reading is asked of it.
const whole = Reading{ .scale = .whole, .colour = .adobe };

/// `input` decoded to its own size or any other: its rows given at its canvas's size.
fn decoded(gpa: Allocator, random: std.Random, input: []const u8) common.Outcome {
    const own = core.webp.frame_size(input);
    const size = pictures.own_or_any(random, own, whole.scale);
    assert(size.width > 0);
    const picture = pictures.decoded_at(gpa, decode, input, whole, size) orelse {
        return .refused;
    };
    gpa.free(picture.pixels);
    assert(std.meta.eql(picture.source, own.?));
    return .read;
}

/// A file cut into its chunks and put together again with a few of them dropped,
/// repeated or swapped, sometimes one chunk's size changed, under a file header whose
/// size is the new file's, or the old one's.
fn restructured(alloc: Allocator, random: *std.Random, source: []const u8) ![]const u8 {
    var pieces: [pieces_max][]const u8 = undefined;
    const count = chunks(source, &pieces);
    if (count < 1) return mutate.damaged(alloc, random, source, head_bytes);
    var order: [pieces_max]u8 = undefined;
    for (order[0..count], 0..) |*place, index| place.* = @intCast(index);
    const length = mutate.moved(random, &order, count);
    assert(length >= 1);
    assert(length <= pieces_max);
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(alloc, source[0..file_header_bytes]);
    for (order[0..length]) |index| try bytes.appendSlice(alloc, pieces[index]);
    if (random.boolean()) {
        const size: u32 = @intCast(bytes.items.len - 8);
        std.mem.writeInt(u32, bytes.items[4..8], size, .little);
    }
    if (random.boolean()) resized(random, bytes.items, length);
    assert(bytes.items.len >= file_header_bytes);
    return bytes.items;
}

/// One chunk's size, among the first `count`, made another: none, a little more or
/// less, or anything.
fn resized(random: *std.Random, file: []u8, count: u32) void {
    assert(count >= 1);
    assert(file.len >= file_header_bytes);
    var at: u64 = file_header_bytes;
    const chosen = random.uintLessThan(u32, count);
    for (0..chosen) |_| {
        if (at + chunk_header_bytes > file.len) return;
        const size = std.mem.readInt(u32, file[@intCast(at + 4)..][0..4], .little);
        at += chunk_header_bytes + @as(u64, size) + (size & 1);
    }
    if (at + chunk_header_bytes > file.len) return;
    const field = file[@intCast(at + 4)..][0..4];
    const size = std.mem.readInt(u32, field, .little);
    const changed: u32 = switch (random.uintLessThan(u8, 3)) {
        0 => 0,
        1 => size +% random.intRangeAtMost(u32, 1, 16) -% random.intRangeAtMost(u32, 0, 32),
        else => random.int(u32),
    };
    std.mem.writeInt(u32, field, changed, .little);
}

/// The chunks of a WebP file after its header, each whole with its padding, the rest of
/// the file the last; none for a file that isn't one, or one whose sizes run past it.
fn chunks(source: []const u8, pieces: *[pieces_max][]const u8) u32 {
    assert(source.len <= std.math.maxInt(u32));
    if (!core.webp.is_webp(source)) return 0;
    var count: u32 = 0;
    var at: u64 = file_header_bytes;
    while (count < pieces_max and at + chunk_header_bytes <= source.len) {
        const size = std.mem.readInt(u32, source[@intCast(at + 4)..][0..4], .little);
        const end = at + chunk_header_bytes + size + (size & 1);
        if (end > source.len) break;
        pieces[count] = source[@intCast(at)..@intCast(end)];
        count += 1;
        at = end;
    }
    if (at < source.len and count < pieces_max) {
        pieces[count] = source[@intCast(at)..];
        count += 1;
    }
    assert(count <= pieces_max);
    return count;
}

test "a file cut into its chunks and joined again in order is itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (core.fuzz_corpus.webps) |source| {
        var pieces: [pieces_max][]const u8 = undefined;
        const count = chunks(source, &pieces);
        try std.testing.expect(count >= 1);
        var joined: std.ArrayList(u8) = .empty;
        try joined.appendSlice(arena.allocator(), source[0..file_header_bytes]);
        for (pieces[0..count]) |piece| try joined.appendSlice(arena.allocator(), piece);
        try std.testing.expectEqualSlices(u8, source, joined.items);
    }
}

test "a short run of damaged WebP pictures: none crashes, hangs or leaks" {
    const tally = try common.fuzz_format(Format, &test_run, &.{});
    try std.testing.expect(tally.counts.get(.read) > 0);
    try std.testing.expect(tally.counts.get(.refused) > 0);
}

const test_run: common.Run = .{
    .io = std.testing.io,
    .format = "webp",
    .iterations = 300,
    .seed = 0x77656270,
    .corpus = &.{},
    .input_ms_max = 2000,
    .verbose = false,
};
