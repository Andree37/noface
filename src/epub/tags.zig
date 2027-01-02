//! What an EPUB's markup means by its tags: which end a paragraph, which hold no text of
//! the book's, and how HTML alone has each set, under the book's own styles (styles.zig).
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const xml = @import("../base/xml.zig");
const styles = @import("styles.zig");
const gap = @import("gap.zig");
const lists = @import("lists.zig");

const Said = styles.Said;
const Style = styles.Style;

/// How headings are set by their tags, h1 to h4, h5 and h6 as h4: each a step of
/// `book.size_scales` smaller.
const heading_styles = [_]Said{
    .{
        .bold = .{ .value = true },
        .size = .{ .root = book.size_scales[4] },
        .alignment = .{ .value = .center },
        .margin_top = .{ .root = 1.0 * gap.line_ems },
        .margin_bottom = .{ .root = 0.6 * gap.line_ems },
    },
    .{
        .bold = .{ .value = true },
        .size = .{ .root = book.size_scales[3] },
        .margin_top = .{ .root = 0.8 * gap.line_ems },
        .margin_bottom = .{ .root = 0.4 * gap.line_ems },
    },
    .{
        .bold = .{ .value = true },
        .size = .{ .root = book.size_scales[2] },
        .margin_top = .{ .root = 0.6 * gap.line_ems },
        .margin_bottom = .{ .root = 0.3 * gap.line_ems },
    },
    .{
        .bold = .{ .value = true },
        .margin_top = .{ .root = 0.4 * gap.line_ems },
        .margin_bottom = .{ .root = 0.2 * gap.line_ems },
    },
};

const heading_levels = 6;
/// Tags that end a paragraph and start the next, besides the headings.
const block_names = [_][]const u8{
    "p",          "div", "li",      "blockquote", "br",    "tr",
    "dt",         "dd",  "section", "article",    "aside", "figure",
    "figcaption", "hr",  "pre",     "table",      "ul",    "ol",
    "body",
};

const bold_names = [_][]const u8{ "b", "strong", "th" };
const italic_names = [_][]const u8{ "i", "em", "cite" };

const underlined_names = [_][]const u8{ "u", "ins" };
const struck_names = [_][]const u8{ "s", "strike", "del" };

/// Tags whose text is set above its line, or under it.
pub const raised_names = [_][]const u8{"sup"};
pub const lowered_names = [_][]const u8{"sub"};

/// Elements a tag ends that were left open, looked for outwards to the nearest block, or to
/// the table they're in.
const LeftOpen = struct {
    names: []const []const u8,
    within: enum { block, table },

    pub fn has(ended: *const LeftOpen, name: []const u8) bool {
        assert(ended.names.len > 0);
        for (ended.names) |own| {
            if (std.mem.eql(u8, own, name)) return true;
        }
        return false;
    }
};

/// What HTML lets go unclosed before each tag (HTML, 13.1.2.4).
const left_open = std.StaticStringMap(LeftOpen).initComptime(.{
    .{ "p", LeftOpen{ .names = &.{"p"}, .within = .block } },
    .{ "li", LeftOpen{ .names = &.{"li"}, .within = .block } },
    .{ "caption", LeftOpen{ .names = &before_rows_names, .within = .table } },
    .{ "colgroup", LeftOpen{ .names = &before_rows_names, .within = .table } },
    .{ "col", LeftOpen{ .names = &.{"caption"}, .within = .table } },
    .{ "td", LeftOpen{ .names = &cell_names, .within = .table } },
    .{ "th", LeftOpen{ .names = &cell_names, .within = .table } },
    .{ "tr", LeftOpen{ .names = &row_names, .within = .table } },
    .{ "thead", LeftOpen{ .names = &row_group_names, .within = .table } },
    .{ "tbody", LeftOpen{ .names = &row_group_names, .within = .table } },
    .{ "tfoot", LeftOpen{ .names = &row_group_names, .within = .table } },
});
const before_rows_names = [_][]const u8{ "caption", "colgroup" };
const cell_names = before_rows_names ++ [_][]const u8{ "td", "th" };
const row_names = cell_names ++ [_][]const u8{"tr"};
const row_group_names = row_names ++ [_][]const u8{ "thead", "tbody", "tfoot" };

/// What ends as the tag `name` opens: null for a tag that ends nothing.
pub fn left_open_before(name: []const u8) ?LeftOpen {
    return left_open.get(name);
}

/// A formula's other versions of itself (MathML 3, 5.1), for programs: never shown.
const annotation_names = [_][]const u8{ "annotation", "annotation-xml" };
/// Elements that hold nothing, which HTML lets go unclosed: each closes as it opens.
pub const void_names = [_][]const u8{ "br", "hr", "img", "image", "wbr", "input", "col" };
/// Tags whose text isn't the book's.
pub const skipped_names = [_][]const u8{ "style", "script", "head" };
pub const picture_names = [_][]const u8{ "img", "image" };

/// How preformatted text (`<pre>`, code and verse set as written) is laid out: a size smaller
/// and ragged, as body-size text alone is indented and justified.
const preformatted_style: Said = .{
    .size = .{ .root = book.size_scales[book.normal_size - 1] },
    .alignment = .{ .value = .left },
    .margin_top = .{ .root = 0.4 * gap.line_ems },
    .margin_bottom = .{ .root = 0.4 * gap.line_ems },
};

/// A quotation set apart, in from both margins (HTML, 15.3.3).
const quotation_style: Said = .{
    .margin_left = .{ .root = 2.5 },
    .margin_right = .{ .root = 2.5 },
};

comptime {
    assert(heading_styles.len <= heading_levels);
    for (heading_styles) |said| {
        assert(said.bold.?.value);
        const larger_than_text = if (said.size) |size| size.root > 1 else true;
        assert(larger_than_text);
    }
    assert(eql_any("br", &block_names));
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
pub fn tag_style(name: []const u8, in_heading: bool) Said {
    if (eql_any(name, &bold_names)) return .{ .bold = .{ .value = true } };
    if (eql_any(name, &italic_names)) return .{ .italic = .{ .value = true } };
    if (eql_any(name, &underlined_names)) return .{ .lines = .{ .under = true } };
    if (eql_any(name, &struck_names)) return .{ .lines = .{ .through = true } };
    if (lists.is_list(name)) return .{ .marks = .{ .value = .tagged } };
    if (std.mem.eql(u8, name, "blockquote")) return quotation_style;
    if (in_heading) return .{};
    if (std.mem.eql(u8, name, "pre")) return preformatted_style;
    return heading_style(name) orelse .{};
}

pub fn is_block(name: []const u8) bool {
    const block = eql_any(name, &block_names) or heading_style(name) != null;
    if (block) {
        assert(!eql_any(name, &bold_names));
        assert(!eql_any(name, &italic_names));
    }
    return block;
}

/// Whether HTML hides what `tag` holds: by its `hidden` (6.1), or as a formula's annotation.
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
