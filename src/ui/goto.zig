//! The Go To sheet under the toolbar: the book's contents, or its bookmarks and
//! highlights, a page of rows at a time.
const std = @import("std");
const assert = std.debug.assert;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const line_of = @import("../text/line.zig").of;
const Page = @import("../gfx/page.zig").Page;
const book_model = @import("../model/book.zig");
const draw = @import("draw.zig");
const icons = @import("icons.zig");
const style = @import("style.zig");
const toolbar = @import("toolbar.zig");
const Fonts = @import("fonts.zig").Fonts;
const Font = @import("../gfx/font.zig").Font;

pub const top = toolbar.top_height; // Under the toolbar, which stays visible above
/// The tabs' band over the list, or the query field's in search, its labels centred in
/// it; and the line under the open one, under their baseline.
const header_band = style.space.band + style.space.small;
/// Under a baseline, the line under the open tab's label, and a search's match.
const underline_drop = style.space.small;
pub const list_top = top + header_band;
/// The rule over the list, this far over its first row.
const list_rule_rise = style.space.small;
/// The list of rows of one line each, a fingertip tall: Go To's, and every list page's
/// but a catalog's.
pub const lines = List.of(style.fingertip);
const row_height = lines.row_height;
/// "No bookmarks or highlights yet.", down from the list's top.
const empty_drop = 2 * style.space.band;
/// A bookmark's or highlight's sign: its middle in from where the row's text would start.
const mark_middle_inset = style.space.snug;
/// The bar left of the row being read: in from the margin's edge, its size, and its top
/// down from the row's, centring it on the row.
const reading_bar_outset = style.space.medium;
const reading_bar_width = style.space.tiny;
const reading_bar_height = style.space.wide;
const reading_bar_drop = (row_height - reading_bar_height) / 2;
const indent = style.space.wide; // Per level of nesting
const depth_shown_max = 4; // Deeper rows are indented no further
const mark_width = style.space.wide; // Room for a bookmark or highlight sign before the text
const page_label_width = style.space.tall;
const pager = draw.bottom_pager;

comptime {
    assert(pager.bottom <= style.screen_height);
    // The deepest row, marked, still leaves room for its text before the page number
    const text_left = style.margin + depth_shown_max * indent + mark_width;
    assert(text_left + page_label_width < style.screen_width - style.margin);
}

pub const Tab = enum { contents, notes };
const tab_count: comptime_int = @typeInfo(Tab).@"enum".field_names.len;
const tab_width = style.screen_width / tab_count;
const empty_contents = "This book has no contents list.";
const empty_notes = "No bookmarks or highlights yet.";

pub const Mark = enum { none, bookmark, highlight };

/// One row: a chapter, a bookmark or a highlight.
/// `note`, when given, shows on the right instead of the page number ("" for nothing).
pub const Row = struct {
    label: []const u8,
    page: u32,
    depth: u8 = 0,
    mark: Mark = .none,
    note: ?[]const u8 = null,
    /// The bytes of the label a search found, underlined as a highlight is.
    found: ?Found = null,
};

/// Where in a row's label a search's match is: from `start`, `len` bytes.
pub const Found = struct { start: u32, len: u32 };

/// The chapter being read: the last one starting at or before `para`.
pub fn current(chapters: []const book_model.Chapter, para: u32) ?u32 {
    assert(chapters.len <= std.math.maxInt(u32));
    var found: ?u32 = null;
    var best: u32 = 0;
    for (chapters, 0..) |c, i| {
        if (c.para <= para and (found == null or c.para >= best)) {
            found = @intCast(i);
            best = c.para;
        }
    }
    if (found) |i| {
        assert(i < chapters.len);
        assert(chapters[i].para <= para);
    }
    return found;
}

pub const Hit = union(enum) { none, close, tab: Tab, row: u32, prev, next };

