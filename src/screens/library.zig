//! The home screen: browsing the library, searching it, and opening books. The books
//! are loaded in books.zig, and what a book's sheet does is in book_actions.zig.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.library);
const catalog = @import("../model/catalog.zig");
const os = @import("../sys/os.zig");
const file = @import("../sys/file.zig");
const library = @import("../ui/library.zig");
const platform = @import("../platform.zig");
const now_us = os.now_us;
const app = @import("../app.zig");
const user_data = @import("../user_data.zig");
const display = @import("../display.zig");
const epd = @import("../epd/screen.zig");
const battery_screen = @import("battery.zig");
const panel = @import("panel.zig");
const sources_screen = @import("sources.zig");
const sync_page = @import("sync_page.zig");
const lock = @import("lock.zig");
const input_mod = @import("../input/action.zig");
const input_modes = @import("../input/modes.zig");
const screen = @import("screen.zig");
const typing = @import("typing.zig");
const reader = @import("reader.zig");
const keyboard = @import("../ui/keyboard.zig");
const search_sheet = @import("../ui/search_sheet.zig");
const password_screen = @import("password.zig");
const pin_screen = @import("pin.zig");
const reading_lists = @import("../reading_lists.zig");
const article_download = @import("../article_download.zig");
const saved_name = @import("../model/saved_name.zig");
const article_save = @import("article_save.zig");
const online = @import("online.zig");
const wifi_pause = @import("../model/wifi_pause.zig");
const list_follow = @import("list_follow.zig");
const opds_browse = @import("opds_browse.zig");
const opds_catalogs = @import("../opds_catalogs.zig");
const url = @import("../web/url.zig");
const stats_screen = @import("stats.zig");
const search = @import("../model/search.zig");
const books = @import("books.zig");
const sorter = @import("../library/sorter.zig");
const index = @import("../library/index.zig");
const worker = @import("../sys/worker.zig");
const actions = @import("book_actions.zig");
const card_screen = @import("card.zig");
const Problem = @import("../model/sync_health.zig").Problem;
const page_cache = @import("../layout/page_cache.zig");
const quick_model = @import("../model/quick.zig");

/// The quick panel, over the library.
const LibraryPanel = panel.Panel(.library);
const Library = books.Library;
const Picked = books.Picked;
const load_library = books.load_library;

const download_poll_us = 5 * std.time.us_per_s;
/// How often a running check of the reading lists takes its next step.
const reading_poll_us = std.time.us_per_s;
/// How long after the lists' last check coming back to the library checks them again: a
/// glance into a book fetches nothing, a while away finds what was saved meanwhile.
const return_gap_us = 5 * std.time.us_per_min;

/// After a book, how long and how often the status is read again, for Wi-Fi coming back
/// from airplane mode.
const status_watch_us = 40 * std.time.us_per_s;
const status_poll_us = 10 * std.time.us_per_s;
/// The library's tick while nothing else is going on: its clock and battery.
pub const idle_tick_us = 60 * std.time.us_per_s;

/// How long a line said at a page's foot keeps its place, at least, from a notice of a
/// problem: long enough to be read. The notice takes it at a tick after.
const line_least_us = 10 * std.time.us_per_s;
/// Whether the library says when the device's syncs or downloads go wrong: only with a page
/// of them for a tap on it to open (ui/menu.zig `held_needs`).
const says_problems = platform.offers.has.contains(.sync_services);

/// How often a watch reads, at least, before it runs out.
const watch_reads_least = 2;

comptime {
    assert(watch_reads_least * download_poll_us <= wifi_pause.download_watch_us);
    assert(watch_reads_least * status_poll_us <= status_watch_us);
    assert(download_poll_us < idle_tick_us);
    assert(status_poll_us < idle_tick_us);
    assert(line_least_us < idle_tick_us);
    assert(search_sheet.top < keyboard.top);
}

/// Every touch, along the bottom edge too, where the pager and the keyboard are; taps act
/// on lift, so pressing and holding a book can bring up its actions.
const touches = input_modes.Modes.held;

fn log_page(shown: []const catalog.Entry, page_index: u32) void {
    assert(shown.len <= library.page_books_max);
    assert(page_index < books.books_max);
    for (shown, 0..) |e, i| log.info("cell {d} {d} {s}", .{ page_index, i, e.title });
}

/// How the search sheet ended: cancelled, searching for what was typed, a match opened, by
/// its row, the article at the address typed saved, or the list there followed.
const SearchEnd = union(enum) { cancel, search, open: u32, save, follow };

/// The search sheet, its matches listed as they're typed. What's typed is the sheet's own
/// till it ends: only then does the library's look take it (`Browser.searched`).
const LibrarySearch = struct {
    pub const Result = SearchEnd;
    pub const touches = typing.touches;
    /// Drawn under the status strip (`search_sheet.top`), which goes on being read.
    pub const leaves_strip = true;
    a: *app.App,
    lib: *Library,
    /// From the library's search, as the sheet opened.
    typed: search.Query,
    typist: typing.Typist = .{},
    /// Those listed, read back by the library.
    matches: []catalog.Entry = &.{},
    /// What's typed, as a web address, while it is one: its article offered first.
    address_buffer: [url.typed_bytes_max]u8 = undefined,
    address: ?[]const u8 = null,

    /// The row the matches start at: after the article's, when one is offered.
    fn first_match_row(ls: *const LibrarySearch) u32 {
        const first: u32 = if (ls.address != null) search_sheet.address_rows else 0;
        assert(first + ls.matches.len <= search_sheet.max_rows);
        return first;
    }

    /// The rows listed, each the match of its place.
    const rows: [search_sheet.max_rows]u32 = std.simd.iota(u32, search_sheet.max_rows);

    pub fn draw(ls: *LibrarySearch, part: screen.Part) !void {
        const a = ls.a;
        assert(ls.typed.len <= ls.typed.buf.len);
        const words = ls.typed.words();
        ls.address = url.typed_address(&ls.address_buffer, ls.typed.slice());
        var more = false;
        ls.matches = &.{};
        if (words.len > 0) {
            const found = ls.lib.matches(words);
            ls.matches = found.entries;
            more = found.more;
            const room_under_address = search_sheet.max_rows - search_sheet.address_rows;
            if (ls.address != null and ls.matches.len > room_under_address) {
                ls.matches = ls.matches[0..room_under_address];
                more = true;
            }
        }
        assert(ls.matches.len + ls.first_match_row() <= search_sheet.max_rows);
        const page = a.display.on_screen();
        const listed = rows[0..ls.matches.len];
        const site: ?[]const u8 = if (ls.address) |address| url.host(address) else null;
        const keys_changed = ls.typist.redraw_keys(part == .all);
        const keys: ?keyboard.State = if (keys_changed) ls.typist.keys else null;
        const typed_to_its_last_space = ls.typed.slice();
        try search_sheet.render(
            a.ui,
            page,
            typed_to_its_last_space,
            ls.matches,
            listed,
            more,
            keys,
            site,
        );
        const bottom: u32 = if (keys_changed) a.display.screen.height else keyboard.top;
        try a.display.show_band(search_sheet.top, bottom - search_sheet.top);
    }

    /// Cancel and the books listed act at once. A tap in the field is the keyboard's, which puts
    /// a letter's accents away.
    pub fn on_tap(ls: *LibrarySearch, t: screen.Tap) !screen.Step(SearchEnd) {
        assert(ls.matches.len <= search_sheet.max_rows);
        if (t.y < keyboard.top) {
            const first = ls.first_match_row();
            const listed: u32 = first + @as(u32, @intCast(ls.matches.len));
            switch (search_sheet.hit(search_sheet.top, t.x, t.y, listed)) {
                .cancel => return .close,
                .row => |row| {
                    if (row < first) return .{ .done = if (row == 0) .save else .follow };
                    const i = row - first;
                    assert(i < ls.matches.len);
                    if (!ls.matches[i].is_local()) return .{ .done = .search };
                    return .{ .done = .{ .open = i } };
                },
                .field, .none => {},
            }
        }
        const edit = ls.typist.tap(&ls.typed, t.x, t.y, typing.anything);
        if (edit.enter) return .{ .done = .search };
        return if (edit.any()) .{ .redraw = .changing } else .stay;
    }

    /// A key held shows its letter's accents; held anywhere else, it's a tap there. No
    /// other action does anything here.
    pub fn on_action(ls: *LibrarySearch, action: input_mod.Action) !screen.Step(SearchEnd) {
        assert(ls.matches.len <= search_sheet.max_rows);
        assert(ls.typed.len <= ls.typed.buf.len);
        if (action != .hold) return .stay;
        const h = action.hold;
        if (h.y >= keyboard.top) {
            const edit = ls.typist.hold(&ls.typed, h.x, h.y, typing.anything);
            if (edit.enter) return .{ .done = .search };
            return if (edit.any()) .{ .redraw = .changing } else .stay;
        }
        return ls.on_tap(.{ .x = h.x, .y = h.y, .us = 0 });
    }
};

/// The list dropped under the filter's button, of what to show and how to sort (ui/library.zig
/// `render_list`): done with the choice tapped, closed by a tap anywhere else.
const FilterList = struct {
    pub const Result = library.Choice;
    /// A tap picks or closes as it lands, as on the battery's bubble.
    pub const touches = input_modes.Modes.sheet;
    /// Drawn in its box under the filter's button, under the status strip.
    pub const leaves_strip = true;
    a: *app.App,
    /// Under the button of the page with the hero's place.
    hero: bool,
    /// Marked as in use, as `order` is.
    shown: catalog.Filter,
    order: catalog.Order,
    /// The part shown under the list's tabs: what to show, as it opens.
    tab: library.Part = .show,

    /// In its box alone, which `Browser.filters_ended` puts back, on the page waveform, as the
    /// battery's bubble is: no flash.
    pub fn draw(f: *FilterList, _: screen.Part) !void {
        const a = f.a;
        const box = library.list_rect(platform.offers, f.hero);
        assert(box.w > 0);
        const page = a.display.on_screen();
        try library.render_list(platform.offers, a.ui, page, f.hero, f.tab, f.shown, f.order);
        try a.display.show_rect(box.x, box.y, box.w, box.h);
    }

    pub fn on_tap(f: *FilterList, t: screen.Tap) !screen.Step(library.Choice) {
        const tap = library.list_hit(platform.offers, f.hero, f.tab, t.x, t.y) orelse return .close;
        const picked = switch (tap) {
            .tab => |part| {
                if (part == f.tab) return .stay;
                f.tab = part;
                return .{ .redraw = .changing };
            },
            .choice => |choice| choice,
        };
        switch (picked) {
            .filter => |filter| log.info("library filter {s}", .{@tagName(filter)}),
            .order => |order| log.info("library sort {s}", .{@tagName(order)}),
        }
        return .{ .done = picked };
    }
};

/// The clocks as one decision reads them, once: the monotonic one, the time since the boot, sleep
/// included, and the wall clock, which can be set back, so no two readings of it are compared.
const Now = struct {
    mono_us: u64,
    boot_s: u64,
    unix_s: u64,

    fn read() Now {
        return .{ .mono_us = now_us(), .boot_s = os.boot_s(), .unix_s = os.unix_time() };
    }

    /// The minute (since 1970) it is: the status strip's clock is read again once a new one
    /// has begun.
    fn minute(now: Now) u64 {
        const result = now.unix_s / std.time.s_per_min;
        assert(result * std.time.s_per_min <= now.unix_s);
        return result;
    }

    /// How long till the next minute begins: at least a second, a minute at most.
    fn until_minute_us(now: Now) u64 {
        const into_minute_s = now.unix_s % std.time.s_per_min;
        const result = (std.time.s_per_min - into_minute_s) * std.time.us_per_s;
        assert(result > 0);
        assert(result <= std.time.us_per_min);
        return result;
    }
};

/// The local day `unix_s` falls on, by the offset read with the status.
fn today(a: *const app.App, unix_s: u64) library.Day {
    const result: library.Day = .of(unix_s, a.quick.utc_offset_s);
    assert(result.start_unix <= unix_s);
    assert(result.utc_offset == a.quick.utc_offset_s);
    return result;
}

/// The library pages kept drawn: the one on screen and one either side, so a turn either
/// way is a copy (layout/page_cache.zig).
pub const pages_kept = page_cache.slots;

/// The pages of books kept read back: the one shown, which taps pick from, and one drawn
/// ahead.
pub const pages_read = 2;

