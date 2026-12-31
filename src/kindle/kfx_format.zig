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
/// What Amazon's protected books (most bought from it) start with: KFX all the same, which
/// noface leaves to the Kindle's own reader.
const protected_magic = "\xeaDRMION\xee";

/// Whether `data` starts as a KFX book does, protected or not.
pub fn sniff(data: []const u8) bool {
    return std.mem.startsWith(u8, data, container_magic) or
        std.mem.startsWith(u8, data, protected_magic);
}

/// KFX's parts are read into `alloc` alone: no scratch is needed.
pub fn parse(alloc: std.mem.Allocator, _: *memory.Region, data: []const u8) ParseError!book.Book {
    assert(sniff(data));
    assert(data.len >= container_magic.len);
    if (std.mem.startsWith(u8, data, protected_magic)) return error.Encrypted;
    return kfx.parse(alloc, data);
}

/// The book's own cover picture, inside `data`, if it has one.
pub fn cover(data: []const u8) ?[]const u8 {
    const picture = kfx.cover_image(data) orelse return null;
    const starts_inside = @intFromPtr(picture.ptr) >= @intFromPtr(data.ptr);
    const picture_end = @intFromPtr(picture.ptr) + picture.len;
    const ends_inside = picture_end <= @intFromPtr(data.ptr) + data.len;
    assert(starts_inside);
    assert(ends_inside);
    return picture;
}

test "a file of a KFX container's magic alone is refused, not a crash" {
    var region = try memory.Region.reserve("test", .bump, 1 << 16);
    defer region.release();
    try std.testing.expectError(error.NotKfx, parse(std.testing.allocator, &region, "CONT"));
}

test "a protected KFX book is known, and refused as encrypted" {
    var region = try memory.Region.reserve("test", .bump, 1 << 16);
    defer region.release();
    const protected = protected_magic ++ "rest";
    try std.testing.expect(sniff(protected));
    try std.testing.expectError(error.Encrypted, parse(std.testing.allocator, &region, protected));
}

test "a KFX book is known by its container" {
    try std.testing.expect(sniff("CONT\x02\x00"));
    try std.testing.expect(!sniff("PK\x03\x04"));
    try std.testing.expect(!sniff("CON"));
}
