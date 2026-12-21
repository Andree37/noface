//! The reading stats screen, in two tabs under the way back to the library. Current book:
//! the book being read, how far in it is, how long it's been read and how long is
//! left, as big numbers over a progress bar, then its speed beside the reader's. Reading:
//! today, the last seven days and the streak as big numbers, a calendar of the weeks
//! back to as many as the screen holds, each day shaded by how long was read in it,
//! then the year, the reading speed and the library in rows.
const std = @import("std");
const assert = std.debug.assert;
const line_of = @import("../text/line.zig").of;
const Page = @import("../gfx/page.zig").Page;
const draw = @import("draw.zig");
const style = @import("style.zig");
const stats_model = @import("../model/stats.zig");
const journal = @import("../model/journal.zig");
const days_per_week = @import("../base/calendar.zig").days_per_week;
const Fonts = @import("fonts.zig").Fonts;

pub const Tab = enum { book, reading };

/// The book being read, as Current book shows it, its words copied in.
pub const Book = struct {
    title_buffer: [text_bytes_max]u8 = undefined,
    title_len: u32 = 0,
    author_buffer: [text_bytes_max]u8 = undefined,
    author_len: u32 = 0,
    percent: u32 = 0,
    seconds_read: u64 = 0,
    minutes_left: ?u64 = null, // Null while its speed is being learned
    wpm: ?u32 = null,
    last_buffer: [stats_model.ago_bytes_max]u8 = undefined,
    last_len: u32 = 0, // Empty when it isn't known

    pub fn title(b: *const Book) []const u8 {
        assert(b.title_len > 0);
        return b.title_buffer[0..b.title_len];
    }

    pub fn author(b: *const Book) []const u8 {
        assert(b.author_len <= b.author_buffer.len);
        return b.author_buffer[0..b.author_len];
    }

    pub fn last(b: *const Book) []const u8 {
        assert(b.last_len <= b.last_buffer.len);
        return b.last_buffer[0..b.last_len];
    }
};

/// The most of a title or an author kept: two lines' worth.
pub const text_bytes_max = 160;

/// Everything the screen shows, worked out by the caller.
pub const Summary = struct {
    today: u64, // Seconds
    week: u64, // Seconds, the last seven days
    streak: u32, // Days
    /// Seconds read each day of the calendar, oldest first, from a Monday on: its days
    /// after today are never drawn.
    days: [calendar_days]u32 = @splat(0),
    first_day: i32 = 0, // The calendar's first day, a Monday, counted from 1970
    today_day: i32 = 0,
    year: i32 = 0,
    year_finished: u32 = 0,
    year_seconds: u64 = 0,
    wpm: ?u32 = null, // Null while the speed is still being learned
    books: u32 = 0,
    finished: u32 = 0,
    in_progress: u32 = 0,
    book: ?Book = null, // Null when no book has been read
};

const header_top = style.status_height;
const back_height = style.space.band; // The strip under the status bar, where Back is drawn
pub const tabs_top = header_top + back_height;
const tabs_height = style.space.band;
const tabs_bottom = tabs_top + tabs_height;
const tab_count: comptime_int = @typeInfo(Tab).@"enum".field_names.len;
const tab_width = style.screen_width / tab_count;
const tabs_underline_drop = style.space.small;

const tiles_top = tabs_bottom + style.space.wide;
const tile_value_y = tiles_top + style.space.band;
/// The gray behind a tile's label: most of a tile's third of the width.
const tile_label_width = (style.screen_width - 2 * style.margin) / tiles - style.space.wide;
const tiles = 3;
/// A tile's label over its number, faded: its baseline, down from the tiles' top.
const tile_label_drop = style.space.tiny + style.space.roomy;
const tiles_bottom = tiles_top + style.space.band + style.space.wide;