/// The library's pages as drawn, each a whole screen: the one shown, and those either side,
/// drawn ahead. One is shown only while it's what would be drawn now (`library.Drawn`).
const Pages = struct {
    bufs: [pages_kept][]u8,
    /// Null for one with nothing in it to show.
    held: [pages_kept]?Held = @splat(null),
    /// The one on screen, or last made ready for it: what a sheet over the library is drawn
    /// over, so never drawn into for another page.
    shown: u32 = 0,
    /// The page of books the library shows: on screen, or made ready to be next. It's kept
    /// nowhere else.
    page: u32 = 0,

    /// The status the strip on screen was drawn from, which a fresh reading is compared with: a
    /// screen over the library may have read a later one, drawing no strip of the library's.
    strip: quick_model.Quick = .{},

    /// A page held, what it was drawn from, and what's at its foot. A line `said` for it
    /// stays as it's drawn again, till a notice of a problem takes its place for good.
    const Held = struct {
        page: u32,
        drawn: library.Drawn,
        foot: library.Foot,
        said: Said = .{},
    };

    /// A page is held once at most, so a turn to it finds the one drawn last.
    fn invariants(p: *const Pages) void {
        assert(p.shown < pages_kept);
        for (p.held, 0..) |h, i| {
            const held = h orelse continue;
            for (p.held[i + 1 ..]) |other| assert(other == null or other.?.page != held.page);
        }
    }

    fn shown_buf(p: *const Pages) []u8 {
        assert(p.shown < pages_kept);
        return p.bufs[p.shown];
    }

    /// Which buffer holds page `page`, if one does.
    fn holding(p: *const Pages, page: u32) ?u32 {
        p.invariants();
        for (p.held, 0..) |h, i| {
            const held = h orelse continue;
            if (held.page == page) return @intCast(i);
        }
        for (p.held) |h| if (h) |held| assert(held.page != page);
        return null;
    }

    /// The buffer holding page `page` as it would be drawn now (`want`), if one does. One
    /// drawn from anything else is let go of, never to be shown.
    fn take(p: *Pages, page: u32, want: *const library.Drawn) ?u32 {
        const i = p.holding(page) orelse return null;
        assert(p.held[i].?.page == page);
        if (p.held[i].?.drawn.same(want)) return i;
        p.held[i] = null;
        return null;
    }

    /// A buffer to draw page `page` into, holding nothing till it's drawn whole (`drew`): a
    /// free one, or one outside the pages around `center`. Never the one shown.
    fn begin_draw(p: *Pages, page: u32, center: u32) u32 {
        assert(p.holding(page) == null);
        var pages: [pages_kept]?u32 = undefined;
        for (p.held, &pages) |h, *at| at.* = if (h) |held| held.page else null;
        const shown_is_never_picked = center;
        pages[p.shown] = shown_is_never_picked;
        const i = page_cache.victim(pages, center);
        assert(i != p.shown);
        p.held[i] = null;
        return i;
    }

    /// Buffer `i`, given by `begin_draw`, drawn whole with the page `view` sets, from `drawn`.
    fn drew(p: *Pages, i: u32, view: *const library.View, drawn: library.Drawn) void {
        const page = view.index;
        assert(i < pages_kept);
        assert(p.held[i] == null);
        p.held[i] = .{ .page = page, .drawn = drawn, .foot = view.foot };
        p.invariants();
    }

    /// Buffer `i`, holding a page made ready, is the one shown, `said` at its foot if that
    /// says a line.
    fn show(p: *Pages, i: u32, said: Said) void {
        const held = &p.held[i].?;
        assert(held.page == p.page);
        held.said = if (held.foot == .line) said else .{};
        p.shown = i;
    }
};

/// A line said at the foot of the page shown, and when; empty for none.
const Said = struct { line: []const u8 = "", at_us: u64 = 0 };

/// When each part of showing a page ended, on noface's clock: its copy to the screen, then
/// its refresh, while which the pages either side are made ready.
const Shown = struct { copied_us: u64, refresh: epd.Shown };

/// The pages either side of `page_index` that there are, the one turned toward (`toward`, 1
/// on or -1 back) first: the way a reader paging goes on.
fn neighbours(page_index: u32, toward: i32, page_count: u32) Near {
    assert(toward == 1 or toward == -1);
    assert(page_index < page_count);
    const after: ?u32 = if (page_index + 1 < page_count) page_index + 1 else null;
    const before: ?u32 = if (page_index > 0) page_index - 1 else null;
    const in_order: [2]?u32 = if (toward > 0) .{ after, before } else .{ before, after };
    var result: Near = .{};
    for (in_order) |near| if (near) |page| {
        result.pages[result.count] = page;
        result.count += 1;
    };
    for (result.slice()) |page| assert(page < page_count);
    return result;
}

/// The pages either side of one shown that there are, nearest the way paging goes first.
const Near = struct {
    pages: [2 * page_cache.either_side]u32 = undefined,
    count: u32 = 0,

    fn slice(n: *const Near) []const u32 {
        assert(n.count <= n.pages.len);
        return n.pages[0..n.count];
    }
};

/// The most steps making the pages either side ready takes: for each, one a cover, the
/// hero's too, and one to draw it; one that finds nothing left; and those saving covers.
const near_steps_max = 2 * page_cache.either_side * (page_covers_max + 1) + 1 + saving_steps_max;
/// A step for each cover of the pages kept drawn: as many as the library puts off when they
/// can't be made yet, so none is asked twice within them.
const saving_steps_max = books.covers_asked_max;
const page_covers_max = books.page_covers_max;

comptime {
    assert(books.covers_asked_max == pages_kept * page_covers_max);
}

/// How a page turned to was made ready: copied from one drawn ahead, or drawn then.
const Made = enum { copy, draw };

/// How the log starts the line of everything drawn, copied or not, which tools/e2e waits for.
const render_log = "library render ";

/// How the log starts the line of a library page drawn whole, which the scenarios count.
pub const draw_log = "library page drawn ";

/// How the log starts a turn's line (`log_turn`), which the scenarios count.
pub const turn_log = "library turn to ";

/// What a turn's line says after its page's number of how the page was made ready, which
/// the scenarios count.
pub const turn_made_log = struct {
    pub const copy = made_marker(.copy);
    pub const draw = made_marker(.draw);

    fn made_marker(comptime made: Made) []const u8 {
        return " (" ++ @tagName(made) ++ "): ";
    }
};

/// How the log starts a notice the library said, on a page of it or at once over whatever
/// was on screen, which the scenarios count.
pub const notice_log = struct {
    pub const drawn = "library notice: ";
    pub const at_once = "library notice at once: ";
};

/// What the log says of a page copied from one drawn ahead, on a test run that draws it
/// afresh to compare: the scenarios need every copy checked and the same.
pub const copy_log = struct {
    pub const same = "library copy is a fresh drawing";
    pub const unlike = "library copy isn't a fresh drawing";
    pub const unchecked = "library copy not checked";
};

/// Logs a turn to page `page_index`, counted from 0, from the touch that asked for it, with how
/// long each part took. The refresh is waited for one step of the work ahead longer, at most.
fn log_turn(
    page_index: u32,
    touched: input_mod.Touch,
    made: Made,
    started_us: u64,
    ready_us: u64,
    shown: Shown,
) void {
    assert(page_index < books.books_max);
    assert(started_us <= ready_us);
    assert(ready_us <= shown.copied_us);
    const refresh = shown.refresh;
    const took = touched.took(refresh.queued_us, refresh.done_us);
    const format = turn_log ++ "{d}{s}{f}";
    const parts = ", {s} {d} us, copy {d} us, send {d} us, ahead {d} ms, refresh {d} ms";
    const ready = @tagName(made);
    const marker = switch (made) {
        .copy => turn_made_log.copy,
        .draw => turn_made_log.draw,
    };
    log.info(format ++ parts, .{
        page_index + 1,
        marker,
        took,
        ready,
        ready_us - started_us,
        shown.copied_us - ready_us,
        refresh.queued_us - shown.copied_us,
        (refresh.ahead_us - refresh.queued_us) / std.time.us_per_ms,
        (refresh.done_us - refresh.queued_us) / std.time.us_per_ms,
    });
}

/// What a drawing of the page shown says at its foot, for that drawing alone, and the touch
/// whose turn it shows, logged with how long it took.
const Drawing = struct { notice: []const u8 = "", touch: ?input_mod.Touch = null };

/// What a drawing of everything says, and what's left to do of a book just closed, once the
/// library is shown.
const Whole = struct { notice: []const u8 = "", leaving: reader.Leaving = .{} };

/// What the library does after an action.
const Next = union(enum) {
    nothing,
    /// What then looks different of the page shown, without a flash.
    moved_on,
    page: Drawing,
    /// All of it, with a flash.
    everything: Whole,
    leave,
    open: screen.Frame,
};

/// What the library's ticks have to do, the first due first (`Browser.due`;
/// docs/ARCHITECTURE.md, "How the library keeps up").
const Chore = enum {
    /// The list read again after waking.
    woken_list,
    status,
    /// A cover made beside taken back, its record written.
    cover_made,
    /// The page shown drawn again, what it's drawn from having moved on.
    redraw,
    /// A step of making the pages either side ready.
    near_step,
    /// The device's syncs and downloads looked at again, something being wrong with them.
    health,
    /// The catalog, or a download watched, looked at again.
    look,
    idle,
};

/// The home screen, till the reader leaves noface: no lock or stop ends it past `on_action`.
/// Its pages, as drawn and as read, are its own, in the library's budget.
pub fn run_library(a: *app.App) !void {
    const budget = &a.regions.library_budget;
    const pixels: u32 = @intCast(a.display.screen.pixels.len);
    const block = try budget.untouched(u8, pages_kept * pixels);
    defer budget.allocator().free(block);
    var bufs: [pages_kept][]u8 = undefined;
    for (&bufs, 0..) |*buf, i| buf.* = block[i * pixels ..][0..pixels];
    const read = try budget.allocator().alloc(books.PageBooks, pages_read);
    defer budget.allocator().free(read);
    @memset(read, .{});
    var b = Browser{
        .a = a,
        .lib = try load_library(a),
        .pages = .{ .bufs = bufs },
        .shown_books = &read[0],
        .near_books = &read[1],
        .next_look_us = now_us() + idle_tick_us,
        .reading = .{ .budget = .{
            .name = "reading lists",
            .region = &a.regions.book,
            .limit = a.regions.book.bytes.len,
        } },
        .getting = .{ .budget = .{
            .name = "reading lists' items",
            .region = &a.regions.book,
            .limit = a.regions.book.bytes.len,
        } },
        .lists_waiting = reading_lists.waiting_count(a.state_dir, &.every),
    };
    defer b.lib.deinit();
    defer online.ask_held(a);
    defer b.free_book_region();
    assert(b.pages.shown_buf().len == a.display.screen.pixels.len);
    hold_a_lock_missed(a);
    a.quick = platform.status.read(a.quick);
    const ending = try screen.run_root(a, &b);
    assert(ending == .done);
}

/// Has the lock screen come first when the device locked before noface started, its event gone by.
/// One that says nothing of it, or is between the two, is taken as awake.
fn hold_a_lock_missed(a: *app.App) void {
    const state = platform.power.state() orelse return;
    switch (state) {
        .asleep => a.input.hold_back(.lock),
        .awake => {},
    }
}

