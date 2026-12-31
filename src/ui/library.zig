//! The library screen, drawn and tapped: the status line, the book being read as the
//! hero, the filter tabs, the grid of covers and its pager. The books themselves are
//! read in src/library/.
const std = @import("std");
const assert = std.debug.assert;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const line_of = @import("../text/line.zig").of;
const Page = @import("../gfx/page.zig").Page;
const Font = @import("../gfx/font.zig").Font;
const draw = @import("draw.zig");
const style = @import("style.zig");
const icons = @import("icons.zig");
const quick_model = @import("../model/quick.zig");
const catalog = @import("../model/catalog.zig");
const Transfer = @import("../model/book_downloads.zig").Transfer;
const stats = @import("../model/stats.zig");
const Fonts = @import("fonts.zig").Fonts;
const covers = @import("covers.zig");
const digest = @import("../base/digest.zig");
const search = @import("../model/search.zig");
const Problem = @import("../model/sync_health.zig").Problem;
const offers_model = @import("../model/offers.zig");
const Offers = offers_model.Offers;
const Feature = offers_model.Feature;

const margin = style.margin;
const whole_percent = 100;
const screen_width = style.screen_width;
/// The grid: as many covers as fit from margin to margin with `gutter_least` between each
/// two, what's left over shared out between the gaps.
const grid_width = screen_width - 2 * margin;
const gutter_least = style.space.roomy;
const columns = (grid_width + gutter_least) / (style.cover.width + gutter_least);
const gutter = (grid_width - columns * style.cover.width) / (columns - 1);
const cell_step = style.cover.width + gutter;
/// A cover, its bar and its title under it, and a gap before the next row.
const row_height = style.cover.height + style.space.wide + cell_title_below;
/// From the bar under a cover to its title's baseline.
const cell_title_below = style.space.roomy;
/// A grid cell's parts: the bar's gap under its cover and its drop and thickness, and
/// the title's line step.
const cell = struct {
    const bar_gap = style.space.tiny;
    const bar_drop = style.stroke;
    const bar_thick = style.space.tiny;
    const title_step = style.space.roomy;
};
pub const status_height = style.status_height;

/// Above the hero, and between its place and the tabs row.
const hero_gap = style.space.snug;
/// Under the hero's cover, inside its place.
const hero_pad_below = style.space.roomy;
const hero_top = status_height + hero_gap;
const hero_bottom = hero_top + style.cover.hero_height + hero_pad_below;
const hero_tabs_top = hero_bottom + hero_gap;
/// Above the tabs row on a page without the hero's place.
const plain_tabs_gap = style.space.hair;
const plain_tabs_top = status_height + plain_tabs_gap;
const tabs_height = style.space.snug + style.space.wider;
/// Between the tabs row and the grid.
const grid_gap = style.space.medium;
const hero_grid_top = hero_tabs_top + tabs_height + grid_gap;
const plain_grid_top = plain_tabs_top + tabs_height + grid_gap;
/// The rows that fit over a line at the foot, under the hero's place and without it.
const hero_rows = (message_baseline - hero_grid_top) / row_height;
const plain_rows = (message_baseline - plain_grid_top) / row_height;
/// The most books a page shows: a page without the hero, whole.
pub const page_books_max: u32 = plain_rows * columns;
const hero_title_lines = 3;
const hero_title_step = style.space.wider;
/// The column of text beside the hero's cover, down from the hero's top.
const hero_text = struct {
    const gap = style.space.wide;
    const kicker_drop = style.space.roomy;
    /// From the end of the fade over "Continue reading" to the right margin, the dots in it.
    const kicker_clear = style.space.tiny + style.space.roomy;
    const dots_inset = style.space.tiny;
    const dots_drop = style.space.medium;
    const title_drop = style.space.band;
    /// Of the author over the title's next line.
    const author_rise = style.space.small;
    /// From the author to the line under it.
    const line_step = style.space.wide;
    /// Of the progress bar over the cover's foot.
    const bar_rise = style.space.tiny + style.space.roomy;
    /// The least between the last line over the bar and the bar.
    const bar_clear = style.space.medium;
    const bar_thick = style.space.small;
    const percent_drop = style.space.snug + style.space.medium;
};
/// The hero's dots take a fingertip's taps in from the right margin, down to a little under
/// the hero's top.
const hero_dots_left = screen_width - margin - style.fingertip;
const hero_dots_reach_below = style.space.band;
const hero_dots_bottom = hero_top + hero_dots_reach_below;
/// From the baseline of a line at the foot down to the pager.
const message_above_pager = style.space.roomy;
/// From the grid's top to what an empty page says.
const empty_drop = style.space.wider;
const message_baseline = footer.top - message_above_pager;
/// The notice that something is wrong with the device's syncs or downloads, on the pager's
/// band: a pill over its middle, its words and then its cross.
const problem_pill = struct {
    const width = 2 * style.button_width;
    const left = (screen_width - width) / 2;
    const right = left + width;
    const top = footer.top - button_height;
    const taps_top = footer.top - style.fingertip;
    /// The cross's taps, to the pill's right end.
    const close_left = right - style.fingertip;
    const label_pad = style.space.wide;
    const label_width = close_left - left - label_pad;
};
/// The baseline of the titles of the last row of `rows`, of the grid from `top`.
fn last_titles(comptime top: comptime_int, comptime rows: comptime_int) comptime_int {
    comptime assert(rows > 0);
    return top + (rows - 1) * row_height + style.cover.height + cell.bar_gap + cell_title_below;
}
/// The menu takes taps left of here, in the status strip.
const menu_right = style.space.band + style.space.tall;
/// The menu's lines' top over the strip's middle.
const status_menu_rise = style.space.small;
/// The battery takes taps this far in from the right edge.
const battery_reach = style.button_width;

/// Filter, search and stats are round buttons, a circle as tall as the tabs row each.
const button_height = tabs_height;
/// Each round button takes taps this far either side of its centre.
const button_reach = style.space.wide;

/// The round filter button, first in the row, which opens the list (`list_rect`).
const filter_left = margin;
const filter_right = filter_left + button_height;
const filter_cx = filter_left + button_height / 2;

/// The list the filter's button drops: what to show or what to sort by, a part at a time
/// under their tabs, a row a fingertip tall for each choice.
const list_gap = style.space.snug;
const list_pad = style.space.small;
/// The tabs' row.
const list_tabs = style.fingertip;
const list_row = style.fingertip;
/// Either side of a choice's name.
const list_label_pad = style.space.wide;
/// The line under the choice in use, in the list: down from its name's baseline.
const choice_underline_below = style.space.small;
/// A heading in the hero's place, down from its top: the headline, the count, and its
/// button, its label's room either side.
const search_head = struct {
    const query_drop = style.space.tall;
    const count_drop = style.space.wide + style.space.tall;
    const button_drop = style.space.band + style.space.tall;
    const button_pad = style.space.roomy;
};

const footer = draw.bottom_pager;

/// The day a page is drawn on, in local time: all a page says of when.
pub const Day = struct {
    /// Its first second, as the device's clock counts.
    start_unix: u64,
    /// Seconds east of UTC, where its days start.
    utc_offset: i64,

    /// The local day `unix` falls on, `utc_offset` seconds east of UTC.
    pub fn of(unix: u64, utc_offset: i64) Day {
        const local: i64 = @as(i64, @intCast(unix)) + utc_offset;
        const start_local = @divFloor(local, std.time.s_per_day) * std.time.s_per_day;
        const start: u64 = @intCast(@max(start_local - utc_offset, 0));
        assert(start <= unix);
        assert(unix - start < std.time.s_per_day + @abs(utc_offset));
        return .{ .start_unix = start, .utc_offset = utc_offset };
    }
};

pub const Hit = union(enum) {
    none,
    hero,
    hero_dots,
    book: u32,
    prev,
    next,
    menu,
    battery,
    search,
    stats,
    heading_button,
    filter,
    /// The notice that something is wrong (`Foot.problem`).
    problem,
    /// Its cross.
    problem_close,
};

const search_gap = style.space.roomy;
const search_cx = filter_right + search_gap + button_height / 2;
const stats_cx = search_cx + 2 * button_reach + style.space.hair;

comptime {
    assert(columns > 1);
    assert(gutter >= gutter_least);
    assert(margin + columns * cell_step - gutter <= style.screen_width - margin);
    assert(grid_width - (columns * cell_step - gutter) < columns);
    assert(style.cover.height + cell.bar_gap + cell_title_below < row_height);
}

comptime {
    assert(status_height <= plain_tabs_top);
    assert(status_height <= hero_top);
    assert(hero_top + style.cover.hero_height <= hero_bottom);
    assert(hero_bottom <= hero_tabs_top);
    assert(hero_tabs_top + tabs_height <= hero_grid_top);
    assert(plain_tabs_top + tabs_height <= plain_grid_top);
    assert(hero_grid_top + hero_rows * row_height < message_baseline);
    assert(plain_grid_top + plain_rows * row_height < message_baseline);
    assert(message_baseline < footer.top);
    assert(footer.bottom <= style.screen_height);
}

comptime {
    for ([_]comptime_int{
        last_titles(hero_grid_top, hero_rows),
        last_titles(plain_grid_top, plain_rows),
    }) |titles| {
        assert(titles < problem_pill.taps_top);
        assert(titles + style.space.snug <= problem_pill.top);
    }
    assert(problem_pill.taps_top <= problem_pill.top);
    assert(problem_pill.left >= margin);
    assert(problem_pill.close_left - problem_pill.left >= style.fingertip);
    assert(button_height / 2 > draw.cross_arm);
}

comptime {
    assert(2 * button_reach >= style.fingertip);
    assert(2 * button_reach >= button_height);
    assert(filter_right - filter_left == button_height);
    assert(filter_cx + button_reach < search_cx - button_reach);
    assert(filter_right < search_cx - button_height / 2);
    assert(search_cx + button_reach < stats_cx - button_reach);
    assert(stats_cx + button_reach <= screen_width - margin);
}

