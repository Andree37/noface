//! An open book: its pages, where the reader is, and its highlights.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.session);
const line_of = @import("../../text/line.zig").of;
const page_store = @import("page_store.zig");
const pdf_view = @import("pdf_view.zig");
const hyphen = @import("../../layout/hyphen.zig");
const paginate = @import("paginate.zig");
const check = @import("../../base/check.zig");
const Page = @import("../../gfx/page.zig").Page;
const book_model = @import("../../model/book.zig");
const stats = @import("../../model/stats.zig");
const settings_model = @import("../../model/settings.zig");
const pagination = @import("pagination.zig");
const shown_store = @import("shown_store.zig");
const pace_mod = @import("pace.zig");
const bookmarks = @import("../../model/bookmarks.zig");
const icons = @import("../../ui/icons.zig");
const catalog = @import("../../model/catalog.zig");
const os = @import("../../sys/os.zig");
const state = @import("../../sys/state.zig");
const platform = @import("../../platform.zig");
const file = @import("../../sys/file.zig");
const text = @import("../../layout/text.zig");
const now_us = os.now_us;
const unix_time = os.unix_time;
const app = @import("../../app.zig");
const display = @import("../../display.zig");
const style = @import("../../ui/style.zig");
const Touch = @import("../../input/action.zig").Touch;
const back_button = @import("back_button.zig");
const placed = @import("../placed.zig");
const book_notes = @import("book_notes.zig");
const epd = @import("../../epd/screen.zig");
const decoder_memory = @import("../../gfx/decoder_memory.zig");
const touch_zones = @import("../../input/touch.zig");

/// The page counter in the footer's middle: its left, this far left of the middle.
const counter_left_of_middle_px = style.space.wide;
/// The footer: the page number and time left, repainted alone when the count arrives.
/// The band under a page: its counter, the time left. A PDF's page is placed above it
/// (pdf_place.zig `area`).
pub const footer_height_px = style.space.band;
const footer_baseline_above_bottom_px = style.space.wider;

comptime {
    // The spans read are saved with the place as they're kept
    assert(stats.read_spans_max == state.read_spans_max);
    assert(footer_baseline_above_bottom_px < footer_height_px);
    // The Back button sits in the footer, its clearing over the footer's top at most
    assert(back_button.above_bottom_px <= footer_height_px + back_button.clear_above_px);
    assert(counter_left_of_middle_px < style.screen.width_px / 2);
}

/// How the reader got to a page (back_button.zig).
pub const Move = back_button.Move;

/// What the log says as a book's layout in idle moments ends, its pages counted after
/// it (`Session.layout_step`): what a scenario waiting for it reads.
pub const laid_out_log = "laid out in the background: ";

/// What the log says of the minutes left in the book as a page is read on from, between
/// these two and around the number: what a scenario follows them by.
pub const time_left_log = struct {
    pub const start = "speed: ";
    pub const end = " min left";
};

/// The most steps drawing the pages either side of the one shown takes (`draw_near`): one
/// for each of those the page cache keeps besides it, and the one that finds none left.
const near_steps_max = display.slots_count;