/// The library on screen, at the root of the stack (screen.zig): the page of its books
/// shown, and what it's keeping an eye on. Each handler says what to draw next.
const Browser = struct {
    a: *app.App,
    lib: Library,
    /// The page on screen as drawn, and those either side, drawn ahead.
    pages: Pages,
    /// The books of the page shown, as read for its drawing: those taps pick from.
    shown_books: *books.PageBooks,
    /// The books of a page drawn ahead, as it's drawn.
    near_books: *books.PageBooks,
    /// The way the last turn went, 1 on or -1 back: the page that way is made ready first.
    toward: i32 = 1,
    /// Making the pages either side ready (`prepare_near`): while the shown one's refresh
    /// runs, then a step a tick, till they're ready or the steps run out.
    ahead: epd.Ahead = .{},
    /// Till when the library is looked at every few seconds, for a download or a sync asked
    /// for here. The catalog's own flags can stay stuck, so they never drive this.
    watch_until: ?u64 = null,
    /// When the catalog (or a download watched) is next looked at again.
    next_look_us: u64,
    /// When the device's syncs and downloads are next looked at while something is wrong
    /// with them (`health_look_us`).
    next_health_us: u64 = 0,
    /// The downloads heard to land (`Health.landed`) as the catalog was last looked at.
    landed_seen: u32 = 0,
    /// The reading lists followed checked for new links, a step a look while it runs, when
    /// it last finished, and whether the reader asked, to be told even of nothing found.
    reading: reading_lists.Check,
    reading_checked_us: ?u64 = null,
    reading_asked: bool = false,
    /// The items waiting got, as the reader asked, a step a look. Never beside a check, as
    /// both read in the book's region.
    getting: reading_lists.Get,
    /// Get tapped while a check ran: started as it ends.
    get_asked: bool = false,
    /// How many items wait to be got, as last counted: what the Articles' heading says.
    lists_waiting: u32 = 0,
    /// A getting paused had saved something: the library read again once it's in front.
    reload_due: bool = false,
    /// Till when the status is read again every few seconds, Wi-Fi taking a while to come
    /// back after a book.
    status_until: u64 = 0,
    /// When the status was last read, and the minute (since 1970) it was read in.
    status_read_us: u64 = 0,
    status_minute: u64 = 0,
    /// The screen open over the library, if one is, with how it ended once it has.
    over: Over = .none,
    /// Woken, and drawn as it was before sleeping: the book list is written out afresh on
    /// the first tick, once that's shown.
    list_stale: bool = false,
    /// Drawn whole with the status as last read, or a charger came or went: it's read again
    /// on the first tick, so the drawing never waits for it.
    status_stale: bool = false,
    /// The status being read, begun on a tick and looked at on the ticks after, the
    /// device's answers never waited for.
    status_reading: ?platform.status.Reading = null,
    /// The wall clock's second as that reading began: the minute the strip's clock shows
    /// once it's taken in (`read_status`).
    status_begun_s: u64 = 0,
    /// The device's count of locks as the hidden books were last unlocked: a lock since
    /// puts them behind their PIN again.
    unlocked_at_lock: u32 = 0,

    /// What the library showed as the search sheet opened, put back when the search is
    /// cancelled.
    const SearchKept = struct { look: books.Look, page: u32 };

    /// The screens the library opens over itself, each kept with its ending.
    const Over = union(enum) {
        none,
        stats: screen.Child(stats_screen.Stats),
        battery: screen.Child(battery_screen.Bubble),
        lock: screen.Child(lock.Lock),
        panel: screen.Child(LibraryPanel),
        /// The reading lists followed, from the panel.
        sources: screen.Child(sources_screen.Sources),
        /// The device's syncs and downloads, from the panel too.
        sync_page: screen.Child(sync_page.SyncPage),
        /// The search sheet, and what was shown before it, put back if it's cancelled.
        search: struct { child: screen.Child(LibrarySearch), kept: SearchKept },
        sheet: screen.Child(actions.Sheet),
        /// The card asking whether to download `chosen`, a book in the cloud tapped.
        download_ask: struct { child: screen.Child(card_screen.Card), chosen: Picked },
        /// The card offering `next`, the next of a series just finished.
        up_next: struct { offer: actions.UpNext, next: Picked },
        /// A book open, its record, and whether it was read before it was opened.
        book: BookOpen,
        /// A locked book's password asked for, the book then opened with it.
        password: struct { child: screen.Child(password_screen.Entry), chosen: Picked },
        /// The filters' list, dropped from the filter's button.
        filters: screen.Child(FilterList),
        /// The hidden books' PIN asked for, or chosen: they show once it's right.
        pin: screen.Child(pin_screen.PinEntry),
        /// A web page's article being saved, from an address typed in the search.
        saving: screen.Child(article_save.Saving),
        /// A reading list being followed, from an address typed in the search.
        following: screen.Child(list_follow.Following),
        /// A catalog browsed, from the Sources page.
        catalog: screen.Child(opds_browse.Browsing),
    };

    /// A book open, its record, and whether it was read before it was opened.
    const BookOpen = struct {
        child: screen.Child(reader.Reader),
        id: u32,
        was_read: bool,

        /// How it ended, read before its slot is let go of. A book takes the lock and
        /// leaving, so it only ever ends itself.
        fn closed(open: *const BookOpen) Closed {
            const result: Closed = .{
                .outcome = open.child.ended().done,
                .was_read = open.was_read,
                .place_saved = open.child.screen.place_saved,
                .progress = open.child.screen.read_so_far,
                .leaving = open.child.screen.leaving,
                .listing_changed = open.child.screen.listing_changed,
            };
            if (result.outcome == .failed) assert(result.place_saved);
            return result;
        }
    };

    pub const Result = void;
    /// The home screen: under every other, it takes the lock and leaving.
    pub const takes = screen.Takes{ .lock = true, .leave = true };

    /// The library as last drawn, for a sheet over it: its own, kept still while the sheet
    /// is open.
    fn under(b: *const Browser) display.Backdrop {
        assert(b.pages.shown_buf().len == b.a.display.screen.pixels.len);
        assert(b.pages.held[b.pages.shown] != null);
        return .{ .pixels = b.pages.shown_buf() };
    }

    /// The page of books shown is one there is, of those let through.
    fn invariants(b: *const Browser) void {
        assert(b.pages.page < library.page_count(b.lib.count()));
        b.pages.invariants();
    }

    /// All of it with a flash, or the page alone, as the stack asks, with nothing to say.
    /// What the library asks itself is drawn as it's asked (`step`).
    pub fn draw(b: *Browser, part: screen.Part) !void {
        b.invariants();
        const now: Now = .read();
        switch (part) {
            .all => try b.show_everything("", now),
            .changing => try b.show_page(.{}, now),
        }
        b.invariants();
    }

    /// What the ticks have to do first at `now`, for `setting` and for `on_tick`. A cover
    /// made beside may be done between the two, so the same `now` may not give the same.
    fn due(b: *const Browser, now: Now) Chore {
        assert(b.pages.page < library.page_count(b.lib.count()));
        if (b.list_stale) return .woken_list;
        if (b.status_stale) return .status;
        if (b.lib.cover_done()) return .cover_made;
        const listed_since_the_look = b.a.health.landed != b.landed_seen;
        if (listed_since_the_look) return .look;
        if (b.shown_stale(now) and !b.a.input.panel.finger_down()) return .redraw;
        if (b.ahead.pending()) return .near_step;
        return b.due_by_clocks(now);
    }

    /// What the clocks alone make due at `now`, once nothing else is. It reads nothing the
    /// second core writes, so the same `now` always decides the same.
    fn due_by_clocks(b: *const Browser, now: Now) Chore {
        if (b.status_due_by_clocks(now)) return .status;
        if (b.health_look_us()) |at| if (now.mono_us >= at) return .health;
        if (now.mono_us < b.next_look_us) return .idle;
        return .look;
    }

    /// When the device's syncs and downloads are next looked at from here, while something is
    /// wrong with them; null for not, and while the screen loop looks by itself (`online.zig`).
    fn health_look_us(b: *const Browser) ?u64 {
        const a = b.a;
        if (a.health.problem == .none) return null;
        if (a.health_watch.next_look_us() != null) return null;
        return b.next_health_us;
    }

    /// That look, and when the next is: a minute later, or sooner with more to read.
    fn look_at_health(b: *Browser, now: u64) void {
        assert(now >= b.health_look_us().?);
        const every_us: u64 = switch (online.look_unasked(b.a)) {
            .caught_up, .unread => idle_tick_us,
            .behind => platform.sync_health.behind_us,
        };
        b.next_health_us = now + every_us;
        assert(b.next_health_us > now);
    }

    /// Whether the clocks make the status due at `now`: a new minute, or its next read
    /// while it settles after a book.
    fn status_due_by_clocks(b: *const Browser, now: Now) bool {
        assert(b.status_read_us <= now.mono_us);
        if (now.minute() != b.status_minute) return true;
        const mono = now.mono_us;
        return mono < b.status_until and mono >= b.status_read_us + status_poll_us;
    }

    /// How long from `now` till the clocks next make a chore due, with none due by them at
    /// that same `now`.
    fn until_due(b: *const Browser, now: Now) u64 {
        assert(b.due_by_clocks(now) == .idle);
        var result = @min(b.until_status_us(now), b.next_look_us - now.mono_us);
        if (b.health_look_us()) |at| result = @min(result, at - now.mono_us);
        assert(result > 0);
        assert(result <= idle_tick_us);
        return result;
    }

    /// How long from `now` till the clocks next make the status due, with it not due by
    /// them at that same `now`.
    fn until_status_us(b: *const Browser, now: Now) u64 {
        assert(!b.status_due_by_clocks(now));
        const mono = now.mono_us;
        var result = now.until_minute_us();
        if (mono < b.status_until) result = @min(result, b.status_read_us + status_poll_us - mono);
        assert(result > 0);
        assert(result <= idle_tick_us);
        return result;
    }

    /// Whether the status strip is due to be read again at `now`, for a screen over the library
    /// that leaves it showing. The other chores wait for the library to be in front.
    fn strip_due(b: *const Browser, now: Now) bool {
        assert(b.status_read_us <= now.mono_us);
        if (b.status_stale) return true;
        return b.status_due_by_clocks(now);
    }

    /// How soon the status strip wants a tick while a screen over the library leaves it
    /// showing (screen.zig `leaves_strip`): at once while it's due.
    pub fn strip_setting(b: *const Browser) u64 {
        assert(b.over != .none);
        const now: Now = .read();
        const result = if (b.strip_due(now)) screen.after_shown_us else b.until_status_us(now);
        assert(result > 0);
        assert(result <= idle_tick_us);
        return result;
    }

    /// The charger come or gone while a screen over the library leaves its status strip
    /// showing.
    pub fn on_strip_charger(b: *Browser) void {
        assert(b.over != .none);
        b.charger_changed();
    }

    /// The charger come or gone: the status, which shows it, is read on the next tick, at
    /// once.
    fn charger_changed(b: *Browser) void {
        b.status_stale = true;
    }

    /// A tick while a screen over the library leaves its status strip showing: a step of
    /// reading the status when it's due.
    pub fn on_strip_tick(b: *Browser) !void {
        b.invariants();
        assert(b.over != .none);
        if (!b.strip_due(.read())) return;
        try b.step_status();
    }

    /// Whether the page shown is to be drawn again, as it isn't what it would be drawn from now.
    /// Not while a cover on it is unmade, so they come in at once, nor before it's drawn whole.
    fn shown_stale(b: *const Browser, now: Now) bool {
        const held = b.pages.held[b.pages.shown] orelse return false;
        if (held.page != b.pages.page) return false;
        if (b.shown_books.page != b.pages.page) return false;
        assert(held.page < library.page_count(b.lib.count()));
        assert(b.shown_books.filled <= library.page_books_max);
        const page_view = b.view_of(b.pages.page, held.said, now);
        const want = library.drawn_as(b.shown_as_read(page_view, now), page_view);
        if (held.drawn.same(&want)) return false;
        return !b.lib.covers_unmade(page_view);
    }

    /// The library's `touches`, ticking at once while a chore is due, or else when the next
    /// one will be.
    pub fn setting(b: *const Browser) input_modes.Scope {
        const now: Now = .read();
        const tick_us: u64 = switch (b.due(now)) {
            .idle => b.until_due(now),
            .woken_list, .status, .cover_made, .redraw, .near_step => screen.after_shown_us,
            .health, .look => screen.after_shown_us,
        };
        assert(tick_us > 0);
        assert(tick_us <= idle_tick_us);
        return .{ .modes = touches, .tick_us = tick_us };
    }

    pub fn on_tap(b: *Browser, t: screen.Tap) !screen.Step(void) {
        b.invariants();
        const now: Now = .read();
        return b.step(try b.on_tap_at(t, now), now);
    }

    /// The chore due now, done, and named in the log when it keeps a touch waiting. A page
    /// drawn again is `shown`: taps touched before it were meant for the page as it was.
    pub fn on_tick(b: *Browser) !screen.Step(void) {
        b.invariants();
        assert(b.over == .none);
        const now: Now = .read();
        const chore = b.due(now);
        defer if (screen.chore_took_long(now.mono_us)) |ms| {
            log.info("slow chore: {s}, {d} ms", .{ @tagName(chore), ms });
        };
        const next: Next = switch (chore) {
            .woken_list => try b.on_woken_read(),
            .status => status: {
                try b.step_status();
                break :status .nothing;
            },
            .cover_made => made: {
                b.ahead.begin(b.near_work());
                _ = b.ahead.step(b.near_work());
                break :made .nothing;
            },
            .redraw => {
                try b.show_moved_on(now);
                return .shown;
            },
            .near_step => near: {
                _ = b.ahead.step(b.near_work());
                break :near .nothing;
            },
            .health => health: {
                b.look_at_health(now.mono_us);
                break :health .nothing;
            },
            .look => look: {
                b.next_look_us = @min(b.next_look_us, now.mono_us);
                break :look b.look_again(now.mono_us);
            },
            .idle => .nothing,
        };
        if (next == .everything) {
            assert(next.everything.notice.len == 0);
            return .{ .redraw = .all };
        }
        const result = try b.step(next, now);
        if (next != .page) return result;
        assert(result == .stay);
        return .shown;
    }

    pub fn on_action(b: *Browser, action: input_mod.Action) !screen.Step(void) {
        b.invariants();
        assert(b.over == .none);
        const now: Now = .read();
        const next: Next = switch (action) {
            .tap, .tick => unreachable,
            .hold => |h| try b.on_hold(h.x, h.y, now),
            .swipe => |swipe| b.turn(swipe.direction, swipe.touch()),
            .page_key => |key| b.turn(key.direction, key.touch()),
            .pull => b.open_panel(),
            .lock => b.on_lock(),
            .charger => blk: {
                b.charger_changed();
                break :blk .nothing;
            },
            .computer, .stop => .leave,
            .drag, .drag_end, .unlock => .nothing,
        };
        return b.step(next, now);
    }

    /// Does what `next` asks, drawn as it is at `now`, the clocks as the decision that asked
    /// read them. What's left of a book just closed is done once the library is shown.
    fn step(b: *Browser, next: Next, now: Now) !screen.Step(void) {
        const result: screen.Step(void) = switch (next) {
            .nothing => .stay,
            .moved_on => blk: {
                try b.show_moved_on(now);
                break :blk .shown;
            },
            .page => |drawing| blk: {
                try b.show_page(drawing, now);
                break :blk .stay;
            },
            .everything => |whole| blk: {
                try b.show_everything(whole.notice, now);
                whole.leaving.finish(b.a);
                break :blk .stay;
            },
            .leave => .{ .done = {} },
            .open => |f| .{ .push = f },
        };
        assert((result == .done) == (next == .leave));
        assert((result == .push) == (next == .open));
        return result;
    }

    /// Back in front, the screen over it ended: what's needed of it is taken before it's
    /// let go of, as the handler may open another in its place.
    pub fn on_resume(b: *Browser) !screen.Step(void) {
        b.relock_if_locked();
        assert(b.over != .none);
        const now: Now = .read();
        switch (b.over) {
            .none => unreachable,
            .stats => {
                b.over = .none;
                return .{ .redraw = .changing };
            },
            .battery => {
                b.over = .none;
                try battery_screen.put_back(b.a, b.under());
                return .stay;
            },
            .lock => |c| {
                b.over = .none;
                return b.step(b.on_woken(c.ended()), now);
            },
            .panel => |c| {
                b.over = .none;
                return b.step(try b.panel_ended(c.screen.sync.asked, c.ended()), now);
            },
            .sources => |*c| {
                const ending = c.ended();
                const chosen = chosen_list(&c.screen, ending, b.a.state_dir);
                const catalog_chosen = chosen_catalog(&c.screen, ending);
                b.over = .none;
                return b.step(try b.sources_ended(ending, chosen, catalog_chosen), now);
            },
            .sync_page => |*c| {
                const did = c.screen.did;
                b.over = .none;
                return b.sync_page_ended(did);
            },
            .search => |*c| {
                const typed = c.child.screen.typed;
                const kept = c.kept;
                const ending = c.child.ended();
                b.over = .none;
                return b.step(try b.searched(ending, kept, typed), now);
            },
            .sheet => return b.step(b.sheet_ended(), now),
            .download_ask => return b.step(try b.download_ended(), now),
            .up_next => return b.step(try b.offer_ended(), now),
            .book => |*open| {
                const closed = open.closed();
                const id = open.id;
                const entry = open.child.screen.entry;
                b.over = .none;
                return b.step(try b.book_closed(id, entry, closed), now);
            },
            .password => return b.password_resumed(now),
            .filters => |c| {
                b.over = .none;
                return b.filters_ended(c.screen.hero, c.ended(), now);
            },
            .pin => |c| {
                b.over = .none;
                return b.pin_ended(c.ended(), now);
            },
            .saving => |*c| return b.step(b.saving_ended(c), now),
            .following => |*c| return b.step(b.following_ended(c, now.mono_us), now),
            .catalog => |*c| return b.step(b.catalog_ended(c), now),
        }
    }

    /// Browsing a catalog ended: the library read again when a book was saved. Gone back from,
    /// Sources, which it was opened from; interrupted, the library, saying where the books went.
    fn catalog_ended(b: *Browser, c: *screen.Child(opds_browse.Browsing)) Next {
        const ending = c.ended();
        const saved: u32 = switch (ending) {
            .done => |saved| saved,
            .closed, .interrupted => opds_browse.interrupted(&c.screen),
        };
        b.over = .none;
        assert(b.a.regions.book.empty());
        b.reload_due = b.reload_due or saved > 0;
        b.reload_if_due();
        switch (ending) {
            .done => return b.open_sources(),
            .closed, .interrupted => {},
        }
        if (saved == 0) return .{ .page = .{} };
        return .{ .page = .{ .notice = "Books saved in Catalogs." } };
    }

    /// Following a reading list ended: what came of it said, and one followed checked at
    /// the next look, its newest links saved.
    fn following_ended(b: *Browser, c: *screen.Child(list_follow.Following), now: u64) Next {
        const followed: list_follow.Followed = switch (c.ended()) {
            .done => |followed| followed,
            .closed, .interrupted => list_follow.interrupted(&c.screen),
        };
        b.over = .none;
        assert(b.a.regions.book.empty());
        b.reload_if_due();
        if (followed == .followed) {
            b.reading_checked_us = null;
            b.next_look_us = now;
        }
        return .{ .page = .{ .notice = followed.notice() } };
    }

    /// Saving an article ended: what came of it said, and the library read again to list
    /// one saved.
    fn saving_ended(b: *Browser, c: *screen.Child(article_save.Saving)) Next {
        const saved: article_save.Saved = switch (c.ended()) {
            .done => |saved| saved,
            .closed, .interrupted => article_save.interrupted(&c.screen),
        };
        b.over = .none;
        assert(b.a.regions.book.empty());
        b.reload_due = b.reload_due or saved == .saved or saved == .book;
        b.reload_if_due();
        return .{ .page = .{ .notice = saved.notice() } };
    }

    /// The filters' list ended, dropped on the page with the hero's place or one without
    /// (`hero`): a choice picked, or none, which puts back what it covered, its box alone.
    fn filters_ended(
        b: *Browser,
        hero: bool,
        ending: screen.Ending(library.Choice),
        now: Now,
    ) !screen.Step(void) {
        const a = b.a;
        assert(b.over == .none);
        switch (ending) {
            .done => |picked| return b.step(switch (picked) {
                .filter => |filter| b.filtered(filter),
                .order => |order| b.sorted(order),
            }, now),
            .closed, .interrupted => {
                const box = library.list_rect(platform.offers, hero);
                assert(box.w > 0);
                a.display.put_back(b.under());
                try a.display.show_rect(box.x, box.y, box.w, box.h);
                return .stay;
            },
        }
    }

    /// The PIN's sheet ended: the hidden books shown once it's right, or the page as it
    /// was.
    fn pin_ended(b: *Browser, ending: screen.Ending(void), now: Now) !screen.Step(void) {
        assert(b.over == .none);
        assert(b.lib.look().filter != .hidden);
        if (ending == .done) b.unlock();
        return b.step(.{ .page = .{} }, now);
    }

    /// Filter `picked`: its books shown, from their first page, every reading list's
    /// articles among them. The hidden books ask their PIN first when they don't show.
    fn filtered(b: *Browser, picked: catalog.Filter) Next {
        assert(b.over == .none);
        var look = b.lib.look().*;
        if (picked == .hidden and look.filter != .hidden) {
            b.over = .{ .pin = .{ .screen = pin_screen.make(b.a) } };
            return .{ .open = b.over.pin.frame() };
        }
        look.filter = picked;
        look.lists = .every;
        b.arrange(look);
        return .{ .page = .{} };
    }

    /// Order `order` picked: the books put in it, from their first page, and the order
    /// named once, as the page shows it nowhere.
    fn sorted(b: *Browser, order: catalog.Order) Next {
        assert(b.over == .none);
        var look = b.lib.look().*;
        look.order = order;
        b.arrange(look);
        assert(b.lib.look().order == order);
        return .{ .page = .{ .notice = sorted_notice(order) } };
    }

    /// The hidden books shown, their PIN just entered, from their first page, no search
    /// over them. Nothing else brings them into sight (books.zig `unlock_hidden`).
    fn unlock(b: *Browser) void {
        var look = b.lib.look().*;
        assert(look.filter != .hidden);
        look.filter = .hidden;
        look.lists = .every;
        look.words = .{};
        b.lib.unlock_hidden(look);
        b.unlocked_at_lock = b.a.lock_kept.locks;
        b.looked_anew();
    }

    /// Back from a screen over the library: the hidden books go behind their PIN again if
    /// the device locked since they were unlocked, every lock being counted.
    fn relock_if_locked(b: *Browser) void {
        if (b.a.lock_kept.locks != b.unlocked_at_lock) b.relock();
        b.invariants();
    }

    /// The hidden books put behind their PIN again, should they show: All shown, from its
    /// first page.
    fn relock(b: *Browser) void {
        var look = b.lib.look().*;
        if (look.filter != .hidden) return;
        look.filter = .all;
        b.arrange(look);
        assert(b.lib.look().filter != .hidden);
    }

    /// The password sheet ended: its copies of what was typed are wiped, and the one the
    /// book opens with once it has.
    fn password_resumed(b: *Browser, now: Now) !screen.Step(void) {
        assert(b.over == .password);
        const asked = &b.over.password;
        const chosen = asked.chosen;
        assert(chosen.entry.is_local());
        var ended = asked.child.ended();
        defer if (ended == .done) forget_password(&ended.done);
        forget_password(&asked.child.screen.typed);
        if (asked.child.ending.? == .done) forget_password(&asked.child.ending.?.done);
        b.over = .none;
        return b.password_ended(chosen, ended, now);
    }

    /// The password sheet ended: the book opened with what was typed, or not at all.
    fn password_ended(
        b: *Browser,
        chosen: Picked,
        ended: screen.Ending(search.Query),
        now: Now,
    ) !screen.Step(void) {
        assert(b.over == .none);
        switch (ended) {
            .done => |typed| {
                assert(typed.len > 0);
                return b.step(try b.open_book(chosen, typed.slice()), now);
            },
            .closed, .interrupted => return b.step(.{ .page = .{} }, now),
        }
    }

    /// A password typed for a locked book, wiped: never kept past the book's opening.
    fn forget_password(typed: *search.Query) void {
        @memset(&typed.buf, 0);
        typed.len = 0;
        assert(typed.slice().len == 0);
    }

    /// The quick panel, pulled down or from the menu button.
    fn open_panel(b: *Browser) Next {
        assert(b.over == .none);
        b.pages.invariants();
        b.over = .{ .panel = .{ .screen = panel.open(.library, b.a, b.under()) } };
        return .{ .open = b.over.panel.frame() };
    }

    /// The panel ended as `ending` says, Sync tapped on it if `asked_sync`: the library
    /// back, or what was chosen on it opened.
    fn panel_ended(
        b: *Browser,
        asked_sync: bool,
        ending: screen.Ending(LibraryPanel.Result),
    ) !Next {
        assert(b.over == .none);
        if (asked_sync) b.sync_asked();
        const left = try panel.ended(LibraryPanel.Result, b.a, b.under(), ending) orelse
            return .nothing;
        return switch (left) {
            .home => .leave,
            .sources => b.open_sources(),
            .sync_page => b.open_sync_page(),
        };
    }

    /// The page of the device's syncs and downloads, from the panel or the notice that
    /// something is wrong with them.
    fn open_sync_page(b: *Browser) Next {
        assert(b.over == .none);
        assert(b.pages.held[b.pages.shown] != null);
        b.over = .{ .sync_page = .{ .screen = sync_page.make(b.a, "Library") } };
        return .{ .open = b.over.sync_page.frame() };
    }

    /// The page of syncs and downloads closed, having done `did`: the library, which it
    /// covered whole, read again if a book of it changed, and watched for what's coming.
    fn sync_page_ended(b: *Browser, did: sync_page.Did) screen.Step(void) {
        assert(b.over == .none);
        if (did.downloading) assert(did.changed);
        if (did.sync) b.sync_asked();
        if (did.downloading) b.watch(now_us());
        if (did.changed) b.reload(.export_first);
        return .{ .redraw = .changing };
    }

    /// A sync was asked for on a screen over the library: it may bring books, watched for
    /// as a download is, and the reading lists are checked with it.
    fn sync_asked(b: *Browser) void {
        assert(b.over == .none);
        b.watch(now_us());
        b.ask_check(now_us());
    }

    /// The reading lists followed shown, from the panel: a check or a getting is stopped
    /// first, as the page may stop following a list whose items they read.
    fn open_sources(b: *Browser) Next {
        assert(b.over == .none);
        b.pause_reading();
        b.over = .{ .sources = .{ .screen = sources_screen.make(b.a) } };
        return .{ .open = b.over.sources.frame() };
    }

    /// The list the Sources page `s` ended with, tapped, copied as the library's look keeps
    /// it, with the folder in `data_dir` that holds its articles; null for none.
    fn chosen_list(
        s: *const sources_screen.Sources,
        ending: screen.Ending(sources_screen.Chosen),
        data_dir: []const u8,
    ) ?catalog.OneList {
        const done = switch (ending) {
            .done => |done| done,
            .closed, .interrupted => return null,
        };
        const row = switch (done) {
            .list => |row| row,
            .catalog, .check, .add => return null,
        };
        assert(row < s.lists_filled);
        const list = &s.lists[row];
        var folder_buffer: [saved_name.bytes_max]u8 = undefined;
        const lists = reading_lists.lists;
        const folder = lists.folder_of(data_dir, list.key, list.name(), &folder_buffer);
        return catalog.OneList.of(list.key, list.name(), folder);
    }

    /// The catalog the Sources page `s` ended with, tapped, copied; null for none.
    fn chosen_catalog(
        s: *const sources_screen.Sources,
        ending: screen.Ending(sources_screen.Chosen),
    ) ?opds_catalogs.Catalog {
        const done = switch (ending) {
            .done => |done| done,
            .closed, .interrupted => return null,
        };
        const row = switch (done) {
            .catalog => |row| row,
            .list, .check, .add => return null,
        };
        assert(row < s.catalogs_filled);
        return s.catalogs[row];
    }

    /// The catalog `chosen` browsed, from its first page, in the book's region:
    /// `open_sources` stopped the reading lists, and the cover being made is finished here.
    fn open_catalog(b: *Browser, chosen: *const opds_catalogs.Catalog) Next {
        assert(b.over == .none);
        assert(!b.reading.running());
        assert(!b.getting.running());
        var address_buffer: [url.address_bytes_max]u8 = undefined;
        var search_buffer: [url.address_bytes_max]u8 = undefined;
        const dir = b.a.state_dir;
        const found = opds_catalogs.listed(dir, chosen.key, &address_buffer, &search_buffer);
        const listed = found orelse
            return .{ .page = .{ .notice = "That catalog isn't listed any more." } };
        b.lib.settle_cover();
        b.over = .{ .catalog = .{ .screen = opds_browse.make(b.a, listed, chosen.name()) } };
        return .{ .open = b.over.catalog.frame() };
    }

    /// The Sources page ended as `ending` says, `chosen` and `catalog_chosen` what was tapped
    /// on it, if either was. It covered the screen whole, so whatever follows draws it all.
    fn sources_ended(
        b: *Browser,
        ending: screen.Ending(sources_screen.Chosen),
        chosen: ?catalog.OneList,
        catalog_chosen: ?opds_catalogs.Catalog,
    ) !Next {
        assert(b.over == .none);
        const a_list_may_be_gone = chosen == null;
        if (a_list_may_be_gone) b.count_waiting();
        const done = switch (ending) {
            .done => |done| done,
            .closed, .interrupted => return .{ .page = .{} },
        };
        switch (done) {
            .list => {
                var look = b.lib.look().*;
                look.filter = .articles;
                look.words = .{};
                look.lists = .{ .one = chosen.? };
                b.arrange(look);
                return .{ .page = .{} };
            },
            .catalog => return b.open_catalog(&catalog_chosen.?),
            .check => {
                b.ask_check(now_us());
                return .{ .page = .{} };
            },
            .add => {
                try b.show_above_search();
                return b.open_search();
            },
        }
    }

    /// The library back above where the search sheet goes, under a page that covered it.
    fn show_above_search(b: *Browser) !void {
        assert(b.over == .none);
        assert(b.pages.held[b.pages.shown] != null);
        b.a.display.put_back(b.under());
        try b.a.display.show_band(0, search_sheet.top);
    }

    /// A download started, or a sync asked for, at `now`: the library is looked at again
    /// every few seconds for a while, and Wi-Fi stays on for it, even while reading.
    fn watch(b: *Browser, now: u64) void {
        const until = now + wifi_pause.download_watch_us;
        b.watch_until = until;
        b.next_look_us = @min(b.next_look_us, now + download_poll_us);
        online.watch_downloads(b.a, now);
        assert(b.watch_until.? > now);
    }

    /// The books arranged as `look`, from their first page, and the items waiting counted
    /// of the lists it gets.
    fn arrange(b: *Browser, look: books.Look) void {
        b.lib.arrange(look);
        b.looked_anew();
        b.count_waiting();
    }

    /// The items waiting counted again, for the Articles' button, of the lists the look
    /// gets.
    fn count_waiting(b: *Browser) void {
        b.lists_waiting = reading_lists.waiting_count(b.a.state_dir, &b.lib.look().lists);
        assert(b.lists_waiting <= std.math.maxInt(u32));
    }

    /// The books just arranged anew: shown from their first page, those read through the
    /// look before never taken for what the page would be drawn from now.
    fn looked_anew(b: *Browser) void {
        b.pages.page = 0;
        b.shown_books.page = null;
        b.invariants();
    }

    /// The page kept one there is, after anything that may let fewer books through: a
    /// filter's book read, a place saved, a reload.
    fn keep_page(b: *Browser) void {
        const last = library.page_count(b.lib.count()) - 1;
        b.pages.page = @min(b.pages.page, last);
        b.invariants();
    }

    /// The hero's time left; none when the reader turned time left off.
    fn hero_time_left(hero: ?*catalog.Entry, user: *const user_data.UserData) catalog.TimeLeft {
        if (!user.settings.time_left) return .none;
        const h = hero orelse return .none;
        return h.time_left();
    }

    /// `read`, books as the library read them, with what it doesn't keep: the hero's time
    /// left, by the reader's settings, and how each download is getting on at `now`.
    fn as_drawn(b: *const Browser, read: library.Books, now: Now) library.Books {
        const a = b.a;
        var result = read;
        result.hero_time_left = hero_time_left(read.hero, &a.user);
        for (read.shown, result.coming[0..read.shown.len]) |*e, *coming| {
            const transfer = a.downloads.of(&a.health, e, now.boot_s);
            coming.* = if (transfer) |t| .of(t) else null;
        }
        assert(result.shown.len <= result.count);
        return result;
    }

    /// The books of the page shown as read for it: what it's drawn from.
    fn shown_as_read(b: *const Browser, page_view: library.View, now: Now) library.Books {
        assert(page_view.index == b.pages.page);
        return b.as_drawn(b.lib.books_of(page_view, b.shown_books), now);
    }

    /// What a page shows at its foot at `now`, `said` the line it was last given. The line, which
    /// answers the reader, goes first, but before a problem's notice only for `line_least_us`.
    fn foot_of(b: *const Browser, said: Said, now: Now) library.Foot {
        const a = b.a;
        assert(said.at_us <= now.mono_us);
        const problem: Problem = if (says_problems)
            a.sync_notice.shown(a.health.problem)
        else
            .none;
        const line: library.Foot = if (said.line.len > 0) .{ .line = said.line } else .none;
        if (problem == .none) return line;
        if (line == .line and now.mono_us - said.at_us < line_least_us) return line;
        return .{ .problem = problem };
    }

    /// What's set over library page `page_index` as it's drawn at `now`, given `said` to say.
    fn view_of(b: *const Browser, page_index: u32, said: Said, now: Now) library.View {
        const foot = b.foot_of(said, now);
        var result = b.lib.view_of(page_index, foot, today(b.a, now.unix_s));
        result.lists = .{
            .waiting = b.lists_waiting,
            .getting = if (b.getting.running() and b.getting.done < b.getting.total)
                .{ .done = b.getting.done, .total = b.getting.total }
            else
                null,
            .checking = b.reading_asked and b.reading.running(),
        };
        assert(result.index == page_index);
        return result;
    }

    /// Draws `books_drawn` and `view` whole into buffer `i`, given by `begin_draw`. What it
    /// was drawn from is read after, as drawing decodes covers, which are kept.
    fn draw_into(b: *Browser, i: u32, books_drawn: library.Books, view: library.View) !void {
        const a = b.a;
        assert(b.pages.held[i] == null);
        const page = a.display.page(b.pages.bufs[i]);
        try library.render(&a.regions.covers, a.ui, page, books_drawn, view);
        const drawn = library.drawn_as(books_drawn, view);
        b.pages.drew(i, &view, drawn);
        assert(b.pages.holding(view.index).? == i);
        log.info(draw_log ++ "{d}", .{view.index + 1});
    }

    /// The page of books shown made ready in the buffer shown, given `said` to say, its
    /// books read again: copied when one drawn ahead is as it would be now, or drawn.
    fn ready_shown(b: *Browser, said: Said, now: Now) !Made {
        const a = b.a;
        b.keep_page();
        const page_index = b.pages.page;
        assert(page_index < library.page_count(b.lib.count()));
        const view = b.view_of(page_index, said, now);
        const read = b.lib.read_page(view, b.shown_books);
        for (read.shown) |*e| if (e.is_local()) a.downloads.over(&a.health, e);
        const books_shown = b.as_drawn(read, now);
        if (view.foot == .line) log.info(notice_log.drawn ++ "{s}", .{view.foot.line});
        const want = library.drawn_as(books_shown, view);
        if (b.pages.take(page_index, &want)) |i| {
            b.pages.show(i, said);
            if (a.checks_copies) b.check_copy(books_shown, view);
            return .copy;
        }
        const i = b.pages.begin_draw(page_index, page_index);
        try b.draw_into(i, books_shown, view);
        b.pages.show(i, said);
        assert(b.pages.holding(page_index).? == b.pages.shown);
        return .draw;
    }

    /// On a test run, a page copied from one drawn ahead is drawn again in the overlay, and the
    /// log says whether the two are the same, under the status strip, drawn as a page is shown.
    fn check_copy(b: *Browser, books_shown: library.Books, view: library.View) void {
        const a = b.a;
        assert(a.checks_copies);
        assert(b.pages.holding(view.index).? == b.pages.shown);
        const fresh = a.display.compose_whole();
        library.render(&a.regions.covers, a.ui, fresh, books_shown, view) catch |err| {
            log.info(copy_log.unchecked ++ ": {s}", .{@errorName(err)});
            return;
        };
        const band = library.status_height * a.display.screen.stride;
        const same = std.mem.eql(u8, fresh.buf[band..], b.pages.shown_buf()[band..]);
        log.info("{s}", .{if (same) copy_log.same else copy_log.unlike});
    }

    /// Making the pages either side ready, as work ahead of the reader.
    fn near_work(b: *Browser) epd.Ahead.Work {
        return .{ .context = b, .step = prepare_near_step, .steps_max = near_steps_max };
    }

    fn prepare_near_step(context: *anyopaque) epd.Ahead.Did {
        const b: *Browser = @ptrCast(@alignCast(context));
        return if (b.prepare_near()) .piece else .none_left;
    }

    /// One step of it: a cover made, the page shown's first, or a page whose covers are ready
    /// drawn. False with nothing left to do now, a cover being made beside, or a page that failed.
    fn prepare_near(b: *Browser) bool {
        const a = b.a;
        const covers = &a.regions.covers;
        assert(b.pages.page < library.page_count(b.lib.count()));
        assert(b.toward == 1 or b.toward == -1);
        const now: Now = .read();
        const shown_view = b.view_of(b.pages.page, .{}, now);
        if (b.lib.make_cover(shown_view, b.shown_books)) return true;
        const covers_wait_for_the_one_beside = b.lib.making_cover();
        if (covers_wait_for_the_one_beside) return false;
        const pages = library.page_count(b.lib.count());
        const near = neighbours(b.pages.page, b.toward, pages);
        for (near.slice()) |page| {
            const view = b.view_of(page, .{}, now);
            if (b.lib.prepare_cover(covers, a.ui, view)) return true;
            const books_near = b.as_drawn(b.lib.read_page(view, b.near_books), now);
            if (library.prepare_hero_cover(covers, a.ui, books_near)) return true;
            const want = library.drawn_as(books_near, view);
            if (b.pages.take(page, &want) != null) continue;
            const i = b.pages.begin_draw(page, b.pages.page);
            b.draw_into(i, books_near, view) catch |err| {
                log.info("library page {d} not drawn ahead: {s}", .{
                    page + 1,
                    @errorName(err),
                });
                return false;
            };
            return true;
        }
        return false;
    }

    /// Back from a book or a reload: everything drawn again with a flash, saying `notice`,
    /// and the status, which may be minutes old, read on the ticks after.
    fn show_everything(b: *Browser, notice: []const u8, now: Now) !void {
        const a = b.a;
        assert(b.over == .none);
        const a_book_is_coming = b.lib.downloading_count() > 0;
        if (a_book_is_coming) online.watch_downloads(a, now_us());
        const t0 = now_us();
        const made = try b.ready_shown(.{ .line = notice, .at_us = now.mono_us }, now);
        const ready_ms = (now_us() - t0) / std.time.us_per_ms;
        log.info(render_log ++ "({s}) {d} ms", .{ @tagName(made), ready_ms });
        _ = try b.present(.flash);
        a.note_battery();
        b.status_stale = true;
        assert(b.pages.holding(b.pages.page).? == b.pages.shown);
    }

    /// The page alone, made ready again saying what `drawing` says, and the turn that
    /// asked for it, if one did, logged with how long it took.
    fn show_page(b: *Browser, drawing: Drawing, now: Now) !void {
        assert(b.over == .none);
        if (drawing.touch != null) assert(drawing.notice.len == 0);
        const started_us = now_us();
        const said: Said = .{ .line = drawing.notice, .at_us = now.mono_us };
        const made = try b.ready_shown(said, now);
        const ready_us = now_us();
        const shown = try b.present(.screen);
        const touched = drawing.touch orelse return;
        log_turn(b.pages.page, touched, made, started_us, ready_us, shown);
    }

    /// The page shown made ready again at `now`, what it's drawn from having moved on, and only
    /// the part that looks different shown, without a flash: a word on one tile refreshes that.
    fn show_moved_on(b: *Browser, now: Now) !void {
        const a = b.a;
        assert(b.over == .none);
        assert(b.pages.held[b.pages.shown] != null);
        _ = try b.ready_shown(b.pages.held[b.pages.shown].?.said, now);
        const buf = b.pages.shown_buf();
        try library.draw_status(a.ui, a.display.page(buf), &b.pages.strip);
        b.ahead.begin(b.near_work());
        log_page(b.shown_books.books(), b.pages.page);
        const changed = a.display.differing(buf) orelse return;
        @memcpy(a.display.screen.pixels, buf);
        try a.display.screen.show_region(changed.x, changed.y, changed.w, changed.h, .screen);
    }

    /// The buffer shown, its status strip drawn from the status as last read, put on screen
    /// with `refresh`; while the panel refreshes, the pages either side are made ready.
    fn present(b: *Browser, refresh: epd.Refresh) !Shown {
        const a = b.a;
        b.invariants();
        assert(b.pages.holding(b.pages.page).? == b.pages.shown);
        try library.draw_status(a.ui, a.display.page(b.pages.shown_buf()), &a.quick);
        b.pages.strip = a.quick;
        @memcpy(a.display.screen.pixels, b.pages.shown_buf());
        const copied_us = now_us();
        const screen_shown = try a.display.screen.show_ahead(refresh, &b.ahead, b.near_work());
        const shown: Shown = .{ .copied_us = copied_us, .refresh = screen_shown };
        log_page(b.shown_books.books(), b.pages.page);
        assert(shown.copied_us <= shown.refresh.queued_us);
        return shown;
    }

    /// A step of reading the status: begun if none is under way, and taken in once the
    /// device has answered. Till then the chore stays due.
    fn step_status(b: *Browser) !void {
        if (b.status_reading == null) {
            b.status_begun_s = os.unix_time();
            b.status_reading = @as(platform.status.Reading, undefined);
            platform.status.begin(&b.status_reading.?, b.a.quick);
        }
        const fresh = platform.status.ended(&b.status_reading.?) orelse return;
        b.status_reading = null;
        try b.read_status(fresh, b.status_begun_s);
        assert(b.status_reading == null);
    }

    /// The status as just read, `fresh`, its clock at `begun_s`, the reading's start: the strip
    /// drawn again alone if it moved on. However long the device took, a new minute since is due.
    fn read_status(b: *Browser, fresh: quick_model.Quick, begun_s: u64) !void {
        const a = b.a;
        const read_at: Now = .read();
        var begun = read_at;
        begun.unix_s = begun_s;
        b.status_stale = false;
        b.status_minute = begun.minute();
        b.status_read_us = read_at.mono_us;
        a.quick = fresh;
        const on_screen = &b.pages.strip;
        if (fresh.same_strip(on_screen)) return;
        const buf = b.pages.shown_buf();
        try library.draw_status(a.ui, a.display.page(buf), &a.quick);
        b.pages.strip = a.quick;
        const band = library.status_height * a.display.screen.stride;
        assert(library.status_height <= a.display.screen.height);
        assert(band <= buf.len);
        assert(buf.len == a.display.screen.pixels.len);
        @memcpy(a.display.screen.pixels[0..band], buf[0..band]);
        try b.show_strip_soon();
    }

    /// The status strip shown once the panel is free, not waited for: touches are read and the
    /// ticks go on meanwhile, and whatever's shown next waits for it first.
    fn show_strip_soon(b: *Browser) !void {
        const eink = b.a.display.screen;
        assert(library.status_height <= eink.height);
        try eink.show_soon(0, 0, eink.width, library.status_height, .clock);
    }

    /// The library read again in place, after `export_first` has the device write its
    /// catalog out afresh. A book landing while it's written is a change still to see.
    fn reload(b: *Browser, how: enum { export_first, as_is }) void {
        b.pages.invariants();
        assert(b.lib.shared.in_use);
        const before_the_export = books.CatalogFacts.read();
        if (how == .export_first) platform.catalog.refresh();
        b.lib.reload(if (how == .export_first) before_the_export else null);
        b.keep_page();
    }

    /// What a tap at `x`,`y` lands on, on the page shown as it's drawn at `now`: the notice
    /// of a problem, over whatever's under it, first.
    fn hit_at(b: *const Browser, x: i32, y: i32, now: Now) library.Hit {
        const page_index = b.pages.page;
        const count = b.lib.count();
        assert(page_index < library.page_count(count));
        if (b.problem_shown() != .none) if (library.problem_hit(x, y)) |h| return h;
        const headed = b.view_of(page_index, .{}, now).heading() != null;
        const h = library.hit(x, y, page_index, count, headed);
        if (h == .book) assert(h.book < count);
        return h;
    }

    /// The problem the page on screen has a notice of; `.none` for no notice.
    fn problem_shown(b: *const Browser) Problem {
        b.pages.invariants();
        const held = b.pages.held[b.pages.shown] orelse return .none;
        return switch (held.foot) {
            .none, .line => .none,
            .problem => |problem| problem,
        };
    }

    fn on_tap_at(b: *Browser, t: screen.Tap, now: Now) !Next {
        b.invariants();
        assert(b.over == .none);
        const a = b.a;
        const h = b.hit_at(t.x, t.y, now);
        log.info("library tap {s} at {d},{d}", .{ @tagName(h), t.x, t.y });
        const look = b.lib.look();
        switch (h) {
            .none => return .nothing,
            .next => return b.turn(1, t.touch()),
            .prev => return b.turn(-1, t.touch()),
            .search => return b.open_search(),
            .heading_button => return b.tap_heading(now),
            .filter => {
                const list: FilterList = .{
                    .a = a,
                    .hero = b.pages.page == 0,
                    .shown = look.filter,
                    .order = look.order,
                };
                b.over = .{ .filters = .{ .screen = list } };
                return .{ .open = b.over.filters.frame() };
            },
            .stats => {
                b.over = .{ .stats = .{ .screen = stats_screen.make(a, &b.lib) } };
                return .{ .open = b.over.stats.frame() };
            },
            .menu => return b.open_panel(),
            .problem => return b.open_sync_page(),
            .problem_close => {
                a.sync_notice.put_away(b.problem_shown());
                return .moved_on;
            },
            .battery => {
                b.over = .{ .battery = .{ .screen = undefined } };
                battery_screen.open(a, &b.over.battery.screen);
                return .{ .open = b.over.battery.frame() };
            },
            .hero => {
                const hero = b.lib.hero_picked() orelse return .nothing;
                a.display.flash(library.hero_rect(a.display.screen.width));
                return b.open_book(hero, "");
            },
            .hero_dots => return b.act_on(b.lib.hero() orelse return .nothing),
            .book => |i| return b.tapped_book(i),
        }
    }

    /// The heading's button tapped: the Articles' gets the reading lists' items or checks for some;
    /// any other goes back to every book, out of a search or the hidden books.
    fn tap_heading(b: *Browser, now: Now) Next {
        assert(b.over == .none);
        const heading = b.view_of(b.pages.page, .{}, now).heading().?;
        if (heading == .articles) return b.ask_lists(now_us());
        var look = b.lib.look().*;
        look.words = .{};
        if (look.filter == .hidden) look.filter = .all;
        b.arrange(look);
        assert(b.lib.look().filter != .hidden);
        return .{ .page = .{} };
    }

    /// The `i`th book let through tapped, on the page shown: opened when it's here; its sheet,
    /// when there's something to say of its download; or asked whether to download it.
    fn tapped_book(b: *Browser, i: u32) !Next {
        const a = b.a;
        const first = library.page_range(b.pages.page, b.lib.count()).first;
        assert(i >= first);
        assert(i < b.lib.count());
        const chosen = b.shown_books.picked(i - first);
        const entry = chosen.entry;
        if (entry.is_local()) {
            a.display.flash(library.book_rect(i, b.pages.page));
            return b.open_book(chosen, "");
        }
        if (a.downloads.of(&a.health, entry, os.boot_s()) != null) return b.act_on(entry);
        assert(entry.availability == .cloud);
        b.over = .{ .download_ask = .{
            .child = .{ .screen = actions.download_ask(a, b.under(), entry) },
            .chosen = chosen,
        } };
        return .{ .open = b.over.download_ask.child.frame() };
    }

    /// A book's actions sheet ended: what it changed done, nothing when it closed.
    fn sheet_ended(b: *Browser) Next {
        assert(b.over == .sheet);
        const change: actions.Change = switch (b.over.sheet.ended()) {
            .done => |change| change,
            .closed, .interrupted => .none,
        };
        b.over = .none;
        return b.acted(change);
    }

    /// The card asking whether to download a book in the cloud ended: what it was answered
    /// done, as the sheet's actions are.
    fn download_ended(b: *Browser) !Next {
        assert(b.over == .download_ask);
        const chosen = b.over.download_ask.chosen;
        const ending = b.over.download_ask.child.ended();
        b.over = .none;
        return b.acted(try actions.download_answered(b.a, b.under(), chosen.entry, ending));
    }

    /// Holding a book brings up its actions.
    fn on_hold(b: *Browser, x: i32, y: i32, now: Now) !Next {
        b.invariants();
        assert(b.over == .none);
        const h = b.hit_at(x, y, now);
        log.info("library tap {s} at {d},{d}", .{ @tagName(h), x, y });
        return switch (h) {
            .book => |i| book: {
                const first = library.page_range(b.pages.page, b.lib.count()).first;
                break :book b.act_on(b.shown_books.book(i - first));
            },
            .hero, .hero_dots => b.act_on(b.lib.hero() orelse return .nothing),
            .none,
            .prev,
            .next,
            .menu,
            .battery,
            .search,
            .stats,
            .heading_button,
            .filter,
            .problem,
            .problem_close,
            => .nothing,
        };
    }

    /// The search sheet, over the books listed: a search finds among them, so the hidden
    /// books, if they show, go behind their PIN again, before what's shown is kept.
    fn open_search(b: *Browser) Next {
        assert(b.over == .none);
        b.relock();
        const kept: SearchKept = .{ .look = b.lib.look().*, .page = b.pages.page };
        assert(kept.look.filter != .hidden);
        const sheet = LibrarySearch{ .a = b.a, .lib = &b.lib, .typed = kept.look.words };
        b.over = .{ .search = .{ .child = .{ .screen = sheet }, .kept = kept } };
        return .{ .open = b.over.search.child.frame() };
    }

    /// A page of books on (1) or back (-1), asked for by `touched`, with the turns waiting
    /// behind it (input.zig `take_turn`): a burst of them draws the page they lead to alone.
    fn turn(b: *Browser, direction: i32, touched: input_mod.Touch) Next {
        assert(direction == 1 or direction == -1);
        b.invariants();
        const from = b.pages.page;
        const taken = b.a.input.take_turn(error{}, Turns.of(b), direction, from);
        const target = (taken catch |err| switch (err) {}).to orelse return .nothing;
        assert(target != from);
        b.toward = if (target > from) 1 else -1;
        b.pages.page = target;
        b.invariants();
        return .{ .page = .{ .touch = touched } };
    }

    /// The search sheet ended: closed, what was searched before (`kept`) stays; done, the
    /// library searches for what was `typed`, opens a match, or goes to the address typed.
    fn searched(
        b: *Browser,
        ending: screen.Ending(SearchEnd),
        kept: SearchKept,
        typed: search.Query,
    ) !Next {
        assert(typed.len <= typed.buf.len);
        assert(kept.look.words.len <= kept.look.words.buf.len);
        const end: SearchEnd = switch (ending) {
            .done => |end| end,
            .closed, .interrupted => .cancel,
        };
        var look = b.lib.look().*;
        switch (end) {
            .cancel => {
                b.show_kept(kept);
                return .{ .page = .{} };
            },
            .search => {
                look.words = typed;
                b.arrange(look);
                return .{ .page = .{} };
            },
            .follow => {
                b.show_kept(kept);
                b.free_book_region();
                var address_buffer: [url.typed_bytes_max]u8 = undefined;
                const address = url.typed_address(&address_buffer, typed.slice()).?;
                const following = list_follow.make(b.a, b.under(), address);
                b.over = .{ .following = .{ .screen = following } };
                return .{ .open = b.over.following.frame() };
            },
            .save => {
                b.show_kept(kept);
                b.free_book_region();
                var address_buffer: [url.typed_bytes_max]u8 = undefined;
                const address = url.typed_address(&address_buffer, typed.slice()).?;
                b.over = .{ .saving = .{ .screen = article_save.make(b.a, b.under(), address) } };
                return .{ .open = b.over.saving.frame() };
            },
            .open => |row| {
                const chosen = b.lib.match_picked(row);
                look.words = .{};
                b.arrange(look);
                return b.open_book(chosen, "");
            },
        }
    }
    /// What the library showed as the search sheet opened, its page made ready again as it's next
    /// drawn: a copy of the one held.
    fn show_kept(b: *Browser, kept: SearchKept) void {
        assert(kept.look.filter != .hidden);
        b.lib.arrange(kept.look);
        b.pages.page = kept.page;
        b.invariants();
    }

    /// The book's region free for what opens next, the reading lists that read in it stopped. The
    /// cover being made is finished: its scratch and a book don't fit at once (setup.zig).
    fn free_book_region(b: *Browser) void {
        b.lib.settle_cover();
        b.pause_reading();
        assert(!b.lib.making_cover());
        assert(b.a.regions.book.empty());
    }

    /// Opens a book, with the password it's locked with, if it is. One the library's build found
    /// locked asks for that before any try: finding it locked again takes as long as opening it.
    fn open_book(b: *Browser, chosen: Picked, password: []const u8) !Next {
        const entry = chosen.entry;
        assert(entry.is_local());
        assert(b.lib.local_count() > 0);
        if (entry.needs_password() and password.len == 0) return b.ask_password(chosen, .first);
        const was_read = entry.is_read();
        b.free_book_region();
        b.over = .{ .book = .{
            .child = .{ .screen = undefined },
            .id = chosen.id,
            .was_read = was_read,
        } };
        reader.open(&b.over.book.child.screen, b.a, entry, password) catch |err| {
            log.info("could not open book: {s}", .{@errorName(err)});
            b.over = .none;
            if (err == error.NeedsPassword) {
                return b.ask_password(chosen, if (password.len > 0) .wrong else .first);
            }
            const never_opened: Closed = .{
                .outcome = .failed,
                .was_read = was_read,
                .place_saved = true,
                .progress = .of(entry.*),
                .leaving = .{},
            };
            return b.book_closed(chosen.id, entry, never_opened);
        };
        return .{ .open = b.over.book.child.frame() };
    }

    /// Asks for the password a locked book opens with, saying so again after one typed
    /// didn't open it (`ask`).
    fn ask_password(b: *Browser, chosen: Picked, ask: password_screen.Ask) Next {
        assert(b.over == .none);
        assert(chosen.entry.is_local());
        b.over = .{ .password = .{
            .child = .{ .screen = .{ .a = b.a, .ask = ask } },
            .chosen = chosen,
        } };
        return .{ .open = b.over.password.child.frame() };
    }

    /// How a book ended: finishing one read before it opened offers no next.
    const Closed = struct {
        outcome: reader.Outcome,
        was_read: bool,
        place_saved: bool,
        /// How far it was read, as it closed.
        progress: catalog.Progress,
        /// What's left to do of it.
        leaving: reader.Leaving,
        /// What the library lists changed over it (screens/reader.zig).
        listing_changed: bool = false,

        /// What the library says as it's back, however the book ended: a place the drive
        /// didn't take is lost.
        fn notice(c: Closed) []const u8 {
            if (c.outcome == .failed) assert(c.place_saved);
            return switch (c.outcome) {
                .failed => "This book can't be opened here.",
                .stopped => if (c.place_saved)
                    "This book stopped. Your place is saved."
                else
                    "This book stopped. Its place couldn't be saved.",
                .library, .quit => if (c.place_saved) "" else "Your place couldn't be saved.",
            };
        }
    };

    /// The book ended: noface leaves, or the library is back, offering the next of a series just
    /// finished, when it's on the device and not read yet. What's lost is said, whichever comes.
    fn book_closed(b: *Browser, id: u32, entry: *const catalog.Entry, closed: Closed) !Next {
        const a = b.a;
        assert(entry.is_local());
        assert(b.over == .none);
        const outcome = closed.outcome;
        const said = closed.notice();
        var series_buffer: [index.text_bytes_max]u8 = undefined;
        const series = series_copy(&series_buffer, entry.series);
        const part: index.Part = .of(entry);
        b.lib.save(id, closed.progress);
        b.keep_page();
        if (outcome == .quit) {
            closed.leaving.finish_leaving(&a.wifi_note);
            say_at_once(a, said);
            return .leave;
        }
        const now = now_us();
        b.status_until = now + status_watch_us;
        if (closed.listing_changed) b.reload_due = true;
        b.back_in_library(now);
        const whole: Whole = .{ .notice = said, .leaving = closed.leaving };
        if (closed.was_read or !closed.progress.is_read()) return .{ .everything = whole };
        const mine = series orelse return .{ .everything = whole };
        const next = b.lib.next_in_series(mine, part) orelse return .{ .everything = whole };
        assert(!next.entry.is_read());
        assert(next.id != id);
        closed.leaving.finish(a);
        b.over = .{ .up_next = .{ .offer = .{}, .next = next } };
        const offer = actions.up_next(a, next.entry, &b.over.up_next.offer) orelse {
            b.over = .none;
            return .{ .everything = .{ .notice = said } };
        };
        say_at_once(a, said);
        return .{ .open = offer };
    }

    /// `series` copied, its name into `buffer`: saving the book's place and finding its
    /// next read over the slot its own is in (`Picked`), and a reload lets go of the index.
    fn series_copy(buffer: *[index.text_bytes_max]u8, series: ?catalog.Series) ?catalog.Series {
        const s = series orelse return null;
        assert(s.name.len > 0);
        assert(s.name.len <= buffer.len);
        @memcpy(buffer[0..s.name.len], s.name);
        return .{ .name = buffer[0..s.name.len], .index = s.index, .last = s.last };
    }

    /// The up-next card ended: the next book now, or the library back.
    fn offer_ended(b: *Browser) !Next {
        const next = b.over.up_next.next;
        assert(b.over.up_next.offer.ending != null);
        assert(next.entry.is_local());
        const chosen = actions.up_next_closed(b.a, &b.over.up_next.offer);
        b.over = .none;
        if (!chosen) return .{ .everything = .{} };
        return b.open_book(next, "");
    }

    /// A book's actions sheet, and the library read again if they changed it.
    fn act_on(b: *Browser, entry: *const catalog.Entry) Next {
        b.pages.invariants();
        assert(b.over == .none);
        b.over = .{ .sheet = .{ .screen = undefined } };
        actions.begin_sheet(&b.over.sheet.screen, b.a, entry, &b.lib, b.under());
        return .{ .open = b.over.sheet.frame() };
    }

    /// The book's actions ended, having changed `change`: everything drawn again with a flash.
    /// A download is watched, and badges its cover on the page alone, which needs none.
    fn acted(b: *Browser, change: actions.Change) Next {
        b.invariants();
        assert(b.over == .none);
        switch (change) {
            .none => return .nothing,
            .redraw => return .{ .everything = .{} },
            .reload => b.reload(.as_is),
            .other => b.reload(.export_first),
            .not_marked => return .{ .everything = .{ .notice = actions.not_marked_notice } },
            .not_hidden => return .{ .everything = .{ .notice = actions.not_hidden_notice } },
            .not_unhidden => return .{ .everything = .{ .notice = actions.not_unhidden_notice } },
            .not_deleted => return .{ .everything = .{ .notice = actions.not_deleted_notice } },
            .downloading => {
                b.watch(now_us());
                b.reload(.export_first);
                return .{ .page = .{} };
            },
        }
        return .{ .everything = .{} };
    }

    /// The catalog looked at again at `now`, or the download watched, once more as its watch
    /// runs out, and the pages either side made ready afresh, so a turn is still a copy.
    fn look_again(b: *Browser, now: u64) Next {
        assert(now >= b.next_look_us);
        assert(b.over == .none);
        b.landed_seen = b.a.health.landed;
        b.ahead.begin(b.near_work());
        const every_us: u64 = if (b.watch_until != null) download_poll_us else idle_tick_us;
        b.next_look_us = now + every_us;
        b.reload_if_due();
        if (b.read_lists(now)) |saved| return saved;
        if (b.watch_until) |until| {
            const last_look = now >= until;
            if (last_look) b.watch_until = null;
            return b.reload_if_downloaded();
        }
        if (!b.lib.catalog_changed()) return .nothing;
        return b.reload_if_downloaded();
    }

    /// The reading lists at `now`: a step of the getting, or of the check, one started once
    /// it's due with Wi-Fi on. Null while there's nothing to show of it.
    fn read_lists(b: *Browser, now: u64) ?Next {
        assert(b.over == .none);
        assert(!(b.getting.running() and b.reading.running()));
        const places = b.list_places(now);
        if (b.getting.running()) return b.get_step(places);
        if (!b.reading.running()) {
            if (b.reading_checked_us) |checked| {
                if (now < checked + reading_lists.check_gap_us) return null;
            }
            if (!online.likely_on(b.a)) return b.lists_offline();
            b.reading_checked_us = now;
            b.lib.settle_cover();
            const some_followed = b.reading.start(places);
            if (!some_followed) return b.lists_checked(0, 0);
            assert(b.a.regions.book.empty());
            b.next_look_us = @min(b.next_look_us, now + reading_poll_us);
            if (b.reading_asked) return .{ .page = .{} };
        }
        b.next_look_us = @min(b.next_look_us, now + reading_poll_us);
        const still_fetching = b.reading.waiting(now);
        if (still_fetching) return null;
        b.lib.settle_cover();
        assert(b.a.regions.book.empty());
        const ticked = b.reading.tick(places);
        assert(b.a.regions.book.empty());
        const found = ticked orelse return null;
        b.reading_checked_us = now;
        return b.lists_checked(found, b.reading.unread);
    }

    /// What a check or a getting reads and writes, at `now`.
    fn list_places(b: *const Browser, now: u64) reading_lists.Places {
        const places: reading_lists.Places = .{
            .data_dir = b.a.state_dir,
            .documents = b.a.documents,
            .now_us = now,
            .now_s = os.unix_time(),
        };
        assert(places.data_dir.len > 0);
        return places;
    }

    /// A check done, having found `found` items new, with `unread` of its lists not read: said
    /// when something's new or the reader asked, a getting asked for meanwhile going first.
    fn lists_checked(b: *Browser, found: u32, unread: u32) ?Next {
        assert(!b.reading.running());
        const asked = b.reading_asked;
        b.reading_asked = false;
        b.count_waiting();
        if (b.get_asked) {
            b.get_asked = false;
            if (b.start_getting(now_us())) return .{ .page = .{} };
        }
        if (found > 0) {
            const notice = "New articles in your reading lists. Get them under Articles.";
            return .{ .page = .{ .notice = notice } };
        }
        if (!asked) return null;
        if (unread > 0) return .{ .page = .{ .notice = "Some reading lists couldn't be read." } };
        return .{ .page = .{ .notice = "Nothing new in your reading lists." } };
    }

    /// A check due with Wi-Fi off: said when the reader asked for it.
    fn lists_offline(b: *Browser) ?Next {
        assert(!b.reading.running());
        if (!b.reading_asked) return null;
        b.reading_asked = false;
        return .{ .page = .{ .notice = "Connect to Wi-Fi to check your reading lists." } };
    }

    /// A getting's next step: each item done is counted under Articles, and once the last
    /// is, the library is read again and what came of it said.
    fn get_step(b: *Browser, places: reading_lists.Places) ?Next {
        assert(b.getting.running());
        b.next_look_us = @min(b.next_look_us, places.now_us + reading_poll_us);
        const still_fetching = b.getting.waiting(places.now_us);
        if (still_fetching) return null;
        b.lib.settle_cover();
        assert(b.a.regions.book.empty());
        const done_before = b.getting.done;
        const ticked = b.getting.tick(places);
        assert(b.a.regions.book.empty());
        const one_more_done = b.getting.done != done_before;
        if (one_more_done) b.count_waiting();
        const saved = ticked orelse {
            const count_shown = b.lib.look().filter == .articles;
            return if (one_more_done and count_shown) .{ .page = .{} } else null;
        };
        platform.power.hold_awake(false);
        log.info("lists got {d} of {d}", .{ saved, b.getting.done });
        b.reload(.as_is);
        const notice = got_notice(saved, b.getting.done, b.getting.unsaved);
        return .{ .page = .{ .notice = notice } };
    }

    /// What a getting that saved `saved` of the `tried` items it tried says: when none, why
    /// the last wasn't, as saving one link says it. None tried: every list was let go of.
    fn got_notice(saved: u32, tried: u32, unsaved: ?article_download.Outcome) []const u8 {
        assert(saved <= tried);
        if (saved < tried) assert(unsaved != null);
        if (saved == 0) {
            if (unsaved) |outcome| return article_save.saved_of(outcome).notice();
            return "The articles couldn't be saved.";
        }
        if (saved < tried) return "Some articles couldn't be saved.";
        return "New articles saved.";
    }

    /// The Articles' button tapped at `now`: what's waiting got, or the lists checked. One
    /// tapped as a check runs by itself makes it the reader's, a getting to follow it.
    fn ask_lists(b: *Browser, now: u64) Next {
        assert(b.over == .none);
        if (b.getting.running()) return .nothing;
        if (b.reading.running()) {
            if (b.lists_waiting > 0) b.get_asked = true;
            if (b.reading_asked) return .nothing;
            b.reading_asked = true;
            return .{ .page = .{} };
        }
        if (!online.likely_on(b.a)) {
            const notice = if (b.lists_waiting > 0)
                "Connect to Wi-Fi to get your articles."
            else
                "Connect to Wi-Fi to check your reading lists.";
            return .{ .page = .{ .notice = notice } };
        }
        b.next_look_us = now;
        if (b.lists_waiting == 0) {
            b.ask_check(now);
            return .nothing;
        }
        const some_still_wait = b.start_getting(now);
        if (!some_still_wait) b.lists_waiting = 0;
        return .{ .page = .{} };
    }

    /// The lists checked at the next look, `now`, as the reader asked, to be told even of
    /// nothing found. One under way goes on, and none starts beside a getting.
    fn ask_check(b: *Browser, now: u64) void {
        if (b.getting.running()) return;
        b.reading_asked = true;
        if (b.reading.running()) return;
        b.reading_checked_us = null;
        b.next_look_us = @min(b.next_look_us, now);
        assert(b.reading_asked);
    }

    /// A getting started at `now`, the device held awake for it, as a lock would stall it:
    /// false when nothing waits. The waiting file is read in the book's region.
    fn start_getting(b: *Browser, now: u64) bool {
        assert(!b.reading.running());
        assert(!b.getting.running());
        b.lib.settle_cover();
        if (!b.getting.start(b.list_places(now), &b.lib.look().lists)) return false;
        platform.power.hold_awake(true);
        b.next_look_us = @min(b.next_look_us, now);
        return true;
    }

    /// The reading lists' check or getting stopped: a check starts again at the next look; a
    /// getting only when asked, the library read again once in front if it had saved anything.
    fn pause_reading(b: *Browser) void {
        if (b.reading.running()) {
            b.reading.pause();
            b.reading_checked_us = null;
            b.reading_asked = false;
        }
        b.get_asked = false;
        if (b.getting.running()) {
            const saved = b.getting.pause(b.a.state_dir);
            platform.power.hold_awake(false);
            if (saved > 0) b.reload_due = true;
        }
        b.count_waiting();
        assert(!b.reading.running());
        assert(!b.getting.running());
    }

    /// The library read again if a getting paused had saved anything: as it's in front
    /// again, never while a book or a card is chosen or open.
    fn reload_if_due(b: *Browser) void {
        if (!b.reload_due) return;
        b.reload_due = false;
        b.reload(.as_is);
        assert(!b.reload_due);
    }

    /// Back in the library at `now` from a book: the lists checked again at the next look
    /// when the last check was `return_gap_us` ago or more.
    fn back_in_library(b: *Browser, now: u64) void {
        b.reload_if_due();
        const checked = b.reading_checked_us orelse return;
        if (now < checked + return_gap_us) return;
        b.reading_checked_us = null;
        b.next_look_us = @min(b.next_look_us, now);
        assert(b.reading_checked_us == null);
    }

    /// The first tick after waking: the catalog written out afresh, for what came in sleep. A list
    /// it changed is shown whole. The reading lists are checked, their clock stopping in sleep.
    fn on_woken_read(b: *Browser) !Next {
        assert(b.list_stale);
        b.list_stale = false;
        b.reading_checked_us = null;
        b.next_look_us = @min(b.next_look_us, now_us());
        const a = b.a;
        const listed = file.facts_of(a.library_path);
        const before_the_export = books.CatalogFacts.read();
        platform.catalog.refresh();
        b.lib.saw_catalog(before_the_export);
        const nothing_new = std.meta.eql(listed, file.facts_of(a.library_path));
        if (nothing_new) {
            b.status_stale = true;
            return .nothing;
        }
        b.reload(.as_is);
        assert(!b.list_stale);
        return .{ .everything = .{} };
    }

    /// The library read again when a watched book arrived or the catalog moved on, and its page
    /// drawn when that changed the books shown. A book arrived is listed by a new build.
    fn reload_if_downloaded(b: *Browser) Next {
        b.invariants();
        assert(b.over == .none);
        const watched = b.lib.watch_download();
        if (watched == .waiting) return .nothing;
        if (watched == .arrived) b.lib.arrived();
        const before = b.lib.shelf();
        const shown_before = b.lib.count();
        b.reload(.export_first);
        const same_books = std.meta.eql(before, b.lib.shelf());
        const same_let_through = shown_before == b.lib.count();
        if (same_books and same_let_through) return .nothing;
        if (before.local != b.lib.local_count()) b.watch_until = null;
        return .{ .page = .{} };
    }

    /// The device locks: the hero on the lock screen, which puts nothing back as it ends, the
    /// library being drawn afresh.
    fn on_lock(b: *Browser) Next {
        const hero: ?*const catalog.Entry = b.lib.hero();
        assert(b.over == .none);
        b.over = .{ .lock = .{ .screen = lock.make(b.a, hero, .{ .restore = false }) } };
        return .{ .open = b.over.lock.frame() };
    }

    /// Woken: drawn at once as it was before sleeping, the status and the list read after,
    /// on ticks. Ended with noface leaving, which follows, nothing is drawn.
    fn on_woken(b: *Browser, ending: screen.Ending(bool)) Next {
        const a = b.a;
        assert(ending != .closed);
        if (ending != .done) return .nothing;
        const put_back = ending.done;
        assert(!put_back);
        assert(!a.input.panel.locked);
        a.note_battery();
        b.list_stale = true;
        return .{ .everything = .{} };
    }
};