comptime {
    assert(style.screen_width - margin - hero_text.dots_inset >= hero_dots_left);
    assert(hero_top + hero_text.dots_drop < hero_dots_bottom);
    assert(hero_dots_bottom - status_height >= style.fingertip);
    assert(margin < menu_right);
    assert(hero_grid_top - hero_bottom >= style.fingertip);
    assert(plain_grid_top - status_height >= style.fingertip);
}

comptime {
    assert(filter_left == margin);
    assert(list_row >= style.fingertip);
    assert(list_tabs >= style.fingertip);
    assert(list_rows >= 3);
    assert(list_top(true) + 2 * list_pad + list_tabs + list_rows * list_row <= footer.top);
}

pub fn grid_size(hero: bool) u32 {
    const result: u32 = (if (hero) @as(u32, hero_rows) else plain_rows) * columns;
    assert(result > 0);
    assert(result % columns == 0);
    return result;
}

/// Index of the first grid book on a page.
fn first_book(page: u32) u32 {
    if (page == 0) return 0;
    const result = grid_size(true) + (page - 1) * grid_size(false);
    assert(result >= grid_size(true));
    return result;
}

/// Range of grid books on a page, for logging what's shown.
pub fn page_range(page: u32, books: u32) struct { first: u32, end: u32 } {
    const first = @min(first_book(page), books);
    const end = @min(first + grid_size(page == 0), books);
    assert(first <= end);
    assert(end <= books);
    return .{ .first = first, .end = end };
}

pub fn page_count(books: u32) u32 {
    if (books <= grid_size(true)) return 1;
    const on_later_pages = books - grid_size(true);
    const result = 1 + div_ceil(u32, on_later_pages, grid_size(false));
    assert(first_book(result - 1) < books);
    assert(first_book(result) >= books);
    return result;
}

/// Where the tabs row takes taps: all the room between what's over it (the hero's place, or
/// the status strip) and the grid.
fn tabs_band(hero: bool) struct { top: i32, bottom: i32 } {
    const top: i32 = if (hero) hero_bottom else status_height;
    const bottom = grid_top(hero);
    assert(top <= tabs_top(hero));
    assert(tabs_top(hero) + tabs_height <= bottom);
    return .{ .top = top, .bottom = bottom };
}

fn tabs_top(hero: bool) i32 {
    const result: i32 = if (hero) hero_tabs_top else plain_tabs_top;
    assert(result + tabs_height <= grid_top(hero));
    return result;
}

fn grid_top(hero: bool) i32 {
    const result: i32 = if (hero) hero_grid_top else plain_grid_top;
    assert(result > status_height);
    return result;
}

/// What a tap lands on of the notice of a problem, on a page that shows one: null for a tap
/// off it.
pub fn problem_hit(x: i32, y: i32) ?Hit {
    if (y < problem_pill.taps_top or y >= footer.top) return null;
    if (x < problem_pill.left or x >= problem_pill.right) return null;
    return if (x < problem_pill.close_left) .problem else .problem_close;
}

/// What a tap on this library page lands on, the notice of a problem apart (`problem_hit`).
/// While `headed`, a heading is in the hero's place, all of it its button.
pub fn hit(x: i32, y: i32, page: u32, books: u32, headed: bool) Hit {
    const hero = page == 0;
    if (y < status_height) {
        if (x < menu_right) return .menu;
        if (x >= style.screen_width - battery_reach) return .battery;
        return .none;
    }
    if (hero and y < hero_bottom) {
        if (headed) return .heading_button;
        if (x >= hero_dots_left and y < hero_dots_bottom) return .hero_dots;
        return .hero;
    }

    const band = tabs_band(hero);
    if (y >= band.top and y < band.bottom) return hit_tabs(x);
    if (footer.hit(x, y)) |h| return switch (h) {
        .prev => .prev,
        .next => .next,
    };
    if (y >= footer.top and y < footer.bottom) return .none;
    const top = grid_top(hero);
    const half_gap = gutter / 2;
    if (y < top or x < margin - half_gap) return .none;
    if (x >= margin + columns * cell_step - half_gap) return .none;
    const column: u32 = @intCast(@divTrunc(x - margin + half_gap, cell_step));
    const row: u32 = @intCast(@divTrunc(y - top, row_height));
    if (column >= columns or row >= grid_size(hero) / columns) return .none;
    const first = first_book(page);
    const index = first + row * columns + column;
    if (index >= books) return .none;
    assert(index - first < grid_size(hero));
    return .{ .book = index };
}

/// Which button in the tabs row a tap at `x` lands on.
fn hit_tabs(x: i32) Hit {
    if (@abs(x - search_cx) <= button_reach) return .search;
    if (@abs(x - stats_cx) <= button_reach) return .stats;
    if (@abs(x - filter_cx) <= button_reach) return .filter;
    return .none;
}

pub const Rect = style.Rect;

/// What a filter needs the family to offer: a store, to tell the books in its cloud from
/// those on the device.
fn filter_needs(f: catalog.Filter) ?Feature {
    return switch (f) {
        .all, .unread, .read, .articles, .hidden => null,
        .downloaded => .store,
    };
}

const filters_most: u32 = std.enums.values(catalog.Filter).len;

/// Compile-time branches enough to work out the filters offered for every place in the list.
const offered_branches_max = 100_000;

/// The filters the list offers, of those the family `offers` has, in their order.
pub fn filters_offered(comptime offers: Offers) []const catalog.Filter {
    const offered = comptime offered: {
        @setEvalBranchQuota(offered_branches_max);
        var list: []const catalog.Filter = &.{};
        for (std.enums.values(catalog.Filter)) |f| {
            const needed = filter_needs(f);
            if (needed == null or offers.has.contains(needed.?)) list = list ++ .{f};
        }
        break :offered list[0..list.len].*;
    };
    comptime assert(offered[0] == .all);
    comptime assert(offered.len <= filters_most);
    return &offered;
}

/// A choice in the list: a filter, what to show, or an order, how to sort.
pub const Choice = union(enum) {
    filter: catalog.Filter,
    order: catalog.Order,

    fn label(c: Choice) []const u8 {
        return switch (c) {
            .filter => |f| f.label(),
            .order => |o| o.label(),
        };
    }
};

/// The list's parts, its tabs left to right: what to show, and what to sort by.
pub const Part = enum {
    show,
    sort,

    fn heading(p: Part) []const u8 {
        return switch (p) {
            .show => "Show",
            .sort => "Sort by",
        };
    }

    /// The room a name of the part's takes: a step of the scale its longest fits.
    fn room(p: Part) i32 {
        return switch (p) {
            .show => style.space.tall + style.space.wide,
            .sort => style.space.tall,
        };
    }

    /// A column of the part's: its names' room, and their pads either side.
    fn column_width(p: Part) i32 {
        return list_label_pad + p.room() + list_label_pad;
    }

    /// The part a choice is in.
    fn of(c: Choice) Part {
        return switch (c) {
            .filter => .show,
            .order => .sort,
        };
    }
};

const parts = std.enums.values(Part);

/// The choices part `part` offers, of those the family `offers` has.
fn choices_offered(comptime offers: Offers, comptime part: Part) []const Choice {
    const offered = comptime offered: {
        var list: []const Choice = &.{};
        switch (part) {
            .show => for (filters_offered(offers)) |f| {
                list = list ++ .{Choice{ .filter = f }};
            },
            .sort => for (std.enums.values(catalog.Order)) |o| {
                list = list ++ .{Choice{ .order = o }};
            },
        }
        break :offered list[0..list.len].*;
    };
    comptime assert(offered.len > 0);
    comptime assert(Part.of(offered[0]) == part);
    return &offered;
}

/// Where the list starts: under the filter's button, on the page with the hero or one
/// without.
fn list_top(hero: bool) i32 {
    const result = tabs_top(hero) + button_height + list_gap;
    assert(result > tabs_top(hero));
    return result;
}

/// The rows the list has room for under the first page's button, the lowest, over the pager.
const list_rows: u32 = @divTrunc(
    footer.top - list_top(true) - 2 * list_pad - list_tabs,
    list_row,
);

/// How many columns a part of `count` choices takes: as few as `list_rows` lets.
fn part_columns(count: u32) u32 {
    assert(count > 0);
    const result = div_ceil(u32, count, list_rows);
    assert(result * list_rows >= count);
    return result;
}

/// How many rows each of those columns takes, the choices shared out evenly.
fn part_rows(count: u32) u32 {
    const result = div_ceil(u32, count, part_columns(count));
    assert(result <= list_rows);
    assert(result * part_columns(count) >= count);
    return result;
}

/// How wide part `part`'s columns are with the choices the family `offers`.
fn part_width(comptime offers: Offers, comptime part: Part) i32 {
    const count: u32 = @intCast(choices_offered(offers, part).len);
    const width = @as(i32, @intCast(part_columns(count))) * part.column_width();
    assert(width >= part.column_width());
    return width;
}

/// The list's size with the choices the family `offers`, the same whichever part shows: as
/// wide and tall as its larger one takes.
fn list_size(comptime offers: Offers) struct { w: u32, h: u32 } {
    var rows: u32 = 0;
    var width: i32 = 0;
    var tabs: i32 = 0;
    inline for (parts) |p| {
        rows = @max(rows, part_rows(@intCast(choices_offered(offers, p).len)));
        width = @max(width, part_width(offers, p));
        tabs += p.column_width();
    }
    width = @max(width, tabs);
    const height = 2 * list_pad + list_tabs + @as(i32, @intCast(rows)) * list_row;
    assert(filter_left + width <= screen_width - margin);
    assert(list_top(true) + height <= footer.top);
    return .{ .w = @intCast(width), .h = @intCast(height) };
}

/// Where tab `part` takes taps and is drawn, in the list `list_rect` places: across its top,
/// each its part's column wide.
fn tab_cell(comptime offers: Offers, part: Part, hero: bool) Rect {
    var x: i32 = filter_left;
    for (parts) |p| {
        if (p == part) break;
        x += p.column_width();
    }
    const r: Rect = .{
        .x = @intCast(x),
        .y = @intCast(list_top(hero) + list_pad),
        .w = @intCast(part.column_width()),
        .h = list_tabs,
    };
    const box = list_rect(offers, hero);
    assert(std.meta.eql(box.joined(r), box));
    assert(r.h >= style.fingertip);
    return r;
}

