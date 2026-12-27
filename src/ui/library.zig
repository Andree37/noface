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
const memory = @import("../base/memory.zig");
const search = @import("../model/search.zig");
const Problem = @import("../model/sync_health.zig").Problem;
const offers_model = @import("../model/offers.zig");
const Offers = offers_model.Offers;
const Feature = offers_model.Feature;

const margin = style.margin;
const whole_percent = 100; // A book read through
const screen_width = style.screen_width;
/// The grid: as many covers as fit across between the margins with a gap of at least
/// `gutter_least` between each two, and what's left over shared out between the gaps,
/// so the grid always reaches from margin to margin, without room for one more cover
/// left over at its side.
const grid_width = screen_width - 2 * margin;
const gutter_least = style.space.roomy;
const columns = (grid_width + gutter_least) / (style.cover.width + gutter_least);
const gutter = (grid_width - columns * style.cover.width) / (columns - 1);
const cell_step = style.cover.width + gutter;
/// A cover, its bar and its title under it, and a gap before the next row.
const row_height = style.cover.height + style.space.wide + cell_title_below;
const cell_title_below = style.space.roomy; // From the bar under a cover to its title's baseline
/// A grid cell's parts: the bar's gap under its cover and its drop and thickness, and
/// the title's line step.
const cell = struct {
    const bar_gap = style.space.tiny;
    const bar_drop = style.stroke;
    const bar_thick = style.space.tiny;
    const title_step = style.space.roomy;
};
pub const status_height = style.status_height;