/// An open book: its text, its pages and where the reader is in them, its pace, and
/// what's kept with it (its place, highlights and bookmarks, the Back button). Its
/// pages, and what's derived of them still to save, are `paging`'s; its words, the
/// reading clock and the speed `pace`'s; this composes them as the reader reads.
pub const Session = struct {
    app: *app.App,
    paragraphs: []const book_model.Paragraph,
    /// The hyphenation of the book's language, or none: the book's, never the App's.
    hyphenator: ?*const hyphen.Hyphenator,
    /// The book's pages, by its kind (pagination.zig).
    paging: pagination.Pagination,
    current: u32,
    /// What the reader is at. Settings changes keep to this, not the page edge.
    anchor: book_model.Pos,
    /// Highlights and bookmarks, and where they are kept.
    notes: book_notes.BookNotes = .{},
    /// The book's place file, as read when it opened: never saved over if unreadable.
    place: file.Kept,
    /// The place as read when the book opened, then as last saved: each save changes
    /// it, so anything else kept with the place is kept too, and it's never read again.
    saved: state.State,
    chapters: []const book_model.Chapter = &.{},
    /// Its words, the reading clock and its speed (pace.zig).
    pace: pace_mod.Pace,
    /// Where the reader was before jumping elsewhere, for the Back button.
    back: back_button.Back = .{},
    turns: u32 = 0, // Pages shown, for the clean refresh (`settings_model.clean_every_pages`)
    /// Drawing the pages either side of the one shown, so a turn to either is a copy:
    /// while its refresh runs, then a step a tick (`epd.Ahead`), the reader's.
    ahead: epd.Ahead = .{},
    /// A PDF's page being drawn ahead by the worker (`draw_near`), lent the book's view,
    /// the pages budget and the screen's decoders until it's taken back (`take_beside`,
    /// `settle`): null with none.
    beside: ?Beside = null,
    /// A turn asked while the panel still refreshed the page before (`turn_to`), to show
    /// once it's free (`show_kept`): null with none.
    kept: ?Kept = null,

    /// A turn kept: the page it leads to, other than the one shown, and the touch that
    /// asked for the first of the turns summed into it, which its log line is timed from.
    pub const Kept = struct { page: u32, touched: Touch };

    /// A page being drawn by the worker: page `page`, by `job`, into `drawing`'s slot.
    const Beside = struct {
        page: u32,
        drawing: display.Display.Drawing,
        job: pdf_view.Job,
    };

    /// What became of a page drawn beside, looked at (`take_beside`): still being drawn,
    /// or taken back, drawn whole, or not, to be drawn as it's turned to.
    const Taken = enum { drawing, drawn, failed };

    /// How many pages there are so far: a page per break, which a book's paragraphs bound.
    pub fn page_count(s: *const Session) u32 {
        assert(s.paging.pages.len > 0);
        assert(s.paging.pages.len <= std.math.maxInt(u32));
        return @intCast(s.paging.pages.len);
    }

    pub fn layout_pending(s: *const Session) bool {
        // A book has a page from the moment it opens, and the reader is on one
        assert(s.paging.pages.len > 0);
        assert(s.current < s.paging.pages.len);
        return s.paging.progress() != null;
    }

    /// One step of a layout running in the background, for an idle moment. Once the
    /// whole book is laid out, it takes over: page numbers count from the start and
    /// the breaks are saved. True when that just happened, so whatever is on screen
    /// can show the page count it was missing. Taking over forgets the pages drawn so
    /// far, so the one on screen is drawn again at once: whatever is over it (a
    /// highlight's handles, a tap on a link) hit-tests its words.
    pub fn layout_step(s: *Session) !bool {
        assert(s.current < s.paging.pages.len);
        const p = s.paging.progress() orelse return false;
        const flowing = s.paging.flowing();
        try p.step(s.app);
        s.paging.pages = p.pages();
        if (!p.done()) return false;
        const whole = try p.joined();
        s.paging.pages = whole.pages;
        s.current += whole.before;
        // A turn kept counts its page as the reader's place does: from the book's start
        if (s.kept) |*kept| kept.page += whole.before;
        flowing.progress = null;
        assert(s.current < s.paging.pages.len);
        const pages_key = page_store.key(s.app, flowing.book_print, s.book_text());
        // Saved as the book falls, without the break forced at the place for this open,
        // once the reader stops; a settings change saved those before it
        assert(flowing.unsaved == null);
        const saved = try p.unforced(s.app, whole.pages, whole.before);
        flowing.unsaved = .{ .key = pages_key, .breaks = .{ .laid_out = saved } };
        log.info(
            laid_out_log ++ "{d} pages, {d} before the reader's place",
            .{ s.paging.pages.len, whole.before },
        );
        s.app.display.forget_pages(); // Indexes moved, so pages drawn so far are stale
        _ = try s.ensure(s.current, s.current);
        return true;
    }

    /// Saves what's derived of the book and not saved yet (pagination.zig `save`),
    /// encoded in `alloc`: where the reader stops (locking, closing), never between taps.
    pub fn save_derived(s: *Session, alloc: std.mem.Allocator) void {
        assert(s.current < s.paging.pages.len);
        assert(s.beside == null); // The view the event loop's
        // Counted as the book opened, whichever pages are saved
        assert(s.pace.words.before.len == s.paragraphs.len + 1);
        s.paging.save(alloc, s.paragraphs, s.pace.words);
    }

    /// Saves the page a book laid out by its file is left on, as shown, so opening it
    /// again shows it at once (shown_store.zig), drawn and packed in `alloc`: as the
    /// book closes, where its time is the library's opening, never the lock screen's.
    pub fn save_shown(s: *Session, alloc: std.mem.Allocator) void {
        assert(s.current < s.paging.pages.len);
        assert(s.beside == null); // The view and the pages budget the event loop's
        const f = switch (s.paging.kind) {
            .fixed => |*f| f,
            .flowing => return, // Laid out by noface: its pages are drawn as they're laid
        };
        const screen = s.app.display.screen;
        const size: shown_store.Size = .{ .width = screen.width, .height = screen.height };
        assert(size.width == f.view.area.width);
        const para = s.paging.pages[s.current].para;
        f.save_shown(alloc, &s.app.regions.pages_budget, para, size);
    }

    /// Puts the page number on the page on screen once it's known: only the footer
    /// changes, so only it repaints.
    pub fn show_footer(s: *Session) !void {
        assert(s.current < s.paging.pages.len);
        @memcpy(s.app.display.screen.pixels, try s.ensure(s.current, s.current));
        const footer_top = s.app.display.screen.height - footer_height_px;
        assert(footer_top < s.app.display.screen.height);
        try s.app.display.show_band(footer_top, s.app.display.screen.height - footer_top);
    }

    /// What laying out a first open's pages can fail with (`layout_step`).
    pub const LayoutError = @typeInfo(@typeInfo(@TypeOf(layout_step)).@"fn".return_type.?)
        .error_union.error_set;

    /// Lays out until page `index` exists, or the book ends, for turning on.
    pub fn layout_until(s: *Session, index: u32) LayoutError!void {
        assert(s.current < s.paging.pages.len);
        // Only turning on waits for pages: the ones before are there
        assert(index > s.current);
        while (s.paging.progress()) |p| {
            if (index < s.paging.pages.len) return;
            if (p.forward_done()) return;
            _ = try s.layout_step();
        }
    }

    /// Finishes a first open's layout now, before anything that needs every page.
    pub fn finish_layout(s: *Session) !void {
        while (s.layout_pending()) _ = try s.layout_step();
        assert(s.paging.progress() == null);
        assert(s.current < s.paging.pages.len);
    }

    /// The book's text and pages as its pace counts through them.
    fn paced(s: *const Session) pace_mod.Book {
        assert(s.paging.pages.len > 0);
        return .{ .paragraphs = s.paragraphs, .paging = &s.paging };
    }

    /// Minutes left in the chapter and in the book from a page, once speed is known.
    pub fn time_left(s: *const Session, index: u32) pace_mod.TimeLeft {
        assert(index < s.paging.pages.len);
        return s.pace.time_left(s.paced(), s.chapters, index);
    }

    /// The words from `at` to its chapter's end, for running's minutes left
    /// (reader/run.zig). A book without chapters is one.
    pub fn chapter_words_left(s: *const Session, at: book_model.Pos) u64 {
        assert(at.para < s.paragraphs.len);
        return s.pace.words.chapter_left(s.chapters, s.pace.words.at(s.paragraphs, at));
    }

    /// The words from `at` to the book's end, saved with the place for the library's
    /// time left.
    pub fn book_words_left(s: *const Session, at: book_model.Pos) u64 {
        return s.pace.book_words_left(s.paragraphs, at);
    }

    /// The page being left for page `to`: its time goes to the book and the day's
    /// journal, a page read for the first time and through to the next teaches the
    /// book's speed and the reader's, and a page on screen long enough to be read is
    /// read, however it was left.
    fn leave_page(s: *Session, to: u32) void {
        assert(to < s.paging.pages.len);
        assert(s.current < s.paging.pages.len);
        assert(to != s.current); // Staying on the page isn't leaving it (`set_page`)
        const left_page = s.pace.clock.leave_page(now_us());
        const us = left_page.us;
        const counted = left_page.counted_seconds;
        // The day's journal: the time, and the page when it was read on to the next
        const read_on = to == s.current + 1 and counted > 0;
        const journal_seconds: u32 = @intCast(@min(counted, std.math.maxInt(u32)));
        s.app.user.journal.add(s.app.today(), journal_seconds, if (read_on) 1 else 0);
        const left = s.current;
        const words = s.pace.words_on_page(s.paced(), left);
        const start = s.pace.words.at(s.paragraphs, s.paging.pages[left]);
        // Read through to the next page, from its top, the first time; time on a
        // picture isn't reading speed
        if (to == left + 1) {
            if (!s.pace.fresh) {
                log.info("speed: page {d} not taught, read before", .{left + 1});
            } else if (s.page_has_picture(left)) {
                log.info("speed: page {d} not taught, a picture", .{left + 1});
            } else {
                s.learn(left, words, us);
            }
        }
        if (words > 0 and stats.seen(us)) s.pace.read.add(start, start + words);
        s.pace.fresh = s.pace.arrives_fresh(s.paced(), to);
    }

    /// Page `index`, of `words`, read for the first time in `us`, teaches the book's
    /// speed and the reader's. The sitting's pace stays (`pace`), unless this gave the
    /// first speed known: pages drawn ahead then show time left, so they're drawn again.
    fn learn(s: *Session, index: u32, words: u64, us: u64) void {
        assert(s.pace.learns_speed);
        assert(index < s.paging.pages.len);
        const speed = &s.app.user.speed;
        const book_wpm_was = s.pace.book_speed.wpm();
        const book_pages_was = s.pace.book_speed.pages;
        s.pace.book_speed.record(words, us);
        speed.record(words, us);
        // Said, so the on-device tests can follow it (tools/e2e/speed.e2e)
        const taught = s.pace.book_speed.pages != book_pages_was;
        const said = if (taught) "taught" else "not taught, doesn't look like reading";
        log.info("speed: page {d} {s}", .{ index + 1, said });
        if (book_wpm_was == null) {
            const learned = s.pace.book_speed.wpm();
            if (learned) |w| log.info("speed: book learned, {d} wpm", .{w});
        }
        if (s.pace.wpm == null) s.begin_sitting();
        // Said, so the scenarios can tell the minutes shown only fall (scenarios/reading.zig)
        assert(index + 1 < s.paging.pages.len); // Learned on reading on to the next page
        const left_log = time_left_log.start ++ "{d}" ++ time_left_log.end;
        if (s.time_left(index + 1).book) |m| log.info(left_log, .{m});
    }

    /// A sitting starts, as the book opens or the device wakes: its time left goes by
    /// the book's own speed as learned now. Pages drawn ahead are drawn again when that
    /// changes the minutes they'd show.
    pub fn begin_sitting(s: *Session) void {
        assert(s.current < s.paging.pages.len);
        if (s.pace.begin_sitting()) s.app.display.forget_pages();
    }

    /// The book opened at `index`, from its top when `at_top`: whether it's read for
    /// the first time there. Pages before it were read before only if saved so.
    pub fn opened_at(s: *Session, index: u32, at_top: bool) void {
        assert(index == s.current);
        s.pace.fresh = at_top and s.pace.arrives_fresh(s.paced(), index);
    }

    /// Running took over from the reader, or a new layout changed what's on screen:
    /// the page now shown isn't read from its top, so it teaches no speed.
    pub fn not_fresh(s: *Session) void {
        s.pace.fresh = false;
        assert(!s.pace.fresh);
    }

    fn page_has_picture(s: *const Session, index: u32) bool {
        assert(index < s.paging.pages.len);
        const first = s.paging.pages[index].para;
        const end = s.paging.page_end(index);
        const last = last_para_on(s.paging.pages[index], end, @intCast(s.paragraphs.len));
        assert(first <= last);
        for (s.paragraphs[first .. last + 1]) |p| {
            if (p.image != null) return true;
        }
        return false;
    }

    /// Reading time so far, with the page in front of the reader.
    pub fn seconds_read_total(s: *Session) u64 {
        assert(s.current < s.paging.pages.len);
        return s.pace.clock.seconds_total(now_us());
    }

    /// Stops the reading clock while something covers the page, or the device sleeps.
    pub fn pause_clock(s: *Session) void {
        assert(s.current < s.paging.pages.len);
        s.pace.clock.stop(now_us());
    }

    /// Starts the clock again when the page is back in front of the reader.
    pub fn resume_clock(s: *Session) void {
        assert(s.current < s.paging.pages.len);
        s.pace.clock.start(now_us());
    }

    /// The book marked finished, or not (`state.mark`), saved with its place: kept only
    /// when the save lands, as the reader is told it didn't otherwise. Whether it did.
    pub fn save_marked(s: *Session, done: bool, device_last: u64) bool {
        var marked = s.saved;
        state.mark(&marked, done, device_last);
        if (!state.save(&s.place, marked)) return false;
        s.saved = marked;
        assert(s.saved.finished == done);
        return true;
    }

    /// The book's text as it's laid out: its paragraphs, and their hyphenation.
    pub fn book_text(s: *const Session) paginate.Text {
        return .{ .paragraphs = s.paragraphs, .hyphenator = s.hyphenator };
    }

    /// How far into the book the reader's page is, in percent, or null while a first
    /// open is still laid out and the page count isn't known.
    pub fn percent(s: *const Session) ?u32 {
        assert(s.current < s.paging.pages.len);
        if (s.layout_pending()) return null;
        const through: u32 = @intCast((@as(u64, s.current) + 1) * 100 / s.paging.pages.len);
        assert(through <= 100);
        return through;
    }

    /// Where a page ends: the next page's start, or null on the last page.
    pub fn page_end(s: *const Session, index: u32) ?book_model.Pos {
        assert(index < s.paging.pages.len);
        return s.paging.page_end(index);
    }

    /// The words of the current page as it was drawn, where each is on the screen:
    /// none while it isn't drawn.
    pub fn page_words(s: *const Session) []const book_model.Word {
        assert(s.current < s.paging.pages.len);
        const slot = s.app.display.slot_for(s.current) orelse return &.{};
        assert(slot.hits.word_count <= slot.hits.words.len);
        return slot.hits.words[0..slot.hits.word_count];
    }

    /// The reader's place moved to `at` by itself, as running mode moves on: the page
    /// holding it becomes the current one, page by page, so the reading time and the
    /// journal count as turning does, and the place is `at`, more exactly than its
    /// page's start. Returns how many pages it went on.
    pub fn follow(s: *Session, at: book_model.Pos) !u32 {
        assert(at.para < s.paragraphs.len);
        // On a first open, the pages ahead may not be laid out yet
        if (s.layout_pending()) try s.layout_until(s.current + 2);
        var forward: u32 = 0;
        // Each turn moves a page: bounded by the pages
        for (0..s.paging.pages.len) |_| {
            const pages = s.paging.pages;
            if (s.current + 1 < pages.len and !at.is_before(pages[s.current + 1])) {
                s.set_page(s.current + 1, .turn);
                forward += 1;
            } else if (s.current > 0 and at.is_before(s.paging.pages[s.current])) {
                s.set_page(s.current - 1, .turn);
            } else break;
        }
        assert(!at.is_before(s.paging.pages[s.current]) or s.current == 0);
        s.anchor = at;
        return forward;
    }

    pub fn is_bookmarked(s: *const Session, index: u32) bool {
        assert(index < s.paging.pages.len);
        assert(s.paging.pages.len > 0);
        const marks = s.notes.bookmarks.items;
        return bookmarks.any_on_page(marks, s.paging.pages[index], s.page_end(index));
    }

    /// Every move to another page comes through here, so reading time stays right. A
    /// move to the page on screen (running stopped on it, a refresh, Go To's row for
    /// it) is none: its time on screen goes on.
    pub fn set_page(s: *Session, index: u32, move: Move) void {
        check.thatf(index < s.paging.pages.len, "page {d} of {d}", .{ index, s.paging.pages.len });
        const settled = !s.layout_pending();
        // Pages are kept drawn with the button on or off: draw them again
        const back_changed = s.back.note_move(s.paging.pages, s.current, index, move, settled);
        if (back_changed) s.app.display.forget_pages();
        if (index != s.current) s.leave_page(index);
        s.current = index;
        s.anchor = s.paging.pages[index];
        assert(s.current == index);
    }

    /// The picture at a point on the page on screen, if any. The page is drawn again
    /// first if its drawing was dropped (a finished layout forgets them all).
    pub fn picture_at(s: *Session, x: i32, y: i32) !?book_model.Image {
        _ = try s.ensure(s.current, s.current);
        const slot = s.app.display.slot_for(s.current) orelse return null;
        // Just drawn: the slot holds the page on screen
        assert(slot.page.? == s.current); // Found by its page
        const para = slot.hits.picture_at(x, y) orelse return null;
        assert(para < s.paragraphs.len); // Set by layout, from this book's paragraphs
        return s.paragraphs[para].image;
    }

    pub fn reference_at(s: *Session, x: i32, y: i32) ?u32 {
        assert(s.current < s.paging.pages.len);
        const slot = s.app.display.slot_for(s.current) orelse return null;
        assert(slot.page.? == s.current); // Found by its page
        return slot.hits.find(x, y, style.reading.mark_reach);
    }

    /// Where touches count as the Back button although the thumb filter is on there.
    pub fn back_zone(s: *const Session) ?style.Rect {
        assert(s.current < s.paging.pages.len);
        return s.back.zone(s.app.display.screen.height);
    }

    pub fn on_back(s: *const Session, x: i32, y: i32) bool {
        assert(s.current < s.paging.pages.len);
        return s.back.hit(s.app.display.screen.height, x, y);
    }

    /// The page the Back button returns to.
    pub fn back_page(s: *const Session) ?u32 {
        assert(s.current < s.paging.pages.len);
        return s.back.page(s.paging.pages);
    }

    /// "12 min left in chapter" on the left of the footer, the book's on the right.
    fn draw_time_left(s: *const Session, page: Page, index: u32) !void {
        assert(index < s.paging.pages.len);
        assert(s.app.user.settings.time_left); // Only drawn when asked for
        const a = s.app;
        const left = s.time_left(index);
        const y: i32 = @intCast(a.display.screen.height - footer_baseline_above_bottom_px);
        const margin: f32 = @floatFromInt(a.layout.margin_x);
        var minutes_buffer: stats.Minutes = undefined;
        var line: [64]u8 = undefined;
        // The Back button takes the left side while it's there
        if (left.chapter) |m| if (s.back.place == null) {
            const minutes = stats.format_minutes(&minutes_buffer, m);
            const t = line_of(&line, "{s} left in chapter", .{minutes});
            try a.footer.draw(page, margin, y, t);
        };
        // Like a stock reader, say so while the speed is still being learned rather than guess.
        var t: []const u8 = "Learning reading speed";
        if (left.book) |m| {
            const minutes = stats.format_minutes(&minutes_buffer, m);
            t = line_of(&line, "{s} left in book", .{minutes});
        }
        const right: f32 = @as(f32, @floatFromInt(a.display.screen.width)) - margin;
        try a.footer.draw(page, right - try a.footer.measure(t), y, t);
    }

    /// Page `index` drawn, a cached one when it is: the page drawn beside taken back first
    /// (`settle`), as it may be this one, and what it was lent the event loop's again,
    /// to draw another with. A page not cached is drawn on the event loop, the slot for
    /// it given up from the window around `center`.
    pub fn ensure(s: *Session, index: u32, center: u32) ![]const u8 {
        check.thatf(index < s.paging.pages.len, "page {d} of {d}", .{ index, s.paging.pages.len });
        const count = s.paging.pages.len;
        check.thatf(center < count, "page {d} of {d}", .{ center, count });
        const a = s.app;
        if (a.display.slot_for(index)) |slot| return slot.buf;
        s.settle();
        if (a.display.slot_for(index)) |slot| return slot.buf;
        const drawing = a.display.begin_draw(index, center);
        const page = a.display.page(drawing.slot.buf);
        const hits = &drawing.slot.hits;
        // Drawn to end where the next page starts, as it was laid out: the page before
        // the reader's place was cut short there, and would otherwise run on into it
        // The App's layout, from the settings, with the book's own: its marks and its
        // hyphenation, which the App never holds
        assert(a.layout.marks.len == 0);
        assert(a.layout.hyphenator == null);
        var layout = a.layout;
        layout.marks = s.notes.marks.items;
        layout.hyphenator = s.hyphenator;
        layout.stop = s.page_end(index);
        switch (s.paging.kind) {
            .fixed => |f| {
                const para = s.paging.pages[index].para;
                const budget = &a.regions.pages_budget;
                const marks = layout.marks;
                pdf_view.draw(f.view, budget, para, page, f.shown, hits, marks, layout.underline);
            },
            .flowing => {
                const at = s.paging.pages[index];
                _ = try text.render_page(a.body, page, s.paragraphs, at, &layout, hits);
            },
        }
        try s.draw_over(page, index);
        const kept = a.display.end_draw(drawing, index);
        assert(kept); // Nothing drops the pages while the event loop draws one
        return drawing.slot.buf;
    }

    /// What's drawn over page `index`, its text or PDF page drawn into `page`: its
    /// counter, a bookmark's ribbon, the time left and the Back button.
    fn draw_over(s: *Session, page: Page, index: u32) !void {
        assert(index < s.paging.pages.len);
        const a = s.app;
        assert(page.width == a.display.screen.width);
        const pages: u32 = @intCast(s.paging.pages.len); // A book's pages fit a u32, as indexes
        const most = std.math.maxInt(u32);
        var label: [std.fmt.count("{d} / {d}", .{ most, most })]u8 = undefined;
        // Left out until the whole book is laid out, rather than a wrong number
        var counter: []const u8 = "";
        if (!s.layout_pending()) {
            counter = line_of(&label, "{d} / {d}", .{ index + 1, pages });
        }
        const x = @as(f32, @floatFromInt(a.display.screen.width / 2 - counter_left_of_middle_px));
        const y: i32 = @intCast(a.display.screen.height - footer_baseline_above_bottom_px);
        try a.footer.draw(page, x, y, counter);
        if (s.is_bookmarked(index)) icons.ribbon(page, a.display.screen.width);
        if (a.user.settings.time_left) try s.draw_time_left(page, index);
        if (s.back.place != null) {
            try s.back.draw_on(page, a.ui.small, s.paging.pages, !s.layout_pending());
        }
    }

    /// The page the reader is on, drawn, lent from the page cache to a sheet drawn over
    /// it. It stays that page while the sheet is open, as nothing under a sheet draws
    /// another page there; if something did, the sheet's next use of it stops on it.
    pub fn lend_current(s: *Session) !display.Backdrop {
        const pixels = try s.ensure(s.current, s.current);
        const a = s.app;
        for (&a.display.slots, 0..) |*slot, i| {
            if (slot.buf.ptr != pixels.ptr) continue;
            assert(slot.page == s.current);
            return .{ .pixels = pixels, .lent = .{ .slot = @intCast(i), .drawn = slot.drawn } };
        }
        unreachable; // `ensure` gives back one of the slots' pixels
    }

    /// Says in the log, on a test run, where the page on screen put its first footnote
    /// mark and its first picture, and the words a test holds, for tests to tap
    /// (screens/placed.zig). The reader's own runs log none of it.
    fn note_placed(s: *const Session, index: u32) void {
        if (!s.app.logs_placed) return;
        const slot = s.app.display.slot_for(index) orelse return;
        assert(slot.page == index); // Just drawn: the page on screen
        placed.shown(index);
        const hits = &slot.hits;
        if (hits.len > 0 and has_room(hits.items[0])) {
            placed.note(.note, middle_of(hits.items[0]));
        }
        if (hits.picture_count > 0 and has_room(hits.pictures[0])) {
            placed.note(.picture, middle_of(hits.pictures[0]));
        }
        note_placed_words(hits.words[0..hits.word_count]);
    }

    /// Shows page `index`, its refresh waited for, and logs how long the move took from
    /// `touched`, the touch that asked for it, if one did.
    pub fn show(s: *Session, index: u32, move: Move, touched: ?Touch, force_clean: bool) !void {
        assert(s.kept == null); // Shown before anything but a turn (the reader's `on_act`)
        try s.send(index, move, touched, force_clean);
        try s.app.display.screen.settle();
        assert(s.current == index);
    }

    /// The page the next turn counts from: where the turn kept leads, else the one shown.
    pub fn turn_from(s: *const Session) u32 {
        const kept = s.kept orelse return s.current;
        assert(kept.page != s.current);
        assert(kept.page < s.paging.pages.len);
        return kept.page;
    }

    /// A turn to page `target`, asked by `touched`, counted from the turn kept, if one
    /// is (`turn_from`): shown at once when the panel is free, its refresh not waited
    /// for, so a turn made while it runs is read at once; else kept, the page drawn
    /// while the panel refreshes, and shown once it's free (`show_kept`), so a burst of
    /// turns faster than the panel refreshes shows only the page they lead to. True when
    /// it was shown now; false when it was kept, or led back to the page shown.
    pub fn turn_to(s: *Session, target: u32, touched: Touch) !bool {
        assert(target < s.paging.pages.len);
        assert(target != s.turn_from()); // A turn that leads nowhere new isn't one
        const first = if (s.kept) |kept| kept.touched else touched;
        s.kept = null;
        if (target == s.current) return false; // Turned back to it: nothing to show
        if (!s.panel_busy()) {
            try s.send(target, .turn, first, false);
            assert(s.current == target);
            return true;
        }
        s.kept = .{ .page = target, .touched = first };
        _ = try s.ensure(target, s.current);
        assert(s.turn_from() == target);
        return false;
    }

    /// The turn kept shown, once the refresh in flight is done (`turn_to`).
    pub fn show_kept(s: *Session) !void {
        const kept = s.kept.?;
        assert(kept.page != s.current);
        assert(!s.panel_busy()); // Its pixels are never copied under a refresh running
        s.kept = null;
        try s.send(kept.page, .turn, kept.touched, false);
        assert(s.current == kept.page);
    }

    /// Whether the panel still refreshes what was sent last: a turn is kept till it's
    /// done (`turn_to`).
    pub fn panel_busy(s: *const Session) bool {
        return s.app.display.screen.busy();
    }

    /// Sends page `index` to the panel, not waiting for its refresh, and logs how long
    /// the move took from `touched`, the touch that asked for it, if one did. The pages
    /// either side are drawn while it refreshes (`near_work`).
    fn send(s: *Session, index: u32, move: Move, touched: ?Touch, force_clean: bool) !void {
        const a = s.app;
        s.set_page(index, move);
        assert(s.current == index);
        const buf = try s.ensure(index, index);
        @memcpy(a.display.screen.pixels, buf);
        a.stamp_clock();
        s.turns += 1;
        const due = s.turns % settings_model.clean_every_pages == 0;
        const clean = force_clean or (a.user.settings.refresh and due);
        const refresh: epd.Refresh = if (clean) .flash else .page;
        // The panel takes ~200 ms to change, the processor idle meanwhile: the pages
        // either side are drawn then, into their own slots, so the next turn is only a
        // copy; what the refresh leaves undone, the reader's ticks do (`step_ahead`)
        const sent = try a.display.screen.send_ahead(refresh, &s.ahead, near_work(s));
        s.note_placed(index);
        if (touched) |t| log_turn(index, t, sent, clean);
        assert(s.current == index);
    }

    /// Whether some of the pages either side of the one shown are still to be drawn.
    pub fn ahead_pending(s: *const Session) bool {
        if (s.beside != null) assert(s.ahead.pending()); // Taken back by a step
        return s.ahead.pending();
    }

    /// Whether a page drawn ahead is still being drawn beside the event loop: its next
    /// step only waits, till the worker's wake says it's done (sys/worker.zig `wake_fd`).
    pub fn waits_beside(s: *const Session) bool {
        if (s.beside == null) return false;
        return !s.app.work.done();
    }

    /// One step of drawing the pages either side of the one shown, for a tick.
    pub fn step_ahead(s: *Session) void {
        assert(s.ahead.pending());
        _ = s.ahead.step(near_work(s));
    }

    /// Drawing the pages either side of the one shown, as work ahead (`epd.Ahead`).
    fn near_work(s: *Session) epd.Ahead.Work {
        return .{ .context = s, .step = draw_near_step, .steps_max = near_steps_max };
    }

    fn draw_near_step(context: *anyopaque) epd.Ahead.Did {
        const s: *Session = @ptrCast(@alignCast(context));
        return s.draw_near();
    }

    /// Draws one of the pages either side of the one shown that isn't drawn, the next
    /// first, and says what it did (`epd.Ahead.Did`): none left once both are, or one
    /// couldn't be drawn, which is then drawn as it's turned to, saying why. One page
    /// a step, so a touch waits for one page at most: the steps yield between pages, to
    /// the refresh's end (`epd.Ahead`) and to the input between ticks. A page isn't cut
    /// into smaller steps, as its drawing can't be left and taken up again (a PDF's
    /// content is walked once, start to end); a PDF page's is bounded instead by the
    /// renderer's bound on a page's work (render/page_work.zig), past which the rest of
    /// it is passed over.
    ///
    /// A PDF's page is drawn by the worker (`post_beside`), beside the event loop where
    /// the device has a core to give it, so a touch waits for none: a step meanwhile
    /// only looks whether it's done, and takes it back once it is.
    fn draw_near(s: *Session) epd.Ahead.Did {
        if (s.beside != null) return did_of(s.take_beside());
        const page = s.near_undrawn() orelse return .none_left;
        switch (s.paging.kind) {
            .fixed => {
                s.post_beside(page);
                return did_of(s.take_beside()); // In turn, drawn as it was posted
            },
            .flowing => {
                _ = s.ensure(page, s.current) catch |err| {
                    log.info("page {d} not drawn ahead: {s}", .{ page + 1, @errorName(err) });
                    return .none_left;
                };
                return .piece;
            },
        }
    }

    /// The page after the one shown, else the one before, that isn't drawn: null once
    /// both are, or the book has neither.
    fn near_undrawn(s: *Session) ?u32 {
        const index = s.current;
        assert(index < s.paging.pages.len);
        const after: ?u32 = if (index + 1 < s.paging.pages.len) index + 1 else null;
        const before: ?u32 = if (index > 0) index - 1 else null;
        for ([_]?u32{ after, before }) |near| {
            const page = near orelse continue;
            if (s.app.display.slot_for(page) == null) return page;
        }
        return null;
    }

    /// Lends the worker the drawing of PDF page `page` into a slot given up for it
    /// (`pdf_view.Job`): the book's view, the pages budget, the screen's decoders, and
    /// the slot are its own until it's taken back (`take_beside`, `settle`), as are the
    /// book's marks, which nothing changes meanwhile. Run beside the event loop where
    /// the device has a core to give it, else as it's posted.
    fn post_beside(s: *Session, page: u32) void {
        assert(page < s.paging.pages.len);
        assert(s.beside == null);
        const a = s.app;
        assert(!a.work.busy()); // The library's covers settled as the book opened
        const f = &s.paging.kind.fixed;
        const drawing = a.display.begin_draw(page, s.current);
        s.beside = .{ .page = page, .drawing = drawing, .job = .{
            .view = f.view,
            .budget = &a.regions.pages_budget,
            .index = s.paging.pages[page].para,
            .page = a.display.page(drawing.slot.buf),
            .saved = f.shown,
            .hits = &drawing.slot.hits,
            .marks = s.notes.marks.items,
            .underline = a.layout.underline,
        } };
        decoder_memory.lend_beside();
        a.work.post(s.beside.?.job.job());
        assert(a.work.busy());
    }

    /// Takes back the page drawn beside, if it's done (`finish_beside`), and says what
    /// became of it.
    fn take_beside(s: *Session) Taken {
        assert(s.beside != null);
        if (!s.app.work.take()) return .drawing;
        return s.finish_beside();
    }

    /// Waits for the page drawn beside, if one is still drawn, and takes it back: for
    /// anything but a turn, which may use what it's lent (the reader's `on_act`), and
    /// for a page to draw on the event loop (`ensure`).
    pub fn settle(s: *Session) void {
        if (s.beside == null) return;
        s.app.work.finish();
        // A page not drawn whole is drawn as it's turned to, as `finish_beside` says
        _ = s.finish_beside();
        assert(s.beside == null);
    }

    /// Whether a page is being drawn beside, not yet taken back.
    pub fn drawing_beside(s: *const Session) bool {
        return s.beside != null;
    }

    /// The page drawn beside, done and taken back from the worker: the screen's decoders
    /// the event loop's again, what goes over the page drawn (`draw_over`), and the page
    /// kept as drawn, unless every page was dropped since it was posted (display.zig
    /// `end_draw`). Failed when what goes over it can't be drawn, saying why: the slot
    /// is left holding no page, to be drawn as it's turned to.
    fn finish_beside(s: *Session) Taken {
        const beside = s.beside.?;
        assert(!s.app.work.busy()); // Taken back
        decoder_memory.take_back();
        s.beside = null;
        s.draw_over(beside.job.page, beside.page) catch |err| {
            log.info("page {d} not drawn ahead: {s}", .{ beside.page + 1, @errorName(err) });
            return .failed;
        };
        // Dropped since it was posted: drawn again as a step finds it undrawn
        _ = s.app.display.end_draw(beside.drawing, beside.page);
        return .drawn;
    }
};

