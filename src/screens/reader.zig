//! Reading a book: page turns, and routing taps to the toolbar, panel, notes and highlights.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.reader);
const memory = @import("../base/memory.zig");
const book_model = @import("../model/book.zig");
const search_model = @import("../model/search.zig");
const catalog = @import("../model/catalog.zig");
const os = @import("../sys/os.zig");
const file = @import("../sys/file.zig");
const state = @import("../sys/state.zig");
const highlights = @import("../model/highlights.zig");
const menu = @import("../ui/menu.zig");
const selection = @import("../ui/selection.zig");
const platform = @import("../platform.zig");
const hyphen = @import("../layout/hyphen.zig");
const define = @import("reader/define.zig");
const aa = @import("../ui/aa.zig");
const toolbar = @import("../ui/toolbar.zig");
const touch_zones = @import("../input/touch.zig");
const input_mod = @import("../input/action.zig");
const input_modes = @import("../input/modes.zig");
const now_us = os.now_us;
const unix_time = os.unix_time;
const app = @import("../app.zig");
const decoder_memory = @import("../gfx/decoder_memory.zig");
const goto = @import("reader/goto.zig");
const more = @import("reader/more.zig");
const book_actions = @import("book_actions.zig");
const book_sheet = @import("../ui/book_actions.zig");
const picture_view = @import("reader/picture.zig");
const NotePath = @import("../sys/wifi_note.zig").NotePath;
const wifi_pause = @import("../model/wifi_pause.zig");
const paginate = @import("reader/paginate.zig");
const search = @import("reader/search.zig");
const bookmark = @import("reader/bookmark.zig");
const panel = @import("panel.zig");
const sync_page = @import("sync_page.zig");
const lock = @import("lock.zig");
const online = @import("online.zig");
const pin_screen = @import("pin.zig");
const screen = @import("screen.zig");
const sess = @import("reader/session.zig");
const book_open = @import("reader/book_open.zig");
const outside_model = @import("../model/place.zig");
const outside_place = @import("reader/outside_place.zig");
const note_store = @import("reader/note_store.zig");
const hl = @import("reader/highlight.zig");
const view_rules = @import("reader/view.zig");
const View = view_rules.View;
const note_view = @import("reader/note.zig");
const controls = @import("reader/controls.zig");
const run_mode = @import("reader/run.zig");
const card_screen = @import("card.zig");

/// The quick panel, pulled down over a book.
const BookPanel = panel.Panel(.book);

/// Pages turned between saves of the place, so a turn seldom waits on the drive.
const save_every = 10;

/// How often a book looks at what the time makes due: its clock, and the Wi-Fi pause.
pub const clock_check_us = 10 * std.time.us_per_s;

/// While a first open is laid out in idle moments, the loop ticks this often.
pub const layout_tick_us = std.time.us_per_ms;

comptime {
    assert(save_every > 1);
    assert(layout_tick_us < clock_check_us);
    assert(clock_check_us < wifi_pause.retry_us);
}

/// What's left of closing a book, done once the library is shown, which never waits for it: its
/// place kept outside noface, Wi-Fi back on, then a sync asked for, which sends the place.
pub const Leaving = struct {
    place: ?outside_place.Kept = null,
    /// Wi-Fi may have been paused while it was read.
    restores_wifi: bool = false,
    /// The device's own place was asked for, so it's told of noface's.
    sends: bool = false,

    /// Done, noface going on: the sync is asked for once Wi-Fi has connected (`App.sync_wait`).
    /// Not connected in time, the place goes out with the device's own next sync.
    pub fn finish(l: *const Leaving, a: *app.App) void {
        l.keep(&a.wifi_note);
        if (l.sends) {
            assert(online.syncs);
            const now = now_us();
            a.sync_wait.want(now);
            online.look_to_sync(a, now);
        }
    }

    /// Done as noface leaves: the sync is asked for at once, with no screen loop after it to
    /// wait for Wi-Fi. Should that do nothing, the place goes out with the device's next.
    pub fn finish_leaving(l: *const Leaving, wifi_note: *const NotePath) void {
        l.keep(wifi_note);
        if (!l.sends) return;
        if (platform.cloud_sync.sync_now()) log.info("sync: asked, leaving noface", .{});
    }

    /// The place kept outside noface, and Wi-Fi back on, leaving the book.
    fn keep(l: *const Leaving, wifi_note: *const NotePath) void {
        if (l.place) |*kept| kept.keep();
        if (l.restores_wifi) platform.wifi_saver.restore(wifi_note);
    }
};

/// How a book closed: back to the library, leaving noface, or on an error, either
/// before its first page was read (`failed`, it can't be opened) or after (`stopped`).
pub const Outcome = enum { library, quit, failed, stopped };

/// Reads `entry` on its own, as the root of the stack of screens: for the scenario
/// tests, which start in a book. noface opens books from the library (`open`).
pub fn read_book(a: *app.App, entry: *const catalog.Entry) !catalog.Progress {
    var r: Reader = undefined;
    try open(&r, a, entry, "");
    const ending = try screen.run_root(a, &r);
    r.leaving.finish_leaving(&r.a.wifi_note);
    assert(ending == .done);
    assert(a.regions.book.empty());
    if (ending.done == .failed or ending.done == .stopped) return error.BookFailed;
    return r.read_so_far;
}

/// Opens `entry` in `r`, where it stays while it's read (`screen.open`), with `password` if
/// it's locked, which is never kept. It ends when the reader leaves the book, or noface leaves.
pub fn open(r: *Reader, a: *app.App, entry: *const catalog.Entry, password: []const u8) !void {
    assert(a.regions.book.empty());
    assert(a.regions.scratch.empty());
    assert(a.regions.library_scratch.empty());
    assert(a.regions.cover_scratch.empty());
    assert(a.regions.cover_decoders.empty());
    a.regions.book.restart_peak();
    a.regions.scratch.restart_peak();
    a.regions.pages_budget.restart();
    r.* = .{
        .a = a,
        .entry = entry,
        .read_so_far = .of(entry.*),
        .book_budget = .{
            .name = "book",
            .region = &a.regions.book,
            .limit = a.regions.book.bytes.len,
        },
        .scratch_budget = .{
            .name = "scratch",
            .region = &a.regions.scratch,
            .limit = a.regions.scratch.bytes.len,
        },
    };
    r.alloc = r.book_budget.allocator();
    r.scratch = r.scratch_budget.allocator();
    errdefer r.release();
    const pixels: u32 = @intCast(a.display.screen.pixels.len);
    r.selecting.clean = try r.book_budget.untouched(u8, pixels);
    try open_book(r, password);
    assert(r.start < r.s.paging.pages.len);
}

