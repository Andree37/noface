//! EPUB as one of the book formats noface opens (src/formats.zig): known by the zip
//! it is, and read by epub.zig. Conforms to platform/contracts.zig `Format`.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const book = @import("../model/book.zig");
const epub = @import("epub.zig");
const package = @import("package.zig");
const zip = @import("zip.zig");

/// What reading an EPUB can fail with: epub.zig's own.
pub const ParseError = @typeInfo(parse_returns).error_union.error_set;
const parse_returns = @typeInfo(@TypeOf(epub.parse)).@"fn".return_type.?;

/// Whether `data` is as an EPUB is: a zip, known the way zip.zig reads one, from its
/// end, so one starting otherwise than most (a split archive's marker) is still one.
pub fn sniff(data: []const u8) bool {
    return zip.is_zip(data);
}

/// What tells the EPUB in `data` from another file of the same size: its central
/// directory, which lists every file in it with its CRC-32 and sizes, so a few KB
/// print the whole of its content. Null when there's none to read (a damaged zip).
pub fn print(data: []const u8) ?u64 {
    assert(sniff(data)); // Asked only of what said it's one
    const dir = zip.directory(data) catch return null;
    assert(dir.bytes.len <= data.len);
    return std.hash.Wyhash.hash(0, dir.bytes);
}

/// The picture the EPUB in `data` names its cover, made in `alloc` with what's read to
/// find it; null for none, or a book too damaged to say. Out of memory is the caller's
/// to decide on: the book may well have a cover, with room to read it.
pub fn cover(alloc: std.mem.Allocator, data: []const u8) error{OutOfMemory}!?[]const u8 {
    assert(sniff(data)); // Asked only of what said it's one
    const found = package.cover_of(alloc, data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A book that can't be read for its cover has none to show
        else => return null,
    };
    if (found) |picture| assert(picture.len <= zip.size_max); // One file of the book's
    return found;
}

pub fn parse(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
) ParseError!book.Book {
    assert(sniff(data)); // Asked only of what said it's one
    assert(scratch.kind == .bump); // Each chapter's markup read through it, then let go
    return epub.parse(alloc, scratch, data);
}

test "an EPUB is known by its zip, read from the end, whatever it starts with" {
    const rest_of_end: [18]u8 = @splat(0);
    const end = "PK\x05\x06" ++ rest_of_end;
    try std.testing.expect(sniff("PK\x03\x04rest" ++ end));
    try std.testing.expect(sniff("PK\x07\x08rest" ++ end)); // A split archive's marker
    try std.testing.expect(!sniff("PK\x03\x04rest")); // No end: not one zip.zig reads
    try std.testing.expect(!sniff("CONT"));
    try std.testing.expect(!sniff(""));
}

test "a book read for its cover without the room says so, not that it has none" {
    const sample = @embedFile("testdata/sample.epub");
    try std.testing.expectError(error.OutOfMemory, cover(std.testing.failing_allocator, sample));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(null, try cover(arena.allocator(), sample)); // It names none
}