/// A list under the header, over the pager, its rows each `row_height` tall: as many
/// to a page as fit between the two (`rows`), and where they're tapped (`hit`,
/// `place`). Its pages are turned by `Pages`.
pub const List = struct {
    row_height: u32,
    rows: u32,

    /// The list of rows `height` tall.
    pub fn of(comptime height: u32) List {
        const list: List = .{ .row_height = height, .rows = (pager.top - list_top) / height };
        comptime assert(list.row_height >= style.fingertip); // A fingertip's taps a row
        comptime assert(list.rows > 0);
        comptime assert(list_top + list.rows * list.row_height <= pager.top); // Over it
        return list;
    }

    pub fn page_count(l: List, count: u32) u32 {
        const result: u32 = @max(1, div_ceil(u32, count, l.rows));
        assert(result >= 1);
        assert(result * l.rows >= count);
        return result;
    }

    /// The rows of `list`, held whole, on page `list_page`: what `render_list` draws.
    pub fn on_page(l: List, list: []const Row, list_page: u32) []const Row {
        const count: u32 = @intCast(list.len);
        assert(list_page < l.page_count(count));
        const first = @min(list_page * l.rows, count);
        const end = @min(first + l.rows, count);
        const shown = list[first..end];
        assert(shown.len <= l.rows);
        return shown;
    }

    /// The list page holding a row, so the sheet opens where the reader is.
    pub fn list_page_of(l: List, row: u32) u32 {
        const list_page = row / l.rows;
        assert(list_page * l.rows <= row);
        assert(row < (list_page + 1) * l.rows);
        return list_page;
    }

    /// The middle of a control's taps: a tab's, a row's of the list's page, the pager's
    /// arrows', and closing's, on the toolbar above.
    pub fn place(l: List, h: Hit) style.Point {
        const point: style.Point = switch (h) {
            .close => .{ .x = style.screen_width / 2, .y = top / 2 },
            .tab => |t| .{
                // Each tab centred in its share of the width
                .x = tab_width * @as(i32, @intCast(@backingInt(t))) + tab_width / 2,
                .y = (top + list_top) / 2,
            },
            .row => |r| .{
                .x = style.screen_width / 2,
                .y = @intCast(list_top + r % l.rows * l.row_height + l.row_height / 2),
            },
            .prev => pager.place(.prev),
            .next => pager.place(.next),
            .none => unreachable, // Not a control
        };
        assert(point.y < style.screen_height);
        return point;
    }

    pub fn hit(l: List, x: i32, y: i32, list_page: u32, count: u32) Hit {
        if (y < top) return .close;
        if (y < list_top) {
            const at = std.math.clamp(@divTrunc(x, tab_width), 0, tab_count - 1);
            return .{ .tab = @fromBackingInt(@intCast(at)) };
        }
        if (pager.hit(x, y)) |h| return if (h == .prev) .prev else .next;
        assert(y >= list_top);
        const row: u32 = @intCast(@divTrunc(y - list_top, @as(i32, @intCast(l.row_height))));
        if (row >= l.rows) return .none;
        const index = list_page * l.rows + row;
        assert(index / l.rows == list_page);
        return if (index < count) .{ .row = index } else .none;
    }
};

/// A list of `list`'s rows shown a page at a time: which page is up, and what a tap on
/// it means. Turning the page happens here, so a screen with a list only says what a
/// tapped row does.
pub fn Pages(comptime list: List) type {
    return struct {
        page: u32 = 0,

        const P = @This();

        pub const Tap = union(enum) {
            none, // Nothing: an empty row, or the page already first or last
            close, // Above the list
            tab: Tab,
            row: u32, // The index of the row tapped, in the whole list
            turned, // The page turned: draw it again
        };

        pub fn tap(p: *P, x: i32, y: i32, count: u32) Tap {
            assert(p.page < list.page_count(count));
            const result: Tap = switch (list.hit(x, y, p.page, count)) {
                .prev => if (p.turn(-1, count)) .turned else .none,
                .next => if (p.turn(1, count)) .turned else .none,
                .none => .none,
                .close => .close,
                .tab => |t| .{ .tab = t },
                .row => |i| row: {
                    assert(i < count);
                    break :row .{ .row = i };
                },
            };
            assert(p.page < list.page_count(count)); // Turned or not, still a page of it
            return result;
        }

        fn turn(p: *P, by: i2, count: u32) bool {
            assert(by == -1 or by == 1);
            const last = list.page_count(count) - 1;
            const to = if (by < 0) p.page -| 1 else @min(p.page + 1, last);
            if (to == p.page) return false;
            p.page = to;
            assert(p.page <= last);
            return true;
        }
    };
}

