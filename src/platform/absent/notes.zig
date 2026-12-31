//! The notes of a device family that keeps none of its own (platform/contracts.zig
//! `Notes`): every book's are noface's own file (screens/reader/note_store.zig).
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

/// No book's notes are the device's: each is noface's own. Every book's opening asks.
pub fn name(entry: *const catalog.Entry) ?Book {
    assert(entry.path.len > 0);
    return null;
}

/// Never reached: `name` makes no book to read by.
pub fn read(_: std.mem.Allocator, _: *const Book, _: notes.Kind) notes.ReadError![]const Note {
    @panic("notes not offered");
}

/// Never reached: `name` makes no book to put by.
pub fn put(_: *const Book, _: notes.Kind, _: []const u8, _: notes.Point, _: notes.Point) bool {
    @panic("notes not offered");
}

/// Never reached: `name` makes no book to remove by.
pub fn remove(_: *const Book, _: notes.Kind, _: []const u8) bool {
    @panic("notes not offered");
}