// The calendar: a column a week, Monday at the top, under the months' names, with the
// weekdays' letters in a column of their own on the left
const calendar_title_y = tiles_bottom + style.space.wide;
const months_y = calendar_title_y + style.space.wider;
const cells_top = months_y + style.space.small;
const cell_gap = style.space.tiny;
/// The legend's line under the squares, the room it takes, and the least a square is.
const legend_drop = style.space.wider;
const legend_room = legend_drop + style.space.wide;
const cell_least = style.space.snug;
/// A day's square: as big as the room between the tiles and the rows lets seven rows of
/// them be, no bigger than reads as a calendar.
const cell_room = (rows_top - legend_room - cells_top) / days_per_week - cell_gap;
const cell = @min(style.space.wide, cell_room);
const cell_step = cell + cell_gap;
const weekday_column = style.space.wider;
const cells_left = style.margin + weekday_column;
/// As many weeks as fit across, but no more than the journal keeps day by day.
pub const calendar_weeks = @min(
    (style.screen_width - style.margin - cells_left + cell_gap) / cell_step,
    journal.kept / days_per_week,
);
pub const calendar_days = calendar_weeks * days_per_week;
const cells_bottom = cells_top + days_per_week * cell_step - cell_gap;
const cells_right: f32 = @floatFromInt(cells_left + calendar_weeks * cell_step - cell_gap);
const legend_y = cells_bottom + legend_drop;
/// Each shade's least minutes: none, then up to a quarter hour, half, one, and more.
const ramp_minutes = [_]u32{ 0, 1, 15, 30, 60 };

// The rows at the screen's foot, the note under them
const row_height = style.space.band;
const reading_rows = 4;
const note_drop = style.space.wide;
const note_room = style.space.wider;
const rows_bottom = style.screen_height - note_room;
const rows_top = rows_bottom - reading_rows * row_height;

// Current book: its title and author, then the tiles, then the bar
const book_title_y = tabs_bottom + style.space.tall;
const book_author_y = book_title_y + style.space.wider;
const book_tiles_top = book_author_y + style.space.wide;
const bar_top = book_tiles_top + style.space.band + style.space.wider;
const bar_height = style.space.snug;
const book_rows_top = bar_top + bar_height + style.space.wider;
const book_rows = 3;

comptime {
    assert(back_height >= style.fingertip); // Going back is a fingertip tall
    assert(tabs_height >= style.fingertip); // So is a tab
    // A few months at least, and the reading tab top to bottom on the screen
    assert(cell >= cell_least);
    assert(calendar_weeks >= 8);
    assert(calendar_days <= journal.kept);
    assert(cells_left + calendar_weeks * cell_step <= style.screen_width - style.margin + cell_gap);
    assert(cells_bottom + legend_room <= rows_top);
    assert(rows_bottom + note_room <= style.screen_height);
    assert(book_rows_top + book_rows * row_height <= style.screen_height);
    // A shade for each step of minutes, and the three tiles side by side
    assert(ramp_minutes.len == style.reading_ramp.len);
    assert(tiles * tile_label_width <= style.screen_width - 2 * style.margin);
}

/// What a tap at `x`, `y` does: back to the library, along the top; a tab; or nothing.
pub const Hit = union(enum) { none, back, tab: Tab };

pub fn hit(x: i32, y: i32) Hit {
    if (y < tabs_top) return .back;
    if (y >= tabs_bottom) return .none;
    const at = std.math.clamp(@divTrunc(x, tab_width), 0, tab_count - 1);
    return .{ .tab = @fromBackingInt(@intCast(at)) };
}

/// The middle of a control's taps.
pub fn place(h: Hit) style.Point {
    const point: style.Point = switch (h) {
        .back => .{ .x = style.screen_width / 2, .y = (header_top + tabs_top) / 2 },
        .tab => |t| .{
            .x = tab_width * @as(i32, @backingInt(t)) + tab_width / 2,
            .y = (tabs_top + tabs_bottom) / 2,
        },
        .none => unreachable, // Not a control
    };
    assert(std.meta.eql(hit(point.x, point.y), h));
    return point;
}