/// What a step drawing a page beside did (`epd.Ahead.Did`), by what became of it.
fn did_of(taken: Session.Taken) epd.Ahead.Did {
    return switch (taken) {
        .drawing => .waits,
        .drawn => .piece,
        .failed => .none_left,
    };
}

/// Logs a turn to page `index` (counted from 0) from the touch that asked for it, its
/// refresh `sent`. A tap on a page is taken as the finger lifts, so from the touch
/// counts the time it rested on the glass too: "held" says how long, and "lift to
/// queued" is noface's own part.
fn log_turn(index: u32, touched: Touch, sent: epd.Sent, clean: bool) void {
    assert(index < std.math.maxInt(u32)); // Shown as counted from 1
    assert(sent.ahead_us >= sent.queued_us); // Both on noface's own clock
    const page = index + 1;
    const took = touched.took(sent.queued_us);
    const note = if (clean) " (clean)" else "";
    log.info("turn to {d}: {f}{s}", .{ page, took, note });
}

/// Logs where a page's words a test holds or drags across were drawn (`words_placed`).
fn note_placed_words(words: []const book_model.Word) void {
    const found = words_placed(words);
    if (found.word) |at| placed.note(.word, at);
    if (found.paragraph) |at| placed.note(.paragraph, at);
    if (found.paragraph_end) |at| placed.note(.paragraph_end, at);
}

