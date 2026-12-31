//! PNG pictures made to break noface's decoder: the starting files damaged byte by byte,
//! their chunks reordered, or their data deflated again in another block structure over
//! other IDAT chunks. A picture whose data is a whole zlib stream must decode exactly as it
//! does with that data written plainly: how it's deflated and split never changes a gray.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const deflate = @import("deflate.zig");
const mutate = @import("mutate.zig");
const pictures = @import("pictures.zig");
const Allocator = std.mem.Allocator;
const Workspace = core.workspace.Workspace;
const Reading = pictures.Reading;

/// IHDR and PLTE come first: half the damage goes there.
const head_bytes = 200;
const Chunk = core.png.Chunk;
/// The most chunks a picture is cut into to be put together again, and the most IDAT
/// chunks its data is spread over.
const chunks_max = 64;
const idat_chunks_max = 8;

pub const Picture = pictures.PictureFormat(struct {
    pub const name = "png";
    pub const corpus = &core.fuzz_corpus.pngs;
    pub const regressions = &[_]common.Maker{};
    pub const frame_size = core.png.header_size;

    /// A starting file damaged, reordered, or its data deflated again.
    pub fn made(
        alloc: Allocator,
        random: *std.Random,
        source: []const u8,
    ) error{OutOfMemory}![]const u8 {
        assert(source.len <= std.math.maxInt(u32));
        switch (random.uintLessThan(u8, 4)) {
            0 => return redeflated(alloc, random.*, source),
            1 => return reordered(alloc, random.*, source),
            else => {
                const damaged = try mutate.damaged(alloc, random, source, head_bytes);
                const owned = try alloc.dupe(u8, damaged);
                const read_as_the_files_own = random.uintLessThan(u8, 8) != 0;
                if (read_as_the_files_own) mend_checksums(owned);
                return owned;
            },
        }
    }

    pub const decode = decode_whole;

    pub fn reading_chosen(random: std.Random) Reading {
        _ = random;
        return whole;
    }

    /// A picture decoded came at the size its header gives, and has the same grays as with
    /// its picture data written `plainly`, or is refused alike.
    pub fn answered(straight: *const pictures.Straight) error{OutOfMemory}!void {
        const picture = straight.picture;
        if (picture) |got| {
            assert(got.source.width == straight.own.?.width);
            assert(got.source.height == straight.own.?.height);
        }
        const gpa = straight.gpa;
        const plain = try plainly(gpa, straight.input) orelse return;
        defer gpa.free(plain);
        const again = pictures.decoded_at(gpa, decode_whole, plain, whole, straight.size);
        defer if (again) |got| gpa.free(got.pixels);
        assert((picture == null) == (again == null));
        if (picture) |got| assert(std.mem.eql(u8, got.pixels, again.?.pixels));
    }
});
const Format = Picture.Format;

fn decode_whole(work: *Workspace, data: []const u8, sink: *core.rows.Sink, reading: Reading) bool {
    assert(std.meta.eql(reading, whole));
    core.png.decode_rows(work.allocator(), data, sink) catch return false;
    return true;
}

/// How a PNG is read, whatever's asked: whole, made smaller by the sink, its samples as
/// they are.
const whole = Reading{ .scale = .whole, .colour = .adobe };

/// The file's chunks after its signature, as far as they lie whole inside it.
fn chunks_of(data: []const u8, out: *[chunks_max]Chunk) u32 {
    assert(data.len <= std.math.maxInt(u32));
    var count: u32 = 0;
    var chunks: core.png.Chunks = .init(data);
    while (chunks.next()) |chunk| {
        if (chunk.end() > data.len) break;
        if (count == chunks_max) break;
        out[count] = chunk;
        count += 1;
    }
    assert(count <= chunks_max);
    return count;
}

fn is_idat(chunk: *const Chunk) bool {
    return chunk.kind == core.png.chunk_type("IDAT");
}