/// The list's box, with the choices the family `offers`, under the button of the page
/// with the hero or one without.
pub fn list_rect(comptime offers: Offers, hero: bool) Rect {
    const size = comptime list_size(offers);
    const r: Rect = .{ .x = filter_left, .y = @intCast(list_top(hero)), .w = size.w, .h = size.h };
    assert(r.within(style.screen_width, style.screen_height));
    assert(r.w >= style.fingertip);
    return r;
}

/// Where the `index`th choice of part `part` takes taps and is drawn, in the list `list_rect`
/// places: down its column, then the next.
fn choice_cell(comptime offers: Offers, comptime part: Part, hero: bool, index: u32) Rect {
    const count: u32 = @intCast(choices_offered(offers, part).len);
    assert(index < count);
    const rows = part_rows(count);
    const column: i32 = @intCast(index / rows);
    const row: i32 = @intCast(index % rows);
    const x = filter_left + column * part.column_width();
    const y = list_top(hero) + list_pad + list_tabs + row * list_row;
    const r: Rect = .{
        .x = @intCast(x),
        .y = @intCast(y),
        .w = @intCast(part.column_width()),
        .h = list_row,
    };
    const box = list_rect(offers, hero);
    assert(std.meta.eql(box.joined(r), box));
    return r;
}

/// What a tap on the list lands on: a tab, or a choice of the part shown.
pub const ListTap = union(enum) { tab: Part, choice: Choice };

/// What a tap at `x`,`y` lands on in the list, part `shown` under its tabs: null for
/// anywhere off its tabs and rows.
pub fn list_hit(comptime offers: Offers, hero: bool, shown: Part, x: i32, y: i32) ?ListTap {
    const box = list_rect(offers, hero);
    if (!box.contains(x, y)) return null;
    for (parts) |p| {
        if (tab_cell(offers, p, hero).contains(x, y)) return .{ .tab = p };
    }
    inline for (parts) |p| {
        if (p == shown) {
            for (choices_offered(offers, p), 0..) |c, i| {
                const row = choice_cell(offers, p, hero, @intCast(i));
                if (row.contains(x, y)) return .{ .choice = c };
            }
        }
    }
    return null;
}

/// The middle of tab `part` in the list under the first page's button, for a script to tap.
pub fn tab_place(comptime offers: Offers, part: Part) style.Point {
    const r = tab_cell(offers, part, true);
    const point: style.Point = .{ .x = @intCast(r.x + r.w / 2), .y = @intCast(r.y + r.h / 2) };
    assert(std.meta.eql(list_hit(offers, true, part, point.x, point.y), ListTap{ .tab = part }));
    return point;
}

/// The middle of `choice`'s row in the list under the first page's button, for a script to
/// tap: null for a filter the family `offers` no row.
pub fn list_place(comptime offers: Offers, choice: Choice) ?style.Point {
    inline for (parts) |p| {
        for (choices_offered(offers, p), 0..) |c, i| {
            if (std.meta.eql(c, choice)) {
                const r = choice_cell(offers, p, true, @intCast(i));
                const point: style.Point = .{
                    .x = @intCast(r.x + r.w / 2),
                    .y = @intCast(r.y + r.h / 2),
                };
                const tap = list_hit(offers, true, p, point.x, point.y);
                assert(std.meta.eql(tap, ListTap{ .choice = choice }));
                return point;
            }
        }
    }
    assert(choice == .filter);
    return null;
}

/// Draws the list the family `offers` over `page`, where `list_rect` places it, part `tab`
/// under its tabs, the filter `shown` and the order `order` marked as in use.
pub fn render_list(
    comptime offers: Offers,
    fonts: Fonts,
    page: Page,
    hero: bool,
    tab: Part,
    shown: catalog.Filter,
    order: catalog.Order,
) !void {
    const box = list_rect(offers, hero);
    assert(box.x == filter_left);
    draw.box(page, box.x, box.y, box.w, box.h);
    for (parts) |p| {
        const tab_box = tab_cell(offers, p, hero);
        const baseline = fonts.small.centred_baseline(@intCast(tab_box.y), list_tabs);
        const underline: u32 = @intCast(baseline + choice_underline_below);
        const x: f32 = @floatFromInt(tab_box.x + list_label_pad);
        try draw.choice(fonts, page, x, .left, baseline, p.heading(), p == tab, underline);
    }
    const rule_y: u32 = @intCast(list_top(hero) + list_pad + list_tabs);
    const rule_inset = list_label_pad;
    page.fill_rect(box.x + rule_inset, rule_y, box.w - 2 * rule_inset, style.fine_line, style.rule);
    inline for (parts) |p| {
        if (p == tab) try render_part(offers, fonts, page, hero, p, shown, order);
    }
}

/// Part `part`'s choices drawn in the list, the filter `shown` and the order `order`
/// marked as in use.
fn render_part(
    comptime offers: Offers,
    fonts: Fonts,
    page: Page,
    hero: bool,
    comptime part: Part,
    shown: catalog.Filter,
    order: catalog.Order,
) !void {
    for (choices_offered(offers, part), 0..) |c, i| {
        const row = choice_cell(offers, part, hero, @intCast(i));
        const baseline = fonts.small.centred_baseline(@intCast(row.y), list_row);
        const underline: u32 = @intCast(baseline + choice_underline_below);
        const label = c.label();
        assert(try list_label_fits(fonts, label, part.room()));
        const x: f32 = @floatFromInt(row.x + list_label_pad);
        const in_use = switch (c) {
            .filter => |f| f == shown,
            .order => |o| o == order,
        };
        try draw.choice(fonts, page, x, .left, baseline, label, in_use, underline);
    }
}

/// The middle of a control's taps on the library's first page: the heading's button's is the
/// hero's, which it takes the place of.
pub fn place(h: Hit) style.Point {
    assert(h != .none);
    const status_middle = status_height / 2;
    const band = tabs_band(true);
    const tabs_middle = @divTrunc(band.top + band.bottom, 2);
    const hero_middle = (status_height + hero_bottom) / 2;
    const point: style.Point = switch (h) {
        .menu => .{ .x = menu_right / 2, .y = status_middle },
        .battery => .{ .x = screen_width - battery_reach / 2, .y = status_middle },
        .hero, .heading_button => .{ .x = (margin + hero_dots_left) / 2, .y = hero_middle },
        .hero_dots => .{
            .x = (hero_dots_left + screen_width) / 2,
            .y = (status_height + hero_dots_bottom) / 2,
        },
        .filter => .{ .x = filter_cx, .y = tabs_middle },
        .search => .{ .x = search_cx, .y = tabs_middle },
        .stats => .{ .x = stats_cx, .y = tabs_middle },
        .prev => footer.place(.prev),
        .next => footer.place(.next),
        .book => |index| book: {
            const r = book_rect(index, 0);
            break :book .{ .x = @intCast(r.x + r.w / 2), .y = @intCast(r.y + r.h / 2) };
        },
        .problem => .{
            .x = (problem_pill.left + problem_pill.close_left) / 2,
            .y = (problem_pill.taps_top + footer.top) / 2,
        },
        .problem_close => .{
            .x = (problem_pill.close_left + problem_pill.right) / 2,
            .y = (problem_pill.taps_top + footer.top) / 2,
        },
        .none => unreachable,
    };
    assert(point.x >= 0);
    assert(point.y < style.screen_height);
    return point;
}

/// Screen area of the hero, for tap feedback.
pub fn hero_rect(width: u32) Rect {
    assert(width > 2 * margin);
    const r: Rect = .{
        .x = margin,
        .y = hero_top,
        .w = width - 2 * margin,
        .h = style.cover.hero_height,
    };
    assert(r.within(style.screen_width, style.screen_height));
    return r;
}

/// Where the `slot`th cover on a page of the grid sits (counting along rows).
fn cell_origin(slot: u32, with_hero: bool) struct { x: u32, y: u32 } {
    assert(slot < grid_size(with_hero));
    const top: u32 = @intCast(grid_top(with_hero));
    const x = margin + slot % columns * cell_step;
    const y = top + slot / columns * row_height;
    assert(x + style.cover.width <= style.screen_width - margin);
    assert(y + row_height < message_baseline);
    return .{ .x = x, .y = y };
}

/// Screen area of a grid book, for tap feedback.
pub fn book_rect(index: u32, page: u32) Rect {
    const first = first_book(page);
    assert(index >= first);
    const at = cell_origin(index - first, page == 0);
    const r: Rect = .{ .x = at.x, .y = at.y, .w = style.cover.width, .h = style.cover.height };
    assert(r.within(style.screen_width, style.screen_height));
    return r;
}

/// "32%" in a small white pill in the foot of the cover whose bottom is at `y`, at its
/// left corner.
fn percent_badge(font: *Font, page: Page, x: u32, y: u32, percent: u32) !void {
    assert(x >= margin);
    assert(y >= plain_grid_top + style.cover.height);
    var label: [8]u8 = undefined;
    const s = std.fmt.bufPrint(&label, "{d}%", .{@min(percent, whole_percent)}) catch return;
    try draw_badge(font, page, x, foot_middle(y), s);
}

/// How a book's download is getting on, as its tile says it, in a word: its card says the
/// rest (ui/book_actions.zig `transfer_note`).
pub const Coming = enum {
    downloading,
    waiting,
    failed,

    /// What the tile says of `transfer`: null for a book only asked for, which stays as the
    /// catalog lists it.
    pub fn of(transfer: Transfer) ?Coming {
        return switch (transfer) {
            .asked => null,
            .downloading, .here => .downloading,
            .waiting => .waiting,
            .failed => .failed,
        };
    }

    fn label(c: Coming) []const u8 {
        const result = switch (c) {
            .downloading => "Downloading",
            .waiting => "Waiting",
            .failed => "Failed",
        };
        assert(result.len > 0);
        return result;
    }
};