/// The screen under the status strip, its tab `tab` open.
pub fn render(fonts: Fonts, page: Page, s: *const Summary, tab: Tab) !void {
    assert(page.height > rows_bottom);
    assert(page.width > 2 * style.margin);
    page.fill_rect(0, header_top, page.width, page.height - header_top, style.white);
    try draw.draw_back_link(fonts.small, page, header_top + draw.back_link.drop, "Library");
    try render_tabs(fonts, page, tab);
    switch (tab) {
        .book => try render_book(fonts, page, s),
        .reading => try render_reading(fonts, page, s),
    }
}

fn render_tabs(fonts: Fonts, page: Page, tab: Tab) !void {
    const baseline = fonts.small.centred_baseline(tabs_top, tabs_height);
    const underline_y: u32 = @intCast(baseline + tabs_underline_drop);
    assert(underline_y + style.underline < tabs_bottom);
    for (std.enums.values(Tab)) |t| {
        const index: u32 = @backingInt(t);
        const centre: f32 = @floatFromInt(tab_width * index + tab_width / 2);
        const label = switch (t) {
            .book => "Current book",
            .reading => "Reading",
        };
        try draw.choice(fonts, page, centre, .center, baseline, label, t == tab, underline_y);
    }
    draw.rule(page, tabs_bottom);
}

fn render_reading(fonts: Fonts, page: Page, s: *const Summary) !void {
    assert(s.week >= s.today); // The week holds today
    var today_buffer: stats_model.Minutes = undefined;
    var week_buffer: stats_model.Minutes = undefined;
    var streak_buffer: [32]u8 = undefined;
    const days = if (s.streak == 1) "" else "s";
    try render_tiles(fonts, page, tiles_top, .{
        .{ "Today", minutes_text(&today_buffer, s.today, "0 min") },
        .{ "Last 7 days", minutes_text(&week_buffer, s.week, "0 min") },
        .{ "Streak", line_of(&streak_buffer, "{d} day{s}", .{ s.streak, days }) },
    });
    try fonts.small.draw(page, style.margin, calendar_title_y, "Minutes read each day");
    try render_calendar(fonts, page, s);
    try render_legend(fonts, page);
    try render_reading_rows(fonts, page, s);
}

/// Three headline numbers side by side, each under its faded label.
fn render_tiles(fonts: Fonts, page: Page, top: u32, shown: [tiles][2][]const u8) !void {
    const third: f32 = @floatFromInt((page.width - 2 * style.margin) / tiles);
    assert(third >= tile_label_width);
    for (shown, 0..) |t, i| {
        const x = style.margin + third * @as(f32, @floatFromInt(i));
        const label_y: i32 = @intCast(top + tile_label_drop);
        try fonts.caption.draw(page, x, label_y, t[0]);
        fonts.caption.fade(page, @intFromFloat(x), label_y, tile_label_width, style.faded);
        try fonts.hero.draw(page, x, @intCast(top + style.space.band), t[1]);
    }
}