/// Writes each chunk's checksum as its type and data make it, as far as the chunks lie
/// inside the file.
fn mend_checksums(data: []u8) void {
    assert(data.len <= std.math.maxInt(u32));
    if (data.len < core.png.signature.len) return;
    var chunks: core.png.Chunks = .init(data);
    while (chunks.next()) |chunk| {
        if (chunk.end() > data.len) return;
        const checksum_at: u32 = @intCast(chunk.end() - @sizeOf(u32));
        const checksum = core.png.checksum_of(chunk.bytes(data));
        std.mem.writeInt(u32, data[checksum_at..][0..@sizeOf(u32)], checksum, .big);
        assert(core.png.checksum_holds(chunk.bytes(data)));
    }
}

/// The file with two of its chunks between the first and the last swapped, their
/// checksums still their own.
fn reordered(alloc: Allocator, random: std.Random, source: []const u8) ![]const u8 {
    const signature_size = core.png.signature.len;
    assert(source.len >= signature_size);
    var chunks: [chunks_max]Chunk = undefined;
    const count = chunks_of(source, &chunks);
    if (count < 4) return source;
    const between_header_and_end = count - 2;
    const first = 1 + random.uintLessThan(u32, between_header_and_end);
    const second = 1 + random.uintLessThan(u32, between_header_and_end);
    std.mem.swap(Chunk, &chunks[first], &chunks[second]);
    var file: std.ArrayList(u8) = .empty;
    try file.appendSlice(alloc, source[0..signature_size]);
    for (chunks[0..count]) |chunk| try file.appendSlice(alloc, chunk.bytes(source));
    assert(file.items.len <= source.len);
    return file.items;
}

/// The picture with its data inflated and deflated again, in a random block structure,
/// spread over IDAT chunks of random sizes, some empty.
fn redeflated(alloc: Allocator, random: std.Random, source: []const u8) ![]const u8 {
    assert(source.len >= core.png.signature.len);
    var chunks: [chunks_max]Chunk = undefined;
    const count = chunks_of(source, &chunks);
    assert(count <= chunks_max);
    const raw = try inflated_data(alloc, source, chunks[0..count]) orelse return source;
    var deflated: std.ArrayList(u8) = .empty;
    try deflate.write(alloc, random, raw, &deflated);
    var stream: std.Io.Writer.Allocating = .init(alloc);
    core.inflate.write_zlib(&stream.writer, raw, deflated.items) catch return error.OutOfMemory;
    const pieces = 1 + random.uintLessThan(u32, idat_chunks_max);
    var file: std.Io.Writer.Allocating = .init(alloc);
    const kept = chunks[0..count];
    with_idat(&file.writer, random, source, kept, stream.written(), pieces) catch {
        return error.OutOfMemory;
    };
    return file.written();
}

/// `input` with its picture data written plainly, in one IDAT chunk where its first was. Null
/// when the decoder reads no whole zlib stream from it: broken, Apple's, or without IEND.
fn plainly(gpa: Allocator, input: []const u8) !?[]u8 {
    if (!core.png.is_png(input)) return null;
    var chunks: [chunks_max]Chunk = undefined;
    const all = chunks_of(input, &chunks);
    const count = for (chunks[0..all], 1..) |*chunk, through| {
        if (is_idat(chunk) and !core.png.checksum_holds(chunk.bytes(input))) return null;
        if (chunk.kind == core.png.chunk_type("IEND")) break through;
    } else return null;
    assert(count <= all);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const raw = try inflated_data(alloc, input, chunks[0..count]) orelse return null;
    var deflated: std.Io.Writer.Allocating = .init(alloc);
    core.inflate.write_stored(&deflated.writer, raw, true) catch return error.OutOfMemory;
    var stream: std.Io.Writer.Allocating = .init(alloc);
    const written = deflated.written();
    core.inflate.write_zlib(&stream.writer, raw, written) catch return error.OutOfMemory;
    var nothing_drawn_at_random = std.Random.DefaultPrng.init(0);
    const random = nothing_drawn_at_random.random();
    const pieces = 1;
    const kept = chunks[0..count];
    var file: std.Io.Writer.Allocating = .init(alloc);
    with_idat(&file.writer, random, input, kept, stream.written(), pieces) catch {
        return error.OutOfMemory;
    };
    assert(file.written().len >= core.png.signature.len);
    return try gpa.dupe(u8, file.written());
}