/// Where a page's words a test holds or drags across are; null for one it hasn't.
const WordsPlaced = struct {
    word: ?style.Point = null,
    paragraph: ?style.Point = null,
    paragraph_end: ?style.Point = null,
};

/// From `words`, as the page's layout put them in reading order: the first a touch
/// reaches as a word, below the top edge's strip, which opens the toolbar, and the first
/// and last of the first line of the next paragraph after it, when there is one. Only
/// words a finger can land on are taken.
fn words_placed(words: []const book_model.Word) WordsPlaced {
    var result: WordsPlaced = .{};
    // Bounded by the page's words
    const first = for (words, 0..) |w, i| {
        if (!touchable(w)) continue;
        if (middle_of_word(w).y >= touch_zones.top_zone) break i;
    } else return result; // None below the strip, or a page of only a picture
    result.word = middle_of_word(words[first]);
    // Bounded by the page's words
    const second = for (words[first..], first..) |w, i| {
        if (touchable(w) and w.para != words[first].para) break i;
    } else return result; // One paragraph only
    const line_y = words[second].y;
    const para = words[second].para;
    var last = second;
    // Bounded by the page's words: the line ends where a word starts lower down, or
    // another paragraph does; the last there is the last a finger can find
    for (words[second + 1 ..], second + 1..) |next, i| {
        if (next.y != line_y or next.para != para) break;
        if (touchable(next)) last = i;
    }
    assert(last >= second);
    assert(touchable(words[last]));
    result.paragraph = middle_of_word(words[second]);
    result.paragraph_end = middle_of_word(words[last]);
    return result;
}

