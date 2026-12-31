//! The book's chapters by page: the page each starts on, as Go To's contents list them, and
//! where the toolbar's chapter skip goes from the page being read.
const std = @import("std");
const assert = std.debug.assert;
const book_model = @import("../../model/book.zig");

/// The page chapter `c` starts on: the one holding its paragraph's start.
pub fn page_of(pages: []const book_model.Pos, c: book_model.Chapter) u32 {
    assert(pages.len > 0);
    const page = book_model.page_containing(pages, c.para, 0);
    assert(page < pages.len);
    return page;
}

/// The book a skip goes through: its pages, the paragraphs they start in, and its contents.
pub const Book = struct {
    pages: []const book_model.Pos,
    paragraphs: []const book_model.Paragraph,
    chapters: []const book_model.Chapter,
};

/// The page the skip goes to from `current`: the first chapter start after it, or the last
/// before it, at any depth of the contents. Without contents, by the book's sections.
pub fn skip(book: Book, current: u32, forward: bool) ?u32 {
    assert(current < book.pages.len);
    assert(book.pages.len <= std.math.maxInt(u32));
    var target: ?u32 = null;
    if (book.chapters.len > 0) {
        for (book.chapters) |c| target = nearer(target, page_of(book.pages, c), current, forward);
    } else {
        if (first_section_from(book, 1) != null) target = nearer(target, 0, current, forward);
        var from: u32 = 1;
        while (first_section_from(book, from)) |page| : (from = page + 1) {
            target = nearer(target, page, current, forward);
        }
    }
    if (target) |t| {
        assert(t < book.pages.len);
        assert(if (forward) t > current else t < current);
    }
    return target;
}

/// The first page from `from` on that starts a section, the one before being in another.
fn first_section_from(book: Book, from: u32) ?u32 {
    assert(from > 0);
    for (from..book.pages.len) |i| {
        const page: u32 = @intCast(i);
        if (section_of(book, page) != section_of(book, page - 1)) return page;
    }
    return null;
}

fn section_of(book: Book, page: u32) u32 {
    assert(page < book.pages.len);
    return book.paragraphs[book.pages[page].para].section;
}

/// The nearer of `target` and a chapter starting on `page` to `current`, of those past it
/// the way the skip goes.
fn nearer(target: ?u32, page: u32, current: u32, forward: bool) ?u32 {
    const past = if (forward) page > current else page < current;
    if (!past) return target;
    const t = target orelse return page;
    return if (forward) @min(t, page) else @max(t, page);
}

test "the skip follows the contents, in a book whose chapters share one file" {
    const paragraphs: [7]book_model.Paragraph = @splat(.{ .text = "a" });
    const pages = [_]book_model.Pos{
        .{ .para = 0 }, .{ .para = 1 }, .{ .para = 2 }, .{ .para = 3 },
        .{ .para = 4 }, .{ .para = 5 }, .{ .para = 6 },
    };
    const out_of_order = [_]book_model.Chapter{
        .{ .title = "Two", .para = 2, .depth = 0 },
        .{ .title = "One", .para = 0, .depth = 0 },
        .{ .title = "Three", .para = 5, .depth = 0 },
        .{ .title = "Three, its first part", .para = 5, .depth = 1 },
    };
    const book: Book = .{ .pages = &pages, .paragraphs = &paragraphs, .chapters = &out_of_order };
    try std.testing.expectEqual(@as(?u32, 2), skip(book, 0, true));
    try std.testing.expectEqual(@as(?u32, 5), skip(book, 3, true));
    try std.testing.expectEqual(@as(?u32, null), skip(book, 5, true));
    try std.testing.expectEqual(@as(?u32, null), skip(book, 6, true));
    try std.testing.expectEqual(@as(?u32, 2), skip(book, 4, false));
    try std.testing.expectEqual(@as(?u32, 0), skip(book, 2, false));
    try std.testing.expectEqual(@as(?u32, null), skip(book, 0, false));
}

test "without contents the skip follows the sections, and a single one has none" {
    const sections = [_]u32{ 1, 1, 2, 2, 2, 3, 3 };
    var paragraphs: [sections.len]book_model.Paragraph = undefined;
    var pages: [sections.len]book_model.Pos = undefined;
    for (sections, &paragraphs, &pages, 0..) |section, *p, *page, i| {
        p.* = .{ .text = "a", .section = section };
        page.* = .{ .para = @intCast(i) };
    }
    const book: Book = .{ .pages = &pages, .paragraphs = &paragraphs, .chapters = &.{} };
    try std.testing.expectEqual(@as(?u32, 2), skip(book, 0, true));
    try std.testing.expectEqual(@as(?u32, 5), skip(book, 3, true));
    try std.testing.expectEqual(@as(?u32, null), skip(book, 6, true));
    try std.testing.expectEqual(@as(?u32, 2), skip(book, 4, false));
    try std.testing.expectEqual(@as(?u32, 0), skip(book, 2, false));
    try std.testing.expectEqual(@as(?u32, null), skip(book, 0, false));
    for (&paragraphs) |*p| p.section = 0;
    for (0..pages.len) |i| {
        try std.testing.expectEqual(@as(?u32, null), skip(book, @intCast(i), true));
        try std.testing.expectEqual(@as(?u32, null), skip(book, @intCast(i), false));
    }
}
