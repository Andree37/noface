//! Raw deflate data inflated to exactly the size its container gave: an EPUB's deflated
//! file, or a picture a book keeps deflated. One reader for both, so a file that makes
//! more or fewer bytes than its size says is corrupt wherever it's read.
const std = @import("std");
const assert = std.debug.assert;
const flate = std.compress.flate;

pub const Error = error{ Corrupt, OutOfMemory };

/// The longest copy deflate codes, and the fewest bits it can be coded in (RFC 1951,
/// 3.2.5 and 3.2.7): length 258 by a length code of one bit with no extra bits, and a
/// distance code of one bit, as a lone distance code is still given one bit, never none.
const copy_length_max = 258;
const copy_bits_min = 1 + 1;
/// The most bytes a byte of raw deflate inflates to: every bit of it in copies of 258
/// coded in two bits. Block headers, the literal a copy first needs and the end of a
/// block only take bits from that, so no stream reaches it.
pub const expansion_max = copy_length_max * 8 / copy_bits_min;

/// The most bytes a stored block holds: its length is 16 bits (RFC 1951, 3.2.4).
pub const stored_size_max = std.math.maxInt(u16);
/// A stored block's header (3.2.3): its first bit says it's the last, its next two are
/// its type, stored's zeros, and the rest of its byte pads it to the byte's edge.
const stored_header_last = 1;
const stored_header_more = 0;

comptime {
    assert(expansion_max == 1032);
}

/// Whether `compressed_size` bytes of raw deflate can inflate to `size` bytes. A size
/// past that is a container's damage: turned down before memory is taken for it, as a
/// book of 1.5 KB can say a file of its is 2 GB.
pub fn could_inflate_to(compressed_size: u64, size: u64) bool {
    assert(compressed_size <= std.math.maxInt(u32));
    return size <= compressed_size * expansion_max;
}

/// Inflates `compressed`, raw deflate, into `out`, which it must fill exactly. The
/// inflater gets a window of its own from `work`, handed back before this returns:
/// without one it writes straight into `out`, and then can't read the block headers
/// that may follow the last byte (an empty final block, as Go's compress/flate and
/// zlib's flushes end a stream with), which need room to be read into.
pub fn exact(work: std.mem.Allocator, compressed: []const u8, out: []u8) Error!void {
    assert(compressed.len <= std.math.maxInt(u32));
    assert(out.len <= std.math.maxInt(u32));
    if (!could_inflate_to(compressed.len, out.len)) return error.Corrupt;
    const window = try work.alloc(u8, flate.max_window_len);
    defer work.free(window);
    var input: std.Io.Reader = .fixed(compressed);
    var inflater: flate.Decompress = .init(&input, .raw, window);
    var writer: std.Io.Writer = .fixed(out);
    // More than `out` holds fails the write; fewer is counted short
    const inflated_size = inflater.reader.streamRemaining(&writer) catch return error.Corrupt;
    if (inflated_size != out.len) return error.Corrupt;
    assert(writer.end == out.len);
}

/// A stored block's length and that length's complement, little-endian, as they follow
/// its header from a byte's edge (3.2.4).
pub fn stored_lengths(size: u16) [4]u8 {
    var lengths: [4]u8 = undefined;
    std.mem.writeInt(u16, lengths[0..2], size, .little);
    std.mem.writeInt(u16, lengths[2..4], ~size, .little);
    assert(lengths[0] ^ lengths[2] == 0xff);
    return lengths;
}

/// `data` as deflate's stored blocks, written from a byte's edge: each block its header
/// byte, its lengths and up to `stored_size_max` of the bytes as they are, the last
/// block saying it's the stream's last when `last`. No data is one empty block. The
/// stream is left at a byte's edge, `data.len` and 5 bytes a block longer.
pub fn write_stored(
    writer: *std.Io.Writer,
    data: []const u8,
    last: bool,
) std.Io.Writer.Error!void {
    assert(data.len <= std.math.maxInt(u32));
    var rest = data;
    // Each turn writes a block, the last once the rest fits in it
    for (0..data.len / stored_size_max + 1) |_| {
        const size: u16 = @intCast(@min(rest.len, stored_size_max));
        const final = size == rest.len;
        const header: u8 = if (last and final) stored_header_last else stored_header_more;
        try writer.writeByte(header);
        try writer.writeAll(&stored_lengths(size));
        try writer.writeAll(rest[0..size]);
        rest = rest[size..];
        if (final) break;
    }
    assert(rest.len == 0);
}

/// The header of a zlib stream (RFC 1950, 2.2): deflate with a 32 KB window and no
/// dictionary, its check bits making the two bytes, read as one number, a multiple of 31.
pub const zlib_header = [_]u8{ 0x78, 0x01 };

comptime {
    assert(std.mem.readInt(u16, &zlib_header, .big) % 31 == 0);
}

