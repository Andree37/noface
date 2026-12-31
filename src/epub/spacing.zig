//! White space in an EPUB's markup, laid out as HTML does, and an element's text with it.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");
const tags = @import("tags.zig");

/// ASCII white space, as Infra names it: what's stripped and collapsed in metadata (EPUB 3.3
/// Reading Systems, 5.3), and what markup's text is laid out with.
pub const whitespace = " \t\n\r\x0c";

/// Collapses each run of ASCII white space in `text[from..]` to one space, in place, one at
/// the start or after a space to none. The length now kept.
pub fn collapse(text: []u8, from: u32) u32 {
    assert(from <= text.len);
    var kept = from;
    for (text[from..]) |c| {
        if (std.mem.indexOfScalar(u8, whitespace, c) != null) {
            if (kept == 0 or text[kept - 1] == ' ') continue;
            text[kept] = ' ';
        } else {
            text[kept] = c;
        }
        kept += 1;
    }
    assert(kept <= text.len);
    return kept;
}

/// The text inside `tag`, just read from `t`, up to where it closes: a title, an author or a
/// contents entry's label, decoded, stripped and collapsed (EPUB 3.3 Reading Systems, 5.3).
pub fn text_of(alloc: std.mem.Allocator, t: *xml.Tokenizer, tag: *const xml.Tag) ![]const u8 {
    if (tag.self_closing) return "";
    const closing = tag.name;
    assert(closing.len > 0);
    var out: std.ArrayList(u8) = .empty;
    while (t.next()) |tok| switch (tok) {
        .text => |s| try xml.decode(&out, alloc, s),
        .close => |name| if (std.mem.eql(u8, name, closing)) break,
        .open => |o| if (tags.eql_any(o.name, &tags.picture_names)) {
            try xml.decode(&out, alloc, alternative_text(&o));
        },
    };
    const kept = collapse(out.items, 0);
    const text = std.mem.trimEnd(u8, out.items[0..kept], " ");
    assert(std.mem.indexOf(u8, text, "  ") == null);
    return text;
}

/// What stands for a picture in a label: its `alt`, else its `title` (EPUB 3.3 Reading
/// Systems, 7).
fn alternative_text(picture: *const xml.Tag) []const u8 {
    return xml.attribute(picture.attributes, "alt") orelse
        xml.attribute(picture.attributes, "title") orelse "";
}

test "metadata and labels are stripped and collapsed, a picture standing as its alt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "<dc:creator> \t\t Dave \n  Cramer \r\n </dc:creator>", "Dave Cramer" },
        .{ "<a href=\"x\">\n <img src=\"a.jpg\" alt=\"Q &amp; A\" title=\"T\"/>\n</a>", "Q & A" },
        .{ "<a href=\"x\">Abbey: <img src=\"a.jpg\" title=\"Image\"/></a>", "Abbey: Image" },
        .{ "<a href=\"x\"><img src=\"a.jpg\"/></a>", "" },
        .{ "<dc:creator/>The book", "" },
    };
    for (cases) |case| {
        var t = xml.Tokenizer{ .data = case[0] };
        const open = t.next().?.open;
        try std.testing.expectEqualStrings(case[1], try text_of(arena.allocator(), &t, &open));
    }
}
