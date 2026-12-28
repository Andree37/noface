//! The declarations in an element's `style` attribute (CSS Style Attributes, 3): the few
//! that say what a chapter's text is, not how it looks. A book's stylesheets aren't read.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");

/// The value `style` gives `property`, the last where it gives several, without any
/// "!important"; null when it gives none.
pub fn value(style: []const u8, property: []const u8) ?[]const u8 {
    assert(property.len > 0);
    var found: ?[]const u8 = null;
    var declarations = std.mem.splitScalar(u8, style, ';');
    while (declarations.next()) |declaration| {
        const colon = std.mem.indexOfScalar(u8, declaration, ':') orelse continue;
        const name = std.mem.trim(u8, declaration[0..colon], xml.whitespace);
        if (!std.ascii.eqlIgnoreCase(name, property)) continue;
        const rest = declaration[colon + 1 ..];
        const end = std.mem.indexOfScalar(u8, rest, '!') orelse rest.len;
        found = std.mem.trim(u8, rest[0..end], xml.whitespace);
    }
    if (found) |f| assert(f.len <= style.len);
    return found;
}

test "a style attribute's last value for a property is its value, spaces and case aside" {
    try std.testing.expectEqualStrings("none", value("color: red; DISPLAY : none", "display").?);
    try std.testing.expectEqualStrings("none", value("display:none !important;", "display").?);
    try std.testing.expectEqualStrings("block", value("display:none;display:block", "display").?);
    try std.testing.expectEqual(@as(?[]const u8, null), value("display", "display"));
    try std.testing.expectEqual(@as(?[]const u8, null), value("", "display"));
    try std.testing.expectEqualStrings("", value("display:", "display").?);
}
