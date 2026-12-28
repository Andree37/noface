//! The book formats noface opens, the covers it finds inside books, and the pictures it
//! decodes beyond its own JPEG and PNG: each of the device family's own (platform.zig
//! `books`), walked as tables, then PDF and EPUB, on every device. Nothing here names a format
//! of one device's: a book is opened by what its bytes say it is (`kind`), worked out
//! once and passed to whatever asks again (`open`, `print`, `cover`).
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("base/memory.zig");
const digest = @import("base/digest.zig");
const gray = @import("base/gray.zig");
const book = @import("model/book.zig");
const epub_format = @import("epub/format.zig");
const zip = @import("epub/zip.zig");
const pdf_format = @import("pdf/format.zig");
const svg_words = @import("render/svg_words.zig");
const platform = @import("platform.zig");

const natives = platform.books.natives;

/// What opening a book can fail with: any format's own, or none taking it.
pub const ParseError = error{UnknownFormat} || epub_format.ParseError ||
    pdf_format.ParseError || natives_errors: {
    var all: type = error{};
    for (natives) |F| all = all || F.ParseError;
    break :natives_errors all;
};

/// What a book's bytes say it is (model/book.zig `Kind`).
pub const Kind = book.Kind;

/// The kind of book in `data`, by its bytes: the device's own first, each known by a
/// magic its file starts with. Then a file starting with a zip's local header is a zip,
/// an EPUB or none, whatever its first files hold (a PDF stored in it, whose `%PDF-`
/// would say PDF within the first KB). Then PDF; then EPUB, a zip known from its end,
/// which may start with anything (a split archive's marker), so it's asked last. Null
/// for none noface opens.
// Assertions: `data` is a file's bytes, outside data, which each format checks itself.
pub fn kind(data: []const u8) ?Kind {
    inline for (natives) |F| {
        if (F.sniff(data)) return .device;
    }
    if (std.mem.startsWith(u8, data, &std.zip.local_file_header_sig)) {
        return if (epub_format.sniff(data)) .epub else null;
    }
    if (pdf_format.sniff(data)) return .pdf;
    if (epub_format.sniff(data)) return .epub;
    return null;
}

/// A book opened: one noface lays out (`flowing`), or one laid out by its file with the
/// document it was read through, kept open for drawing its pages (`fixed`).
pub const Opened = union(enum) {
    flowing: book.Book,
    fixed: pdf_format.Opened,
};

/// The book in `data`, whose bytes say it's of kind `k` (`kind`), read in `alloc`, its
/// parts read through `scratch` and let go of. `password` opens a locked PDF; no other
/// format has one, and it's never given one.
pub fn open(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
    k: Kind,
    password: []const u8,
) ParseError!Opened {
    assert(scratch.kind == .bump); // What a format reads parts through, then lets go
    if (!k.fixed_layout()) assert(password.len == 0);
    const opened: Opened = switch (k) {
        .device => .{ .flowing = try open_device(alloc, scratch, data) },
        .pdf => .{ .fixed = try pdf_format.parse_open(alloc, scratch, data, password) },
        .epub => .{ .flowing = try open_epub(alloc, scratch, data) },
    };
    assert((opened == .fixed) == k.fixed_layout());
    return opened;
}

/// The EPUB in `data`, and the words in its SVGs found where they're drawn.
fn open_epub(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
) ParseError!book.Book {
    const read = try epub_format.parse(alloc, scratch, data);
    assert(read.paragraphs.len > 0);
    const limit = scratch.bytes.len;
    var pictures: memory.Budget = .{ .name = "words", .region = scratch, .limit = limit };
    try svg_words.find_all(alloc, &pictures, read.paragraphs);
    assert(!read.fixed_layout);
    return read;
}

/// The book in `data` read by whichever of the device's own formats its magic says.
fn open_device(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
) ParseError!book.Book {
    assert(kind(data) == .device); // Asked only of what said it's one
    inline for (natives) |F| {
        if (F.sniff(data)) return F.parse(alloc, scratch, data);
    }
    unreachable; // `kind` found one of them
}

/// What tells the book in `data`, of kind `k`, from another file of the same size,
/// read at every open: what its saved page breaks and words are kept under
/// (reader/page_store.zig), and a PDF's pages as read (reader/fixed_store.zig), so
/// another edition of it, the same size, never reads them as its own. Its size, and
/// for an EPUB its central directory (epub/format.zig `print`), which prints all of its
/// content from a few KB. Any other book, or an EPUB whose directory can't be read, as
/// any file (`file_print`).
pub fn print(data: []const u8, k: Kind) u64 {
    assert(data.len > 0);
    const by_directory = switch (k) {
        .epub => epub_format.print(data),
        .device, .pdf => null,
    };
    if (by_directory != null) assert(k == .epub); // Only an EPUB has a directory
    const directory = by_directory orelse return file_print(data);
    return digest.of_numbers(0, &.{ data.len, directory });
}