test "a two-line row's place is a tap on it, its button's on its button, the label not" {
    const count = 2 * two_lines.rows;
    for ([_]u32{ 0, two_lines.rows - 1 }) |row| {
        const p = two_lines.place(.{ .row = row });
        try std.testing.expectEqual(Hit{ .row = row }, two_lines.hit(p.x, p.y, 0, count));
        try std.testing.expect(!row_button.hit(style.margin));
        const b = row_button.place(row);
        try std.testing.expectEqual(Hit{ .row = row }, two_lines.hit(b.x, b.y, 0, count));
    }
    try std.testing.expect(two_lines.rows < lines.rows); // Taller rows, fewer a page
}

test "every control's place is a tap on it" {
    const count = 2 * lines.rows; // Two pages of rows
    const last: Hit = .{ .row = lines.rows - 1 };
    const controls = [_]Hit{
        .close, .{ .tab = .contents }, .{ .tab = .notes }, .{ .row = 0 }, last, .prev, .next,
    };
    for (controls) |h| {
        const p = lines.place(h);
        try std.testing.expectEqual(h, lines.hit(p.x, p.y, 0, count));
    }
}

fn draw_mark(page: Page, mark: Mark, x: f32, y: u32) void {
    assert(mark != .none);
    assert(y >= list_top);
    const cy: f32 = @floatFromInt(y + row_height / 2);
    switch (mark) {
        .none => unreachable, // Asserted above: only marked rows draw one
        .bookmark => icons.bookmark_filled(page, x + mark_middle_inset, cy),
        .highlight => icons.highlighter(page, x + mark_middle_inset, cy),
    }
}

/// Draws one page of rows. `reading` marks the row the reader is in.
pub fn render(
    fonts: Fonts,
    page: Page,
    tab: Tab,
    list: []const Row,
    reading: ?u32,
    list_page: u32,
) !void {
    // The chapter being read is one of the contents
    if (reading) |r| assert(r < list.len);
    assert(tab == .contents or reading == null);
    page.fill_rect(0, top, page.width, page.height - top, style.white);
    page.fill_rect(0, top, page.width, style.fine_line, style.rule);
    const half: f32 = @floatFromInt(page.width / 2);
    const baseline = fonts.small.centred_baseline(top, header_band);
    const underline_y: u32 = @intCast(baseline + underline_drop);
    // The line under the open tab stays over the rule over the list
    assert(underline_y + style.underline < list_top - list_rule_rise);
    const contents = tab == .contents;
    const left_centre = half / 2;
    const right_centre = half + half / 2;
    try draw.choice(fonts, page, left_centre, .center, baseline, "Contents", contents, underline_y);
    try draw.choice(fonts, page, right_centre, .center, baseline, "Notes", !contents, underline_y);
    const empty = if (contents) empty_contents else empty_notes;
    const count: u32 = @intCast(list.len);
    try render_list(fonts, page, lines.on_page(list, list_page), count, reading, list_page, empty);
}

