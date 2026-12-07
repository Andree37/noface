//! PNG pictures made to break noface's decoder: the starting files damaged byte by
//! byte, their chunks' checksums mostly mended so the damage is read past them; their
//! chunks reordered; or their picture data deflated again in a random block structure
//! across any number of IDAT chunks. Each is decoded to its own size or any other,
//! straight and through the picture layer. Whenever its picture data is a whole zlib
//! stream, the picture must decode exactly as it does with that data written plainly,
//! in one IDAT chunk: how the data is deflated and split never changes a gray.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const deflate = @import("deflate.zig");
const mutate = @import("mutate.zig");
const pictures = @import("pictures.zig");
const Allocator = std.mem.Allocator;
const Reading = pictures.Reading;

/// IHDR and PLTE come first: half the damage goes there.
const head_bytes = 200;
const signature_size = 8;
/// A chunk's length and type before its data, and its checksum after.
const chunk_header_size = 8;
const chunk_checksum_size = 4;
/// The most chunks a picture is cut into to be put together again, and the most IDAT
/// chunks its data is spread over.
const chunks_max = 64;
const idat_chunks_max = 8;
/// The zlib header's rules, as the decoder reads them (RFC 1950, 2.2): the method in
/// the first byte's low bits deflate's, no preset dictionary, both a multiple of 31.
const zlib_method_bits = 0x0f;
const zlib_method_deflate = 8;
const zlib_flag_dictionary = 0x20;
const zlib_check_divisor = 31;
/// A zlib header for data written plainly: deflate, a 32 KB window, no dictionary.
const zlib_plain_header = [_]u8{ 0x78, 0x01 };

comptime {
    assert(std.mem.readInt(u16, &zlib_plain_header, .big) % zlib_check_divisor == 0);
}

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

    /// A starting file damaged, reordered, or its data deflated again.
    pub fn make(
        f: *Format,
        alloc: Allocator,
        random: *std.Random,
        corpus: []const []const u8,
    ) error{OutOfMemory}![]const u8 {
        assert(f.memory.decoders.live == 0);
        const files = common.starting_files(corpus, &core.fuzz_corpus.pngs);
        const source = files[random.uintLessThan(u32, @intCast(files.len))];
        assert(source.len <= std.math.maxInt(u32));
        switch (random.uintLessThan(u8, 4)) {
            0 => return redeflated(alloc, random.*, source),
            1 => return reordered(alloc, random.*, source),
            else => {
                const damaged = try mutate.damaged(alloc, random, source, head_bytes);
                const owned = try alloc.dupe(u8, damaged);
                // Mostly mended, so the damage is read as the file's own
                if (random.uintLessThan(u8, 8) != 0) mend_checksums(owned);
                return owned;
            },
        }
    }

    /// `input` decoded straight and against its data written plainly, then through the
    /// picture layer, at sizes chosen from its bytes.
    pub fn check(f: *Format, input: []const u8) void {
        assert(input.len <= std.math.maxInt(u32));
        f.memory.begin();
        defer f.memory.end();
        var prng = common.input_random(input);
        const random = prng.random();
        const gpa = f.memory.gpa();
        const outcome = decoded(gpa, random, input) catch |err| {
            std.debug.panic("fuzz png: {t}", .{err});
        };
        f.tally.note(outcome);
        _ = pictures.through_image(gpa, random, input) catch |err| {
            std.debug.panic("fuzz png: {t}", .{err});
        };
    }
};

pub fn fuzz(run: *const common.Run) common.Error!void {
    _ = try common.fuzz_format(Format, run, &.{});
}

pub fn replay(input: []const u8) common.Error!void {
    return common.replay_format(Format, input);
}

fn decode(work: Allocator, data: []const u8, sink: *core.rows.Sink, reading: Reading) bool {
    assert(reading.scale == .whole); // A PNG is decoded whole, made smaller by the sink
    core.png.decode_rows(work, data, sink) catch return false;
    return true;
}

/// A PNG is read whole, its samples as they are: no other reading is asked of it.
const whole = Reading{ .scale = .whole, .colour = .adobe };

/// `input` decoded to its own size or any other: the same grays as with its picture
/// data written plainly, when that data is a whole zlib stream.
fn decoded(gpa: Allocator, random: std.Random, input: []const u8) !common.Outcome {
    const own = core.png.header_size(input);
    const size = pictures.own_or_any(random, own, whole.scale);
    const picture = pictures.decoded_at(gpa, decode, input, whole, size);
    defer if (picture) |got| gpa.free(got.pixels);
    // A picture decoded has the size its header gives, read the same way: its rows
    // came at that size, whatever size they were made
    if (picture) |got| {
        assert(got.source.width == own.?.width);
        assert(got.source.height == own.?.height);
    }
    const plain = try plainly(gpa, input) orelse return if (picture == null) .refused else .read;
    defer gpa.free(plain);
    const again = pictures.decoded_at(gpa, decode, plain, whole, size);
    defer if (again) |got| gpa.free(got.pixels);
    assert((picture == null) == (again == null));
    if (picture) |got| assert(std.mem.eql(u8, got.pixels, again.?.pixels));
    return if (picture == null) .refused else .read;
}

