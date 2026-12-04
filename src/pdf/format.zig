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
const Document = document.Document;

/// What opening a PDF can fail with: the document's own, a password included.
pub const ParseError = document.Error;

/// Whether `data` is a PDF: `%PDF-` in its first kilobyte, as readers allow.
pub fn sniff(data: []const u8) bool {
    return document.sniff(data);
}

/// The PDF's pages as paragraphs, their text read one page at a time through
/// `scratch`, which is let go of after each. A page whose text can't be read is kept,
/// empty: it's still drawn.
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
    assert(sniff(data)); // Asked only of what said it's one
    assert(scratch.kind == .bump);
    const found_end = scratch.end;
    defer assert(scratch.end == found_end);
    var work = memory.Budget{ .name = "pdf page", .region = scratch, .limit = scratch.bytes.len };
    var doc = try Document.open(alloc, data, password);
    doc.work = work.allocator();
    const paragraphs = try alloc.alloc(book.Paragraph, doc.pages.len);
    for (paragraphs, 0..) |*p, i| {
        const at = work.mark();
        defer work.rewind(at);
        p.* = .{ .text = try page_text(alloc, &doc, &work, @intCast(i)), .page_start = true };
    }
    assert(paragraphs.len == doc.pages.len);
    book.number_positions(paragraphs); // For highlights and bookmarks, as any book's
    return .{
        .paragraphs = paragraphs,
        .sections = @intCast(paragraphs.len),
        .missing_refs = 0,
        .fixed_layout = true,
    };
}

/// Page `i`'s text, kept in `alloc`; empty for a page whose content can't be read.
fn page_text(alloc: std.mem.Allocator, doc: *Document, work: *memory.Budget, i: u32) ![]const u8 {
    assert(i < doc.pages.len);
    const chars = text.chars(doc, doc.pages[i]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "", // A damaged page: drawn as far as it goes, its text none
    };
    const joined = try text.page_text(work.allocator(), chars);
    return alloc.dupe(u8, joined);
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
    try std.testing.expect(region.empty());
}