/// How a book's download is getting on, in a white pill across the foot of the cover whose
/// bottom is at `y`.
fn coming_badge(font: *Font, page: Page, x: u32, y: u32, coming: Coming) !void {
    assert(x >= margin);
    assert(y >= plain_grid_top + style.cover.height);
    const label = coming.label();
    const r: f32 = badge.radius;
    const left: f32 = @floatFromInt(x + badge.inset);
    const right: f32 = @floatFromInt(x + style.cover.width - badge.inset);
    const w = try font.measure(label);
    assert(w + 2 * badge.label_pad <= right - left);
    const cy = foot_middle(y);
    page.pill(left + r, right - r, cy, r, style.black);
    page.pill(left + r, right - r, cy, r - style.stroke, style.white);
    try font.draw(page, (left + right - w) / 2, font.centred_on(@intFromFloat(cy)), label);
}

/// The cloud on the cover whose bottom is at `y`, for a book not on the device: in its
/// foot, at its right corner, as tall as the pills.
fn cloud_badge(page: Page, x: u32, y: u32) void {
    assert(x >= margin);
    assert(y >= plain_grid_top + style.cover.height);
    const height: f32 = 2 * badge.radius;
    const right: f32 = @floatFromInt(x + style.cover.width - badge.inset);
    const middle = right - icons.cloud_width(height) / 2;
    assert(middle > @as(f32, @floatFromInt(x + style.cover.width / 2)));
    icons.cloud(page, middle, foot_middle(y), height);
}

/// The middle of the foot of the cover whose bottom is at `y`: the row its badges there
/// are centred on, a pill's radius over its inset.
fn foot_middle(y: u32) f32 {
    assert(y > cover_foot);
    return @floatFromInt(y - badge.inset - badge.radius);
}

/// A corner badge's pill: its radius, in from its cover's corner, and its label's room
/// either side; the label is centred on its middle.
const badge = struct {
    const radius = style.space.snug;
    const inset = style.space.small;
    const label_pad = style.space.small;
};

/// The band at a cover's foot its badges are drawn in, which a cover set in type keeps its
/// author above (ui/covers.zig).
pub const cover_foot = badge.inset + 2 * badge.radius;
/// The band at a cover's head its badges are drawn in, which a cover set in type starts its
/// title under (ui/covers.zig).
pub const cover_head = badge.inset + 2 * badge.radius;

comptime {
    assert(cover_head + cover_foot < style.cover.height);
    assert(4 * (badge.inset + badge.radius) < style.cover.width);
}

/// The middle of the head of the cover whose top is at `y`: the row its badges there
/// are centred on, a pill's radius under its inset.
fn head_middle(y: u32) f32 {
    assert(y >= plain_grid_top);
    return @floatFromInt(y + badge.inset + badge.radius);
}

/// The tick on the cover at (`x`, `y`), for a book finished: in its head, at its right
/// corner, as tall as the pills.
fn tick_badge(page: Page, x: u32, y: u32) void {
    assert(x >= margin);
    assert(y >= plain_grid_top);
    const middle: f32 = @floatFromInt(x + style.cover.width - badge.inset - badge.radius);
    icons.check_tall(page, middle, head_middle(y), 2 * badge.radius);
}

/// `s` in a small white pill, its middle at `cy`, in from the cover's left at `x`.
fn draw_badge(font: *Font, page: Page, x: u32, cy: f32, s: []const u8) !void {
    assert(s.len > 0);
    const r: f32 = badge.radius;
    const left: f32 = @floatFromInt(x + badge.inset);
    const w = try font.measure(s) + 2 * badge.label_pad;
    const ends = [2]f32{ left + r, left + @max(w - r, r) };
    page.pill(ends[0], ends[1], cy, r, style.black);
    page.pill(ends[0], ends[1], cy, r - style.stroke, style.white);
    try font.draw(page, left + badge.label_pad, font.centred_on(@intFromFloat(cy)), s);
}

/// "#2" in a small white pill in the head of the cover at (`x`, `y`), at its left
/// corner, for a book in a series.
fn series_badge(font: *Font, page: Page, x: u32, y: u32, index: f32) !void {
    assert(x >= margin);
    assert(y >= plain_grid_top);
    var label: [12]u8 = undefined;
    var s: []const u8 = undefined;
    if (@floor(index) == index) {
        const whole: u32 = @intFromFloat(@min(@max(index, 0), catalog.max_index));
        s = std.fmt.bufPrint(&label, "#{d}", .{whole}) catch return;
    } else {
        s = std.fmt.bufPrint(&label, "#{d:.1}", .{index}) catch return;
    }
    try draw_badge(font, page, x, head_middle(y), s);
}

/// A rounded outline around a control, so it reads as something to press.
fn button_outline(page: Page, left: f32, right: f32, top: i32) void {
    assert(right > left);
    assert(left >= margin);
    const r: f32 = button_height / 2;
    const cy: f32 = @floatFromInt(top + button_height / 2);
    page.pill(left + r, right - r, cy, r, style.black);
    page.pill(left + r, right - r, cy, r - style.stroke, style.white);
}

/// A book's cover in the grid, its picture or its title set in type, as the pool keeps it.
fn draw_cover(
    pool: *covers.Pool,
    fonts: Fonts,
    page: Page,
    e: *catalog.Entry,
    x: u32,
    y: u32,
) !void {
    assert(x >= margin);
    assert(y >= plain_grid_top);
    const c = try pool.grid_cover(fonts, .of(e));
    page.copy_image(x, y, c, style.cover.width, style.cover.height);
}

/// The book to continue: its cover, then beside it its title, author, when it was last
/// read and how far.
fn draw_hero(
    pool: *covers.Pool,
    fonts: Fonts,
    page: Page,
    e: *catalog.Entry,
    time_left: catalog.TimeLeft,
    today: Day,
) !void {
    const c = try pool.hero_cover(fonts, .of(e));
    page.copy_image(margin, hero_top, c, style.cover.hero_width, style.cover.hero_height);

    const left_px: u32 = margin + style.cover.hero_width + hero_text.gap;
    const left: f32 = @floatFromInt(left_px);
    const avail: f32 = @floatFromInt(page.width - left_px - margin);
    try fonts.caption.draw(page, left, hero_top + hero_text.kicker_drop, "Continue reading");
    const dots_x: f32 = @floatFromInt(page.width - margin - hero_text.dots_inset);
    icons.dots(page, dots_x, hero_top + hero_text.dots_drop);
    const kicker_width: u32 = @intFromFloat(avail - hero_text.kicker_clear);
    const kicker_y = hero_top + hero_text.kicker_drop;
    fonts.caption.fade(page, left_px, kicker_y, kicker_width, style.quiet);

    const title_y = hero_top + hero_text.title_drop;
    const step = hero_title_step;
    const lines = hero_title_lines;
    const used = try draw.wrapped(fonts.hero, page, left, title_y, step, e.title, avail, lines);
    assert(used <= hero_title_lines);
    const below_title: i32 = @as(i32, @intCast(used)) * hero_title_step - hero_text.author_rise;
    const author_y: i32 = title_y + below_title;
    const has_byline = try draw_hero_byline(fonts, page, e, left_px, author_y, avail);
    const bar_y = hero_top + style.cover.hero_height - hero_text.bar_rise;
    assert(author_y < bar_y);
    const line_y = if (has_byline) author_y + hero_text.line_step else author_y;
    const has_room = line_y < bar_y - hero_text.bar_clear;
    if (e.was_opened() and has_room) {
        var when_buf: [stats.ago_bytes_max]u8 = undefined;
        if (stats.ago(&when_buf, e.last, today.start_unix, today.utc_offset)) |when| {
            try draw_hero_last_read(fonts, page, e, when, left_px, line_y, avail);
        }
    }

    draw.progress_bar(page, left_px, bar_y, @intFromFloat(avail), e.percent, hero_text.bar_thick);
    var label: [progress_label_bytes_max]u8 = undefined;
    const pct = progress_label(&label, e.percent, time_left);
    const pct_y: i32 = @intCast(bar_y + hero_text.percent_drop);
    try draw.clipped(fonts.caption, page, left, pct_y, pct, avail);
    fonts.caption.fade(page, left_px, pct_y, @intFromFloat(avail), style.faded);
}

/// The longest progress label: 100%, and the most minutes a u64 holds.
const progress_label_bytes_max = 47;

/// Under the hero's bar: how much is read, and how long is left, as the reader's footer
/// says it, or that the book's speed is still being learned.
fn progress_label(
    buf: *[progress_label_bytes_max]u8,
    percent: u32,
    time_left: catalog.TimeLeft,
) []const u8 {
    assert(percent <= 100);
    const minutes = switch (time_left) {
        .none => return line_of(buf, "{d}% read", .{percent}),
        .learning => return line_of(buf, "{d}% read  \u{b7}  Learning reading speed", .{percent}),
        .minutes => |m| m,
    };
    var time_buf: stats.Minutes = undefined;
    const time = stats.format_minutes(&time_buf, minutes);
    const format = "{d}% read  \u{b7}  {s} left";
    return line_of(buf, format, .{ percent, time });
}

test "an empty page says why, by what it shows" {
    try std.testing.expectEqualStrings("No books here yet.", empty_text(null));
    try std.testing.expectEqualStrings("No books match.", empty_text(.{ .search = "dune" }));
    try std.testing.expectEqualStrings("No hidden books.", empty_text(.hidden));
}

test "a book all down is still coming till the catalog lists it, one only asked for isn't" {
    try std.testing.expectEqual(@as(?Coming, .downloading), Coming.of(.here));
    const asked: Transfer = .{ .asked = .{ .at_s = 0, .next_s = null } };
    try std.testing.expectEqual(@as(?Coming, null), Coming.of(asked));
}

