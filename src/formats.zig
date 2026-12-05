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

/// A book's own cover, inside `data`, from the first of the device's covers that finds
/// one; null for none.
pub fn cover(data: []const u8) ?[]const u8 {
    inline for (platform.books.covers) |C| {
        if (C.cover(data)) |picture| {
            assert(picture.len > 0);
            assert(picture.len <= data.len);
            return picture;
        }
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

test "a file of no format noface knows is refused as such" {
    var bytes: [16]u8 = @splat(0);
    var region = try memory.Region.reserve("test", .bump, 1 << 20);
    defer region.release();
    const refused = parse(std.testing.allocator, &region, &bytes, "");
    try std.testing.expectError(error.UnknownFormat, refused);
    try std.testing.expect(cover(&bytes) == null);
    try std.testing.expect(!device_picture(&bytes));
}