/// A notice said over whatever is on screen, at once, where the library isn't drawn first
/// to say it.
fn say_at_once(a: *app.App, notice: []const u8) void {
    if (notice.len == 0) return;
    log.info(notice_log.at_once ++ "{s}", .{notice});
    app.show_notice(a, notice);
}

/// The library's page turns, as input.zig `take_turn` takes them.
const Turns = struct {
    fn of(b: *Browser) input_mod.Turns(error{}) {
        return .{ .context = b, .turn_of = turn_of, .last_page = last_page };
    }

    /// Which way a turn waiting behind the one being made goes, a tap judged against the page
    /// on screen, as the finger saw it. Null for anything else, handled once the turn is drawn.
    fn turn_of(context: *anyopaque, action: input_mod.Action) ?i32 {
        const b: *const Browser = @ptrCast(@alignCast(context));
        b.invariants();
        assert(b.over == .none);
        return switch (action) {
            .tap => |tap| switch (b.hit_at(tap.x, tap.y, .read())) {
                .next => 1,
                .prev => -1,
                .none, .menu, .battery, .hero, .hero_dots, .heading_button => null,
                .filter, .search, .stats, .book, .problem, .problem_close => null,
            },
            .swipe => |swipe| swipe.direction,
            .page_key => |key| key.direction,
            .hold, .pull, .drag, .drag_end, .tick, .charger => null,
            .lock, .unlock, .computer, .stop => null,
        };
    }

    /// The library's last page: all of them are there from the start.
    fn last_page(context: *anyopaque, page: u32) error{}!u32 {
        const b: *const Browser = @ptrCast(@alignCast(context));
        assert(page > 0);
        return library.page_count(b.lib.count()) - 1;
    }
};

