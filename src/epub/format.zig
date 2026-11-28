//! EPUB as one of the book formats noface opens (src/formats.zig): known by the zip
//! it is, and read by epub.zig. Conforms to platform/contracts.zig `Format`.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const book = @import("../model/book.zig");
const epub = @import("epub.zig");

/// What reading an EPUB can fail with: epub.zig's own.
pub const ParseError = @typeInfo(parse_returns).error_union.error_set;
const parse_returns = @typeInfo(@TypeOf(epub.parse)).@"fn".return_type.?;

/// A zip's local file header, which every EPUB starts with.
const zip_magic = "PK\x03\x04";

/// Whether `data` starts as an EPUB does: a zip.
pub fn sniff(data: []const u8) bool {
    if (data.len < zip_magic.len) return false;
    return std.mem.eql(u8, data[0..zip_magic.len], zip_magic);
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

test "an EPUB is known by its zip" {
    try std.testing.expect(sniff("PK\x03\x04rest"));
    try std.testing.expect(!sniff("CONT"));
    try std.testing.expect(!sniff(""));
}
