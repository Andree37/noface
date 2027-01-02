//! The elements open round the text being read, and how each is styled.
const std = @import("std");
const assert = std.debug.assert;
const css = @import("../text/css.zig");
const styles = @import("styles.zig");
const tags = @import("tags.zig");
const gap_mod = @import("gap.zig");

const Said = styles.Said;
const Style = styles.Style;

/// The most elements open inside each other that have styles of their own, one deeper styled
/// as the last of them.
const open_max = 256;

/// An element open, its style, and the space under its text: null for one that leaves none,
/// as it isn't a block or isn't shown.
const Element = struct { block: bool, style: Style, below: ?gap_mod.Edge, path: u64, ends: Ends };

/// What an element's end makes of what comes after it: a new page, or text kept apart.
pub const Ends = struct { page: bool = false, apart: bool = false };

/// Those open in a chapter's body, outermost first.
pub const Elements = struct {
    open: [open_max]Element = undefined,
    /// Each as the sheets' rules see it, its names the chapter's markup.
    as_ruled: [open_max]css.Element = undefined,
    count: u32 = 0,
    /// Those open past `open_max`, counted alone.
    past: u32 = 0,
    /// The innermost block's style, its paragraphs'.
    block_style: Style = .{},
    /// What's between the last paragraph read and the next.
    gap: gap_mod.Gap = .{},
    /// The next paragraph has its block's first line, which alone is indented (CSS 2.1, 16.1).
    first_line: bool = true,

    /// The style of the text being read: the innermost element's.
    pub fn style(e: *const Elements) *const Style {
        assert(e.count <= open_max);
        return if (e.count == 0) &e.block_style else &e.open[e.count - 1].style;
    }

    /// Those open, as the rules see them, the outermost first.
    pub fn ancestors(e: *const Elements) []const css.Element {
        assert(e.count <= open_max);
        return e.as_ruled[0..e.count];
    }

    /// The innermost's path (`styles.Placed`): 0 for none.
    pub fn path(e: *const Elements) u64 {
        assert(e.count <= open_max);
        return if (e.count == 0) 0 else e.open[e.count - 1].path;
    }

    /// Goes into the element `placed`, said to be styled as `said`: a block leaves its space
    /// when it's `shown`.
    pub fn enter(
        e: *Elements,
        placed: *const styles.Placed,
        said: *const Said,
        shown: bool,
    ) void {
        if (e.count == open_max) {
            e.past += 1;
            return;
        }
        const name = placed.element.name;
        const body = std.mem.eql(u8, name, "body");
        const block = tags.is_block(name);
        const spaced = block and shown;
        const styled: Style = if (body) .of_body(said) else .of(e.style(), said);
        e.open[e.count] = .{
            .block = block,
            .style = styled,
            .below = if (spaced) styled.below(said) else null,
            .ends = .{
                .page = spaced and (said.breaks_after orelse false),
                .apart = shown and !block and (said.floats_right orelse false),
            },
            .path = placed.path,
        };
        e.as_ruled[e.count] = placed.element;
        e.count += 1;
        if (block) e.block_style = styled;
        if (spaced) {
            e.gap.open(&styled.above(said));
            e.first_line = true;
        }
        assert(e.count > 0);
        assert(e.past == 0);
    }

    /// Goes past a block that holds nothing, said to be styled as `said`.
    pub fn pass(e: *Elements, said: *const Said) void {
        const styled: Style = .of(e.style(), said);
        e.gap.open(&styled.above(said));
        e.gap.close(&styled.below(said));
        assert(!e.gap.line_filled);
    }

    /// Goes past a rule, said to be styled as `said`.
    pub fn pass_rule(e: *Elements, said: *const Said) void {
        const styled: Style = .of(e.style(), said);
        e.gap.open(&styled.above(said));
        e.gap.add_rule();
        e.gap.close(&styled.below(said));
        assert(e.gap.rule);
    }

    /// The name of what's open that ends as `name` opens, left unclosed: a paragraph or a list's
    /// item at the next one, and a part of a table at the next that can't be in it.
    pub fn left_open_before(e: *const Elements, name: []const u8) ?[]const u8 {
        // HTML, 13.1.2.4
        assert(e.count <= open_max);
        const left_open = tags.left_open_before(name) orelse return null;
        if (e.past > 0) return null;
        var found: ?[]const u8 = null;
        var at = e.count;
        while (at > 0) {
            at -= 1;
            const own = e.as_ruled[at].name;
            if (left_open.has(own)) found = own;
            const ends_search = switch (left_open.within) {
                .block => e.open[at].block,
                .table => std.mem.eql(u8, own, "table"),
            };
            if (ends_search) break;
        }
        return found;
    }

    /// Comes out of the innermost element open named `name`, and of those left open in
    /// it: what their ends make of what's next. A stray closing tag does nothing.
    pub fn leave(e: *Elements, name: []const u8) Ends {
        if (e.past > 0) {
            e.past -= 1;
            return .{};
        }
        var at = e.count;
        while (at > 0) {
            at -= 1;
            if (std.mem.eql(u8, e.as_ruled[at].name, name)) break;
        } else return .{};
        var ends: Ends = .{};
        var left = e.count;
        while (left > at) {
            left -= 1;
            ends.page = ends.page or e.open[left].ends.page;
            ends.apart = ends.apart or e.open[left].ends.apart;
            const below = e.open[left].below orelse continue;
            e.gap.close(&below);
            e.first_line = false;
        }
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
        return ends;
    }
};

fn test_enter(e: *Elements, name: []const u8, said: *const Said) void {
    e.enter(&.{ .element = .of(name, ""), .kind = 1, .path = 1 }, said, true);
}

test "leaving an element leaves those open in it, and a stray closing tag none" {
    var e: Elements = .{};
    test_enter(&e, "body", &.{});
    test_enter(&e, "p", &.{ .bold = .{ .value = true } });
    test_enter(&e, "i", &.{ .italic = .{ .value = true } });
    try std.testing.expect(e.style().italic);
    try std.testing.expect(!e.block_style.italic);
    try std.testing.expectEqualStrings("p", e.left_open_before("p").?);
    _ = e.leave("b");
    try std.testing.expectEqual(@as(u32, 3), e.count);
    _ = e.leave("p");
    try std.testing.expectEqual(@as(u32, 1), e.count);
    try std.testing.expect(!e.block_style.bold);
}

test "a part of a table left open ends at the next that can't be in it, in its own table" {
    var e: Elements = .{};
    for ([_][]const u8{ "body", "table", "thead", "tr", "th", "p" }) |name| {
        test_enter(&e, name, &.{});
    }
    const want = [_]struct { []const u8, ?[]const u8 }{
        .{ "td", "th" }, .{ "tr", "tr" }, .{ "tbody", "thead" }, .{ "p", "p" }, .{ "li", null },
    };
    for (want) |case| {
        const found = e.left_open_before(case[0]);
        try std.testing.expectEqual(case[1] == null, found == null);
        if (case[1]) |name| try std.testing.expectEqualStrings(name, found.?);
    }
    test_enter(&e, "table", &.{});
    try std.testing.expectEqual(@as(?[]const u8, null), e.left_open_before("td"));
}

test "elements open past the most kept are counted alone, and left again" {
    var e: Elements = .{};
    test_enter(&e, "body", &.{});
    for (0..2 * open_max) |_| test_enter(&e, "b", &.{});
    for (0..2 * open_max) |_| _ = e.leave("b");
    try std.testing.expectEqual(@as(u32, 1), e.count);
}