/// What the library says, once, as the books are put in `order`.
fn sorted_notice(order: catalog.Order) []const u8 {
    const result = switch (order) {
        inline else => |o| "Sorted: " ++ comptime o.label(),
    };
    assert(result.len > 0);
    return result;
}

/// A library of no books on its one page, nothing drawn or made ready and nothing wrong, so the
/// clocks alone make a chore due. The wall clock itself stands far from the moments tests pass.
const TestLibrary = struct {
    const State = @typeInfo(@FieldType(books.Library, "state")).pointer.child;
    const element_bytes_max = sorter.element_bytes(@sizeOf(u32), @sizeOf(u32));

    state: State,
    arena: [2 * (element_bytes_max + @sizeOf(u32))]u8 align(@alignOf(u32)),
    read: [pages_read]books.PageBooks,
    a: app.App,
    work: worker.Worker,
    b: Browser,

    fn create() !*TestLibrary {
        const alloc = std.testing.allocator;
        const t = try alloc.create(TestLibrary);
        t.state = .{ .arranged = undefined, .beats = .start(null) };
        t.state.arranged = .start(&t.arena, "/tmp", "none", element_bytes_max, &t.state.beats);
        t.read = @splat(.{});
        t.a = undefined;
        t.a.quick = .{};
        t.a.health = .{};
        t.work = .{ .runs = .in_turn };
        t.b = .{
            .a = &t.a,
            .lib = .{ .shared = undefined, .sources = undefined, .state = &t.state },
            .pages = .{ .bufs = undefined },
            .shown_books = &t.read[0],
            .near_books = &t.read[1],
            .next_look_us = 2 * idle_tick_us,
            .reading = .{ .budget = .{ .name = "reading lists", .child = alloc, .limit = 0 } },
            .getting = .{ .budget = .{ .name = "reading lists", .child = alloc, .limit = 0 } },
        };
        t.b.lib.sources.work = &t.work;
        os.fake_us = 0;
        t.b.status_minute = last_second.minute();
        assert(os.unix_time() / std.time.s_per_min > first_second.minute());
        return t;
    }

    fn destroy(t: *TestLibrary) void {
        os.fake_us = null;
        std.testing.allocator.destroy(t);
    }

    /// A minute's last second, and a second later, the next one's first.
    const last_second: Now = .{
        .mono_us = std.time.us_per_s,
        .boot_s = 0,
        .unix_s = 2 * std.time.s_per_min - 1,
    };
    const first_second: Now = .{
        .mono_us = 2 * std.time.us_per_s,
        .boot_s = 0,
        .unix_s = 2 * std.time.s_per_min,
    };
};

