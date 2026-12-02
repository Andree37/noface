//! The catalog of a device family that lists no books of its own: conforms to
//! platform/contracts.zig `Catalog`. Every verb is neutral, as the library reaches them
//! on any family: nothing to refresh or export, so no list is ever written; nothing to
//! watch; no download to find whole; and a list left in the data folder (copied from
//! another device) is read, each line reaching `parse_row`, which names no book. The
//! library lists only the books noface's own walk finds.
const std = @import("std");
const catalog = @import("../../model/catalog.zig");

/// No books at all, so none in the cloud.
pub const lists_cloud: bool = false;

/// Nothing changes that says the list is out of date.
pub const watched: []const [:0]const u8 = &.{};

/// No list to refresh.
pub fn refresh() void {}

/// No list to write.
pub fn export_now() void {}

/// No line names a book: the family has no list of its own to read one from.
// Assertions: none to check: a line is outside data, and none is read.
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
