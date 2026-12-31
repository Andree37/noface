//! PGM, the plain gray picture format noface's tools and a device's picture helper speak:
//! "P5", the width and height, the largest value, each followed by white space, then the
//! pixels, row by row, a byte each.
const std = @import("std");
const assert = std.debug.assert;

/// The largest value a pixel has: one byte each.
pub const max_value = 255;
const header_format = "P5\n{d} {d}\n" ++ std.fmt.comptimePrint("{d}", .{max_value}) ++ "\n";
/// Room for any picture's header.
const header_bytes_max = std.fmt.count(header_format, .{ max_side, max_side });
const max_side = std.math.maxInt(u32);
pub const Header = [header_bytes_max]u8;

/// The header of a `width` by `height` picture, its pixels to follow.
pub fn header(buf: *Header, width: u32, height: u32) error{NoSpaceLeft}![]const u8 {
    assert(width > 0);
    assert(height > 0);
    return std.fmt.bufPrint(buf, header_format, .{ width, height });
}

/// What a PGM's header says: its size, and where its pixels start, all of them in the data.
pub const Read = struct { width: u32, height: u32, pixels_at: u32 };

/// The header of `data`, outside data: null when it isn't a PGM of a byte a pixel, whole.
pub fn read(data: []const u8) ?Read {
    if (data.len > std.math.maxInt(u32)) return null;
    var at: u32 = 0;
    var fields: [4][]const u8 = undefined;
    for (&fields) |*field| {
        while (at < data.len and std.ascii.isWhitespace(data[at])) at += 1;
        const start = at;
        while (at < data.len and !std.ascii.isWhitespace(data[at])) at += 1;
        field.* = data[start..at];
    }
    if (at >= data.len) return null;
    const pixels_at = at + 1;
    if (!std.mem.eql(u8, fields[0], "P5")) return null;
    const width = std.fmt.parseInt(u32, fields[1], 10) catch return null;
    const height = std.fmt.parseInt(u32, fields[2], 10) catch return null;
    const largest = std.fmt.parseInt(u32, fields[3], 10) catch return null;
    if (largest != max_value) return null;
    if (width == 0 or height == 0) return null;
    const size = std.math.mul(u32, width, height) catch return null;
    if (data.len - pixels_at < size) return null;
    assert(pixels_at + size <= data.len);
    assert(pixels_at >= "P5 1 1 255 ".len);
    return .{ .width = width, .height = height, .pixels_at = pixels_at };
}

test "a picture's header is read back as written, the longest one too" {
    var buf: Header = undefined;
    const pixels = [_]u8{ 0, 0x40, 0x80, 0xff };
    var data: [64]u8 = undefined;
    const head = try header(&buf, 2, 2);
    @memcpy(data[0..head.len], head);
    @memcpy(data[head.len..][0..pixels.len], &pixels);
    const got = read(data[0 .. head.len + pixels.len]).?;
    try std.testing.expectEqual(@as(u32, 2), got.width);
    try std.testing.expectEqualSlices(u8, &pixels, data[got.pixels_at..][0..4]);
    try std.testing.expectEqual(buf.len, (try header(&buf, max_side, max_side)).len);
}

test "a picture of two bytes a pixel, in colour, or without all its pixels is refused" {
    const two_bytes_a_pixel = "P5\n2 2\n65535\nabcdefgh";
    const in_colour = "P6\n1 1\n255\nabc";
    const pixels_missing = "P5\n4 4\n255\nab";
    const larger_than_counted = "P5\n4294967296 4294967296\n255\nab";
    for ([_][]const u8{
        two_bytes_a_pixel, in_colour, pixels_missing, larger_than_counted,
    }) |data| try std.testing.expect(read(data) == null);
}
