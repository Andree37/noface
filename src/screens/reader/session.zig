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
const Table = @import("../../model/table.zig").Table;
const stats = @import("../../model/stats.zig");
const settings_model = @import("../../model/settings.zig");
const pagination = @import("pagination.zig");
const shown_store = @import("shown_store.zig");
const pace_mod = @import("pace.zig");
const chapters = @import("chapters.zig");
const bookmarks = @import("../../model/bookmarks.zig");
const icons = @import("../../ui/icons.zig");
const catalog = @import("../../model/catalog.zig");
const os = @import("../../sys/os.zig");
const state = @import("../../sys/state.zig");
const platform = @import("../../platform.zig");
const file = @import("../../sys/file.zig");
const hits_mod = @import("../../layout/hits.zig");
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
/// The footer, the band under a page: its counter and the time left, repainted alone when
/// the count arrives. A PDF's page is placed above it (pdf_place.zig `area`).
pub const footer_height_px = style.space.band;
const footer_baseline_above_bottom_px = style.space.wider;

comptime {
    assert(stats.read_spans_max == state.read_spans_max);
    assert(footer_baseline_above_bottom_px < footer_height_px);
    assert(back_button.above_bottom_px <= footer_height_px + back_button.clear_above_px);
    assert(counter_left_of_middle_px < style.screen.width_px / 2);
}

/// How the reader got to a page (back_button.zig).
pub const Move = back_button.Move;

/// What the log says as a book's layout in idle moments ends, its pages counted after it
/// (`Session.layout_step`): what a scenario waiting for it reads.
pub const laid_out_log = "laid out in the background: ";

/// What the log says of the minutes left in the book as a page is read on from, around the
/// number: scenarios follow them by it.
pub const time_left_log = struct {
    pub const start = "speed: ";
    pub const end = " min left";
};

/// The most steps drawing the pages either side of the one shown takes (`draw_near`): one
/// for each the page cache keeps besides it, and one that finds none left.
const near_steps_max = display.slots_count;

