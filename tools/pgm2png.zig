//! Converts a PGM image (as noface-scenarios writes its snapshots) to an 8-bit gray PNG.
//!
//! Usage: pgm2png <in.pgm> <out.png>
//! Built for this computer by `zig build host-tools`, into zig-out/bin. Prints the
//! picture's width and height.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;
const flate = std.compress.flate;
const Page = core.page.Page;

/// The largest picture read: a few times a device's screen.
const pgm_bytes_max = 64 << 20;
/// The widest and tallest picture taken: PNG allows 2^31 - 1, and a device's screen
/// is under 2000 pixels each way.
const side_max = 1 << 16;

comptime {
    assert(side_max * side_max >= pgm_bytes_max); // The byte limit is what binds
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 3) {
        std.debug.print("usage: pgm2png <in.pgm> <out.png>\n", .{});
        std.process.exit(2);
    }
    assert(args.len == 3);
    const io = init.io;
    const pgm = try std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, .limited(pgm_bytes_max));
    const image = try parse_pgm(pgm);
    const png = try core.png_write.gray(gpa, image, &.{});
    assert(core.png.is_png(png));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = png });
    var line: [32]u8 = undefined;
    const size = core.line.of(&line, "{d} {d}\n", .{ image.width, image.height });
    try std.Io.File.stdout().writeStreamingAll(io, size);
}

/// A binary PGM, read by noface's own reader (src/base/pgm.zig): a byte a pixel, its
/// sides no longer than a PNG here takes. Its pixels are `data`'s own.
pub fn parse_pgm(data: []u8) !Page {
    const head = core.pgm.read(data) orelse return error.NotPgm;
    if (head.width > side_max or head.height > side_max) return error.NotPgm;
    const image: Page = .{
        .buf = data[head.pixels_at..][0 .. head.width * head.height],
        .width = head.width,
        .height = head.height,
        .stride = head.width,
    };
    assert(image.holds_rows());
    return image;
}

test "a PGM becomes a PNG holding the same pixels" {
    const gpa = std.testing.allocator;
    var pgm = ("P5\n3 2\n255\n" ++ [_]u8{ 0, 128, 255, 10, 20, 30 }).*;
    const image = try parse_pgm(&pgm);
    try std.testing.expectEqual(@as(u32, 3), image.width);
    try std.testing.expectEqual(@as(u32, 2), image.height);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const png = try core.png_write.gray(arena.allocator(), image, &.{});
    try std.testing.expect(core.png.is_png(png));
    // The last chunk is IEND, whose CRC every PNG shares
    try std.testing.expect(std.mem.endsWith(u8, png, "IEND\xae\x42\x60\x82"));
    // The image data inflates back to each row behind its filter byte
    const idat_length = std.mem.readInt(u32, png[33..37], .big);
    try std.testing.expectEqualStrings("IDAT", png[37..41]);
    var input: std.Io.Reader = .fixed(png[41..][0..idat_length]);
    var window: [flate.max_window_len]u8 = undefined;
    var inflate: flate.Decompress = .init(&input, .zlib, &window);
    var rows: [8]u8 = undefined;
    try inflate.reader.readSliceAll(&rows);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 128, 255, 0, 10, 20, 30 }, &rows);
}

test "what isn't a whole PGM is refused" {
    const refused = [_][]const u8{
        "P6\n1 1\n255\nx",
        "P5\n2 2\n255\nabc", // Short
        "P5\n1 1\n65535\nab", // Two bytes
        "P5\n0 2\n255\n",
    };
    for (refused) |text| {
        var pgm: [32]u8 = undefined;
        @memcpy(pgm[0..text.len], text);
        try std.testing.expectError(error.NotPgm, parse_pgm(pgm[0..text.len]));
    }
}