// Page one always leads with the current book, on every tab and sort: under the status
// strip, the hero's place, then the tabs row, then the grid; later pages start with the
// tabs row. The grid takes as many rows as fit above the notice over the pager.
const hero_gap = style.space.snug; // Above the hero, and between its place and the tabs row
const hero_pad_below = style.space.roomy; // Under the hero's cover, inside its place
const hero_top = status_height + hero_gap;
const hero_bottom = hero_top + style.cover.hero_height + hero_pad_below;
const hero_tabs_top = hero_bottom + hero_gap;
const plain_tabs_gap = style.space.hair; // Above the tabs row on later pages
const plain_tabs_top = status_height + plain_tabs_gap;
const tabs_height = style.space.snug + style.space.wider;
const grid_gap = style.space.medium; // Between the tabs row and the grid
const hero_grid_top = hero_tabs_top + tabs_height + grid_gap;
const plain_grid_top = plain_tabs_top + tabs_height + grid_gap;
const hero_rows = (message_baseline - hero_grid_top) / row_height;
const plain_rows = (message_baseline - plain_grid_top) / row_height;
/// The most books a page shows: a page without the hero, whole.
pub const page_books_max: u32 = plain_rows * columns;
const hero_title_lines = 3;
const hero_title_step = style.space.wider;
/// The column of text beside the hero's cover, down from the hero's top unless said:
/// its gap from the cover, the "Continue reading" line (its fade stopping short of the
/// dots), the dots, the title, the author's rise above the title's next line, the line
/// under the author, and the progress bar's rise from the cover's foot, its clearance
/// and the percent under it. The quiet lines are faded over their own line.
const hero_text = struct {
    const gap = style.space.wide;
    const kicker_drop = style.space.roomy;
    const kicker_clear = style.space.tiny + style.space.roomy;
    const dots_inset = style.space.tiny;
    const dots_drop = style.space.medium;
    const title_drop = style.space.band;
    const author_rise = style.space.small;
    const line_step = style.space.wide;
    const bar_rise = style.space.tiny + style.space.roomy;
    const bar_clear = style.space.medium;
    const bar_thick = style.space.small;
    const percent_drop = style.space.snug + style.space.medium;
};
/// The hero's dots take a fingertip's taps in from the right margin, near its top: down
/// to this far under the hero's top.
const hero_dots_left = screen_width - margin - style.fingertip;
const hero_dots_reach_below = style.space.band;
const hero_dots_bottom = hero_top + hero_dots_reach_below;
/// A notice's baseline, between the grid and the pager.
const message_above_pager = style.space.roomy;
const empty_drop = style.space.wider; // "No books here yet.", under the grid's top
const message_baseline = footer.top - message_above_pager;
/// The notice that something is wrong with the device's syncs or downloads, in the same
/// place: a pill as tall as the tabs row's buttons, over the pager's middle, its words and
/// then its cross. It stands on the pager's band, the furthest from the titles over it, and
/// takes taps a fingertip tall up from there, over the foot of the last row's place, under
/// its titles.
const problem_pill = struct {
    const width = 2 * style.button_width;
    const left = (screen_width - width) / 2;
    const right = left + width;
    const top = footer.top - button_height;
    const taps_top = footer.top - style.fingertip;
    const close_left = right - style.fingertip; // The cross's taps, to its right end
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
const status_menu_rise = style.space.small; // The menu's lines' top over it
const battery_reach = style.button_width; // And the battery this far from the right edge

// Filter, search and stats: round buttons a circle across the tabs row, an icon
// in each, taking taps a fingertip across, past the circle either side
const button_top = 0;
const button_height = tabs_height;
/// Taps this far either side of a round button's centre: a fingertip across.
const button_reach = style.space.wide;

/// The round filter button, first in the row at the margin, filled while a filter other
/// than All shows: it opens the list of what to show and how to sort (`list_rect`).
const filter_left = margin;
const filter_right = filter_left + button_height;
const filter_cx = filter_left + button_height / 2;

/// The list the filter's button drops: a rounded box from the margin, its gap under the
/// button, of two parts, what to show and what to sort by, one shown at a time under
/// their tabs, a row a fingertip tall across its top, the part shown marked as a choice
/// in use is; inside a pad at its top and foot, a row a fingertip tall for each choice.
/// The list takes as many rows as fit under the first page's button above the pager, so
/// it's the same under every page's; a part takes as few columns as those rows let, its
/// choices shared out evenly between them, and the box is as wide and tall as its larger
/// part, so it never changes size between them. Each name stands its pad in from its
/// column's side, in its part's room, a step of the scale its longest name fits, bold as
/// the one in use is (drawing checks it, measured), and as much pad after it.
const list_gap = style.space.snug;
const list_pad = style.space.small;
const list_tabs = style.fingertip; // The tabs' row
const list_row = style.fingertip;
const list_label_pad = style.space.wide;
/// The line under the choice in use, in the list: down from its name's baseline.
const choice_underline_below = style.space.small;
/// A heading in the hero's place (a search's, the hidden books'), down from its top:
/// the headline, the count, and the button back to all books, its label's room either
/// side.
const search_head = struct {
    const query_drop = style.space.tall;
    const count_drop = style.space.wide + style.space.tall;
    const button_drop = style.space.band + style.space.tall;
    const button_pad = style.space.roomy;
};

const footer = draw.bottom_pager;

/// The day a page is drawn on, in local time: all a page says of when (the hero's "last
/// read", in calendar days), so a page drawn in the morning is the same that evening.
/// The clock in the status strip is drawn apart, as the page is shown (`draw_status`).
pub const Day = struct {
    start_unix: u64, // Its first second, as the device's clock counts
    utc_offset: i64, // Seconds east of UTC, where its days start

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
    problem, // The notice that something is wrong (`Foot.problem`)
    problem_close, // Its cross
};

// The round search button, a clear gap right of the filter button
const search_gap = style.space.roomy;
const search_cx = filter_right + search_gap + button_height / 2;
// The round stats button, beside search, their taps just short of meeting
const stats_cx = search_cx + 2 * button_reach + style.space.hair;

comptime {
    // The grid's columns between the margins, reaching both: no more than a pixel a gap
    // left over at its side, not a cover's width, nor a gap's
    assert(columns > 1);
    assert(gutter >= gutter_least);
    assert(margin + columns * cell_step - gutter <= style.screen_width - margin);
    assert(grid_width - (columns * cell_step - gutter) < columns);
    // A cover, its progress bar and its title fit in a row
    assert(style.cover.height + cell.bar_gap + cell_title_below < row_height);
    // The strips, top to bottom, with page one's hero above its tabs
    assert(status_height <= plain_tabs_top);
    assert(status_height <= hero_top);
    assert(hero_top + style.cover.hero_height <= hero_bottom);
    assert(hero_bottom <= hero_tabs_top);
    assert(hero_tabs_top + tabs_height <= hero_grid_top);
    assert(plain_tabs_top + tabs_height <= plain_grid_top);
    // Both grids end above the notice, which is above the pager
    assert(hero_grid_top + hero_rows * row_height < message_baseline);
    assert(plain_grid_top + plain_rows * row_height < message_baseline);
    assert(message_baseline < footer.top);
    assert(footer.bottom <= style.screen_height);
    // The notice of a problem, and its taps, are clear of the titles over it on every page,
    // of the pager under it, and of the screen's sides
    for ([_]comptime_int{
        last_titles(hero_grid_top, hero_rows),
        last_titles(plain_grid_top, plain_rows),
    }) |titles| {
        assert(titles < problem_pill.taps_top);
        assert(titles + style.space.snug <= problem_pill.top); // Their letters' feet too
    }
    assert(problem_pill.taps_top <= problem_pill.top);
    assert(problem_pill.left >= margin);
    assert(problem_pill.close_left - problem_pill.left >= style.fingertip);
    assert(button_height / 2 > draw.cross_arm); // The cross inside its round end
    // Each round button takes taps a fingertip across, its whole circle among them;
    // the filter's at the margin, then search and stats, their taps apart
    assert(2 * button_reach >= style.fingertip);
    assert(2 * button_reach >= button_height);
    assert(filter_right - filter_left == button_height);
    assert(filter_cx + button_reach < search_cx - button_reach);
    assert(filter_right < search_cx - button_height / 2);
    assert(search_cx + button_reach < stats_cx - button_reach);
    // The row fits the narrowest screen
    assert(stats_cx + button_reach <= screen_width - margin);
    // The hero's dots are drawn where they take taps, a fingertip tall
    assert(style.screen_width - margin - hero_text.dots_inset >= hero_dots_left);
    assert(hero_top + hero_text.dots_drop < hero_dots_bottom);
    assert(hero_dots_bottom - status_height >= style.fingertip);
    assert(margin < menu_right);
    // The tabs row takes taps a fingertip tall and more, across the gaps around it
    assert(hero_grid_top - hero_bottom >= style.fingertip);
    assert(plain_grid_top - status_height >= style.fingertip);
    // The list hangs from the margin under the filter's button, each row a fingertip
    // tall, with room for the tabs and three rows at least under the hero's button above
    // the pager (list_rect checks each family's fits, across too)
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
    const later = books - grid_size(true); // On the pages after the first
    const result = 1 + div_ceil(u32, later, grid_size(false));
    // The last page holds the last book, and the page after it would hold none
    assert(first_book(result - 1) < books);
    assert(first_book(result) >= books);
    return result;
}

/// Where the tabs row takes taps: from what's over it (the hero's place, or the status
/// strip) down to the grid, more than the pills drawn, so a tap just off one still counts.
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

/// What a tap lands on of the notice of a problem, on a page that shows one, whatever is
/// under it: null for a tap off it.
pub fn problem_hit(x: i32, y: i32) ?Hit {
    if (y < problem_pill.taps_top or y >= footer.top) return null;
    if (x < problem_pill.left or x >= problem_pill.right) return null;
    return if (x < problem_pill.close_left) .problem else .problem_close;
}

/// What a tap on this library page lands on, its notice of a problem apart
/// (`problem_hit`). While `headed`, the hero's place holds a
/// heading (a search's, or the hidden books'), and tapping it goes back to all books.
pub fn hit(x: i32, y: i32, page: u32, books: u32, headed: bool) Hit {
    const hero = page == 0;
    if (y < status_height) {
        if (x < menu_right) return .menu;
        // The battery and its percent, with room for a fingertip
        if (x >= style.screen_width - battery_reach) return .battery;
        return .none;
    }
    // The hero's place takes taps from the status strip down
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
    // Each cover takes taps to the middle of the gap either side of it, and no further
    // than that past the first's left and the last's right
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
    // A book's actions come from pressing and holding it, so the whole cell is the book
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

/// What a filter needs the family to offer: telling the store's books in the cloud from
/// those on the device is a store's. Any book is hidden on any device.
fn filter_needs(f: catalog.Filter) ?Feature {
    return switch (f) {
        .all, .unread, .read, .articles, .hidden => null,
        .downloaded => .store,
    };
}

/// The most filters a family offers: every one.
const filters_most: u32 = std.enums.values(catalog.Filter).len;

/// The filters the list offers, of those the family `offers` has, in their order.
pub fn filters_offered(comptime offers: Offers) []const catalog.Filter {
    const offered = comptime offered: {
        // Asked of every place in the list worked out at compile time, each its own turns
        @setEvalBranchQuota(100_000);
        var list: []const catalog.Filter = &.{};
        for (std.enums.values(catalog.Filter)) |f| {
            const needed = filter_needs(f);
            if (needed == null or offers.has.contains(needed.?)) list = list ++ .{f};
        }
        break :offered list[0..list.len].*;
    };
    comptime assert(offered.len > 0); // Every family offers All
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

/// The choices part `part` offers, of those the family `offers` has: every order sorts
/// on any device.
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
    const result = tabs_top(hero) + button_top + button_height + list_gap;
    assert(result > tabs_top(hero));
    return result;
}

/// The rows the list takes: as many as fit under the first page's button, its tightest,
/// above the pager, below the headings, inside the pads.
const list_rows: u32 = @divTrunc(
    footer.top - list_top(true) - 2 * list_pad - list_tabs,
    list_row,
);

/// How many columns a part of `count` choices takes, and how many rows each.
fn part_columns(count: u32) u32 {
    assert(count > 0);
    const result = div_ceil(u32, count, list_rows);
    assert(result * list_rows >= count);
    return result;
}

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

/// The list's size with the choices the family `offers`: its wider part's columns
/// across, at least its tabs', and its longest column down, under the tabs, inside the
/// pads.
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
    // Across the screen between the margins, and above the pager under either button
    assert(filter_left + width <= screen_width - margin);
    assert(list_top(true) + height <= footer.top);
    return .{ .w = @intCast(width), .h = @intCast(height) };
}

/// Where tab `part` takes taps and is drawn, across the list's top: each its part's
/// column wide, side by side, under the button of the page with the hero or one without.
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
    assert(list_rect(offers, hero).joined(r).w == list_rect(offers, hero).w); // Inside, across
    assert(r.h >= style.fingertip);
    return r;
}

