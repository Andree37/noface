//! Adobe's tables for the Chinese, Japanese and Korean character collections (ISO 32000-1,
//! 9.7.3), carried in the program: cjk/, made by tools/cjk_tables.zig, under
//! cjk/LICENSE.txt. The CMaps the standard predefines (9.7.5.2, table 118), read in place,
//! and the characters each collection's CIDs stand for (9.10.2).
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

/// The predefined CMap named `name`: its table, read through its base's.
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
        at = cjk.index_of(base).?;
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
    assert(value <= std.math.maxInt(u21));
    return @intCast(value);
}

/// CIDs of Adobe-Japan1 the tests look for.
const japan1 = struct {
    const half_width_space = 231;
    const ideographic_space = 633;
    const one = 1200;
};

test "Shift-JIS codes select Adobe's CIDs, ASCII the half-width letters'" {
    const across = cmap.Cmap.of_table(table("90ms-RKSJ-H").?);
    try std.testing.expectEqual(cmap.Code{ .value = 'A', .len = 1 }, across.next("A").?);
    try std.testing.expectEqual(@as(u32, japan1.half_width_space + 'A' - ' '), across.cid('A'));
    const wide: cmap.Code = .{ .value = 0x8140, .len = 2 };
    try std.testing.expectEqual(wide, across.next("\x81\x40").?);
    try std.testing.expectEqual(@as(u32, japan1.ideographic_space), across.cid(0x8140));
}

test "a CMap set down turns the long vowel mark, and reads the rest through its base" {
    const long_vowel_mark = 0x815b;
    const ideograph = 0x889f;
    const across = cmap.Cmap.of_table(table("90ms-RKSJ-H").?);
    const down = cmap.Cmap.of_table(table("90ms-RKSJ-V").?);
    try std.testing.expectEqual(cmap.Writing.vertical, down.writing);
    try std.testing.expect(down.cid(long_vowel_mark) != across.cid(long_vowel_mark));
    try std.testing.expectEqual(across.cid(ideograph), down.cid(ideograph));
}

test "a UTF-16 CMap reads through the UCS-2 one it changes, and identity has no table" {
    const unicode = cmap.Cmap.of_table(table("UniJIS-UTF16-H").?);
    try std.testing.expectEqual(@as(u32, japan1.one), unicode.cid('一'));
    try std.testing.expect(table("Identity-H") == null);
}

test "a collection's CIDs stand for Unicode's characters, one past its last for none" {
    try std.testing.expectEqual(@as(u21, ' '), char(.japan1, 1));
    try std.testing.expectEqual(@as(u21, '一'), char(.japan1, japan1.one));
    try std.testing.expectEqual(@as(u21, '\u{3000}'), char(.japan1, japan1.ideographic_space));
    try std.testing.expectEqual(@as(u21, 'A'), char(.gb1, 34));
    try std.testing.expectEqual(@as(u21, '가'), char(.korea1, 1086));
    try std.testing.expectEqual(@as(u21, 0), char(.korea1, 1 << 20));
}
