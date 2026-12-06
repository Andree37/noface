//! Deflate streams (RFC 1951) of a block structure chosen at random, for the fuzzers:
//! the same bytes as stored blocks, as fixed-code blocks of literals, as the standard
//! library's compressor's own blocks, with empty blocks and flushes between, ending in
//! the last block of data or in an empty one after it, as Go's compress/flate and
//! zlib's flushes end theirs. Every one inflates to the same bytes, so a reader that
//! turns one down, or reads it differently, is wrong: byte damage alone never made an
//! empty final block, which a reader once turned down.
const std = @import("std");
const assert = std.debug.assert;
const flate = std.compress.flate;

/// A block's type, in its header's two bits after the one saying it's the last (3.2.3).
const BlockType = enum(u2) { stored = 0, fixed = 1, dynamic = 2 };

/// The most bytes a stored block holds: its length is 16 bits.
const stored_bytes_max = std.math.maxInt(u16);

/// The fixed codes' literals (3.2.6): 0 to 143 in 8 bits from 0x30, 144 to 255 in 9
/// from 0x190, and the end of a block, 256, in 7 bits of zeros.
const fixed_low_last = 143;
const fixed_low_first_code = 0x30;
const fixed_high_first_code = 0x190;
const end_of_block_bits = 7;

/// Bits written least significant first, as deflate packs them.
const BitWriter = struct {
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    bits: u32 = 0,
    count: u5 = 0,

    fn put(writer: *BitWriter, value: u32, count: u5) error{OutOfMemory}!void {
        assert(count <= 16);
        assert(value >> count == 0);
        writer.bits |= value << writer.count;
        writer.count += count;
        // Each turn writes a byte
        while (writer.count >= 8) {
            try writer.out.append(writer.gpa, @truncate(writer.bits));
            writer.bits >>= 8;
            writer.count -= 8;
        }
    }

    /// A Huffman code: written from its first bit, its most significant.
    fn put_code(writer: *BitWriter, code: u32, count: u5) error{OutOfMemory}!void {
        assert(count >= 1);
        assert(count <= 16);
        const reversed = @bitReverse(@as(u16, @intCast(code))) >> @intCast(16 - @as(u8, count));
        try writer.put(reversed, count);
    }

    /// Pads to the next byte with zero bits, as a stored block's header is.
    fn to_byte(writer: *BitWriter) error{OutOfMemory}!void {
        assert(writer.count < 8);
        if (writer.count > 0) try writer.put(0, 8 - writer.count);
        assert(writer.count == 0);
    }

    fn header(writer: *BitWriter, last: bool, block_type: BlockType) error{OutOfMemory}!void {
        try writer.put(@intFromBool(last), 1);
        try writer.put(@backingInt(block_type), 2);
    }
};

/// How one piece of the data is written.
const Kind = enum { stored, fixed, compressed };

/// `data`, raw deflate of a random block structure, appended to `out`.
pub fn write(
    gpa: std.mem.Allocator,
    random: std.Random,
    data: []const u8,
    out: *std.ArrayList(u8),
) error{OutOfMemory}!void {
    assert(data.len <= std.math.maxInt(u32));
    const start = out.items.len;
    var writer = BitWriter{ .out = out, .gpa = gpa };
    const empty_last = data.len == 0 or random.uintLessThan(u8, 3) == 0;
    var rest = data;
    // Each turn writes a piece of at least a byte, or the last
    for (0..data.len + 1) |_| {
        if (random.uintLessThan(u8, 4) == 0) try empty_block(random, &writer, false);
        if (rest.len == 0) break;
        const piece_most: u32 = @intCast(@min(rest.len, 3 * stored_bytes_max));
        const piece_size = 1 + random.uintLessThan(u32, piece_most);
        const piece = rest[0..piece_size];
        rest = rest[piece_size..];
        const last = rest.len == 0 and !empty_last;
        const kind = random.enumValue(Kind);
        switch (kind) {
            .stored => try stored_blocks(&writer, piece, last),
            .fixed => try fixed_block(&writer, piece, last),
            .compressed => try compressed_blocks(gpa, &writer, piece, last),
        }
    }
    assert(rest.len == 0);
    if (empty_last) try empty_block(random, &writer, true);
    try writer.to_byte();
    // Never empty: a stream has its last block at least
    assert(out.items.len > start);
}

/// `data`, raw deflate written plainly: stored blocks, the last one last, appended to
/// `out`. What another structure of the same data is checked against.
pub fn write_stored(
    gpa: std.mem.Allocator,
    data: []const u8,
    out: *std.ArrayList(u8),
) error{OutOfMemory}!void {
    const start = out.items.len;
    var writer = BitWriter{ .out = out, .gpa = gpa };
    try stored_blocks(&writer, data, true);
    assert(writer.count == 0); // A stored block ends at a byte's edge
    assert(out.items.len > start);
}

