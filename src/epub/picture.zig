//! A picture's size from its header, without decoding it: JPEG and PNG, the formats
//! noface can draw, each read by its own decoder's reader (gfx/image.zig
//! `header_size`), so a picture is laid out exactly when it can be drawn. Layout needs
//! sizes for every picture, decoding waits for drawing. A picture the book keeps
//! deflated is inflated only as far as its header.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const image_reader = @import("../gfx/image.zig");
const zip = @import("zip.zig");

pub const Size = struct { width: u32, height: u32 };

/// The PNG signature, then its IHDR chunk's length, type and fields (11.2.2): the
/// smallest start of a picture its size is read from, and the first piece of a deflated
/// picture inflated. Each piece after doubles what's inflated, so a header far in costs
/// twice its bytes at the most.
const head_size_first = 8 + 4 + 4 + 13;
/// The most of a deflated picture inflated for its size: a header further in is taken
/// for lost. Sixteen of JPEG's largest segments (64 KB each) before its frame, or PNG's
/// chunks before IHDR: more than cameras and editors put there (their Exif, ICC and XMP).
const head_size_max = 16 * (std.math.maxInt(u16) + 2);

comptime {
    assert(head_size_first < head_size_max);
    assert(head_size_max <= std.math.maxInt(u32));
}

/// The picture's size in pixels, or null for a picture that isn't a JPEG or PNG, or
/// whose header is broken. The data comes from a book, so nothing about it is assumed.
pub fn size(data: []const u8) ?Size {
    const found = image_reader.header_size(data) orelse return null;
    // A picture without pixels can't be laid out: every size given is whole
    assert(found.width > 0);
    assert(found.height > 0);
    return .{ .width = found.width, .height = found.height };
}

/// A picture in a book's zip, as the book keeps it: a stored one's bytes in the
/// archive, a deflated one's still deflated, its size read from its header, which is
/// inflated into `scratch` and handed back. Null for a file that isn't a picture noface
/// can draw.
pub fn image(scratch: std.mem.Allocator, entry: *const zip.Entry) error{OutOfMemory}!?book.Image {
    if (zip.stored_bytes(entry)) |data| {
        const found = size(data) orelse return null;
        assert(data.ptr == entry.data.ptr); // The archive's own bytes, never a copy
        return .{ .data = data, .width = found.width, .height = found.height };
    }
    if (!zip.deflated(entry)) return null;
    if (entry.size == 0) return null;
    const head = try scratch.alloc(u8, @min(entry.size, head_size_max));
    defer scratch.free(head);
    assert(head.len > 0);
    const found = deflated_size(entry.data, head) orelse return null;
    assert(found.width > 0);
    return .{
        .data = entry.data,
        .width = found.width,
        .height = found.height,
        .inflate_to = entry.size,
    };
}

/// The size of the picture `deflated` inflates to, from as much of its start as `head`
/// holds: inflated a piece at a time, each twice the last, until its header is read.
fn deflated_size(deflated: []const u8, head: []u8) ?Size {
    assert(head.len > 0);
    assert(head.len <= head_size_max);
    var input: std.Io.Reader = .fixed(deflated);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflater: std.compress.flate.Decompress = .init(&input, .raw, &window);
    var inflated_size: u32 = 0;
    var piece_end: u32 = @min(head_size_first, head.len);
    // Each turn doubles what's inflated, until the head is full
    for (0..std.math.log2_int_ceil(u32, head_size_max) + 1) |_| {
        const read = inflater.reader.readSliceShort(head[inflated_size..piece_end]) catch {
            return null; // Damaged data: no picture to lay out
        };
        inflated_size += @intCast(read);
        assert(inflated_size <= piece_end);
        if (size(head[0..inflated_size])) |found| return found;
        // The data ended, or the head is full, before a header was read
        if (inflated_size < piece_end) return null;
        if (piece_end == head.len) return null;
        piece_end = @intCast(@min(@as(u64, piece_end) * 2, head.len));
    }
    unreachable; // The head is full within its doublings
}

/// A PNG's start: its signature, then an IHDR chunk of a 300 by 200 picture, 8-bit
/// gray, its checksum not read for its size.
const test_png = test_png_with("IHDR".*);

/// A PNG's start whose first chunk is of type `kind`, as `test_png`'s otherwise.
fn test_png_with(kind: [4]u8) [head_size_first + 4]u8 {
    var png: [head_size_first + 4]u8 = @splat(0);
    comptime assert(png.len == 8 + 8 + 13 + 4); // Its signature, IHDR and its checksum
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, png[8..12], 13, .big);
    png[12..16].* = kind;
    std.mem.writeInt(u32, png[16..20], 300, .big);
    std.mem.writeInt(u32, png[20..24], 200, .big);
    png[24] = 8; // Bit depth
    assert(std.mem.eql(u8, png[12..16], &kind));
    return png;
}