/// The file in `data` as one number, to tell it from another and from itself changed:
/// its size, and its first and last bytes (`ends_print`), where a file changed in place
/// almost always changes (a PDF's header and trailer, a picture's header and end).
pub fn file_print(data: []const u8) u64 {
    assert(data.len > 0);
    return digest.of_numbers(0, &.{ data.len, ends_print(data) });
}

/// How much of a file's start and end `ends_print` reads: enough for a header and a
/// trailer, or a font's table directory, without reading all of it at every open.
const ends_bytes = 1024;

/// The file in `data` printed by its first and last `ends_bytes`: what changes when a
/// file is changed in place, almost always, for a book (formats' headers and trailers)
/// or a font (its tables' checksums, at its start).
pub fn ends_print(data: []const u8) u64 {
    assert(data.len > 0);
    const ends = @min(data.len, ends_bytes);
    assert(ends <= data.len); // A file smaller than both ends is read whole, twice
    return digest.of_numbers(0, &.{
        std.hash.Wyhash.hash(0, data[0..ends]),
        std.hash.Wyhash.hash(0, data[data.len - ends ..]),
    });
}

/// The book in `data`'s own cover, of kind `k`: inside it, from the first of the
/// device's covers that finds one, or the picture an EPUB names its cover, read in
/// `alloc`; null for none, and an error when there's no room to read the book for it.
/// A PDF has none inside: its cover is its first page, drawn (render/cover.zig).
pub fn cover(
    alloc: std.mem.Allocator,
    data: []const u8,
    k: Kind,
) error{OutOfMemory}!?[]const u8 {
    switch (k) {
        .device => inline for (platform.books.covers) |C| {
            if (C.cover(data)) |picture| {
                assert(picture.len > 0);
                assert(picture.len <= data.len);
                return picture;
            }
        },
        .epub => return epub_format.cover(alloc, data),
        .pdf => {},
    }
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

test "a file of no format noface knows is none, and a book is known by its bytes" {
    var bytes: [16]u8 = @splat(0);
    try std.testing.expectEqual(@as(?Kind, null), kind(&bytes));
    try std.testing.expect(!device_picture(&bytes));
    try std.testing.expectEqual(@as(?Kind, .epub), kind(@embedFile("testdata/scenario.epub")));
    try std.testing.expectEqual(@as(?Kind, .pdf), kind(@embedFile("testdata/pages.pdf")));
}

test "a zip is asked first, so an EPUB holding a PDF's marker opens as an EPUB" {
    const alloc = std.testing.allocator;
    const epub = try alloc.dupe(u8, @embedFile("testdata/scenario.epub"));
    defer alloc.free(epub);
    // A PDF's marker in its first file, its mimetype, stored as it is at its start
    const marker = "%PDF-";
    const at = std.mem.indexOf(u8, epub, "application/epub+zip").?;
    @memcpy(epub[at..][0..marker.len], marker);
    try std.testing.expect(pdf_format.sniff(epub)); // Both would take it
    try std.testing.expectEqual(@as(?Kind, .epub), kind(epub));
    // A file starting as a zip but not one: none, never a PDF
    const cut = epub[0 .. at + marker.len];
    try std.testing.expectEqual(@as(?Kind, null), kind(cut));
}

test "a PDF opens laid out by its file, an EPUB flowing" {
    var region = try memory.Region.reserve("test", .bump, 4 << 20);
    defer region.release();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pdf = @embedFile("testdata/pages.pdf");
    const fixed = try open(arena.allocator(), &region, pdf, .pdf, "");
    try std.testing.expect(fixed == .fixed);
    try std.testing.expect(fixed.fixed.book.fixed_layout);
    const epub = @embedFile("testdata/scenario.epub");
    const flowing = try open(arena.allocator(), &region, epub, .epub, "");
    try std.testing.expect(flowing == .flowing);
    try std.testing.expect(!flowing.flowing.fixed_layout);
}

test "a book's print tells it from another of its size: an EPUB by its directory" {
    const alloc = std.testing.allocator;
    const book_epub = @embedFile("testdata/scenario.epub");
    const k = print(book_epub, .epub);
    try std.testing.expectEqual(k, print(book_epub, .epub));
    // Another edition, the same size: a file in it changed, so its CRC-32 too
    const dir = try zip.directory(book_epub);
    const crc_at = dir.start + 16; // The first file's CRC-32, in its directory header
    const edited = try alloc.dupe(u8, book_epub);
    defer alloc.free(edited);
    edited[crc_at] +%= 1;
    try std.testing.expect(print(edited, .epub) != k);
    // Any other book by its ends: a PDF's trailer changed in place
    const pdf = @embedFile("testdata/pages.pdf");
    const trailer = try alloc.dupe(u8, pdf);
    defer alloc.free(trailer);
    trailer[trailer.len - 2] +%= 1;
    try std.testing.expect(print(trailer, .pdf) != print(pdf, .pdf));
}