/// A chunk of the file: its type, and all its bytes, header and checksum with them.
const Chunk = struct { kind: [4]u8, bytes: []const u8 };

/// The file's chunks after its signature, as far as they lie inside it.
fn chunks_of(data: []const u8, out: *[chunks_max]Chunk) u32 {
    assert(data.len <= std.math.maxInt(u32));
    var count: u32 = 0;
    var at: u64 = signature_size;
    // Each turn takes a chunk of at least its header and checksum
    while (at + chunk_header_size <= data.len and count < chunks_max) {
        const start: u32 = @intCast(at);
        const length = std.mem.readInt(u32, data[start..][0..4], .big);
        const end = at + chunk_header_size + length + chunk_checksum_size;
        if (end > data.len) break;
        out[count] = .{ .kind = data[start + 4 ..][0..4].*, .bytes = data[start..@intCast(end)] };
        count += 1;
        at = end;
    }
    assert(count <= chunks_max);
    return count;
}

fn is_idat(chunk: *const Chunk) bool {
    return std.mem.eql(u8, &chunk.kind, "IDAT");
}

/// Whether a chunk's checksum is the one its type and data make.
fn checksum_holds(chunk: *const Chunk) bool {
    assert(chunk.bytes.len >= chunk_header_size + chunk_checksum_size);
    const end = chunk.bytes.len - chunk_checksum_size;
    const written = std.mem.readInt(u32, chunk.bytes[end..][0..chunk_checksum_size], .big);
    return std.hash.Crc32.hash(chunk.bytes[4..end]) == written;
}

/// Writes each chunk's checksum as its type and data make it, as far as the chunks lie
/// inside the file.
fn mend_checksums(data: []u8) void {
    assert(data.len <= std.math.maxInt(u32));
    if (data.len < signature_size) return;
    var at: u64 = signature_size;
    // Each turn moves past a chunk of at least its header and checksum
    while (at + chunk_header_size <= data.len) {
        const start: u32 = @intCast(at);
        const length = std.mem.readInt(u32, data[start..][0..4], .big);
        const end = at + chunk_header_size + length + chunk_checksum_size;
        if (end > data.len) return;
        const typed = data[start + 4 .. @intCast(end - chunk_checksum_size)];
        const checksum = std.hash.Crc32.hash(typed);
        std.mem.writeInt(u32, data[@intCast(end - chunk_checksum_size)..][0..4], checksum, .big);
        at = end;
    }
    assert(at <= data.len);
}

/// The file with two of its chunks between the first and the last swapped, their
/// checksums still their own.
fn reordered(alloc: Allocator, random: std.Random, source: []const u8) ![]const u8 {
    assert(source.len >= signature_size);
    var chunks: [chunks_max]Chunk = undefined;
    const count = chunks_of(source, &chunks);
    if (count < 4) return source;
    // Not the header, first, nor the end, last
    const first = 1 + random.uintLessThan(u32, count - 2);
    const second = 1 + random.uintLessThan(u32, count - 2);
    std.mem.swap(Chunk, &chunks[first], &chunks[second]);
    var file: std.ArrayList(u8) = .empty;
    try file.appendSlice(alloc, source[0..signature_size]);
    for (chunks[0..count]) |*chunk| try file.appendSlice(alloc, chunk.bytes);
    assert(file.items.len <= source.len);
    return file.items;
}

/// The picture with its data inflated and deflated again, in a random block structure,
/// spread over IDAT chunks of random sizes, some empty.
fn redeflated(alloc: Allocator, random: std.Random, source: []const u8) ![]const u8 {
    assert(source.len >= signature_size);
    var chunks: [chunks_max]Chunk = undefined;
    const count = chunks_of(source, &chunks);
    assert(count <= chunks_max);
    const raw = try inflated_data(alloc, chunks[0..count]) orelse return source;
    var stream: std.ArrayList(u8) = .empty;
    try deflate.write_zlib(alloc, random, raw, &stream);
    const pieces = 1 + random.uintLessThan(u32, idat_chunks_max);
    const signature = source[0..signature_size];
    return with_idat(alloc, random, signature, chunks[0..count], stream.items, pieces);
}

/// `input` with its picture data written plainly, in one IDAT chunk where its first
/// was: null when its data isn't a whole zlib stream the decoder would read the start
/// of, when an IDAT chunk doesn't hold its checksum, when its chunks run out before
/// IEND, or it's Apple's. What follows IEND, the decoder never reads.
fn plainly(gpa: Allocator, input: []const u8) !?[]u8 {
    if (!core.png.is_png(input)) return null;
    var chunks: [chunks_max]Chunk = undefined;
    const all = chunks_of(input, &chunks);
    const count = for (chunks[0..all], 1..) |*chunk, through| {
        if (is_idat(chunk) and !checksum_holds(chunk)) return null;
        if (std.mem.eql(u8, &chunk.kind, "IEND")) break through;
    } else return null;
    assert(count <= all);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const raw = try inflated_data(alloc, chunks[0..count]) orelse return null;
    var stream: std.Io.Writer.Allocating = .init(alloc);
    plain_zlib(&stream.writer, raw) catch return error.OutOfMemory;
    // One IDAT chunk takes nothing at random
    var unused = std.Random.DefaultPrng.init(0);
    const signature = input[0..signature_size];
    const kept = chunks[0..count];
    const file = try with_idat(alloc, unused.random(), signature, kept, stream.written(), 1);
    assert(file.len >= signature_size);
    return try gpa.dupe(u8, file);
}