test "the words placed skip what a finger can't land on, and the top edge's strip" {
    const top = touch_zones.top_zone;
    const line = top + 100;
    const words = [_]book_model.Word{
        // In the strip, then a zero-width space starting the first paragraph below it
        .{ .x = 100, .y = 0, .w = 50, .h = 40, .para = 0, .start = 0, .end = 4 },
        .{ .x = 100, .y = top, .w = 0, .h = 40, .para = 0, .start = 5, .end = 8 },
        .{ .x = 160, .y = top, .w = 60, .h = 40, .para = 0, .start = 8, .end = 12 },
        // The next paragraph's first line, ending in a zero-width word
        .{ .x = 100, .y = line, .w = 80, .h = 40, .para = 1, .start = 0, .end = 5 },
        .{ .x = 200, .y = line, .w = 40, .h = 40, .para = 1, .start = 6, .end = 9 },
        .{ .x = 260, .y = line, .w = 0, .h = 40, .para = 1, .start = 9, .end = 12 },
        .{ .x = 100, .y = line + 50, .w = 40, .h = 40, .para = 1, .start = 13, .end = 16 },
    };
    const found = words_placed(&words);
    try std.testing.expectEqual(style.Point{ .x = 190, .y = top + 20 }, found.word.?);
    try std.testing.expectEqual(style.Point{ .x = 140, .y = line + 20 }, found.paragraph.?);
    try std.testing.expectEqual(style.Point{ .x = 220, .y = line + 20 }, found.paragraph_end.?);
    // A page of words no finger can land on places none
    const empty = [_]book_model.Word{words[1]};
    try std.testing.expectEqual(@as(?style.Point, null), words_placed(&empty).word);
}

