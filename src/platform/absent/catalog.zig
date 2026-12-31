//! The catalog of a device family that lists no books of its own (platform/contracts.zig
//! `Catalog`): neutral, as the library reaches every verb on any family, and lists only the
//! books noface's own walk finds.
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

/// No line names a book: a list left in the data folder, copied from another device, is
/// read, but the family has none of its own.
pub fn parse_row(_: std.mem.Allocator, _: []const u8) error{OutOfMemory}!?catalog.Entry {
    return null;
}

/// No book is ever being downloaded.
pub fn downloaded(book: [:0]const u8) bool {
    _ = book;
    return false;
}