/// What opening a book found, and how long parsing it and finding its pages took.
fn log_open(
    entry: *const catalog.Entry,
    outside: outside_model.Answer,
    opened: *const book_open.Opened,
    parse_us: u64,
    pages_us: u64,
) void {
    const offered = if (opened.offer != null) ", offered" else "";
    log.info("outside place: {s}{s}", .{ @tagName(outside), offered });
    log.info("open {s}: {d} pages, parsed in {d} ms, {s} in {d} ms", .{
        entry.title,
        opened.paging.pages.len,
        parse_us / std.time.us_per_ms,
        @tagName(opened.source),
        pages_us / std.time.us_per_ms,
    });
}

/// Opens the book in its memory, with `password` if it's locked: parses it, finds its
/// pages and the place to open at.
fn open_book(r: *Reader, password: []const u8) !void {
    const a = r.a;
    const entry = r.entry;
    const t0 = now_us();
    r.data = try file.map(entry.path);
    const state_path = try a.state_path(&r.path_buffer, entry.path);
    const parsed = try book_open.parse(a, r.alloc, r.data, password, state_path);
    const book = parsed.book;
    const book_text: paginate.Text = .{
        .paragraphs = book.paragraphs,
        .tables = book.tables,
        .hyphenator = a.languages.hyphenator(a.alloc, parsed.lang),
    };
    const t1 = now_us();
    const adopted = state.adopt_by_name(state_path, entry.path);
    if (adopted.unsettled.count() > 0) log.info("open: 0.2.0's files not settled", .{});
    r.progress = null;
    const outside = outside_place.look(entry, book_text.paragraphs);
    const opened = try book_open.find_pages(a, r.alloc, entry, book_text, parsed.kind, .{
        .book_print = parsed.print,
        .state_path = state_path,
        .adopted = adopted,
        .progress = &r.progress,
        .outside = outside.answer,
    });
    r.outside = .{ .book = outside.book, .offer = opened.offer };
    log_open(entry, outside.answer, &opened, t1 - t0, now_us() - t1);
    assert(opened.start < opened.paging.pages.len);
    r.session = .{
        .app = a,
        .paragraphs = book.paragraphs,
        .tables = book.tables,
        .hyphenator = book_text.hyphenator,
        .paging = opened.paging,
        .pace = .{ .words = opened.words, .clock = .{ .seconds_read = opened.seconds_read } },
        .current = opened.start,
        .anchor = opened.paging.pages[opened.start],
        .chapters = book.chapters,
        .back = .{ .place = opened.back, .turns_since_jump = opened.back_turns },
        .place = opened.place,
        .saved = opened.saved,
    };
    r.s = &r.session;
    const own_files: note_store.Files = .{
        .state_path = state_path,
        .settled = adopted.settled(.notes),
    };
    try book_open.read_notes(a, r.alloc, entry, own_files, r.s);
    r.s.opened_at(opened.start, opened.at_top);
    r.s.begin_sitting();
    r.lang = parsed.lang;
    r.start = opened.start;
    r.last_place = opened.start;
    assert(r.s.current == r.start);
}

/// What a tap on the page alone lands on (`Reader.classify_tap`): what the page shows over
/// it, the top edge, which opens the toolbar, or the page, which turns by the side it's on.
const PageTap = union(enum) {
    back,
    /// The id of the highlight.
    highlight: []const u8,
    /// The note it marks.
    reference: u32,
    toolbar,
    /// On (1), or back (-1).
    turn: i32,
};

/// A book's page turns, as input.zig `take_turn` takes them: what can fail is laying
/// out the pages a turn reaches, on a first open.
const Turns = struct {
    const Error = sess.Session.LayoutError;

    fn of(r: *Reader) input_mod.Turns(Error) {
        return .{ .context = r, .turn_of = turn_of, .last_page = last_page };
    }

    /// Which way a turn waiting behind the one being made goes, a tap's or a swipe's, so a
    /// burst of either or both jumps once. Null for anything else, handled after the jump.
    fn turn_of(context: *anyopaque, action: input_mod.Action) ?i32 {
        const r: *Reader = @ptrCast(@alignCast(context));
        assert(r.view == .page);
        assert(r.run == null);
        return switch (action) {
            .tap => |tap| switch (r.classify_tap(tap.x, tap.y)) {
                .turn => |direction| direction,
                .back, .highlight, .reference, .toolbar => null,
            },
            .swipe => |swipe| swipe.direction,
            .page_key => |key| key.direction,
            .hold, .pull, .drag, .drag_end, .tick, .charger => null,
            .lock, .unlock, .computer, .stop => null,
        };
    }

    /// The book's last page, laid out as far as `page` first on a first open, whose
    /// pages ahead may not be laid out yet.
    fn last_page(context: *anyopaque, page: u32) Error!u32 {
        const r: *Reader = @ptrCast(@alignCast(context));
        const s = r.s;
        if (page > s.current) try s.layout_until(page + 1);
        assert(s.paging.pages.len > 0);
        return @intCast(s.paging.pages.len - 1);
    }
};

