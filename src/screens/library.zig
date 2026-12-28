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
/// How long after the last check of the reading lists coming back to the library, from
/// a book or waking, checks them again: a glance into a book and out again fetches
/// nothing; a while away finds what was saved meanwhile.
const return_gap_us = 5 * std.time.us_per_min;

/// After leaving a book, how long and how often the status is read again, for Wi-Fi
/// coming back from airplane mode.
const status_watch_us = 40 * std.time.us_per_s;
const status_poll_us = 10 * std.time.us_per_s;
/// The library's tick while nothing else is going on: its clock and battery.
pub const idle_tick_us = 60 * std.time.us_per_s;

/// How long a line said at the foot of a page keeps its place, at least, from a notice of a
/// problem waiting for it: long enough to be read by a reader looking elsewhere on the page.
/// The notice then takes it at the next tick, a minute later at most (`idle_tick_us`).
const line_least_us = 10 * std.time.us_per_s;
/// Whether the library says when something is wrong with the device's syncs or downloads:
/// only where there's a page of them for a tap on it to open, as the quick panel offers it
/// (ui/menu.zig `held_needs`).
const says_problems = platform.offers.has.contains(.sync_services);

comptime {
    // A watch reads more than once before it runs out, and more often than when idle
    assert(download_poll_us < wifi_pause.download_watch_us);
    assert(status_poll_us < status_watch_us);
    assert(download_poll_us < idle_tick_us);
    assert(status_poll_us < idle_tick_us);
    assert(line_least_us < idle_tick_us);
    // The search sheet lists its matches above the keyboard
    assert(search_sheet.top < keyboard.top);
}

/// The library takes every touch, even along the bottom edge where the reader ignores
/// a resting thumb (the pager and keyboard are there), and taps act on lift so pressing
/// and holding a book can bring up its actions.
const touches = input_modes.Modes.held;

fn log_page(shown: []const catalog.Entry, page_index: u32) void {
    assert(shown.len <= library.page_books_max);
    assert(page_index < books.books_max);
    for (shown, 0..) |e, i| log.info("cell {d} {d} {s}", .{ page_index, i, e.title });
}

/// How the search sheet ended: cancelled, searching for what was typed, a book opened
/// from its list, or the article at the address typed saved.
const SearchEnd = union(enum) { cancel, search, open: u32, save, follow }; // A match by row