/// The rows of page `list_page` of a list of `count`, `shown`, under the header, with
/// the pager below: a list streamed from disk hands only the page it read. `empty`
/// shows when there are none, and `reading`, an index in the whole list, marks the row
/// the reader is in.
pub fn render_list(
    fonts: Fonts,
    page: Page,
    shown: []const Row,
    count: u32,
    reading: ?u32,
    list_page: u32,
    empty: []const u8,
) !void {
    if (!try ground(fonts, page, lines, shown.len, count, list_page, empty)) return;
    const first = list_page * lines.rows;
    const right: f32 = @floatFromInt(page.width - style.margin);
    for (shown, first..) |r, i| {
        const y: u32 = list_top + @as(u32, @intCast(i - first)) * row_height;
        // The label and its page number on one line, centred in the row
        const baseline = fonts.small.centred_baseline(@intCast(y), row_height);
        const here = if (reading) |reading_index| reading_index == i else false;
        const depth: u32 = @min(r.depth, depth_shown_max);
        var left: f32 = @floatFromInt(style.margin + depth * indent);
        if (r.mark != .none) {
            draw_mark(page, r.mark, left, y);
            left += mark_width;
        }
        const font = if (here) fonts.title else fonts.small;
        const avail = right - page_label_width - left;
        try draw.clipped(font, page, left, baseline, r.label, avail);
        if (r.found) |found| try underlined(font, page, left, baseline, r.label, found, avail);
        if (here) {
            const bar_left = style.margin - reading_bar_outset;
            const bar_top = y + reading_bar_drop;
            const bar_w = reading_bar_width;
            page.fill_rect(bar_left, bar_top, bar_w, reading_bar_height, style.black);
        }
        var label: [std.fmt.count("{d}", .{std.math.maxInt(u32)})]u8 = undefined;
        const number = r.note orelse line_of(&label, "{d}", .{r.page + 1});
        try fonts.caption.draw(page, right - try fonts.caption.measure(number), baseline, number);
    }
    try pager.render(fonts, page, list_page, lines.page_count(count));
}

/// The part `found` of `label`, drawn from `left` on `baseline`, underlined as a
/// highlight's words are, where it's drawn whole within `avail`: else, cut off, not.
fn underlined(
    font: *Font,
    page: Page,
    left: f32,
    baseline: i32,
    label: []const u8,
    found: Found,
    avail: f32,
) !void {
    assert(found.len > 0);
    assert(found.start + found.len <= label.len);
    const before = try font.measure(label[0..found.start]);
    const width = try font.measure(label[found.start..][0..found.len]);
    if (before + width > avail) return; // Past what the line shows
    const x: u32 = @intFromFloat(left + before);
    const y: u32 = @intCast(baseline + underline_drop);
    page.fill_rect(x, y, @intFromFloat(@ceil(width)), style.underline, style.black);
}

/// The ground of page `list_page` of `list`, `count` rows, `shown_len` of them on it:
/// made white under the rule over it, and, with no rows, `empty` said there. Whether it
/// has rows to draw.
fn ground(
    fonts: Fonts,
    page: Page,
    list: List,
    shown_len: u64,
    count: u32,
    list_page: u32,
    empty: []const u8,
) !bool {
    const rule_y = list_top - list_rule_rise;
    page.fill_rect(0, rule_y, page.width, page.height - rule_y, style.white);
    draw.rule(page, rule_y);
    if (count == 0) {
        assert(shown_len == 0);
        const middle: f32 = @floatFromInt(page.width / 2);
        try draw.centered(fonts.small, page, middle, list_top + empty_drop, empty);
        return false;
    }
    const first = list_page * list.rows;
    // A page past the end would have nothing on it, and the page holds all it can
    assert(first < count);
    assert(shown_len == @min(list.rows, count - first));
    return true;
}

/// The list of rows of two lines each, a catalog's: its entries' titles, what's said of
/// each under it, and a button at its right end.
pub const two_lines = List.of(style.fingertip + style.space.wide);

/// A row of two lines: its label, beside it at the line's end, quieter, a short note
/// on it (empty for none: a catalog book's ISBN), under it, quieter, what's said of it
/// (empty for none, the label alone then, centred down the row), and at its right end,
/// in a button's place (`row_button`), its button, or a word saying it's done.
pub const Entry = struct {
    label: []const u8,
    aside: []const u8 = "",
    about: []const u8 = "",
    button: Button = .none,
};

/// What stands in a row's button's place: nothing, a button named so, or, where what it
/// would do is done, a quiet word saying so, nothing to tap.
pub const Button = union(enum) { none, offered: []const u8, done: []const u8 };

