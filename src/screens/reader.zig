//! Reading a book: page turns, and routing taps to the toolbar, panel, notes and highlights.
const std = @import("std");
const assert = std.debug.assert;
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
const goto = @import("reader/goto.zig");
const more = @import("reader/more.zig");
const book_actions = @import("book_actions.zig");
const picture_view = @import("reader/picture.zig");
const NotePath = @import("../sys/wifi_note.zig").NotePath;
const wifi_pause = @import("../model/wifi_pause.zig");
const paginate = @import("reader/paginate.zig");
const search = @import("reader/search.zig");
const bookmark = @import("reader/bookmark.zig");
const panel = @import("panel.zig");
const lock = @import("lock.zig");
const screen = @import("screen.zig");
const sess = @import("reader/session.zig");
const book_open = @import("reader/book_open.zig");
const pdf_view = @import("reader/pdf_view.zig");
const fixed_store_mod = @import("reader/fixed_store.zig");
const page_ink_model = @import("../model/page_ink.zig");
const crop = @import("../render/crop.zig");
const pdf_document = @import("../pdf/document.zig");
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

const save_every = 10;

const clock_check_us = 10 * std.time.us_per_s;

/// Wi-Fi that couldn't go off yet (a download, Bluetooth) is tried again this often.
const wifi_retry_us = 60 * std.time.us_per_s;

/// While a first open is laid out in idle moments, the loop ticks this often.
const layout_tick_us = std.time.us_per_ms;

comptime {
    assert(save_every > 1);
    // Laying out ticks far more often than the clock, so the book is ready soon
    assert(layout_tick_us < clock_check_us);
    assert(clock_check_us < wifi_retry_us);
}