/// Whether a word takes up room a finger can land on: one drawn narrower than a pixel,
/// like a zero-width space or a soft hyphen, doesn't.
fn touchable(w: book_model.Word) bool {
    return w.w > 0 and w.h > 0;
}

fn middle_of_word(w: book_model.Word) style.Point {
    assert(w.w > 0);
    assert(w.h > 0);
    return .{ .x = w.x + @divTrunc(w.w, 2), .y = w.y + @divTrunc(w.h, 2) };
}

/// Whether a hit takes up room a finger can land on, as `touchable` for a word.
fn has_room(h: text.Hit) bool {
    return h.w > 0 and h.h > 0;
}

/// The middle of what a hit covers.
fn middle_of(h: text.Hit) style.Point {
    assert(h.w > 0);
    assert(h.h > 0);
    return .{ .x = h.x + @divTrunc(h.w, 2), .y = h.y + @divTrunc(h.h, 2) };
}

/// Saves what reading the book has taught: the reading speed and the day's reading.
/// Only on locking and closing, not with every place: each is a write on the user
/// drive, and a page turn would wait for it.
pub fn save_learned(s: *const Session) void {
    assert(s.current < s.paging.pages.len);
    s.app.user.save_speed();
    s.app.user.save_journal();
}

/// Saves the reader's place, `s.anchor`, which stays what they're at even while the
/// pages are being laid out again or failed to be. `percent` is how far in they are,
/// or null when the pages don't say (see `Session.percent`): then it's the words
/// before the place, as the time left saved with it is the words after. Whether the
/// place was saved: not when it was unreadable as the book opened, nor when the drive
/// didn't take it.
pub fn save_progress(progress: *catalog.Progress, s: *Session, percent_read: ?u32) bool {
    assert(s.current < s.paging.pages.len);
    assert(s.anchor.para < s.paragraphs.len);
    s.pause_clock(); // The reader's loop starts it again
    const seconds = s.seconds_read_total();
    const pos = s.anchor;
    if (percent_read) |p| assert(p <= 100);
    const words_left = s.book_words_left(pos);
    const percent = percent_read orelse s.pace.words_percent(words_left) orelse progress.percent;
    const now = unix_time();
    var saved = s.saved;
    saved.para = book_model.text_index(s.paragraphs, pos.para);
    saved.byte = pos.byte;
    saved.percent = percent;
    saved.opened = now;
    saved.seconds = seconds;
    saved.words_left = words_left;
    saved.finished = progress.finished;
    const back = s.back.place;
    saved.back_para = if (back) |b| book_model.text_index(s.paragraphs, b.para) else null;
    saved.back_byte = if (back) |b| b.byte else 0;
    saved.back_turns = s.back.turns_since_jump;
    saved.numbering = state.numbering_now; // The places above are numbered as now
    saved.outside_end = platform.reading_place.end(s.paragraphs);
    s.pace.write_saved(&saved);
    const place_saved = state.save(&s.place, saved);
    s.saved = saved; // What the next save changes, whether this one landed or not
    // The library shows what's saved: a place unreadable as the book opened isn't, nor
    // one the drive didn't take
    if (!place_saved) return false;
    progress.percent = percent;
    progress.last = now;
    progress.seconds_read = seconds;
    progress.words_left = words_left;
    progress.wpm = s.pace.book_speed.wpm();
    return true;
}

