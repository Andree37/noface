//! A picture's size from its header, without decoding it: JPEG, PNG, WebP and SVG, the
//! formats noface can draw, each read by its own reader (gfx/picture_header.zig), so a
//! picture is laid out exactly when it can be drawn. Layout needs sizes for every
//! picture, decoding and drawing wait for its page. A picture the book keeps deflated is
//! inflated only as far as its header: an SVG's, its root element.
const std = @import("std");
const assert = std.debug.assert;
const inflate = @import("../base/inflate.zig");
const book = @import("../model/book.zig");
const picture_header = @import("../gfx/picture_header.zig");
const zip = @import("zip.zig");

const Size = picture_header.Size;

/// The first piece of a deflated picture inflated: the least of a picture its size is
/// read from. Each piece after doubles what's inflated, so a header far in costs twice
/// its bytes at the most, and a picture's head takes no more of the chapter's scratch
/// than that.
const head_size_first = picture_header.size_bytes_least;
/// The most of a deflated picture inflated for its size: a header further in is taken
/// for lost. Sixteen of JPEG's largest segments (64 KB each) before its frame, or PNG's
/// chunks before IHDR: more than cameras and editors put there (their Exif, ICC and XMP).
const head_size_max = 16 * (std.math.maxInt(u16) + 2);

comptime {
    assert(head_size_first < head_size_max);
    assert(head_size_max <= std.math.maxInt(u32));
}

/// A picture in a book's zip, as the book keeps it: a stored one's bytes in the
/// archive, a deflated one's still deflated, its size read from its header, which is
/// inflated into `scratch` and handed back. Null for a file that isn't a picture noface
/// can draw.
pub fn image(scratch: std.mem.Allocator, entry: *const zip.Entry) error{OutOfMemory}!?book.Image {
    if (zip.stored_bytes(entry)) |data| {
        const found = of_bytes(data) orelse return null;
        assert(found.data.ptr == entry.data.ptr); // The archive's own bytes, never a copy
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

/// The header of the picture `deflated` inflates to, from at most `head_size` bytes of
/// its start: inflated a piece at a time into a head in `scratch`, which starts at the
/// least a size is read from and doubles, where it is at the bump's end, until its
/// header is read. The head is given back before it returns.
fn deflated_header(
    scratch: std.mem.Allocator,
    deflated: []const u8,
    head_size: u32,
) error{OutOfMemory}!?Header {
    assert(head_size > 0);
    assert(head_size <= head_size_max);
    var input: std.Io.Reader = .fixed(deflated);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflater: std.compress.flate.Decompress = .init(&input, .raw, &window);
    var head = try scratch.alloc(u8, @min(head_size_first, head_size));
    defer scratch.free(head);
    var inflated_size: u32 = 0;
    // Each turn doubles the head, until it's `head_size`
    for (0..std.math.log2_int_ceil(u32, head_size_max) + 1) |_| {
        const read = inflater.reader.readSliceShort(head[inflated_size..]) catch {
            return null; // Damaged data: no picture to lay out
        };
        inflated_size += @intCast(read);
        assert(inflated_size <= head.len);
        const read_head = head[0..inflated_size];
        if (picture_header.size(read_head)) |found| {
            return .{ .size = found, .svg = picture_header.is_svg(read_head) };
        }
        // The data ended, or the head is as large as it grows, before a header was read
        if (inflated_size < head.len) return null;
        if (head.len == head_size) return null;
        head = try scratch.realloc(head, @min(head.len * 2, head_size));
    }
    unreachable; // The head is full within its doublings
}

/// A PNG's start: its signature, then an IHDR chunk of a 300 by 200 picture, 8-bit
/// gray, its checksum not read for its size.
const test_png = test_png_with("IHDR".*);

/// A PNG's start whose first chunk is of type `kind`, as `test_png`'s otherwise.
fn test_png_with(kind: [4]u8) [head_size_first + 4]u8 {
    var png: [head_size_first + 4]u8 = @splat(0);
    comptime assert(png.len - head_size_first == 4); // IHDR's checksum after its data
    @memcpy(png[0..8], picture_header.png_signature);
    std.mem.writeInt(u32, png[8..12], 13, .big);
    png[12..16].* = kind;
    std.mem.writeInt(u32, png[16..20], 300, .big);
    std.mem.writeInt(u32, png[20..24], 200, .big);
    png[24] = 8; // Bit depth
    assert(std.mem.eql(u8, png[12..16], &kind));
    return png;
}

test "sizes come from PNG and JPEG headers, as their decoders read them" {
    const size = picture_header.size;
    try std.testing.expectEqual(Size{ .width = 300, .height = 200 }, size(&test_png).?);
    // The least a size is read from: a PNG's start cut any shorter has none
    try std.testing.expect(size(test_png[0..head_size_first]) != null);
    try std.testing.expect(size(test_png[0 .. head_size_first - 1]) == null);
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
    try std.testing.expect(try deflated_header(alloc, deflated, 60_000) == null);
    // A head that can't grow is no memory, never no picture
    var failing: std.testing.FailingAllocator = .init(alloc, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, image(failing.allocator(), &entry));
}

/// Raw deflate data holding `data` as it is, in stored blocks of up to 64 KB: for tests
/// here and of the books that hold one.
pub fn test_stored_blocks(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    assert(data.len > 0);
    assert(data.len < 1 << 24);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    inflate.write_stored(&out.writer, data, true) catch return error.OutOfMemory;
    assert(out.written().len > data.len);
    return out.toOwnedSlice();
}