/// The calendar: a square a day, shaded by its minutes, today ringed, each month's
/// name over its first week and Monday, Wednesday and Friday named on the left.
fn render_calendar(fonts: Fonts, page: Page, s: *const Summary) !void {
    assert(journal.weekday(s.first_day) == 0); // It starts on a Monday
    assert(s.today_day >= s.first_day);
    for ([_]u32{ 0, 2, 4 }, [_][]const u8{ "M", "W", "F" }) |weekday_row, letter| {
        const middle = cells_top + weekday_row * cell_step + cell / 2;
        const y = fonts.caption.centred_baseline(@intCast(middle - label_band / 2), label_band);
        try fonts.caption.draw(page, style.margin, y, letter);
    }
    var month_shown: ?u4 = null;
    for (0..calendar_weeks) |week| {
        const x: u32 = cells_left + @as(u32, @intCast(week)) * cell_step;
        const monday = s.first_day + @as(i32, @intCast(week * days_per_week));
        if (monday > s.today_day) break; // Weeks to come
        // A clock set back to 1970: the days before it aren't calendar days
        if (monday < 0) continue;
        const month = month_of(monday);
        // Named over its first week, and over the calendar's first column only when two
        // weeks of it show there, so its name never runs into the next month's
        const named = if (week == 0) day_of_month(monday) <= month_named_days else true;
        const name = month_names[month - 1];
        const fits = @as(f32, @floatFromInt(x)) + try fonts.caption.measure(name) <= cells_right;
        if (month_shown != month and named and fits) {
            try fonts.caption.draw(page, @floatFromInt(x), months_y, name);
        }
        month_shown = month;
        for (0..days_per_week) |weekday| {
            const day = monday + @as(i32, @intCast(weekday));
            if (day > s.today_day) break;
            const y: u32 = cells_top + @as(u32, @intCast(weekday)) * cell_step;
            const seconds = s.days[@intCast(day - s.first_day)];
            const shade = shade_of(seconds);
            if (day == s.today_day) {
                // Ringed in black, its shade inside, a white line between
                square(page, x, y, cell, style.black);
                square(page, x + today_ring, y + today_ring, cell - 2 * today_ring, style.white);
                const inside = cell - 4 * today_ring;
                square(page, x + 2 * today_ring, y + 2 * today_ring, inside, shade);
            } else {
                square(page, x, y, cell, shade);
            }
        }
    }
}

/// A square `size` across, its corners rounded as a chart's bars are, or less on one too
/// small for that.
fn square(page: Page, x: u32, y: u32, size: u32, shade: u8) void {
    assert(size > 0);
    const corner: f32 = @floatFromInt(@min(style.bar_corner, size / 2));
    assert(corner * 2 <= @as(f32, @floatFromInt(size)));
    page.round_rect(x, y, size, size, corner, shade);
}

/// The band a caption is centred in beside a square, whose middle it shares: taller than
/// a caption's capitals, as a square may not be.
const label_band = style.space.wide;

/// Today's ring, and the white between it and its shade.
const today_ring = style.stroke * 2;

comptime {
    assert(cell > 4 * today_ring); // Today's shade shows inside its ring
}

/// The month, 1 to 12, of `day`, counted from 1970.
fn month_of(day: i32) u4 {
    assert(day >= 0);
    const epoch_day: std.time.epoch.EpochDay = .{ .day = @intCast(day) };
    const month = epoch_day.calculateYearDay().calculateMonthDay().month;
    return month.numeric();
}

/// The day of its month, 1 to 31, of `day`, counted from 1970.
fn day_of_month(day: i32) u32 {
    assert(day >= 0);
    const epoch_day: std.time.epoch.EpochDay = .{ .day = @intCast(day) };
    const day_index = epoch_day.calculateYearDay().calculateMonthDay().day_index;
    return @as(u32, day_index) + 1;
}

/// The most days into its month a month can be at the calendar's first column and
/// still be named there: two weeks of it show, room for its name.
const month_named_days = 15;

const month_names = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

/// The shade of a day read for `seconds`: the ramp's step its minutes reach.
pub fn shade_of(seconds: u32) u8 {
    const minutes = (seconds + std.time.s_per_min / 2) / std.time.s_per_min;
    var step: u32 = 0;
    for (ramp_minutes, 0..) |least, i| {
        if (minutes >= least) step = @intCast(i);
    }
    assert(step < style.reading_ramp.len);
    return style.reading_ramp[step];
}