test "the hero's progress says how long is left once it's known" {
    var buf: [progress_label_bytes_max]u8 = undefined;
    try std.testing.expectEqualStrings("62% read", progress_label(&buf, 62, .none));
    const learning = progress_label(&buf, 62, .learning);
    try std.testing.expectEqualStrings("62% read  \u{b7}  Learning reading speed", learning);
    const both = progress_label(&buf, 62, .{ .minutes = 200 });
    try std.testing.expectEqualStrings("62% read  \u{b7}  3 h 20 min left", both);
}

test "the longest the hero's progress can be fits whole" {
    var buf: [progress_label_bytes_max]u8 = undefined;
    const longest = progress_label(&buf, 100, .{ .minutes = std.math.maxInt(u64) });
    const whole = "100% read  \u{b7}  307445734561825860 h 15 min left";
    try std.testing.expectEqualStrings(whole, longest);
    try std.testing.expectEqual(progress_label_bytes_max, longest.len);
}

/// The author, and the series when there is one: "Liu, Cixin  ·  Three-Body #2".
/// False when there's neither, and the line is empty.
fn draw_hero_byline(
    fonts: Fonts,
    page: Page,
    e: *const catalog.Entry,
    left_px: u32,
    author_y: i32,
    avail: f32,
) !bool {
    assert(left_px > margin + style.cover.hero_width);
    assert(author_y > hero_top);
    var byline_buf: [256]u8 = undefined;
    var series_buf: [160]u8 = undefined;
    var byline: []const u8 = e.author;
    if (catalog.series_label(&series_buf, e.*)) |series| {
        if (e.author.len == 0) {
            byline = series;
        } else {
            const both = .{ e.author, series };
            byline = std.fmt.bufPrint(&byline_buf, "{s}  \u{b7}  {s}", both) catch e.author;
        }
    }
    const left: f32 = @floatFromInt(left_px);
    try draw.clipped(fonts.small, page, left, author_y, byline, avail);
    fonts.small.fade(page, left_px, author_y, @intFromFloat(avail), style.faded);
    return byline.len > 0;
}

/// "Last read 3 days ago", and how long it was read here when known, in gray.
fn draw_hero_last_read(
    fonts: Fonts,
    page: Page,
    e: *const catalog.Entry,
    when: []const u8,
    left_px: u32,
    line_y: i32,
    avail: f32,
) !void {
    assert(when.len > 0);
    assert(line_y > hero_top);
    var time_buf: stats.Minutes = undefined;
    var line_buf: [96]u8 = undefined;
    var line: []const u8 = "";
    if (stats.reading_time(&time_buf, e.seconds_read)) |time| {
        const format = "Last read {s}  \u{b7}  read here for {s}";
        line = line_of(&line_buf, format, .{ when, time });
    } else {
        line = line_of(&line_buf, "Last read {s}", .{when});
    }
    const left: f32 = @floatFromInt(left_px);
    try draw.clipped(fonts.caption, page, left, line_y, line, avail);
    fonts.caption.fade(page, left_px, line_y, @intFromFloat(avail), style.faded);
}

fn draw_cell(
    pool: *covers.Pool,
    fonts: Fonts,
    page: Page,
    e: *catalog.Entry,
    coming: ?Coming,
    x: u32,
    y: u32,
) !void {
    assert(x >= margin);
    assert(y >= plain_grid_top);
    if (e.is_local()) assert(coming == null);
    try draw_cover(pool, fonts, page, e, x, y);
    const bar_y = y + style.cover.height + cell.bar_gap;
    const foot_y = y + style.cover.height;
    switch (e.availability) {
        .local => {
            if (e.in_progress()) {
                const bar_top = bar_y + cell.bar_drop;
                draw.progress_bar(page, x, bar_top, style.cover.width, e.percent, cell.bar_thick);
                try percent_badge(fonts.caption, page, x, foot_y, e.percent);
            }
            if (e.is_read()) tick_badge(page, x, y);
            if (e.series) |s| try series_badge(fonts.caption, page, x, y, s.index);
        },
        .cloud, .downloading => {
            page.tint(x, y, style.cover.width, style.cover.height, style.finished_cover);
            if (coming) |c| {
                try coming_badge(fonts.caption, page, x, foot_y, c);
            } else {
                cloud_badge(page, x, foot_y);
            }
        },
    }
    const title_y: i32 = @intCast(bar_y + cell_title_below);
    const left: f32 = @floatFromInt(x);
    const step = cell.title_step;
    const title_width: f32 = style.cover.width;
    _ = try draw.wrapped(fonts.caption, page, left, title_y, step, e.title, title_width, 1);
}

/// The status strip along the top of `page`, from `quick` as read now, drawn as a page is
/// shown.
pub fn draw_status(fonts: Fonts, page: Page, quick: *const quick_model.Quick) !void {
    assert(page.stride >= page.width);
    assert(status_height * page.stride <= page.buf.len);
    @memset(page.buf[0 .. status_height * page.stride], style.white);
    const w: f32 = @floatFromInt(page.width);
    const centre = status_height / 2;
    const baseline = fonts.caption.centred_on(centre);
    assert(baseline < status_height);
    comptime assert(centre > status_menu_rise);
    icons.menu(page, margin, centre - status_menu_rise);
    try draw.centered(fonts.caption, page, w / 2, baseline, quick.clock_time());
    try icons.status_cluster(
        page,
        fonts.caption,
        w - margin,
        centre,
        baseline,
        quick,
        icons.cluster_small,
    );
}

const longest_noun = "article";
/// How a heading says how many books there are, and the most that takes.
const heading_count_format = "{d} {s}{s}";
const heading_count_bytes_max = std.fmt.count(
    heading_count_format,
    .{ std.math.maxInt(u32), longest_noun, "s" },
);

/// A search's words as a heading says them, in quotation marks, and the most that takes:
/// the longest search typed, whole.
const quoted_format = "\u{201c}{s}\u{201d}";
const quoted_bytes_max = std.fmt.count(quoted_format, .{""}) + search.query_bytes_max;

/// What a heading in the hero's place says, as drawn (`heading_text`).
const HeadingText = struct {
    kicker: []const u8,
    headline: []const u8,
    /// Whether the headline is in quotation marks, as a search's words are.
    quoted: bool,
    /// The books shown.
    count: u32,
    /// What one of them is called.
    noun: []const u8 = "book",
    /// What its button says.
    button: []const u8,
};

/// In the hero's place: what the page shows, how many books there are, and a button.
fn draw_heading(fonts: Fonts, page: Page, heading: HeadingText) !void {
    assert(heading.headline.len > 0);
    assert(heading.button.len > 0);
    const left: f32 = margin;
    const avail: f32 = @floatFromInt(page.width - 2 * margin);
    try fonts.caption.draw(page, left, hero_top + hero_text.kicker_drop, heading.kicker);
    const kicker_y = hero_top + hero_text.kicker_drop;
    fonts.caption.fade(page, margin, kicker_y, @intFromFloat(avail), style.quiet);
    const headline_y = hero_top + search_head.query_drop;
    var quoted: [quoted_bytes_max]u8 = undefined;
    const headline = if (heading.quoted)
        line_of(&quoted, quoted_format, .{heading.headline})
    else
        heading.headline;
    try draw.clipped(fonts.hero, page, left, headline_y, headline, avail);
    var count: [heading_count_bytes_max]u8 = undefined;
    const plural = if (heading.count == 1) "" else "s";
    assert(heading.noun.len <= longest_noun.len);
    const books = line_of(&count, heading_count_format, .{ heading.count, heading.noun, plural });
    try fonts.small.draw(page, left, hero_top + search_head.count_drop, books);
    const label = heading.button;
    const w = try fonts.small.measure(label);
    const top: i32 = hero_top + search_head.button_drop;
    comptime assert(hero_top + search_head.button_drop + button_height <= hero_bottom);
    const pad = search_head.button_pad;
    button_outline(page, left, left + w + 2 * pad, top);
    const baseline = fonts.small.centred_baseline(top, button_height);
    try fonts.small.draw(page, left + pad, baseline, label);
}

/// Whether a choice's name `label` fits its part's `room` in the list, both in the bold of the
/// one in use and in the plain font of the rest.
fn list_label_fits(fonts: Fonts, label: []const u8, room: i32) !bool {
    assert(label.len > 0);
    const bold = try fonts.title.measure(label);
    const plain = try fonts.small.measure(label);
    const width: i32 = @intFromFloat(@ceil(@max(bold, plain)));
    assert(width > 0);
    return width <= room;
}

/// A round button in the tabs row whose top is `top`, centred at `cx`, `glyph` in it as
/// `icons.draw_white` takes one: outlined, or white on black while `on`.
fn round_button(page: Page, comptime cx: comptime_int, top: i32, on: bool, glyph: anytype) !void {
    comptime assert(cx - button_height / 2 >= margin);
    comptime assert(cx + button_height / 2 <= screen_width - margin);
    const cy_px = top + button_height / 2;
    const cy: f32 = @floatFromInt(cy_px);
    const r: f32 = button_height / 2;
    if (on) {
        page.pill(cx, cx, cy, r, style.black);
        try icons.draw_white(page, button_height, button_height, cx, cy_px, glyph);
    } else {
        button_outline(page, cx - r, cx + r, top);
        try glyph.draw(page, cx, cy);
    }
}

fn draw_tabs(page: Page, top: i32, filter: catalog.Filter, searching: bool) !void {
    assert(top == hero_tabs_top or top == plain_tabs_top);
    const cy: f32 = @floatFromInt(top + button_height / 2);
    const r: f32 = button_height / 2;
    try round_button(page, filter_cx, top, filter != .all, icons.Funnel{});
    try round_button(page, search_cx, top, searching, icons.Magnifier{ .scale = 0.8 });
    button_outline(page, stats_cx - r, stats_cx + r, top);
    icons.bar_chart(page, stats_cx, cy);
}

/// The books to draw: those on the page (`shown`), of the `count` let through, and the book
/// to continue on a page that draws it (`View.draws_hero`).
pub const Books = struct {
    shown: []catalog.Entry,
    hero: ?*catalog.Entry,
    count: u32,
    /// How long the hero has left at its own speed, or that it's still learning it.
    hero_time_left: catalog.TimeLeft = .none,
    /// How the download of each of `shown` is getting on, in their order: null for one nothing
    /// is known to be bringing.
    coming: [page_books_max]?Coming = @splat(null),
};

