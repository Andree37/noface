//! A book's cover as the library saves it once and shows it after: a PDF's first page
//! drawn, or the picture an EPUB names its cover, fitted into the size the library shows
//! covers at and written as a PNG file. Saved at that size, it's quick to decode at
//! every use however large the book's own picture is: a cover of 1482x2304 took 79 ms
//! on a Paperwhite to decode at each library use, saved as it was.
const std = @import("std");
const assert = std.debug.assert;
const rows = @import("../gfx/rows.zig");
const pdf_document = @import("../pdf/document.zig");
const test_files = @import("../pdf/test_files.zig");
const xref = @import("../pdf/xref.zig");
const Page = @import("../gfx/page.zig").Page;
const png_write = @import("../gfx/png_write.zig");
const image = @import("../gfx/image.zig");
const decoder_memory = @import("../gfx/decoder_memory.zig");
const workspace = @import("../gfx/workspace.zig");
const memory = @import("../base/memory.zig");
const fit = @import("fit.zig");
const render = @import("page.zig");
const Kept = @import("picture_kept.zig").Kept;
const page_work = @import("page_work.zig");
const painter = @import("painter.zig");
const text_draw = @import("text_draw.zig");
const letters = @import("letters.zig");
const png = @import("../gfx/png.zig");
const book_picture = @import("book_picture.zig");

/// Which drawing made a saved cover, raised when a cover would come out otherwise; what
/// each version changed is in docs/SAVED_DATA.md.
pub const drawn_by: u32 = 5;
/// The note each saved cover carries of `drawn_by` (png_write.zig `Note`), its type
/// private to noface: "nf", then "Db", drawn by.
pub const drawn_by_note: png_write.Note = .{ .kind = "nfDb", .data = &drawn_by_bytes };
const drawn_by_bytes: [4]u8 = @bitCast(std.mem.nativeToBig(u32, drawn_by));

/// Whether the cover file in `data` was made by this drawing: its note says `drawn_by`.
/// A cover saved before covers carried one, or by another drawing, wasn't.
pub fn drawn_now(data: []const u8) bool {
    const note = png.note(data, drawn_by_note.kind) orelse return false;
    return std.mem.eql(u8, note, drawn_by_note.data);
}

/// The most memory drawing a PDF's cover takes (`first_page`), which the library's
/// scratch it's drawn in holds (setup.zig): a page's own work (page_work.zig
/// `page_work_bytes`: its content, the fonts it reads, its pictures), the rooms its
/// shapes and paths are made in (painter.zig `Rooms`), the fonts it keeps, and the
/// document's own. Short of it, a cover with a page-sized picture is short of memory.
pub const first_page_bytes: u32 = std.mem.alignForward(
    u32,
    page_work.page_work_bytes + rooms_bytes + fonts_bytes + document_bytes,
    memory.unit_bytes, // A region's size: whole units
);
/// The rooms a cover's page is drawn with, made once for it (`painter.Raster`).
const rooms_bytes: u32 = painter.Rooms.bytes;
/// The fonts a cover's page keeps (`text_draw.Fonts`): their table and programs, and the
/// letters they draw with the one they're drawn in.
const fonts_bytes: u32 = text_draw.kept_bytes + letters.Letters.memory_bytes;
/// The document's own beside its page: its table, the objects its first page reads and
/// the window it inflates through, and the cover's band, pixels and PNG, all of which
/// last while its page is drawn. A table of a hundred thousand objects takes 1.6 MB;
/// the most any of 1150 test PDFs' covers took, all together, left more than this of
/// `first_page_bytes` unused.
const document_bytes: u32 = 4 << 20;

comptime {
    // A page's work is most of it: what a cover needs past an open book's page is
    // made once, whatever's drawn
    assert(rooms_bytes + fonts_bytes + document_bytes < page_work.page_work_bytes);
    // A table of a hundred thousand objects, its numbers and entries, fits beside the
    // rest of the document's own
    assert(100_000 * (@sizeOf(u32) + @sizeOf(xref.Entry)) < document_bytes / 2);
}

