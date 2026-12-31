//! A picture's size from its header, without decoding it: JPEG, PNG, WebP and SVG, each read
//! by its own reader (gfx/picture_header.zig), so a picture is laid out exactly when it can be
//! drawn. One the book keeps deflated is inflated only as far as its header: an SVG's, its
//! root element.
const std = @import("std");
const assert = std.debug.assert;
const inflate = @import("../base/inflate.zig");
const book = @import("../model/book.zig");
const picture_header = @import("../gfx/picture_header.zig");
const zip = @import("zip.zig");

const Size = picture_header.Size;

/// The first piece of a deflated picture inflated, the least its size is read from; each piece
/// after doubles what's inflated, so a header far in costs twice its bytes at the most.
const head_size_first = picture_header.size_bytes_least;
/// The most of a deflated picture inflated for its size: sixteen of JPEG's largest segments
/// before its frame, or of PNG's chunks as large, more than cameras and editors put there.
const jpeg_segment_max = std.math.maxInt(u16) + 2;
const head_size_max = 16 * jpeg_segment_max;

comptime {
    assert(head_size_first < head_size_max);
    assert(head_size_max <= std.math.maxInt(u32));
}

/// A picture in a book's zip, as the book keeps it, stored or deflated, its header inflated
/// into `scratch` and handed back. Null for a file that isn't a picture noface can draw.
pub fn image(scratch: std.mem.Allocator, entry: *const zip.Entry) error{OutOfMemory}!?book.Image {
    if (zip.stored_bytes(entry)) |data| {
        const found = of_bytes(data) orelse return null;
        assert(found.data.ptr == entry.data.ptr);
        return found;
    }
    if (!zip.deflated(entry)) return null;
    if (entry.size == 0) return null;
    const head_size = @min(entry.size, head_size_max);
    const found = try deflated_header(scratch, entry.data, head_size) orelse return null;
    assert(found.size.width > 0);
    return .{
        .data = entry.data,
        .width = found.size.width,
        .height = found.size.height,
        .inflate_to = entry.size,
        .svg = found.svg,
    };
}

/// A picture whole in `data`, kept as it is: a stored file's bytes, or a data URL's
/// decoded. Null for bytes that aren't a picture noface can draw.
pub fn of_bytes(data: []const u8) ?book.Image {
    const found = picture_header.size(data) orelse return null;
    assert(found.width > 0);
    assert(found.height > 0);
    return .{
        .data = data,
        .width = found.width,
        .height = found.height,
        .svg = picture_header.is_svg(data),
    };
}

/// What a picture's header says: its size, and whether it's an SVG.
const Header = struct { size: Size, svg: bool };

/// The header of the picture `deflated` inflates to, from at most `head_size` bytes of its
/// start, inflated into a head in `scratch` that doubles until its header is read.
fn deflated_header(
    scratch: std.mem.Allocator,
    deflated: []const u8,
    head_size: u32,
) error{OutOfMemory}!?Header {
    assert(head_size > 0);
    assert(head_size <= head_size_max);
    var inflater: inflate.Inflater = .init(deflated, null);
    var head = try scratch.alloc(u8, @min(head_size_first, head_size));
    defer scratch.free(head);
    var inflated_size: u32 = 0;
    for (0..std.math.log2_int_ceil(u32, head_size_max) + 1) |_| {
        inflated_size = inflater.inflate(head, inflated_size);
        if (inflater.status() == .damaged) return null;
        assert(inflated_size <= head.len);
        const read_head = head[0..inflated_size];
        if (picture_header.size(read_head)) |found| {
            return .{ .size = found, .svg = picture_header.is_svg(read_head) };
        }
        const data_ended = inflated_size < head.len;
        if (data_ended or head.len == head_size) return null;
        head = try scratch.realloc(head, @min(head.len * 2, head_size));
    }
    unreachable;
}

/// A PNG's start: its signature, then an IHDR chunk of a 300 by 200 picture, 8-bit gray, its
/// checksum zeros.
const test_png = test_png_with("IHDR".*);

/// A PNG's start whose first chunk is of type `kind`, all else as `test_png`'s.
fn test_png_with(kind: [4]u8) [head_size_first + 4]u8 {
    const checksum_bytes = 4;
    var png: [head_size_first + checksum_bytes]u8 = @splat(0);
    @memcpy(png[0..8], picture_header.png_signature);
    std.mem.writeInt(u32, png[8..12], 13, .big);
    png[12..16].* = kind;
    std.mem.writeInt(u32, png[16..20], 300, .big);
    std.mem.writeInt(u32, png[20..24], 200, .big);
    const bit_depth = &png[24];
    bit_depth.* = 8;
    assert(std.mem.eql(u8, png[12..16], &kind));
    return png;
}

const size_of = picture_header.size;

