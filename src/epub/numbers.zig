//! Numbers in an EPUB's attributes, read as HTML has them.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");

/// The whole number `tag`'s attribute `name` starts with, whatever comes after it, the nearest
/// there is to one too large: null for none.
pub fn integer_in(tag: *const xml.Tag, name: []const u8) ?i32 {
    // HTML, 2.3.4.1
    const written = xml.attribute(tag.attributes, name) orelse return null;
    assert(written.len <= tag.attributes.len);
    const text = std.mem.trimStart(u8, written, xml.whitespace);
    const signed = text.len > 0 and (text[0] == '-' or text[0] == '+');
    const digits = text[@intFromBool(signed)..];
    const count = std.mem.findNone(u8, digits, "0123456789") orelse digits.len;
    if (count == 0) return null;
    var size: i32 = 0;
    for (digits[0..count]) |digit| size = size *| 10 +| (digit - '0');
    assert(size >= 0);
    return if (text[0] == '-') -size else size;
}

test "a number is its digits up to what isn't one, the nearest there is when too large" {
    const cases = [_]struct { []const u8, ?i32 }{
        .{ "2", 2 },
        .{ " \n7 ", 7 },
        .{ "2abc", 2 },
        .{ "1_0", 1 },
        .{ "-3.5", -3 },
        .{ "+4", 4 },
        .{ "", null },
        .{ "x2", null },
        .{ "- 1", null },
        .{ "\u{0663}", null },
        .{ "007", 7 },
        .{ "0", 0 },
        .{ "99999999999999999999", std.math.maxInt(i32) },
    };
    for (cases) |case| {
        var written: [64]u8 = undefined;
        const attributes = try std.fmt.bufPrint(&written, " n='{s}'", .{case[0]});
        const tag: xml.Tag = .{ .name = "td", .attributes = attributes, .self_closing = false };
        try std.testing.expectEqual(case[1], integer_in(&tag, "n"));
    }
}