/// The list's box, with the choices the family `offers`, under the button of the page
/// with the hero or one without: what it's drawn in, and shown.
pub fn list_rect(comptime offers: Offers, hero: bool) Rect {
    const size = comptime list_size(offers);
    const r: Rect = .{ .x = filter_left, .y = @intCast(list_top(hero)), .w = size.w, .h = size.h };
    assert(r.within(style.screen_width, style.screen_height));
    assert(r.w >= style.fingertip);
    return r;
}

/// Where the `index`th choice of part `part` takes taps and is drawn, in the list under
/// the button of the page with the hero or one without: down its column, then the next.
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
    assert(box.joined(r).w == box.w); // Inside the box, across
    assert(box.joined(r).h == box.h); // And down
    return r;
}

/// What a tap on the list lands on: a tab, or a choice of the part shown.
pub const ListTap = union(enum) { tab: Part, choice: Choice };

/// What a tap at `x`,`y` lands on in the list, part `shown` under its tabs: null for
/// anywhere off its tabs and rows, which closes it.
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
    return null; // A pad, or a column's foot past its last row
}

/// The middle of tab `part` in the list under the first page's button, for a script
/// to tap.
pub fn tab_place(comptime offers: Offers, part: Part) style.Point {
    const r = tab_cell(offers, part, true);
    const point: style.Point = .{ .x = @intCast(r.x + r.w / 2), .y = @intCast(r.y + r.h / 2) };
    assert(std.meta.eql(list_hit(offers, true, part, point.x, point.y), ListTap{ .tab = part }));
    return point;
}