/// The picture data of `data`'s chunks' IDAT, inflated as the decoder does, no checksum at its
/// end checked: null for no zlib stream the decoder would read, or a file of Apple's.
fn inflated_data(alloc: Allocator, data: []const u8, chunks: []const Chunk) !?[]u8 {
    assert(chunks.len <= chunks_max);
    for (chunks) |*chunk| assert(chunk.end() <= data.len);
    var stream: std.ArrayList(u8) = .empty;
    for (chunks) |*chunk| {
        if (chunk.kind == core.png.chunk_type("CgBI")) return null;
        if (chunk.kind == core.png.chunk_type("IEND")) break;
        if (!is_idat(chunk)) continue;
        try stream.appendSlice(alloc, chunk.body(data));
    }
    if (stream.items.len < core.inflate.zlib_header.len) return null;
    if (!core.png.zlib_header_holds(stream.items[0..core.inflate.zlib_header.len].*)) return null;
    var input: std.Io.Reader = .fixed(stream.items[core.inflate.zlib_header.len..]);
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    var inflater: std.compress.flate.Decompress = .init(&input, .raw, window);
    return inflater.reader.allocRemaining(alloc, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// `data`'s signature and its `chunks` with `stream` as its picture data, in `pieces`
/// IDAT chunks of random sizes, some empty, where its first IDAT was.
fn with_idat(
    file: *std.Io.Writer,
    random: std.Random,
    data: []const u8,
    chunks: []const Chunk,
    stream: []const u8,
    pieces: u32,
) std.Io.Writer.Error!void {
    assert(data.len >= core.png.signature.len);
    assert(chunks.len <= chunks_max);
    try file.writeAll(data[0..core.png.signature.len]);
    var idat_written = false;
    for (chunks) |*chunk| {
        if (!is_idat(chunk)) {
            try file.writeAll(chunk.bytes(data));
        } else if (!idat_written) {
            try write_idat_chunks(file, random, stream, pieces);
            idat_written = true;
        }
    }
}

/// `stream` as IDAT chunks of random sizes, some of them empty, each with its checksum.
fn write_idat_chunks(
    file: *std.Io.Writer,
    random: std.Random,
    stream: []const u8,
    pieces: u32,
) std.Io.Writer.Error!void {
    assert(stream.len <= std.math.maxInt(u32));
    assert(pieces >= 1);
    var rest = stream;
    for (0..pieces) |index| {
        const size: u32 = if (index + 1 == pieces)
            @intCast(rest.len)
        else
            random.uintLessThan(u32, @intCast(rest.len + 1));
        try core.png_write.chunk(file, "IDAT", rest[0..size]);
        rest = rest[size..];
    }
    assert(rest.len == 0);
}

test "a short run of damaged PNGs: none crashes, hangs or leaks, nor reads its data apart" {
    const tally = try common.fuzz_format(Format, &test_run, &.{});
    try std.testing.expect(tally.counts.get(.read) > 0);
    try std.testing.expect(tally.counts.get(.refused) > 0);
}

/// The longest one input may take, in processor time: a page's time on the device,
/// as a hang detector's limit (common.zig `page_ms`).
pub const input_ms_max = common.page_ms;

const test_run: common.Run = .{
    .io = std.testing.io,
    .format = "png",
    .iterations = 300,
    .seed = 0x706e67,
    .corpus = &.{},
    .input_ms_max = input_ms_max,
    .verbose = false,
};
