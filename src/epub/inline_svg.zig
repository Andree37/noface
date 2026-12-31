//! An SVG written into a chapter's markup (HTML's foreign elements, EPUB 3.3, 6.1.4.2):
//! where it ends.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");

/// An SVG written into a chapter's markup, open: where its opening tag starts, and how
/// many `svg` elements are open inside it, itself the first.
pub const InlineSvg = struct {
    start: u32,
    depth: u32 = 1,

    /// Whether `token` closes it.
    pub fn ends(svg: *InlineSvg, token: xml.Token) bool {
        assert(svg.depth > 0);
        const before = svg.depth;
        switch (token) {
            .open => |tag| {
                if (!tag.self_closing and std.mem.eql(u8, tag.name, "svg")) svg.depth += 1;
            },
            .close => |name| if (std.mem.eql(u8, name, "svg")) {
                svg.depth -= 1;
            },
            .text => {},
        }
        assert(svg.depth + 1 >= before); // A token closes one at most
        return svg.depth == 0;
    }
};

test "an SVG ends where it closes, not one inside it" {
    var t: xml.Tokenizer = .{ .data = "<svg><svg/><svg><g></svg></g></svg><p>" };
    _ = t.next();
    var svg: InlineSvg = .{ .start = 0 };
    while (t.next()) |token| {
        if (svg.ends(token)) break;
    }
    try std.testing.expectEqualStrings("p", t.next().?.open.name);
}