/// `deflated`, a deflate stream of `data`, written as a zlib stream (RFC 1950): zlib's
/// header before it and `data`'s Adler-32 after, `deflated.len` and 6 bytes long.
pub fn write_zlib(
    writer: *std.Io.Writer,
    data: []const u8,
    deflated: []const u8,
) std.Io.Writer.Error!void {
    assert(data.len <= std.math.maxInt(u32));
    assert(deflated.len > 0); // A block's header at least
    try writer.writeAll(&zlib_header);
    try writer.writeAll(deflated);
    try writer.writeInt(u32, std.hash.Adler32.hash(data), .big);
}

/// An empty fixed-code block, the last: its header's three bits and the end-of-block
/// code's seven, zeros, as zlib's finish writes it after a flush.
const test_final_fixed = [_]u8{ 0x03, 0x00 };

test "stored blocks hold their bytes as they are, as many as the data needs" {
    var buffer: [stored_size_max * 2 + 32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_stored(&writer, "abc", true);
    try std.testing.expectEqualSlices(u8, "\x01\x03\x00\xfc\xffabc", writer.buffered());
    // None is one empty block: zlib's flush marker, or Go's last
    writer = .fixed(&buffer);
    try write_stored(&writer, "", false);
    try std.testing.expectEqualSlices(u8, "\x00\x00\x00\xff\xff", writer.buffered());
    // More than a block holds goes on in the next, only the last of them the last
    const zeros: [stored_size_max + 1]u8 = @splat(0);
    writer = .fixed(&buffer);
    try write_stored(&writer, &zeros, true);
    const written = writer.buffered();
    try std.testing.expectEqual(zeros.len + 2 * 5, written.len);
    try std.testing.expectEqual(@as(u8, stored_header_more), written[0]);
    const second = written[5 + stored_size_max ..];
    try std.testing.expectEqualSlices(u8, "\x01\x01\x00\xfe\xff\x00", second);
    var out: [zeros.len]u8 = undefined;
    try exact(std.testing.allocator, written, &out);
    try std.testing.expectEqualSlices(u8, &zeros, &out);
}

test "a zlib stream is its header, the deflate stream, and the data's Adler-32" {
    var deflated_buffer: [16]u8 = undefined;
    var deflated: std.Io.Writer = .fixed(&deflated_buffer);
    try write_stored(&deflated, "abc", true);
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_zlib(&writer, "abc", deflated.buffered());
    // Adler-32 of "abc": its sums 589 (0x24d) and 1 + 97 + 98 + 99 (0x127)
    const expected = "\x78\x01" ++ "\x01\x03\x00\xfc\xffabc" ++ "\x02\x4d\x01\x27";
    try std.testing.expectEqualSlices(u8, expected, writer.buffered());
    var input: std.Io.Reader = .fixed(writer.buffered());
    var window: [flate.max_window_len]u8 = undefined;
    var inflater: flate.Decompress = .init(&input, .zlib, &window);
    var out: [3]u8 = undefined;
    try inflater.reader.readSliceAll(&out);
    try std.testing.expectEqualStrings("abc", &out);
}

test "deflate data inflates only to exactly its size" {
    const alloc = std.testing.allocator;
    var buffer: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_stored(&writer, "abcdef", true);
    const stored = writer.buffered();
    var out: [8]u8 = undefined;
    try exact(alloc, stored, out[0..6]);
    try std.testing.expectEqualStrings("abcdef", out[0..6]);
    // More than the size given, or fewer, is corrupt: never the start of it kept
    try std.testing.expectError(error.Corrupt, exact(alloc, stored, out[0..3]));
    try std.testing.expectError(error.Corrupt, exact(alloc, stored, out[0..7]));
    try std.testing.expectError(error.Corrupt, exact(alloc, "not deflate", out[0..6]));
    // The window comes from the caller: none to be had is said so, not taken as damage
    var failing: std.testing.FailingAllocator = .init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, exact(failing.allocator(), stored, out[0..6]));
}

test "a size past what deflate can make of the data is corrupt, its memory never taken" {
    const alloc = std.testing.allocator;
    // Zeros, deflate's best case: the compressor's stream stays within the bound
    const zeros: [64 * 1024]u8 = @splat(0);
    const compressed = try test_deflated(alloc, &zeros, false);
    defer alloc.free(compressed);
    try std.testing.expect(could_inflate_to(compressed.len, zeros.len));
    try std.testing.expect(compressed.len * 100 < zeros.len); // Far past most files
    // A byte of deflate makes 1032 bytes at the most, none at all makes nothing
    try std.testing.expect(could_inflate_to(1, expansion_max));
    try std.testing.expect(!could_inflate_to(1, expansion_max + 1));
    try std.testing.expect(could_inflate_to(0, 0));
    try std.testing.expect(!could_inflate_to(0, 1));
    // Refused before the window is asked for
    var failing: std.testing.FailingAllocator = .init(alloc, .{ .fail_index = 0 });
    var out: [expansion_max * 2 + 1]u8 = undefined;
    try std.testing.expectError(error.Corrupt, exact(failing.allocator(), compressed[0..2], &out));
}

