//! What an EPUB's markup means by its tags: which end a paragraph, which hold no text of
//! the book's, and how HTML alone has each set, under the book's own styles (styles.zig).
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const xml = @import("../base/xml.zig");
const styles = @import("styles.zig");
const lists = @import("lists.zig");

const Said = styles.Said;
const Style = styles.Style;

/// How headings are set by their tags, h1 to h4; h5 and h6 as h4. Sizes are a step of
/// `book.size_scales` each.
const heading_styles = [_]Said{
    .{
        .bold = .{ .value = true },
        .size = .{ .root = book.size_scales[4] },
        .alignment = .{ .value = .center },
        .space_before = 10,
        .space_after = 6,
    },
    .{
        .bold = .{ .value = true },
        .size = .{ .root = book.size_scales[3] },
        .space_before = 8,
        .space_after = 4,
    },
    .{
        .bold = .{ .value = true },
        .size = .{ .root = book.size_scales[2] },
        .space_before = 6,
        .space_after = 3,
    },
    .{ .bold = .{ .value = true }, .space_before = 4, .space_after = 2 },
};

const heading_levels = 6;
/// Tags that end a paragraph and start the next, besides the headings.
const block_names = [_][]const u8{
    "p",          "div", "li",      "blockquote", "br",    "tr",
    "dt",         "dd",  "section", "article",    "aside", "figure",
    "figcaption", "hr",  "pre",     "table",      "ul",    "ol",
    "body",
};

const bold_names = [_][]const u8{ "b", "strong" };
const italic_names = [_][]const u8{ "i", "em", "cite" };

/// Tags whose text is set above its line, or under it.
pub const raised_names = [_][]const u8{"sup"};
pub const lowered_names = [_][]const u8{"sub"};

/// A formula's other versions of itself (MathML 3, 5.1), for programs: never shown.
const annotation_names = [_][]const u8{ "annotation", "annotation-xml" };
/// Elements that hold nothing, which HTML lets go unclosed: each closes as it opens.
pub const void_names = [_][]const u8{ "br", "hr", "img", "image", "wbr", "input", "col" };
/// Tags whose text isn't the book's.
pub const skipped_names = [_][]const u8{ "style", "script", "head" };
pub const picture_names = [_][]const u8{ "img", "image" };

/// How preformatted text (`<pre>`, code and verse set as written) is laid out: its own
/// lines kept, a size smaller, and ragged, so neither indented nor justified (layout
/// sets only body-size text so), as a browser sets it apart in a fixed-width face.
const preformatted_style: Said = .{
    .size = .{ .root = book.size_scales[book.normal_size - 1] },
    .alignment = .{ .value = .left },
    .space_before = 4,
    .space_after = 4,
};

/// A quotation set apart is in from both margins, as HTML has it (15.3.3: 40 pixels).
const quotation_style: Said = .{
    .margin_left = .{ .root = 2.5 },
    .margin_right = .{ .root = 2.5 },
};

comptime {
    assert(heading_styles.len <= heading_levels);
    for (heading_styles) |said| {
        assert(said.bold.?.value);
        // A heading is never set smaller than the text around it
        if (said.size) |size| assert(size.root > 1);
    }
    // A line break is a block, which `start_block` keeps in its block's look
    assert(eql_any("br", &block_names));
    // A tag styles text or makes a block, never both: closing it does one thing
    for (bold_names ++ italic_names ++ skipped_names) |name| {
        assert(!eql_any(name, &block_names));
    }
    for (bold_names) |name| {
        assert(!eql_any(name, &italic_names));
    }
}

/// How a heading's tag sets it: null for any other tag.
pub fn heading_style(name: []const u8) ?Said {
    if (name.len != 2 or name[0] != 'h') return null;
    if (name[1] < '1' or name[1] > '0' + heading_levels) return null;
    const index = @min(name[1] - '1', heading_styles.len - 1);
    assert(index < heading_styles.len);
    return heading_styles[index];
}

/// How an element's tag alone has it set (HTML, 15.3): in a heading, what sets text apart
/// as a block is the heading's own.
// Assertions: a damaged book's tag may have any name, or none.
pub fn tag_style(name: []const u8, in_heading: bool) Said {
    if (eql_any(name, &bold_names)) return .{ .bold = .{ .value = true } };
    if (eql_any(name, &italic_names)) return .{ .italic = .{ .value = true } };
    if (lists.is_list(name)) return .{ .marks = .{ .value = .tagged } };
    if (std.mem.eql(u8, name, "blockquote")) return quotation_style;
    if (in_heading) return .{};
    if (std.mem.eql(u8, name, "pre")) return preformatted_style;
    return heading_style(name) orelse .{};
}

pub fn is_block(name: []const u8) bool {
    const block = eql_any(name, &block_names) or heading_style(name) != null;
    // Closing a tag ends a paragraph or a style, never both
    if (block) {
        assert(!eql_any(name, &bold_names));
        assert(!eql_any(name, &italic_names));
    }
    return block;
}

/// Whether HTML hides what `tag` holds: by its `hidden` (6.1), or a formula's other
/// version of itself.
pub fn hides(tag: *const xml.Tag) bool {
    if (eql_any(tag.name, &annotation_names)) return true;
    return xml.attribute(tag.attributes, "hidden") != null;
}

pub fn eql_any(name: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |l| {
        if (std.mem.eql(u8, name, l)) return true;
    }
    return false;
}

test "headings h1 to h6 each have a style, and other tags none" {
    const largest = Style.of(&.{}, &heading_style("h1").?);
    try std.testing.expectEqual(@as(u8, 4), largest.look(largest.rem).size);
    try std.testing.expectEqual(heading_style("h4").?, heading_style("h6").?);
    try std.testing.expect(heading_style("h7") == null);
    try std.testing.expect(heading_style("hr") == null);
    try std.testing.expect(is_block("h5"));
    try std.testing.expect(!is_block("b"));
}
