//! An open book's pace: its words, counted for time left; the reading clock; and its
//! reading speed, learned from pages read through the first time, with the words read
//! already, which teach none. The session says when a page is left (session.zig
//! `leave_page`); the book's text and pages it counts through, it's given.
const std = @import("std");
const assert = std.debug.assert;
const book_model = @import("../../model/book.zig");
const stats = @import("../../model/stats.zig");
const state = @import("../../sys/state.zig");
const reading_clock = @import("reading_clock.zig");
const pagination = @import("pagination.zig");
const Words = @import("words.zig").Words;

/// The book's text, and its pages as laid out now, which a pace counts words through.
pub const Book = struct {
    paragraphs: []const book_model.Paragraph,
    paging: *const pagination.Pagination,
};

/// Minutes left in the chapter and in the book, once the speed is known.
pub const TimeLeft = struct { chapter: ?u64, book: ?u64 };

pub const Pace = struct {
    /// Counted as the book is first opened or read back with its saved pages.
    words: Words,
    /// Whether a page read forward teaches the reader's speed: not while running mode
    /// moves on at its own pace (reader/run.zig).
    learns_speed: bool = true,
    /// The book's own reading speed, as saved with its place (`read_saved`), and
    /// learned as it's read.
    book_speed: stats.BookSpeed = .{},
    /// The book's words read already, in this sitting and before, as saved with its
    /// place: a page reaching into them is being read again, so it teaches no speed.
    read: stats.ReadSpans = .{},
    /// Whether the page on screen is being read for the first time from its top: it
    /// was arrived at, while learning, with none of it read before. Only such a page,
    /// read through to the next, teaches the speed. Not for one the book opened at
    /// partway down, nor once running or a new layout moved what's on screen.
    fresh: bool = false,
    /// The book's own words a minute this sitting's time left goes by, taken as the
    /// book opens or the device wakes (`begin_sitting`): pages learned in the sitting
    /// move the book's speed, not the minutes shown, so they only ever fall while
    /// reading on. Null while the book is still learning it, which the footer says; the
    /// speed is taken the moment it's learned.
    wpm: ?u32 = null,
    clock: reading_clock.Clock = .{},

    /// The words on page `index` of `book`.
    pub fn words_on_page(p: *const Pace, book: Book, index: u32) u64 {
        const pages = book.paging.pages;
        assert(index < pages.len);
        assert(p.words.before.len == book.paragraphs.len + 1); // Counted for this book
        const start = p.words.at(book.paragraphs, pages[index]);
        const end_at = book.paging.page_end(index);
        const end = if (end_at) |e| p.words.at(book.paragraphs, e) else p.words.total();
        return end -| start;
    }

    /// Minutes left in the chapter and in the book from page `index` of `book`, of
    /// `chapters`, at this sitting's pace.
    pub fn time_left(
        p: *const Pace,
        book: Book,
        chapters: []const book_model.Chapter,
        index: u32,
    ) TimeLeft {
        const pages = book.paging.pages;
        assert(index < pages.len);
        const here = p.words.at(book.paragraphs, pages[index]);
        const book_minutes = stats.minutes_left(p.wpm, p.words.total() -| here);
        // Past the last chapter's start, the chapter runs to the book's end
        const chapter_minutes: ?u64 = if (chapters.len == 0)
            null
        else
            stats.minutes_left(p.wpm, p.words.chapter_left(chapters, here));
        if (p.wpm == null) assert(book_minutes == null); // Learning: none said
        return .{ .chapter = chapter_minutes, .book = book_minutes };
    }

    /// The words from `at` to the book's end, saved with the place for the library's
    /// time left.
    pub fn book_words_left(
        p: *const Pace,
        paragraphs: []const book_model.Paragraph,
        at: book_model.Pos,
    ) u64 {
        assert(at.para < paragraphs.len);
        const here = p.words.at(paragraphs, at);
        assert(here <= p.words.total());
        return p.words.total() - here;
    }

    /// How far in a place `words_left` words from the end is, by the words before it,
    /// for when the pages can't say: null for a book without words (pictures only).
    pub fn words_percent(p: *const Pace, words_left: u64) ?u32 {
        const total = p.words.total();
        assert(words_left <= total);
        if (total == 0) return null;
        const before = total - words_left;
        const in_percent: u32 = @intCast(before * 100 / total);
        assert(in_percent <= 100);
        return in_percent;
    }

    /// Whether page `index` of `book`, arrived at now, is read for the first time from
    /// its top: none of it read before, while the reader's speed is being learned.
    /// Pages gone past by running mode take its pace's time, which says nothing of the
    /// reader's speed in the hand.
    pub fn arrives_fresh(p: *const Pace, book: Book, index: u32) bool {
        assert(index < book.paging.pages.len);
        assert(p.words.before.len == book.paragraphs.len + 1); // Counted for this book
        if (!p.learns_speed) return false;
        const start = p.words.at(book.paragraphs, book.paging.pages[index]);
        const words = p.words_on_page(book, index);
        if (words == 0) return false;
        return !p.read.overlaps(start, start + words);
    }

    /// A sitting starts, as the book opens or the device wakes: its time left goes by
    /// the book's own speed as learned now. Whether that changed the minutes said.
    pub fn begin_sitting(p: *Pace) bool {
        assert(p.words.before.len > 0); // Counted as the book opened
        const was = p.wpm;
        p.wpm = p.book_speed.wpm();
        if (p.wpm) |w| assert(w > 0);
        return !std.meta.eql(was, p.wpm);
    }

    /// The book's speed and the words read, as saved with its place.
    pub fn read_saved(p: *Pace, saved: *const state.State) void {
        assert(p.words.before.len > 0); // Counted as the book opened, before its place
        p.book_speed = .of(saved.speed_pages, saved.speed_words, saved.speed_ms);
        const spread = saved.speed_spread_pages;
        p.book_speed.spread = .of(spread, saved.speed_spread_sum, saved.speed_spread_squares);
        p.read = .of(saved.read_spans);
        // As saved, or none when what's saved isn't a speed reading gives
        if (p.book_speed.pages > 0) assert(p.book_speed.pages == saved.speed_pages);
    }

    /// The book's speed and the words read, into `saved`, to be saved with the place.
    pub fn write_saved(p: *const Pace, saved: *state.State) void {
        assert(p.words.before.len > 0); // Counted as the book opened
        saved.speed_pages = p.book_speed.pages;
        saved.speed_words = p.book_speed.words;
        saved.speed_ms = p.book_speed.ms;
        saved.speed_spread_pages = p.book_speed.spread.pages;
        saved.speed_spread_sum = p.book_speed.spread.sum;
        saved.speed_spread_squares = p.book_speed.spread.squares;
        saved.read_spans = p.read.to_saved();
        assert(saved.speed_pages == p.book_speed.pages);
    }
};

