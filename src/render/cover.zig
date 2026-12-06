//! A book's cover as the library saves it once and shows it after: a PDF's first page
//! drawn, or the picture an EPUB names its cover, fitted into the size the library shows
//! covers at and written as a PNG file. Saved at that size, it's quick to decode at
//! every use however large the book's own picture is: a cover of 1482x2304 took 79 ms
//! on a Paperwhite to decode at each library use, saved as it was.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const Page = @import("../gfx/page.zig").Page;
const png_write = @import("../gfx/png_write.zig");
const image = @import("../gfx/image.zig");
const decoder_memory = @import("../gfx/decoder_memory.zig");
const memory = @import("../base/memory.zig");
const fit = @import("fit.zig");
const render = @import("page.zig");
const png = @import("../gfx/png.zig");
const jpeg = @import("../gfx/jpeg.zig");

/// The JPEG or PNG in `picture` as a PNG file as large as fits `width` by `height` in
/// its shape, made in `alloc`. `NotAPicture` for one that isn't a picture noface
/// decodes, by its header: never one to try again. `OutOfMemory` for one that couldn't
/// be decoded now, out of memory, or (as the decoder doesn't tell the two apart) whose
/// header reads but whose pixels don't: tried again later, which costs a damaged
/// picture a little time once in a while, never a good one its cover.
pub fn of_picture(
    alloc: std.mem.Allocator,
    picture: []const u8,
    width: u32,
    height: u32,
) error{ OutOfMemory, NotAPicture }![]const u8 {
    assert(width > 0);
    assert(height > 0);
    if (!png.is_png(picture) and !jpeg.is_jpeg(picture)) return error.NotAPicture;
    const box = image.Size{ .width = width, .height = height };
    const gray = image.decode_fitted(alloc, .{ .bytes = picture }, box) orelse
        return error.OutOfMemory;
    const page: Page = .{
        .buf = gray.pixels,
        .width = gray.width,
        .height = gray.height,
        .stride = gray.width,
    };
    const file = try png_write.gray(alloc, page);
    assert(png.is_png(file));
    return file;
}

/// The PDF in `data`'s first page as a PNG file at most `width` by `height`, made in
/// `alloc`. `NotDrawn` for one locked with a password, damaged past opening, or without
/// pages: never one to try again. `OutOfMemory` for one that couldn't be drawn now. A
/// font it doesn't carry is left out: there's no reader's font here.
pub fn first_page(
    alloc: std.mem.Allocator,
    data: []const u8,
    width: u32,
    height: u32,
) error{ OutOfMemory, NotDrawn }![]const u8 {
    assert(width > 0);
    assert(height > 0);
    var doc = pdf_document.Document.open(alloc, data, "") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotDrawn,
    };
    doc.work = alloc;
    if (doc.pages.len == 0) return error.NotDrawn;
    const first = doc.pages[0];
    const size = fit.size(first, width, height);
    const pixels = try alloc.alloc(u8, size.w * size.h); // A cover's, in 32 bits
    const page: Page = .{ .buf = pixels, .width = size.w, .height = size.h, .stride = size.w };
    // Its own raster and fonts: a cover is drawn once, at a size no view shares, and
    // its fonts let go of with `alloc`
    var r = try render.Raster.init(alloc, size.w, size.h);
    var fonts = try render.Fonts.init(alloc, null);
    const device = fit.into(first, size.w, size.h);
    render.draw(&doc, alloc, 0, page, device, &fonts, &r, null) catch |err| {
        // Drawn as far as it got: still the page, and better than no cover
        if (err == error.OutOfMemory) return error.OutOfMemory;
    };
    const file = try png_write.gray(alloc, page);
    assert(file.len > 0);
    return file;
}

test "a PDF's cover is its first page, the page's shape, within the size asked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plain = @embedFile("../pdf/testdata/plain.pdf");
    const file = try first_page(arena.allocator(), plain, 120, 160);
    try std.testing.expect(png.is_png(file));
    // Locked: never drawn, and never to try again
    const locked = @embedFile("../pdf/testdata/aes_256_user.pdf");
    try std.testing.expectError(error.NotDrawn, first_page(arena.allocator(), locked, 120, 160));
}

test "a book's picture is saved as a PNG as large as fits the size asked, in its shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var decoders = memory.Budget{ .name = "decoders", .child = alloc, .limit = 16 << 20 };
    decoder_memory.use(&decoders);
    defer decoder_memory.stop_using(&decoders);
    // A tall picture, larger than the box: it comes out the box's height, its shape kept
    var pixels: [300 * 600]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @intCast(i % 251);
    const tall: Page = .{ .buf = &pixels, .width = 300, .height = 600, .stride = 300 };
    const picture = try png_write.gray(alloc, tall);
    const file = try of_picture(alloc, picture, 120, 160);
    const saved = image.decode_gray(alloc, file).?;
    try std.testing.expectEqual(@as(u32, 80), saved.width);
    try std.testing.expectEqual(@as(u32, 160), saved.height);
    const not_one = of_picture(alloc, "not a picture", 120, 160);
    try std.testing.expectError(error.NotAPicture, not_one);
}