test "the status is due once a new minute begins, by the clocks as the decision read them" {
    const t = try TestLibrary.create();
    defer t.destroy();
    const b = &t.b;
    const last = TestLibrary.last_second;
    try std.testing.expectEqual(Chore.idle, b.due(last));
    try std.testing.expectEqual(@as(u64, std.time.us_per_s), b.until_due(last));
    const next = TestLibrary.first_second;
    try std.testing.expectEqual(Chore.status, b.due(next));
    b.status_minute = next.minute();
    try std.testing.expectEqual(Chore.idle, b.due(next));
    try std.testing.expectEqual(@as(u64, std.time.us_per_min), b.until_due(next));
}

test "a download heard to land has the catalog looked at, once" {
    const t = try TestLibrary.create();
    defer t.destroy();
    const b = &t.b;
    t.a.health.landed += 1;
    try std.testing.expectEqual(Chore.look, b.due(TestLibrary.last_second));
    b.landed_seen = t.a.health.landed;
    try std.testing.expectEqual(Chore.idle, b.due(TestLibrary.last_second));
}

test "the wall clock set back a minute has the status read again" {
    const t = try TestLibrary.create();
    defer t.destroy();
    const b = &t.b;
    b.status_minute = TestLibrary.first_second.minute();
    try std.testing.expectEqual(Chore.idle, b.due(TestLibrary.first_second));
    const set_back: Now = .{
        .mono_us = 3 * std.time.us_per_s,
        .boot_s = 0,
        .unix_s = TestLibrary.last_second.unix_s,
    };
    try std.testing.expectEqual(Chore.status, b.due(set_back));
}

