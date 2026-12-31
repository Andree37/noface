//! The book formats noface opens, the covers it finds inside books, and the pictures it
//! decodes beyond its own JPEG and PNG: the device family's own (platform.zig `books`), then
//! PDF and EPUB, on every device. A book is opened by what its bytes say it is (`kind`),
//! worked out once and passed to whatever asks again (`open`, `print`, `cover`).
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

/// The kind of book in `data`, by how it starts, then, for a zip that starts with anything,
/// by how it ends; null for none noface opens.
pub fn kind(data: []const u8) ?Kind {
    inline for (natives) |F| {
        if (F.sniff(data)) return .device;
    }
    const starts_as_a_zip = std.mem.startsWith(u8, data, &std.zip.local_file_header_sig);
    if (starts_as_a_zip) {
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

/// The book in `data`, of kind `k`, read in `alloc`, its parts read through `scratch` and
/// let go of. `password` opens a locked PDF, and is empty for any other format.
pub fn open(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
    k: Kind,
    password: []const u8,
) ParseError!Opened {
    assert(scratch.kind == .bump);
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
    assert(kind(data) == .device);
    inline for (natives) |F| {
        if (F.sniff(data)) return F.parse(alloc, scratch, data);
    }
    unreachable;
}

/// What tells the book in `data`, of kind `k`, from another edition of it the same size:
/// what's saved of it is kept under this (reader/page_store.zig, reader/fixed_store.zig).
pub fn print(data: []const u8, k: Kind) u64 {
    assert(data.len > 0);
    const by_directory = switch (k) {
        .epub => epub_format.print(data),
        .device, .pdf => null,
    };
    if (by_directory != null) assert(k == .epub);
    const directory = by_directory orelse return file_print(data);
    return digest.of_numbers(0, &.{ data.len, directory });
}

/// The file in `data` as one number, to tell it from another and from itself changed: its
/// size, and its first and last bytes (`ends_print`).
pub fn file_print(data: []const u8) u64 {
    assert(data.len > 0);
    return digest.of_numbers(0, &.{ data.len, ends_print(data) });
}

/// How much of a file's start and end `ends_print` reads: enough for a header and a
/// trailer, or a font's table directory, without reading all of it at every open.
const ends_bytes = 1024;

/// The file in `data` printed by its first and last `ends_bytes`, where one changed in place
/// almost always changes: formats' headers and trailers, a font's tables' checksums.
pub fn ends_print(data: []const u8) u64 {
    assert(data.len > 0);
    const ends = @min(data.len, ends_bytes);
    assert(ends <= data.len);
    return digest.of_numbers(0, &.{
        std.hash.Wyhash.hash(0, data[0..ends]),
        std.hash.Wyhash.hash(0, data[data.len - ends ..]),
    });
}

/// The picture inside the book in `data`, of kind `k`, that's its cover, read in `alloc`;
/// null for none, as in a PDF, whose cover is its first page drawn (render/cover.zig).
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
/// `width` x `height`, or null. Its pixels are freed only with all of `alloc`, an arena.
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
    const marker = "%PDF-";
    const mimetype_at = std.mem.indexOf(u8, epub, "application/epub+zip").?;
    @memcpy(epub[mimetype_at..][0..marker.len], marker);
    try std.testing.expect(pdf_format.sniff(epub));
    try std.testing.expect(epub_format.sniff(epub));
    try std.testing.expectEqual(@as(?Kind, .epub), kind(epub));
    const starts_as_a_zip_only = epub[0 .. mimetype_at + marker.len];
    try std.testing.expect(pdf_format.sniff(starts_as_a_zip_only));
    try std.testing.expectEqual(@as(?Kind, null), kind(starts_as_a_zip_only));
}

test "a zip known only by its end is an EPUB, and a PDF with one after it still a PDF" {
    const epub = @embedFile("testdata/scenario.epub");
    const after_a_marker = "PK00" ++ epub;
    try std.testing.expectEqual(@as(?Kind, .epub), kind(after_a_marker));
    const after_a_pdf = @embedFile("testdata/pages.pdf") ++ epub;
    try std.testing.expect(epub_format.sniff(after_a_pdf));
    try std.testing.expectEqual(@as(?Kind, .pdf), kind(after_a_pdf));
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

test "a book's print tells it from another its size: an EPUB by its directory, a PDF by its end" {
    const alloc = std.testing.allocator;
    const book_epub = @embedFile("testdata/scenario.epub");
    const k = print(book_epub, .epub);
    try std.testing.expectEqual(k, print(book_epub, .epub));
    const dir = try zip.directory(book_epub);
    const crc_at = dir.start + @offsetOf(std.zip.CentralDirectoryFileHeader, "crc32");
    const edited = try alloc.dupe(u8, book_epub);
    defer alloc.free(edited);
    edited[crc_at] +%= 1;
    try std.testing.expect(print(edited, .epub) != k);
    const pdf = @embedFile("testdata/pages.pdf");
    const trailer = try alloc.dupe(u8, pdf);
    defer alloc.free(trailer);
    trailer[trailer.len - 2] +%= 1;
    try std.testing.expect(print(trailer, .pdf) != print(pdf, .pdf));
}
