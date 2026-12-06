//! Gray pictures written as PNG files (one byte a pixel, 8-bit gray, no interlace):
//! what noface saves of a picture it drew itself, as a PDF's cover, for the library to
//! decode as any cover (png.zig). Rows go out unfiltered, deflated with std's zlib.
const std = @import("std");
const assert = std.debug.assert;
const flate = std.compress.flate;
const Page = @import("page.zig").Page;
const png = @import("png.zig");
const rows = @import("rows.zig");

pub const Error = error{OutOfMemory};

const signature = "\x89PNG\r\n\x1a\n";
const filter_none = 0;
const color_gray = 0;
const bit_depth = 8;
/// The compressor's output needs more than its 8-byte header of room before it starts.
const output_room_min = 64;

/// `page`'s pixels as a PNG file, made in `alloc`.
pub fn gray(alloc: std.mem.Allocator, page: Page) Error![]const u8 {
    assert(page.holds_rows());
    assert(page.width > 0);
    assert(page.height > 0);
    var out: std.Io.Writer.Allocating = .init(alloc);
    write_png(alloc, &out.writer, page) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    const bytes = out.written();
    assert(std.mem.startsWith(u8, bytes, signature));
    return bytes;
}

fn write_png(alloc: std.mem.Allocator, w: *std.Io.Writer, page: Page) !void {
    assert(page.holds_rows());
    try w.writeAll(signature);
    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], page.width, .big);
    std.mem.writeInt(u32, header[4..8], page.height, .big);
    header[8..13].* = .{ bit_depth, color_gray, 0, 0, 0 };
    try chunk(w, "IHDR", &header);
    try chunk(w, "IDAT", try deflated(alloc, page));
    try chunk(w, "IEND", "");
}

/// The rows, each led by its filter byte, deflated in a zlib stream.
fn deflated(alloc: std.mem.Allocator, page: Page) ![]const u8 {
    assert(page.holds_rows());
    // The compressor asks for room to write into from the start: a row's worth
    const room = @max(page.width + 1, output_room_min);
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, room);
    const window = try alloc.alloc(u8, flate.max_window_len);
    const compress = try alloc.create(flate.Compress);
    compress.* = try .init(&out.writer, window, .zlib, .default);
    for (0..page.height) |y| {
        try compress.writer.writeByte(filter_none);
        try compress.writer.writeAll(page.buf[y * page.stride ..][0..page.width]);
    }
    try compress.finish();
    assert(out.written().len > 0);
    return out.written();
}

/// A chunk: its length, type and data, then the checksum of its type and data.
fn chunk(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    assert(data.len <= std.math.maxInt(u31)); // As long as a chunk may be
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(kind);
    try w.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try w.writeInt(u32, crc.final(), .big);
}

test "a gray picture written comes back the same through the PNG decoder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pixels: [5 * 3]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @intCast(i * 17);
    const page: Page = .{ .buf = &pixels, .width = 5, .height = 3, .stride = 5 };
    const file = try gray(alloc, page);
    try std.testing.expect(png.is_png(file));
    const size = png.header_size(file).?;
    try std.testing.expectEqual(rows.Size{ .width = 5, .height = 3 }, size);
    var sink: rows.Sink = .{ .size = size, .out = alloc };
    try png.decode_rows(alloc, file, &sink);
    try std.testing.expectEqualSlices(u8, &pixels, sink.finish());
}