/// What the page says at its foot, between the grid and the pager: one thing at a time.
pub const Foot = union(enum) {
    none,
    /// Said once, of what was just done or found; never empty.
    line: []const u8,
    /// What's wrong with the device's syncs or downloads; never `.none`.
    problem: Problem,
};

/// What the notice of `problem` says.
fn problem_label(problem: Problem) []const u8 {
    return switch (problem) {
        .none => unreachable,
        .sync_failing => "Syncing isn't working",
        .downloads_stuck => "Downloads are stuck",
    };
}

/// The notice of `problem`, which a tap says more of, and its cross, which puts it away.
fn draw_problem(fonts: Fonts, page: Page, problem: Problem) !void {
    assert(problem != .none);
    const label = problem_label(problem);
    assert(try fonts.small.measure(label) <= problem_pill.label_width);
    button_outline(page, problem_pill.left, problem_pill.right, problem_pill.top);
    const baseline = fonts.small.centred_baseline(problem_pill.top, button_height);
    const label_x: f32 = problem_pill.left + problem_pill.label_pad;
    try fonts.small.draw(page, label_x, baseline, label);
    const cross_x = problem_pill.right - button_height / 2;
    draw.cross(page, cross_x, problem_pill.top + button_height / 2);
}

/// Which of the library's pages shows, and what's set over it.
pub const View = struct {
    /// Which page, from 0: the first has the hero's place.
    index: u32,
    filter: catalog.Filter,
    /// The search's words, empty for none.
    query: []const u8 = "",
    foot: Foot = .none,
    today: Day,
    /// What the Articles' heading says of the reading lists.
    lists: Lists = .{},
    /// The one reading list whose articles alone show, by name; empty for every article.
    list: []const u8 = "",

    /// What the first page has in the hero's place: null for the hero, when there is one.
    pub fn heading(v: View) ?Heading {
        if (!heads(v.filter, v.query)) return null;
        if (v.query.len > 0) {
            assert(v.filter != .hidden);
            return .{ .search = v.query };
        }
        return switch (v.filter) {
            .hidden => .hidden,
            .articles => .{ .articles = .{ .lists = v.lists, .list = v.list } },
            .all, .unread, .read, .downloaded => unreachable,
        };
    }

    /// Whether this page draws the hero: the first, without a heading in its place.
    pub fn draws_hero(v: View) bool {
        return v.index == 0 and v.heading() == null;
    }
};

/// Whether the first page shown with `filter`, searched for `query` (empty for none), has a
/// heading in the hero's place.
pub fn heads(filter: catalog.Filter, query: []const u8) bool {
    const by_filter = switch (filter) {
        .hidden, .articles => true,
        .all, .unread, .read, .downloaded => false,
    };
    return query.len > 0 or by_filter;
}

/// A heading in the hero's place: a search's results, by its words, the hidden books,
/// or the articles saved from the web, with what waits in the reading lists.
pub const Heading = union(enum) { search: []const u8, hidden, articles: Articles };

/// What the Articles' heading says: of the reading lists, and of which one alone, by
/// name, its articles shown; empty for every article.
pub const Articles = struct { lists: Lists, list: []const u8 };

/// What the Articles' heading says of the reading lists: how many items wait to be got, how
/// far getting them is, and whether the lists are being checked.
pub const Lists = struct {
    waiting: u32 = 0,
    getting: ?struct { done: u32, total: u32 } = null,
    checking: bool = false,
};

/// Draws library page `view` of `books` whole into `page`, its status strip left white for
/// `draw_status`.
pub fn render(pool: *covers.Pool, fonts: Fonts, page: Page, books: Books, view: View) !void {
    const index = view.index;
    const with_hero = index == 0;
    assert(books.shown.len <= grid_size(with_hero));
    assert(books.shown.len <= books.count);
    if (!view.draws_hero()) assert(books.hero == null);
    @memset(page.buf, style.white);
    if (with_hero) {
        if (view.heading()) |heading| {
            var button_buffer: [lists_button_bytes_max]u8 = undefined;
            try draw_heading(fonts, page, heading_text(heading, books, &button_buffer));
        }
    }
    if (books.hero) |h| try draw_hero(pool, fonts, page, h, books.hero_time_left, view.today);
    const searching = if (view.heading()) |heading| heading == .search else false;
    try draw_tabs(page, tabs_top(with_hero), view.filter, searching);

    const top: u32 = @intCast(grid_top(with_hero));
    for (books.shown, 0..) |*e, i| {
        const at = cell_origin(@intCast(i), with_hero);
        try draw_cell(pool, fonts, page, e, books.coming[i], at.x, at.y);
    }
    const has_books = books.count > 0 or books.hero != null;
    if (!has_books) {
        const empty = empty_text(view.heading());
        try fonts.small.draw(page, margin, @intCast(top + empty_drop), empty);
    }
    try footer.render(fonts, page, index, page_count(books.count));
    switch (view.foot) {
        .none => {},
        .line => |line| {
            assert(line.len > 0);
            try fonts.caption.draw(page, margin, message_baseline, line);
        },
        .problem => |problem| try draw_problem(fonts, page, problem),
    }
}

/// What an empty page says, under `heading` when one shows: why nothing is there.
fn empty_text(heading: ?Heading) []const u8 {
    const shown = heading orelse return "No books here yet.";
    return switch (shown) {
        .search => "No books match.",
        .hidden => "No hidden books.",
        .articles => "No articles yet.",
    };
}

/// What the Articles' button says while items are got, the longest it says, and its bytes.
const getting_format = "Getting {d} of {d}\u{2026}";
const lists_button_bytes_max = std.fmt.count(
    getting_format,
    .{ std.math.maxInt(u32), std.math.maxInt(u32) },
);

/// What `heading` says over `books`: what's shown, how many, and its button: the way
/// back to every book, or the Articles' to the reading lists, said in `button_buffer`.
fn heading_text(
    heading: Heading,
    books: Books,
    button_buffer: *[lists_button_bytes_max]u8,
) HeadingText {
    assert(books.hero == null);
    return switch (heading) {
        .search => |query| search: {
            assert(query.len > 0);
            assert(query.len <= search.query_bytes_max);
            break :search .{
                .kicker = "Search results",
                .headline = query,
                .quoted = true,
                .count = books.count,
                .button = "Clear search",
            };
        },
        .hidden => .{
            .kicker = "Hidden from this library",
            .headline = "Hidden books",
            .quoted = false,
            .count = books.count,
            .button = "Show all books",
        },
        .articles => |articles| .{
            .kicker = if (articles.list.len > 0) "Reading list" else "Saved from the web",
            .headline = if (articles.list.len > 0) articles.list else "Articles",
            .quoted = false,
            .count = books.count,
            .noun = "article",
            .button = lists_button(articles.lists, button_buffer),
        },
    };
}

/// What the Articles' button says of `lists`, in `buffer`: what a tap on it does, or
/// what it's doing.
fn lists_button(lists: Lists, buffer: *[lists_button_bytes_max]u8) []const u8 {
    if (lists.getting) |getting| {
        assert(getting.done < getting.total);
        return line_of(buffer, getting_format, .{ getting.done + 1, getting.total });
    }
    assert(lists.getting == null);
    if (lists.checking) return "Checking\u{2026}";
    if (lists.waiting > 0) return line_of(buffer, "Get {d} new", .{lists.waiting});
    return "Check for new";
}

/// Makes the hero's cover of `books`, if this page draws one, ready in `pool` for `render`:
/// true when it had to be made (`covers.Pool.prepare_hero`).
pub fn prepare_hero_cover(pool: *covers.Pool, fonts: Fonts, books: Books) bool {
    assert(books.shown.len <= books.count);
    const h = books.hero orelse return false;
    assert(h.is_local());
    return pool.prepare_hero(fonts, .of(h));
}

/// What a page was drawn from, all that `render` reads of its books and view: from two the
/// same, it draws the same, pixel for pixel.
pub const Drawn = struct {
    books_and_view: u64,

    pub fn same(a: *const Drawn, b: *const Drawn) bool {
        return a.books_and_view == b.books_and_view;
    }
};

/// The fields `drawn_as` adds of `Books` and of `View`: all of them.
const books_fields_added = 5;
const view_fields_added = 7;

/// What `render` draws from, given the same arguments.
pub fn drawn_as(books: Books, view: View) Drawn {
    assert(books.shown.len <= books.count);
    assert(books.shown.len <= page_books_max);
    if (!view.draws_hero()) assert(books.hero == null);
    comptime assert(@typeInfo(Books).@"struct".field_names.len == books_fields_added);
    comptime assert(@typeInfo(View).@"struct".field_names.len == view_fields_added);
    var h = digest.Hasher.init(0);
    digest.add(&h, view.index);
    digest.add(&h, view.filter);
    digest.add(&h, view.query);
    digest.add(&h, view.foot);
    if (view.heading()) |heading| {
        if (heading == .articles) {
            digest.add(&h, view.lists);
            digest.add(&h, view.list);
        }
    }
    if (books.hero != null) digest.add(&h, view.today);
    digest.add(&h, books.count);
    digest.add(&h, books.hero_time_left);
    digest.add(&h, books.hero != null);
    if (books.hero) |hero| digest.add(&h, hero.*);
    for (books.shown, books.coming[0..books.shown.len]) |*e, coming| {
        digest.add(&h, e.*);
        digest.add(&h, coming);
    }
    return .{ .books_and_view = h.final() };
}