/// The middle of choice `choice`'s row in the list under the first page's button, with
/// its part's tab shown (`Part.of`), for a script to tap: null for a filter the family
/// `offers` no row.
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
    assert(choice == .filter); // Every order is offered
    return null;
}

/// Draws the list the family `offers` over `page`, under the button of the page with
/// the hero or one without, part `tab` shown under its tabs, the filter `shown` and the
/// order `order` marked as in use.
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
    draw.box(page, box.x, box.y, box.w, box.h); // Its rounded inside white: over the other tab's
    for (parts) |p| {
        const tab_box = tab_cell(offers, p, hero);
        const baseline = fonts.small.centred_baseline(@intCast(tab_box.y), list_tabs);
        const underline: u32 = @intCast(baseline + choice_underline_below);
        const x: f32 = @floatFromInt(tab_box.x + list_label_pad);
        try draw.choice(fonts, page, x, .left, baseline, p.heading(), p == tab, underline);
    }
    // A rule under the tabs, so the part's columns read as its own, never a tab's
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

/// The middle of a control's taps on the library's first page, the hero's: a book's,
/// of the grid's `book`th; the heading's button's, the hero's place while headed.
pub fn place(h: Hit) style.Point {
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
        .none => unreachable, // Not a control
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

/// How a book's download is getting on, as its tile says it: a word. When it's next tried,
/// and why it failed, are its card's to say (ui/book_actions.zig `transfer_note`), so a
/// tile is drawn again only as its word changes.
pub const Coming = enum {
    downloading,
    waiting,
    failed,

    /// What the tile says of `transfer`; null for a book only asked for, which stays as the
    /// catalog lists it.
    pub fn of(transfer: Transfer) ?Coming {
        return switch (transfer) {
            .asked => null,
            // Till the device's catalog lists it here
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
/// bottom is at `y`, as the corner badges are drawn. In black and white, as the panel shows
/// cleanly without a flash.
fn coming_badge(font: *Font, page: Page, x: u32, y: u32, coming: Coming) !void {
    assert(x >= margin);
    assert(y >= plain_grid_top + style.cover.height);
    const label = coming.label();
    const r: f32 = badge.radius;
    const left: f32 = @floatFromInt(x + badge.inset);
    const right: f32 = @floatFromInt(x + style.cover.width - badge.inset);
    const w = try font.measure(label);
    assert(w + 2 * badge.label_pad <= right - left); // Inside its cover, clear of both sides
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
    assert(middle > @as(f32, @floatFromInt(x + style.cover.width / 2))); // Its right half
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

/// The band at a cover's foot its badges are drawn in (the percent read, how its download
/// is getting on, the cloud), each as tall as a pill, over the band's inset: a cover set in
/// type keeps its author above it (ui/covers.zig), so none is ever drawn over it.
pub const cover_foot = badge.inset + 2 * badge.radius;
/// The band at a cover's head its badges are drawn in (the series, the tick), each as
/// tall as a pill, under the band's inset: a cover set in type starts its title under
/// it (ui/covers.zig), so none is ever drawn over it.
pub const cover_head = badge.inset + 2 * badge.radius;

comptime {
    // Bands at the cover's head and foot, apart, each with room for a pill at one
    // corner and a cloud or a tick at the other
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
    const cy: f32 = @floatFromInt(top + button_top + button_height / 2);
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
    // The author, even under the longest title, is clear of the bar
    assert(author_y < bar_y);
    // Under the author (or the title, when there's no author): when it was last read,
    // and how long in noface, so the card says more than the cover does. Only for a
    // book really opened, as stock also dates downloads, and only clear of the bar.
    const line_y = if (has_byline) author_y + hero_text.line_step else author_y;
    if (e.was_opened() and line_y < bar_y - hero_text.bar_clear) {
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

/// Under the hero's bar: "62% read", and how long is left, as the reader's footer says
/// it ("62% read  ·  3 h 20 min left"), or that the book's speed is still being learned.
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

test "the hero's progress says how long is left once it's known" {
    var buf: [progress_label_bytes_max]u8 = undefined;
    try std.testing.expectEqualStrings("62% read", progress_label(&buf, 62, .none));
    const learning = progress_label(&buf, 62, .learning);
    try std.testing.expectEqualStrings("62% read  \u{b7}  Learning reading speed", learning);
    const both = progress_label(&buf, 62, .{ .minutes = 200 });
    try std.testing.expectEqualStrings("62% read  \u{b7}  3 h 20 min left", both);
    // The longest it can be fits whole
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
    // Gray, like the author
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
        // Not on the device: its cover faded, and a badge saying where it is, or how its
        // download is getting on, which a tap on it says more of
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

/// The status strip along the top of `page`, from `quick` as read now: drawn as a page
/// is shown and as the status moves on, never kept in a page drawn ahead, so the clock
/// moving on draws nothing but the strip.
pub fn draw_status(fonts: Fonts, page: Page, quick: *const quick_model.Quick) !void {
    assert(page.stride >= page.width);
    assert(status_height * page.stride <= page.buf.len);
    @memset(page.buf[0 .. status_height * page.stride], style.white);
    const w: f32 = @floatFromInt(page.width);
    // One centre line for everything in the strip: the text's capitals centred on it,
    // the menu's lines from a little over it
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

/// How a heading says how many books there are, and the most that takes.
const heading_count_format = "{d} {s}{s}";
const heading_count_bytes_max = std.fmt.count(
    heading_count_format,
    .{ std.math.maxInt(u32), "article", "s" },
);

/// A search's words as a heading says them, in quotation marks, and the most that takes:
/// the longest search typed, whole.
const quoted_format = "\u{201c}{s}\u{201d}";
const quoted_bytes_max = std.fmt.count(quoted_format, .{""}) + search.query_bytes_max;

/// What a heading in the hero's place says, as drawn (`heading_text`).
const HeadingText = struct {
    kicker: []const u8, // What's shown, quiet, over it
    headline: []const u8,
    quoted: bool, // The headline in quotation marks: a search's words
    count: u32, // Books shown
    noun: []const u8 = "book", // What each is called, one of them
    button: []const u8, // What its button says: back to all books, or the lists' action
};

/// In the hero's place while a search or the hidden books show: what they are, how
/// many books there are, and a button back to all books.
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
    assert(heading.noun.len <= "article".len); // Within the count's room
    const books = line_of(&count, heading_count_format, .{ heading.count, heading.noun, plural });
    try fonts.small.draw(page, left, hero_top + search_head.count_drop, books);
    const label = heading.button;
    const w = try fonts.small.measure(label);
    const top: i32 = hero_top + search_head.button_drop - button_top;
    // The button stays inside the hero's place, where its taps go
    comptime assert(hero_top + search_head.button_drop + button_height <= hero_bottom);
    const pad = search_head.button_pad;
    button_outline(page, left, left + w + 2 * pad, top);
    const baseline = fonts.small.centred_baseline(top + button_top, button_height);
    try fonts.small.draw(page, left + pad, baseline, label);
}

/// Whether a choice's name `label` fits its part's `room` in the list, measured in the
/// bold it's drawn in as the one in use, and in the plain small font otherwise.
fn list_label_fits(fonts: Fonts, label: []const u8, room: i32) !bool {
    assert(label.len > 0);
    const bold = try fonts.title.measure(label);
    const plain = try fonts.small.measure(label);
    const width: i32 = @intFromFloat(@ceil(@max(bold, plain)));
    assert(width > 0);
    return width <= room;
}

/// A round button in the tabs row whose top is `top`, centred at `cx`, with `glyph` in
/// it: outlined, or filled black with the glyph in white while what it stands for is
/// `on`, like a toggle that's on. `glyph` has `draw(self, page: Page, cx: f32, cy: f32)
/// !void`, as icons.draw_white takes.
fn round_button(page: Page, comptime cx: comptime_int, top: i32, on: bool, glyph: anytype) !void {
    comptime assert(cx - button_height / 2 >= margin);
    comptime assert(cx + button_height / 2 <= screen_width - margin);
    const cy_px = top + button_top + button_height / 2;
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
    const cy: f32 = @floatFromInt(top + button_top + button_height / 2);
    const r: f32 = button_height / 2;
    // Filled while a filter other than All shows, and while a search does
    try round_button(page, filter_cx, top, filter != .all, icons.Funnel{});
    try round_button(page, search_cx, top, searching, icons.Magnifier{ .scale = 0.8 });
    button_outline(page, stats_cx - r, stats_cx + r, top);
    icons.bar_chart(page, stats_cx, cy);
}

/// The books to draw: those on page `index` (`shown`) of the `count` let through, and
/// the book to continue where this page draws it: page one's, without a heading in its
/// place (`View.heading`), else null. Resolved once, by whoever reads the page's books.
pub const Books = struct {
    shown: []catalog.Entry,
    hero: ?*catalog.Entry,
    count: u32,
    /// How long the hero has left at its own speed, or that it's still learning it.
    hero_time_left: catalog.TimeLeft = .none,
    /// How the download of each of `shown` is getting on, in their order; null for a book
    /// here, or in the cloud with nothing known to be bringing it.
    coming: [page_books_max]?Coming = @splat(null),
};

/// What the page says at its foot, between the grid and the pager: one thing at a time.
pub const Foot = union(enum) {
    none,
    line: []const u8, // Said once, of what was just done or found; never empty
    /// What's wrong with the device's syncs or downloads; never `.none`.
    problem: Problem,
};

/// What the notice of `problem` says.
fn problem_label(problem: Problem) []const u8 {
    return switch (problem) {
        .none => unreachable, // `Foot.problem` is one
        .sync_failing => "Syncing isn't working",
        .downloads_stuck => "Downloads are stuck",
    };
}

/// The notice of `problem`, which a tap says more of, and its cross, which puts it away: in
/// black and white, as the panel shows cleanly without a flash.
fn draw_problem(fonts: Fonts, page: Page, problem: Problem) !void {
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
    index: u32, // Which page: the first, with the hero, is 0
    /// The filter shown: the hidden books' (each offered to be shown again) or another.
    filter: catalog.Filter,
    query: []const u8 = "", // The search's words: a search's results show when set
    foot: Foot = .none,
    today: Day,
    /// The reading lists' items waiting, and how getting or checking them goes: what
    /// the Articles' heading says.
    lists: Lists = .{},
    /// The one reading list whose articles alone show, by name; empty for every article.
    list: []const u8 = "",

    /// What the first page has in the hero's place instead of the hero: a search's
    /// results, or the hidden books; null for the hero, when there is one. The one place
    /// this is decided, for drawing, for taps, and for which books a page reads.
    pub fn heading(v: View) ?Heading {
        if (!heads(v.filter, v.query)) return null;
        if (v.query.len > 0) {
            assert(v.filter != .hidden); // One or the other, as a search looks through every book
            return .{ .search = v.query };
        }
        return switch (v.filter) {
            .hidden => .hidden,
            .articles => .{ .articles = .{ .lists = v.lists, .list = v.list } },
            .all, .unread, .read, .downloaded => unreachable, // `heads` takes none of them
        };
    }

    /// Whether this page draws the hero: the first, without a heading in its place.
    pub fn draws_hero(v: View) bool {
        return v.index == 0 and v.heading() == null;
    }
};

/// Whether the first page of the library shown with `filter`, searched for `query`
/// (empty for none), has a heading in the hero's place: a search's, the hidden books',
/// or the articles'. The one rule, for drawing, taps, and which books a page lists.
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

/// What the Articles' heading says of the reading lists: how many items wait to be got,
/// and whether they're being got (how far) or the lists checked, as the reader asked.
pub const Lists = struct {
    waiting: u32 = 0,
    getting: ?struct { done: u32, total: u32 } = null,
    checking: bool = false,
};

/// Draws library page `view` of `books` whole into `page`, but for its status strip, left
/// white: that's drawn as the page is shown (`draw_status`), from the status read then.
pub fn render(pool: *covers.Pool, fonts: Fonts, page: Page, books: Books, view: View) !void {
    const index = view.index;
    const with_hero = index == 0;
    assert(books.shown.len <= grid_size(with_hero));
    assert(books.shown.len <= books.count);
    // Resolved for this page: the hero only where it's drawn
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
    // Nothing at all shown: the hero, when there is one, is a book here too
    if (books.count == 0 and books.hero == null) {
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

/// What the Articles' button says, and the most that takes.
const lists_button_bytes_max = std.fmt.count(
    "Getting {d} of {d}\u{2026}",
    .{ std.math.maxInt(u32), std.math.maxInt(u32) },
);

/// What `heading` says over `books`: what's shown, how many, and its button: the way
/// back to every book, or the Articles' to the reading lists, said in `button_buffer`.
fn heading_text(
    heading: Heading,
    books: Books,
    button_buffer: *[lists_button_bytes_max]u8,
) HeadingText {
    assert(books.hero == null); // A heading takes the hero's place
    return switch (heading) {
        .search => |query| search: {
            assert(query.len > 0);
            assert(query.len <= search.query_bytes_max); // A search's words, typed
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
        assert(getting.done < getting.total); // One is under way
        return line_of(buffer, "Getting {d} of {d}\u{2026}", .{ getting.done + 1, getting.total });
    }
    assert(lists.getting == null);
    if (lists.checking) return "Checking\u{2026}";
    if (lists.waiting > 0) return line_of(buffer, "Get {d} new", .{lists.waiting});
    return "Check for new";
}

/// Makes the hero's cover of `books`, if this page draws one, ready in `pool` for
/// `render`, so drawing the page makes nothing of its own: true when that took making
/// it, the work a caller paces, as `covers.Pool.prepare_hero` says.
pub fn prepare_hero_cover(pool: *covers.Pool, fonts: Fonts, books: Books) bool {
    assert(books.shown.len <= books.count);
    const h = books.hero orelse return false;
    assert(h.is_local()); // The book to continue
    return pool.prepare_hero(fonts, .of(h));
}

/// What a page was drawn from: everything `render` reads, so a page drawn from one is
/// the same, pixel for pixel, as one drawn now from one the same (`same`). The books
/// and the view by their contents; each cover by its book's, which says what it's made
/// from and whether its picture is saved (`covers.Source`, `catalog.Entry.cover`),
/// never by whether the pool keeps it, as one given back and made again is the same.
/// The day only on the page whose hero says it. The status strip isn't in it: `render`
/// leaves it to be drawn as the page is shown, so the clock moving on draws no page
/// again. The fonts are left out: they're made once, as noface starts.
pub const Drawn = struct {
    books_and_view: u64,

    pub fn same(a: *const Drawn, b: *const Drawn) bool {
        return a.books_and_view == b.books_and_view;
    }
};

/// What `render` would draw from, given the same arguments: called just after it drew,
/// it says what that drawing was drawn from.
pub fn drawn_as(books: Books, view: View) Drawn {
    assert(books.shown.len <= books.count);
    assert(books.shown.len <= page_books_max);
    if (!view.draws_hero()) assert(books.hero == null);
    // Each of the books' and the view's fields is added below: one more must be too
    comptime assert(@typeInfo(Books).@"struct".field_names.len == 5);
    comptime assert(@typeInfo(View).@"struct".field_names.len == 7);
    var h = digest.Hasher.init(0);
    digest.add(&h, view.index);
    digest.add(&h, view.filter);
    digest.add(&h, view.query);
    digest.add(&h, view.foot);
    // Only the Articles' heading says what waits in the reading lists
    if (view.heading()) |heading| {
        if (heading == .articles) {
            digest.add(&h, view.lists);
            digest.add(&h, view.list);
        }
    }
    // Only the hero says when: every other page, and the first without a book to lead
    // it, is the same past midnight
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

/// Where tests tap: the middle of the `slot`th cover on a page, of the filter's button, of
/// the tabs row, of each pager arrow, and inside the hero's place clear of its dots.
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
const test_books = 79; // More than fill page one

test "the current book stays on page one of every view" {
    try std.testing.expectEqual(Hit.hero, hit(test_hero_x, test_hero_y, 0, test_books, false));
    // The first cover, the first row's last, and page one's last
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
    const books = grid_size(true) + grid_size(false); // A second page, for the pager
    const last_on_page = grid_size(true) - 1;
    const controls = [_]Hit{
        .hero,   .hero_dots, .prev,          .next,   .menu,           .battery,
        .search, .stats,     .{ .book = 0 }, .filter, .heading_button, .{ .book = last_on_page },
    };
    for (controls) |h| {
        const p = place(h);
        const searching = h == .heading_button;
        try std.testing.expectEqual(h, hit(p.x, p.y, 0, books, searching));
    }
}

test "the notice of a problem takes its own taps, a fingertip tall, and leaves the rest theirs" {
    const words = place(.problem);
    const close = place(.problem_close);
    try std.testing.expectEqual(@as(?Hit, .problem), problem_hit(words.x, words.y));
    try std.testing.expectEqual(@as(?Hit, .problem_close), problem_hit(close.x, close.y));
    // Down to the pager's band and up a fingertip from it; as wide as it's drawn
    for ([_]i32{ footer.top - 1, footer.top - style.fingertip }) |y| {
        try std.testing.expectEqual(@as(?Hit, .problem), problem_hit(problem_pill.left, y));
        const last = problem_pill.right - 1;
        try std.testing.expectEqual(@as(?Hit, .problem_close), problem_hit(last, y));
        const cross_end = last - style.fingertip;
        try std.testing.expectEqual(@as(?Hit, .problem), problem_hit(cross_end, y));
        try std.testing.expectEqual(@as(?Hit, null), problem_hit(problem_pill.left - 1, y));
        try std.testing.expectEqual(@as(?Hit, null), problem_hit(problem_pill.right, y));
    }
    try std.testing.expectEqual(@as(?Hit, null), problem_hit(words.x, footer.top));
    // Every cover on either kind of page, and its title, is over it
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
    // The tabs switch the part shown; right of the box is nothing, which closes it
    for (parts) |part| {
        const p = tab_place(every, part);
        const tab: ?ListTap = .{ .tab = part };
        try std.testing.expectEqual(tab, list_hit(every, true, .show, p.x, p.y));
    }
    const box = list_rect(every, true);
    const right: i32 = @intCast(box.x + box.w);
    const middle: i32 = @intCast(box.y + box.h / 2);
    try std.testing.expectEqual(@as(?ListTap, null), list_hit(every, true, .show, right, middle));
    // Under a later page's button too, which sits higher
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
    // Past stats, the row's last
    const gap_x = stats_cx + button_reach + 1;
    try std.testing.expectEqual(Hit.none, hit(gap_x, y, 0, test_books, false));
    try std.testing.expectEqual(Hit.prev, hit(test_prev_x, test_pager_y, 0, test_books, false));
    try std.testing.expectEqual(Hit.next, hit(test_next_x, test_pager_y, 0, test_books, false));
}

test "tapping past the last book does nothing" {
    // One book: the cover beside its is empty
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
    // The gap between the filter's taps and search's
    const gap_x = filter_cx + button_reach + 1;
    try std.testing.expectEqual(Hit.none, hit(gap_x, y, 0, test_books, false));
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
    // A fingertip tall: from just under the status strip to well under the dots
    const top_hit = hit(test_dots_x, status_height, 0, test_books, false);
    try std.testing.expectEqual(Hit.hero_dots, top_hit);
    const foot_hit = hit(test_dots_x, hero_dots_bottom - 1, 0, test_books, false);
    try std.testing.expectEqual(Hit.hero_dots, foot_hit);
    const under = hit(test_dots_x, hero_dots_bottom, 0, test_books, false);
    try std.testing.expectEqual(Hit.hero, under);
}

test "the tabs row takes taps just off its buttons, and the filter's across its circle" {
    // Page one: from the hero's place down to the grid
    const all: Hit = .filter;
    const x = test_filter_x;
    try std.testing.expectEqual(all, hit(x, hero_bottom, 0, test_books, false));
    try std.testing.expectEqual(all, hit(x, hero_grid_top - 1, 0, test_books, false));
    try std.testing.expectEqual(Hit.stats, hit(stats_cx, hero_grid_top - 1, 0, test_books, false));
    const first = cell_origin(0, true);
    const first_x: i32 = @intCast(first.x);
    const grid_hit = hit(first_x, hero_grid_top, 0, test_books, false);
    try std.testing.expectEqual(Hit{ .book = 0 }, grid_hit);
    // Later pages: from the status strip down to the grid
    try std.testing.expectEqual(all, hit(x, status_height, 1, test_books, false));
    try std.testing.expectEqual(all, hit(x, plain_grid_top - 1, 1, test_books, false));
    try std.testing.expectEqual(Hit.menu, hit(margin, status_height - 1, 1, test_books, false));
    // The circle's sides are part of it, and a fingertip's reach about its middle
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
    const right_edge = left + style.cover.width; // Just past the first cover
    const half_gap = gutter / 2;
    try std.testing.expectEqual(Hit{ .book = 0 }, hit(right_edge + half_gap - 1, y, 0, 9, false));
    try std.testing.expectEqual(Hit{ .book = 1 }, hit(right_edge + half_gap, y, 0, 9, false));
    try std.testing.expectEqual(Hit{ .book = 0 }, hit(left - half_gap, y, 0, 9, false));
    try std.testing.expectEqual(Hit.none, hit(left - half_gap - 1, y, 0, 9, false));
    const last_right = left + columns * cell_step - gutter; // The last column's right edge
    const last: Hit = .{ .book = columns - 1 };
    try std.testing.expectEqual(last, hit(last_right + half_gap - 1, y, 0, 9, false));
    try std.testing.expectEqual(Hit.none, hit(last_right + half_gap, y, 0, 9, false));
}

test "a page is drawn from everything it shows: a change to any of it is another drawing" {
    const alloc = std.testing.allocator;
    var budget = memory.Budget{ .name = "covers", .child = alloc, .limit = 64 << 20 };
    var pool: covers.Pool = undefined;
    try pool.init(&budget);
    defer budget.allocator().destroy(pool.grid.pixels);
    defer budget.allocator().destroy(pool.hero.pixels);
    var test_fonts: covers.TestFonts = undefined;
    try test_fonts.init();
    const fonts = test_fonts.fonts();
    var entries = [_]catalog.Entry{.{
        .path = "/no/such/book.epub",
        .title = "A Test Title",
        .author = "A Test Author",
        .percent = 10,
        .last = 0,
        .thumbnail = "/no/such/cover",
        .cover = .saved,
    }};
    const books: Books = .{ .shown = &entries, .hero = null, .count = entries.len };
    const day = std.time.s_per_day;
    const today: Day = .of(day, 0);
    const view: View = .{ .index = 1, .filter = .all, .today = today };
    const drawn = drawn_as(books, view);
    try std.testing.expect(drawn.same(&drawn_as(books, view)));
    // A page without the hero says nothing of when: the same the next day
    var later = view;
    later.today = .of(2 * day, 0);
    try std.testing.expect(drawn.same(&drawn_as(books, later)));
    // A notice, and another filter
    var noticed = view;
    noticed.foot = .{ .line = "Said once" };
    try std.testing.expect(!drawn.same(&drawn_as(books, noticed)));
    noticed.foot = .{ .problem = .sync_failing };
    const failing = drawn_as(books, noticed);
    try std.testing.expect(!drawn.same(&failing));
    noticed.foot = .{ .problem = .downloads_stuck };
    try std.testing.expect(!failing.same(&drawn_as(books, noticed)));
    var filtered = view;
    filtered.filter = .unread;
    try std.testing.expect(!drawn.same(&drawn_as(books, filtered)));
    // A book read on, or hidden
    entries[0].percent += 1;
    try std.testing.expect(!drawn.same(&drawn_as(books, view)));
    entries[0].percent -= 1;
    entries[0].hidden = true;
    try std.testing.expect(!drawn.same(&drawn_as(books, view)));
    entries[0].hidden = false;
    try std.testing.expect(drawn.same(&drawn_as(books, view)));
    // Its download getting on differently
    var waiting = books;
    waiting.coming[0] = .waiting;
    const waited = drawn_as(waiting, view);
    try std.testing.expect(!drawn.same(&waited));
    waiting.coming[0] = .failed;
    try std.testing.expect(!waited.same(&drawn_as(waiting, view)));
    // Its cover made, or given back by the pool: the same cover, the same drawing
    _ = try pool.grid_cover(fonts, .of(&entries[0]));
    try std.testing.expect(drawn.same(&drawn_as(books, view)));
    pool.clear();
    try std.testing.expect(drawn.same(&drawn_as(books, view)));
    // Its picture no longer saved: set in type, another drawing
    entries[0].cover = .none;
    try std.testing.expect(!drawn.same(&drawn_as(books, view)));
    entries[0].cover = .saved;
    // The first page, and a book to continue on it that wasn't there
    var first = view;
    first.index = 0;
    var with_hero = books;
    with_hero.hero = &entries[0];
    const heroed = drawn_as(with_hero, first);
    try std.testing.expect(!drawn_as(books, first).same(&heroed));
    // Its hero says when it was last read: drawn again the next day, not later that one
    var hero_later = first;
    hero_later.today = .of(day + day / 2, 0);
    try std.testing.expect(heroed.same(&drawn_as(with_hero, hero_later)));
    hero_later.today = .of(2 * day, 0);
    try std.testing.expect(!heroed.same(&drawn_as(with_hero, hero_later)));
    // Its hero cover made ready as a step of its own, nothing left to make: the drawing
    // the same, made or not
    try std.testing.expect(!prepare_hero_cover(&pool, fonts, books));
    try std.testing.expect(prepare_hero_cover(&pool, fonts, with_hero));
    try std.testing.expect(!prepare_hero_cover(&pool, fonts, with_hero));
    try std.testing.expect(heroed.same(&drawn_as(with_hero, first)));
}

test "a day starts at local midnight by the offset read, and moves with daylight saving" {
    // Half past eleven at night in UTC: the same day there, the next an hour east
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
    // An hour east, midnight is an hour earlier by UTC; at 23:30 UTC the next day began
    try std.testing.expectEqual(@as(u64, 20 * day - hour), Day.of(noon, hour).start_unix);
    const late = 20 * day + 23 * hour + hour / 2;
    try std.testing.expectEqual(@as(u64, 21 * day - hour), Day.of(late, hour).start_unix);
    // An hour west: midnight an hour later by UTC
    try std.testing.expectEqual(@as(u64, 20 * day + hour), Day.of(noon, -hour).start_unix);
}
