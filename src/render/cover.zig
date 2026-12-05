//! A PDF's cover: its first page drawn fitted into the size the library shows covers at,
//! and written as a PNG file, for the library to save once and show as any cover.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const Page = @import("../gfx/page.zig").Page;
const png_write = @import("../gfx/png_write.zig");
const fit = @import("fit.zig");
const render = @import("page.zig");
const png = @import("../gfx/png.zig");

/// The PDF in `data`'s first page as a PNG file at most `width` by `height`, made in
/// `alloc`; null for one locked with a password, damaged past opening, or out of
/// memory. A font it doesn't carry is left out: there's no reader's font here.
pub fn first_page(alloc: std.mem.Allocator, data: []const u8, width: u32, height: u32) ?[]const u8 {
    assert(width > 0);
    assert(height > 0);
    var doc = pdf_document.Document.open(alloc, data, "") catch return null;
    doc.work = alloc;
    if (doc.pages.len == 0) return null;
    const first = doc.pages[0];
    const size = fit.size(first, width, height);
    const pixels = alloc.alloc(u8, size.w * size.h) catch return null; // A cover's, in 32 bits
    const page: Page = .{ .buf = pixels, .width = size.w, .height = size.h, .stride = size.w };
    // Its own raster and fonts: a cover is drawn once, at a size no view shares, and
    // its fonts let go of with `alloc`
    var r = render.Raster.init(alloc, size.w, size.h) catch return null;
    var fonts = render.Fonts.init(alloc, null) catch return null;
    const device = fit.into(first, size.w, size.h);
    render.draw(&doc, alloc, 0, page, device, &fonts, &r, null) catch |err| {
        // Drawn as far as it got: still the page, and better than no cover
        if (err == error.OutOfMemory) return null;
    };
    const file = png_write.gray(alloc, page) catch return null;
    assert(file.len > 0);
    return file;
}

test "a PDF's cover is its first page, the page's shape, within the size asked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = first_page(arena.allocator(), @embedFile("../pdf/testdata/plain.pdf"), 120, 160);
    try std.testing.expect(file != null);
    try std.testing.expect(png.is_png(file.?));
    const locked = @embedFile("../pdf/testdata/aes_256_user.pdf");
    try std.testing.expect(first_page(arena.allocator(), locked, 120, 160) == null);
}