/// `raw` as a zlib stream written plainly: its header, `raw` in stored blocks, then its
/// Adler-32.
fn plain_zlib(writer: *std.Io.Writer, raw: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(&zlib_plain_header);
    try core.inflate.write_stored(writer, raw, true);
    try writer.writeInt(u32, std.hash.Adler32.hash(raw), .big);
}

/// The picture data of the chunks' IDAT, inflated: null for data that isn't a whole
/// zlib stream as the decoder reads its header, or a file of Apple's, whose isn't one.
fn inflated_data(alloc: Allocator, chunks: []const Chunk) !?[]u8 {
    assert(chunks.len <= chunks_max);
    for (chunks) |*chunk| assert(chunk.bytes.len >= chunk_header_size + chunk_checksum_size);
    var stream: std.ArrayList(u8) = .empty;
    for (chunks) |*chunk| {
        if (std.mem.eql(u8, &chunk.kind, "CgBI")) return null;
        if (std.mem.eql(u8, &chunk.kind, "IEND")) break;
        if (!is_idat(chunk)) continue;
        const data = chunk.bytes[chunk_header_size .. chunk.bytes.len - chunk_checksum_size];
        try stream.appendSlice(alloc, data);
    }
    if (stream.items.len < zlib_plain_header.len) return null;
    const method = stream.items[0];
    const flags = stream.items[1];
    if (std.mem.readInt(u16, stream.items[0..2], .big) % zlib_check_divisor != 0) return null;
    if (flags & zlib_flag_dictionary != 0) return null;
    if (method & zlib_method_bits != zlib_method_deflate) return null;
    var input: std.Io.Reader = .fixed(stream.items);
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    var inflater: std.compress.flate.Decompress = .init(&input, .zlib, window);
    return inflater.reader.allocRemaining(alloc, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// The file's chunks with `stream` as its picture data, in `pieces` IDAT chunks of
/// random sizes, some empty, where its first IDAT was.
fn with_idat(
    alloc: Allocator,
    random: std.Random,
    signature: []const u8,
    chunks: []const Chunk,
    stream: []const u8,
    pieces: u32,
) ![]u8 {
    assert(signature.len == signature_size);
    var file: std.ArrayList(u8) = .empty;
    try file.appendSlice(alloc, signature);
    var idat_written = false;
    for (chunks) |*chunk| {
        if (!is_idat(chunk)) {
            try file.appendSlice(alloc, chunk.bytes);
        } else if (!idat_written) {
            try append_idat_chunks(alloc, random, stream, &file, pieces);
            idat_written = true;
        }
    }
    assert(file.items.len >= signature_size);
    return file.items;
}

/// `stream` as IDAT chunks of random sizes, some of them empty, each with its checksum.
fn append_idat_chunks(
    alloc: Allocator,
    random: std.Random,
    stream: []const u8,
    file: *std.ArrayList(u8),
    pieces: u32,
) !void {
    assert(stream.len <= std.math.maxInt(u32));
    assert(pieces >= 1);
    var rest = stream;
    for (0..pieces) |index| {
        const size: u32 = if (index + 1 == pieces)
            @intCast(rest.len)
        else
            random.uintLessThan(u32, @intCast(rest.len + 1));
        var header: [chunk_header_size]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], size, .big);
        @memcpy(header[4..8], "IDAT");
        var crc = std.hash.Crc32.init();
        crc.update("IDAT");
        crc.update(rest[0..size]);
        var checksum: [chunk_checksum_size]u8 = undefined;
        std.mem.writeInt(u32, &checksum, crc.final(), .big);
        try file.appendSlice(alloc, &header);
        try file.appendSlice(alloc, rest[0..size]);
        try file.appendSlice(alloc, &checksum);
        rest = rest[size..];
    }
    assert(rest.len == 0);
}

test "a short run of damaged PNGs: none crashes, hangs or leaks, nor reads its data apart" {
    const tally = try common.fuzz_format(Format, &test_run, &.{});
    try std.testing.expect(tally.counts.get(.read) > 0);
    try std.testing.expect(tally.counts.get(.refused) > 0);
}

const test_run: common.Run = .{
    .io = std.testing.io,
    .format = "png",
    .iterations = 300,
    .seed = 0x706e67,
    .corpus = &.{},
    .input_ms_max = 2000,
    .verbose = false,
};