/// The last paragraph with any of it on the page from `start` to `end` (the next
/// page's start, or null for the book's last page): one the next page starts at its
/// first byte isn't on this one.
fn last_para_on(start: book_model.Pos, end: ?book_model.Pos, paragraphs: u32) u32 {
    assert(start.para < paragraphs);
    const e = end orelse return paragraphs - 1;
    assert(start.is_before(e)); // Pages only move forward
    const last = if (e.byte == 0) e.para - 1 else e.para;
    assert(last >= start.para);
    assert(last < paragraphs);
    return last;
}

test "a page ends at the paragraph before the next page's, when that one starts it" {
    // The next page starts with paragraph 3 (a picture, say): not on this page
    try std.testing.expectEqual(@as(u32, 2), last_para_on(.{ .para = 1 }, .{ .para = 3 }, 5));
    // The next page starts partway into paragraph 3: some of it is on this one
    const partway: book_model.Pos = .{ .para = 3, .byte = 9 };
    try std.testing.expectEqual(@as(u32, 3), last_para_on(.{ .para = 1 }, partway, 5));
    try std.testing.expectEqual(@as(u32, 4), last_para_on(.{ .para = 1 }, null, 5));
}

/// Where a session's pages point while a layout that failed partway had let go of the
/// old ones: the book's start, a page that always exists.
const pages_fallback = [_]book_model.Pos{.{}};