/// The middle of the `slot`th cover on a page.
fn test_book(slot: u32, hero: bool) [2]i32 {
    const at = cell_origin(slot, hero);
    return .{ @intCast(at.x + style.cover.width / 2), @intCast(at.y + style.cover.height / 2) };
}
const test_filter_x = filter_cx;
fn test_tabs_y(hero: bool) i32 {
    return tabs_top(hero) + tabs_height / 2;
}
const test_pager_y = (footer.top + footer.bottom) / 2;
const test_prev_x = draw.Pager.prev_left + 1;
const test_next_x = draw.Pager.next_left + 1;
const test_hero_x = margin + style.cover.hero_width;
const test_hero_y = (hero_top + hero_bottom) / 2;
const test_dots_x = screen_width - margin - 1;
/// More books than fill the first page.
const test_books = 79;

test "the current book stays on page one of every view" {
    try std.testing.expectEqual(Hit.hero, hit(test_hero_x, test_hero_y, 0, test_books, false));
    for ([_]u32{ 0, columns - 1, grid_size(true) - 1 }) |slot| {
        const at = test_book(slot, true);
        try std.testing.expectEqual(Hit{ .book = slot }, hit(at[0], at[1], 0, test_books, false));
    }
}

test "later pages lead on from page one's last book" {
    const first = test_book(0, false);
    const first_index = grid_size(true);
    const expected: Hit = .{ .book = first_index };
    try std.testing.expectEqual(expected, hit(first[0], first[1], 1, test_books, false));
    const last_slot = grid_size(false) - 1;
    const last = test_book(last_slot, false);
    const last_hit: Hit = .{ .book = first_index + last_slot };
    try std.testing.expectEqual(last_hit, hit(last[0], last[1], 1, test_books, false));
}

test "every control's place is a tap on it" {
    const two_pages = grid_size(true) + grid_size(false);
    const last_on_page = grid_size(true) - 1;
    const controls = [_]Hit{
        .hero,   .hero_dots, .prev,          .next,   .menu,           .battery,
        .search, .stats,     .{ .book = 0 }, .filter, .heading_button, .{ .book = last_on_page },
    };
    for (controls) |h| {
        const p = place(h);
        const searching = h == .heading_button;
        try std.testing.expectEqual(h, hit(p.x, p.y, 0, two_pages, searching));
    }
}

test "the notice of a problem takes its own taps, a fingertip tall, and leaves the rest theirs" {
    const words = place(.problem);
    const close = place(.problem_close);
    try std.testing.expectEqual(@as(?Hit, .problem), problem_hit(words.x, words.y));
    try std.testing.expectEqual(@as(?Hit, .problem_close), problem_hit(close.x, close.y));
    const taps_foot = footer.top - 1;
    for ([_]i32{ taps_foot, footer.top - style.fingertip }) |y| {
        try std.testing.expectEqual(@as(?Hit, .problem), problem_hit(problem_pill.left, y));
        const last = problem_pill.right - 1;
        try std.testing.expectEqual(@as(?Hit, .problem_close), problem_hit(last, y));
        const cross_end = last - style.fingertip;
        try std.testing.expectEqual(@as(?Hit, .problem), problem_hit(cross_end, y));
        try std.testing.expectEqual(@as(?Hit, null), problem_hit(problem_pill.left - 1, y));
        try std.testing.expectEqual(@as(?Hit, null), problem_hit(problem_pill.right, y));
    }
    try std.testing.expectEqual(@as(?Hit, null), problem_hit(words.x, footer.top));
}

test "the notice of a problem leaves the titles over it their taps, on either kind of page" {
    const words = place(.problem);
    for ([_]bool{ true, false }) |hero| {
        const at = cell_origin(grid_size(hero) - 1, hero);
        const title_y: i32 = @intCast(at.y + style.cover.height + cell.bar_gap + cell_title_below);
        try std.testing.expectEqual(@as(?Hit, null), problem_hit(words.x, title_y));
    }
}

test "a notice of either problem fits its pill, and the titles over it hang clear of it" {
    var test_fonts: covers.TestFonts = undefined;
    try test_fonts.init();
    const fonts = test_fonts.fonts();
    for ([_]Problem{ .sync_failing, .downloads_stuck }) |problem| {
        const width = try fonts.small.measure(problem_label(problem));
        try std.testing.expect(width <= problem_pill.label_width);
    }
    const titles = @max(
        last_titles(hero_grid_top, hero_rows),
        last_titles(plain_grid_top, plain_rows),
    );
    try std.testing.expect(titles + fonts.caption.descent < problem_pill.top);
}

test "the list offers the filters the family has and every order, each row a tap on it" {
    const every: Offers = .{
        .has = .full,
        .device_word = "Kindle",
        .store_library = "Amazon library",
        .home_name = "Kindle",
    };
    const plain: Offers = .{
        .has = .empty,
        .device_word = "reader",
        .store_library = "",
        .home_name = "",
    };
    const all = std.enums.values(catalog.Filter);
    try std.testing.expectEqualSlices(catalog.Filter, all, filters_offered(every));
    const without_store = [_]catalog.Filter{ .all, .unread, .read, .articles, .hidden };
    try std.testing.expectEqualSlices(catalog.Filter, &without_store, filters_offered(plain));
    const unoffered = list_place(plain, .{ .filter = .downloaded });
    try std.testing.expectEqual(@as(?style.Point, null), unoffered);
    for (all) |f| {
        const p = list_place(every, .{ .filter = f }).?;
        const tap: ?ListTap = .{ .choice = .{ .filter = f } };
        try std.testing.expectEqual(tap, list_hit(every, true, .show, p.x, p.y));
    }
    for (std.enums.values(catalog.Order)) |o| {
        const p = list_place(plain, .{ .order = o }).?;
        const tap: ?ListTap = .{ .choice = .{ .order = o } };
        try std.testing.expectEqual(tap, list_hit(plain, true, .sort, p.x, p.y));
    }
}

test "a tap on the list's tabs is on them, and one off its box on nothing" {
    const every: Offers = .{
        .has = .full,
        .device_word = "Kindle",
        .store_library = "Amazon library",
        .home_name = "Kindle",
    };
    for (parts) |part| {
        const p = tab_place(every, part);
        const tab: ?ListTap = .{ .tab = part };
        try std.testing.expectEqual(tab, list_hit(every, true, .show, p.x, p.y));
    }
    const box = list_rect(every, true);
    const right: i32 = @intCast(box.x + box.w);
    const middle: i32 = @intCast(box.y + box.h / 2);
    try std.testing.expectEqual(@as(?ListTap, null), list_hit(every, true, .show, right, middle));
    const later = list_rect(every, false);
    try std.testing.expect(later.y < box.y);
    try std.testing.expect(later.y + later.h <= footer.top);
}

test "every choice's name fits its part of the list" {
    var test_fonts: covers.TestFonts = undefined;
    try test_fonts.init();
    const fonts = test_fonts.fonts();
    for (std.enums.values(catalog.Filter)) |f| {
        try std.testing.expect(try list_label_fits(fonts, f.label(), Part.show.room()));
    }
    for (std.enums.values(catalog.Order)) |o| {
        try std.testing.expect(try list_label_fits(fonts, o.label(), Part.sort.room()));
    }
}

test "header and footer controls" {
    try std.testing.expectEqual(Hit.menu, hit(margin, status_height / 2, 0, test_books, false));
    const y = test_tabs_y(true);
    try std.testing.expectEqual(Hit.filter, hit(test_filter_x, y, 0, test_books, false));
    const past_stats_x = stats_cx + button_reach + 1;
    try std.testing.expectEqual(Hit.none, hit(past_stats_x, y, 0, test_books, false));
    try std.testing.expectEqual(Hit.prev, hit(test_prev_x, test_pager_y, 0, test_books, false));
    try std.testing.expectEqual(Hit.next, hit(test_next_x, test_pager_y, 0, test_books, false));
}

test "a tap on the empty place beside the only book does nothing" {
    const second = test_book(1, true);
    try std.testing.expectEqual(Hit.none, hit(second[0], second[1], 0, 1, false));
}

test "page count follows the layout" {
    const one = grid_size(true);
    const later = grid_size(false);
    try std.testing.expectEqual(@as(u32, 1), page_count(0));
    try std.testing.expectEqual(@as(u32, 1), page_count(one));
    try std.testing.expectEqual(@as(u32, 2), page_count(one + 1));
    try std.testing.expectEqual(@as(u32, 2), page_count(one + later));
    try std.testing.expectEqual(@as(u32, 3), page_count(one + later + 1));
}

test "search button sits beside the filter, and the search takes the hero's place" {
    const y = test_tabs_y(true);
    try std.testing.expectEqual(Hit.search, hit(search_cx, y, 0, test_books, false));
    const past_filter_x = filter_cx + button_reach + 1;
    try std.testing.expectEqual(Hit.none, hit(past_filter_x, y, 0, test_books, false));
    try std.testing.expectEqual(Hit.stats, hit(stats_cx, y, 0, test_books, false));
    const search_edge = search_cx + button_reach;
    try std.testing.expectEqual(Hit.search, hit(search_edge, y, 0, test_books, false));
    try std.testing.expectEqual(Hit.stats, hit(stats_cx - button_reach, y, 0, test_books, false));
    const later_y = test_tabs_y(false);
    try std.testing.expectEqual(Hit.search, hit(search_cx, later_y, 1, test_books, false));
    try std.testing.expect(2 * button_reach >= style.fingertip);
    const cleared = hit(test_hero_x, test_hero_y, 0, test_books, true);
    try std.testing.expectEqual(Hit.heading_button, cleared);
}

test "a book's title is part of the book, and the hero keeps its dots" {
    const at = cell_origin(0, true);
    const title_y: i32 = @intCast(at.y + style.cover.height + cell.bar_gap + cell_title_below);
    const left_x: i32 = @intCast(at.x);
    try std.testing.expectEqual(Hit{ .book = 0 }, hit(left_x, title_y, 0, test_books, false));
    const dots_y = hero_top + hero_text.dots_drop;
    try std.testing.expectEqual(Hit.hero_dots, hit(test_dots_x, dots_y, 0, test_books, false));
    const top_hit = hit(test_dots_x, status_height, 0, test_books, false);
    try std.testing.expectEqual(Hit.hero_dots, top_hit);
    const foot_hit = hit(test_dots_x, hero_dots_bottom - 1, 0, test_books, false);
    try std.testing.expectEqual(Hit.hero_dots, foot_hit);
    const under = hit(test_dots_x, hero_dots_bottom, 0, test_books, false);
    try std.testing.expectEqual(Hit.hero, under);
}