/// The search sheet, its matches listed as they're typed. Ends by cancelling (what was
/// searched before stays), searching for what's typed (nothing clears the search), or
/// opening a book from the list. What's typed is the sheet's own (`typed`) until it
/// ends: the library's look takes it only then, as its search (`Browser.searched`).
const LibrarySearch = struct {
    pub const Result = SearchEnd;
    pub const touches = typing.touches;
    /// Drawn under the status strip (`search_sheet.top`), which goes on being read.
    pub const leaves_strip = true;
    a: *app.App,
    lib: *Library,
    typed: search.Query, // From the library's search as the sheet opened
    typist: typing.Typist = .{},
    matches: []catalog.Entry = &.{}, // Those listed, read back by the library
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
            // Rows for the address, the last matches left out to make room for them
            const room = search_sheet.max_rows - search_sheet.address_rows;
            if (ls.address != null and ls.matches.len > room) {
                ls.matches = ls.matches[0..room];
                more = true;
            }
        }
        assert(ls.matches.len + ls.first_match_row() <= search_sheet.max_rows);
        const page = a.display.on_screen();
        const listed = rows[0..ls.matches.len];
        const site: ?[]const u8 = if (ls.address) |address| url.host(address) else null;
        // What's typed in the field, a space at its end too, so the key shows
        const keys_due = ls.typist.redraw_keys(part == .all);
        const keys: ?keyboard.State = if (keys_due) ls.typist.keys else null;
        const typed = ls.typed.slice();
        try search_sheet.render(a.ui, page, typed, ls.matches, listed, more, keys, site);
        // The keyboard only when its keys changed: otherwise the part above it
        const bottom: u32 = if (keys_due) a.display.screen.height else keyboard.top;
        try a.display.show_band(search_sheet.top, bottom - search_sheet.top);
    }

    pub fn on_tap(ls: *LibrarySearch, t: screen.Tap) !screen.Step(SearchEnd) {
        assert(ls.matches.len <= search_sheet.max_rows);
        // Cancel and the books listed act at once, a letter's accents showing or not
        if (t.y < keyboard.top) {
            const first = ls.first_match_row();
            const listed: u32 = first + @as(u32, @intCast(ls.matches.len));
            switch (search_sheet.hit(search_sheet.top, t.x, t.y, listed)) {
                .cancel => return .close,
                .row => |row| {
                    if (row < first) return .{ .done = if (row == 0) .save else .follow };
                    // A row tapped is one of those listed
                    const i = row - first;
                    assert(i < ls.matches.len);
                    if (!ls.matches[i].is_local()) return .{ .done = .search };
                    return .{ .done = .{ .open = i } };
                },
                .field, .none => {}, // To the keyboard: a tap here puts accents away
            }
        }
        const edit = ls.typist.tap(&ls.typed, t.x, t.y, typing.anything);
        if (edit.enter) return .{ .done = .search };
        return if (edit.any()) .{ .redraw = .changing } else .stay;
    }

    /// A key held shows its letter's accents; held anywhere else, it's a tap there.
    pub fn on_action(ls: *LibrarySearch, action: input_mod.Action) !screen.Step(SearchEnd) {
        assert(ls.matches.len <= search_sheet.max_rows);
        assert(ls.typed.len <= ls.typed.buf.len);
        // A finger followed after a hold, and the like, does nothing here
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

/// The list dropped under the filter's button over the library as drawn, of what to
/// show and how to sort (ui/library.zig `render_list`): done with the choice tapped, or
/// closed by a tap anywhere else (`Browser.filters_ended` puts back what it covered).
/// Drawn in its box alone on the page waveform, as the battery's bubble is: no flash.
const FilterList = struct {
    pub const Result = library.Choice;
    /// A tap picks or closes as it lands, as on the battery's bubble.
    pub const touches = input_modes.Modes.sheet;
    /// Drawn in its box under the filter's button, under the status strip.
    pub const leaves_strip = true;
    a: *app.App,
    hero: bool, // Under the button of the page with the hero's place
    shown: catalog.Filter, // Marked as in use
    order: catalog.Order, // And this
    /// The part shown under the list's tabs: what to show, as it opens.
    tab: library.Part = .show,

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
                return .{ .redraw = .changing }; // The other part, in the same box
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

/// The clocks as one decision reads them, each once: the monotonic one for how long till
/// what's due, the time since the device booted, sleep included, for how long ago a
/// download was heard of, and the wall clock for the minute the status strip shows and the
/// day a page says. The wall clock can step either way (the network setting it), so
/// nothing compares two readings of it: a decision reads it once and passes it on.
const Now = struct {
    mono_us: u64,
    boot_s: u64,
    unix_s: u64,

    fn read() Now {
        return .{ .mono_us = now_us(), .boot_s = os.boot_s(), .unix_s = os.unix_time() };
    }

    /// The minute (since 1970) it is: the status strip's clock shows minutes, so it's
    /// read again once a new one has begun.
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

/// The local day `unix_s` falls on, by the offset read with the status: all a library
/// page says of when (`library.Day`).
fn today(a: *const app.App, unix_s: u64) library.Day {
    const result: library.Day = .of(unix_s, a.quick.utc_offset_s);
    assert(result.start_unix <= unix_s);
    assert(result.utc_offset == a.quick.utc_offset_s);
    return result;
}

/// How many library pages are kept drawn: the one on screen and one either side, as a
/// book's are (layout/page_cache.zig), so a turn either way is a copy.
pub const pages_kept = page_cache.slots;

/// How many pages of books the library screen keeps read back beside its own: the page
/// shown's, which taps pick from, and one drawn ahead's, read as it's drawn.
pub const pages_read = 2;

/// The library's pages as drawn, each a whole screen of the library's own: the page on
/// screen (`shown`), and those either side, drawn ahead of a turn to them. Each says
/// which page it holds and what it was drawn from (`library.Drawn`), and is shown only
/// while that's what the page would be drawn from now: anything it shows that could
/// have changed since (a cover, a book read on, the day) has it drawn again. Their
/// status strips aren't theirs: it's drawn into the one shown as it's shown.
const Pages = struct {
    bufs: [pages_kept][]u8,
    held: [pages_kept]?Held = @splat(null), // Null: nothing in it to show
    /// The one on screen, or last made ready for it: what a sheet over the library is
    /// drawn over, never drawn into for another page.
    shown: u32 = 0,
    /// The page of books the library shows: on screen, or made ready next to be. The
    /// one place it's kept: whatever's drawn or read back for it says which page it is.
    page: u32 = 0,

    /// The status the strip on screen was drawn from: what a fresh reading is compared
    /// with, never the status as last read, which a screen over the library (the quick
    /// panel) reads and keeps without drawing the library's strip.
    strip: quick_model.Quick = .{},

    /// A page held, what it was drawn from, and what it shows at its foot: a line `said` for
    /// that drawing alone, which it says still when drawn again as anything else moved on,
    /// till a notice of a problem takes its place, for good.
    const Held = struct {
        page: u32,
        drawn: library.Drawn,
        foot: library.Foot,
        said: Said = .{},
    };

    fn invariants(p: *const Pages) void {
        assert(p.shown < pages_kept);
        // A page is held once at most, so a turn to it finds the one drawn last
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
        for (p.held) |h| if (h) |held| assert(held.page != page); // None holds it
        return null;
    }

    /// The buffer holding page `page` as it would be drawn now (`want`), if one does.
    /// One holding it drawn from anything else is let go of, never to be shown.
    fn take(p: *Pages, page: u32, want: *const library.Drawn) ?u32 {
        const i = p.holding(page) orelse return null;
        assert(p.held[i].?.page == page);
        if (p.held[i].?.drawn.same(want)) return i;
        p.held[i] = null;
        return null;
    }

    /// A buffer to draw page `page` into, holding nothing till it's drawn whole
    /// (`drew`): a free one, else one outside the pages around `center`, as a book's
    /// (page_cache.victim). Never the one shown, which a sheet may be drawn over.
    fn begin_draw(p: *Pages, page: u32, center: u32) u32 {
        assert(p.holding(page) == null); // Drawn only when not held already
        var pages: [pages_kept]?u32 = undefined;
        for (p.held, &pages) |h, *at| at.* = if (h) |held| held.page else null;
        pages[p.shown] = center; // Kept as the window's middle is
        const i = page_cache.victim(pages, center);
        assert(i != p.shown);
        p.held[i] = null;
        return i;
    }

    /// Buffer `i`, given by `begin_draw`, drawn whole with the page `view` sets, from `drawn`.
    fn drew(p: *Pages, i: u32, view: *const library.View, drawn: library.Drawn) void {
        const page = view.index;
        assert(i < pages_kept);
        assert(p.held[i] == null); // As `begin_draw` left it
        p.held[i] = .{ .page = page, .drawn = drawn, .foot = view.foot };
        p.invariants();
    }

    /// Buffer `i`, holding a page made ready, is the one shown, `said` on it if it says a
    /// line.
    fn show(p: *Pages, i: u32, said: Said) void {
        const held = &p.held[i].?; // Made ready
        assert(held.page == p.page);
        held.said = if (held.foot == .line) said else .{};
        p.shown = i;
    }
};

/// A line said at the foot of the page shown, and when; empty for none.
const Said = struct { line: []const u8 = "", at_us: u64 = 0 };

/// When each part of showing a library page ended, on noface's clock: the page copied
/// to the screen, then its refresh, the pages either side made ready while it ran
/// (`Browser.prepare_near`).
const Shown = struct { copied_us: u64, refresh: epd.Shown };

/// The pages either side of `page_index` of `page_count` made ready while it's shown,
/// the one turned toward (`toward`, 1 on or -1 back) first: the way a reader paging
/// goes on. Only pages there are: none before the first, nor past the last.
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

/// The most steps making the pages either side of one shown ready takes (`prepare_near`):
/// for each, a step a cover (the first page's hero's too) and one to draw it, and the
/// one that finds nothing left; before them, a step for each cover of the page shown
/// and of both those whose picture is still to be saved (`books.Library.make_cover`).
/// Covers given back meanwhile can ask more: those pages are then drawn as they're
/// turned to, so the work for one page shown is bounded however the pool fares.
const near_steps_max = 2 * page_cache.either_side * (page_covers_max + 1) + 1 + saving_steps_max;
/// A step for each cover of the pages kept drawn: as many as the library puts off when
/// they can't be made for now, so none is asked twice within them.
const saving_steps_max = books.covers_asked_max;
const page_covers_max = books.page_covers_max;

comptime {
    assert(books.covers_asked_max == pages_kept * page_covers_max);
}

/// How a page turned to was made ready: copied from one drawn ahead, or drawn then.
const Made = enum { copy, draw };

/// How the log starts the line of a library page drawn whole (`Browser.draw_into`): what
/// the scenarios count drawings by.
pub const draw_log = "library page drawn ";

/// How the log starts a turn's line (`log_turn`): what the scenarios count turns by.
pub const turn_log = "library turn to ";

/// What a turn's line says, after its page's number, of how the page was made ready
/// (`Made`): what the scenarios count copies and drawings by.
pub const turn_made_log = struct {
    pub const copy = made_marker(.copy);
    pub const draw = made_marker(.draw);

    fn made_marker(comptime made: Made) []const u8 {
        return " (" ++ @tagName(made) ++ "): ";
    }
};

/// How the log starts a notice the library said (`Browser.ready_shown`, `say_at_once`):
/// drawn on a library page, or at once over whatever was on screen. What the scenarios
/// count notices by.
pub const notice_log = struct {
    pub const drawn = "library notice: ";
    pub const at_once = "library notice at once: ";
};

/// What the log says of a page copied from one drawn ahead, on a test run that checks
/// it against a fresh drawing (`Browser.check_copy`): the same, not, or not checked.
/// The scenarios count each, and need every copy checked and the same.
pub const copy_log = struct {
    pub const same = "library copy is a fresh drawing";
    pub const unlike = "library copy isn't a fresh drawing";
    pub const unchecked = "library copy not checked";
};

/// Logs a turn to library page `page_index` (counted from 0) from the touch that asked
/// for it, as a book's turn is logged (reader/session.zig `log_turn`), with its parts:
/// the page made ready (`made`: copied from one drawn ahead, or drawn) from
/// `started_us` to `ready_us`, copied to the screen, its refresh sent, the pages either
/// side made ready meanwhile, and the refresh waited for, which that work holds up by
/// at most its one step running as the refresh ends.
fn log_turn(
    page_index: u32,
    touched: input_mod.Touch,
    made: Made,
    started_us: u64,
    ready_us: u64,
    shown: Shown,
) void {
    assert(page_index < books.books_max); // Shown as counted from 1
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

/// What a drawing of the library page shown says, and was asked for by: a line at its
/// foot for this drawing alone (`notice`), and the touch whose turn it shows, logged
/// with how long it took (`log_turn`).
const Drawing = struct { notice: []const u8 = "", touch: ?input_mod.Touch = null };

/// What a drawing of everything says, and what's left of a book just closed, done once
/// the library is shown (`reader.Leaving`): the library never waits for it.
const Whole = struct { notice: []const u8 = "", leaving: reader.Leaving = .{} };

/// What the library does after an action: nothing, draw the page again (a new filter,
/// a page turn, a notice), draw everything again with a flash (back from a book, a
/// reloaded library), leave noface, or open a screen over it.
const Next = union(enum) {
    nothing,
    moved_on, // Only what then looks different of the page shown, without a flash
    page: Drawing,
    everything: Whole,
    leave,
    open: screen.Frame,
};

/// What the library's ticks have to do, the first due first (`Browser.due`): the list
/// read again after waking, the status read again (once drawn whole, a charger come or
/// gone, a new minute, or settling after a book), a cover made beside taken back, the
/// page shown drawn again once what
/// it's drawn from moved on (a cover saved, a day begun), a step of the pages either
/// side made ready, what the device says of its syncs and downloads looked at again while
/// something is wrong with them, the catalog or a download looked at again, or nothing.
const Chore = enum { woken_list, status, cover_made, redraw, near_step, health, look, idle };

pub fn run_library(a: *app.App) !void {
    const budget = &a.regions.library_budget;
    // The library's pages as drawn, its own, in one block: memory once first drawn
    const pixels: u32 = @intCast(a.display.screen.pixels.len);
    const block = try budget.untouched(u8, pages_kept * pixels);
    defer budget.allocator().free(block);
    var bufs: [pages_kept][]u8 = undefined;
    for (&bufs, 0..) |*buf, i| buf.* = block[i * pixels ..][0..pixels];
    // The books of the page shown, and of a page drawn ahead, each read apart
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
        .lists_waiting = reading_lists.waiting_count(a.state_dir, &.every), // All shown first
    };
    defer b.lib.deinit();
    defer online.ask_held(a);
    // A check's or a getting's fetch stopped as the library ends, never left running:
    // a cover made beside let go of first, as a pause may read the library again
    defer {
        b.lib.settle_cover();
        b.pause_reading();
    }
    assert(b.pages.shown_buf().len == a.display.screen.pixels.len);
    // Started while the device is locked: the "going to lock" event has passed, so
    // show the lock screen now, as if it had just arrived. Otherwise the library
    // would sit under a locked device with touch switched off.
    // No answer, or a state the device passes through: taken as awake, the library
    // shown, as the device's own screens are
    if (platform.power.state()) |state| switch (state) {
        .asleep => a.input.hold_back(.lock),
        .awake => {},
    };
    // Once up front, so the first screen never shows blanks
    a.quick = platform.status.read(a.quick);
    const ending = try screen.run_root(a, &b);
    // Only leaving ends it: a lock or a stop goes to it, never past it
    assert(ending == .done);
}

/// The library on screen: its books as the library arranges them (`Library.look`), the
/// page of them shown (`Pages.page`), and what it's keeping an eye on (a download, the
/// status after a book). The screen at the root of the stack (screen.zig): each handler
/// says what to draw next.
const Browser = struct {
    a: *app.App,
    lib: Library,
    pages: Pages, // The page on screen as drawn, and those either side drawn ahead
    /// The books of the page shown, as read for its drawing: those taps pick from.
    shown_books: *books.PageBooks,
    near_books: *books.PageBooks, // The books of a page drawn ahead, as it's drawn
    /// The way the last turn went, 1 on or -1 back: the page that way is made ready
    /// first, as the reader is likely to go on.
    toward: i32 = 1,
    /// Making the pages either side of the one shown ready (`prepare_near`): while its
    /// refresh runs, then one step a tick, at once, until they're ready or the steps
    /// run out; or a look at the catalog asking them looked at again.
    ahead: epd.Ahead = .{},
    /// Set for a download started here, or a sync asked for in the panel: the library is
    /// looked at again every few seconds until then, and once more as it runs out.
    /// Catalog flags can stay stuck, so they never drive this.
    watch_until: ?u64 = null,
    /// When the catalog (or a download watched) is next looked at again.
    next_look_us: u64,
    /// When the device's syncs and downloads are next looked at while something is wrong
    /// with them (`health_look_us`).
    next_health_us: u64 = 0,
    /// The downloads heard to land (`Health.landed`) as the catalog was last looked at.
    landed_seen: u32 = 0,
    /// The reading lists followed checked for new links, a step a look while it runs
    /// (reading_lists.zig), and when it last finished; whether the reader asked for it,
    /// so it says what it found even when that's nothing.
    reading: reading_lists.Check,
    reading_checked_us: ?u64 = null,
    reading_asked: bool = false,
    /// The items waiting got, as the reader asked, a step a look while it runs; never
    /// beside a check, as both read in the book's region.
    getting: reading_lists.Get,
    /// Get tapped while a check ran: started as it ends.
    get_asked: bool = false,
    /// How many items wait to be got, as last counted: what the Articles' heading says.
    lists_waiting: u32 = 0,
    /// A getting paused had saved something: the library read again once it's in front.
    reload_due: bool = false,
    /// After a book, Wi-Fi takes a while to come back: the status is read again every
    /// few seconds until then.
    status_until: u64 = 0,
    /// When the status was last read, and the minute (since 1970) it was read in: the
    /// strip along the top is read again once a new one has begun.
    status_read_us: u64 = 0,
    status_minute: u64 = 0,
    /// The screen open over the library, if one is, with how it ended once it has.
    over: Over = .none,
    /// Woken and drawn as it was before sleeping: the book list is written out afresh
    /// on the first tick, a moment after it's shown (`on_woken_read`).
    list_stale: bool = false,
    /// Drawn whole with the status as last read, or a charger came or went: it's read
    /// again on the first tick, a moment after, so the drawing never waits for it.
    status_stale: bool = false,
    /// The status being read, begun on a tick and looked at on the ticks after, so the
    /// device's answers are never waited for: null when none is.
    status_reading: ?platform.status.Reading = null,
    /// The wall clock's second as that reading began, when the device's clock was read:
    /// the minute the strip's clock shows once it's taken in (`read_status`).
    status_begun_s: u64 = 0,
    /// Wrong PINs typed for the hidden books lately, kept from one asking to the next.
    /// The device's count of locks as the hidden books were last unlocked: a lock since
    /// puts them behind their PIN again (`relock_if_locked`).
    unlocked_at_lock: u32 = 0,

    /// What the library showed as the search sheet opened: its look and its page, put
    /// back if the search is cancelled.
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
            // Never opened: never read, its place never saved over
            if (result.outcome == .failed) assert(result.place_saved);
            return result;
        }
    };

    pub const Result = void;
    /// The home screen: under every other, it takes the lock and leaving.
    pub const takes = screen.Takes{ .lock = true, .leave = true };

    /// The library as last drawn, for a sheet over it: its own, kept still while the
    /// sheet is open, its status strip as last shown.
    fn under(b: *const Browser) display.Backdrop {
        assert(b.pages.shown_buf().len == b.a.display.screen.pixels.len);
        assert(b.pages.held[b.pages.shown] != null); // Drawn whole
        return .{ .pixels = b.pages.shown_buf() };
    }

    /// The page of books shown is one there is, of those let through.
    fn invariants(b: *const Browser) void {
        assert(b.pages.page < library.page_count(b.lib.count()));
        b.pages.invariants();
    }

    /// Everything drawn again with a flash (first, and back from a screen over it that
    /// asks), or the page alone: what the stack asks, with nothing to say. What the
    /// library asks itself is drawn as it's asked (`step`), saying what it says.
    pub fn draw(b: *Browser, part: screen.Part) !void {
        b.invariants();
        const now: Now = .read();
        switch (part) {
            .all => try b.show_everything("", now),
            .changing => try b.show_page(.{}, now),
        }
        b.invariants();
    }

    /// What the ticks have to do first at `now`, the one place that's decided: for
    /// `setting`, which ticks at once while any is due, and for `on_tick`, which does it.
    /// Not the same each time for the same `now`: a cover made beside may be done
    /// between two calls.
    fn due(b: *const Browser, now: Now) Chore {
        assert(b.pages.page < library.page_count(b.lib.count())); // A page there is
        if (b.list_stale) return .woken_list;
        if (b.status_stale) return .status;
        // A cover made beside, its record still to be written: the work around the page
        // shown, which waited for it, goes on (`prepare_near`)
        if (b.lib.cover_done()) return .cover_made;
        // A download heard to land since the catalog was looked at: it lists the book now,
        // looked at before the page is drawn again without its badge
        if (b.a.health.landed != b.landed_seen) return .look;
        // Every cover of the page shown saved since it was drawn, or anything else it's
        // drawn from moved on: the page alone drawn again, without a flash, once no finger
        // is on the glass
        if (b.shown_stale(now) and !b.a.input.panel.finger_down()) return .redraw;
        if (b.ahead.pending()) return .near_step;
        return b.due_by_clocks(now);
    }

    /// What the clocks alone make due at `now`, once nothing else is (`due`): the
    /// status read, or the next look at the catalog. It reads nothing the second core
    /// writes, so the same `now` always decides the same.
    fn due_by_clocks(b: *const Browser, now: Now) Chore {
        if (b.status_due_by_clocks(now)) return .status;
        if (b.health_look_us()) |at| if (now.mono_us >= at) return .health;
        if (now.mono_us < b.next_look_us) return .idle;
        return .look;
    }

    /// When what the device says of its syncs and downloads is next looked at from here;
    /// null for not. While something is wrong with them, so that it's said only as it still
    /// is, and no longer once it isn't: the screen loop looks only in the time after a sync
    /// or a download is asked for, and while it does, it's left to it.
    fn health_look_us(b: *const Browser) ?u64 {
        const a = b.a;
        if (a.health.problem == .none) return null;
        if (a.health_watch.next_look_us() != null) return null;
        return b.next_health_us;
    }

    /// That look (`online.look_unasked`), and when the next is: a minute later, or sooner
    /// with more to read. What it changes on the page is drawn as any other change is.
    fn look_at_health(b: *Browser, now: u64) void {
        assert(now >= b.health_look_us().?); // Due
        const every_us: u64 = switch (online.look_unasked(b.a)) {
            .caught_up, .unread => idle_tick_us,
            .behind => platform.sync_health.behind_us,
        };
        b.next_health_us = now + every_us;
        assert(b.next_health_us > now);
    }

    /// Whether the clocks make the status due to be read again at `now`: a new minute,
    /// or its next read while it settles after a book.
    fn status_due_by_clocks(b: *const Browser, now: Now) bool {
        assert(b.status_read_us <= now.mono_us);
        if (now.minute() != b.status_minute) return true;
        const mono = now.mono_us;
        return mono < b.status_until and mono >= b.status_read_us + status_poll_us;
    }

    /// How long from `now` till the clocks next make a chore due, with none due by them
    /// now (`due_by_clocks`): the status's next read (`until_status_us`), or the next
    /// look at the catalog.
    fn until_due(b: *const Browser, now: Now) u64 {
        assert(b.due_by_clocks(now) == .idle); // The same `now`: the same decision
        var result = @min(b.until_status_us(now), b.next_look_us - now.mono_us);
        if (b.health_look_us()) |at| result = @min(result, at - now.mono_us);
        assert(result > 0);
        assert(result <= idle_tick_us);
        return result;
    }

    /// How long from `now` till the clocks next make the status due, with it not due by
    /// them now (`status_due_by_clocks`): a new minute, or its next read while it settles.
    fn until_status_us(b: *const Browser, now: Now) u64 {
        assert(!b.status_due_by_clocks(now)); // The same `now`: the same decision
        const mono = now.mono_us;
        var result = now.until_minute_us();
        if (mono < b.status_until) result = @min(result, b.status_read_us + status_poll_us - mono);
        assert(result > 0);
        assert(result <= idle_tick_us);
        return result;
    }

    /// Whether the status strip is due to be read again at `now`, for a screen over the
    /// library that leaves it showing: drawn whole with the status as last read, or the
    /// clocks making it due. The rest of what the ticks do waits for the library to be
    /// in front (`due`).
    fn strip_due(b: *const Browser, now: Now) bool {
        assert(b.status_read_us <= now.mono_us);
        if (b.status_stale) return true;
        return b.status_due_by_clocks(now);
    }

    /// How soon the status strip wants a tick while a screen over the library leaves it
    /// showing (screen.zig `leaves_strip`): at once while it's due (`strip_due`), else
    /// when it next will be.
    pub fn strip_setting(b: *const Browser) u64 {
        assert(b.over != .none); // A screen over it, in front
        const now: Now = .read();
        const result = if (b.strip_due(now)) screen.after_shown_us else b.until_status_us(now);
        assert(result > 0);
        assert(result <= idle_tick_us);
        return result;
    }

    /// The charger come or gone while a screen over the library leaves its status strip
    /// showing: the strip, which shows it, read again at once, as in front.
    pub fn on_strip_charger(b: *Browser) void {
        assert(b.over != .none); // A screen over it, in front
        b.charger_changed();
    }

    /// The charger come or gone: the status, which shows it, read on the next tick, at
    /// once (`strip_due`).
    fn charger_changed(b: *Browser) void {
        b.status_stale = true;
    }

    /// A tick while a screen over the library leaves its status strip showing: a step
    /// of reading the status (`step_status`), the strip drawn again if it moved on, when
    /// it's due; nothing when it isn't.
    pub fn on_strip_tick(b: *Browser) !void {
        b.invariants();
        assert(b.over != .none); // A screen over it, in front
        if (!b.strip_due(.read())) return;
        try b.step_status();
    }

    /// Whether the page shown, as drawn, isn't what it would be drawn from now, once its
    /// covers are all made (`books.Library.make_cover`): it's drawn again then. Its
    /// books are those read for it, which a cover made reads again.
    fn shown_stale(b: *const Browser, now: Now) bool {
        const held = b.pages.held[b.pages.shown] orelse return false; // Never drawn whole
        if (held.page != b.pages.page) return false; // A turn's page, not shown yet
        if (b.shown_books.page != b.pages.page) return false; // Read as it's drawn
        assert(held.page < library.page_count(b.lib.count()));
        assert(b.shown_books.filled <= library.page_books_max);
        const page_view = b.view_of(b.pages.page, held.said, now);
        const want = library.drawn_as(b.shown_as_read(page_view, now), page_view);
        if (held.drawn.same(&want)) return false;
        return !b.lib.covers_unmade(page_view);
    }

    /// The library's `touches`, set each time round as a book changes them. It ticks at
    /// once while a chore is due (`due`), else when the next one will be.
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

    /// The chore due now (`due`), done. Drawn whole on a tick, no touch asking: by the
    /// stack; the page alone: here, said `shown`. Either way the stack counts the screen
    /// shown from then (screen.zig `redrawn_unasked`).
    pub fn on_tick(b: *Browser) !screen.Step(void) {
        b.invariants();
        assert(b.over == .none); // In front, ticking
        const now: Now = .read();
        const chore = b.due(now);
        // The chore named in the log when it keeps a touch waiting (`screen.chore_took_long`)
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
                // Begun again, its first step writing the cover's record (`make_cover`)
                b.ahead.begin(b.near_work());
                _ = b.ahead.step(b.near_work());
                break :made .nothing;
            },
            .redraw => {
                // No touch asking (a cover saved, books moved by a download come): taps
                // touched meanwhile were meant for the page as it was
                try b.show_moved_on(now);
                return .shown;
            },
            .near_step => near: {
                // One step a tick, so a touch coming meanwhile waits for one at most
                _ = b.ahead.step(b.near_work());
                break :near .nothing;
            },
            .health => health: {
                b.look_at_health(now.mono_us);
                break :health .nothing;
            },
            .look => look: {
                b.next_look_us = @min(b.next_look_us, now.mono_us); // Sooner, for one landed
                break :look b.look_again(now.mono_us);
            },
            .idle => .nothing,
        };
        if (next == .everything) {
            assert(next.everything.notice.len == 0); // A tick says nothing
            return .{ .redraw = .all };
        }
        const result = try b.step(next, now);
        if (next != .page) return result;
        // The page drawn again, no touch asking: taps as for `.redraw` above
        assert(result == .stay);
        return .shown;
    }

    pub fn on_action(b: *Browser, action: input_mod.Action) !screen.Step(void) {
        b.invariants();
        assert(b.over == .none); // In front, taking actions
        const now: Now = .read();
        const next: Next = switch (action) {
            .tap, .tick => unreachable, // `on_tap` and `on_tick` take those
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

    /// Does what `Next` asks, and says what's left of it to the screen: a drawing is
    /// done here, with what it says, so nothing waits for it in the library's fields.
    /// Drawn as it is at `now`, the clocks as the decision that asked for it read them,
    /// so a page it found stale is drawn from what it found (`shown_stale`).
    fn step(b: *Browser, next: Next, now: Now) !screen.Step(void) {
        const result: screen.Step(void) = switch (next) {
            .nothing => .stay,
            .moved_on => blk: {
                // Taps touched before it's shown were meant for what it took away
                try b.show_moved_on(now);
                break :blk .shown;
            },
            .page => |drawing| blk: {
                try b.show_page(drawing, now);
                break :blk .stay;
            },
            .everything => |whole| blk: {
                try b.show_everything(whole.notice, now);
                // Shown: what's left of a book just closed, which the drawing didn't
                // wait for
                whole.leaving.finish(b.a);
                break :blk .stay;
            },
            .leave => .{ .done = {} },
            .open => |f| .{ .push = f },
        };
        // Only leaving ends the library, and only a screen opened goes over it
        assert((result == .done) == (next == .leave));
        assert((result == .push) == (next == .open));
        return result;
    }

    /// Back in front, the screen over it ended: whatever way, what it covered comes back.
    /// What's needed of it is taken before it's let go of, as the handler may open
    /// another in its place.
    pub fn on_resume(b: *Browser) !screen.Step(void) {
        b.relock_if_locked();
        // Only a screen the library opened ends back to it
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
                // Its list or catalog kept before the page is let go of: the look, and
                // the catalog's browsing, hold their own copies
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

    /// Browsing a catalog ended: the library read again when a book was saved, which
    /// its walk of the documents finds in the Catalogs folder. Gone back from, Sources,
    /// which it was opened from, again, each book saved having been said as it was;
    /// interrupted, the library, saying where books saved went.
    fn catalog_ended(b: *Browser, c: *screen.Child(opds_browse.Browsing)) Next {
        const ending = c.ended();
        const saved: u32 = switch (ending) {
            .done => |saved| saved,
            .closed, .interrupted => opds_browse.interrupted(&c.screen),
        };
        b.over = .none;
        assert(b.a.regions.book.empty()); // The browsing gave back what it read pages in
        b.reload_due = b.reload_due or saved > 0;
        b.reload_if_due();
        switch (ending) {
            .done => return b.open_sources(),
            .closed, .interrupted => {},
        }
        if (saved == 0) return .{ .page = .{} };
        return .{ .page = .{ .notice = "Books saved in Catalogs." } };
    }

    /// Following a reading list ended: followed, it's checked at the next look, its
    /// newest links saved; and what came of it said.
    fn following_ended(b: *Browser, c: *screen.Child(list_follow.Following), now: u64) Next {
        const followed: list_follow.Followed = switch (c.ended()) {
            .done => |followed| followed,
            .closed, .interrupted => list_follow.interrupted(&c.screen),
        };
        b.over = .none;
        assert(b.a.regions.book.empty()); // The card gave back what it read the list in
        b.reload_if_due();
        if (followed == .followed) {
            b.reading_checked_us = null;
            b.next_look_us = now;
        }
        return .{ .page = .{ .notice = followed.notice() } };
    }

    /// Saving an article ended: saved, the library read again, which its walk of the
    /// documents finds it in; and what came of it said.
    fn saving_ended(b: *Browser, c: *screen.Child(article_save.Saving)) Next {
        const saved: article_save.Saved = switch (c.ended()) {
            .done => |saved| saved,
            .closed, .interrupted => article_save.interrupted(&c.screen),
        };
        b.over = .none;
        assert(b.a.regions.book.empty()); // The saving gave back what it made the book in
        b.reload_due = b.reload_due or saved == .saved or saved == .book;
        b.reload_if_due();
        return .{ .page = .{ .notice = saved.notice() } };
    }

    /// The list of what to show and how to sort, dropped under the button of the page
    /// with the hero's place or one without (`hero`), ended: a choice picked, or none,
    /// which puts back what it covered, its box alone.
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

    /// The PIN's sheet ended: the hidden books shown once it's right, else the page as
    /// it was.
    fn pin_ended(b: *Browser, ending: screen.Ending(void), now: Now) !screen.Step(void) {
        assert(b.over == .none);
        assert(b.lib.look().filter != .hidden); // Asked for only while they don't show
        if (ending == .done) b.unlock();
        return b.step(.{ .page = .{} }, now);
    }

    /// Filter `picked` from the list: its books shown, from their first page. The hidden
    /// books ask their PIN first, unless they show already.
    fn filtered(b: *Browser, picked: catalog.Filter) Next {
        assert(b.over == .none);
        var look = b.lib.look().*;
        if (picked == .hidden and look.filter != .hidden) {
            b.over = .{ .pin = .{ .screen = pin_screen.make(b.a) } };
            return .{ .open = b.over.pin.frame() };
        }
        // Any other filter puts the hidden books behind their PIN again, and shows every
        // article, of whichever list
        look.filter = picked;
        look.lists = .every;
        b.arrange(look);
        return .{ .page = .{} };
    }

    /// Order `order` picked from the list: the books put in it, from their first page,
    /// and the order named once, as the page shows it nowhere.
    fn sorted(b: *Browser, order: catalog.Order) Next {
        assert(b.over == .none);
        var look = b.lib.look().*;
        look.order = order;
        b.arrange(look);
        assert(b.lib.look().order == order);
        return .{ .page = .{ .notice = sorted_notice(order) } };
    }

    /// The hidden books shown, their PIN just entered, from their first page: the one
    /// place the library brings them into sight (books.zig `unlock_hidden`).
    fn unlock(b: *Browser) void {
        var look = b.lib.look().*;
        assert(look.filter != .hidden); // Asked for only while they don't show
        look.filter = .hidden;
        look.lists = .every;
        look.words = .{}; // A search looks through the books listed alone
        b.lib.unlock_hidden(look);
        b.unlocked_at_lock = b.a.lock_kept.locks;
        b.looked_anew();
    }

    /// Back from a screen over the library: the hidden books behind their PIN again if
    /// the device locked since they were unlocked, under the library or under a book
    /// opened from them (every lock opens the lock screen, which counts it).
    fn relock_if_locked(b: *Browser) void {
        if (b.a.lock_kept.locks != b.unlocked_at_lock) b.relock();
        b.invariants();
    }

    /// The hidden books put behind their PIN again, should they show: All shown, from
    /// its first page. As the device locks (`relock_if_locked`), and as a search opens,
    /// which looks through the books listed alone; any other filter picked does it as
    /// it's picked.
    fn relock(b: *Browser) void {
        var look = b.lib.look().*;
        if (look.filter != .hidden) return; // Behind their PIN already
        look.filter = .all;
        b.arrange(look);
        assert(b.lib.look().filter != .hidden);
    }

    /// The password sheet ended, read before the slot it's in is let go of, and its
    /// copies wiped there: the password is kept only here, while the book opens with it.
    fn password_resumed(b: *Browser, now: Now) !screen.Step(void) {
        assert(b.over == .password);
        const asked = &b.over.password;
        const chosen = asked.chosen;
        assert(chosen.entry.is_local()); // A book here, locked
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
                assert(typed.len > 0); // Enter with nothing typed does nothing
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

    /// The panel ended as `ending` says, Sync tapped on it if `asked_sync`; then the
    /// library back, the device's own screens, the reading lists followed, or the device's
    /// syncs and downloads.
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
        assert(b.pages.held[b.pages.shown] != null); // Over the library, drawn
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

    /// A sync was asked for, or a restart it follows, on a screen over the library: it may
    /// bring books, watched for as a download is, and the reading lists are checked with
    /// it.
    fn sync_asked(b: *Browser) void {
        assert(b.over == .none);
        b.watch(now_us());
        b.ask_check(now_us());
    }

    /// The reading lists followed shown, from the panel: a check or a getting under way
    /// stopped first, as the page may stop following a list whose items they read.
    fn open_sources(b: *Browser) Next {
        assert(b.over == .none);
        b.pause_reading();
        b.over = .{ .sources = .{ .screen = sources_screen.make(b.a) } };
        return .{ .open = b.over.sources.frame() };
    }

    /// The list the Sources page `s` ended with, tapped, as the library's look keeps it:
    /// named as the page names it, its articles in the folder `data_dir` keeps for it by
    /// its key; null for none.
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
        assert(row < s.lists_filled); // A row tapped has a list on it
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
        assert(row < s.catalogs_filled); // A row tapped has a catalog on it
        return s.catalogs[row];
    }

    /// The catalog `chosen` browsed, from its first page: the book's region free for it,
    /// no cover made beside, the reading lists stopped as Sources opened.
    fn open_catalog(b: *Browser, chosen: *const opds_catalogs.Catalog) Next {
        assert(b.over == .none);
        assert(!b.reading.running()); // Paused as Sources opened (`open_sources`)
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

    /// The Sources page ended as `ending` says, `chosen` the list tapped, if one was, and
    /// `catalog_chosen` the catalog: that list's articles shown alone; that catalog
    /// browsed; the lists checked, as the button asked; the search sheet opened, to type
    /// a site's name in; or the library as it was. The page covered the screen whole, so
    /// each draws the library whole again.
    fn sources_ended(
        b: *Browser,
        ending: screen.Ending(sources_screen.Chosen),
        chosen: ?catalog.OneList,
        catalog_chosen: ?opds_catalogs.Catalog,
    ) !Next {
        assert(b.over == .none);
        // A list may have been followed no more: counted again here, or as a list
        // chosen is arranged to show alone
        if (chosen == null) b.count_waiting();
        const done = switch (ending) {
            .done => |done| done,
            .closed, .interrupted => return .{ .page = .{} },
        };
        switch (done) {
            .list => {
                var look = b.lib.look().*;
                look.filter = .articles;
                look.words = .{};
                look.lists = .{ .one = chosen.? }; // Kept as the page ended
                b.arrange(look);
                return .{ .page = .{} };
            },
            .catalog => return b.open_catalog(&catalog_chosen.?), // Kept as the page ended
            .check => {
                b.ask_check(now_us());
                return .{ .page = .{} };
            },
            .add => {
                // The library under the sheet, the page having covered it
                b.a.display.put_back(b.under());
                try b.a.display.show_band(0, search_sheet.top);
                return b.open_search();
            },
        }
    }

    /// A download started, or a sync asked for at `now`: the library is looked at again
    /// every few seconds for a while, and Wi-Fi stays on for it, even while reading.
    fn watch(b: *Browser, now: u64) void {
        const until = now + wifi_pause.download_watch_us;
        b.watch_until = until;
        b.next_look_us = @min(b.next_look_us, now + download_poll_us);
        online.watch_downloads(b.a, now);
        assert(b.watch_until.? > now);
    }

    // Drawing

    /// The books arranged as `look`, from their first page.
    fn arrange(b: *Browser, look: books.Look) void {
        b.lib.arrange(look);
        b.looked_anew();
        b.count_waiting(); // Of the list shown alone, or every list: as the look says
    }

    /// The reading lists' items waiting counted again, for the Articles' button, of the
    /// lists it gets: the look's.
    fn count_waiting(b: *Browser) void {
        b.lists_waiting = reading_lists.waiting_count(b.a.state_dir, &b.lib.look().lists);
        assert(b.lists_waiting <= std.math.maxInt(u32));
    }

    /// The books just arranged anew: shown from their first page, and those read for the
    /// page shown, read through the look before, read again as it's next drawn, never
    /// taken for what it would be drawn from now (`shown_stale`).
    fn looked_anew(b: *Browser) void {
        b.pages.page = 0;
        b.shown_books.page = null;
        b.invariants();
    }

    /// The page kept one there is, as the books let through may be fewer now.
    fn keep_page(b: *Browser) void {
        const last = library.page_count(b.lib.count()) - 1;
        b.pages.page = @min(b.pages.page, last);
        b.invariants();
    }

    /// The hero's time left, unless the reader turned time left off (Aa, More).
    fn hero_time_left(hero: ?*catalog.Entry, user: *const user_data.UserData) catalog.TimeLeft {
        if (!user.settings.time_left) return .none;
        const h = hero orelse return .none;
        return h.time_left();
    }

    /// `read`, books as the library read them, with what's drawn of them that it doesn't
    /// keep: the hero's time left, as the reader's settings have it, and how the download
    /// of each book not here is getting on at `now`.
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

    /// What a page shows at its foot at `now`, `said` the line it was last given to say: the
    /// one rule for which goes there. A line, which answers what the reader just did, goes
    /// before a notice of a problem, which waits, but only for `line_least_us`: said, it's
    /// read, and what's wrong isn't kept from the reader by it.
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
            // Under way while one is left: past the last, it's ending
            .getting = if (b.getting.running() and b.getting.done < b.getting.total)
                .{ .done = b.getting.done, .total = b.getting.total }
            else
                null,
            .checking = b.reading_asked and b.reading.running(),
        };
        assert(result.index == page_index);
        return result;
    }

    /// Draws `books_drawn` and `view` whole into buffer `i`, given by `begin_draw`, which
    /// then holds that page as drawn from them.
    fn draw_into(b: *Browser, i: u32, books_drawn: library.Books, view: library.View) !void {
        const a = b.a;
        assert(b.pages.held[i] == null); // Given by `begin_draw`: nothing to show till drawn
        const page = a.display.page(b.pages.bufs[i]);
        try library.render(&a.regions.covers, a.ui, page, books_drawn, view);
        // What it read, read after it drew: the covers it decoded as it went are kept
        const drawn = library.drawn_as(books_drawn, view);
        b.pages.drew(i, &view, drawn);
        assert(b.pages.holding(view.index).? == i);
        // Said in the log, for a test to count the pages drawn (`draw_log`)
        log.info(draw_log ++ "{d}", .{view.index + 1});
    }

    /// The page of books shown made ready in the buffer shown, given `said` to say, its
    /// books read again: one drawn ahead as it would be drawn now, if one is, else drawn
    /// now.
    fn ready_shown(b: *Browser, said: Said, now: Now) !Made {
        const a = b.a;
        b.keep_page();
        const page_index = b.pages.page;
        assert(page_index < library.page_count(b.lib.count()));
        const view = b.view_of(page_index, said, now);
        const read = b.lib.read_page(view, b.shown_books);
        // Seen here, a book's download is over, should it be in the cloud again later
        for (read.shown) |*e| if (e.is_local()) a.downloads.over(&a.health, e);
        const books_shown = b.as_drawn(read, now);
        // Said in the log, for a test to find what a page says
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

    /// On a test run, a page copied from one drawn ahead is drawn again, fresh, in the
    /// overlay, and the log says whether the two are the same: the scenarios read it.
    /// Below the status strip, which is drawn as a page is shown, not as it's drawn.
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

    /// Making the pages either side of the one shown ready, as work ahead of the reader
    /// (`epd.Ahead`).
    fn near_work(b: *Browser) epd.Ahead.Work {
        return .{ .context = b, .step = prepare_near_step, .steps_max = near_steps_max };
    }

    fn prepare_near_step(context: *anyopaque) epd.Ahead.Did {
        const b: *Browser = @ptrCast(@alignCast(context));
        return if (b.prepare_near()) .piece else .none_left;
    }

    /// One step of making the pages either side of the one shown ready, the way
    /// `toward` first, so a turn to either is a copy: a cover of one decoded, or, its
    /// covers ready, the page drawn, unless it's held as it would be drawn now. False
    /// once both are ready, or one couldn't be drawn.
    fn prepare_near(b: *Browser) bool {
        const a = b.a;
        const covers = &a.regions.covers;
        assert(b.pages.page < library.page_count(b.lib.count()));
        assert(b.toward == 1 or b.toward == -1);
        // A step decides alone: the clocks read once for every page it looks at
        const now: Now = .read();
        // The page shown's covers first: it's drawn again once they're saved (`due`)
        const shown_view = b.view_of(b.pages.page, .{}, now);
        if (b.lib.make_cover(shown_view, b.shown_books)) return true;
        // A cover being made beside: the rest waits for it, each page's covers made
        // before it's drawn, and goes on as it's done (`Chore.cover_made`)
        if (b.lib.making_cover()) return false;
        const pages = library.page_count(b.lib.count());
        const near = neighbours(b.pages.page, b.toward, pages);
        for (near.slice()) |page| {
            const view = b.view_of(page, .{}, now); // A line is the page shown's alone
            if (b.lib.prepare_cover(covers, a.ui, view)) return true;
            const books_near = b.as_drawn(b.lib.read_page(view, b.near_books), now);
            // The first page's hero cover too, a step of its own, before it's drawn
            if (library.prepare_hero_cover(covers, a.ui, books_near)) return true;
            const want = library.drawn_as(books_near, view);
            if (b.pages.take(page, &want) != null) continue; // Ready
            const i = b.pages.begin_draw(page, b.pages.page);
            b.draw_into(i, books_near, view) catch |err| {
                // Its buffer holds nothing: it's drawn as it's turned to, which says why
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

    /// Back from a book or a reload: everything drawn again with a flash, saying
    /// `notice`, then the status read (it may be minutes old) and its strip drawn
    /// again without one if it moved on.
    fn show_everything(b: *Browser, notice: []const u8, now: Now) !void {
        const a = b.a;
        assert(b.over == .none); // The library in front, drawn whole
        // A book still coming down keeps Wi-Fi on, even once a book is open
        if (b.lib.downloading_count() > 0) {
            online.watch_downloads(a, now_us());
        }
        const t0 = now_us();
        const made = try b.ready_shown(.{ .line = notice, .at_us = now.mono_us }, now);
        // "library render" whichever it was: tools/e2e waits for it
        const ready_ms = (now_us() - t0) / std.time.us_per_ms;
        log.info("library render ({s}) {d} ms", .{ @tagName(made), ready_ms });
        _ = try b.present(.flash); // Not a turn: nothing to time it from
        a.note_battery();
        b.status_stale = true; // Read once it's shown (`due`)
        assert(b.pages.holding(b.pages.page).? == b.pages.shown);
    }

    /// The page alone, made ready again saying what `drawing` says, and the turn that
    /// asked for it, if one did, logged with how long it took.
    fn show_page(b: *Browser, drawing: Drawing, now: Now) !void {
        assert(b.over == .none); // The library in front
        if (drawing.touch != null) assert(drawing.notice.len == 0); // A turn says nothing
        const started_us = now_us();
        const said: Said = .{ .line = drawing.notice, .at_us = now.mono_us };
        const made = try b.ready_shown(said, now);
        const ready_us = now_us();
        const shown = try b.present(.screen);
        const touched = drawing.touch orelse return;
        log_turn(b.pages.page, touched, made, started_us, ready_us, shown);
    }

    /// The page shown made ready again at `now`, what it's drawn from having moved on (a
    /// cover saved, a book's download getting on, a notice of a problem come, gone or put
    /// away, the day), and only the part that looks
    /// different now shown, without a flash: a word on one tile refreshes that tile's.
    fn show_moved_on(b: *Browser, now: Now) !void {
        const a = b.a;
        assert(b.over == .none); // The library in front
        assert(b.pages.held[b.pages.shown] != null); // Drawn whole before
        _ = try b.ready_shown(b.pages.held[b.pages.shown].?.said, now);
        const buf = b.pages.shown_buf();
        // The strip as it is on screen: read, and drawn again, on its own
        try library.draw_status(a.ui, a.display.page(buf), &b.pages.strip);
        b.ahead.begin(b.near_work()); // The pages either side drawn from it too
        log_page(b.shown_books.books(), b.pages.page);
        const changed = a.display.differing(buf) orelse return;
        @memcpy(a.display.screen.pixels, buf);
        try a.display.screen.show_region(changed.x, changed.y, changed.w, changed.h, .screen);
    }

    /// The buffer shown, its status strip drawn from the status as last read, put on
    /// screen with `refresh`; and while the panel refreshes, the pages either side made
    /// ready, a step at a time (`prepare_near`), the rest on the library's ticks once
    /// it has finished (`epd.Ahead`).
    fn present(b: *Browser, refresh: epd.Refresh) !Shown {
        const a = b.a;
        b.invariants();
        assert(b.pages.holding(b.pages.page).? == b.pages.shown); // Made ready to show
        try library.draw_status(a.ui, a.display.page(b.pages.shown_buf()), &a.quick);
        b.pages.strip = a.quick;
        @memcpy(a.display.screen.pixels, b.pages.shown_buf());
        const copied_us = now_us();
        const screen_shown = try a.display.screen.show_ahead(refresh, &b.ahead, b.near_work());
        const shown: Shown = .{ .copied_us = copied_us, .refresh = screen_shown };
        log_page(b.shown_books.books(), b.pages.page);
        assert(shown.copied_us <= shown.refresh.queued_us); // The monotonic clock, in turn
        return shown;
    }

    /// A step of reading the status: begun if none is under way, and taken in once the
    /// device has answered (`read_status`); till then the chore stays due, looked at
    /// again on the next tick.
    fn step_status(b: *Browser) !void {
        if (b.status_reading == null) {
            b.status_begun_s = os.unix_time(); // As the device's clock is read, below
            b.status_reading = @as(platform.status.Reading, undefined); // Begun below
            platform.status.begin(&b.status_reading.?, b.a.quick);
        }
        const fresh = platform.status.ended(&b.status_reading.?) orelse return;
        b.status_reading = null;
        try b.read_status(fresh, b.status_begun_s);
        assert(b.status_reading == null);
    }

    /// The clock, battery, charger and Wi-Fi as just read, `fresh`: if anything the status
    /// strip along the top shows moved on, draws it again, alone: no flash, nothing else
    /// on the page drawn again, and a notice on it stays. Its clock was read at
    /// `begun_s`, the reading's start, on the wall clock.
    fn read_status(b: *Browser, fresh: quick_model.Quick, begun_s: u64) !void {
        const a = b.a;
        const read_at: Now = .read();
        // Its clock is the minute the reading began in, however long the device took to
        // answer: one ending in the next minute is read again as that one begins
        var begun = read_at;
        begun.unix_s = begun_s;
        b.status_stale = false;
        b.status_minute = begun.minute();
        b.status_read_us = read_at.mono_us;
        a.quick = fresh; // For what else shows it: the panel, the reader's toolbar
        // Against the strip on screen, whatever read the status since it was drawn
        if (fresh.same_strip(&b.pages.strip)) return;
        // Into the page shown too, so a sheet drawn over it shows the strip as it is
        const buf = b.pages.shown_buf();
        try library.draw_status(a.ui, a.display.page(buf), &a.quick);
        b.pages.strip = a.quick;
        const band = library.status_height * a.display.screen.stride;
        assert(library.status_height <= a.display.screen.height);
        assert(band <= buf.len);
        assert(buf.len == a.display.screen.pixels.len); // A whole page, as the screen's
        @memcpy(a.display.screen.pixels[0..band], buf[0..band]);
        const eink = a.display.screen;
        const strip = library.status_height;
        // Not waited for, as anything shown soon that reaches over no part of what's kept
        // of another kind: sent once the panel is free, or by a band kept over it whole,
        // whatever's shown next waiting for it first, and meanwhile a touch is read and
        // the ticks go on
        try eink.show_soon(0, 0, eink.width, strip, .clock);
    }

    /// The library read again from the device's catalog (after `export`, which has the
    /// device write it out afresh) and the EPUBs, in place of what was shown.
    fn reload(b: *Browser, how: enum { export_first, as_is }) void {
        b.pages.invariants();
        assert(b.lib.shared.in_use); // The library open, read again in place
        // The catalog as it is before the list is written out from it: a book landing
        // while it's written is a change still to see
        const before = books.CatalogFacts.read();
        if (how == .export_first) platform.catalog.refresh();
        b.lib.reload(if (how == .export_first) before else null);
        // Fewer books may be let through now: the page kept one there is
        b.keep_page();
    }

    // Actions

    /// What a tap at `x`,`y` lands on, on the page shown as it's drawn at `now`.
    fn hit_at(b: *const Browser, x: i32, y: i32, now: Now) library.Hit {
        const page_index = b.pages.page;
        const count = b.lib.count();
        assert(page_index < library.page_count(count));
        // The notice of a problem as drawn, over whatever's under it
        if (b.problem_shown() != .none) if (library.problem_hit(x, y)) |h| return h;
        const headed = b.view_of(page_index, .{}, now).heading() != null;
        const h = library.hit(x, y, page_index, count, headed);
        // A book tapped is one of those shown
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
        assert(b.over == .none); // In front, taking taps
        const a = b.a;
        const h = b.hit_at(t.x, t.y, now);
        log.info("library tap {s} at {d},{d}", .{ @tagName(h), t.x, t.y });
        var look = b.lib.look().*;
        switch (h) {
            .none => return .nothing,
            .next => return b.turn(1, t.touch()),
            .prev => return b.turn(-1, t.touch()),
            .search => return b.open_search(),
            .heading_button => {
                // The Articles' button: the reading lists' items got, or checked for
                const heading = b.view_of(b.pages.page, .{}, now).heading().?; // Its button
                if (heading == .articles) return b.ask_lists(now_us());
                // Back to every book: a search let go of, or the hidden books behind
                // their PIN again
                look.words = .{};
                if (look.filter == .hidden) look.filter = .all;
                b.arrange(look);
                return .{ .page = .{} };
            },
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

    /// The `i`th book let through tapped, on the page shown: opened when it's here; its
    /// sheet, which says how its download is getting on and offers it again when that came
    /// to nothing, when there's something to say of it; else, in the cloud, asked whether
    /// to download.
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
        assert(entry.availability == .cloud); // One coming always has something to say
        // Asked first, its Download then doing what the sheet's does: a hidden one,
        // downloaded, is listed again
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

    /// The card asking whether to download a book in the cloud ended: what it was
    /// answered done (`actions.download_answered`), as the sheet's actions are.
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
        assert(b.over == .none); // In front, taking touches
        const h = b.hit_at(x, y, now);
        log.info("library tap {s} at {d},{d}", .{ @tagName(h), x, y });
        return switch (h) {
            .book => |i| book: {
                const first = library.page_range(b.pages.page, b.lib.count()).first;
                break :book b.act_on(b.shown_books.book(i - first));
            },
            .hero, .hero_dots => b.act_on(b.lib.hero() orelse return .nothing),
            // Only a book has actions to hold for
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

    /// The search sheet, over the books listed: a search finds among them, so the
    /// hidden books, if they show, go behind their PIN again first.
    fn open_search(b: *Browser) Next {
        assert(b.over == .none);
        b.relock();
        // Kept before the sheet changes them: a cancelled search shows that page again
        const kept: SearchKept = .{ .look = b.lib.look().*, .page = b.pages.page };
        assert(kept.look.filter != .hidden);
        const sheet = LibrarySearch{ .a = b.a, .lib = &b.lib, .typed = kept.look.words };
        b.over = .{ .search = .{ .child = .{ .screen = sheet }, .kept = kept } };
        return .{ .open = b.over.search.child.frame() };
    }

    /// A page of books on (1) or back (-1), asked for by `touched`, with the turns
    /// already waiting behind it (input.zig `take_turn`): a burst of them turns once,
    /// to where they lead, stopping at either end, and draws that page alone, its turn
    /// logged from `touched`.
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

    /// The search sheet ended: cancelled, locked or leaving, what was searched before
    /// (`kept`) stays; else the library searches for what was `typed`, or opens a match.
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
                // The page shown before the sheet, made ready again: a copy of the one
                // held, unless the hidden books showed, which the sheet put behind
                // their PIN as it opened
                b.lib.arrange(kept.look);
                b.pages.page = kept.page;
                b.invariants();
                return .{ .page = .{} };
            },
            .search => {
                look.words = typed;
                b.arrange(look);
                return .{ .page = .{} };
            },
            .follow => {
                // The page shown before the sheet, under the card following the list
                b.lib.arrange(kept.look);
                b.pages.page = kept.page;
                b.invariants();
                var address_buffer: [url.typed_bytes_max]u8 = undefined;
                const address = url.typed_address(&address_buffer, typed.slice()).?;
                // The book's region free for the card: no cover made beside, and the
                // reading lists' check, which fetches into the same folder, stopped
                b.lib.settle_cover();
                b.pause_reading();
                const following = list_follow.make(b.a, b.under(), address);
                b.over = .{ .following = .{ .screen = following } };
                return .{ .open = b.over.following.frame() };
            },
            .save => {
                // The page shown before the sheet, under the card saving the article
                b.lib.arrange(kept.look);
                b.pages.page = kept.page;
                b.invariants();
                var address_buffer: [url.typed_bytes_max]u8 = undefined;
                const address = url.typed_address(&address_buffer, typed.slice()).?;
                // A cover made beside let go of first: its regions and the book's, which
                // the saving reads in, are never in use at once (setup.zig); and the
                // reading lists' check, which saves through the same folder, stopped
                b.lib.settle_cover();
                b.pause_reading();
                b.over = .{ .saving = .{ .screen = article_save.make(b.a, b.under(), address) } };
                return .{ .open = b.over.saving.frame() };
            },
            .open => |row| {
                // Picked before the search is cleared, which reads the matches no more
                const chosen = b.lib.match_picked(row);
                look.words = .{};
                b.arrange(look);
                return b.open_book(chosen, "");
            },
        }
    }

    /// Reads a book, and on finishing one of a series offers the next, to go straight
    /// on with. Each next book is further on in its series, so none comes round twice.
    /// `password` opens one locked with it, and is used only as it opens. One the
    /// library's build found locked asks for its password before any is tried: trying
    /// none would only find it locked again, as long as working out a key takes.
    fn open_book(b: *Browser, chosen: Picked, password: []const u8) !Next {
        const entry = chosen.entry;
        // Only books on the device are opened: the hero, a book on it, a match, or the
        // next of a series
        assert(entry.is_local());
        assert(b.lib.local_count() > 0);
        if (entry.needs_password() and password.len == 0) return b.ask_password(chosen, .first);
        const was_read = entry.is_read();
        // The cover being made finished first: its scratch and the book's regions are
        // never in use at once (setup.zig); and the reading lists' check stopped, to go
        // on after the book
        b.lib.settle_cover();
        b.pause_reading();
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
            const failed: Closed = .{
                .outcome = .failed,
                .was_read = was_read,
                .place_saved = true, // Never opened: never saved, nothing lost
                .progress = .of(entry.*), // Nor read
                .leaving = .{}, // Nor anything to finish
            };
            return b.book_closed(chosen.id, entry, failed);
        };
        return .{ .open = b.over.book.child.frame() };
    }

    /// Asks for the password a locked book opens with: says so again after one typed
    /// didn't open it (`ask`).
    fn ask_password(b: *Browser, chosen: Picked, ask: password_screen.Ask) Next {
        assert(b.over == .none);
        assert(chosen.entry.is_local()); // A book here, locked
        b.over = .{ .password = .{
            .child = .{ .screen = .{ .a = b.a, .ask = ask } },
            .chosen = chosen,
        } };
        return .{ .open = b.over.password.child.frame() };
    }

    /// How a book ended: why, whether it was read before it opened (finishing it now
    /// offers no next), and whether its place was saved.
    const Closed = struct {
        outcome: reader.Outcome,
        was_read: bool,
        place_saved: bool,
        progress: catalog.Progress, // How far it was read, as it closed
        leaving: reader.Leaving, // What's left to do of it
        /// What the library lists changed over it (screens/reader.zig).
        listing_changed: bool = false,

        /// What the library says as it's back: said whatever the book's end, as a place
        /// the drive didn't take is lost.
        fn notice(c: Closed) []const u8 {
            // Never opened: never read, its place never saved over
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

    /// The book ended, `closed` saying how: noface leaves, or the library is back,
    /// offering the next of a series just finished, to read now. Only books on the
    /// device can offer it: a series is read from a book's file name, and books in the
    /// cloud have none yet. What's left of the book is done once the library is shown,
    /// or at once where it isn't first.
    fn book_closed(b: *Browser, id: u32, entry: *const catalog.Entry, closed: Closed) !Next {
        const a = b.a;
        assert(entry.is_local());
        assert(b.over == .none);
        const outcome = closed.outcome;
        // Said on the library as it's drawn again, or at once where it isn't first
        const said = closed.notice();
        // Its series copied first, to find the next of it by: `entry` is in the slot it
        // was picked from (`Picked`), which saving lays out afresh (the hero read again
        // as the books' order moved) and finding the next reads over; and the library
        // read again after (`back_in_library`) lets go of the index its texts were in
        var series_buffer: [index.text_bytes_max]u8 = undefined;
        const series = series_copy(&series_buffer, entry.series);
        const part: index.Part = .of(entry); // Its series' next among the books beside it
        b.lib.save(id, closed.progress); // Its place and time read, in the library's index
        // Laid out again, a book read may have left the books let through (Unread): the
        // page kept one there is, as a card over the library ends back to it (`on_resume`)
        b.keep_page();
        if (outcome == .quit) {
            closed.leaving.finish_leaving(&a.wifi_note); // No library shown: before noface goes
            say_at_once(a, said);
            return .leave;
        }
        b.status_until = now_us() + status_watch_us; // Wi-Fi coming back, and the like
        if (closed.listing_changed) b.reload_due = true;
        b.back_in_library(now_us()); // What was saved to the lists meanwhile
        const whole: Whole = .{ .notice = said, .leaving = closed.leaving };
        if (closed.was_read or !closed.progress.is_read()) return .{ .everything = whole };
        const mine = series orelse return .{ .everything = whole };
        const next = b.lib.next_in_series(mine, part) orelse return .{ .everything = whole };
        // The next is one not read yet, so never the book just finished
        assert(!next.entry.is_read());
        assert(next.id != id);
        closed.leaving.finish(a); // The card may open the next book straight away
        b.over = .{ .up_next = .{ .offer = .{}, .next = next } };
        const offer = actions.up_next(a, next.entry, &b.over.up_next.offer) orelse {
            b.over = .none;
            return .{ .everything = .{ .notice = said } };
        };
        // The card, and the next book it may open, come before the library is drawn
        // again: said now, over the book, as it's about this one
        say_at_once(a, said);
        return .{ .open = offer };
    }

    /// `series` copied, its name into `buffer`: the caller's own, whatever slot or index
    /// the name was read from is read over or let go of after.
    fn series_copy(buffer: *[index.text_bytes_max]u8, series: ?catalog.Series) ?catalog.Series {
        const s = series orelse return null;
        assert(s.name.len > 0); // A series always has a name
        assert(s.name.len <= buffer.len); // As the index keeps its texts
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

    /// The book's actions ended, having changed `change`.
    fn acted(b: *Browser, change: actions.Change) Next {
        b.invariants();
        assert(b.over == .none); // The sheet has gone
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
                // Only a download finishes later, so only it is watched
                b.watch(now_us());
                b.reload(.export_first);
                // The book stays in its place, its cover badged as coming down: the
                // page alone again, without a flash, which a badge in black and white
                // doesn't need
                return .{ .page = .{} };
            },
        }
        return .{ .everything = .{} };
    }

    /// The catalog looked at again at `now`, or the download watched, and the pages
    /// either side with it: whatever's read, they're drawn again on the ticks after if
    /// they'd now look different, so a turn after a while is still a copy.
    fn look_again(b: *Browser, now: u64) Next {
        assert(now >= b.next_look_us);
        assert(b.over == .none); // In front, ticking
        b.landed_seen = b.a.health.landed;
        b.ahead.begin(b.near_work());
        const every_us: u64 = if (b.watch_until != null) download_poll_us else idle_tick_us;
        b.next_look_us = now + every_us;
        b.reload_if_due();
        if (b.read_lists(now)) |saved| return saved;
        // A download being watched: the library again, in case it's finished. When the
        // watch runs out, one last look, for one that finished since the last
        if (b.watch_until) |until| {
            if (now >= until) b.watch_until = null;
            return b.reload_if_downloaded();
        }
        // Else the catalog alone: a book that came by a sync, sent to the device, shows
        // without anything done here
        if (!b.lib.catalog_changed()) return .nothing;
        return b.reload_if_downloaded();
    }

    /// The reading lists at `now`: a getting's next step while it runs, else a check's,
    /// each looked at again each second; a check started once it's due with Wi-Fi on (as
    /// the status strip last read it). What it came to said, once it's done; null while
    /// it has nothing to show.
    fn read_lists(b: *Browser, now: u64) ?Next {
        assert(b.over == .none); // In front: the book's region free
        assert(!(b.getting.running() and b.reading.running())); // One at a time
        const places = b.list_places(now);
        if (b.getting.running()) return b.get_step(places);
        if (!b.reading.running()) {
            if (b.reading_checked_us) |checked| {
                if (now < checked + reading_lists.check_gap_us) return null;
            }
            if (!online.likely_on(b.a)) return b.lists_offline();
            b.reading_checked_us = now;
            // As before each step below: the lists are read in the book's region
            b.lib.settle_cover();
            if (!b.reading.start(places)) return b.lists_checked(0, 0); // None followed
            assert(b.a.regions.book.empty());
            b.next_look_us = @min(b.next_look_us, now + reading_poll_us);
            if (b.reading_asked) return .{ .page = .{} }; // Its button says it's checking
        }
        b.next_look_us = @min(b.next_look_us, now + reading_poll_us);
        if (b.reading.waiting(now)) return null; // Nothing fetched to read yet
        // A cover made beside let go of first: its regions and the book's, which the
        // step reads in, are never in use at once (setup.zig); the step gives it back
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

    /// A check done, having found `found` items new, with `unread` of its lists not read:
    /// the waiting counted again; a getting asked for while it ran started; and said
    /// when there's something new, or when the reader asked.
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

    /// A check due, or asked for, with Wi-Fi off: said when the reader asked, else
    /// left till Wi-Fi is on.
    fn lists_offline(b: *Browser) ?Next {
        assert(!b.reading.running());
        if (!b.reading_asked) return null;
        b.reading_asked = false;
        return .{ .page = .{ .notice = "Connect to Wi-Fi to check your reading lists." } };
    }

    /// A getting's next step: the waiting counted again as each item ends, the Articles'
    /// heading drawn again when it shows, and what came of it said, the library read
    /// again, once the last has.
    fn get_step(b: *Browser, places: reading_lists.Places) ?Next {
        assert(b.getting.running());
        b.next_look_us = @min(b.next_look_us, places.now_us + reading_poll_us);
        if (b.getting.waiting(places.now_us)) return null; // Nothing fetched to read yet
        b.lib.settle_cover(); // As for a check's step
        assert(b.a.regions.book.empty());
        const done_before = b.getting.done;
        const ticked = b.getting.tick(places);
        assert(b.a.regions.book.empty());
        if (b.getting.done != done_before) {
            b.count_waiting();
        }
        const saved = ticked orelse {
            if (b.getting.done == done_before) return null;
            if (b.lib.look().filter != .articles) return null; // Its count shown nowhere
            return .{ .page = .{} }; // One more done: its count said
        };
        platform.power.hold_awake(false);
        log.info("lists got {d} of {d}", .{ saved, b.getting.done });
        b.reload(.as_is);
        const notice = got_notice(saved, b.getting.done, b.getting.unsaved);
        return .{ .page = .{ .notice = notice } };
    }

    /// What a getting that saved `saved` of the `tried` items it tried says: when none,
    /// why the last wasn't, as saving one link says it.
    fn got_notice(saved: u32, tried: u32, unsaved: ?article_download.Outcome) []const u8 {
        assert(saved <= tried);
        if (saved < tried) assert(unsaved != null);
        if (saved == 0) {
            if (unsaved) |outcome| return article_save.saved_of(outcome).notice();
            return "The articles couldn't be saved."; // None tried: every list let go of
        }
        if (saved < tried) return "Some articles couldn't be saved.";
        return "New articles saved.";
    }

    /// The Articles' button tapped at `now`: what's waiting got, or, with nothing
    /// waiting, the lists checked now; a getting asked for while a check runs started
    /// once it ends.
    fn ask_lists(b: *Browser, now: u64) Next {
        assert(b.over == .none);
        if (b.getting.running()) return .nothing; // Its button says how far it's got
        if (b.reading.running()) {
            // A check under way by itself: said as asked for, its end said too, and
            // what's waiting got after it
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
        if (!b.start_getting(now)) b.lists_waiting = 0; // Done with since it was counted
        return .{ .page = .{} }; // Its button says it's getting them, or checks
    }

    /// The reading lists checked at the next look, `now`, as the reader asked for, which
    /// says what it found even when that's nothing; one under way, or a getting, is left.
    fn ask_check(b: *Browser, now: u64) void {
        if (b.getting.running()) return;
        b.reading_asked = true;
        if (b.reading.running()) return;
        b.reading_checked_us = null; // Due now
        b.next_look_us = @min(b.next_look_us, now);
        assert(b.reading_asked);
    }

    /// A getting started at `now`, the device held awake for it, as a lock would stall
    /// it: false when nothing waits.
    fn start_getting(b: *Browser, now: u64) bool {
        assert(!b.reading.running());
        assert(!b.getting.running());
        b.lib.settle_cover(); // A getting starts by reading the waiting file
        if (!b.getting.start(b.list_places(now), &b.lib.look().lists)) return false;
        platform.power.hold_awake(true);
        b.next_look_us = @min(b.next_look_us, now);
        return true;
    }

    /// The reading lists' check or getting stopped, for a book, a card, or the library
    /// ending: a check cut short started again at the next look, the waiting counted
    /// again, and the library read again once it's in front, when a getting had saved
    /// anything. A getting goes on only when asked again.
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

    /// Back in the library at `now` from a book: the lists checked again at the next
    /// look when the last check was `return_gap_us` ago or more.
    fn back_in_library(b: *Browser, now: u64) void {
        b.reload_if_due();
        const checked = b.reading_checked_us orelse return;
        if (now < checked + return_gap_us) return;
        b.reading_checked_us = null;
        b.next_look_us = @min(b.next_look_us, now);
        assert(b.reading_checked_us == null);
    }

    /// The first tick after waking: the catalog written out afresh, for a download that
    /// finished or a book another device read on while the device slept. A list that
    /// changed is shown whole, its status read after it as any whole drawing's is; else
    /// only the status strip, if it moved on.
    fn on_woken_read(b: *Browser) !Next {
        assert(b.list_stale);
        b.list_stale = false;
        // What was saved to the lists while it slept, however long: the monotonic
        // clock the checks are timed by stops in sleep, so a wake makes one due
        b.reading_checked_us = null;
        b.next_look_us = @min(b.next_look_us, now_us());
        const a = b.a;
        const listed = file.facts_of(a.library_path);
        const before = books.CatalogFacts.read(); // As `reload` reads it, before the export
        platform.catalog.refresh();
        // Written over only when it says something new (catalog_export.zig)
        if (std.meta.eql(listed, file.facts_of(a.library_path))) {
            b.lib.saw_catalog(before); // Nothing new in it: no export again at the next tick
            b.status_stale = true; // Read on the next ticks, never waited for
            return .nothing;
        }
        b.lib.saw_catalog(before); // Exported just now: read below as it was written
        b.reload(.as_is);
        assert(!b.list_stale);
        return .{ .everything = .{} };
    }

    /// The library read again, kept if a book has arrived or the index was built again
    /// (the old one's files are then gone): a swap without a redraw would leave the
    /// screen showing books by places that moved.
    fn reload_if_downloaded(b: *Browser) Next {
        b.invariants();
        assert(b.over == .none); // In front, ticking
        // Only what's downloading is looked at, until it says the catalog moved on
        const watched = b.lib.watch_download();
        if (watched == .waiting) return .nothing;
        // Its file whole while the catalog still says it's coming: built again to list it
        if (watched == .arrived) b.lib.arrived();
        const before = b.lib.shelf();
        const shown_before = b.lib.count();
        b.reload(.export_first);
        // The books shown change with the shelf, or with a place merged in again (one a
        // filter now lets through, or doesn't)
        const same = std.meta.eql(before, b.lib.shelf()) and shown_before == b.lib.count();
        if (same) return .nothing; // Nothing to show for it
        if (before.local != b.lib.local_count()) b.watch_until = null;
        // The page alone, without a flash: a book come down keeps its place, its badge
        // gone, and its cover's tint with it
        return .{ .page = .{} };
    }

    fn on_lock(b: *Browser) Next {
        const hero: ?*const catalog.Entry = b.lib.hero();
        // Not put back on waking: it's all drawn again, fresh
        assert(b.over == .none);
        b.over = .{ .lock = .{ .screen = lock.make(b.a, hero, .{ .restore = false }) } };
        return .{ .open = b.over.lock.frame() };
    }

    /// Woken, or the lock screen ended as noface leaves (which goes on to leave).
    fn on_woken(b: *Browser, ending: screen.Ending(bool)) Next {
        const a = b.a;
        assert(ending != .closed); // It wakes, or noface leaves: it's never closed
        if (ending != .done) return .nothing;
        assert(!ending.done); // Nothing put back, as asked: it's all drawn again below
        assert(!a.input.panel.locked); // Awake, back in front
        a.note_battery(); // What sleeping (or charging) did
        // Drawn at once, as it was before sleeping: the status and the list are read on
        // the first tick, once it's shown, so the wake waits for neither
        b.list_stale = true;
        return .{ .everything = .{} };
    }
};

/// A notice said over whatever is on screen, at once, where the library isn't drawn
/// first to say it: logged, for a test to find what's said where.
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

    /// Which way a turn waiting behind the one being made goes: a tap on the pager's
    /// arrows, or a swipe. Null for anything else, handled once the turn is drawn. A
    /// tap is judged against the page on screen, which is what the finger saw.
    fn turn_of(context: *anyopaque, action: input_mod.Action) ?i32 {
        const b: *const Browser = @ptrCast(@alignCast(context));
        b.invariants();
        assert(b.over == .none); // In front, turning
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
        assert(page > 0); // Asked only on past the first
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

test "the ticks' chore and the wait for the next are decided by the clocks a decision read" {
    // A library of no books on its one page, nothing drawn, nothing ahead: only the
    // clocks decide what's due
    const alloc = std.testing.allocator;
    const State = @typeInfo(@FieldType(books.Library, "state")).pointer.child;
    const state = try alloc.create(State);
    defer alloc.destroy(state);
    state.* = .{};
    const read = try alloc.alloc(books.PageBooks, pages_read);
    defer alloc.free(read);
    @memset(read, .{});
    var a: app.App = undefined;
    a.health = .{}; // All it reads of it, with no page drawn, nothing being wrong
    var b: Browser = .{
        .a = &a,
        .lib = .{ .shared = undefined, .sources = undefined, .state = state },
        .pages = .{ .bufs = undefined }, // Drawn into by a page drawn, and none is
        .shown_books = &read[0],
        .near_books = &read[1],
        .next_look_us = 2 * idle_tick_us,
        .reading = .{ .budget = .{ .name = "reading lists", .child = alloc, .limit = 0 } },
        .getting = .{ .budget = .{ .name = "reading lists", .child = alloc, .limit = 0 } },
    };
    // No cover being made: the worker asked, in turn, holds none
    var work: worker.Worker = .{ .runs = .in_turn };
    b.lib.sources.work = &work;
    // The wall clock anywhere but in the decision's reading is another minute
    // altogether: a decision that read it again would find the strip's minute gone
    os.fake_us = 0;
    defer os.fake_us = null;
    try std.testing.expect(os.unix_time() / std.time.s_per_min > 2);
    // The last second of minute 1, the strip read in it: nothing due till the next
    // begins, a second on
    const last: Now = .{
        .mono_us = std.time.us_per_s,
        .boot_s = 0,
        .unix_s = 2 * std.time.s_per_min - 1,
    };
    b.status_minute = last.minute();
    try std.testing.expectEqual(Chore.idle, b.due(last));
    try std.testing.expectEqual(@as(u64, std.time.us_per_s), b.until_due(last));
    // Its first second: the status is due, its clock to read again
    const next: Now = .{
        .mono_us = 2 * std.time.us_per_s,
        .boot_s = 0,
        .unix_s = 2 * std.time.s_per_min,
    };
    try std.testing.expectEqual(Chore.status, b.due(next));
    // Read then: nothing due for a whole minute
    b.status_minute = next.minute();
    try std.testing.expectEqual(Chore.idle, b.due(next));
    try std.testing.expectEqual(@as(u64, std.time.us_per_min), b.until_due(next));
    // A download heard to land: the catalog looked at, not waited for
    a.health.landed += 1;
    try std.testing.expectEqual(Chore.look, b.due(next));
    b.landed_seen = a.health.landed;
    try std.testing.expectEqual(Chore.idle, b.due(next));
    // The wall clock set back a minute, as the network can: another minute, read again,
    // the monotonic clock going on as ever
    const set_back: Now = .{ .mono_us = 3 * std.time.us_per_s, .boot_s = 0, .unix_s = last.unix_s };
    try std.testing.expectEqual(Chore.status, b.due(set_back));
    // A cover made beside done between the decision and the wait, as the second core
    // can: the wait is the clocks' still, the cover's record written on the tick after
    const job = struct {
        fn run(context: *anyopaque) void {
            _ = context;
        }
    };
    var nothing: u8 = 0;
    work.post(.{ .context = &nothing, .run = job.run });
    try std.testing.expectEqual(Chore.cover_made, b.due(next));
    try std.testing.expectEqual(@as(u64, std.time.us_per_min), b.until_due(next));
}

test "a status read across a minute's turn is read again in the minute it ended in" {
    // The device's clock read in a minute's last second, its answer taken in the next:
    // the strip shows the minute read, so the new one is due at once
    const alloc = std.testing.allocator;
    const State = @typeInfo(@FieldType(books.Library, "state")).pointer.child;
    const state = try alloc.create(State);
    defer alloc.destroy(state);
    state.* = .{};
    const read = try alloc.alloc(books.PageBooks, pages_read);
    defer alloc.free(read);
    @memset(read, .{});
    var a: app.App = undefined;
    a.quick = .{};
    a.health = .{};
    var b: Browser = .{
        .a = &a, // Its status alone, as the strip read is the one on screen
        .lib = .{ .shared = undefined, .sources = undefined, .state = state },
        .pages = .{ .bufs = undefined }, // Not drawn into: the strip read is the same
        .shown_books = &read[0],
        .near_books = &read[1],
        .next_look_us = 2 * idle_tick_us,
        .reading = .{ .budget = .{ .name = "reading lists", .child = alloc, .limit = 0 } },
        .getting = .{ .budget = .{ .name = "reading lists", .child = alloc, .limit = 0 } },
    };
    var work: worker.Worker = .{ .runs = .in_turn };
    b.lib.sources.work = &work;
    os.fake_us = 0;
    defer os.fake_us = null;
    const start_s = os.unix_time();
    try std.testing.expectEqual(@as(u64, 0), start_s % std.time.s_per_min); // A minute's start
    const begun_s = start_s + std.time.s_per_min - 1; // Its last second
    os.fake_us = std.time.us_per_min; // The next minute's first second
    try b.read_status(.{}, begun_s);
    const now: Now = .read();
    try std.testing.expect(now.minute() == begun_s / std.time.s_per_min + 1);
    try std.testing.expectEqual(begun_s / std.time.s_per_min, b.status_minute);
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
