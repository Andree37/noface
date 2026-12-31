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

/// Whether `data` is as an EPUB is: a zip, known from its end, as zip.zig reads one.
pub fn sniff(data: []const u8) bool {
    return zip.is_zip(data);
}

/// What tells the EPUB in `data` from another file of the same size: its central directory,
/// which has each file's CRC-32 and sizes. Null when there's none to read (a damaged zip).
pub fn print(data: []const u8) ?u64 {
    assert(sniff(data));
    const dir = zip.directory(data) catch return null;
    assert(dir.bytes.len <= data.len);
    return std.hash.Wyhash.hash(0, dir.bytes);
}

/// The picture the EPUB in `data` names its cover, made in `alloc` with what's read to find
/// it: null for none, or for a book too damaged to say.
pub fn cover(alloc: std.mem.Allocator, data: []const u8) error{OutOfMemory}!?[]const u8 {
    assert(sniff(data));
    const found = package.cover_of(alloc, data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (found) |picture| assert(picture.len <= zip.size_max);
    return found;
}

pub fn parse(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
) ParseError!book.Book {
    assert(sniff(data));
    assert(scratch.kind == .bump);
    return epub.parse(alloc, scratch, data);
}

test "an EPUB is known by its zip, read from the end, whatever it starts with" {
    const rest_of_end: [18]u8 = @splat(0);
    const end = "PK\x05\x06" ++ rest_of_end;
    const split_archive = "PK\x07\x08rest" ++ end;
    const without_end = "PK\x03\x04rest";
    try std.testing.expect(sniff("PK\x03\x04rest" ++ end));
    try std.testing.expect(sniff(split_archive));
    for ([_][]const u8{ without_end, "CONT", "" }) |other| try std.testing.expect(!sniff(other));
}

test "a book read for its cover without the room says so, not that it has none" {
    const sample = @embedFile("testdata/sample.epub");
    try std.testing.expectError(error.OutOfMemory, cover(std.testing.failing_allocator, sample));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names_none = try cover(arena.allocator(), sample) == null;
    try std.testing.expect(names_none);
}
