//! The Sync & downloads page, opened by holding the quick panel's Sync tile: what's known of the
//! device's last sync, its sync services' last restart and the books coming (ui/sync_page.zig), and
//! a sync, its downloads retried or its services restarted, asked for. It says what the App and the
//! index know, read again as that moves on, and looks at what the device says while it's open.
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../app.zig");
const book_downloads = @import("../model/book_downloads.zig");
const catalog = @import("../model/catalog.zig");
const Health = sync_health.Health;
const sync_repair = @import("../model/sync_repair.zig");
const looks = @import("../model/looks.zig");
const sync_health = @import("../model/sync_health.zig");
const goto = @import("../ui/goto.zig");
const ui = @import("../ui/sync_page.zig");
const book_actions = @import("book_actions.zig");
const card_screen = @import("card.zig");
const display = @import("../display.zig");
const files = @import("../library/files.zig");
const index = @import("../library/index.zig");
const books = @import("books.zig");
const input_mod = @import("../input/action.zig");
const input_modes = @import("../input/modes.zig");
const online = @import("online.zig");
const os = @import("../sys/os.zig");
const platform = @import("../platform.zig");
const screen = @import("screen.zig");

/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.sync_page);
const rows = ui.list.rows;

/// The furthest apart the page's looks are, with nothing changing: well within the time
/// what's heard of a download is known for, so one still going on is never out of date.
const look_us_max: u64 = sync_health.quiet_s_max * std.time.us_per_s / 3;

/// The page, what's known read, over a screen that calls itself `back`.
pub fn make(a: *app.App, back: []const u8) SyncPage {
    assert(back.len > 0);
    var p: SyncPage = .{ .a = a, .back = back };
    p.look(os.now_us());
    p.read();
    assert(p.pages.page == 0);
    return p;
}

/// What the page is read from, as it was: any of it moving on, it's read again.
const Known = struct {
    sync: ui.Syncing,
    restarting: bool,
    last_restart: ?sync_repair.Repairs.Last,
    problem: sync_health.Problem,
    /// A print of every book's download (`Downloads.print`).
    books: u64,
    /// The minute since 1970, as times go by: a next try passes, and a day.
    minute: u64,

    fn now(a: *const app.App) Known {
        const now_s = os.boot_s();
        if (a.restart_look_us != null) assert(a.repairs.last.?.ended == null);
        return .{
            .sync = syncing(a, now_s),
            .restarting = a.restart_look_us != null,
            .last_restart = a.repairs.last,
            .problem = a.health.problem,
            .books = a.downloads.print(&a.health),
            .minute = os.unix_time() / std.time.s_per_min,
        };
    }
};

/// Where the device's sync has got to at `now_s`: for the page, and for the quick panel's
/// tile while it shows one under way (panel.zig).
pub fn syncing(a: *const app.App, now_s: u64) ui.Syncing {
    assert(online.syncs);
    if (a.restart_look_us != null) return .after_restart;
    if (a.sync_wait.looks.next_look_us() != null) return .waiting;
    return .{ .last = a.downloads.sync_of(&a.health, now_s) };
}

/// What says which books there are to name, and which of them the page shows: with the
/// same, reading them again, which goes through every book listed, is spared.
const BooksRead = struct {
    /// `Known.books`.
    print: u64,
    /// The minute a download's time may run out in; 0 with none coming.
    minute: u64,
    on_page: ui.Range,
};

/// A book of the page shown: its record in the index read, its title copied, cut as the
/// index keeps it.
const Book = struct {
    id: u32 = 0,
    title: [index.text_bytes_max]u8 = undefined,
    title_len: u32 = 0,
    transfer: book_downloads.Transfer = .here,

    fn set(b: *Book, id: u32, title: []const u8, transfer: book_downloads.Transfer) void {
        assert(title.len <= b.title.len);
        @memcpy(b.title[0..title.len], title);
        b.id = id;
        b.title_len = @intCast(title.len);
        b.transfer = transfer;
        assert(transfer != .here);
    }
};

/// What was done on the page that the screen under it goes on from once it's back.
pub const Did = struct {
    /// A sync asked for, or a restart it follows: it may bring books.
    sync: bool = false,
    /// A book hidden, marked or asked for on its card: the library is to be read again.
    changed: bool = false,
    /// A download asked for, among those, to be watched for.
    downloading: bool = false,
};