test "on page one the tabs row takes taps from the hero's place down to the grid" {
    const all: Hit = .filter;
    const x = test_filter_x;
    try std.testing.expectEqual(all, hit(x, hero_bottom, 0, test_books, false));
    try std.testing.expectEqual(all, hit(x, hero_grid_top - 1, 0, test_books, false));
    try std.testing.expectEqual(Hit.stats, hit(stats_cx, hero_grid_top - 1, 0, test_books, false));
    const first = cell_origin(0, true);
    const first_x: i32 = @intCast(first.x);
    const grid_hit = hit(first_x, hero_grid_top, 0, test_books, false);
    try std.testing.expectEqual(Hit{ .book = 0 }, grid_hit);
}

test "on a later page the tabs row takes taps from the status strip down to the grid" {
    const all: Hit = .filter;
    const x = test_filter_x;
    try std.testing.expectEqual(all, hit(x, status_height, 1, test_books, false));
    try std.testing.expectEqual(all, hit(x, plain_grid_top - 1, 1, test_books, false));
    try std.testing.expectEqual(Hit.menu, hit(margin, status_height - 1, 1, test_books, false));
}

test "the filter's circle takes taps from side to side, and a fingertip's reach round it" {
    const all: Hit = .filter;
    const y = test_tabs_y(true);
    try std.testing.expectEqual(all, hit(filter_left, y, 0, test_books, false));
    try std.testing.expectEqual(all, hit(filter_right, y, 0, test_books, false));
    try std.testing.expectEqual(all, hit(filter_cx - button_reach, y, 0, test_books, false));
    const off_left = filter_cx - button_reach - 1;
    try std.testing.expectEqual(Hit.none, hit(off_left, y, 0, test_books, false));
}

test "a tap between two covers goes to the nearer, and past the grid's sides to none" {
    const first = cell_origin(0, true);
    const left: i32 = @intCast(first.x);
    const y: i32 = @intCast(first.y + style.cover.height / 2);
    const right_edge = left + style.cover.width;
    const half_gap = gutter / 2;
    try std.testing.expectEqual(Hit{ .book = 0 }, hit(right_edge + half_gap - 1, y, 0, 9, false));
    try std.testing.expectEqual(Hit{ .book = 1 }, hit(right_edge + half_gap, y, 0, 9, false));
    try std.testing.expectEqual(Hit{ .book = 0 }, hit(left - half_gap, y, 0, 9, false));
    try std.testing.expectEqual(Hit.none, hit(left - half_gap - 1, y, 0, 9, false));
    const grid_right = left + columns * cell_step - gutter;
    const last: Hit = .{ .book = columns - 1 };
    try std.testing.expectEqual(last, hit(grid_right + half_gap - 1, y, 0, 9, false));
    try std.testing.expectEqual(Hit.none, hit(grid_right + half_gap, y, 0, 9, false));
}

/// What the tests of `Drawn` start from: one book, on a page without the hero.
const TestPage = struct {
    entries: [1]catalog.Entry = .{.{
        .path = "/no/such/book.epub",
        .title = "A Test Title",
        .author = "A Test Author",
        .percent = 10,
        .last = 0,
        .thumbnail = "/no/such/cover",
        .cover = .saved,
    }},
    view: View = .{ .index = 1, .filter = .all, .today = .of(std.time.s_per_day, 0) },

    fn books(t: *TestPage) Books {
        return .{ .shown = &t.entries, .hero = null, .count = t.entries.len };
    }

    fn drawn(t: *TestPage) Drawn {
        return drawn_as(t.books(), t.view);
    }

    fn books_with_hero(t: *TestPage) Books {
        var with_hero = t.books();
        with_hero.hero = &t.entries[0];
        return with_hero;
    }
};

test "a page without the hero is the same drawing the next day" {
    var t: TestPage = .{};
    const drawn = t.drawn();
    try std.testing.expect(drawn.same(&t.drawn()));
    t.view.today = .of(2 * std.time.s_per_day, 0);
    try std.testing.expect(drawn.same(&t.drawn()));
}

test "a page with another foot or filter is another drawing" {
    var t: TestPage = .{};
    const drawn = t.drawn();
    t.view.foot = .{ .line = "Said once" };
    try std.testing.expect(!drawn.same(&t.drawn()));
    t.view.foot = .{ .problem = .sync_failing };
    const failing = t.drawn();
    try std.testing.expect(!drawn.same(&failing));
    t.view.foot = .{ .problem = .downloads_stuck };
    try std.testing.expect(!failing.same(&t.drawn()));
    t.view.foot = .none;
    t.view.filter = .unread;
    try std.testing.expect(!drawn.same(&t.drawn()));
}

test "what waits in the reading lists changes the articles' pages alone" {
    var t: TestPage = .{};
    const books_page = t.drawn();
    t.view.lists.waiting = 1;
    try std.testing.expect(books_page.same(&t.drawn()));
    t.view.index = 0;
    t.view.filter = .articles;
    const one_waits = t.drawn();
    t.view.lists.waiting = 2;
    try std.testing.expect(!one_waits.same(&t.drawn()));
    const every_article = t.drawn();
    t.view.list = "A List";
    try std.testing.expect(!every_article.same(&t.drawn()));
}

test "a page with a book read on, hidden or its download moved on is another drawing" {
    var t: TestPage = .{};
    const drawn = t.drawn();
    t.entries[0].percent += 1;
    try std.testing.expect(!drawn.same(&t.drawn()));
    t.entries[0].percent -= 1;
    t.entries[0].hidden = true;
    try std.testing.expect(!drawn.same(&t.drawn()));
    t.entries[0].hidden = false;
    try std.testing.expect(drawn.same(&t.drawn()));
    var books = t.books();
    books.coming[0] = .waiting;
    const waiting = drawn_as(books, t.view);
    try std.testing.expect(!drawn.same(&waiting));
    books.coming[0] = .failed;
    try std.testing.expect(!waiting.same(&drawn_as(books, t.view)));
}

test "a page is the same drawing whether the pool keeps its covers, not with a picture gone" {
    var kept: covers.TestPool = undefined;
    try kept.init();
    defer kept.deinit();
    var t: TestPage = .{};
    const drawn = t.drawn();
    _ = try kept.pool.grid_cover(kept.fonts(), .of(&t.entries[0]));
    try std.testing.expect(drawn.same(&t.drawn()));
    kept.pool.clear();
    try std.testing.expect(drawn.same(&t.drawn()));
    t.entries[0].cover = .none;
    try std.testing.expect(!drawn.same(&t.drawn()));
}

test "the hero's page is another drawing the next day, and the same later that day" {
    var t: TestPage = .{};
    t.view.index = 0;
    const heroed = drawn_as(t.books_with_hero(), t.view);
    try std.testing.expect(!heroed.same(&t.drawn()));
    const day = std.time.s_per_day;
    t.view.today = .of(day + day / 2, 0);
    try std.testing.expect(heroed.same(&drawn_as(t.books_with_hero(), t.view)));
    t.view.today = .of(2 * day, 0);
    try std.testing.expect(!heroed.same(&drawn_as(t.books_with_hero(), t.view)));
}

test "the hero's cover is made ready once, the page the same drawing before and after" {
    var kept: covers.TestPool = undefined;
    try kept.init();
    defer kept.deinit();
    var t: TestPage = .{};
    t.view.index = 0;
    const books = t.books_with_hero();
    const heroed = drawn_as(books, t.view);
    try std.testing.expect(!prepare_hero_cover(&kept.pool, kept.fonts(), t.books()));
    try std.testing.expect(prepare_hero_cover(&kept.pool, kept.fonts(), books));
    try std.testing.expect(!prepare_hero_cover(&kept.pool, kept.fonts(), books));
    try std.testing.expect(heroed.same(&drawn_as(books, t.view)));
}

test "a day starts at local midnight by the offset read, and moves with daylight saving" {
    const late = 3 * std.time.s_per_day - std.time.s_per_hour / 2;
    const utc: Day = .of(late, 0);
    try std.testing.expectEqual(@as(u64, 2 * std.time.s_per_day), utc.start_unix);
    const summer: Day = .of(late, std.time.s_per_hour);
    const local_midnight = 3 * std.time.s_per_day - std.time.s_per_hour;
    try std.testing.expectEqual(@as(u64, local_midnight), summer.start_unix);
    try std.testing.expect(summer.start_unix > utc.start_unix);
}

test "only the first page without a heading draws the hero" {
    const today: Day = .of(std.time.s_per_day, 0);
    const first: View = .{ .index = 0, .filter = .all, .today = today };
    try std.testing.expect(first.draws_hero());
    try std.testing.expectEqual(@as(?Heading, null), first.heading());
    var later = first;
    later.index = 1;
    try std.testing.expect(!later.draws_hero());
    var searched = first;
    searched.query = "words";
    try std.testing.expect(!searched.draws_hero());
    try std.testing.expectEqualStrings("words", searched.heading().?.search);
    var hidden = first;
    hidden.filter = .hidden;
    try std.testing.expect(!hidden.draws_hero());
    try std.testing.expect(hidden.heading().? == .hidden);
}

test "a day starts at local midnight, east of UTC and west" {
    const day = std.time.s_per_day;
    const hour = std.time.s_per_hour;
    const noon = 20 * day + 12 * hour;
    try std.testing.expectEqual(@as(u64, 20 * day), Day.of(noon, 0).start_unix);
    try std.testing.expectEqual(@as(u64, 20 * day - hour), Day.of(noon, hour).start_unix);
    const late = 20 * day + 23 * hour + hour / 2;
    try std.testing.expectEqual(@as(u64, 21 * day - hour), Day.of(late, hour).start_unix);
    try std.testing.expectEqual(@as(u64, 20 * day + hour), Day.of(noon, -hour).start_unix);
}