/// What's left of closing a book once the library is back: its place kept outside
/// noface, Wi-Fi back on, and the sync asked for, in that order. Done just after the
/// library is shown, or at once when noface leaves, so the library never waits for it.
/// It borrows nothing of the book's, whose memory has been let go of by then.
pub const Leaving = struct {
    place: ?outside_place.Kept = null,
    restores_wifi: bool = false, // Read in: Wi-Fi may have been paused meanwhile
    sends: bool = false, // The device's own place was asked for, so it's told of noface's

    /// Done, Wi-Fi put back by the note at `wifi_note`, the app's.
    pub fn finish(l: *const Leaving, wifi_note: *const NotePath) void {
        if (l.place) |*kept| kept.keep();
        // Leaving the book, Wi-Fi comes back
        if (l.restores_wifi) platform.wifi_saver.restore(wifi_note);
        if (l.sends) outside_place.send(); // With Wi-Fi back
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
    r.leaving.finish(&r.a.wifi_note); // No library to come back to: at once
    // A book takes the lock and leaving, so it only ever ends itself
    assert(ending == .done);
    assert(a.regions.book.empty()); // Closing, it let go of its memory
    if (ending.done == .failed or ending.done == .stopped) return error.BookFailed;
    return r.read_so_far;
}

/// Opens `entry` in `r`, where it stays while it's read (`screen.open`): parses it,
/// finds its pages and the place to open at, and reads its notes. Its first page is
/// shown as it opens; it ends when the reader leaves the book, or noface leaves.
/// `password` opens a PDF locked with one: used as it opens, never kept.
pub fn open(r: *Reader, a: *app.App, entry: *const catalog.Entry, password: []const u8) !void {
    // Only one book is open at a time, so its regions start empty
    assert(a.regions.book.empty());
    assert(a.regions.scratch.empty());
    // Never in use beside the library's scratch, as setup.zig counts them
    assert(a.regions.library_scratch.empty());
    // Their peaks this book's own, as its close reports them
    a.regions.book.restart_peak();
    a.regions.scratch.restart_peak();
    a.regions.pages_budget.restart();
    r.* = .{
        .a = a,
        .entry = entry,
        .read_so_far = .of(entry.*),
        // The open book: parsed text, pages, highlights. An arena, as its region hands
        // out one block after another: all emptied together on close.
        .book_budget = .{
            .name = "book",
            .region = &a.regions.book,
            .limit = a.regions.book.bytes.len,
        },
        // What one action needs, like a Go To list or search results. Emptied after each.
        .scratch_budget = .{
            .name = "scratch",
            .region = &a.regions.scratch,
            .limit = a.regions.scratch.bytes.len,
        },
    };
    r.alloc = r.book_budget.allocator();
    r.scratch = r.scratch_budget.allocator();
    errdefer r.release();
    // The page under a selection: memory only once a word is first held
    const pixels: u32 = @intCast(a.display.screen.pixels.len);
    r.selecting.clean = try r.book_budget.untouched(u8, pixels);
    try open_book(r, password);
    assert(r.start < r.s.pages.len);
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
    std.debug.print("outside place: {s}{s}\n", .{ @tagName(outside), offered });
    std.debug.print("open {s}: {d} pages, parsed in {d} ms, {s} in {d} ms\n", .{
        entry.title,
        opened.pages.len,
        parse_us / std.time.us_per_ms,
        @tagName(opened.source),
        pages_us / std.time.us_per_ms,
    });
}

/// A book laid out by its file opened for drawing in the book's memory, its pages'
/// ink `ink` as their text lays it out and its pages as saved measured, `measured`,
/// through `document`, the document its pages were found in as it opened (book_open.zig).
fn open_view(
    r: *Reader,
    document: ?pdf_document.Document,
    ink: []const ?page_ink_model.Shape,
    measured: []const ?crop.Measured,
) !*pdf_view.View {
    assert(r.data.len > 0);
    assert(measured.len == 0 or measured.len == ink.len);
    // A book laid out by its file opens with its document (book_open.zig `parse`)
    const doc = document orelse unreachable;
    const a = r.a;
    const view = try r.alloc.create(pdf_view.View);
    const pages = &a.regions.pages_budget;
    const info = a.body.info;
    view.* = try pdf_view.View.open(r.alloc, doc, info, ink, measured, pages);
    return view;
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
    r.fixed_store = parsed.store;
    r.page_ink = book.page_ink;
    // Laid out with the book's language's hyphenation, made once for the App and kept
    // for the next book of that language, but the open book's to lay out with
    const book_text: paginate.Text = .{
        .paragraphs = book.paragraphs,
        .hyphenator = a.languages.hyphenator(a.alloc, parsed.lang),
    };
    const t1 = now_us();
    // Files 0.2.0 named by the file name, the library not yet having moved them: not
    // settled, the book's own are never written this opening
    const adopted = state.adopt_by_name(state_path, entry.path);
    if (adopted.unsettled.count() > 0) std.debug.print("open: 0.2.0's files not settled\n", .{});
    // Kept in the reader, as the session points to it while it lays out
    r.progress = null;
    // Asked once, before the place to open at is chosen
    const outside = outside_place.look(entry, book_text.paragraphs);
    const opened = try book_open.find_pages(a, r.alloc, entry, book_text, .{
        .book_print = parsed.print,
        .state_path = state_path,
        .adopted = adopted,
        .progress = &r.progress,
        .outside = outside.answer,
        .fixed = book.fixed_layout,
    });
    r.outside = .{ .book = outside.book, .offer = opened.offer };
    log_open(entry, outside.answer, &opened, t1 - t0, now_us() - t1);
    assert(opened.start < opened.pages.len);
    r.session = .{
        .app = a,
        .paragraphs = book.paragraphs,
        .hyphenator = book_text.hyphenator,
        .pages = opened.pages,
        .words = opened.words,
        .current = opened.start,
        .anchor = opened.pages[opened.start],
        .chapters = book.chapters,
        .clock = .{ .seconds_read = opened.seconds_read },
        .pages_path = opened.pages_path,
        .book_print = parsed.print,
        .back = .{ .place = opened.back, .turns_since_jump = opened.back_turns },
        .place = opened.place,
        .saved = opened.saved,
        .unsaved = opened.unsaved,
    };
    if (r.progress) |*p| r.session.progress = p;
    if (book.fixed_layout) {
        r.session.fixed = try open_view(r, parsed.document, book.page_ink, parsed.measured);
    }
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

/// What a tap on the page alone lands on: what the page shows over it (the Back
/// button, a highlight, a note's mark), the top edge, which opens the toolbar, or else
/// the page, which turns it on or back by the side it's on (`Reader.classify_tap`).
const PageTap = union(enum) {
    back,
    highlight: []const u8, // Its id
    reference: u32, // The note it marks
    toolbar,
    turn: i32, // 1 on, -1 back
};

/// A book's page turns, as input.zig `take_turn` takes them.
const Turns = struct {
    fn of(r: *Reader) input_mod.Turns(anyerror) {
        return .{ .context = r, .turn_of = turn_of, .last_page = last_page };
    }

    /// Which way a turn waiting behind the one being made goes: a tap that turns, or a
    /// swipe, which turns as a tap does, so a burst of either, or both, jumps once.
    /// Null for anything else, handled after the jump.
    fn turn_of(context: *anyopaque, action: input_mod.Action) ?i32 {
        const r: *Reader = @ptrCast(@alignCast(context));
        assert(r.view == .page);
        assert(r.run == null); // Running takes its taps its own way, never summed
        return switch (action) {
            .tap => |tap| switch (r.classify_tap(tap.x, tap.y)) {
                .turn => |direction| direction,
                .back, .highlight, .reference, .toolbar => null,
            },
            .swipe => |swipe| swipe.direction,
            .hold, .pull, .drag, .drag_end, .tick, .charger => null,
            .lock, .unlock, .computer, .stop => null,
        };
    }

    /// The book's last page, laid out as far as `page` first on a first open, whose
    /// pages ahead may not be laid out yet.
    fn last_page(context: *anyopaque, page: u32) anyerror!u32 {
        const r: *Reader = @ptrCast(@alignCast(context));
        const s = r.s;
        if (page > s.current) try s.layout_until(page + 1);
        assert(s.pages.len > 0);
        return @intCast(s.pages.len - 1);
    }
};

/// An open book and what's on screen over it, a screen on the stack (screen.zig).
pub const Reader = struct {
    pub const Result = Outcome;
    /// Under what's opened over it, a book takes the lock and leaving itself.
    pub const takes = screen.Takes{ .lock = true, .leave = true };
    a: *app.App,
    entry: *const catalog.Entry, // The library's, read only
    /// How far the reader is: the open book's own, from its entry as it opened, and
    /// read off the closed reader by whoever opened it.
    read_so_far: catalog.Progress,
    book_budget: memory.Budget,
    scratch_budget: memory.Budget,
    alloc: std.mem.Allocator = undefined, // The book's, kept while it's open
    scratch: std.mem.Allocator = undefined, // One action's, emptied after it
    data: []const u8 = &.{}, // The book's file, mapped
    /// Where what a book laid out by its file was read to hold is saved, and how much
    /// of it is (reader/fixed_store.zig): null for any other book, or one never saved.
    fixed_store: ?fixed_store_mod.Store = null,
    /// A book laid out by its file: its pages' ink as their text lays it out, in the
    /// book's memory, saved with its text. None for any other book.
    page_ink: []const ?page_ink_model.Shape = &.{},
    path_buffer: [file.own_path_bytes_max]u8 = undefined,
    progress: ?paginate.Progressive = null, // A first open's layout, laid out in idle moments
    session: sess.Session = undefined,
    s: *sess.Session = undefined, // The session above
    lang: ?hyphen.Lang = null,
    start: u32 = 0, // The page it opens at
    reading_started: bool = false, // The first page shown, so its place is saved on leaving
    /// Whether the place's last save landed: the library says so as the book closes.
    place_saved: bool = true,
    /// What's left to do once the book has closed, for the library (`Leaving`).
    leaving: Leaving = .{},
    failed: ?anyerror = null, // The first page couldn't be shown
    view: View = .page,
    since_save: u32 = 0,
    last_place: u32 = 0,
    battery_minute: u64 = 0, // The battery is noted once a minute at most
    /// The status (battery, Wi-Fi, the panel's switches) may have changed since it was
    /// read: after waking or a charger. Only the toolbar shows it, so it's read just
    /// after the toolbar is shown (`screen.after_shown_us`), never before a draw.
    status_stale: bool = true,
    /// What's open over the book, if anything, with how it ended once it has; those
    /// that keep their state across openings (a picture, words being selected, Aa's
    /// controls) keep it in their own fields. `opening` is one a handler has just made,
    /// to open.
    over: Over = .none,
    opening: ?screen.Frame = null,
    held: hl.Held = undefined, // The words held, looked up while the definition is open
    pending: controls.Pending = .none, // The scrubber, an Aa slider, or a card from Aa
    selecting: hl.Selecting = .{}, // Words being selected, or a highlight's end dragged
    picture: picture_view.Viewer = undefined, // A picture held, shown whole
    footnote: note_view.Footnote = .{}, // The note in a panel, while the view is `.note`
    query: search_model.Query = .{}, // The last search, kept while the book is open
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
        menu: screen.Child(more.More),
        searching: screen.Child(search.Search),
        going: screen.Child(goto.GoTo),
        pause: screen.Child(card_screen.Card), // Running's card: resume, text, or stop
        offer: screen.Child(card_screen.Card), // Another device's later place, offered
        define: screen.Child(define.Define),
        panel: screen.Child(panel.Panel),
        controls,
        selecting,
        extending,
        picture,
    };

    /// The page the book opens at, its place saved as it opens.
    pub fn draw(r: *Reader, part: screen.Part) !void {
        assert(part == .all); // Its views draw themselves as they change
        assert(!r.reading_started);
        r.show_first() catch |err| {
            r.failed = err;
        };
    }

    fn show_first(r: *Reader) !void {
        assert(r.start < r.s.pages.len);
        try r.s.show(r.start, .jump, null, true);
        r.place_saved = sess.save_progress(&r.read_so_far, r.s, r.s.percent());
        // A first open's reading saved once the page is up, so it's never waited for;
        // pages measured later are saved as the book closes
        if (r.fixed_store) |store| if (store.measured == null) r.save_fixed();
        // Said as it opens, not only as it closes: read on, the reading isn't kept
        if (!r.place_saved) {
            app.show_notice(r.a, "This book's place can't be saved now.");
        }
        assert(r.s.current == r.start);
        r.reading_started = true;
        r.a.wifi_pause.book_opened(now_us());
    }

    pub fn on_open(r: *Reader) !screen.Step(Outcome) {
        if (r.failed) |err| return r.fail(err);
        assert(r.reading_started);
        assert(r.view == .page);
        if (r.outside.offer == null) return r.ready();
        // Read further on another device: asked over the first page, as stock asks
        const c = r.outside.open_offer(r.a, r.alloc, r.s) catch |err| return r.fail(err);
        r.open_child(.{ .offer = .{ .screen = c } });
        return r.after();
    }

    /// The input modes for the view on screen, and how often to tick: often while a
    /// first open is still laid out in idle moments, else for the clock.
    pub fn setting(r: *const Reader) input_modes.Scope {
        var tick_us: u64 = clock_check_us;
        // Running's phrases change, and its dial sweeps, on ticks: while they go on, or
        // to show the screen whole again; stopped, the clock's pace is enough
        if (r.run) |run| {
            if (r.reading() and (run.shown_us == null or !run.stopped())) {
                tick_us = run_mode.tick_us;
            }
        }
        if (r.s.layout_pending()) tick_us = layout_tick_us;
        if (r.status_due() or r.draws_ahead()) tick_us = screen.after_shown_us;
        // The Back button counts, where a resting thumb otherwise wouldn't
        const exempt = if (r.reading()) r.s.back_zone() else null;
        assert(tick_us > 0);
        const modes = view_rules.touches_for(r.view, r.run != null);
        return .{ .modes = modes, .tick_us = tick_us, .grip_exempt = exempt };
    }

    pub fn on_tap(r: *Reader, t: screen.Tap) !screen.Step(Outcome) {
        assert(r.over == .none); // In front, nothing over it
        assert(r.opening == null);
        return r.on_act(.{ .tap = t }) catch |err| r.fail(err);
    }

    pub fn on_tick(r: *Reader) !screen.Step(Outcome) {
        assert(r.over == .none); // In front, nothing over it
        assert(r.opening == null);
        return r.on_act(.tick) catch |err| r.fail(err);
    }

    pub fn on_action(r: *Reader, action: input_mod.Action) !screen.Step(Outcome) {
        assert(r.over == .none); // In front, nothing over it
        assert(r.opening == null);
        return r.on_act(action) catch |err| r.fail(err);
    }

    /// Back in front, the screen over it ended.
    pub fn on_resume(r: *Reader) !screen.Step(Outcome) {
        assert(r.over != .none);
        assert(r.reading_started);
        const over = r.over;
        r.over = .none;
        return r.resumed(over) catch |err| r.fail(err);
    }

    /// What follows the screen `over` that has just ended.
    fn resumed(r: *Reader, over: Over) !screen.Step(Outcome) {
        const s = r.s;
        assert(r.over == .none); // Back in front
        assert(r.opening == null);
        switch (over) {
            .none => unreachable,
            // Leaving: what comes next takes the stop
            .lock => |c| if (c.ended() == .done) try r.woken(),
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
                // Leaving noface from it: the book closes as every other way out does
                if (try panel.ended(r.a, c.screen.background, c.ended())) return r.finish(.quit);
                try r.a.update_clock();
            },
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

    /// After search or Go To: the page chosen, or the toolbar back.
    fn paged(r: *Reader, ending: screen.Ending(u32)) !void {
        r.invariants();
        assert(r.view == .toolbar); // Search and Go To open from the toolbar
        switch (ending) {
            .done => |target| {
                assert(target < r.s.pages.len);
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
            // Every child's frame, from where it's kept; the rest keep their own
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

    /// After a handler: a screen it made opens over the book, else the book waits for
    /// the next action.
    fn after(r: *Reader) screen.Step(Outcome) {
        if (r.opening) |f| {
            assert(r.over != .none);
            r.opening = null;
            return .{ .push = f };
        }
        assert(r.over == .none);
        return r.ready();
    }

    fn woken(r: *Reader) !void {
        assert(!r.a.input.panel.locked);
        r.a.note_battery(); // What sleeping cost
        r.status_stale = true; // Hours may have passed: read once the toolbar shows
        r.s.begin_sitting(); // What was learned before sleeping goes into the time left
        // The page's clock came back with it (`lock.Options.page_clock`)
        if (r.view != .page) try r.show_status();
        assert(r.since_save == 0);
    }

    /// An action: what's the same in every view (locking, the clock's tick, leaving)
    /// here, and touches by the view they land on, each in a handler of its own.
    fn on_act(r: *Reader, action: input_mod.Action) !screen.Step(Outcome) {
        assert(r.s.current < r.s.pages.len);
        assert(r.reading_started);
        if (r.s.layout_pending() and view_rules.needs_all_pages(action, r.view, r.sheet(), r.s)) {
            try r.s.finish_layout();
            // The page's footer gains its count; anything else is about to be redrawn
            if (r.reading() and r.run == null) try r.s.show_footer();
        }
        switch (action) {
            .lock => return r.on_lock(),
            .tick => try r.on_tick_any(),
            // The bolt shows in the toolbar, read once it's shown
            .charger => r.status_stale = true,
            .computer, .stop => return r.finish(.quit),
            .unlock, .drag, .drag_end => {},
            .tap, .hold, .swipe, .pull => {
                if (try r.on_touch(action)) |outcome| return r.finish(outcome);
            },
        }
        return r.after();
    }

    /// Ready for the next action, the book still in front: what the last one left in
    /// scratch let go of, a jump saved, and the reading clock running only while the
    /// page alone is up.
    fn ready(r: *Reader) screen.Step(Outcome) {
        r.scratch_budget.reset(.keep);
        assert(r.s.current < r.s.pages.len);
        r.save_after_jump();
        if (r.reading()) r.s.resume_clock() else r.s.pause_clock();
        return .stay;
    }

    /// Something went wrong reading the book: it closes, and the library says so.
    fn fail(r: *Reader, err: anyerror) screen.Step(Outcome) {
        // Opened and read a while, or never shown: told apart in the log and the notice
        const outcome: Outcome = if (r.reading_started) .stopped else .failed;
        const what = if (outcome == .stopped) "book stopped" else "could not open book";
        std.debug.print("{s}: {s}\n", .{ what, @errorName(err) });
        // Still open: its file mapped and pages found, until `finish` lets go of them
        assert(r.data.len > 0);
        assert(r.s.pages.len > 0);
        r.failed = err;
        // Whatever a handler meant to open, it won't now
        r.opening = null;
        r.over = .none;
        return r.finish(outcome);
    }

    /// The book closes: its place saved, Wi-Fi back, and its memory let go of.
    fn finish(r: *Reader, outcome: Outcome) screen.Step(Outcome) {
        assert(r.data.len > 0); // Its file mapped until `release` lets go of it
        // Running ends with the book: its pace saved, and the device free to sleep
        if (r.run != null) r.leave_running();
        if (r.reading_started) {
            const percent: ?u32 = switch (outcome) {
                .library, .quit => r.s.percent(),
                // Its pages may be gone (a layout after a settings change failed partway),
                // so how far in it is goes by the words before its place
                .failed, .stopped => null,
            };
            r.place_saved = sess.save_progress(&r.read_so_far, r.s, percent);
            sess.save_learned(r.s);
            r.save_fixed(); // The pages measured since it opened
            // The rest once the library is back (`Leaving`): made now, from the text
            r.leaving = .{
                .place = if (r.place_saved) r.outside.to_keep(r.s) else null,
                .restores_wifi = true,
                .sends = r.outside.book != null,
            };
        }
        // Its pages, before the memory they're in is let go of
        r.s.save_pages(r.scratch);
        r.release();
        assert(r.a.regions.book.empty());
        return .{ .done = outcome };
    }

    /// Saves what a book laid out by its file was read to hold, its pages' text, ink
    /// and measures, when the saved file holds less: none yet, or fewer pages measured.
    fn save_fixed(r: *Reader) void {
        const store = if (r.fixed_store) |*s| s else return;
        const view = r.s.fixed orelse return;
        assert(r.page_ink.len == r.s.paragraphs.len);
        assert(view.measured.len == r.s.paragraphs.len);
        const stand_in = view.fonts.stand_in_drawn;
        const paragraphs = r.s.paragraphs;
        fixed_store_mod.save(store, r.scratch, paragraphs, r.page_ink, view.measured, stand_in);
    }

    /// Lets go of what the book holds: its file, its pictures and its memory.
    fn release(r: *Reader) void {
        const a = r.a;
        if (r.data.len > 0) file.unmap(r.data);
        r.data = &.{};
        a.pictures.clear(a.alloc); // Its keys point into this book's memory
        // Said as the book closes, what it holds still counted
        r.book_budget.report();
        a.regions.pages_budget.report();
        r.scratch_budget.report();
        a.regions.library_budget.report();
        a.app_budget.report();
        a.decoders_budget.report();
        // Emptied for the next book, the pages touched handed back
        r.scratch_budget.reset(.give_back);
        r.book_budget.reset(.give_back);
        a.regions.pages_budget.reset(.give_back); // The pages of layouts after settings changes
        assert(a.regions.book.empty());
        assert(a.regions.scratch.empty());
    }

    /// What holds of an open book between actions: its first page shown, and the page
    /// up one of its pages, from its file, still mapped.
    fn invariants(r: *const Reader) void {
        assert(r.reading_started);
        assert(r.s.current < r.s.pages.len);
        assert(r.data.len > 0);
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
        assert(r.s.current < r.s.pages.len);
        const now: u32 = @intCast(r.s.current);
        const moved = if (now > r.last_place) now - r.last_place else r.last_place - now;
        if (moved > 1 and !r.s.layout_pending()) r.save();
        r.last_place = now;
        assert(r.last_place == r.s.current);
    }

    fn save(r: *Reader) void {
        assert(r.s.current < r.s.pages.len);
        r.place_saved = sess.save_progress(&r.read_so_far, r.s, r.s.percent());
        r.since_save = 0;
        assert(r.s.clock.stopped()); // Saving stops the reading clock; the loop starts it
    }

    fn on_touch(r: *Reader, action: input_mod.Action) !?Outcome {
        // Only touches come here; the rest is the same in every view
        assert(action != .tick);
        assert(action != .lock);
        return switch (r.view) {
            .page => r.on_page(action),
            .toolbar => r.on_toolbar(action),
            .highlight => r.on_highlight(action),
            .note => r.on_note(action),
        };
    }

    // What's on screen, drawn again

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
        // Called once the layout is done, with the count known
        assert(r.s.progress == null);
        assert(r.s.current < r.s.pages.len);
        switch (r.view) {
            // Running shows phrases, not the page and its footer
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
        assert(r.s.current < r.s.pages.len);
        try controls.draw_toolbar(r.a, r.s, r.toolbar_book(), r.sheet() != null);
    }

    /// Back to the page alone, at the page holding `at`, every page laid out first.
    fn to_place(r: *Reader, at: book_model.Pos) !void {
        assert(at.para < r.s.paragraphs.len);
        try r.s.finish_layout();
        const target: u32 = @intCast(book_model.page_containing(r.s.pages, at.para, at.byte));
        try r.to_page(target); // Saved as the jump it is, in `ready`
    }

    /// Back to the page alone, at `target`, from whatever was over it.
    fn to_page(r: *Reader, target: u32) !void {
        assert(target < r.s.pages.len);
        r.view = .page;
        try r.s.show(target, .jump, null, true);
        assert(r.s.current == target);
        assert(r.reading());
    }

    // Actions in every view

    /// The lock screen over the book, the place saved first.
    fn on_lock(r: *Reader) screen.Step(Outcome) {
        r.s.pause_clock(); // Asleep isn't reading
        // Running shows its screen whole again once it's unlocked, and the device may
        // sleep under the lock: the tick after unlocking holds it awake again if it runs
        if (r.run) |*run| {
            run.shown_us = null;
            run.release_awake();
        }
        r.save(); // A lock is a natural stop, and anything after it may end noface
        sess.save_learned(r.s);
        r.s.save_pages(r.scratch); // Before the device may sleep or be switched off
        assert(r.since_save == 0);
        if (r.place_saved) r.outside.keep(r.s);
        // The page's clock is drawn afresh as it's put back, in the same refresh
        const options: lock.Options = .{ .page_clock = r.view == .page };
        r.open_child(.{ .lock = .{ .screen = lock.make(r.a, r.entry, options) } });
        return r.after();
    }

    fn on_tick_any(r: *Reader) !void {
        r.invariants();
        const a = r.a;
        if (r.status_due()) try r.read_status();
        if (r.draws_ahead()) {
            // A page either side drawn a tick at a time, so a touch waits for one at most
            r.s.step_ahead();
            return;
        }
        if (r.s.layout_pending()) { // A first open laid out a little more
            if (try r.s.layout_step()) try r.show_page_count();
            // Running goes on meanwhile: its pages are laid out ahead as it turns
            if (r.run != null and r.reading()) try r.tick_running();
            return;
        }
        const minute = unix_time() / std.time.s_per_min;
        if (minute != r.battery_minute) { // In every view
            r.battery_minute = minute;
            a.note_battery();
        }
        assert(r.battery_minute == minute);
        if (!r.reading()) return; // The rest only while the page alone is up
        if (r.run != null) try r.tick_running();
        r.pause_wifi();
        if (unix_time() / std.time.s_per_min != a.clock_minute) try a.update_clock();
    }

    /// A couple of minutes into the book, and again after a dictionary's download,
    /// Wi-Fi goes off (src/wifi_saver.zig).
    fn pause_wifi(r: *Reader) void {
        // Wi-Fi goes off only while the page alone is up
        assert(r.reading());
        const policy = &r.a.wifi_pause;
        const downloading = policy.due(now_us()) orelse return;
        const waits: wifi_pause.Waits = .{
            .check_us = platform.wifi_saver.check_us,
            .retry_us = wifi_retry_us,
        };
        const outcome = platform.wifi_saver.pause(&r.a.wifi_note, downloading);
        policy.settle(outcome, now_us(), waits);
    }

    // The page alone

    fn on_page(r: *Reader, action: input_mod.Action) !?Outcome {
        r.invariants();
        assert(r.view == .page);
        // Running: a press held long, a swipe, a pull, is a hand mid-stride, not a gesture
        if (r.run != null) {
            switch (action) {
                .tap => |t| {
                    try r.tap_running(t.x, t.y, t.touch());
                },
                .hold => |h| try r.tap_running(h.x, h.y, .{ .touched_us = now_us() }),
                .swipe => |swipe| {
                    const right: i32 = @intCast(r.a.display.screen.width - 1);
                    const x: i32 = if (swipe.direction > 0) right else 0;
                    const touch: run_mode.Touch = .{ .touched_us = swipe.us };
                    try r.tap_running(x, @intCast(r.a.display.screen.height / 2), touch);
                },
                .pull => {},
                .drag, .drag_end, .tick, .charger, .lock, .unlock, .computer, .stop => {
                    unreachable; // `on_touch` brings touches alone
                },
            }
            return null;
        }
        switch (action) {
            .tap => |t| try r.tap_page(t.x, t.y, t.touch()),
            .hold => |h| try r.hold_page(h.x, h.y),
            .swipe => |swipe| try r.turn_by(swipe.direction, swipe.touch()),
            .pull => {
                const page = try r.s.lend_current();
                r.open_child(.{ .panel = .{ .screen = panel.open(r.a, page) } });
            },
            .drag, .drag_end, .tick, .charger, .lock, .unlock, .computer, .stop => {
                unreachable; // `on_touch` brings touches alone
            },
        }
        return null;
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

    /// What a tap at `x`,`y` on the page alone lands on, what the page shows over it
    /// first: the one place a tap is told apart, for the tap itself and for those
    /// waiting behind a turn (`Turns`).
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

    /// Holding a picture shows it whole; holding a highlight selects it; holding a word
    /// looks it up; holding and dragging highlights.
    fn hold_page(r: *Reader, x: i32, y: i32) !void {
        r.invariants();
        assert(r.view == .page);
        const a = r.a;
        if (try r.s.picture_at(x, y)) |img| {
            a.input.panel.end_drag();
            r.s.pause_clock();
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
        if (held.head == held.fixed) { // Held without moving: look it up, highlight only if asked
            const words = r.s.page_words();
            assert(held.fixed < words.len);
            // Made in place: it points into itself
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

    /// The definition closed: the underline off, or Highlight pressed.
    fn defined(r: *Reader, ending: screen.Ending(define.Choice)) !void {
        assert(r.view == .page); // A word on the page was held
        const choice: define.Choice = switch (ending) {
            .done => |choice| choice,
            .closed, .interrupted => .close,
        };
        // Only Highlight goes on to highlight the word
        if (choice == .highlight) return r.highlight_held();
        _ = try hl.show_page(r.a, r.s, null); // Takes the underline off
        assert(choice == .close);
    }

    fn highlight_at(r: *Reader, x: i32, y: i32) ?[]const u8 {
        assert(r.view == .page);
        assert(r.s.current < r.s.pages.len);
        const word = selection.word_under(r.s.page_words(), x, y) orelse return null;
        return highlights.at_word(r.s.notes.highlights.items, word);
    }

    /// Turns a page on (1) or back (-1), with the turns waiting behind it (input.zig
    /// `take_turn`), stopping at either end, and saves the place every few turns.
    fn turn_by(r: *Reader, direction: i32, touched: input_mod.Touch) !void {
        assert(r.view == .page);
        assert(direction == 1 or direction == -1);
        const s = r.s;
        const taken = try r.a.input.take_turn(anyerror, Turns.of(r), direction, s.current);
        const target = taken orelse return;
        try s.show(target, .turn, touched, false);
        r.since_save += 1;
        if (r.since_save >= save_every) r.save();
        assert(r.since_save < save_every);
    }

    // Running mode (reader/run.zig)

    /// Running on: the book a phrase at a time from the reader's place, at once, and
    /// the device kept awake.
    fn start_running(r: *Reader) !void {
        assert(r.run == null);
        const a = r.a;
        r.run = .begin(a, r.s, now_us());
        r.view = .page; // Before the input's modes, which follow the view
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
        assert(r.s.learns_speed);
    }

    /// The phrase's timer: the next phrase when it's up, the reader's place following.
    fn tick_running(r: *Reader) !void {
        assert(r.reading());
        const run = &r.run.?;
        if (try run.tick(r.a, r.s, now_us())) |at| {
            try r.follow_phrase(at);
            try run.show_moved(r.a, r.s);
        }
        r.run.?.sync_awake(); // Shown whole again, or at the book's end, stopped
    }

    /// The reader's place at the phrase now on screen (Session.follow), saved every
    /// few pages, as turning saves it.
    fn follow_phrase(r: *Reader, at: book_model.Pos) !void {
        r.since_save += try r.s.follow(at);
        if (r.since_save >= save_every) r.save();
        assert(r.since_save < save_every);
    }

    /// A tap while running (run_mode.Run.tap): the card it asked for opened, or the
    /// reader's place following the phrase it brought up.
    fn tap_running(r: *Reader, x: i32, y: i32, touch: run_mode.Touch) !void {
        assert(r.reading());
        const run = &r.run.?;
        switch (try run.tap(r.a, r.s, x, y, touch, now_us())) {
            .nothing => {},
            .card => return r.pause_running(),
            .moved => |at| {
                try r.follow_phrase(at);
                try run.show_moved(r.a, r.s);
            },
        }
        run.sync_awake();
    }

    /// The pause card over the page: the phrase's timer stops, and the device may sleep.
    fn pause_running(r: *Reader) !void {
        assert(r.reading());
        const a = r.a;
        const run = &r.run.?;
        // Stopped while the card is up, as by the pause button, its footer saying so
        // under the card; Resume carries on from there
        if (!run.stopped()) try run.pause_or_resume(a, r.s, now_us());
        r.run.?.sync_awake(); // The card may stay up a while: the device may sleep meanwhile
        const c = try r.pause.open(a, r.alloc, run.minutes(now_us()));
        r.open_child(.{ .pause = .{ .screen = c } });
    }

    /// The pause card closed, the phrase screen back as it was: running on, the text
    /// settings open, or running off.
    fn paused(r: *Reader, ending: screen.Ending(u32)) !void {
        assert(r.view == .page);
        assert(r.run != null); // Only running opens the card
        const a = r.a;
        const run = &r.run.?;
        const choice = try r.pause.closed(a, ending) orelse {
            assert(run.stopped()); // The card stopped it as it opened, and it stays so
            return;
        };
        // Resuming carries on, a stop made by the pause button too
        switch (choice) {
            .resume_running => {
                if (run.stopped()) try run.pause_or_resume(a, r.s, now_us());
                r.run.?.sync_awake();
            },
            .text_settings => {
                // Shown whole again by the tick after the toolbar closes, going on
                run.shown_us = null;
                run.stopped_at = null;
                r.view = .{ .toolbar = .{ .sheet_open = true } };
                a.input.apply(r.setting(), false);
                // Over the book's page, shown whole: the phrase screen the card was
                // closed over isn't shown first, and none of it is left between the bars
                try r.draw_toolbar();
            },
            .stop => try r.stop_running(), // The page, shown whole
        }
    }

    // The toolbar, and its Aa sheet

    /// Drawn with the last status at once, then again if it has changed since.
    fn open_toolbar(r: *Reader) !void {
        r.invariants();
        assert(r.view == .page); // From a tap at the top of the page
        r.view = .{ .toolbar = .{} };
        // Its controls reach the bottom edge before the next touch arrives
        r.a.input.apply(r.setting(), false);
        try r.draw_toolbar();
        // Read just after it's shown, so its first taps aren't kept waiting
        r.status_stale = true;
        assert(r.status_due());
    }

    fn on_toolbar(r: *Reader, action: input_mod.Action) !?Outcome {
        r.invariants();
        assert(r.view == .toolbar);
        const t = switch (action) {
            .tap => |t| t,
            .hold, .swipe, .pull => return null,
            .drag, .drag_end, .tick, .charger, .lock, .unlock, .computer, .stop => {
                unreachable; // `on_touch` brings touches alone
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
                try r.draw_toolbar(); // Closing it, the page shows again under it
            },
            .more => {
                // Made in place: it points into itself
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
                const sections = try r.scratch.alloc(u32, s.pages.len);
                for (s.pages, sections) |p, *out| out.* = s.paragraphs[p.para].section;
                const forward = direction == .chapter_next;
                s.set_page(toolbar.chapter_target(sections, s.current, forward), .jump);
                try r.draw_toolbar();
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

    // A highlight, selected to change or delete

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
            .hold, .swipe, .pull => return null,
            .drag, .drag_end, .tick, .charger, .lock, .unlock, .computer, .stop => {
                unreachable; // `on_touch` brings touches alone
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

    // A note, in a panel over the page

    /// A tap on the panel shows the note's next part, if it has one; anywhere else closes it.
    fn on_note(r: *Reader, action: input_mod.Action) !?Outcome {
        assert(r.view == .note);
        const t = switch (action) {
            .tap => |t| t,
            .hold, .swipe, .pull => return null,
            .drag, .drag_end, .tick, .charger, .lock, .unlock, .computer, .stop => {
                unreachable; // `on_touch` brings touches alone
            },
        };
        if (try r.footnote.tap(r.a, r.s, t.y)) return null;
        r.view = .page;
        try r.footnote.close(r.a, r.s);
        assert(r.reading());
        return null;
    }
};
