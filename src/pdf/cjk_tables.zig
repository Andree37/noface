//! Adobe's tables for the Chinese, Japanese and Korean character collections, carried
//! in the program (cjk/, made by tools/cjk_tables.zig from Adobe's cmap-resources and
//! mapping-resources-pdf, under their BSD licence, cjk/LICENSE.txt): each CMap the
//! standard predefines (9.7.5.2, table 118), read in place by its name, and each
//! collection's CIDs' characters, which text in a font of it without a `ToUnicode` map
//! is read by (9.10.2), and its glyphs drawn by when the font isn't embedded.
const std = @import("std");
const assert = std.debug.assert;
const cjk = @import("cjk.zig");
const cmap = @import("cmap.zig");
const Ordering = cjk.Ordering;

/// Each predefined CMap's table as stored, in `cjk.predefined`'s order, four-byte
/// aligned so its ranges are read in place.
const cmap_tables: [cjk.predefined.len][]align(@alignOf(cmap.CidRange)) const u8 = tables: {
    var tables: [cjk.predefined.len][]align(@alignOf(cmap.CidRange)) const u8 = undefined;
    for (&tables, cjk.predefined) |*bytes, named| {
        bytes.* = aligned("cjk/" ++ named.name ++ ".table");
    }
    break :tables tables;
};

/// Each collection's characters by CID, a little-endian u32 each, in `Ordering`'s order.
const chars_tables: [std.enums.values(Ordering).len][]const u8 = chars: {
    var tables: [std.enums.values(Ordering).len][]const u8 = undefined;
    for (&tables, std.enums.values(Ordering)) |*chars, ordering| {
        chars.* = @embedFile("cjk/" ++ ordering.ucs2_name() ++ ".table");
    }
    break :chars tables;
};

/// The file at `path` beside this one, as the program carries it, four-byte aligned.
fn aligned(comptime path: []const u8) []align(@alignOf(cmap.CidRange)) const u8 {
    const bytes = @embedFile(path);
    const copy: [bytes.len]u8 align(@alignOf(cmap.CidRange)) = bytes.*;
    return &copy;
}

/// The predefined CMap named `name`: its table, read through its base's; null for a
/// name the standard doesn't predefine.
pub fn table(name: []const u8) ?cmap.Table {
    const index = cjk.index_of(name) orelse return null;
    const own = cmap.stored(cmap_tables[index]);
    var found: cmap.Table = .{
        .layers = @splat(&.{}),
        .spaces = own.spaces,
        .writing = own.writing,
        .ordering = cjk.predefined[index].ordering,
    };
    var at = index;
    for (&found.layers) |*layer| {
        layer.* = cmap.stored(cmap_tables[at]).ranges;
        const base = cjk.predefined[at].base orelse break;
        at = cjk.index_of(base).?; // Each base is listed (cjk.zig checks)
    }
    assert(found.layers[0].len == own.ranges.len);
    assert(found.spaces.len > 0);
    return found;
}

/// The character CID `cid` of collection `ordering` stands for; 0 for none.
pub fn char(ordering: Ordering, cid: u32) u21 {
    const chars = chars_tables[@backingInt(ordering)];
    assert(chars.len % @sizeOf(u32) == 0);
    if (cid >= chars.len / @sizeOf(u32)) return 0;
    const value = std.mem.readInt(u32, chars[cid * @sizeOf(u32) ..][0..4], .little);
    assert(value <= std.math.maxInt(u21)); // Unicode's, as the tool wrote them
    return @intCast(value);
}

test "a predefined CMap's codes select Adobe's CIDs, through its base's" {
    // Shift-JIS: ASCII as the half-width Latin from 231, the ideographic space 633
    const sjis = cmap.Cmap.of_table(table("90ms-RKSJ-H").?);
    try std.testing.expectEqual(cmap.Code{ .value = 'A', .len = 1 }, sjis.next("A").?);
    try std.testing.expectEqual(@as(u32, 231 + 'A' - ' '), sjis.cid('A'));
    try std.testing.expectEqual(cmap.Code{ .value = 0x8140, .len = 2 }, sjis.next("\x81\x40").?);
    try std.testing.expectEqual(@as(u32, 633), sjis.cid(0x8140));
    // Set down: the long vowel mark turned, the rest as set across
    const down = cmap.Cmap.of_table(table("90ms-RKSJ-V").?);
    try std.testing.expectEqual(cmap.Writing.vertical, down.writing);
    try std.testing.expect(down.cid(0x815b) != sjis.cid(0x815b));
    try std.testing.expectEqual(sjis.cid(0x889f), down.cid(0x889f));
    // UTF-16 through the UCS-2 table it changes: 一 (U+4E00) is CID 1200 in Japan1
    const unicode = cmap.Cmap.of_table(table("UniJIS-UTF16-H").?);
    try std.testing.expectEqual(@as(u32, 1200), unicode.cid(0x4e00));
    try std.testing.expect(table("Identity-H") == null);
}

test "a collection's CIDs stand for Unicode's characters" {
    try std.testing.expectEqual(@as(u21, ' '), char(.japan1, 1));
    try std.testing.expectEqual(@as(u21, 0x4e00), char(.japan1, 1200)); // 一
    try std.testing.expectEqual(@as(u21, 0x3000), char(.japan1, 633)); // Ideographic space
    try std.testing.expectEqual(@as(u21, 'A'), char(.gb1, 34));
    try std.testing.expectEqual(@as(u21, 0xac00), char(.korea1, 1086)); // 가
    try std.testing.expectEqual(@as(u21, 0), char(.korea1, 1 << 20)); // Past its last
}