test "a PNG's size comes from its first chunk whole, when that's its header" {
    try std.testing.expectEqual(Size{ .width = 300, .height = 200 }, size_of(&test_png).?);
    try std.testing.expect(size_of(test_png[0..head_size_first]) != null);
    try std.testing.expect(size_of(test_png[0 .. head_size_first - 1]) == null);
    try std.testing.expect(size_of(&test_png_with("IDAT".*)) == null);
    try std.testing.expect(size_of("GIF89a") == null);
}

test "a JPEG's size comes from its frame header, past bytes that start no segment" {
    try std.testing.expectEqual(Size{ .width = 80, .height = 50 }, size_of(&test_jpeg).?);
    const junk = "junk";
    const app0_end = 6;
    const padded = test_jpeg[0..app0_end].* ++ junk.* ++ test_jpeg[app0_end..].*;
    try std.testing.expectEqual(Size{ .width = 80, .height = 50 }, size_of(&padded).?);
}

test "a JPEG's frame header cut short, or one its decoder can't read, gives no size" {
    try std.testing.expect(size_of(test_jpeg[0 .. test_jpeg.len - 1]) == null);
    const sample_bits_at = test_jpeg_frame_at + 4;
    var twelve_bit = test_jpeg;
    twelve_bit[sample_bits_at] = 12;
    try std.testing.expect(size_of(&twelve_bit) == null);
}

const test_jpeg_start = [_]u8{ 0xff, 0xd8 };
const test_jpeg_app0 = [_]u8{ 0xff, 0xe0, 0x00, 0x04, 0x00, 0x00 };
/// Its frame header (T.81, B.2.2): 8-bit samples, 50 high, 80 wide, of three components.
const test_jpeg_frame = [_]u8{ 0xff, 0xc0, 0x00, 0x11, 0x08, 0x00, 0x32, 0x00, 0x50, 0x03 };
const test_jpeg_components = [_]u8{ 0x01, 0x11, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01 };
/// The start of a JPEG of 80 by 50, for tests here and of the books that hold one.
pub const test_jpeg = test_jpeg_start ++ test_jpeg_app0 ++ test_jpeg_frame ++ test_jpeg_components;
const test_jpeg_frame_at = test_jpeg_start.len + test_jpeg_app0.len;

/// A JPEG of 80 by 50 whose frame header is `test_far_frame_at` in, past a long segment.
fn test_jpeg_far() [70_000]u8 {
    var jpeg: [70_000]u8 = @splat(0);
    const segment_at = test_jpeg_start.len;
    @memcpy(jpeg[0..4], test_jpeg[0..4]);
    const segment_bytes = test_far_frame_at - segment_at - 2;
    std.mem.writeInt(u16, jpeg[segment_at + 2 ..][0..2], segment_bytes, .big);
    const frame = test_jpeg[test_jpeg_frame_at..];
    @memcpy(jpeg[test_far_frame_at..][0..frame.len], frame);
    return jpeg;
}
const test_far_frame_at = 60_004;

test "a deflated picture's size comes from inflating its header alone, its data kept as it is" {
    const alloc = std.testing.allocator;
    const jpeg = test_jpeg_far();
    const deflated = try test_stored_blocks(alloc, &jpeg);
    defer alloc.free(deflated);
    const entry = zip.Entry{
        .name = "a.jpg",
        .method = .deflate,
        .data = deflated,
        .size = jpeg.len,
    };
    const found = (try image(alloc, &entry)).?;
    try std.testing.expectEqual(@as(?u32, jpeg.len), found.inflate_to);
    try std.testing.expect(found.data.ptr == deflated.ptr);
    try std.testing.expectEqual(@as(u32, 80), found.width);
    try std.testing.expectEqual(@as(u32, 50), found.height);
    const before_the_frame = 60_000;
    try std.testing.expect(try deflated_header(alloc, deflated, before_the_frame) == null);
    var failing: std.testing.FailingAllocator = .init(alloc, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, image(failing.allocator(), &entry));
}

test "a stored picture is the archive's own bytes" {
    const stored = zip.Entry{
        .name = "a.jpg",
        .method = .store,
        .data = &test_jpeg,
        .size = test_jpeg.len,
    };
    const kept = (try image(std.testing.allocator, &stored)).?;
    try std.testing.expect(kept.data.ptr == &test_jpeg);
    try std.testing.expect(kept.inflate_to == null);
}

test "a deflated picture that won't inflate is none" {
    const broken = zip.Entry{ .name = "a.jpg", .method = .deflate, .data = "\xff\xff", .size = 9 };
    try std.testing.expect(try image(std.testing.allocator, &broken) == null);
}

/// Raw deflate data holding `data` as it is, in stored blocks: for tests here and of the books
/// that hold one.
pub fn test_stored_blocks(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    assert(data.len > 0);
    assert(data.len < 1 << 24);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    inflate.write_stored(&out.writer, data, true) catch return error.OutOfMemory;
    assert(out.written().len > data.len);
    return out.toOwnedSlice();
}