/// An empty block: a stored one, the marker a sync or full flush writes, or a fixed one.
fn empty_block(random: std.Random, writer: *BitWriter, last: bool) error{OutOfMemory}!void {
    assert(writer.count < 8);
    if (random.boolean()) {
        try stored_blocks(writer, "", last);
    } else {
        try writer.header(last, .fixed);
        try writer.put(0, end_of_block_bits);
    }
    assert(writer.count < 8);
}

/// `piece` as stored blocks, each as long as a block holds: one empty block for none.
fn stored_blocks(writer: *BitWriter, piece: []const u8, last: bool) error{OutOfMemory}!void {
    assert(piece.len <= std.math.maxInt(u32));
    var rest = piece;
    // Each turn writes a block, the last of the piece once the rest fits
    for (0..piece.len / stored_bytes_max + 1) |_| {
        const size: u16 = @intCast(@min(rest.len, stored_bytes_max));
        const final = last and size == rest.len;
        try writer.header(final, .stored);
        try writer.to_byte();
        try writer.put(size, 16);
        try writer.put(~size, 16);
        try writer.out.appendSlice(writer.gpa, rest[0..size]);
        rest = rest[size..];
        if (rest.len == 0) break;
    }
    assert(rest.len == 0);
}

/// `piece` as one fixed-code block of literals.
fn fixed_block(writer: *BitWriter, piece: []const u8, last: bool) error{OutOfMemory}!void {
    assert(piece.len > 0);
    try writer.header(last, .fixed);
    for (piece) |byte| {
        if (byte <= fixed_low_last) {
            try writer.put_code(fixed_low_first_code + @as(u32, byte), 8);
        } else {
            const above_low = @as(u32, byte) - (fixed_low_last + 1);
            try writer.put_code(fixed_high_first_code + above_low, 9);
        }
    }
    try writer.put(0, end_of_block_bits);
    assert(writer.count < 8);
}

/// `piece` as the standard library's compressor writes it, its own blocks, fixed or
/// dynamic or stored as it chooses, from a byte's edge, which a sync flush's marker
/// brings it to. Left open with a flush unless it's the last.
fn compressed_blocks(
    gpa: std.mem.Allocator,
    writer: *BitWriter,
    piece: []const u8,
    last: bool,
) error{OutOfMemory}!void {
    assert(piece.len > 0);
    if (writer.count != 0) try stored_blocks(writer, "", false);
    assert(writer.count == 0);
    var compressed: std.Io.Writer.Allocating = try .initCapacity(gpa, piece.len + 64);
    defer compressed.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    // The writer fails only when it can't grow
    const into = &compressed.writer;
    var compress = flate.Compress.init(into, window, .raw, .default) catch return error.OutOfMemory;
    compress.writer.writeAll(piece) catch return error.OutOfMemory;
    if (last) {
        compress.finish() catch return error.OutOfMemory;
    } else {
        compress.writer.flush() catch return error.OutOfMemory;
    }
    try writer.out.appendSlice(gpa, compressed.written());
    assert(writer.count == 0); // The compressor ends at a byte's edge too
}

/// `data` as a zlib stream (RFC 1950): its header, deflate of a random structure, and
/// its Adler-32, appended to `out`.
pub fn write_zlib(
    gpa: std.mem.Allocator,
    random: std.Random,
    data: []const u8,
    out: *std.ArrayList(u8),
) error{OutOfMemory}!void {
    assert(data.len <= std.math.maxInt(u32));
    const start = out.items.len;
    // Deflate with a 32 KB window, no dictionary, its check bits making a multiple of 31
    const header = [_]u8{ 0x78, 0x01 };
    comptime assert(std.mem.readInt(u16, &header, .big) % 31 == 0);
    try out.appendSlice(gpa, &header);
    try write(gpa, random, data, out);
    var check: [4]u8 = undefined;
    std.mem.writeInt(u32, &check, std.hash.Adler32.hash(data), .big);
    try out.appendSlice(gpa, &check);
    assert(out.items.len > start + header.len + check.len);
}

test "a stream of any structure inflates to its data" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x6465666c);
    const random = prng.random();
    var data: [3000]u8 = undefined;
    for (0..200) |round| {
        const size = random.uintLessThan(u32, data.len);
        for (data[0..size], 0..) |*byte, index| {
            byte.* = if (round % 2 == 0) random.int(u8) else @intCast(index % 7);
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try write(gpa, random, data[0..size], &out);
        var input: std.Io.Reader = .fixed(out.items);
        var window: [flate.max_window_len]u8 = undefined;
        var inflater: flate.Decompress = .init(&input, .raw, &window);
        const inflated = try inflater.reader.allocRemaining(gpa, .unlimited);
        defer gpa.free(inflated);
        try std.testing.expectEqualSlices(u8, data[0..size], inflated);
    }
}