/// The most a cover's pictures' decoding holds: a picture's whole workspace, as the
/// screen's decoders lend one, so no picture of a cover is decoded smaller than it
/// would be shown. An SVG's own drawing comes out of it too (svg.zig `draw`), so the
/// pictures an SVG cover draws may be.
pub const decoders_bytes: u32 = workspace.bytes_max;
/// The region a cover's decoders are lent from: `decoders_bytes`, and a unit past it
/// for its blocks' alignment, so the workspace's own limit is what turns a picture
/// down, never the region running short below it.
pub const decoders_region_bytes: u32 = decoders_bytes + memory.unit_bytes;

comptime {
    // Every block a picture's decoding takes, each aligned to a cache line at most,
    // fits the unit past
    assert(workspace.blocks_max * std.atomic.cache_line <= memory.unit_bytes);
}

/// A cover's decoders in `budget`, emptied after each cover: a picture's workspace
/// may take `decoders_bytes` of it.
pub fn decoders_in(budget: *memory.Budget) workspace.Memory {
    assert(budget.limit == decoders_region_bytes); // Sized as covers decode
    assert(budget.live == 0); // Each cover's own
    return .{ .parent = budget.allocator(), .limit = decoders_bytes };
}

/// The JPEG, PNG, WebP or SVG in `picture` as a PNG file as large as fits `width` by
/// `height` in its shape, made in `alloc`. `NotAPicture` for one that isn't a picture noface
/// decodes or draws, damaged, or past what the decoders ever hold: never one to try
/// again. `OutOfMemory` for one that couldn't be made now, for want of memory the
/// decoders may have later: tried again then. It's decoded in `decoders`.
pub fn of_picture(
    alloc: std.mem.Allocator,
    decoders: workspace.Memory,
    picture: []const u8,
    width: u32,
    height: u32,
) error{ OutOfMemory, NotAPicture }![]const u8 {
    assert(width > 0);
    assert(height > 0);
    const box = rows.Size{ .width = width, .height = height };
    const gray = book_picture.fitted(alloc, decoders, picture, box) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Undecodable => return error.NotAPicture,
    };
    const page: Page = .{
        .buf = gray.pixels,
        .width = gray.width,
        .height = gray.height,
        .stride = gray.width,
    };
    const file = try png_write.gray(alloc, page, &.{drawn_by_note});
    assert(png.is_png(file));
    return file;
}

/// The PDF in `data`'s first page as a PNG file at most `width` by `height`, made in
/// `alloc`. `NotDrawn` for one locked with a password, damaged past opening, or without
/// pages: never one to try again. `OutOfMemory` for one that couldn't be drawn now. A
/// font it doesn't carry is left out: there's no reader's font here. Its pictures are
/// decoded in `decoders`.
pub fn first_page(
    alloc: std.mem.Allocator,
    decoders: workspace.Memory,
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
    if (doc.pages.len == 0) return error.NotDrawn;
    const size = fit.size(doc.pages[0], width, height);
    // Its own raster and fonts: a cover is drawn once, at a size no view shares, and
    // its fonts let go of with `alloc`; its pictures kept for no drawing after
    var shape_raster = try painter.Raster.init(alloc, size.width, painter.raster_rows);
    var fonts = try text_draw.Fonts.init(alloc, null);
    var pictures: Kept = .none;
    // A damaged page drawn as far as it got: still the page, and better than no cover
    const raster = &shape_raster;
    const page = try render.draw_fitted(&doc, alloc, decoders, 0, size, &fonts, &pictures, raster);
    const file = try png_write.gray(alloc, page, &.{drawn_by_note});
    assert(file.len > 0);
    return file;
}

/// The tests' decoders where none of the screen's are in use: the testing allocator, as
/// large a workspace as the app's.
const test_decoders: workspace.Memory = .{
    .parent = std.testing.allocator,
    .limit = workspace.bytes_max,
};