/// Re-lays out the book after a text setting changed, keeping the reading position.
/// The new pages go in the pages region, emptied first: the pages of the last change,
/// and of a layout still running for it, are no longer wanted, so changing settings
/// again and again takes no more memory. The caller saves the settings once the page
/// is drawn: a save on the user drive can take a while, and the drawing never waits.
pub fn relayout(a: *app.App, s: *Session) !void {
    assert(s.current < s.paging.pages.len);
    assert(s.beside == null); // From over the book, which waited for it
    assert(a.regions.pages_budget.region.?.kind == .bump);
    a.apply_settings() catch |err| {
        log.info("settings failed: {s}", .{@errorName(err)});
        a.user.settings = a.user.saved_settings();
        try a.apply_settings();
        // Said, so the tap isn't taken for one that did nothing; the page is as it was
        app.show_notice(a, "That setting couldn't be used here.");
        return;
    };
    a.display.forget_pages();
    switch (s.paging.kind) {
        // Laid out by its file: no setting of noface's moves its pages, and nothing of
        // it is in the memory a layout empties
        .fixed => return,
        .flowing => try relayout_flowing(a, s),
    }
}

/// A book noface lays out laid out again for the settings now, as `relayout` says.
fn relayout_flowing(a: *app.App, s: *Session) !void {
    const flowing = s.paging.flowing();
    const t0 = now_us();
    const pages_key = page_store.key(a, flowing.book_print, s.book_text());
    // Breaks laid out for the settings before may be in the pages region: saved first,
    // while the pages they were laid out as are still the session's
    s.save_derived(a.regions.pages_budget.allocator());
    flowing.progress = null; // A layout still running was for the old settings
    s.paging.pages = &pages_fallback;
    s.current = 0;
    s.not_fresh(); // The page now shown starts where the old one did, partway read
    a.regions.pages_budget.reset(.keep);
    const alloc = a.regions.pages_budget.allocator();
    const book = page_store.book_key(flowing.book_print);
    const stored = page_store.load(alloc, flowing.pages_path, book, pages_key, s.paragraphs);
    const saved_pages = if (stored) |saved| saved.pages else null;
    if (saved_pages) |pages| {
        s.paging.pages = pages; // Its words the same as those counted as the book opened
        s.current = book_model.page_containing(s.paging.pages, s.anchor.para, s.anchor.byte);
        // Used now: kept over those used longer ago when the reader next stops
        if (!stored.?.latest) flowing.unsaved = .{ .key = pages_key, .breaks = .reused };
    } else {
        // The reader's page at once, laid out from its first word with the new
        // settings; the rest follows in idle moments, as on a first open
        const p = try alloc.create(paginate.Progressive);
        // The anchor starts the page that was on screen, so a page is laid out from it
        p.* = (try paginate.Progressive.start(a, alloc, s.book_text(), s.anchor)).?;
        flowing.progress = p;
        s.paging.pages = p.pages();
        s.current = 0;
    }
    assert(s.paging.pages.len > 0);
    assert(s.current < s.paging.pages.len);
    log.info("relayout {s} in {d} ms", .{
        if (saved_pages != null) "from saved pages" else "first pages",
        (now_us() - t0) / std.time.us_per_ms,
    });
    log.info("relayout: page {d} of {d}, anchor {d}:{d}", .{
        s.current + 1,
        s.paging.pages.len,
        s.anchor.para,
        s.anchor.byte,
    });
}