/// A two-line row's button: a word's width, a fingertip tall, at the row's right end,
/// centred down it. It takes the row's taps from its left edge to the screen's.
pub const row_button = struct {
    const width = style.button_width;
    const height = style.fingertip;
    const left = style.screen_width - style.margin - width;
    /// Between a row's label and its button.
    const gap = style.space.wide;

    comptime {
        assert(height < two_lines.row_height); // Inside its row
        assert(left > style.margin + width); // The label's room before it
    }

    /// Whether a tap at `x` on a row with a button is on it.
    pub fn hit(x: i32) bool {
        assert(left > 0);
        return x >= left;
    }

    /// The middle of the button of row `row` of a page.
    pub fn place(row: u32) style.Point {
        const point: style.Point = .{
            .x = left + width / 2,
            .y = two_lines.place(.{ .row = row }).y,
        };
        assert(hit(point.x));
        return point;
    }
};

/// The rows of page `list_page` of a list of two-line rows, `count` of them, `shown`,
/// under the header, with the pager below, as `render_list` draws one-line rows.
pub fn render_entries(
    fonts: Fonts,
    page: Page,
    shown: []const Entry,
    count: u32,
    list_page: u32,
    empty: []const u8,
) !void {
    if (!try ground(fonts, page, two_lines, shown.len, count, list_page, empty)) return;
    const height = two_lines.row_height;
    // A label's line, then the one under it, the pair centred down the row
    const step = style.line_step(style.text.small);
    for (shown, 0..) |e, i| {
        const y: u32 = list_top + @as(u32, @intCast(i)) * height;
        const middle = fonts.small.centred_baseline(@intCast(y), height);
        const avail = entry_room(e.button);
        const text_right = style.margin + @as(u32, @intFromFloat(avail));
        const label_y = if (e.about.len > 0) middle - step / 2 else middle;
        const aside_width = try aside_drawn(fonts, page, text_right, label_y, e.aside);
        const label_avail = avail - aside_width;
        try draw.clipped(fonts.small, page, style.margin, label_y, e.label, label_avail);
        if (e.about.len > 0) {
            const about_y = label_y + step;
            try draw.clipped(fonts.caption, page, style.margin, about_y, e.about, avail);
            fonts.caption.fade(page, style.margin, about_y, @intFromFloat(avail), style.quiet);
        }
        const top_y = y + (height - row_button.height) / 2;
        try render_button(fonts, page, row_button.left, top_y, e.button);
    }
    try pager.render(fonts, page, list_page, two_lines.page_count(count));
}

/// How wide a two-line row's texts may be, beside what stands in its button's place.
pub fn entry_room(button: Button) f32 {
    const right: u32 = switch (button) {
        .none => style.screen_width - style.margin,
        .offered, .done => row_button.left - row_button.gap,
    };
    assert(right > style.margin);
    assert(right < style.screen_width);
    return @floatFromInt(right - style.margin);
}

/// What stands in the place of a button, a row's or the heading's, whose left is `left`
/// and top `top_y`.
fn render_button(fonts: Fonts, page: Page, left: u32, top_y: u32, button: Button) !void {
    const width = style.button_width;
    const height = style.fingertip;
    assert(left + width <= page.width);
    assert(top_y + height <= page.height);
    const centre: f32 = @floatFromInt(left + width / 2);
    const baseline = fonts.small.centred_baseline(@intCast(top_y), height);
    switch (button) {
        .none => {},
        .offered => |name| {
            draw.box(page, left, top_y, width, height);
            try draw.centered(fonts.small, page, centre, baseline, name);
        },
        .done => |word| {
            try draw.centered(fonts.small, page, centre, baseline, word);
            fonts.small.fade(page, left, baseline, width, style.quiet);
        },
    }
}