/// What the shades say, under the calendar on the right: Less, each shade, More.
fn render_legend(fonts: Fonts, page: Page) !void {
    const right: u32 = page.width - style.margin;
    const shades: u32 = style.reading_ramp.len;
    const more_width: u32 = @intFromFloat(try fonts.caption.measure("More"));
    const shades_left = right - more_width - style.space.small - shades * cell_step;
    const less_width = try fonts.caption.measure("Less");
    const middle_y: u32 = legend_y - cell / 2;
    const band_top: i32 = @intCast(middle_y - label_band / 2);
    const baseline = fonts.caption.centred_baseline(band_top, label_band);
    const less_x = @as(f32, @floatFromInt(shades_left - style.space.small)) - less_width;
    try fonts.caption.draw(page, less_x, baseline, "Less");
    for (style.reading_ramp, 0..) |shade, i| {
        const x = shades_left + @as(u32, @intCast(i)) * cell_step;
        square(page, x, middle_y - cell / 2, cell, shade);
    }
    const more_x: f32 = @floatFromInt(right - more_width);
    try fonts.caption.draw(page, more_x, baseline, "More");
    const scale = "0, 15, 30 and 60 minutes";
    try fonts.caption.draw(page, style.margin, baseline, scale);
    fonts.caption.fade(page, style.margin, baseline, shades_left - style.margin, style.faded);
}

/// The year, speed and library, as rows, and the note under them.
fn render_reading_rows(fonts: Fonts, page: Page, s: *const Summary) !void {
    // Each book counts once in the library, and once at most as read or as going
    assert(s.finished <= s.books);
    assert(s.in_progress <= s.books);
    var year_buffer: [48]u8 = undefined;
    var finished_buffer: [48]u8 = undefined;
    var speed_buffer: [48]u8 = undefined;
    var library_buffer: [64]u8 = undefined;
    var minutes_buffer: stats_model.Minutes = undefined;
    const year_label = line_of(&year_buffer, "Finished in {d}", .{s.year});
    const plural = if (s.year_finished == 1) "" else "s";
    const finished = line_of(&finished_buffer, "{d} book{s}", .{ s.year_finished, plural });
    try row(fonts, page, rows_top, 0, year_label, finished);
    const year_time = minutes_text(&minutes_buffer, s.year_seconds, "None yet");
    try row(fonts, page, rows_top, 1, "Read in noface this year", year_time);
    try row(fonts, page, rows_top, 2, "Reading speed", speed_text(&speed_buffer, s.wpm));
    const books_plural = if (s.books == 1) "" else "s";
    const library = line_of(&library_buffer, "{d} book{s}, {d} read, {d} going", .{
        s.books,
        books_plural,
        s.finished,
        s.in_progress,
    });
    try row(fonts, page, rows_top, 3, "Library", library);
    const width = page.width - 2 * style.margin;
    page.fill_rect(style.margin, rows_bottom, width, style.fine_line, style.rule);
    const note = "Days and the streak count from when noface started its journal.";
    const baseline: i32 = @intCast(rows_bottom + note_drop);
    try fonts.caption.draw(page, style.margin, baseline, note);
    fonts.caption.fade(page, style.margin, baseline, width, style.faded);
}

