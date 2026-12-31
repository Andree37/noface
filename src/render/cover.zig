//! A book's cover as the library saves it once and shows it after: a PDF's first page
//! drawn, or the picture an EPUB names its cover, as a PNG file of the size the library
//! shows covers at, so showing it decodes no more than is shown.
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

/// Which drawing made a saved cover, raised when any cover would come out changed: each
/// version's changes are in docs/SAVED_DATA.md.
pub const drawn_by: u32 = 6;
/// The note each saved cover carries of `drawn_by` (png_write.zig `Note`), its type
/// private to noface: "nf", then "Db", drawn by.
pub const drawn_by_note: png_write.Note = .{ .kind = "nfDb", .data = &drawn_by_bytes };
const drawn_by_bytes: [4]u8 = @bitCast(std.mem.nativeToBig(u32, drawn_by));

/// Whether the cover file in `data` was made by this drawing: its note says `drawn_by`.
pub fn drawn_now(data: []const u8) bool {
    const note = png.note(data, drawn_by_note.kind) orelse return false;
    return std.mem.eql(u8, note, drawn_by_note.data);
}

/// The most memory drawing a PDF's cover takes (`first_page`), a region's whole units: its
/// page's own, the rooms and fonts it's drawn with, and its document's.
pub const first_page_bytes: u32 = std.mem.alignForward(
    u32,
    page_work.page_work_bytes + rooms_bytes + fonts_bytes + document_bytes,
    memory.unit_bytes,
);
/// The rooms a cover's page is drawn with, made once for it (`painter.Raster`).
const rooms_bytes: u32 = painter.Rooms.bytes;
/// The fonts a cover's page keeps (`text_draw.Fonts`): their table and programs, and the
/// letters they draw with the one they're drawn in.
const fonts_bytes: u32 = text_draw.kept_bytes + letters.Letters.memory_bytes;
/// The document's own beside its page: its table, the objects its first page reads and the
/// window it inflates through, and the cover's band, pixels and PNG.
const document_bytes: u32 = 4 << 20;
/// The objects of a document whose table fits beside the rest of its own.
const objects_held = 100_000;

comptime {
    assert(rooms_bytes + fonts_bytes + document_bytes < page_work.page_work_bytes);
    const table_bytes = objects_held * (@sizeOf(u32) + @sizeOf(xref.Entry));
    assert(table_bytes < document_bytes / 2);
}

/// The most a cover's pictures' decoding holds: what the screen's decoders lend one, an
/// SVG's own drawing in it too (svg.zig `draw`).
pub const decoders_bytes: u32 = workspace.bytes_max;
/// The region a cover's decoders are lent from: `decoders_bytes`, and a unit for its
/// blocks' alignment, so a picture is turned down by the workspace's own limit.
pub const decoders_region_bytes: u32 = decoders_bytes + memory.unit_bytes;

comptime {
    const alignment_bytes_max = workspace.blocks_max * std.atomic.cache_line;
    assert(alignment_bytes_max <= memory.unit_bytes);
}

/// A cover's decoders in `budget`, emptied after each cover: a picture's workspace
/// may take `decoders_bytes` of it.
pub fn decoders_in(budget: *memory.Budget) workspace.Memory {
    assert(budget.limit == decoders_region_bytes);
    assert(budget.live == 0);
    return .{ .parent = budget.allocator(), .limit = decoders_bytes };
}

/// Why a picture gave no cover.
pub const PictureError = error{
    /// No memory for it now: worth trying again.
    OutOfMemory,
    /// Not a picture noface decodes or draws, damaged, or past what the decoders ever
    /// hold: never worth trying again.
    NotAPicture,
};