test "a stream ending in an empty block after its last byte inflates whole" {
    const alloc = std.testing.allocator;
    var out: [6]u8 = undefined;
    // Go's: the data's blocks, then an empty stored one, the last, to end
    var go_buffer: [32]u8 = undefined;
    var go_writer: std.Io.Writer = .fixed(&go_buffer);
    try write_stored(&go_writer, "abcdef", false);
    try write_stored(&go_writer, "", true);
    const go = go_writer.buffered();
    try exact(alloc, go, &out);
    try std.testing.expectEqualStrings("abcdef", &out);
    // A sync flush by zlib (an empty stored block, not the last), then its finish with
    // nothing more: an empty fixed block
    var sync_buffer: [32]u8 = undefined;
    var sync_writer: std.Io.Writer = .fixed(&sync_buffer);
    try write_stored(&sync_writer, "abcdef", false);
    try write_stored(&sync_writer, "", false);
    try sync_writer.writeAll(&test_final_fixed);
    try exact(alloc, sync_writer.buffered(), &out);
    try std.testing.expectEqualStrings("abcdef", &out);
    // An empty file deflated, as Go writes one: a single empty final block
    try exact(alloc, go[go.len - 5 ..], out[0..0]);
    try exact(alloc, &test_final_fixed, out[0..0]);
    // Still exact: a byte more asked for than the blocks hold is corrupt
    try std.testing.expectError(error.Corrupt, exact(alloc, go, out[0..5]));
    try std.testing.expectError(error.Corrupt, exact(alloc, &test_final_fixed, out[0..1]));
}

/// `text` deflated by the standard library's compressor, `finish`ed as the last block
/// unless `flushed`, when its blocks are brought to a byte's edge and the stream left
/// open for more. Freed by the caller.
fn test_deflated(alloc: std.mem.Allocator, text: []const u8, flushed: bool) ![]u8 {
    assert(text.len > 0);
    // The compressor asks for room to write into from the start
    var compressed: std.Io.Writer.Allocating = try .initCapacity(alloc, text.len);
    errdefer compressed.deinit();
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    var compress: flate.Compress = try .init(&compressed.writer, window, .raw, .default);
    try compress.writer.writeAll(text);
    if (flushed) try compress.writer.flush() else try compress.finish();
    // Never empty: even a flush leaves the blocks it wrote
    assert(compressed.written().len > 0);
    return compressed.toOwnedSlice();
}

/// Text that repeats with a change every few thousand bytes, so most of it deflates to
/// copies back over what came out before.
fn test_text(text: []u8) void {
    const phrase = "the quick brown fox ";
    for (text, 0..) |*byte, index| {
        byte.* = phrase[index % phrase.len] ^ @as(u8, @intCast(index / 4000));
    }
}

test "compressed data that looks back over its own output inflates whole" {
    const alloc = std.testing.allocator;
    var text: [20_000]u8 = undefined;
    test_text(&text);
    const compressed = try test_deflated(alloc, &text, false);
    defer alloc.free(compressed);
    try std.testing.expect(compressed.len * 10 < text.len);
    const out = try alloc.alloc(u8, text.len);
    defer alloc.free(out);
    try exact(alloc, compressed, out);
    try std.testing.expectEqualSlices(u8, &text, out);
    try std.testing.expectError(error.Corrupt, exact(alloc, compressed, out[0 .. text.len - 1]));
}

test "flushed streams inflate whole, however they end" {
    const alloc = std.testing.allocator;
    // Longer than the window, so the end's copies reach back past what one window holds
    var text: [3 * flate.history_len]u8 = undefined;
    test_text(&text);
    const half = text.len / 2;
    const first = try test_deflated(alloc, text[0..half], true);
    defer alloc.free(first);
    // A full flush: what follows starts afresh, never looking back past the marker, an
    // empty stored block, not the last
    const rest = try test_deflated(alloc, text[half..], false);
    defer alloc.free(rest);
    var marker_buffer: [5]u8 = undefined;
    var marker_writer: std.Io.Writer = .fixed(&marker_buffer);
    try write_stored(&marker_writer, "", false);
    const marker = marker_writer.buffered();
    var final_buffer: [5]u8 = undefined;
    var final_writer: std.Io.Writer = .fixed(&final_buffer);
    try write_stored(&final_writer, "", true);
    const full = try std.mem.concat(alloc, u8, &.{ first, marker, rest });
    defer alloc.free(full);
    const out = try alloc.alloc(u8, text.len);
    defer alloc.free(out);
    try exact(alloc, full, out);
    try std.testing.expectEqualSlices(u8, &text, out);
    // A sync flush after all of it, then a finish with nothing more to write
    const whole = try test_deflated(alloc, &text, true);
    defer alloc.free(whole);
    const ends = [_][]const u8{ &test_final_fixed, final_writer.buffered() };
    for (ends) |end| {
        const sync = try std.mem.concat(alloc, u8, &.{ whole, marker, end });
        defer alloc.free(sync);
        @memset(out, 0);
        try exact(alloc, sync, out);
        try std.testing.expectEqualSlices(u8, &text, out);
    }
}