/// The buttons on the heading's line of a list page of its own (`render_header`), from
/// the screen's right edge, the first at it: each a word's width and a fingertip tall.
pub const heading_buttons = struct {
    const gap = style.space.small;
    /// Their bottom, a gap over the band under the heading, which holds the line about
    /// the list.
    const bottom = top - style.space.small;
    const top_y = bottom - style.fingertip;
    /// The most there's room for beside a heading's word.
    const count_max = 2;

    comptime {
        assert(top_y > 0);
        assert(bottom < list_top);
        assert(left_of(count_max - 1) > style.margin);
    }

    fn left_of(i: u32) u32 {
        assert(i < count_max);
        return style.screen_width - style.margin - (i + 1) * style.button_width - i * gap;
    }

    /// Which of `count` buttons a tap at `x`, `y` is on, if it's on one.
    pub fn hit(x: i32, y: i32, count: u32) ?u32 {
        assert(count > 0);
        assert(count <= count_max);
        if (y < top_y or y >= bottom) return null;
        for (0..count) |i| {
            const left: i32 = @intCast(left_of(@intCast(i)));
            if (x >= left and x < left + style.button_width) return @intCast(i);
        }
        return null;
    }

    /// The middle of button `i`'s taps.
    pub fn place(i: u32) style.Point {
        const point: style.Point = .{
            .x = @intCast(left_of(i) + style.button_width / 2),
            .y = top_y + style.fingertip / 2,
        };
        assert(hit(point.x, point.y, count_max) == i);
        assert(point.y < list_top); // Over the list
        return point;
    }

    /// `buttons` drawn, the first at the edge, beside `heading`, drawn by `render_header`.
    pub fn render(fonts: Fonts, page: Page, heading: []const u8, buttons: []const Button) !void {
        assert(buttons.len > 0);
        assert(buttons.len <= count_max);
        const last_left: f32 = @floatFromInt(left_of(@intCast(buttons.len - 1)));
        // The heading, short, ends well before them on its line
        assert(style.margin + try fonts.hero.measure(heading) < last_left);
        for (buttons, 0..) |button, i| {
            try render_button(fonts, page, left_of(@intCast(i)), top_y, button);
        }
    }
};

/// A two-line row's note `aside`, drawn quiet on its label's line `baseline`, ending at
/// `right`. Returns the room it takes from the label, the gap between them with it:
/// none for no note.
fn aside_drawn(fonts: Fonts, page: Page, right: u32, baseline: i32, aside: []const u8) !f32 {
    assert(right > style.margin);
    if (aside.len == 0) return 0;
    const width = try fonts.caption.measure(aside);
    const left: f32 = @as(f32, @floatFromInt(right)) - width;
    assert(left > style.margin); // A short note, a row's width ahead of it
    try fonts.caption.draw(page, left, baseline, aside);
    const faded: u32 = @intFromFloat(@ceil(width));
    fonts.caption.fade(page, @intFromFloat(left), baseline, faded, style.quiet);
    return width + aside_gap;
}

/// Between a two-line row's label and its note.
const aside_gap = style.space.wide;

/// The header of a list page of its own, over the library rather than under a book's
/// toolbar, the screen having no status strip: the page made white, the back link
/// along the top, named `back_label` (the library, or the page before), the heading
/// standing on the band where Go To's tabs would be, and `about` under it in that band,
/// faded.
pub fn render_header(
    fonts: Fonts,
    page: Page,
    back_label: []const u8,
    heading: []const u8,
    about: []const u8,
) !void {
    assert(heading.len > 0);
    assert(back_label.len > 0);
    page.fill_rect(0, 0, page.width, page.height, style.white);
    try draw.draw_back_link(fonts.small, page, header.back_y(fonts.hero), back_label);
    const width_available: f32 = @floatFromInt(page.width - 2 * style.margin);
    const heading_y = header.heading_y(fonts.hero);
    try draw.clipped(fonts.hero, page, style.margin, heading_y, heading, width_available);
    const about_y = header.about_y(fonts.caption);
    try draw.clipped(fonts.caption, page, style.margin, about_y, about, width_available);
    const tint_width = page.width - 2 * style.margin;
    fonts.caption.fade(page, style.margin, about_y, tint_width, style.faded);
}

