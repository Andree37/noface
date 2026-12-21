//! Reading stats, opened from the library, in two tabs: Current book, the book being read,
//! open first when there is one, and Reading. "Library" along the top goes back.
const std = @import("std");
const assert = std.debug.assert;
const style = @import("../ui/style.zig");
const screen = @import("screen.zig");
const stats_ui = @import("../ui/stats.zig");
const stats_model = @import("../model/stats.zig");
const books = @import("books.zig");
const catalog = @import("../model/catalog.zig");
const journal = @import("../model/journal.zig");
const days_per_week = @import("../base/calendar.zig").days_per_week;
const unicode = @import("../text/unicode.zig");
const app = @import("../app.zig");
const os = @import("../sys/os.zig");
const input_modes = @import("../input/modes.zig");

const stats_ui_top = style.status_height; // Under the status strip, which stays

comptime {
    assert(stats_ui_top > 0);
    assert(stats_ui_top < style.screen_height);
}

/// What the screen shows, from the journal, the reading speed and the library.
fn summarize(a: *const app.App, library: *books.Library) stats_ui.Summary {
    const j = &a.user.journal;
    const today = a.today();
    // The calendar's weeks, Monday first, the last holding today
    const first_day = today - @as(i32, @intCast(journal.weekday(today))) -
        (stats_ui.calendar_weeks - 1) * days_per_week;
    var s = stats_ui.Summary{
        .today = j.get(today).seconds,
        .week = j.seconds_over(today, days_per_week),
        .streak = j.streak(today),
        .first_day = first_day,
        .today_day = today,
    };
    // The week holds today, so it can't be less
    assert(s.week >= s.today);
    assert(today - first_day < stats_ui.calendar_days);
    for (0..@intCast(today - first_day + 1)) |i| {
        s.days[i] = j.get(first_day + @as(i32, @intCast(i))).seconds;
    }
    const year_start = journal.year_start(today);
    assert(year_start <= today);
    const year = j.since(year_start, today);
    const year_day = (std.time.epoch.EpochDay{ .day = @intCast(today) }).calculateYearDay();
    s.year = @intCast(year_day.year);
    if (a.user.speed.known()) s.wpm = @intFromFloat(@round(a.user.speed.wpm()));
    // The journal starts the day noface started keeping it, so the year also counts
    // what was known before: books marked read that were last opened this year (the
    // device's own record), and each book's time read in noface. Whichever is more.
    const totals = library.totals(year_start, a.quick.utc_offset_s);
    s.books = totals.books;
    s.finished = totals.finished;
    s.in_progress = totals.in_progress;
    s.year_finished = @max(year.finished, totals.finished_this_year);
    s.year_seconds = @max(year.seconds, totals.seconds_this_year);
    // A book is read, in progress, or neither, never both
    assert(s.finished + s.in_progress <= s.books);
    assert(totals.finished_this_year <= s.finished);
    if (library.hero()) |hero| s.book = book_of(hero, a.quick.utc_offset_s);
    return s;
}

/// The book being read, `e`, as Current book shows it, its words copied in.
fn book_of(e: *const catalog.Entry, utc_offset: i64) stats_ui.Book {
    var b: stats_ui.Book = .{
        .percent = @min(e.percent, 100),
        .seconds_read = e.seconds_read,
        .wpm = e.wpm,
    };
    b.title_len = copied(&b.title_buffer, e.title);
    b.author_len = copied(&b.author_buffer, e.author);
    if (e.words_left) |words| b.minutes_left = stats_model.minutes_left(e.wpm, words);
    const now = os.unix_time();
    var ago_buffer: [stats_model.ago_bytes_max]u8 = undefined;
    // In its buffer, or one of its own words ("today")
    if (stats_model.ago(&ago_buffer, e.last, now, utc_offset)) |last| {
        @memcpy(b.last_buffer[0..last.len], last);
        b.last_len = @intCast(last.len);
    }
    assert(b.title_len > 0); // Every book has a title, its file's name at least
    return b;
}

/// `text` copied into `buffer`, cut on a character to fit: how many bytes were kept.
fn copied(buffer: *[stats_ui.text_bytes_max]u8, text: []const u8) u32 {
    const fits: u32 = @intCast(@min(text.len, buffer.len));
    const length = unicode.start_at_or_before(text, fits); // Never half a character
    @memcpy(buffer[0..length], text[0..length]);
    assert(length <= buffer.len);
    return length;
}

/// The stats, over the library, Current book open first when there's a book to show.
pub fn make(a: *app.App, library: *books.Library) Stats {
    const summary = summarize(a, library);
    const tab: stats_ui.Tab = if (summary.book != null) .book else .reading;
    const stats = Stats{ .a = a, .summary = summary, .tab = tab };
    assert(stats.summary.books >= stats.summary.finished);
    assert(stats.summary.week >= stats.summary.today);
    return stats;
}

pub const Stats = struct {
    pub const Result = void;
    /// A tap acts as it lands: held a little long, it would be a hold, which it would
    /// keep waiting through.
    pub const touches = input_modes.Modes.sheet;
    a: *app.App,
    summary: stats_ui.Summary,
    tab: stats_ui.Tab,

    pub fn draw(s: *Stats, _: screen.Part) !void {
        assert(s.summary.finished + s.summary.in_progress <= s.summary.books);
        assert(s.a.display.screen.height > stats_ui_top);
        try stats_ui.render(s.a.ui, s.a.display.on_screen(), &s.summary, s.tab);
        try s.a.display.show_band(stats_ui_top, s.a.display.screen.height - stats_ui_top);
    }

    pub fn on_tap(s: *Stats, t: screen.Tap) !screen.Step(void) {
        assert(t.y >= 0);
        return switch (stats_ui.hit(t.x, t.y)) {
            .back => .close,
            .none => .stay,
            .tab => |tab| tab: {
                if (tab == s.tab) break :tab .stay;
                s.tab = tab;
                break :tab .{ .redraw = .all };
            },
        };
    }
};

test "a book read today says so, its words copied in" {
    const now = os.unix_time();
    const e: catalog.Entry = .{
        .path = "/b",
        .title = "A",
        .author = "",
        .percent = 5,
        .last = now,
    };
    const b = book_of(&e, 0);
    try std.testing.expectEqualStrings("today", b.last());
    try std.testing.expectEqualStrings("A", b.title());
}
