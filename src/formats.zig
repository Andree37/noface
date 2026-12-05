//! The book formats noface opens, the covers it finds inside books, and the pictures it
//! decodes beyond its own JPEG and PNG: each of the device family's own (platform.zig
//! `books`), walked as tables, then PDF and EPUB, on every device. Nothing here names a format
//! of one device's: a book is opened by what its bytes say it is.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("base/memory.zig");
const gray = @import("base/gray.zig");
const book = @import("model/book.zig");
const epub_format = @import("epub/format.zig");
const zip = @import("epub/zip.zig");
const pdf_format = @import("pdf/format.zig");
const platform = @import("platform.zig");

const natives = platform.books.natives;

/// What opening a book can fail with: any format's own, or none taking it.
pub const ParseError = error{UnknownFormat} || epub_format.ParseError ||
    pdf_format.ParseError || natives_errors: {
    var all: type = error{};
    for (natives) |F| all = all || F.ParseError;
    break :natives_errors all;
};

/// The book in `data`, read by the format its bytes say it is: the device's own first,
/// each known by a magic its file starts with, then EPUB, a zip, known from its end
/// (a zip may start with anything, so it's asked last).
// Assertions: `data` is a file's bytes, outside data, which each format checks itself
/// `password` opens a locked PDF; every other format has none and passes it over.
pub fn parse(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
    password: []const u8,
) ParseError!book.Book {
    assert(scratch.kind == .bump); // What a format reads parts through, then lets go
    inline for (natives) |F| {
        if (F.sniff(data)) return F.parse(alloc, scratch, data);
    }
    if (pdf_format.sniff(data)) return pdf_format.parse_locked(alloc, scratch, data, password);
    if (epub_format.sniff(data)) return epub_format.parse(alloc, scratch, data);
    return error.UnknownFormat;
}

/// The book laid out by its file in `data` (a PDF), as `parse` reads it, with the
/// document it was read through kept open in `alloc`, for drawing its pages.
pub fn parse_fixed(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
    password: []const u8,
) ParseError!pdf_format.Opened {
    assert(fixed_layout(data)); // Asked only of what is one
    const opened = try pdf_format.parse_open(alloc, scratch, data, password);
    assert(opened.book.fixed_layout);
    return opened;
}

/// Whether `parse` reads the book in `data` as one laid out by its file (a PDF), by what
/// its bytes say it is, as `parse` asks: a device's own format first.
pub fn fixed_layout(data: []const u8) bool {
    inline for (natives) |F| {
        if (F.sniff(data)) return false;
    }
    return pdf_format.sniff(data);
}

/// What tells the book in `data` from another file of the same size, read at every
/// open: what its saved page breaks and words are kept under (reader/page_store.zig),
/// so another edition of it, the same size, never reads them as its own. Its size, and
/// for an EPUB its central directory (epub/format.zig `print`), which prints all of its
/// content from a few KB. Any other book, or an EPUB whose directory can't be read, by
/// its first and last bytes, where a file changed in place almost always changes (a
/// PDF's header and trailer), as reader/fixed_store.zig keys a PDF.
pub fn print(data: []const u8) u64 {
    assert(data.len > 0);
    const by_directory = if (epub(data)) epub_format.print(data) else null;
    const content = by_directory orelse ends_print(data);
    const parts = [_]u64{ data.len, content };
    assert(parts[0] == data.len);
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(&parts));
}

/// How much of a book's start and end `ends_print` reads: enough for a header and a
/// trailer, without reading all of it at every open.
const ends_bytes = 1024;

/// The book in `data` printed by its first and last `ends_bytes`.
fn ends_print(data: []const u8) u64 {
    assert(data.len > 0);
    const ends = @min(data.len, ends_bytes);
    assert(ends <= data.len); // A book smaller than both ends is read whole, twice
    const parts = [_]u64{
        std.hash.Wyhash.hash(0, data[0..ends]),
        std.hash.Wyhash.hash(0, data[data.len - ends ..]),
    };
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(&parts));
}

/// Whether `parse` reads the book in `data` as an EPUB: no other format, asked first,
/// takes it.
fn epub(data: []const u8) bool {
    inline for (natives) |F| {
        if (F.sniff(data)) return false;
    }
    if (pdf_format.sniff(data)) return false;
    return epub_format.sniff(data);
}

/// A book's own cover: inside `data`, from the first of the device's covers that finds
/// one, or the picture an EPUB names its cover, read in `alloc`; null for none.
pub fn cover(alloc: std.mem.Allocator, data: []const u8) ?[]const u8 {
    inline for (platform.books.covers) |C| {
        if (C.cover(data)) |picture| {
            assert(picture.len > 0);
            assert(picture.len <= data.len);
            return picture;
        }
    }
    if (epub(data)) return epub_format.cover(alloc, data);
    return null;
}

/// Whether one of the device's own picture decoders takes `data`.
pub fn device_picture(data: []const u8) bool {
    inline for (platform.books.pictures) |P| {
        if (P.is_mine(data)) return true;
    }
    return false;
}

/// The picture in `data` decoded by the device's own decoder that takes it, at exactly
/// `width` x `height`, its pixels in `alloc`, which frees all at once (the decoder's
/// pixels may sit inside a block of its own); null when none takes it or it fails.
pub fn decode_device_picture(
    alloc: std.mem.Allocator,
    data: []const u8,
    width: u32,
    height: u32,
) ?gray.Gray {
    assert(width > 0);
    assert(height > 0);
    inline for (platform.books.pictures) |P| {
        if (P.is_mine(data)) return P.decode_at(alloc, data, width, height);
    }
    return null;
}

test "a file of no format noface knows is refused as such" {
    var bytes: [16]u8 = @splat(0);
    var region = try memory.Region.reserve("test", .bump, 1 << 20);
    defer region.release();
    const refused = parse(std.testing.allocator, &region, &bytes, "");
    try std.testing.expectError(error.UnknownFormat, refused);
    try std.testing.expect(cover(std.testing.allocator, &bytes) == null);
    try std.testing.expect(!device_picture(&bytes));
}

test "a book's print tells it from another of its size: an EPUB by its directory" {
    const alloc = std.testing.allocator;
    const book_epub = @embedFile("testdata/scenario.epub");
    const k = print(book_epub);
    try std.testing.expectEqual(k, print(book_epub));
    // Another edition, the same size: a file in it changed, so its CRC-32 too
    const dir = try zip.directory(book_epub);
    const crc_at = dir.start + 16; // The first file's CRC-32, in its directory header
    const edited = try alloc.dupe(u8, book_epub);
    defer alloc.free(edited);
    edited[crc_at] +%= 1;
    try std.testing.expect(print(edited) != k);
    // Any other book by its ends: a PDF's trailer changed in place
    const pdf = @embedFile("testdata/pages.pdf");
    const trailer = try alloc.dupe(u8, pdf);
    defer alloc.free(trailer);
    trailer[trailer.len - 2] +%= 1;
    try std.testing.expect(print(trailer) != print(pdf));
}