test "a cover made beside between a decision and its wait leaves the wait the clocks'" {
    const t = try TestLibrary.create();
    defer t.destroy();
    const b = &t.b;
    const now = TestLibrary.last_second;
    try std.testing.expectEqual(Chore.idle, b.due(now));
    const job = struct {
        fn run(context: *anyopaque) void {
            _ = context;
        }
    };
    var nothing: u8 = 0;
    t.work.post(.{ .context = &nothing, .run = job.run });
    try std.testing.expectEqual(@as(u64, std.time.us_per_s), b.until_due(now));
    try std.testing.expectEqual(Chore.cover_made, b.due(now));
}

test "a status read across a minute's turn is read again in the minute it ended in" {
    const t = try TestLibrary.create();
    defer t.destroy();
    const b = &t.b;
    const start_s = os.unix_time();
    try std.testing.expectEqual(@as(u64, 0), start_s % std.time.s_per_min);
    const begun_in_its_last_second = start_s + std.time.s_per_min - 1;
    os.fake_us = std.time.us_per_min;
    try b.read_status(.{}, begun_in_its_last_second);
    const now: Now = .read();
    const minute_begun = begun_in_its_last_second / std.time.s_per_min;
    try std.testing.expect(now.minute() == minute_begun + 1);
    try std.testing.expectEqual(minute_begun, b.status_minute);
    try std.testing.expectEqual(Chore.status, b.due(now));
}