/// Current book: its title and author, how far, how long read and how long left, a bar
/// of how far, then its speed beside the reader's and when it was last read.
fn render_book(fonts: Fonts, page: Page, s: *const Summary) !void {
    const width: f32 = @floatFromInt(page.width - 2 * style.margin);
    const b = if (s.book) |*b| b else {
        const empty = "Open a book, and how it's going shows here.";
        try fonts.small.draw(page, style.margin, book_title_y, empty);
        return;
    };
    assert(b.percent <= 100);
    try draw.clipped(fonts.hero, page, style.margin, book_title_y, b.title(), width);
    try draw.clipped(fonts.small, page, style.margin, book_author_y, b.author(), width);
    fonts.small.fade(page, style.margin, book_author_y, @intFromFloat(width), style.faded);
    var percent_buffer: [std.fmt.count("{d}%", .{std.math.maxInt(u32)})]u8 = undefined;
    var read_buffer: stats_model.Minutes = undefined;
    var left_buffer: stats_model.Minutes = undefined;
    const left = if (b.minutes_left) |minutes|
        stats_model.format_minutes(&left_buffer, minutes)
    else
        "Learning";
    try render_tiles(fonts, page, book_tiles_top, .{
        .{ "Read", line_of(&percent_buffer, "{d}%", .{b.percent}) },
        .{ "Time read", minutes_text(&read_buffer, b.seconds_read, "0 min") },
        .{ "Time left", left },
    });
    const bar_width = page.width - 2 * style.margin;
    const radius: f32 = @floatFromInt(bar_height / 2);
    const left_x: f32 = style.margin;
    const cy: f32 = @floatFromInt(bar_top + bar_height / 2);
    const full: f32 = @floatFromInt(bar_width);
    page.pill(left_x + radius, left_x + full - radius, cy, radius, style.track);
    const filled = full * @as(f32, @floatFromInt(b.percent)) / 100;
    if (filled >= 2 * radius) {
        page.pill(left_x + radius, left_x + filled - radius, cy, radius, style.black);
    }
    var its_buffer: [48]u8 = undefined;
    var yours_buffer: [48]u8 = undefined;
    try row(fonts, page, book_rows_top, 0, "Its reading speed", speed_text(&its_buffer, b.wpm));
    try row(fonts, page, book_rows_top, 1, "Yours, across books", speed_text(&yours_buffer, s.wpm));
    const last = if (b.last().len > 0) b.last() else "Not known";
    try row(fonts, page, book_rows_top, 2, "Last read", last);
}

fn speed_text(buffer: *[48]u8, wpm: ?u32) []const u8 {
    const w = wpm orelse return "Still learning";
    assert(w > 0);
    return line_of(buffer, "{d} words a minute", .{w});
}

fn row(fonts: Fonts, page: Page, top: u32, index: u32, label: []const u8, value: []const u8) !void {
    assert(label.len > 0);
    assert(value.len > 0);
    const y = top + index * row_height;
    draw.rule(page, y);
    // Its label and value centred in the row under its rule
    const baseline = fonts.small.centred_baseline(@intCast(y), row_height);
    try fonts.small.draw(page, style.margin, baseline, label);
    const right: f32 = @floatFromInt(page.width - style.margin);
    try fonts.small.draw(page, right - try fonts.small.measure(value), baseline, value);
}

/// Minutes, to the nearest, in `seconds`.
fn nearest_minute(seconds: u64) u64 {
    const half = std.time.s_per_min / 2;
    const minutes = (seconds + half) / std.time.s_per_min;
    assert(minutes * std.time.s_per_min <= seconds + half);
    assert(seconds + half < (minutes + 1) * std.time.s_per_min);
    return minutes;
}

/// Minutes to the nearest, as the calendar counts them, so the two agree; `none` under
/// half a minute.
fn minutes_text(buffer: *stats_model.Minutes, seconds: u64, none: []const u8) []const u8 {
    assert(none.len > 0);
    if (seconds < std.time.s_per_min / 2) return none;
    const minutes = nearest_minute(seconds);
    assert(minutes > 0);
    return stats_model.format_minutes(buffer, minutes);
}

test "tiles and the calendar count minutes the same way" {
    try std.testing.expectEqual(@as(u64, 2), nearest_minute(100)); // 1 min 40 s
    try std.testing.expectEqual(@as(u64, 1), nearest_minute(89));
    try std.testing.expectEqual(style.reading_ramp[0], shade_of(29)); // Under half a minute
    try std.testing.expectEqual(style.reading_ramp[1], shade_of(30));
    try std.testing.expectEqual(style.reading_ramp[3], shade_of(45 * 60));
    try std.testing.expectEqual(style.reading_ramp[4], shade_of(3 * 60 * 60));
}

test "each control's place is a tap on it" {
    for ([_]Hit{ .back, .{ .tab = .book }, .{ .tab = .reading } }) |h| {
        const p = place(h);
        try std.testing.expect(std.meta.eql(hit(p.x, p.y), h));
    }
    try std.testing.expect(hit(style.margin, tiles_top) == .none);
}
