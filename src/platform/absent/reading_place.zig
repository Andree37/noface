//! The reading place of a device family that keeps none of its own: conforms to
//! platform/contracts.zig `ReadingPlace`, and is neutral, as every verb is reached from
//! a book's opening, closing and saving (screens/reader/outside_place.zig,
//! screens/reader/session.zig), which run on every device. Nothing is kept outside
//! noface, nothing is offered, and noface's own place is the only one.
const std = @import("std");
const assert = std.debug.assert;
const book_model = @import("../../model/book.zig");
const catalog = @import("../../model/catalog.zig");
const place = @import("../../model/place.zig");

/// No book is named outside noface: none is ever made.
pub const Book = struct {};

/// What a book's opening found: nothing, and no book to keep a place by.
pub const Found = struct { answer: place.Answer, book: ?Book };

/// No place outside noface, so nothing is offered and nothing written.
pub fn look(entry: *const catalog.Entry, paragraphs: []const book_model.Paragraph) Found {
    assert(entry.path.len > 0);
    assert(paragraphs.len > 0);
    return .{ .answer = .none, .book = null };
}

/// No numbering outside noface: no place in it.
pub fn position(paragraphs: []const book_model.Paragraph, at: book_model.Pos) ?u32 {
    assert(at.para < paragraphs.len);
    assert(at.byte <= paragraphs[at.para].text.len);
    return null;
}

/// Never reached, as `look` names no book; kept nothing if it were.
pub fn keep(book: *const Book, short: u32, when_s: u64) bool {
    comptime assert(@sizeOf(Book) == 0); // Holds nothing
    assert(when_s > 0);
    _ = book;
    _ = short;
    return false;
}

/// Nothing is kept, so nothing is sent.
pub fn send() void {}

/// No place outside noface, so there's nothing to start over: done.
pub fn start_over(entry: *const catalog.Entry, when_s: u64) bool {
    assert(entry.path.len > 0);
    assert(when_s > 0);
    return true;
}

/// No numbering outside noface: no end in it.
pub fn end(paragraphs: []const book_model.Paragraph) ?u32 {
    comptime assert(@typeInfo(Found).@"struct".field_names.len == 2); // An answer and a book
    assert(paragraphs.len <= std.math.maxInt(u32));
    return null;
}