pub const SyncPage = struct {
    pub const Result = void;
    a: *app.App,
    /// The way back's name: the screen under it.
    back: []const u8,
    pages: goto.Pages(ui.list) = .{},
    /// What it was last read from.
    known: Known = undefined,
    state: ui.State = ui.idle,
    /// The books on the page shown.
    shown: [rows]Book = @splat(.{}),
    filled: u32 = 0,
    /// The build of the index their ids are of.
    generation: u64 = 0,
    /// What the books were last read by, or null to read them again: a book hidden from
    /// here doesn't change it.
    books_read: ?BooksRead = null,
    /// Why what was last tapped wasn't done, said till the page next changes.
    refused: ?sync_repair.Refusal = null,
    /// The page's own looks at what the device says, over as it closes.
    looks: looks.Spaced = .{},
    did: Did = .{},
    under: display.Backdrop = undefined,
    asking: card_screen.Card = undefined,
    asking_ending: ?screen.Ending(u32) = null,
    /// A book's card, the one its cover opens, and the book, read back for it.
    picked: index.Slot = .{},
    sheet: book_actions.Sheet = undefined,
    sheet_ending: ?screen.Ending(book_actions.Change) = null,
    /// The card over it: the one asking before what it names is restarted, or a book's.
    over: union(enum) { asking: sync_repair.What, sheet } = .sheet,

    /// A tap waits for the lift, so that a finger on the glass is known of and nothing is
    /// drawn under it: no tick while one is.
    pub fn setting(p: *const SyncPage) input_modes.Scope {
        const modes = input_modes.Modes.held;
        if (p.a.input.panel.finger_down()) return .{ .modes = modes, .tick_us = null };
        return .{ .modes = modes, .tick_us = p.until_due() };
    }

    /// How long till there's something to do: at once if what's known has moved on, else
    /// the next look of its own, or the next minute.
    fn until_due(p: *const SyncPage) u64 {
        const soon = screen.after_shown_us;
        comptime assert(soon < std.time.us_per_s);
        if (p.moved_on()) return soon;
        const left_s = std.time.s_per_min - os.unix_time() % std.time.s_per_min;
        const minute_us = left_s * std.time.us_per_s;
        const result = @max(soon, @min(minute_us, p.looks.at_us -| os.now_us()));
        assert(result <= minute_us);
        return result;
    }

    /// Whether what's known has moved on since the page was read, once all the device said
    /// is read: more of it may say something else.
    fn moved_on(p: *const SyncPage) bool {
        p.invariants();
        if (p.a.health.unsettled) return false;
        return !std.meta.eql(p.known, Known.now(p.a));
    }

    /// A look at what the device says, and when the next is.
    fn look(p: *SyncPage, now: u64) void {
        const before = p.a.downloads.print(&p.a.health);
        assert(p.looks.due(now));
        const found = online.look_unasked(p.a);
        const heard = p.a.downloads.print(&p.a.health) != before;
        const min_us = switch (found) {
            .caught_up, .unread => platform.sync_health.look_us,
            .behind => platform.sync_health.behind_us,
        };
        p.looks.looked(now, heard or found == .behind, min_us, @max(min_us, look_us_max));
        assert(!p.looks.due(now));
    }

    /// The page shown is one there is, and its books among those counted.
    fn invariants(p: *const SyncPage) void {
        assert(p.pages.page < ui.list.page_count(p.state.rows()));
        assert(p.filled <= p.shown.len);
        assert(p.filled <= p.state.books);
    }

    /// What's known read again, and the books of the page shown: the last page there is,
    /// should there be fewer than it now.
    fn read(p: *SyncPage) void {
        p.read_page();
        assert(p.state.rows() > 0);
        const last = ui.list.page_count(p.state.rows()) - 1;
        if (p.pages.page > last) {
            p.pages.page = last;
            p.read_page();
        }
        p.invariants();
    }

    fn read_page(p: *SyncPage) void {
        const a = p.a;
        const was = p.state;
        p.known = .now(a);
        const last = p.known.last_restart;
        p.state = .{
            .sync = p.known.sync,
            .restarting = if (p.known.restarting) last.?.what else null,
            .restarted = null,
            .problem = a.health.problem,
            .refused = p.refused,
            .now = a.clock_now(),
        };
        if (last) |l| if (l.ended != null) {
            p.state.restarted = l;
        };
        if (p.state.restarting != null) assert(p.state.restarted == null);
        const on_page = p.state.books_on(p.pages.page);
        const same = if (p.books_read) |by| std.meta.eql(by, p.books_by(&was, on_page)) else false;
        if (same) {
            p.state.books = was.books;
            p.state.books_failed = was.books_failed;
            p.state.others = was.others;
        } else {
            p.read_books(on_page);
            p.books_read = p.books_by(&p.state, on_page);
        }
        assert(p.filled <= rows);
    }

    /// What the books on `on_page`, as `s` has them, are read by now.
    fn books_by(p: *const SyncPage, s: *const ui.State, on_page: ui.Range) BooksRead {
        assert(on_page.first <= on_page.end);
        assert(s.books_failed <= s.books);
        const any = s.books + s.others.coming + s.others.failed > 0;
        return .{
            .print = p.known.books,
            .minute = if (any) p.known.minute else 0,
            .on_page = on_page,
        };
    }

    /// The books listed that are coming, or couldn't come, counted, and those of the page
    /// shown kept; then the files that are no listed book's, a hidden one's among them.
    fn read_books(p: *SyncPage, on_page: ui.Range) void {
        const a = p.a;
        const started_us = os.now_us();
        defer if (screen.chore_took_long(started_us)) |ms| {
            log.info("slow chore: sync page's books read, {d} ms", .{ms});
        };
        const now_s = p.state.now.boot_s;
        var named: Health.Named = .empty;
        p.filled = 0;
        assert(p.state.books == 0);
        var buffer: [files.path_bytes_max]u8 = undefined;
        if (books.index_apart(&buffer, a.state_dir)) |opened| {
            var ix = opened;
            defer ix.close();
            p.generation = ix.header.generation();
            const listed = ix.header.ids(.listed);
            for (listed.first..listed.first + listed.len) |id| {
                const e = ix.entry(@intCast(id));
                const transfer = coming(a, &e, now_s);
                if (transfer != null and book_actions.is_hidden(a, &e)) continue;
                a.health.name(&named, e.key, e.guid);
                const known = transfer orelse continue;
                if (p.state.books >= on_page.first and p.state.books < on_page.end) {
                    p.shown[p.filled].set(@intCast(id), e.title, known);
                    p.filled += 1;
                }
                p.state.books += 1;
                if (known == .failed) p.state.books_failed += 1;
            }
        } else |err| log.info("sync page: no books to name ({s})", .{@errorName(err)});
        p.state.others = a.health.unnamed(&named, now_s);
        assert(p.filled <= p.state.books);
    }

    /// How book `e`'s download is getting on, for one still to come, or that couldn't.
    fn coming(a: *const app.App, e: *const catalog.Entry, now_s: u64) ?book_downloads.Transfer {
        const transfer = a.downloads.of(&a.health, e, now_s) orelse return null;
        assert(!e.is_local());
        return if (transfer == .here) null else transfer;
    }

    fn compose(p: *SyncPage) !void {
        var coming_books: [rows]ui.Coming = undefined;
        for (p.shown[0..p.filled], coming_books[0..p.filled]) |*b, *c| {
            c.* = .{ .title = b.title[0..b.title_len], .transfer = b.transfer };
        }
        assert(p.filled <= rows);
        const page = p.a.display.compose_whole();
        const shown = coming_books[0..p.filled];
        const offers = platform.offers;
        try ui.render(p.a.ui, page, p.back, &p.state, shown, p.pages.page, offers);
        assert(p.filled <= p.state.books);
    }

    pub fn draw(p: *SyncPage, part: screen.Part) !void {
        p.invariants();
        try p.compose();
        switch (part) {
            .all => {
                p.a.display.put_composed();
                try p.a.display.show_band(0, p.a.display.screen.height);
            },
            .changing => _ = try p.a.display.show_composed(),
        }
    }

    /// A look of its own, if it's due, and the page read and drawn again where it looks
    /// different. Nothing is drawn under a finger just down: its lift asks for the next tick.
    pub fn on_tick(p: *SyncPage) !screen.Step(void) {
        const now = os.now_us();
        p.invariants();
        if (p.a.input.panel.finger_down()) return .stay;
        if (p.looks.due(now)) p.look(now);
        if (!p.moved_on()) return .stay;
        p.refused = null;
        p.read();
        try p.compose();
        p.invariants();
        return if (try p.a.display.show_composed()) .shown else .stay;
    }

    pub fn on_tap(p: *SyncPage, t: screen.Tap) !screen.Step(void) {
        p.invariants();
        if (ui.hit(&p.state, t.x, t.y, p.pages.page)) |button| return p.pressed(button);
        return switch (p.pages.tap(t.x, t.y, p.state.rows())) {
            .none, .tab => .stay,
            .row => |row| p.open_card(p.state.book_at(row) orelse return .stay),
            .close => .close,
            .turned => turned: {
                p.refused = null;
                p.read();
                p.invariants();
                break :turned .{ .redraw = .changing };
            },
        };
    }

    /// Anything held is a tap; a finger followed after a hold, as after the one that opened
    /// the page, does nothing.
    pub fn on_action(p: *SyncPage, action: input_mod.Action) !screen.Step(void) {
        assert(action != .tap);
        if (action != .hold) return .stay;
        return p.on_tap(.{ .x = action.hold.x, .y = action.hold.y, .us = 0 });
    }

    fn pressed(p: *SyncPage, button: ui.Button) screen.Step(void) {
        assert(p.state.restarting == null or button == .sync);
        const now = os.now_us();
        assert(now > 0);
        p.invariants();
        switch (button) {
            .sync => {
                p.answered(online.reader_sync(p.a, now));
                return .{ .redraw = .changing };
            },
            .retry => return p.ask_before(.downloads),
            .restart => return p.ask_before(.all),
        }
    }

    /// The card asking whether to restart `what`, over the page.
    fn ask_before(p: *SyncPage, what: sync_repair.What) screen.Step(void) {
        assert(p.state.restarting == null);
        const ask: ui.Ask = .of(what);
        p.under = p.a.display.keep_screen();
        assert(p.under.holds(&p.a.display));
        p.over = .{ .asking = what };
        p.asking = card_screen.over(p.a, p.under, ask.title, ui.Ask.note, ask.rows, .{});
        return .{ .push = screen.open(&p.asking, &p.asking_ending) };
    }

    /// The card of book `i` of those counted, on the page shown, saying how its download is
    /// getting on; or, for a book that landed since its row was drawn, the page read again.
    fn open_card(p: *SyncPage, i: u32) screen.Step(void) {
        const first = p.state.books_on(p.pages.page).first;
        assert(i >= first);
        assert(i - first < p.filled);
        if (!p.pick(&p.shown[i - first])) {
            p.read();
            return .{ .redraw = .changing };
        }
        p.under = p.a.display.keep_screen();
        p.over = .sheet;
        book_actions.begin_sheet(&p.sheet, p.a, &p.picked.entry, null, p.under);
        return .{ .push = screen.open(&p.sheet, &p.sheet_ending) };
    }

    /// Book `b` read back for its card: false when it's no longer coming, nor failed, as
    /// things are now, or is no longer listed.
    fn pick(p: *SyncPage, b: *const Book) bool {
        p.invariants();
        var buffer: [files.path_bytes_max]u8 = undefined;
        var ix = books.index_apart(&buffer, p.a.state_dir) catch return false;
        defer ix.close();
        const ids_are_anothers = ix.header.generation() != p.generation;
        if (ids_are_anothers) return false;
        ix.read(b.id, &p.picked);
        const e = &p.picked.entry;
        if (coming(p.a, e, os.boot_s()) == null) return false;
        assert(!e.is_local());
        return !book_actions.is_hidden(p.a, e);
    }

    /// The card over it ended: the one asking before anything is restarted, or a
    /// book's.
    pub fn on_resume(p: *SyncPage) !screen.Step(void) {
        assert(p.under.holds(&p.a.display));
        return switch (p.over) {
            .asking => |what| p.restart_answered(what),
            .sheet => p.card_ended(),
        };
    }

    /// A book's card ended, what it changed told to the library once it's back (`Did`). Its
    /// book is listed and not here: showing it again and deleting it are never offered.
    fn card_ended(p: *SyncPage) !screen.Step(void) {
        assert(p.over == .sheet);
        assert(p.picked.holds());
        const change: book_actions.Change = switch (p.sheet_ending.?) {
            .done => |change| change,
            .closed, .interrupted => .none,
        };
        p.refused = null;
        p.books_read = null;
        switch (change) {
            .none, .redraw => {},
            .downloading => {
                p.did.downloading = true;
                p.did.changed = true;
            },
            .other, .reload => p.did.changed = true,
            .not_marked => try p.say(book_actions.not_marked_notice),
            .not_hidden => try p.say(book_actions.not_hidden_notice),
            .not_unhidden, .not_deleted => unreachable,
        }
        p.read();
        p.invariants();
        return .{ .redraw = .all };
    }

    /// `notice` said over the page for a moment, the card before it gone.
    fn say(p: *SyncPage, notice: []const u8) !void {
        assert(notice.len > 0);
        p.invariants();
        try p.draw(.all);
        app.show_notice(p.a, notice);
    }

    /// The card asking before `what` is restarted ended: restarted, or not.
    fn restart_answered(p: *SyncPage, what: sync_repair.What) screen.Step(void) {
        assert(p.over.asking == what);
        assert(p.asking_ending != null);
        card_screen.closed_quietly(p.a, p.under);
        switch (card_screen.picked(ui.Ask.Choice, p.asking_ending.?, &ui.Ask.choices) orelse
            .cancel) {
            .agree => p.answered(online.reader_restart(p.a, what, os.now_us())),
            .cancel => p.read(),
        }
        return .{ .redraw = .all };
    }

    /// What was tapped was done, or refused for why it says: the page read again.
    fn answered(p: *SyncPage, refused: ?sync_repair.Refusal) void {
        p.refused = refused;
        if (refused == null) p.did.sync = true;
        p.read();
        assert(std.meta.eql(p.state.refused, refused));
    }
};