/// Where `render_header` puts its lines: the heading's lowest letters on the band's
/// top, the line under it centred in the band as Go To's tabs are, and the back link
/// centred between the screen's top and the heading's capitals.
const header = struct {
    fn heading_y(heading: *const Font) i32 {
        const baseline = top - heading.descent;
        assert(baseline > heading.cap_height);
        return baseline;
    }

    fn about_y(about: *const Font) i32 {
        return about.centred_baseline(top, list_top - top);
    }

    fn back_y(heading: *const Font) u32 {
        const capitals_top = heading_y(heading) - heading.cap_height;
        assert(capitals_top > 0);
        return @intCast(@divTrunc(capitals_top, 2));
    }
};

test "the current chapter is the last one started" {
    const chapters = [_]book_model.Chapter{
        .{ .title = "a", .para = 0, .depth = 0 },
        .{ .title = "b", .para = 10, .depth = 0 },
        .{ .title = "b.1", .para = 12, .depth = 1 },
        .{ .title = "c", .para = 30, .depth = 0 },
    };
    try std.testing.expectEqual(@as(u32, 0), current(&chapters, 5).?);
    try std.testing.expectEqual(@as(u32, 2), current(&chapters, 20).?);
    try std.testing.expectEqual(@as(u32, 3), current(&chapters, 99).?);
    const late = [_]book_model.Chapter{.{ .title = "x", .para = 50, .depth = 0 }};
    try std.testing.expect(current(&late, 5) == null);
}

test "taps pick a tab, a row on the shown page, or close" {
    const x = style.screen_width / 2;
    const count = 2 * lines.rows + lines.rows / 2; // Two pages and a half
    try std.testing.expectEqual(Hit.close, lines.hit(x, top - 1, 0, count));
    const tabs_y = (top + list_top) / 2;
    const contents_x = style.screen_width / 4;
    const notes_x = 3 * style.screen_width / 4;
    try std.testing.expectEqual(Hit{ .tab = .contents }, lines.hit(contents_x, tabs_y, 0, count));
    try std.testing.expectEqual(Hit{ .tab = .notes }, lines.hit(notes_x, tabs_y, 0, count));
    const first_row = list_top + row_height / 2;
    try std.testing.expectEqual(Hit{ .row = 0 }, lines.hit(x, first_row, 0, count));
    const third_row = first_row + 2 * row_height;
    try std.testing.expectEqual(Hit{ .row = lines.rows + 2 }, lines.hit(x, third_row, 1, count));
    // Past the last, on the last page
    const past_last = first_row + (lines.rows / 2) * row_height;
    try std.testing.expectEqual(Hit.none, lines.hit(x, past_last, 2, count));
    try std.testing.expectEqual(@as(u32, 3), lines.page_count(count));
    try std.testing.expectEqual(@as(u32, 1), lines.page_count(0));
}

test "a list turns a page at a time, and not past either end" {
    var p = Pages(lines){};
    const y = (pager.top + pager.bottom) / 2;
    const prev_x = draw.Pager.prev_left + 1;
    const next_x = draw.Pager.next_left + 1;
    try std.testing.expect(p.tap(prev_x, y, 3 * lines.rows) == .none); // Already first
    try std.testing.expect(p.tap(next_x, y, 3 * lines.rows) == .turned);
    try std.testing.expect(p.tap(next_x, y, 3 * lines.rows) == .turned);
    try std.testing.expect(p.tap(next_x, y, 3 * lines.rows) == .none); // Already last
    try std.testing.expectEqual(@as(u32, 2), p.page);
    const first_row = list_top + row_height / 2;
    const first_tap = p.tap(style.margin, first_row, 3 * lines.rows);
    try std.testing.expectEqual(Pages(lines).Tap{ .row = 2 * lines.rows }, first_tap);
}

test "the list fits on screen" {
    try std.testing.expect(pager.bottom <= style.screen_height);
}
