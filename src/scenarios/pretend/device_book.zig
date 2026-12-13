//! The pretend reader's own book for the scenarios: it has no format of its own, so
//! the scenarios' EPUB, named as its own software would name one. None of its own
//! scenarios opens it; it keeps scenarios/family.zig `device_book` for every family.
const std = @import("std");
const test_books = @import("../../testdata/books.zig");

/// The book's bytes: the scenarios' EPUB, the test data's own.
pub fn bytes(alloc: std.mem.Allocator) anyerror![]const u8 {
    _ = alloc;
    return test_books.scenario;
}

/// How its own software, were there any, would name it.
pub const key: []const u8 = "PRETEND0001";
pub const kind: []const u8 = "BOOK";
pub const guid: []const u8 = "noface-tests";