test "a pace counts words by the pages: those on each, how far in, and which are fresh" {
    const paragraphs = [_]book_model.Paragraph{
        .{ .text = "one two three" },
        .{ .text = "four five" },
    };
    const before = [_]u64{ 0, 3, 5 };
    const pages = [_]book_model.Pos{ .{}, .{ .para = 1 } };
    const flowing: pagination.Flowing = .{ .pages_path = "", .book_print = 0 };
    const paging: pagination.Pagination = .{ .pages = &pages, .kind = .{ .flowing = flowing } };
    const book: Book = .{ .paragraphs = &paragraphs, .paging = &paging };
    var p: Pace = .{ .words = .{ .before = &before } };
    try std.testing.expectEqual(@as(u64, 3), p.words_on_page(book, 0));
    try std.testing.expectEqual(@as(u64, 2), p.words_on_page(book, 1));
    try std.testing.expectEqual(@as(?u32, 60), p.words_percent(2));
    // A page read before is never fresh, and none is while running moves on
    try std.testing.expect(p.arrives_fresh(book, 1));
    p.read.add(3, 5);
    try std.testing.expect(!p.arrives_fresh(book, 1));
    try std.testing.expect(p.arrives_fresh(book, 0));
    p.learns_speed = false;
    try std.testing.expect(!p.arrives_fresh(book, 0));
}
