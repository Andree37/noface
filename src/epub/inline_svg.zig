//! An SVG written into a chapter's markup (HTML's foreign elements, EPUB 3.3, 6.1.4.2):
//! where it ends, and the chapter's styles, which are its own too.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");
const css = @import("../text/css.zig");
const pictures = @import("pictures.zig");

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

/// The text of a chapter's `<style>` elements, a piece at a time, wherever in its markup
/// they are, as HTML has them, but in its SVGs, each of which keeps its own.
const StyleTexts = struct {
    t: xml.Tokenizer,
    svg: ?InlineSvg = null,
    in_style: bool = false,

    // Assertions: it reads the book's own markup, which may hold anything.
    fn next(texts: *StyleTexts) ?[]const u8 {
        // Bounded: each token moves on through the markup
        while (texts.t.next()) |token| {
            if (texts.svg) |*open| {
                if (open.ends(token)) texts.svg = null;
                continue;
            }
            switch (token) {
                .open => |tag| if (!tag.self_closing and !texts.in_style) {
                    const start = texts.t.token_start;
                    if (std.mem.eql(u8, tag.name, "svg")) texts.svg = .{ .start = start };
                    texts.in_style = std.mem.eql(u8, tag.name, "style") and
                        css.for_screens(tag.attributes);
                },
                .close => |name| if (std.mem.eql(u8, name, "style")) {
                    texts.in_style = false;
                },
                .text => |text| if (texts.in_style and text.len > 0) return text,
            }
        }
        return null;
    }
};

/// The style sheet of the chapter `xhtml`, as its SVGs are styled by it (`StyleTexts`):
/// copied into `alloc`, the book's memory, as the markup goes before a picture is drawn.
/// What's past `pictures.svg_bytes_max` is left out, as an SVG's own would be.
pub fn chapter_styles(alloc: std.mem.Allocator, xhtml: []const u8) ![]const u8 {
    // Its size first, so it's copied once, straight into the book's memory
    var size: u32 = 0;
    var counted: StyleTexts = .{ .t = .{ .data = xhtml } };
    // Bounded: each text is further through the markup, in both loops
    while (counted.next()) |text| {
        if (text.len > pictures.svg_bytes_max - size) break;
        size += @intCast(text.len);
    }
    assert(size <= pictures.svg_bytes_max);
    const styles = try alloc.alloc(u8, size);
    var copied: u32 = 0;
    var texts: StyleTexts = .{ .t = .{ .data = xhtml } };
    while (copied < size) {
        const text = texts.next().?; // As counted
        @memcpy(styles[copied..][0..text.len], text);
        copied += @intCast(text.len);
    }
    assert(copied == size);
    return styles;
}

test "a chapter's SVGs are styled by its sheets for screens alone" {
    const markup = "<html><head><style media='print'>.a{fill:red}</style>" ++
        "<style>.b{fill:blue}</style></head><body><svg><style>.c{}</style></svg>" ++
        "<style media='print, screen'>.d{}</style></body></html>";
    const styles = try chapter_styles(std.testing.allocator, markup);
    defer std.testing.allocator.free(styles);
    try std.testing.expectEqualStrings(".b{fill:blue}.d{}", styles);
}
