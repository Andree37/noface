//! The elements open round the text being read, and how each is styled.
const std = @import("std");
const assert = std.debug.assert;
const styles = @import("styles.zig");
const tags = @import("tags.zig");

const Said = styles.Said;
const Style = styles.Style;

/// The most elements open inside each other that have styles of their own: one deeper is
/// styled as the last of them.
const open_max = 256;

/// An element open, and its style.
const Element = struct { name: []const u8, block: bool, style: Style };

/// Those open in a chapter's body, outermost first.
pub const Elements = struct {
    open: [open_max]Element = undefined,
    count: u32 = 0,
    past: u32 = 0, // Those open past `open_max`, counted alone
    /// The innermost block's style, its paragraphs'.
    block_style: Style = .{},

    /// The style of the text being read: the innermost element's.
    pub fn style(e: *const Elements) *const Style {
        assert(e.count <= open_max);
        return if (e.count == 0) &e.block_style else &e.open[e.count - 1].style;
    }

    /// Goes into the element `name`, said to be styled as `said`.
    pub fn enter(e: *Elements, name: []const u8, said: *const Said) void {
        if (e.count == open_max) {
            e.past += 1;
            return;
        }
        const body = std.mem.eql(u8, name, "body");
        const block = tags.is_block(name);
        const styled: Style = if (body) .of_body(said) else .of(e.style(), said);
        e.open[e.count] = .{ .name = name, .block = block, .style = styled };
        e.count += 1;
        if (block) e.block_style = styled;
        assert(e.count > 0);
        assert(e.past == 0);
    }

    /// Whether the block being read ends as `name` opens: a paragraph or a list's item
    /// left unclosed, at the next one (HTML, 13.1.2.4).
    pub fn closes_before(e: *const Elements, name: []const u8) bool {
        if (!std.mem.eql(u8, name, "p") and !std.mem.eql(u8, name, "li")) return false;
        assert(tags.is_block(name));
        assert(e.count <= open_max);
        if (e.past > 0) return false;
        var at = e.count;
        while (at > 0) {
            at -= 1;
            if (e.open[at].block) return std.mem.eql(u8, e.open[at].name, name);
        }
        return false;
    }

    /// Comes out of the innermost element open named `name`, and of those left open in
    /// it; a stray closing tag does nothing.
    pub fn leave(e: *Elements, name: []const u8) void {
        if (e.past > 0) {
            e.past -= 1;
            return;
        }
        var at = e.count;
        while (at > 0) {
            at -= 1;
            if (std.mem.eql(u8, e.open[at].name, name)) break;
        } else return;
        e.count = at;
        e.block_style = .{};
        while (at > 0) {
            at -= 1;
            if (!e.open[at].block) continue;
            e.block_style = e.open[at].style;
            break;
        }
        assert(e.count < open_max);
        assert(e.past == 0);
    }
};

test "leaving an element leaves those open in it, and a stray closing tag none" {
    var e: Elements = .{};
    e.enter("body", &.{});
    e.enter("p", &.{ .bold = .{ .value = true } });
    e.enter("i", &.{ .italic = .{ .value = true } });
    try std.testing.expect(e.style().italic);
    try std.testing.expect(!e.block_style.italic);
    try std.testing.expect(e.closes_before("p"));
    e.leave("b");
    try std.testing.expectEqual(@as(u32, 3), e.count);
    e.leave("p");
    try std.testing.expectEqual(@as(u32, 1), e.count);
    try std.testing.expect(!e.block_style.bold);
    // Past the most kept, only counted
    for (0..2 * open_max) |_| e.enter("b", &.{});
    for (0..2 * open_max) |_| e.leave("b");
    try std.testing.expectEqual(@as(u32, 1), e.count);
}
