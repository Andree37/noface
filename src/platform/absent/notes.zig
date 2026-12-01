//! The notes of a device family that keeps none of its own: conforms to
//! platform/contracts.zig `Notes`. `name` names no book, so every book's notes are
//! noface's own file (screens/reader/note_store.zig) and `send` does nothing: both are
//! reached from every book's opening and every note saved, so both are neutral. `read`,
//! `put` and `remove` take a `Book`, which is never made: they panic, never reached.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("../../model/catalog.zig");
const notes = @import("../../model/notes.zig");
const Note = @import("../../model/highlights.zig").Note;

/// Each kind's ids in noface's own file.
pub const highlight_prefix: []const u8 = "highlight-";
pub const bookmark_prefix: []const u8 = "bookmark-";

/// No book is named outside noface: none is ever made.
pub const Book = struct {};

/// No book's notes are the device's: each is noface's own.
pub fn name(entry: *const catalog.Entry) ?Book {
    assert(entry.path.len > 0);
    return null;
}

/// Never reached: `name` makes no book to read by.
// Assertions: none to check, as it's never reached; it panics if it were.
pub fn read(
    alloc: std.mem.Allocator,
    book: *const Book,
    kind: notes.Kind,
) notes.ReadError![]const Note {
    _ = alloc;
    _ = book;
    _ = kind;
    @panic("notes not offered");
}

/// Never reached: `name` makes no book to put by.
// Assertions: none to check, as it's never reached; it panics if it were.
pub fn put(
    book: *const Book,
    kind: notes.Kind,
    id: []const u8,
    start: notes.Point,
    end: notes.Point,
) bool {
    _ = book;
    _ = kind;
    _ = id;
    _ = start;
    _ = end;
    @panic("notes not offered");
}

/// Never reached: `name` makes no book to remove by.
pub fn remove(book: *const Book, kind: notes.Kind, id: []const u8) bool {
    _ = book;
    _ = kind;
    _ = id;
    @panic("notes not offered");
}

/// Nothing is the device's, so nothing is sent.
pub fn send() void {
    comptime assert(@sizeOf(Book) == 0); // Holds nothing
}
