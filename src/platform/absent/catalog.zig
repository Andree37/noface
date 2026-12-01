//! The catalog of a device family that lists no books of its own: conforms to
//! platform/contracts.zig `Catalog`. Every verb is neutral, as the library reaches them
//! on any family: no list to read (`path` null, so no line is ever parsed), nothing to
//! refresh or export, nothing to watch, and no download to find whole. The library
//! lists only the books noface's own walk finds.
const std = @import("std");
const catalog = @import("../../model/catalog.zig");

/// No list of books.
pub const path: ?[:0]const u8 = null;

/// Nothing changes that says the list is out of date.
pub const watched: []const [:0]const u8 = &.{};

/// No list to refresh.
pub fn refresh() void {}

/// No list to write.
pub fn export_now() void {}

/// No line names a book: there's no list to read one from.
// Assertions: none to check, as no list is ever read, so it's never reached.
pub fn parse_row(
    alloc: std.mem.Allocator,
    line: []const u8,
) error{OutOfMemory}!?catalog.Entry {
    _ = alloc;
    _ = line;
    return null;
}

/// No book is ever being downloaded.
pub fn downloaded(book: [:0]const u8) bool {
    _ = book;
    return false;
}