test "sizes come from PNG and JPEG headers, as their decoders read them" {
    try std.testing.expectEqual(Size{ .width = 300, .height = 200 }, size(&test_png).?);
    try std.testing.expectEqual(Size{ .width = 80, .height = 50 }, size(&test_jpeg).?);
    try std.testing.expect(size("GIF89a") == null);
    // A PNG whose first chunk isn't its header has none to read the size from
    try std.testing.expect(size(&test_png_with("IDAT".*)) == null);
    // Bytes between a JPEG's segments that start none are passed over, as decoding
    // passes over them, so the picture drawn is laid out
    const junk = "junk";
    const app0_end = 6;
    const padded = test_jpeg[0..app0_end].* ++ junk.* ++ test_jpeg[app0_end..].*;
    try std.testing.expectEqual(Size{ .width = 80, .height = 50 }, size(&padded).?);
    // A frame header cut short is no size, nor one the decoder can't read
    try std.testing.expect(size(test_jpeg[0 .. test_jpeg.len - 1]) == null);
    var twelve_bit = test_jpeg;
    twelve_bit[test_jpeg_frame_at + 4] = 12;
    try std.testing.expect(size(&twelve_bit) == null);
}

/// SOI, an APP0 segment of length 4, then SOF0's whole header: 8-bit samples, height 50,
/// width 80, three components sampled alike: the start of a JPEG, for tests here and of
/// the books that hold one.
pub const test_jpeg = [_]u8{
    0xff, 0xd8, 0xff, 0xe0, 0x00, 0x04, 0x00, 0x00, // SOI, APP0
    0xff, 0xc0, 0x00, 0x11, 0x08, 0x00, 0x32, 0x00, 0x50, 0x03, // SOF0, its size
    0x01, 0x11, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01, // Its components
};
/// Where `test_jpeg`'s frame header starts, at its marker.
const test_jpeg_frame_at = 8;

test "a deflated picture's size comes from inflating its header alone" {
    const alloc = std.testing.allocator;
    // Deflate's stored blocks: the picture as it is, in two pieces, after a long
    // segment the size is read past
    var picture: [70_000]u8 = @splat(0);
    @memcpy(picture[0..4], test_jpeg[0..4]);
    std.mem.writeInt(u16, picture[4..6], 60_000, .big);
    const frame = test_jpeg[test_jpeg_frame_at..];
    @memcpy(picture[60_004..][0..frame.len], frame);
    const deflated = try test_stored_blocks(alloc, &picture);
    defer alloc.free(deflated);
    const entry = zip.Entry{
        .name = "a.jpg",
        .method = .deflate,
        .data = deflated,
        .size = 70_000,
    };
    const found = (try image(alloc, &entry)).?;
    try std.testing.expect(found.inflate_to != null);
    try std.testing.expectEqual(@as(u32, 70_000), found.inflate_to.?);
    try std.testing.expect(found.data.ptr == deflated.ptr); // Kept deflated, not copied
    try std.testing.expectEqual(@as(u32, 80), found.width);
    try std.testing.expectEqual(@as(u32, 50), found.height);
    const stored = zip.Entry{
        .name = "a.jpg",
        .method = .store,
        .data = &test_jpeg,
        .size = test_jpeg.len,
    };
    const kept = (try image(alloc, &stored)).?;
    try std.testing.expect(kept.data.ptr == &test_jpeg); // The archive's own bytes
    try std.testing.expect(kept.inflate_to == null);
    const broken = zip.Entry{ .name = "a.jpg", .method = .deflate, .data = "\xff\xff", .size = 9 };
    try std.testing.expect(try image(alloc, &broken) == null);
    // A header past what's inflated for one is taken for lost
    var head: [60_000]u8 = undefined;
    try std.testing.expect(deflated_size(deflated, &head) == null);
}

/// Raw deflate data holding `data` as it is, in stored blocks of up to 64 KB.
fn test_stored_blocks(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    assert(data.len > 0);
    assert(data.len < 1 << 24);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var at: u32 = 0;
    while (at < data.len) {
        const length: u16 = @intCast(@min(data.len - at, 65535));
        const last: u8 = if (at + length == data.len) 1 else 0;
        const bytes: [2]u8 = @bitCast(std.mem.nativeToLittle(u16, length));
        try out.appendSlice(alloc, &.{ last, bytes[0], bytes[1], ~bytes[0], ~bytes[1] });
        try out.appendSlice(alloc, data[at..][0..length]);
        at += length;
    }
    return out.toOwnedSlice(alloc);
}
