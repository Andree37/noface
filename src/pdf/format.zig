//! PDF as one of the book formats noface opens (src/formats.zig): known by `%PDF-` near
//! its start, read into a book of one paragraph a page, each page's text, so places,
//! search, words and time left work on it as on any book. Its pages are laid out by the
//! file itself (`Book.fixed_layout`): the reader draws them with the page renderer
//! (src/render/), never through its own layout. Conforms to platform/contracts.zig
//! `Format`.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const book = @import("../model/book.zig");
const document = @import("document.zig");
const text = @import("text.zig");
const text_ink = @import("text_ink.zig");
const page_ink = @import("../model/page_ink.zig");
const Document = document.Document;

/// What opening a PDF can fail with: the document's own, a password included.
pub const ParseError = document.OpenError;

/// Whether `data` is a PDF: `%PDF-` in its first kilobyte, as readers allow.
pub fn sniff(data: []const u8) bool {
    return document.sniff(data);
}

/// The PDF's pages as paragraphs, their text read one page at a time through
/// `scratch`, which is let go of after each, and where each page's text lays out its
/// ink, for the reader's crop. A page whose text can't be read is kept, empty: it's
/// still drawn.
pub fn parse(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
) ParseError!book.Book {
    return parse_locked(alloc, scratch, data, "");
}

/// `parse` for a PDF locked with a password: `NeedsPassword` when `password` opens
/// neither of its locks.
pub fn parse_locked(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
    password: []const u8,
) ParseError!book.Book {
    const opened = try parse_open(alloc, scratch, data, password);
    assert(opened.book.fixed_layout);
    return opened.book;
}

/// A PDF read as a book, and the document it was read through, kept open in the same
/// memory for whoever draws its pages next, so it isn't opened twice.
pub const Opened = struct { book: book.Book, doc: Document };

/// `parse_locked`, the document read kept: its objects read for the text stay in its
/// cache, in `alloc`, each page's own reading in the scratch, let go of.
pub fn parse_open(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
    password: []const u8,
) ParseError!Opened {
    assert(sniff(data)); // Asked only of what said it's one
    return parse_document(alloc, scratch, try Document.open(alloc, data, password));
}

/// `parse_open` of a document opened already, in `alloc`: for a reader that opened it
/// to draw pages saved before, then found them not of this file, so it isn't opened
/// twice.
pub fn parse_document(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    opened: Document,
) ParseError!Opened {
    assert(scratch.kind == .bump);
    assert(opened.pages.len > 0);
    const found_end = scratch.end;
    defer assert(scratch.end == found_end);
    var work = memory.Budget{ .name = "pdf page", .region = scratch, .limit = scratch.bytes.len };
    var doc = opened;
    const paragraphs = try alloc.alloc(book.Paragraph, doc.pages.len);
    const ink = try alloc.alloc(?page_ink.Shape, doc.pages.len);
    for (paragraphs, ink, 0..) |*p, *shape, i| {
        const at = work.mark();
        defer work.rewind(at);
        const read = try read_page(alloc, &doc, &work, @intCast(i));
        p.* = .{ .text = read.text };
        shape.* = read.ink;
    }
    assert(paragraphs.len == doc.pages.len);
    return .{ .book = book.fixed(paragraphs, ink), .doc = doc };
}

/// A page's text, kept in `alloc`, and where it lays out ink: empty and none for a
/// page whose content can't be read.
const Read = struct { text: []const u8, ink: ?page_ink.Shape };

/// Page `i` read, its text and ink found in `work`.
fn read_page(alloc: std.mem.Allocator, doc: *Document, work: *memory.Budget, i: u32) !Read {
    assert(i < doc.pages.len);
    const page = doc.pages[i];
    const chars = text.chars(doc, work.allocator(), page) catch |err| {
        try document.pass_over(err);
        return .{ .text = "", .ink = null }; // A damaged page: drawn as far as it goes
    };
    const joined = try text.page_text(work.allocator(), chars);
    const ink = try text_ink.shape(work.allocator(), page, chars);
    assert(joined.len == 0 or chars.len > 0);
    return .{ .text = try alloc.dupe(u8, joined), .ink = ink };
}

test "a PDF is a book of a paragraph a page, each page's text" {
    var region = try memory.Region.reserve("pdf test", .bump, 4 << 20);
    defer region.release();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const b = try parse(arena.allocator(), &region, @embedFile("testdata/plain.pdf"));
    try std.testing.expect(b.fixed_layout);
    try std.testing.expectEqual(@as(usize, 1), b.paragraphs.len);
    try std.testing.expect(b.paragraphs[0].page_start);
    try std.testing.expectEqual(@as(?u32, 1), b.paragraphs[0].position);
    try std.testing.expect(std.mem.indexOf(u8, b.paragraphs[0].text, "noface") != null);
    // Its text's ink found, for the reader's crop
    try std.testing.expectEqual(@as(usize, 1), b.page_ink.len);
    try std.testing.expect(b.page_ink[0] != null);
    try std.testing.expect(region.empty());
}