test "a place not saved is said however the book ended, and only then" {
    const closed = Browser.Closed;
    const progress: catalog.Progress = .{
        .percent = 10,
        .last = 1,
        .finished = false,
        .seconds_read = 60,
        .words_left = null,
        .wpm = null,
    };
    const read: closed = .{
        .outcome = .library,
        .was_read = false,
        .place_saved = true,
        .progress = progress,
        .leaving = .{},
    };
    try std.testing.expectEqualStrings("", read.notice());
    var lost = read;
    lost.place_saved = false;
    try std.testing.expect(lost.notice().len > 0);
    lost.outcome = .stopped;
    var kept = read;
    kept.outcome = .stopped;
    try std.testing.expect(!std.mem.eql(u8, lost.notice(), kept.notice()));
}

test "a getting that saved none says why the last wasn't, as saving one link would" {
    const refused: article_download.Outcome = .{ .not_fetched = .refused };
    const said = Browser.got_notice(0, 1, refused);
    try std.testing.expectEqualStrings(article_save.saved_of(refused).notice(), said);
    try std.testing.expectEqualStrings("Some articles couldn't be saved.", Browser.got_notice(
        1,
        2,
        refused,
    ));
    try std.testing.expectEqualStrings("New articles saved.", Browser.got_notice(2, 2, null));
}