/// The JPEG, PNG, WebP or SVG in `picture` as a PNG file as large as fits `width` by
/// `height` in its shape, made in `alloc`, decoded in `decoders`.
pub fn of_picture(
    alloc: std.mem.Allocator,
    decoders: workspace.Memory,
    picture: []const u8,
    width: u32,
    height: u32,
) PictureError![]const u8 {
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

/// Why a PDF gave no cover.
pub const PageError = error{
    /// No memory for it now: worth trying again.
    OutOfMemory,
    /// Locked with a password, damaged past opening, or without pages: never worth
    /// trying again.
    NotDrawn,
};

/// The first page of the PDF in `data`, as far as it can be read and in the fonts it
/// carries alone, as a PNG file at most `width` by `height`, made in `alloc`.
pub fn first_page(
    alloc: std.mem.Allocator,
    decoders: workspace.Memory,
    data: []const u8,
    width: u32,
    height: u32,
) PageError![]const u8 {
    assert(width > 0);
    assert(height > 0);
    var doc = pdf_document.Document.open(alloc, data, "") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotDrawn,
    };
    if (doc.pages.len == 0) return error.NotDrawn;
    const size = fit.size(doc.pages[0], width, height);
    var shape_raster = try painter.Raster.init(alloc, size.width, painter.raster_rows);
    const stand_in = null;
    var fonts = try text_draw.Fonts.init(alloc, stand_in);
    var pictures: Kept = .none;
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
}

test "a PDF locked with a password has no cover" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const locked = @embedFile("../pdf/testdata/aes_256_user.pdf");
    const refused = first_page(arena.allocator(), test_decoders, locked, 120, 160);
    try std.testing.expectError(error.NotDrawn, refused);
}

test "a cover is known as this drawing's by its note, any other file isn't" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pixels: [4]u8 = @splat(0);
    const page: Page = .{ .buf = &pixels, .width = 2, .height = 2, .stride = 2 };
    try std.testing.expect(drawn_now(try png_write.gray(alloc, page, &.{drawn_by_note})));
    const no_version: [drawn_by_bytes.len]u8 = @splat(0);
    const by_another: png_write.Note = .{ .kind = drawn_by_note.kind, .data = &no_version };
    try std.testing.expect(!drawn_now(try png_write.gray(alloc, page, &.{by_another})));
    try std.testing.expect(!drawn_now(try png_write.gray(alloc, page, &.{})));
    try std.testing.expect(!drawn_now("not a picture"));
}

test "a book's picture is saved as a PNG as large as fits the size asked, in its shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var decoders = memory.Budget{ .name = "decoders", .child = alloc, .limit = 16 << 20 };
    decoder_memory.use(&decoders);
    defer decoder_memory.stop_using(&decoders);
    var pixels: [300 * 600]u8 = undefined;
    for (&pixels, 0..) |*pixel, i| pixel.* = @intCast(i % 251);
    const tall: Page = .{ .buf = &pixels, .width = 300, .height = 600, .stride = 300 };
    const picture = try png_write.gray(alloc, tall, &.{});
    const file = try of_picture(alloc, decoder_memory.lent(), picture, 120, 160);
    const saved = image.decode_gray(alloc, file).?;
    try std.testing.expectEqual(@as(u32, 80), saved.width);
    try std.testing.expectEqual(@as(u32, 160), saved.height);
    try std.testing.expect(drawn_now(file));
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

/// Room for a cover's document, rooms and fonts and half a page's pictures' grays, and not
/// for a row of `test_wide_picture_pdf`'s samples and its grays.
pub const test_short_bytes: u32 = std.mem.alignForward(
    u32,
    first_page_bytes - page_work.page_work_bytes + page_work.picture_grays_max / 2,
    memory.unit_bytes,
);

test "a PDF's cover of a page-sized picture is drawn in the library's scratch, not blank" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var decoders = memory.Budget{ .name = "decoders", .child = alloc, .limit = 16 << 20 };
    decoder_memory.use(&decoders);
    defer decoder_memory.stop_using(&decoders);
    const Case = struct { width: u32, height: u32, components: u32 };
    const gray_scan: Case = .{ .width = 3400, .height = 4600, .components = 1 };
    const color_scan: Case = .{ .width = 2000, .height = 2600, .components = 3 };
    const cases = [_]Case{ gray_scan, color_scan };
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
        var mean_of_random: u32 = 0;
        for (saved.pixels) |pixel| mean_of_random += @intFromBool(pixel > 64 and pixel < 192);
        try std.testing.expect(mean_of_random > saved.pixels.len / 2);
    }
}

test "a PDF's cover memory can't hold its picture for is out of memory, never drawn without" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_wide_picture_pdf(alloc);
    const short = test_short_bytes;
    var region = try memory.Region.reserve("library scratch", .bump, short);
    defer region.release();
    var budget: memory.Budget = .{ .name = "library scratch", .region = &region, .limit = short };
    const drawn = first_page(budget.allocator(), test_decoders, pdf, 270, 360);
    try std.testing.expectError(error.OutOfMemory, drawn);
}