/// An open book and what's on screen over it, a screen on the stack (screen.zig).
pub const Reader = struct {
    pub const Result = Outcome;
    /// Under what's opened over it, a book takes the lock and leaving itself.
    pub const takes = screen.Takes{ .lock = true, .leave = true };
    a: *app.App,
    /// The library's, read only.
    entry: *const catalog.Entry,
    /// How far the reader is: the open book's own, from its entry as it opened, and
    /// read off the closed reader by whoever opened it.
    read_so_far: catalog.Progress,
    /// The open book: parsed text, pages and highlights, all emptied together on close.
    book_budget: memory.Budget,
    /// What one action needs, like a Go To list or search results, emptied after each.
    scratch_budget: memory.Budget,
    /// The book's, kept while it's open.
    alloc: std.mem.Allocator = undefined,
    /// One action's, emptied after it.
    scratch: std.mem.Allocator = undefined,
    /// The book's file, mapped.
    data: []const u8 = &.{},
    path_buffer: [file.own_path_bytes_max]u8 = undefined,
    /// A first open's layout, laid out in idle moments, which the session points to.
    progress: ?paginate.Progressive = null,
    session: sess.Session = undefined,
    /// The session above.
    s: *sess.Session = undefined,
    lang: ?hyphen.Lang = null,
    /// The page it opens at.
    start: u32 = 0,
    /// The first page was shown, so its place is saved on leaving.
    reading_started: bool = false,
    /// Whether the place's last save landed: the library says so as the book closes.
    place_saved: bool = true,
    /// Another book was hidden, marked or asked for over this one, on the page of syncs and
    /// downloads: the library reads its list again once it's back.
    listing_changed: bool = false,
    /// What's left to do once the book has closed, for the library (`Leaving`).
    leaving: Leaving = .{},
    /// The first page couldn't be shown: why, by the error's name, said as it closes.
    failed: ?[:0]const u8 = null,
    view: View = .page,
    since_save: u32 = 0,
    last_place: u32 = 0,
    /// The minute the battery was last noted in.
    battery_minute: u64 = 0,
    /// The status (battery, Wi-Fi, the panel's switches) may have changed since it was read.
    /// Only the toolbar shows it, so it's read just after that is shown, never before a draw.
    status_stale: bool = true,
    /// What's open over the book, with how it ended once it has; those that keep their state across
    /// openings (a picture, words being selected, Aa's controls) keep it in their own fields.
    over: Over = .none,
    /// The screen a handler has just made, to open.
    opening: ?screen.Frame = null,
    /// The words held, looked up while the definition is open.
    held: hl.Held = undefined,
    /// The scrubber, an Aa slider, or a card from Aa.
    pending: controls.Pending = .none,
    /// Words being selected, or a highlight's end dragged.
    selecting: hl.Selecting = .{},
    /// A picture held, shown whole.
    picture: picture_view.Viewer = undefined,
    /// The note in a panel, while the view is `.note`.
    footnote: note_view.Footnote = .{},
    /// The last search, kept while the book is open.
    query: search_model.Query = .{},
    /// Running mode, while it's on: the phrase on screen and its timer (reader/run.zig).
    /// The reader alone knows it's on; the toolbar and the session are told.
    run: ?run_mode.Run = null,
    /// Running's pause card: its line, and the phrase screen kept under it.
    pause: run_mode.Pause = .{},
    /// The book's place outside noface: kept as it closes or locks, and another
    /// device's later one, offered as it opens.
    outside: outside_place.OutsidePlace = .{},

    /// The screens a book opens over itself.
    const Over = union(enum) {
        none,
        lock: screen.Child(lock.Lock),
        /// A hidden book's, as the device wakes.
        pin: screen.Child(pin_screen.PinEntry),
        menu: screen.Child(more.More),
        searching: screen.Child(search.Search),
        going: screen.Child(goto.GoTo),
        /// Running's card: resume, text, or stop.
        pause: screen.Child(card_screen.Card),
        /// Another device's later place, offered.
        offer: screen.Child(card_screen.Card),
        define: screen.Child(define.Define),
        panel: screen.Child(BookPanel),
        /// The device's syncs, from the panel.
        sync_page: screen.Child(sync_page.SyncPage),
        controls,
        selecting,
        extending,
        picture,
    };

    /// The page the book opens at, its place saved as it opens.
    pub fn draw(r: *Reader, part: screen.Part) !void {
        assert(part == .all);
        assert(!r.reading_started);
        r.show_first() catch |err| {
            r.failed = @errorName(err);
        };
    }

    /// Shows the page the book opens at and saves the place, saying so at once when it can't be.
    /// What's derived of the book is saved where the reader stops: no tap waits on the drive.
    fn show_first(r: *Reader) !void {
        assert(r.start < r.s.paging.pages.len);
        try r.s.show(r.start, .jump, null, true);
        r.place_saved = sess.save_progress(&r.read_so_far, r.s, r.s.percent());
        if (!r.place_saved) {
            app.show_notice(r.a, "This book's place can't be saved now.");
        }
        assert(r.s.current == r.start);
        r.reading_started = true;
        r.a.wifi_pause.book_opened(now_us());
    }

    pub fn on_open(r: *Reader) !screen.Step(Outcome) {
        if (r.failed) |why| return r.fail(why);
        assert(r.reading_started);
        assert(r.view == .page);
        if (r.outside.offer == null) return r.ready();
        r.s.settle();
        const c = r.outside.open_offer(r.a, r.alloc, r.s) catch |err| {
            return r.fail(@errorName(err));
        };
        r.open_child(.{ .offer = .{ .screen = c } });
        return r.after();
    }

    /// The input modes for the view on screen, the page's Back button taking touches where
    /// a resting thumb's are passed over.
    pub fn setting(r: *const Reader) input_modes.Scope {
        const back_button = if (r.reading()) r.s.back_zone() else null;
        const modes = view_rules.touches_for(r.view, r.run != null);
        return .{ .modes = modes, .tick_us = r.tick_due_us(), .grip_exempt = back_button };
    }

    /// How often to tick: for the clock, or faster while running moves, more of the book is
    /// laid out, or something is due once the screen is shown.
    fn tick_due_us(r: *const Reader) u64 {
        const ahead_due = r.draws_ahead() and !r.s.waits_beside();
        if (r.status_due() or ahead_due) return screen.after_shown_us;
        if (r.s.layout_pending()) return layout_tick_us;
        const run = r.run orelse return clock_check_us;
        const running_moves = run.shown_us == null or !run.stopped();
        return if (r.reading() and running_moves) run_mode.tick_us else clock_check_us;
    }

    pub fn on_tap(r: *Reader, t: screen.Tap) !screen.Step(Outcome) {
        assert(r.over == .none);
        assert(r.opening == null);
        return r.on_act(.{ .tap = t }) catch |err| r.fail(@errorName(err));
    }

    pub fn on_tick(r: *Reader) !screen.Step(Outcome) {
        assert(r.over == .none);
        assert(r.opening == null);
        return r.on_act(.tick) catch |err| r.fail(@errorName(err));
    }

    pub fn on_action(r: *Reader, action: input_mod.Action) !screen.Step(Outcome) {
        assert(r.over == .none);
        assert(r.opening == null);
        return r.on_act(action) catch |err| r.fail(@errorName(err));
    }

    /// Back in front, the screen over it ended.
    pub fn on_resume(r: *Reader) !screen.Step(Outcome) {
        assert(r.over != .none);
        assert(r.reading_started);
        const over = r.over;
        r.over = .none;
        return r.resumed(over) catch |err| r.fail(@errorName(err));
    }

    /// What follows the screen `over` that has just ended.
    fn resumed(r: *Reader, over: Over) !screen.Step(Outcome) {
        const s = r.s;
        assert(r.over == .none);
        assert(r.opening == null);
        switch (over) {
            .none => unreachable,
            .lock => |c| if (c.ended() == .done) try r.unlocked(c.ended().done),
            .pin => |c| switch (c.ended()) {
                .done => try r.pin_typed(),
                .closed => return r.finish(.library),
                .interrupted => {},
            },
            .menu => |c| switch (c.ended()) {
                .done => |result| switch (result) {
                    .stay => try r.draw_toolbar(),
                    .page => |target| try r.to_page(target),
                    .refresh => try r.to_page(@intCast(s.current)),
                    .started_over => {
                        r.view = .page;
                        try r.s.show(0, .start_over, null, true);
                    },
                    .not_marked => {
                        try r.draw_toolbar();
                        app.show_notice(r.a, book_actions.not_marked_notice);
                    },
                },
                .closed, .interrupted => try r.draw_toolbar(),
            },
            .define => |c| try r.defined(c.ended()),
            .panel => |c| {
                const left = try panel.ended(BookPanel.Result, r.a, c.screen.background, c.ended());
                if (left) |way| switch (way) {
                    .home => return r.finish(.quit),
                    .sync_page => {
                        r.open_child(.{ .sync_page = .{ .screen = sync_page.make(r.a, "Book") } });
                        return r.after();
                    },
                };
                try r.a.update_clock();
            },
            .sync_page => |c| try r.sync_page_ended(c.screen.did),
            .selecting => try r.held_ended(),
            .picture => try picture_view.ended(&r.picture),
            .extending => {
                try hl.extend_ended(&r.selecting, r.a, s, r.alloc);
                try r.show_highlight_page();
            },
            .controls => {
                try controls.resumed(&r.pending, r.a, s, r.toolbar_book(), r.sheet() != null);
            },
            .searching => |c| try r.paged(c.ended()),
            .going => |c| try r.paged(c.ended()),
            .pause => |c| try r.paused(c.ended()),
            .offer => |c| if (try r.outside.offered(r.a, c.ended())) |at| try r.to_place(at),
        }
        return r.after();
    }

    /// The PIN of a hidden book typed: its page, drawn afresh from the book, as the screen
    /// from before may be a lock's.
    fn pin_typed(r: *Reader) !void {
        assert(r.entry.hidden);
        try r.to_page(@intCast(r.s.current));
        try r.woken();
    }

    /// The page of syncs and downloads closed, having done `did`: the library told if a book
    /// of it changed, and the page back.
    fn sync_page_ended(r: *Reader, did: sync_page.Did) !void {
        r.invariants();
        if (did.changed) r.listing_changed = true;
        try r.to_page(@intCast(r.s.current));
        assert(r.view == .page);
    }

    /// After search or Go To: the page chosen, or the toolbar back.
    fn paged(r: *Reader, ending: screen.Ending(u32)) !void {
        r.invariants();
        assert(r.view == .toolbar);
        switch (ending) {
            .done => |target| {
                assert(target < r.s.paging.pages.len);
                try r.to_page(target);
            },
            .closed, .interrupted => try r.draw_toolbar(),
        }
    }

    /// Opens `child`, kept in `over`, over the book as the handler ends.
    fn open_child(r: *Reader, over: Over) void {
        assert(over != .none);
        assert(r.over == .none);
        r.over = over;
        r.open_placed();
    }

    /// Opens the child already in `over`, made there in place, as the handler ends.
    fn open_placed(r: *Reader) void {
        assert(r.over != .none);
        assert(r.opening == null);
        r.opening = switch (r.over) {
            inline else => |*c| if (@TypeOf(c.*) == void) unreachable else c.frame(),
        };
    }

    /// Opens `f`, the screen `over`, over the book, as the handler ends.
    fn open_over(r: *Reader, over: Over, f: screen.Frame) void {
        assert(over != .none);
        assert(r.over == .none);
        assert(r.opening == null);
        r.over = over;
        r.opening = f;
    }

    /// After a handler: a screen it made opens over the book, whatever it is, with nothing
    /// drawn beside and the reading clock stopped till the book is back in front (`ready`).
    fn after(r: *Reader) screen.Step(Outcome) {
        if (r.opening) |f| {
            assert(r.over != .none);
            r.s.settle();
            r.s.pause_clock();
            r.opening = null;
            assert(r.s.pace.clock.stopped());
            assert(!r.s.drawing_beside());
            return .{ .push = f };
        }
        assert(r.over == .none);
        return r.ready();
    }

    /// The lock screen ended as the device woke. A page not put back, the device's own screensaver
    /// drawn over it, is drawn afresh; a hidden book's shows again only behind its PIN.
    fn unlocked(r: *Reader, put_back: bool) !void {
        assert(!r.a.input.panel.locked);
        if (put_back) assert(!r.entry.hidden);
        if (r.entry.hidden) {
            r.open_child(.{ .pin = .{ .screen = pin_screen.make(r.a) } });
            return;
        }
        if (!put_back) try r.to_page(@intCast(r.s.current));
        try r.woken();
    }

    /// Takes up reading after a wake: what sleeping cost noted, the status to be read again,
    /// and a new sitting begun. A page put back came back with its clock drawn afresh.
    fn woken(r: *Reader) !void {
        assert(!r.a.input.panel.locked);
        r.a.note_battery();
        r.status_stale = true;
        r.s.begin_sitting();
        if (r.view != .page) try r.show_status();
        assert(r.since_save == 0);
    }

    /// An action: what's the same in every view (locking, the clock's tick, leaving)
    /// here, and touches by the view they land on, each in a handler of its own.
    fn on_act(r: *Reader, action: input_mod.Action) !screen.Step(Outcome) {
        assert(r.s.current < r.s.paging.pages.len);
        assert(r.reading_started);
        if (!r.goes_on_beside(action)) r.s.settle();
        if (r.s.layout_pending() and view_rules.needs_all_pages(action, r.view, r.sheet(), r.s)) {
            try r.s.finish_layout();
            if (r.reading() and r.run == null) try r.s.show_footer();
        }
        switch (action) {
            .lock => return r.on_lock(),
            .tick => try r.on_tick_any(),
            .charger => r.status_stale = true,
            .computer, .stop => return r.finish(.quit),
            .unlock, .drag, .drag_end => {},
            .tap, .hold, .swipe, .page_key, .pull => {
                if (try r.on_touch(action)) |outcome| return r.finish(outcome);
            },
        }
        return r.after();
    }

    /// Whether `action` goes on while a page is drawn beside: a turn, which waits for it only to
    /// show that page, and the tick that takes it back. Anything else may use what it's lent.
    fn goes_on_beside(r: *Reader, action: input_mod.Action) bool {
        if (!r.reading() or r.run != null) return false;
        return switch (action) {
            .tick => r.draws_ahead(),
            .swipe, .page_key => true,
            .tap => |t| r.classify_tap(t.x, t.y) == .turn,
            .hold, .pull, .drag, .drag_end, .charger => false,
            .lock, .unlock, .computer, .stop => false,
        };
    }

    /// Ready for the next action, the book still in front: the scratch emptied, a jump
    /// saved, and the reading clock running only while the page alone is up.
    fn ready(r: *Reader) screen.Step(Outcome) {
        r.scratch_budget.reset(.keep);
        assert(r.s.current < r.s.paging.pages.len);
        r.save_after_jump();
        if (r.reading()) r.s.resume_clock() else r.s.pause_clock();
        return .stay;
    }

    /// Something went wrong reading the book, `why` by the error's name, which is only ever
    /// said: it closes, and the library says so.
    fn fail(r: *Reader, why: [:0]const u8) screen.Step(Outcome) {
        assert(why.len > 0);
        const outcome: Outcome = if (r.reading_started) .stopped else .failed;
        const what = if (outcome == .stopped) "book stopped" else "could not open book";
        log.info("{s}: {s}", .{ what, why });
        assert(r.data.len > 0);
        assert(r.s.paging.pages.len > 0);
        r.failed = why;
        r.opening = null;
        r.over = .none;
        return r.finish(outcome);
    }

    /// The book closes, wherever it had got to: running ended, its place and what's derived of
    /// it saved, and only then its memory let go of. After an error its pages may be gone.
    fn finish(r: *Reader, outcome: Outcome) screen.Step(Outcome) {
        assert(r.data.len > 0);
        r.s.settle();
        if (r.run != null) r.leave_running();
        if (r.reading_started) {
            const percent_by_pages: ?u32 = switch (outcome) {
                .library, .quit => r.s.percent(),
                .failed, .stopped => null,
            };
            r.place_saved = sess.save_progress(&r.read_so_far, r.s, percent_by_pages);
            sess.save_learned(r.s);
            r.leaving = .{
                .place = if (r.place_saved) r.outside.to_keep(r.s) else null,
                .restores_wifi = true,
                .sends = r.outside.book != null,
            };
        }
        r.s.save_derived(r.scratch);
        r.s.save_shown(r.scratch);
        r.release();
        assert(r.a.regions.book.empty());
        return .{ .done = outcome };
    }

    /// Lets go of what the book holds: the pictures kept by keys in its memory, its file,
    /// and then its memory, each budget's peak said in the log first.
    fn release(r: *Reader) void {
        const a = r.a;
        if (r.data.len > 0) file.unmap(r.data);
        r.data = &.{};
        a.pictures.clear(a.alloc);
        r.book_budget.report();
        a.regions.pages_budget.report();
        r.scratch_budget.report();
        a.regions.library_budget.report();
        a.app_budget.report();
        decoder_memory.report();
        r.scratch_budget.reset(.give_back);
        r.book_budget.reset(.give_back);
        a.regions.pages_budget.reset(.give_back);
        assert(a.regions.book.empty());
        assert(a.regions.scratch.empty());
    }

    /// What holds of an open book between actions: its first page shown, and the page
    /// up one of its pages, from its file, still mapped.
    fn invariants(r: *const Reader) void {
        assert(r.reading_started);
        assert(r.s.current < r.s.paging.pages.len);
        assert(r.data.len > 0);
        if (r.s.drawing_beside()) assert(r.reading());
        if (r.s.drawing_beside()) assert(r.s.ahead_pending());
    }

    /// The page alone is up: the reading clock runs, and the page's own corners count.
    fn reading(r: *const Reader) bool {
        return r.view == .page;
    }

    /// The Aa sheet's tab, while it's open.
    fn sheet(r: *const Reader) ?aa.Tab {
        return r.view.sheet(r.a.aa_kept.tab);
    }

    /// A jump (Go To, search, a chapter, the slider) is saved at once: turning page by
    /// page saves every few turns, but a jump may cross half the book.
    fn save_after_jump(r: *Reader) void {
        assert(r.s.current < r.s.paging.pages.len);
        const now: u32 = @intCast(r.s.current);
        const moved = if (now > r.last_place) now - r.last_place else r.last_place - now;
        if (moved > 1 and !r.s.layout_pending()) r.save();
        r.last_place = now;
        assert(r.last_place == r.s.current);
    }

    fn save(r: *Reader) void {
        assert(r.s.current < r.s.paging.pages.len);
        r.place_saved = sess.save_progress(&r.read_so_far, r.s, r.s.percent());
        r.since_save = 0;
        assert(r.s.pace.clock.stopped());
    }

    fn on_touch(r: *Reader, action: input_mod.Action) !?Outcome {
        assert(action != .tick);
        assert(action != .lock);
        return switch (r.view) {
            .page => r.on_page(action),
            .toolbar => r.on_toolbar(action),
            .highlight => r.on_highlight(action),
            .note => r.on_note(action),
        };
    }

    /// After the clock, battery or charger changed: wherever they show.
    fn show_status(r: *Reader) !void {
        r.invariants();
        switch (r.view) {
            .page => try r.a.update_clock(),
            .toolbar => try r.draw_toolbar(),
            .note, .highlight => {},
        }
    }

    /// Whether the pages either side of the one shown are being drawn ahead of a turn:
    /// while the page alone is up, not running, which draws its own.
    fn draws_ahead(r: *const Reader) bool {
        return r.reading() and r.run == null and r.s.ahead_pending();
    }

    /// Whether the status is to be read now: out of date, with the toolbar showing it.
    fn status_due(r: *const Reader) bool {
        return r.status_stale and r.view == .toolbar;
    }

    /// The status read again, just after the toolbar is shown, and the toolbar drawn
    /// again only if something changed.
    fn read_status(r: *Reader) !void {
        assert(r.status_due());
        r.status_stale = false;
        const fresh = platform.status.read(r.a.quick);
        if (fresh.same(&r.a.quick)) return;
        r.a.quick = fresh;
        try r.draw_toolbar();
        assert(!r.status_due());
    }

    /// After the whole book is laid out: the page count, where it shows.
    fn show_page_count(r: *Reader) !void {
        assert(!r.s.layout_pending());
        assert(r.s.current < r.s.paging.pages.len);
        switch (r.view) {
            .page => if (r.run == null) try r.s.show_footer(),
            .toolbar => try r.draw_toolbar(),
            .note, .highlight => {},
        }
    }

    /// What the toolbar shows of the book: its title, and whether running is on.
    fn toolbar_book(r: *const Reader) controls.Book {
        return .{ .title = r.entry.title, .running = r.run != null };
    }

    fn draw_toolbar(r: *Reader) !void {
        assert(r.view == .toolbar);
        assert(r.s.current < r.s.paging.pages.len);
        try controls.draw_toolbar(r.a, r.s, r.toolbar_book(), r.sheet() != null);
    }

    /// Back to the page alone, at the page holding `at`, every page laid out first.
    fn to_place(r: *Reader, at: book_model.Pos) !void {
        assert(at.para < r.s.paragraphs.len);
        try r.s.finish_layout();
        const pages = r.s.paging.pages;
        const target: u32 = @intCast(book_model.page_containing(pages, at.para, at.byte));
        try r.to_page(target);
    }

    /// Back to the page alone, at `target`, from whatever was over it.
    fn to_page(r: *Reader, target: u32) !void {
        assert(target < r.s.paging.pages.len);
        r.view = .page;
        try r.s.show(target, .jump, null, true);
        assert(r.s.current == target);
        assert(r.reading());
    }

    /// The lock screen over the book, once all that a lock may lose is saved: anything after it
    /// may end noface. A hidden book's page isn't put back: its PIN is asked for first.
    fn on_lock(r: *Reader) screen.Step(Outcome) {
        if (r.run) |*run| {
            run.shown_us = null;
            run.release_awake();
        }
        r.save();
        sess.save_learned(r.s);
        r.s.save_derived(r.scratch);
        assert(r.since_save == 0);
        if (r.place_saved) r.outside.keep(r.s);
        r.a.wifi_pause.locked(now_us());
        r.pause_wifi();
        const options: lock.Options = .{
            .restore = !r.entry.hidden,
            .page_clock = r.view == .page,
        };
        r.open_child(.{ .lock = .{ .screen = lock.make(r.a, r.entry, options) } });
        return r.after();
    }

    /// What a tick does: reads the status or draws a page ahead when that's due, and else
    /// lays out more of a first open, or does what the time makes due.
    fn on_tick_any(r: *Reader) !void {
        r.invariants();
        if (r.status_due()) try r.read_status();
        if (r.draws_ahead()) {
            r.s.step_ahead();
            return;
        }
        assert(!r.s.drawing_beside());
        if (r.s.layout_pending()) {
            if (try r.s.layout_step()) try r.show_page_count();
            if (r.run != null and r.reading()) try r.tick_running();
            return;
        }
        const now_s = unix_time();
        try r.on_time(now_s);
    }

    /// What the time makes due at `now_s`, read once for all of it, as the wall clock can
    /// step either way between two readings.
    fn on_time(r: *Reader, now_s: u64) !void {
        assert(!r.s.layout_pending());
        const a = r.a;
        const minute = now_s / std.time.s_per_min;
        if (minute != r.battery_minute) r.note_minute(now_s);
        assert(r.battery_minute == minute);
        if (!r.reading()) return;
        if (r.run != null) try r.tick_running();
        r.pause_wifi();
        if (minute != a.clock_minute) try a.update_clock_at(now_s);
    }

    /// Notes the battery, once a minute, and reads the clock's offset from UTC again, so a
    /// long read across a change of it keeps to local time.
    fn note_minute(r: *Reader, now_s: u64) void {
        assert(r.reading_started);
        const a = r.a;
        r.battery_minute = now_s / std.time.s_per_min;
        a.note_battery();
        a.quick = platform.status.read_offset(a.quick, now_s);
    }

    /// Turns Wi-Fi off when the pause is due (model/wifi_pause.zig): a couple of minutes
    /// into the book, looked at while the page alone is up, and as the device locks.
    fn pause_wifi(r: *Reader) void {
        assert(r.reading_started);
        assert(r.a.wifi_note.len > 0);
        const policy = &r.a.wifi_pause;
        const downloading = policy.due(now_us()) orelse return;
        const waits: wifi_pause.Waits = .{
            .check_us = platform.wifi_saver.check_us,
            .retry_us = wifi_pause.retry_us,
        };
        const outcome = platform.wifi_saver.pause(&r.a.wifi_note, downloading);
        policy.settle(outcome, now_us(), waits);
    }

    fn on_page(r: *Reader, action: input_mod.Action) !?Outcome {
        r.invariants();
        assert(r.view == .page);
        if (r.run != null) {
            try r.on_running_page(action);
            return null;
        }
        switch (action) {
            .tap => |t| try r.tap_page(t.x, t.y, t.touch()),
            .hold => |h| try r.hold_page(h.x, h.y),
            .swipe => |swipe| try r.turn_by(swipe.direction, swipe.touch()),
            .page_key => |key| try r.turn_by(key.direction, key.touch()),
            .pull => {
                const page = try r.s.lend_current();
                r.open_child(.{ .panel = .{ .screen = panel.open(.book, r.a, page) } });
            },
            .drag, .drag_end, .tick, .charger, .lock, .unlock, .computer, .stop => {
                unreachable;
            },
        }
        return null;
    }

    /// While running every touch is a tap: one held long, or a swipe, is a hand mid-stride,
    /// and a swipe or a page key taps the edge it goes to. A pull does nothing.
    fn on_running_page(r: *Reader, action: input_mod.Action) !void {
        assert(r.run != null);
        switch (action) {
            .tap => |t| try r.tap_running(t.x, t.y, t.touch()),
            .hold => |h| try r.tap_running(h.x, h.y, .{ .touched_us = now_us() }),
            .swipe => |swipe| try r.tap_edge(swipe.direction, swipe.us),
            .page_key => |key| try r.tap_edge(key.direction, key.us),
            .pull => {},
            .drag, .drag_end, .tick, .charger, .lock, .unlock, .computer, .stop => unreachable,
        }
    }

    /// A tap while running halfway down the edge that `direction` goes to, touched at `us`.
    fn tap_edge(r: *Reader, direction: i32, us: u64) !void {
        assert(direction != 0);
        const eink = r.a.display.screen;
        const right: i32 = @intCast(eink.width - 1);
        const x: i32 = if (direction > 0) right else 0;
        try r.tap_running(x, @intCast(eink.height / 2), .{ .touched_us = us });
    }

    fn tap_page(r: *Reader, x: i32, y: i32, touch: input_mod.Touch) !void {
        r.invariants();
        assert(r.view == .page);
        switch (r.classify_tap(x, y)) {
            .back => if (r.s.back_page()) |back| try r.s.show(back, .jump, touch, false),
            .highlight => |id| try r.select_highlight(id),
            .reference => |target| {
                r.view = .note;
                try r.footnote.open(r.a, r.s, target);
            },
            .toolbar => try r.open_toolbar(),
            .turn => |direction| try r.turn_by(direction, touch),
        }
    }

    /// What a tap at `x`,`y` on the page alone lands on, what the page shows over it first:
    /// asked of a tap, and of those waiting behind a turn (`Turns`).
    fn classify_tap(r: *Reader, x: i32, y: i32) PageTap {
        assert(r.view == .page);
        if (r.s.on_back(x, y)) return .back;
        if (r.highlight_at(x, y)) |id| return .{ .highlight = id };
        if (r.s.reference_at(x, y)) |target| return .{ .reference = target };
        if (y < touch_zones.top_zone) return .toolbar;
        const direction = touch_zones.turn_direction(x, r.a.input.panel.width);
        assert(direction == 1 or direction == -1);
        return .{ .turn = direction };
    }

    /// Holding a picture shows it whole, where no word is on it; holding a highlight
    /// selects it; holding a word looks it up, and dragging from it highlights.
    fn hold_page(r: *Reader, x: i32, y: i32) !void {
        r.invariants();
        assert(r.view == .page);
        const a = r.a;
        const held_picture = try r.s.picture_at(x, y);
        const on_word = selection.word_under(r.s.page_words(), x, y) != null;
        if (held_picture != null and !on_word) {
            const img = held_picture.?;
            a.input.panel.end_drag();
            const f = try picture_view.begin(&r.picture, a, img) orelse return;
            return r.open_over(.picture, f);
        }
        if (r.highlight_at(x, y)) |id| {
            a.input.panel.end_drag();
            return r.select_highlight(id);
        }
        const f = try hl.select_from_hold(&r.selecting, a, r.s, x, y) orelse return;
        r.open_over(.selecting, f);
    }

    /// The hold lifted: a word held still is looked up, words dragged over highlighted.
    fn held_ended(r: *Reader) !void {
        assert(r.view == .page);
        const a = r.a;
        const held = try hl.hold_ended(&r.selecting, a, r.s) orelse return;
        r.held = held;
        const held_still = held.head == held.fixed;
        if (held_still) {
            const words = r.s.page_words();
            assert(held.fixed < words.len);
            r.over = .{ .define = .{ .screen = undefined } };
            try define.begin(&r.over.define.screen, a, r.s, words[held.fixed], r.lang);
            return r.open_placed();
        }
        try r.highlight_held();
    }

    /// The words held, highlighted, and the highlight selected.
    fn highlight_held(r: *Reader) !void {
        const held = r.held;
        assert(held.fixed < r.s.page_words().len);
        assert(r.view == .page);
        const id = try hl.new_highlight(r.a, r.s, r.alloc, held.fixed, held.head);
        if (id) |selected| try r.select_highlight(selected);
    }

    /// The definition closed: Highlight pressed, or the word's underline taken off.
    fn defined(r: *Reader, ending: screen.Ending(define.Choice)) !void {
        assert(r.view == .page);
        const choice: define.Choice = switch (ending) {
            .done => |choice| choice,
            .closed, .interrupted => .close,
        };
        if (choice == .highlight) return r.highlight_held();
        _ = try hl.show_page(r.a, r.s, null);
        assert(choice == .close);
    }

    fn highlight_at(r: *Reader, x: i32, y: i32) ?[]const u8 {
        assert(r.view == .page);
        assert(r.s.current < r.s.paging.pages.len);
        const word = selection.word_under(r.s.page_words(), x, y) orelse return null;
        return highlights.at_word(r.s.notes.highlights.items, word);
    }

    /// Turns a page on (1) or back (-1), with the turns waiting behind it (input.zig `take_turn`),
    /// stopping at either end. Turns that, summed, run on past the last page finish the book.
    fn turn_by(r: *Reader, direction: i32, touched: input_mod.Touch) !void {
        assert(r.view == .page);
        assert(direction == 1 or direction == -1);
        const s = r.s;
        const turn = try r.a.input.take_turn(Turns.Error, Turns.of(r), direction, s.current);
        if (turn.to) |target| {
            try s.show(target, .turn, touched, false);
            r.since_save += 1;
            if (r.since_save >= save_every) r.save();
            assert(r.since_save < save_every);
        }
        if (turn.past_last) r.finish_book();
        assert(!turn.past_last or s.current + 1 == s.paging.pages.len);
    }

    /// The book read or run to its end: marked read, where the menu offers that, and said
    /// over the page. One read already, or whose mark nothing would keep, stays as it is.
    fn finish_book(r: *Reader) void {
        assert(r.view == .page);
        if (r.read_so_far.is_read()) return;
        if (!book_sheet.is_offered(.mark_read, r.entry, platform.offers)) return;
        const place: book_actions.Place = .{ .open = r.s };
        const marked = book_actions.mark_read(r.a, r.entry, &r.read_so_far, true, place);
        assert(r.read_so_far.is_read() == marked);
        app.show_notice(r.a, if (marked) "Marked as read." else book_actions.not_marked_notice);
    }

    /// Running on: the book a phrase at a time from the reader's place, at once, and
    /// the device kept awake.
    fn start_running(r: *Reader) !void {
        assert(r.run == null);
        const a = r.a;
        r.run = .begin(a, r.s, now_us());
        r.view = .page;
        a.input.apply(r.setting(), false);
        try r.run.?.show_all(a, r.s, r.s.anchor, now_us());
        r.run.?.sync_awake();
        assert(r.reading());
    }

    /// Running off: the page holding the last phrase, as the reader left it.
    fn stop_running(r: *Reader) !void {
        assert(r.run != null);
        r.leave_running();
        assert(r.run == null);
        r.a.input.apply(r.setting(), false);
        try r.to_page(r.s.current);
        assert(r.reading());
    }

    /// Running's state let go of: the pace saved, and the device free to sleep.
    fn leave_running(r: *Reader) void {
        r.run.?.end(r.a, r.s);
        r.run = null;
        assert(r.s.pace.learns_speed);
    }

    /// The phrase's timer: the next phrase when it's up, the reader's place following.
    fn tick_running(r: *Reader) !void {
        assert(r.reading());
        const run = &r.run.?;
        if (try run.tick(r.a, r.s, now_us())) |at| try r.phrase_moved(at);
        r.run.?.sync_awake();
    }

    /// Follows what running moved to: the reader's place at the phrase now on screen, saved every
    /// few pages. Moved on past the last phrase, the book is finished, said over what's shown.
    fn phrase_moved(r: *Reader, at: book_model.Pos) !void {
        assert(r.reading());
        const run = &r.run.?;
        r.since_save += try r.s.follow(at);
        if (r.since_save >= save_every) r.save();
        assert(r.since_save < save_every);
        try run.show_moved(r.a, r.s);
        if (!run.can_go_on()) r.finish_book();
    }

    /// A tap while running (run_mode.Run.tap): the card it asked for opened, or the
    /// reader's place following the phrase it brought up.
    fn tap_running(r: *Reader, x: i32, y: i32, touch: run_mode.Touch) !void {
        assert(r.reading());
        const run = &r.run.?;
        switch (try run.tap(r.a, r.s, x, y, touch, now_us())) {
            .nothing => {},
            .card => return r.pause_running(),
            .moved => |at| try r.phrase_moved(at),
        }
        run.sync_awake();
    }

    /// The pause card over the page: the phrases stop, as by the pause button, for the
    /// device to sleep, and Resume carries on from there.
    fn pause_running(r: *Reader) !void {
        assert(r.reading());
        const a = r.a;
        const run = &r.run.?;
        if (!run.stopped()) try run.pause_or_resume(a, r.s, now_us());
        r.run.?.sync_awake();
        const c = try r.pause.open(a, r.alloc, run.minutes(now_us()));
        r.open_child(.{ .pause = .{ .screen = c } });
    }

    /// The pause card closed: running on, a stop by the pause button ended too, the text settings
    /// opened over the whole page, or running off. Closed with no choice, it stays stopped.
    fn paused(r: *Reader, ending: screen.Ending(u32)) !void {
        assert(r.view == .page);
        assert(r.run != null);
        const a = r.a;
        const run = &r.run.?;
        const choice = try r.pause.closed(a, ending) orelse {
            assert(run.stopped());
            return;
        };
        switch (choice) {
            .resume_running => {
                if (run.stopped()) try run.pause_or_resume(a, r.s, now_us());
                r.run.?.sync_awake();
            },
            .text_settings => {
                run.shown_us = null;
                run.stopped_at = null;
                r.view = .{ .toolbar = .{ .sheet_open = true } };
                a.input.apply(r.setting(), false);
                try r.draw_toolbar();
            },
            .stop => try r.stop_running(),
        }
    }

    /// Drawn with the last status at once, taking its own touches from before it shows, and
    /// again just after if the status, read then, has changed: its first taps never wait.
    fn open_toolbar(r: *Reader) !void {
        r.invariants();
        assert(r.view == .page);
        r.view = .{ .toolbar = .{} };
        r.a.input.apply(r.setting(), false);
        try r.draw_toolbar();
        r.status_stale = true;
        assert(r.status_due());
    }

    fn on_toolbar(r: *Reader, action: input_mod.Action) !?Outcome {
        r.invariants();
        assert(r.view == .toolbar);
        const t = switch (action) {
            .tap => |t| t,
            .hold, .swipe, .page_key, .pull => return null,
            .drag, .drag_end, .tick, .charger, .lock, .unlock, .computer, .stop => {
                unreachable;
            },
        };
        const a = r.a;
        const s = r.s;
        switch (toolbar.hit(t.x, t.y, r.sheet())) {
            .stay => {},
            .home => return .library,
            .close => {
                try controls.close_toolbar(a, s);
                r.view = .page;
            },
            .text => {
                const opening = r.sheet() == null;
                r.view = .{ .toolbar = .{ .sheet_open = opening } };
                try r.draw_toolbar();
            },
            .more => {
                r.over = .{ .menu = .{ .screen = undefined } };
                try more.begin(&r.over.menu.screen, a, s, r.entry, &r.read_so_far);
                r.open_placed();
            },
            .search => {
                const searching = search.make(a, s, &r.query, r.scratch);
                r.open_child(.{ .searching = .{ .screen = searching } });
            },
            .goto => {
                const going = try goto.make(a, s, r.scratch, s.chapters);
                r.open_child(.{ .going = .{ .screen = going } });
            },
            .bookmark => {
                try bookmark.toggle(a, s, r.alloc);
                try r.draw_toolbar();
            },
            .chapter_prev, .chapter_next => |direction| {
                try r.skip_chapter(direction == .chapter_next);
            },
            .scrub => r.open_over(.controls, try controls.drag_scrub(&r.pending, a, s, t.x)),
            .sheet => {
                switch (try controls.tap_sheet(&r.pending, a, s, r.toolbar_book(), t.x, t.y)) {
                    .done => {},
                    .opened => |opened| r.open_over(.controls, opened),
                    .running => if (r.run == null) try r.start_running() else try r.stop_running(),
                }
            },
        }
        return null;
    }

    /// Skips to the next chapter, or the one before; the page stays with none that way. The
    /// toolbar is drawn either way: laying the book out for it may have found its count.
    fn skip_chapter(r: *Reader, on: bool) !void {
        assert(r.view == .toolbar);
        if (r.s.chapter_skip(on)) |page| r.s.set_page(page, .jump);
        try r.draw_toolbar();
    }

    fn select_highlight(r: *Reader, id: []const u8) !void {
        assert(r.view == .page);
        r.view = .{ .highlight = .{ .id = id } };
        try r.show_highlight_page();
    }

    fn unselect_highlight(r: *Reader) !void {
        assert(r.view == .highlight);
        r.view = .page;
        try r.show_highlight_page();
    }

    /// The page, with the highlight view's highlight selected, and where its Delete
    /// bubble went.
    fn show_highlight_page(r: *Reader) !void {
        r.invariants();
        switch (r.view) {
            .highlight => |*h| h.delete_top = try hl.show_page(r.a, r.s, h.id),
            .page, .toolbar, .note => _ = try hl.show_page(r.a, r.s, null),
        }
    }

    /// Delete in its bubble, or a handle dragged to change it; any other tap lets go.
    fn on_highlight(r: *Reader, action: input_mod.Action) !?Outcome {
        assert(r.view == .highlight);
        const t = switch (action) {
            .tap => |t| t,
            .hold, .swipe, .page_key, .pull => return null,
            .drag, .drag_end, .tick, .charger, .lock, .unlock, .computer, .stop => {
                unreachable;
            },
        };
        const a = r.a;
        const id = r.view.highlight.id;
        if (r.view.highlight.delete_top) |top| {
            if (hl.in_delete_bubble(a, top, t.x, t.y)) {
                try hl.remove_highlight(a, r.s, r.alloc, id);
                try r.unselect_highlight();
                return null;
            }
        }
        const words = r.s.page_words();
        if (highlights.word_range(words, r.s.notes.highlights.items, id)) |range| {
            assert(range.lo <= range.hi);
            const chosen = words[range.lo .. range.hi + 1];
            const grab_start = selection.near_handle(selection.start_handle(chosen), t.x, t.y);
            const grab_end = selection.near_handle(selection.end_handle(chosen), t.x, t.y);
            if (grab_start or grab_end) {
                const f = try hl.extend_highlight(&r.selecting, a, r.s, id, grab_start);
                if (f) |opened| {
                    r.open_over(.extending, opened);
                    return null;
                }
                try r.show_highlight_page();
                return null;
            }
        }
        try r.unselect_highlight();
        return null;
    }

    /// A tap on the panel shows the note's next part, if it has one; anywhere else closes it.
    fn on_note(r: *Reader, action: input_mod.Action) !?Outcome {
        assert(r.view == .note);
        const t = switch (action) {
            .tap => |t| t,
            .hold, .swipe, .page_key, .pull => return null,
            .drag, .drag_end, .tick, .charger, .lock, .unlock, .computer, .stop => {
                unreachable;
            },
        };
        if (try r.footnote.tap(r.a, r.s, t.y)) return null;
        r.view = .page;
        try r.footnote.close(r.a, r.s);
        assert(r.reading());
        return null;
    }
};