/// An open book: its text, its pages (`paging`) and where the reader is in them, its pace,
/// and what's kept with it (its place, highlights and bookmarks, the Back button).
pub const Session = struct {
    app: *app.App,
    paragraphs: []const book_model.Paragraph,
    tables: []const Table,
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
    /// The place as read when the book opened, then as last saved: each save changes it, so
    /// anything else kept with the place stays, and it's never read again.
    saved: state.State,
    chapters: []const book_model.Chapter = &.{},
    /// Its words, the reading clock and its speed (pace.zig).
    pace: pace_mod.Pace,
    /// Where the reader was before jumping elsewhere, for the Back button.
    back: back_button.Back = .{},
    /// Pages shown, for the clean refresh (`settings_model.clean_every_pages`).
    turns: u32 = 0,
    /// The drawing of the pages either side of the one shown, so a turn to either is a
    /// copy: while its refresh runs, then a step a tick.
    ahead: epd.Ahead = .{},
    /// A PDF's page being drawn ahead by the worker (`draw_near`), lent the book's view,
    /// the pages budget and the screen's decoders until it's taken back (`settle`).
    beside: ?Beside = null,

    /// A page being drawn by the worker: page `page`, by `job`, into `drawing`'s slot.
    const Beside = struct {
        page: u32,
        drawing: display.Display.Drawing,
        job: pdf_view.Job,
    };

    /// What became of a page drawn beside: still being drawn, or taken back, drawn whole or
    /// not.
    const Taken = enum { drawing, drawn, failed };

    /// How many pages there are so far: a page per break, which a book's paragraphs bound.
    pub fn page_count(s: *const Session) u32 {
        assert(s.paging.pages.len > 0);
        assert(s.paging.pages.len <= std.math.maxInt(u32));
        return @intCast(s.paging.pages.len);
    }

    pub fn layout_pending(s: *const Session) bool {
        assert(s.paging.pages.len > 0);
        assert(s.current < s.paging.pages.len);
        return s.paging.progress() != null;
    }

    /// One step of a layout running in idle moments. True once the whole book is laid out: pages
    /// count from the start, their breaks are to be saved, and the one shown is drawn again.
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
        flowing.progress = null;
        assert(s.current < s.paging.pages.len);
        const pages_key = page_store.key(s.app, flowing.book_print, s.book_text());
        assert(flowing.unsaved == null);
        const saved = try p.unforced(s.app, whole.pages, whole.before);
        flowing.unsaved = .{ .key = pages_key, .breaks = .{ .laid_out = saved } };
        log.info(
            laid_out_log ++ "{d} pages, {d} before the reader's place",
            .{ s.paging.pages.len, whole.before },
        );
        s.app.display.forget_pages();
        _ = try s.ensure(s.current, s.current);
        return true;
    }

    /// Saves what's derived of the book and not saved yet (pagination.zig `save`), encoded
    /// in `alloc`: only where the reader stops, never between taps.
    pub fn save_derived(s: *Session, alloc: std.mem.Allocator) void {
        assert(s.current < s.paging.pages.len);
        assert(s.beside == null);
        assert(s.pace.words.before.len == s.paragraphs.len + 1);
        s.paging.save(alloc, s.paragraphs, s.pace.words);
    }

    /// Saves the page a book laid out by its file is left on, as shown, so opening it again shows
    /// it at once (shown_store.zig). It's drawn and packed in `alloc`, as the book closes.
    pub fn save_shown(s: *Session, alloc: std.mem.Allocator) void {
        assert(s.current < s.paging.pages.len);
        assert(s.beside == null);
        const f = switch (s.paging.kind) {
            .fixed => |*f| f,
            .flowing => return,
        };
        const screen = s.app.display.screen;
        const size: shown_store.Size = .{ .width = screen.width, .height = screen.height };
        assert(size.width == f.view.area.width);
        const para = s.paging.pages[s.current].para;
        f.save_shown(alloc, &s.app.regions.pages_budget, para, size);
    }

    /// Puts the page number on the page on screen once it's known: only the footer is
    /// repainted.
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

    /// Lays out until page `index`, past the reader's, exists, or the book ends.
    pub fn layout_until(s: *Session, index: u32) LayoutError!void {
        assert(s.current < s.paging.pages.len);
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

    /// The reader leaves their page for `to`: its time goes to the book and the day's
    /// journal, it may teach the speed (`learn`), and it's read if it was up long enough.
    fn leave_page(s: *Session, to: u32) void {
        assert(to < s.paging.pages.len);
        assert(s.current < s.paging.pages.len);
        assert(to != s.current);
        const left_page = s.pace.clock.leave_page(now_us());
        const us = left_page.us;
        const counted = left_page.counted_seconds;
        const read_on = to == s.current + 1 and counted > 0;
        const journal_seconds: u32 = @intCast(@min(counted, std.math.maxInt(u32)));
        s.app.user.journal.add(s.app.today(), journal_seconds, if (read_on) 1 else 0);
        const left = s.current;
        const words = s.pace.words_on_page(s.paced(), left);
        const start = s.pace.words.at(s.paragraphs, s.paging.pages[left]);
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

    /// Page `index`, of `words`, first read in `us`, teaches the book's speed and the
    /// reader's. The sitting's pace changes only when this gave the first speed known.
    fn learn(s: *Session, index: u32, words: u64, us: u64) void {
        assert(s.pace.learns_speed);
        assert(index < s.paging.pages.len);
        const speed = &s.app.user.speed;
        const book_wpm_was = s.pace.book_speed.wpm();
        const book_pages_was = s.pace.book_speed.pages;
        s.pace.book_speed.record(words, us);
        speed.record(words, us);
        const taught = s.pace.book_speed.pages != book_pages_was;
        const said = if (taught) "taught" else "not taught, doesn't look like reading";
        log.info("speed: page {d} {s}", .{ index + 1, said });
        if (book_wpm_was == null) {
            const learned = s.pace.book_speed.wpm();
            if (learned) |w| log.info("speed: book learned, {d} wpm", .{w});
        }
        if (s.pace.wpm == null) s.begin_sitting();
        assert(index + 1 < s.paging.pages.len);
        const left_log = time_left_log.start ++ "{d}" ++ time_left_log.end;
        if (s.time_left(index + 1).book) |m| log.info(left_log, .{m});
    }

    /// A sitting starts, as the book opens or the device wakes: its time left goes by the
    /// book's speed as learned now, and pages drawn with other minutes are dropped.
    pub fn begin_sitting(s: *Session) void {
        assert(s.current < s.paging.pages.len);
        if (s.pace.begin_sitting()) s.app.display.forget_pages();
    }

    /// The book opened at `index`, from its top when `at_top`: whether the page is read for
    /// the first time there, going by the pages saved as read.
    pub fn opened_at(s: *Session, index: u32, at_top: bool) void {
        assert(index == s.current);
        s.pace.fresh = at_top and s.pace.arrives_fresh(s.paced(), index);
    }

    /// The page now shown isn't read from its top, after running or a new layout, so it
    /// teaches no speed.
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

    /// The book marked finished, or not (`state.mark`), saved with its place, and only kept
    /// once saved. Whether it was.
    pub fn save_marked(s: *Session, done: bool, device_last: u64) bool {
        var marked = s.saved;
        state.mark(&marked, done, device_last);
        if (!state.save(&s.place, marked)) return false;
        s.saved = marked;
        assert(s.saved.finished == done);
        return true;
    }

    /// The book's text as it's laid out.
    pub fn book_text(s: *const Session) paginate.Text {
        return .{
            .paragraphs = s.paragraphs,
            .tables = s.tables,
            .hyphenator = s.hyphenator,
        };
    }

    /// How far in the reader's page is, from 0 on the first to 100 on the last, or null
    /// while the page count isn't known. Whether the book is read is its mark's to say.
    pub fn percent(s: *const Session) ?u32 {
        assert(s.current < s.paging.pages.len);
        if (s.layout_pending()) return null;
        const last = s.paging.pages.len - 1;
        if (last == 0) return 0;
        const through: u32 = @intCast(@as(u64, s.current) * 100 / last);
        assert(through <= 100);
        assert((through == 100) == (s.current == last));
        return through;
    }

    /// The page the toolbar's chapter skip goes to, on or back, or null for nowhere
    /// (chapters.zig `skip`).
    pub fn chapter_skip(s: *const Session, forward: bool) ?u32 {
        assert(!s.layout_pending());
        const book: chapters.Book = .{
            .pages = s.paging.pages,
            .paragraphs = s.paragraphs,
            .chapters = s.chapters,
        };
        return chapters.skip(book, s.current, forward);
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

    /// Moves the reader's place to `at`, as running does, a page at a time so each counts
    /// as turned. Returns how many pages it went on.
    pub fn follow(s: *Session, at: book_model.Pos) !u32 {
        assert(at.para < s.paragraphs.len);
        if (s.layout_pending()) try s.layout_until(s.current + 2);
        var forward: u32 = 0;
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

    /// Moves to page `index`: every move comes through here, so reading time stays right.
    /// The page on screen is no move, its time goes on.
    pub fn set_page(s: *Session, index: u32, move: Move) void {
        check.thatf(index < s.paging.pages.len, "page {d} of {d}", .{ index, s.paging.pages.len });
        const settled = !s.layout_pending();
        const back_changed = s.back.note_move(s.paging.pages, s.current, index, move, settled);
        if (back_changed) s.app.display.forget_pages();
        if (index != s.current) s.leave_page(index);
        s.current = index;
        s.anchor = s.paging.pages[index];
        assert(s.current == index);
    }

    /// The picture at a point on the page on screen, if any, the page drawn again first if
    /// its drawing was dropped.
    pub fn picture_at(s: *Session, x: i32, y: i32) !?book_model.Image {
        _ = try s.ensure(s.current, s.current);
        const slot = s.app.display.slot_for(s.current) orelse return null;
        assert(slot.page.? == s.current);
        const para = slot.hits.picture_at(x, y) orelse return null;
        assert(para < s.paragraphs.len);
        return s.paragraphs[para].image;
    }

    pub fn reference_at(s: *Session, x: i32, y: i32) ?u32 {
        assert(s.current < s.paging.pages.len);
        const slot = s.app.display.slot_for(s.current) orelse return null;
        assert(slot.page.? == s.current);
        return slot.hits.find(x, y, style.reading.mark_reach);
    }

    /// Where a touch counts as the Back button's although a resting thumb's is passed over
    /// there.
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

    /// "12 min left in chapter" on the left of the footer, where the Back button isn't, and
    /// the book's on the right, or that the speed is still being learned.
    fn draw_time_left(s: *const Session, page: Page, index: u32) !void {
        assert(index < s.paging.pages.len);
        assert(s.app.user.settings.time_left);
        const a = s.app;
        const left = s.time_left(index);
        const y: i32 = @intCast(a.display.screen.height - footer_baseline_above_bottom_px);
        const margin: f32 = @floatFromInt(a.layout.margin_x);
        var minutes_buffer: stats.Minutes = undefined;
        var line: [64]u8 = undefined;
        if (left.chapter) |m| if (s.back.place == null) {
            const minutes = stats.format_minutes(&minutes_buffer, m);
            const t = line_of(&line, "{s} left in chapter", .{minutes});
            try a.footer.draw(page, margin, y, t);
        };
        var t: []const u8 = "Learning reading speed";
        if (left.book) |m| {
            const minutes = stats.format_minutes(&minutes_buffer, m);
            t = line_of(&line, "{s} left in book", .{minutes});
        }
        const right: f32 = @as(f32, @floatFromInt(a.display.screen.width)) - margin;
        try a.footer.draw(page, right - try a.footer.measure(t), y, t);
    }

    /// Page `index` drawn, or as the cache has it, once a page drawn beside is taken back:
    /// it may be this one. Its slot is given up from the window around `center`.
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
        assert(a.layout.marks.len == 0);
        var layout = s.book_text().layout(a, s.page_end(index));
        layout.marks = s.notes.marks.items;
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
        assert(kept);
        return drawing.slot.buf;
    }

    /// Draws what goes over page `index` in `page`: its counter once every page is laid
    /// out, a bookmark's ribbon, the time left and the Back button.
    fn draw_over(s: *Session, page: Page, index: u32) !void {
        assert(index < s.paging.pages.len);
        const a = s.app;
        assert(page.width == a.display.screen.width);
        const pages: u32 = @intCast(s.paging.pages.len);
        const most = std.math.maxInt(u32);
        var label: [std.fmt.count("{d} / {d}", .{ most, most })]u8 = undefined;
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

    /// The reader's page, drawn, lent from the page cache to a sheet drawn over it. It
    /// stays that page while the sheet is open, which the sheet checks as it uses it.
    pub fn lend_current(s: *Session) !display.Backdrop {
        const pixels = try s.ensure(s.current, s.current);
        const a = s.app;
        for (&a.display.slots, 0..) |*slot, i| {
            if (slot.buf.ptr != pixels.ptr) continue;
            assert(slot.page == s.current);
            return .{ .pixels = pixels, .lent = .{ .slot = @intCast(i), .drawn = slot.drawn } };
        }
        unreachable;
    }

    /// On a test run, says in the log where the page on screen put its first footnote mark,
    /// its first picture, and the words a test holds (screens/placed.zig).
    fn note_placed(s: *const Session, index: u32) void {
        if (!s.app.logs_placed) return;
        const slot = s.app.display.slot_for(index) orelse return;
        assert(slot.page == index);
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

    /// Shows page `index`, drawing the pages either side while its refresh runs, and logs
    /// how long the turn took from `touched`, the touch that asked for it, if one did.
    pub fn show(s: *Session, index: u32, move: Move, touched: ?Touch, force_clean: bool) !void {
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
        const shown = try a.display.screen.show_ahead(refresh, &s.ahead, near_work(s));
        s.note_placed(index);
        if (touched) |t| log_turn(index, t, shown, clean);
        assert(s.current == index);
    }

    /// Whether some of the pages either side of the one shown are still to be drawn.
    pub fn ahead_pending(s: *const Session) bool {
        if (s.beside != null) assert(s.ahead.pending());
        return s.ahead.pending();
    }

    /// Whether a page is still being drawn beside: the next step only waits, till the
    /// worker's wake says it's done (sys/worker.zig `wake_fd`).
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

    /// Draws one of the pages either side of the one shown, the next first, and says what it
    /// did: none left once both are drawn, or one couldn't be. A PDF's is drawn by the worker.
    fn draw_near(s: *Session) epd.Ahead.Did {
        if (s.beside != null) return did_of(s.take_beside());
        const page = s.near_undrawn() orelse return .none_left;
        switch (s.paging.kind) {
            .fixed => {
                s.post_beside(page);
                return did_of(s.take_beside());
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

    /// The page after the one shown, or the one before, that isn't drawn: null once both
    /// are.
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

    /// Lends the worker the drawing of PDF page `page` into a slot given up for it, till
    /// it's taken back (`Session.beside`). With no core for it, it's drawn as it's posted.
    fn post_beside(s: *Session, page: u32) void {
        assert(page < s.paging.pages.len);
        assert(s.beside == null);
        const a = s.app;
        assert(!a.work.busy());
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

    /// Takes back the page drawn beside, if it's done, and says what became of it.
    fn take_beside(s: *Session) Taken {
        assert(s.beside != null);
        if (!s.app.work.take()) return .drawing;
        return s.finish_beside();
    }

    /// Waits for the page drawn beside, if there is one, and takes it back, for anything
    /// that may use what it's lent. One that failed is drawn as it's turned to.
    pub fn settle(s: *Session) void {
        if (s.beside == null) return;
        s.app.work.finish();
        _ = s.finish_beside();
        assert(s.beside == null);
    }

    /// Whether a page is being drawn beside, not yet taken back.
    pub fn drawing_beside(s: *const Session) bool {
        return s.beside != null;
    }

    /// Takes back a page the worker is done with and what it was lent, and draws what goes
    /// over it. Failed, its slot holds no page; dropped meanwhile, a later step draws it.
    fn finish_beside(s: *Session) Taken {
        const beside = s.beside.?;
        assert(!s.app.work.busy());
        decoder_memory.take_back();
        s.beside = null;
        s.draw_over(beside.job.page, beside.page) catch |err| {
            log.info("page {d} not drawn ahead: {s}", .{ beside.page + 1, @errorName(err) });
            return .failed;
        };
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

/// Logs a turn to page `index` (counted from 0) from the touch that asked for it: how long
/// it was held, which a tap counts, then noface's own part and its refresh, `shown`.
fn log_turn(index: u32, touched: Touch, shown: epd.Shown, clean: bool) void {
    assert(index < std.math.maxInt(u32));
    assert(shown.done_us >= shown.queued_us);
    const page = index + 1;
    const took = touched.took(shown.queued_us, shown.done_us);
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

/// The first of `words`, in reading order, that a touch reaches below the top edge's strip,
/// and the first and last of the next paragraph's first line, if there is one.
fn words_placed(words: []const book_model.Word) WordsPlaced {
    var result: WordsPlaced = .{};
    const first = for (words, 0..) |w, i| {
        if (!touchable(w)) continue;
        if (middle_of_word(w).y >= touch_zones.top_zone) break i;
    } else return result;
    result.word = middle_of_word(words[first]);
    const second = for (words[first..], first..) |w, i| {
        if (touchable(w) and w.para != words[first].para) break i;
    } else return result;
    const line_y = words[second].y;
    const para = words[second].para;
    var last = second;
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
    const in_strip: book_model.Word =
        .{ .x = 100, .y = 0, .w = 50, .h = 40, .para = 0, .start = 0, .end = 4 };
    const zero_width_first: book_model.Word =
        .{ .x = 100, .y = top, .w = 0, .h = 40, .para = 0, .start = 5, .end = 8 };
    const words = [_]book_model.Word{
        in_strip,
        zero_width_first,
        .{ .x = 160, .y = top, .w = 60, .h = 40, .para = 0, .start = 8, .end = 12 },
        .{ .x = 100, .y = line, .w = 80, .h = 40, .para = 1, .start = 0, .end = 5 },
        .{ .x = 200, .y = line, .w = 40, .h = 40, .para = 1, .start = 6, .end = 9 },
        .{ .x = 260, .y = line, .w = 0, .h = 40, .para = 1, .start = 9, .end = 12 },
        .{ .x = 100, .y = line + 50, .w = 40, .h = 40, .para = 1, .start = 13, .end = 16 },
    };
    const found = words_placed(&words);
    try std.testing.expectEqual(style.Point{ .x = 190, .y = top + 20 }, found.word.?);
    try std.testing.expectEqual(style.Point{ .x = 140, .y = line + 20 }, found.paragraph.?);
    try std.testing.expectEqual(style.Point{ .x = 220, .y = line + 20 }, found.paragraph_end.?);
    const none_reached = [_]book_model.Word{zero_width_first};
    try std.testing.expectEqual(@as(?style.Point, null), words_placed(&none_reached).word);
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
fn has_room(h: hits_mod.Hit) bool {
    return h.w > 0 and h.h > 0;
}

/// The middle of what a hit covers.
fn middle_of(h: hits_mod.Hit) style.Point {
    assert(h.w > 0);
    assert(h.h > 0);
    return .{ .x = h.x + @divTrunc(h.w, 2), .y = h.y + @divTrunc(h.h, 2) };
}

/// Saves what reading the book has taught, the speed and the day's reading: only where the
/// reader stops, as each is a write on the user drive.
pub fn save_learned(s: *const Session) void {
    assert(s.current < s.paging.pages.len);
    s.app.user.save_speed();
    s.app.user.save_journal();
}

/// Saves the reader's place, `s.anchor`, and stops the reading clock. How far in goes by
/// the words when `percent_by_pages` is null. Whether the drive took it.
pub fn save_progress(progress: *catalog.Progress, s: *Session, percent_by_pages: ?u32) bool {
    assert(s.current < s.paging.pages.len);
    assert(s.anchor.para < s.paragraphs.len);
    s.pause_clock();
    const seconds = s.seconds_read_total();
    const pos = s.anchor;
    if (percent_by_pages) |p| assert(p <= 100);
    const words_left = s.book_words_left(pos);
    const by_words = s.pace.words_percent(words_left);
    const percent = percent_by_pages orelse by_words orelse progress.percent;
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
    saved.numbering = state.numbering_now;
    saved.outside_end = platform.reading_place.end(s.paragraphs);
    s.pace.write_saved(&saved);
    const place_saved = state.save(&s.place, saved);
    s.saved = saved;
    if (!place_saved) return false;
    progress.percent = percent;
    progress.last = now;
    progress.seconds_read = seconds;
    progress.words_left = words_left;
    progress.wpm = s.pace.book_speed.wpm();
    return true;
}

/// The last paragraph with any of it on the page from `start` to `end`, the next page's
/// start, or null for the book's last page.
fn last_para_on(start: book_model.Pos, end: ?book_model.Pos, paragraphs: u32) u32 {
    assert(start.para < paragraphs);
    const e = end orelse return paragraphs - 1;
    assert(start.is_before(e));
    const last = if (e.byte == 0) e.para - 1 else e.para;
    assert(last >= start.para);
    assert(last < paragraphs);
    return last;
}

test "a page ends at the paragraph before the next page's, when that one starts it" {
    const start: book_model.Pos = .{ .para = 1 };
    const next_at_a_paragraph: book_model.Pos = .{ .para = 3 };
    const next_within_a_paragraph: book_model.Pos = .{ .para = 3, .byte = 9 };
    try std.testing.expectEqual(@as(u32, 2), last_para_on(start, next_at_a_paragraph, 5));
    try std.testing.expectEqual(@as(u32, 3), last_para_on(start, next_within_a_paragraph, 5));
    try std.testing.expectEqual(@as(u32, 4), last_para_on(start, null, 5));
}

/// Where a session's pages point while they're laid out again, and should that fail: the
/// book's start, a page that always exists.
const pages_fallback = [_]book_model.Pos{.{}};

/// Lays the book out again after a text setting changed, at the reader's place. A setting
/// that can't be used is put back, and the reader told. Saving it is the caller's.
pub fn relayout(a: *app.App, s: *Session) !void {
    assert(s.current < s.paging.pages.len);
    assert(s.beside == null);
    assert(a.regions.pages_budget.region.?.kind == .bump);
    a.apply_settings() catch |err| {
        log.info("settings failed: {s}", .{@errorName(err)});
        a.user.settings = a.user.saved_settings();
        try a.apply_settings();
        app.show_notice(a, "That setting couldn't be used here.");
        return;
    };
    a.display.forget_pages();
    switch (s.paging.kind) {
        .fixed => return,
        .flowing => try relayout_flowing(a, s),
    }
}

/// Lays out a book of noface's again, in the pages region emptied first, so changing
/// settings takes no more memory: breaks not saved yet, which may lie in it, are saved first.
fn relayout_flowing(a: *app.App, s: *Session) !void {
    const flowing = s.paging.flowing();
    const t0 = now_us();
    const pages_key = page_store.key(a, flowing.book_print, s.book_text());
    s.save_derived(a.regions.pages_budget.allocator());
    flowing.progress = null;
    s.paging.pages = &pages_fallback;
    s.current = 0;
    s.not_fresh();
    assert(flowing.unsaved == null);
    a.regions.pages_budget.reset(.keep);
    const alloc = a.regions.pages_budget.allocator();
    const book = page_store.book_key(flowing.book_print);
    const stored = page_store.load(alloc, flowing.pages_path, book, pages_key, s.paragraphs);
    const saved_pages = if (stored) |saved| saved.pages else null;
    if (saved_pages) |pages| {
        s.paging.pages = pages;
        s.current = book_model.page_containing(s.paging.pages, s.anchor.para, s.anchor.byte);
        if (!stored.?.latest) flowing.unsaved = .{ .key = pages_key, .breaks = .reused };
    } else if (try paginate.Progressive.start(a, alloc, s.book_text(), s.anchor)) |started| {
        const p = try alloc.create(paginate.Progressive);
        p.* = started;
        flowing.progress = p;
        s.paging.pages = p.pages();
        s.current = 0;
    } else {
        s.paging.pages = try paginate.book(a, alloc, s.book_text());
        s.current = book_model.page_containing(s.paging.pages, s.anchor.para, s.anchor.byte);
        assert(flowing.unsaved == null);
        flowing.unsaved = .{ .key = pages_key, .breaks = .{ .laid_out = s.paging.pages } };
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