test "a PDF's cover is its first page, the page's shape, within the size asked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plain = @embedFile("../pdf/testdata/plain.pdf");
    const file = try first_page(arena.allocator(), test_decoders, plain, 120, 160);
    try std.testing.expect(png.is_png(file));
    // Locked: never drawn, and never to try again
    const locked = @embedFile("../pdf/testdata/aes_256_user.pdf");
    const refused = first_page(arena.allocator(), test_decoders, locked, 120, 160);
    try std.testing.expectError(error.NotDrawn, refused);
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
    for (&pixels, 0..) |*pixel, i| pixel.* = @intCast(i % 251);
    const tall: Page = .{ .buf = &pixels, .width = 300, .height = 600, .stride = 300 };
    const picture = try png_write.gray(alloc, tall, &.{});
    const file = try of_picture(alloc, decoder_memory.lent(), picture, 120, 160);
    const saved = image.decode_gray(alloc, file).?;
    try std.testing.expectEqual(@as(u32, 80), saved.width);
    try std.testing.expectEqual(@as(u32, 160), saved.height);
    // Saved by this drawing, and known so; a PNG without the note (as every cover saved
    // before covers carried one) isn't
    try std.testing.expect(drawn_now(file));
    try std.testing.expect(!drawn_now(picture));
    try std.testing.expect(!drawn_now("not a picture"));
    const not_one = of_picture(alloc, decoder_memory.lent(), "not a picture", 120, 160);
    try std.testing.expectError(error.NotAPicture, not_one);
}

/// A one-page PDF whose page is a picture of rows of 3 MB samples, each and its grays
/// more than a page short of memory holds, its samples read a row at a time.
pub fn test_wide_picture_pdf(alloc: std.mem.Allocator) ![]u8 {
    const wide = render.test_wide_picture;
    return test_picture_pdf(alloc, wide.width, wide.height, 1);
}

/// A one-page PDF whose page is a picture of `width` by `height` samples, filling it
/// (page.zig `test_picture_stream`).
pub fn test_picture_pdf(alloc: std.mem.Allocator, width: u32, height: u32, components: u32) ![]u8 {
    const picture = try render.test_picture_stream(alloc, width, height, components);
    const content = "q 612 0 0 792 0 0 cm /Im1 Do Q";
    return test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] " ++
            "/Resources << /XObject << /Im1 4 0 R >> >> /Contents 5 0 R >>",
        picture,
        try test_files.stream(alloc, "", content),
    });
}

/// Room for a cover's document, its rooms and fonts and half a page's picture's grays,
/// not a row of 3 MB samples and its grays (`test_wide_picture_pdf`): a cover memory
/// can't hold its picture for.
pub const test_short_bytes: u32 = std.mem.alignForward(
    u32,
    first_page_bytes - page_work.page_work_bytes + page_work.picture_grays_max / 2,
    memory.unit_bytes,
);

test "a PDF's cover of a page-sized picture is drawn in the library's scratch, not blank" {
    // Once the cover's raster and rooms left the library's scratch too little for a
    // scanned first page's picture, which was passed over: the cover was saved blank,
    // and never made again
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var decoders = memory.Budget{ .name = "decoders", .child = alloc, .limit = 16 << 20 };
    decoder_memory.use(&decoders);
    defer decoder_memory.stop_using(&decoders);
    const Case = struct { width: u32, height: u32, components: u32 };
    const cases = [_]Case{
        .{ .width = 3400, .height = 4600, .components = 1 }, // 15 MB of gray samples
        .{ .width = 2000, .height = 2600, .components = 3 }, // 15 MB of RGB
    };
    for (cases) |case| {
        const pdf = try test_picture_pdf(alloc, case.width, case.height, case.components);
        var region = try memory.Region.reserve("library scratch", .bump, first_page_bytes);
        defer region.release();
        var budget: memory.Budget = .{
            .name = "library scratch",
            .region = &region,
            .limit = first_page_bytes,
        };
        const file = try first_page(budget.allocator(), decoder_memory.lent(), pdf, 270, 360);
        const saved = image.decode_gray(alloc, file).?;
        // Random samples, each pixel their mean: the cover gray throughout, white if blank
        var gray: u32 = 0;
        for (saved.pixels) |pixel| gray += @intFromBool(pixel > 64 and pixel < 192);
        try std.testing.expect(gray > saved.pixels.len / 2);
    }
}

test "a PDF's cover memory can't hold its picture for is out of memory, never drawn without" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_wide_picture_pdf(alloc);
    // Room for the document, its rooms and fonts, not the picture's row and its grays
    const short = test_short_bytes;
    var region = try memory.Region.reserve("library scratch", .bump, short);
    defer region.release();
    var budget: memory.Budget = .{ .name = "library scratch", .region = &region, .limit = short };
    const drawn = first_page(budget.allocator(), test_decoders, pdf, 270, 360);
    try std.testing.expectError(error.OutOfMemory, drawn);
}
