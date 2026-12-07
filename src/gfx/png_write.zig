//! Gray pictures written as PNG files (one byte a pixel, 8-bit gray, no interlace):
//! what noface saves of a picture it drew itself, as a PDF's cover, for the library to
//! decode as any cover (png.zig). Rows go out unfiltered, deflated with std's zlib. A
//! file may carry notes of noface's own (`Note`): private chunks a decoder passes over.
const std = @import("std");
const assert = std.debug.assert;
const flate = std.compress.flate;
const Page = @import("page.zig").Page;
const png = @import("png.zig");
const records = @import("../base/record.zig");
const rows = @import("rows.zig");

pub const Error = error{OutOfMemory};

/// Each row's filter type (9.2): none, the row as it is.
const filter_none = 0;
const bit_depth = 8;
/// The compressor's output needs more than its 8-byte header of room before it starts.
const output_room_min = 64;

/// A note of noface's own written into a PNG file: a private chunk (PNG spec 5.4, its
/// type's first two letters lower case: ancillary and private), which every decoder,
/// noface's among them, passes over, and its data. Read back by `png.note`.
pub const Note = struct {
    kind: *const [4]u8,
    data: []const u8,

    fn holds(note: *const Note) bool {
        return std.ascii.isLower(note.kind[0]) and std.ascii.isLower(note.kind[1]) and
            std.ascii.isUpper(note.kind[2]);
    }
};

/// `page`'s pixels as a PNG file carrying `notes`, made in `alloc`, which the caller
/// frees. What it takes on the way is given back before it returns.
pub fn gray(alloc: std.mem.Allocator, page: Page, notes: []const Note) Error![]u8 {
    assert(page.holds_rows());
    assert(page.width > 0);
    assert(page.height > 0);
    for (notes) |*note| assert(note.holds());
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    write_png(alloc, &out.writer, page, notes) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    const bytes = try out.toOwnedSlice();
    assert(std.mem.startsWith(u8, bytes, png.signature));
    return bytes;
}

fn write_png(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    page: Page,
    notes: []const Note,
) !void {
    assert(page.holds_rows());
    try writer.writeAll(png.signature);
    // The decoder's own IHDR, as it reads it: 8-bit gray, its only methods, no interlace
    const header = records.bytes_of(png.HeaderChunk, .{
        .width = page.width,
        .height = page.height,
        .depth = bit_depth,
        .colour = png.gray_type,
        .compression = png.method_only,
        .filter = png.method_only,
        .interlace = png.interlace_none,
    }, .big);
    try chunk(writer, "IHDR", &header);
    for (notes) |note| try chunk(writer, note.kind, note.data);
    const rows_deflated = try deflated(alloc, page);
    defer alloc.free(rows_deflated);
    try chunk(writer, "IDAT", rows_deflated);
    try chunk(writer, "IEND", "");
}

/// The rows, each led by its filter byte, deflated in a zlib stream, made in `alloc`,
/// which the caller frees. The compressor and its window are given back first.
fn deflated(alloc: std.mem.Allocator, page: Page) ![]u8 {
    assert(page.holds_rows());
    // The compressor asks for room to write into from the start: a row's worth
    const room = @max(page.width + 1, output_room_min);
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, room);
    errdefer out.deinit();
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    const compress = try alloc.create(flate.Compress);
    defer alloc.destroy(compress);
    compress.* = try .init(&out.writer, window, .zlib, .default);
    for (0..page.height) |y| {
        try compress.writer.writeByte(filter_none);
        try compress.writer.writeAll(page.buf[y * page.stride ..][0..page.width]);
    }
    try compress.finish();
    assert(out.written().len > 0);
    return out.toOwnedSlice();
}

/// A chunk: its length, type and data, then the checksum of its type and data, as the
/// reader checks it (`png.checksum_holds`).
pub fn chunk(writer: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    assert(data.len <= std.math.maxInt(u31)); // As long as a chunk may be
    try writer.writeInt(u32, @intCast(data.len), .big);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    var checksum = std.hash.Crc32.init();
    checksum.update(kind);
    checksum.update(data);
    try writer.writeInt(u32, checksum.final(), .big);
}

test "a gray picture written comes back the same through the PNG decoder" {
    // Written with the leak-checking allocator: all it takes but the file is given back
    const gpa = std.testing.allocator;
    var pixels: [5 * 3]u8 = undefined;
    for (&pixels, 0..) |*pixel, index| pixel.* = @intCast(index * 17);
    const page: Page = .{ .buf = &pixels, .width = 5, .height = 3, .stride = 5 };
    const file = try gray(gpa, page, &.{});
    defer gpa.free(file);
    try std.testing.expect(png.is_png(file));
    const size = png.header_size(file).?;
    try std.testing.expectEqual(rows.Size{ .width = 5, .height = 3 }, size);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var sink: rows.Sink = .{ .size = size, .out = arena.allocator() };
    try png.decode_rows(arena.allocator(), file, &sink);
    try std.testing.expectEqualSlices(u8, &pixels, sink.finish());
    // Memory short at any point is said so, and nothing taken before it kept
    for (0..8) |fail_index| {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        const written = gray(failing.allocator(), page, &.{}) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        gpa.free(written);
    }
}
