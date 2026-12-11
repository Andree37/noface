//! An inline picture's dictionary (8.9.7): its entries by their full keys or the
//! abbreviations table 93 gives them, and the colour spaces table 94 abbreviates, as the
//! content stream reads it for where its data ends (content.zig) and the drawing for
//! its samples (render/picture.zig, render/color.zig).
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");

/// An inline picture's entry by its full key or its abbreviation (table 93); the null
/// object for neither.
pub fn entry(dict: object.Dict, full: []const u8, short: []const u8) object.Object {
    assert(short.len > 0);
    assert(full.len > short.len);
    return dict.get(full) orelse dict.get(short) orelse .null;
}

/// The full name of a colour space an inline picture names by its abbreviation (table
/// 94), an indexed space's base among them; `name` itself for any other.
pub fn space_name(name: []const u8) []const u8 {
    for (abbreviated_spaces) |pair| {
        if (std.mem.eql(u8, name, pair.short)) return pair.full;
    }
    return name;
}

/// Table 94's abbreviations of colour spaces' names.
const abbreviated_spaces = [_]struct { short: []const u8, full: []const u8 }{
    .{ .short = "G", .full = "DeviceGray" },
    .{ .short = "RGB", .full = "DeviceRGB" },
    .{ .short = "CMYK", .full = "DeviceCMYK" },
    .{ .short = "I", .full = "Indexed" },
};

test "an inline picture's abbreviated keys and colour spaces read as their full ones" {
    const entries = [_]object.Entry{
        .{ .key = "W", .value = .{ .integer = 4 } },
        .{ .key = "Height", .value = .{ .integer = 2 } },
    };
    const dict: object.Dict = .{ .entries = &entries };
    try std.testing.expectEqual(@as(i64, 4), entry(dict, "Width", "W").integer);
    try std.testing.expectEqual(@as(i64, 2), entry(dict, "Height", "H").integer);
    try std.testing.expect(entry(dict, "Filter", "F") == .null);
    try std.testing.expectEqualStrings("DeviceRGB", space_name("RGB"));
    try std.testing.expectEqualStrings("Indexed", space_name("I"));
    try std.testing.expectEqualStrings("CalRGB", space_name("CalRGB")); // Not abbreviated
}
