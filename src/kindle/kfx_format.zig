//! KFX, Amazon's book format, as one of the formats noface opens (src/formats.zig) and
//! as where a book's own cover is found for the lock screen: known by its container's
//! "CONT", and read by kfx.zig. Conforms to platform/contracts.zig `Format` and `Cover`.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const book = @import("../model/book.zig");
const kfx = @import("kfx.zig");

/// What reading a KFX book can fail with: kfx.zig's own.
pub const ParseError = @typeInfo(parse_returns).error_union.error_set;
const parse_returns = @typeInfo(@TypeOf(kfx.parse)).@"fn".return_type.?;

const container_magic = "CONT";

/// Whether `data` starts as a KFX container does.
pub fn sniff(data: []const u8) bool {
    if (data.len < container_magic.len) return false;
    return std.mem.eql(u8, data[0..container_magic.len], container_magic);
}

/// KFX's parts are read into `alloc` alone: no scratch is needed.
pub fn parse(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
) ParseError!book.Book {
    _ = scratch;
    assert(sniff(data)); // Asked only of what said it's one
    assert(data.len >= container_magic.len); // Its magic at least, which sniff read
    // A file of its magic alone is a book's bytes all the same: kfx.zig refuses it
    return kfx.parse(alloc, data);
}

/// The book's own cover picture, inside `data`, if it has one.
pub fn cover(data: []const u8) ?[]const u8 {
    const picture = kfx.cover_image(data) orelse return null;
    // A part of the book's own bytes, never a copy
    assert(@intFromPtr(picture.ptr) >= @intFromPtr(data.ptr));
    assert(@intFromPtr(picture.ptr) + picture.len <= @intFromPtr(data.ptr) + data.len);
    return picture;
}

test "a file of a KFX container's magic alone is refused, not a crash" {
    var region = try memory.Region.reserve("test", .bump, 1 << 16);
    defer region.release();
    try std.testing.expectError(error.NotKfx, parse(std.testing.allocator, &region, "CONT"));
}

test "a KFX book is known by its container" {
    try std.testing.expect(sniff("CONT\x02\x00"));
    try std.testing.expect(!sniff("PK\x03\x04"));
    try std.testing.expect(!sniff("CON"));
}
