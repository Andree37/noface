//! What can be done to a book from the library: its sheet of actions (download,
//! remove, mark read), the card a tap on a book in the cloud opens asking whether to
//! download it, and the card offering the next of a series.
const std = @import("std");
const assert = std.debug.assert;
const Size = @import("../gfx/rows.zig").Size;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.book_actions);
const card_screen = @import("card.zig");
const card = @import("../ui/card.zig");
const catalog = @import("../model/catalog.zig");
const book_actions = @import("../ui/book_actions.zig");
const Transfer = @import("../model/book_downloads.zig").Transfer;
const state = @import("../sys/state.zig");
const outside_place = @import("reader/outside_place.zig");
const file = @import("../sys/file.zig");
const platform = @import("../platform.zig");
const hidden = @import("../model/hidden.zig");
const files = @import("../library/files.zig");
const calls = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const app = @import("../app.zig");
const online = @import("online.zig");
const sess = @import("reader/session.zig");
const display = @import("../display.zig");
const series_screen = @import("series.zig");
const books = @import("books.zig");
const cover_image = @import("../gfx/image.zig");
const style = @import("../ui/style.zig");
const screen = @import("screen.zig");
const input_modes = @import("../input/modes.zig");

/// The rounds a book's sheet can take: its actions, then, for a removal or hiding, the
/// question whether to.
const sheet_rounds_max = 2;

comptime {
    // The card's small cover is half the grid's, so it's never empty
    assert(style.cover.width / 2 > 0);
    assert(style.cover.height / 2 > 0);
}

/// The place a mark is saved with: the open book's, which its session owns, or, from
/// the library, the book's place file, opened as a book opening would open it.
pub const Place = union(enum) { closed, open: *sess.Session };

/// Marks a book read or unread, from its sheet here or the reader's menu. The device's
/// store keeps this for the books it keeps the mark of; any other's is kept with its
/// place. Marked unread, it starts again from the beginning, to be read again, and
/// stays unread until it's marked read or turned on past its last page (`Progress`
/// `finished`). Whether it was marked: not when its place, needed for it,
/// can't be saved, and then nothing changes, its journal neither. `progress` is the
/// book's, which it changes. Only for a book offered the mark, which something keeps
/// (ui/book_actions.zig `is_offered`).
pub fn mark_read(
    a: *app.App,
    e: *const catalog.Entry,
    progress: *catalog.Progress,
    done: bool,
    place: Place,
) bool {
    const mark: book_actions.Option = if (done) .mark_read else .mark_unread;
    assert(book_actions.is_offered(mark, e, platform.offers));
    const counted = progress.finished; // The journal counts a book while it's finished
    // Read, a mark the store keeps is the store's alone; anything else needs its place
    if (!platform.store.keeps_mark(e) or (!done and e.is_local())) {
        save_marked(a, e, done, place) catch |err| {
            log.info("mark not saved with its place: {s}", .{@errorName(err)});
            return false;
        };
    }
    platform.store.mark_read(e, done);
    progress.finished = done;
    if (!done) {
        progress.percent = 0;
        progress.words_left = null; // Counted from the old place: known again once read
    }
    assert(progress.is_read() == done);
    assert(progress.percent <= 100);
    if (done != counted) {
        if (done) a.user.journal.finish(a.today()) else a.user.journal.unfinish(a.today());
        a.user.save_journal();
    }
    log.info("marked {s}", .{if (done) "read" else "unread"});
    return true;
}

/// What the library and the reader say when `mark_read` didn't mark a book.
pub const not_marked_notice = "Couldn't mark it: its place couldn't be saved.";

/// Saves whether the book is finished with its place, in one write, through whoever
/// owns the place: never written while it's unreadable, or while 0.2.0's isn't settled.
fn save_marked(a: *app.App, e: *const catalog.Entry, done: bool, place: Place) !void {
    assert(e.origin == .walked or e.is_local()); // A file of its own to keep its place by
    const marked_at: u64 = switch (place) {
        .open => |s| at: {
            if (!s.save_marked(done, e.device_last)) return error.PlaceNotSaved;
            break :at s.saved.opened;
        },
        .closed => at: {
            var path_buffer: [file.own_path_bytes_max]u8 = undefined;
            const path = try a.state_path(&path_buffer, e.path);
            var own = state.open_own(path, state.adopt_by_name(path, e.path));
            state.mark(&own.saved, done, e.device_last);
            if (!state.save(&own.kept, own.saved)) return error.PlaceNotSaved;
            break :at own.saved.opened;
        },
    };
    // Unread, the book starts over wherever its place is kept: the device's old place,
    // later than the mark, would otherwise win as the book next opens
    if (done) return;
    assert(marked_at > 0); // `state.mark` dates a book marked unread
    if (!outside_place.start_over(e, marked_at)) {
        log.info("marked unread: its place outside noface not started over", .{});
    }
}

/// What a book's actions changed, which decides what the library does next: `reload`
/// re-reads the library (a series set by hand), `redraw` only repaints it (a screen of
/// its own was shown and nothing changed), `not_marked` says a mark didn't land.
pub const Change = enum {
    none,
    downloading,
    other,
    reload,
    redraw,
    not_marked,
    not_hidden,
    not_unhidden,
    not_deleted,
};

/// Asks the store for book `e`, not here: what its sheet's Download does, and the
/// Download of the card a tap on it opens (`download_ask`).
pub fn download(a: *app.App, e: *const catalog.Entry) Change {
    assert(!e.is_local()); // Only a book not here is offered it
    // Paired with the catalog's reading, which lists no book in the cloud without its key
    assert(e.in_store());
    online.ask_download(a, e, os.now_us());
    log.info("download requested: {s}", .{e.title});
    return .downloading;
}

/// The card a tap on book `e`, in the cloud, opens over `background` (`screen.open`),
/// asking whether to download it: Download, then Not now. Once it has ended,
/// `download_answered` does what it was answered.
pub fn download_ask(
    a: *app.App,
    background: display.Backdrop,
    e: *const catalog.Entry,
) card_screen.Card {
    assert(background.holds(&a.display));
    assert(e.availability == .cloud); // Only a book in the cloud is asked of
    const note = book_actions.download_note(platform.offers);
    return card_screen.over(a, background, e.title, note, &card.download_rows, .{});
}

/// The card from `download_ask` for `e` ended: Download asks the store for it, put
/// back quietly as the library draws its page again; Not now, a tap above it or the
/// device locking leaves it in the cloud, what was under the card shown again.
pub fn download_answered(
    a: *app.App,
    background: display.Backdrop,
    e: *const catalog.Entry,
    ending: screen.Ending(u32),
) !Change {
    assert(background.holds(&a.display));
    assert(e.availability == .cloud); // Unchanged while the card was over the library
    const row: ?u32 = switch (ending) {
        .done => |row| row,
        .closed, .interrupted => null,
    };
    if (row) |r| assert(r < card.download_rows.len);
    if (row != 0) {
        try card_screen.closed(a, background);
        return .none;
    }
    card_screen.closed_quietly(a, background);
    return download(a, e);
}

/// Said when a book couldn't be hidden: the drive didn't take it.
pub const not_hidden_notice = "This book couldn't be hidden.";
/// Said when a hidden book couldn't be shown again: likewise.
pub const not_unhidden_notice = "This book couldn't be shown again.";
/// Said when an article couldn't be deleted: likewise.
pub const not_deleted_notice = "This article couldn't be deleted.";

/// Hides book `e`, wherever it is, from the library: its name added to the hidden
/// books' file (model/hidden.zig), which the next library build reads. Whether it
/// landed: not for a book no line can name (outside data: a key or a path that can't
/// be written as one), nothing written then.
fn hide(a: *const app.App, e: *const catalog.Entry) bool {
    assert(!e.hidden); // Only a book shown is offered it
    assert(a.state_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = hidden.file_path(&path_buffer, a.state_dir) catch return false;
    var name_buffer: [name_bytes_max]u8 = undefined;
    const book = hidden.name_of(&name_buffer, e) orelse return false;
    return file.append_line(path, book);
}

/// Article `e` deleted: its file, then every file noface keeps of it beside its state
/// (its place, notes, cover and pages, `state.Kind`), and its line among the hidden
/// books, so an article saved later under its name starts afresh. Whether its file
/// went: what's kept of it is let go of only once it has.
fn delete_article(a: *const app.App, e: *const catalog.Entry) bool {
    assert(a.state_dir.len > 0);
    if (e.hidden and !unhide(a, e)) return false;
    if (os.failed(calls.unlink(e.path.ptr))) return false;
    const key = state.key_for(e.path);
    for (std.enums.values(state.Kind)) |kind| {
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const path = state.file_path(&path_buffer, a.state_dir, kind, key) catch continue;
        _ = calls.unlink(path); // Ignored: not there, a kind it never had
    }
    assert(key == state.key_for(e.path));
    return true;
}

/// Whether the hidden books' file names book `e` as it is now, which the library's index
/// says only once it's built again: for a screen naming a book apart from the library
/// (screens/sync_page.zig). One that's there and can't be read hides it: never named by
/// mistake.
pub fn is_hidden(a: *const app.App, e: *const catalog.Entry) bool {
    assert(a.state_dir.len > 0);
    if (e.hidden) return true;
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = hidden.file_path(&path_buffer, a.state_dir) catch return false;
    if (file.presence(path) == .absent) return false;
    var name_buffer: [name_bytes_max]u8 = undefined;
    const book = hidden.name_of(&name_buffer, e) orelse return false; // Never hidden
    assert(book.len > 0);
    var read_buffer: [line_buffer_bytes]u8 = undefined;
    const reader = files.Reader.open(path, &read_buffer) catch return true;
    var lines: files.Lines = .{ .reader = reader };
    defer lines.close();
    for (0..lines.left_max()) |_| {
        const line = (lines.next() catch return true) orelse return false;
        const named = hidden.named(line) orelse continue;
        if (std.mem.eql(u8, named, book)) return true;
    }
    return false;
}

/// The longest name a book's line holds: a path as long as the library reads.
const name_bytes_max = hidden.name_bytes_max(files.path_bytes_max);

/// Shows book `e`, hidden, in the library again: the hidden books' file written afresh
/// without its line, beside the old and renamed over it, or removed once none is left
/// (an empty one is never written). Read and written a line at a time, so any number
/// of books hidden takes the same memory. Whether it landed: the old file stays as it
/// was otherwise, and so does the library.
fn unhide(a: *const app.App, e: *const catalog.Entry) bool {
    assert(e.hidden); // Only a hidden book is offered it
    assert(a.state_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = hidden.file_path(&path_buffer, a.state_dir) catch return false;
    var name_buffer: [name_bytes_max]u8 = undefined;
    const book = hidden.name_of(&name_buffer, e) orelse return false;
    var read_buffer: [line_buffer_bytes]u8 = undefined;
    const reader = files.Reader.open(path, &read_buffer) catch return false;
    var lines: files.Lines = .{ .reader = reader };
    defer lines.close();
    var write_buffer: [line_buffer_bytes]u8 = undefined;
    var out: file.Beside = undefined;
    out.create(path, &write_buffer) catch return false;
    defer out.abandon(); // Left beside, unless put in place
    const kept = copy_others(&lines, &out.writer, book) catch return false;
    _ = out.finish() catch return false;
    if (kept == 0) return !os.failed(calls.unlink(path));
    out.replace() catch return false;
    return true;
}

/// A line of the hidden books' file at most, its end too, read or written.
const line_buffer_bytes = name_bytes_max + 1;

/// Writes every book `lines` names but `book` to `w`, a line each: how many.
fn copy_others(lines: *files.Lines, w: *file.Writer, book: []const u8) !u32 {
    assert(book.len > 0);
    assert(lines.at == 0);
    var kept: u32 = 0;
    for (0..lines.left_max()) |_| {
        const line = (try lines.next()) orelse break;
        const named = hidden.named(line) orelse continue; // A line naming none: let go
        if (std.mem.eql(u8, named, book)) continue;
        w.write(named);
        w.write("\n");
        kept += 1;
    }
    assert(lines.at <= lines.reader.size);
    return kept;
}

/// Starts a book's actions in `s`, where they stay while open (`screen.open`): a card
/// of them over `background`, then for a removal the question whether to remove it,
/// or the series lists. Ends with what they changed. `lib` is the library open under it,
/// which only what's offered for a book here asks anything of: null over a screen that
/// has none to lend, for a book not here (screens/sync_page.zig).
pub fn begin_sheet(
    s: *Sheet,
    a: *app.App,
    e: *const catalog.Entry,
    lib: ?*books.Library,
    background: display.Backdrop,
) void {
    assert(background.holds(&a.display));
    if (e.is_local()) assert(lib != null);
    s.* = .{ .a = a, .e = e, .lib = lib, .background = background };
    assert(s.round == 0);
    assert(s.phase == .card);
}

pub const Sheet = struct {
    pub const Result = Change;
    /// Never in front, nor drawn: its card is (screen.zig `host`).
    pub const host = true;
    /// Taken by the series lists and keyboard it opens, so a row or key pressed a little
    /// long acts as it lands, never as a hold the library's touches would make of it.
    pub const touches = input_modes.Modes.sheet;
    a: *app.App,
    e: *const catalog.Entry,
    lib: ?*books.Library, // Null for a book not here, opened over no library
    background: display.Backdrop,
    round: u32 = 0, // Its actions, then for a removal or hiding the question
    asking: ?book_actions.Question = null, // The question, on its round
    phase: enum { card, series } = .card,
    list_buffer: [4]book_actions.Option = undefined,
    row_buffer: [4]card.Row = undefined,
    subtitle_buffer: [file.own_path_bytes_max]u8 = undefined,
    list: []const book_actions.Option = &.{},
    card: card_screen.Card = undefined,
    card_ending: ?screen.Ending(u32) = null,
    series: series_screen.Series = undefined,
    series_ending: ?screen.Ending(bool) = null,

    pub fn on_open(s: *Sheet) !screen.Step(Change) {
        log.info("sheet: {s}", .{s.e.title});
        assert(s.round == 0);
        return s.show_round();
    }

    /// The card for this round: the book's actions, or the question.
    fn show_round(s: *Sheet) screen.Step(Change) {
        assert(s.round < sheet_rounds_max);
        assert((s.round == 1) == (s.asking != null)); // Asked on the second round only
        const e = s.e;
        const documents = s.a.documents;
        const offers = platform.offers;
        // How its download is getting on, as the card opens: for one coming down that's
        // all there is, nothing to pick, and a tap above it closes it
        const transfer = s.a.downloads.of(&s.a.health, e, os.boot_s());
        s.list = book_actions.options(e, transfer, s.asking, offers, documents, &s.list_buffer);
        assert(s.list.len <= s.list_buffer.len);
        const subtitle = s.subtitle_of(transfer);
        const rows = book_actions.rows(s.list, platform.offers, &s.row_buffer);
        s.card = card_screen.over(s.a, s.background, e.title, subtitle, rows, .{});
        s.phase = .card;
        return .{ .push = screen.open(&s.card, &s.card_ending) };
    }

    /// The line under the book's title: the question's, else how its download is getting
    /// on, else what the book is.
    fn subtitle_of(s: *Sheet, transfer: ?Transfer) []const u8 {
        const buf = &s.subtitle_buffer;
        if (transfer != null) assert(!s.e.is_local());
        if (s.asking == null) if (transfer) |t| {
            return book_actions.transfer_note(buf, t, &s.a.clock_now(), platform.offers);
        };
        return book_actions.subtitle(buf, s.e, s.asking, platform.offers);
    }

    pub fn on_resume(s: *Sheet) !screen.Step(Change) {
        assert(s.background.holds(&s.a.display)); // What its cards sit over
        switch (s.phase) {
            .card => {
                const ending = s.card_ending.?;
                const option = card_screen.picked(book_actions.Option, ending, s.list) orelse {
                    try card_screen.closed(s.a, s.background);
                    return .{ .done = .none };
                };
                // Shown again only when nothing else is drawn after: every other choice
                // opens a card or a screen, or has the library drawn afresh
                if (option == .cancel) {
                    try card_screen.closed(s.a, s.background);
                } else {
                    card_screen.closed_quietly(s.a, s.background);
                }
                return s.act(option);
            },
            .series => {
                s.a.regions.library_scratch_budget.reset(.give_back);
                const changed = switch (s.series_ending.?) {
                    .done => |changed| changed,
                    .closed, .interrupted => false,
                };
                return .{ .done = if (changed) .reload else .redraw };
            },
        }
    }

    /// The books on this device beside the book's, listed or hidden as it is, their ids
    /// in the library's scratch, where the series lists are made too, all emptied when
    /// they end: null, the log saying so, when there's no room there for them all.
    fn local_books(s: *Sheet) ?books.LocalBooks {
        const scratch = &s.a.regions.library_scratch_budget;
        assert(scratch.live == 0); // The library is read in it only between screens
        scratch.restart();
        assert(s.a.regions.book.empty()); // Never beside an open book, as setup.zig counts
        const lib = s.lib.?; // Series are offered for a book here alone
        const listed = lib.local_books(scratch.allocator(), s.e) catch |err| {
            log.info("series: books not listed ({s})", .{@errorName(err)});
            scratch.reset(.give_back);
            return null;
        };
        assert(listed.count() > 0); // The book's own among them
        assert(listed.count() <= lib.local_count());
        return listed;
    }

    /// Question `question` asked on the next round, in place of the book's actions.
    fn ask(s: *Sheet, question: book_actions.Question) screen.Step(Change) {
        assert(s.asking == null);
        assert(s.round == 0);
        s.asking = question;
        s.round += 1;
        return s.show_round();
    }

    /// What the action picked on the card does.
    fn act(s: *Sheet, option: book_actions.Option) screen.Step(Change) {
        const a = s.a;
        const e = s.e;
        switch (option) {
            .cancel => return .{ .done = .none },
            .remove => return s.ask(.remove),
            .hide => return s.ask(.hide),
            .delete => return s.ask(.delete),
            .confirm_delete => {
                assert(s.asking == .delete);
                assert(catalog.is_article(e.path, a.documents)); // Offered articles alone
                // A cover being made of it finished first, never reading a file gone
                s.lib.?.settle_cover(); // An article is here, so it has one
                if (!delete_article(a, e)) return .{ .done = .not_deleted };
                log.info("deleted: {s}", .{e.title});
                return .{ .done = .reload };
            },
            .series => {
                const listed = s.local_books() orelse return .{ .done = .redraw };
                s.phase = .series;
                const scratch = a.regions.library_scratch_budget.allocator();
                series_screen.begin(&s.series, a, listed, e, scratch);
                return .{ .push = screen.open(&s.series, &s.series_ending) };
            },
            .unhide => {
                if (!unhide(a, e)) return .{ .done = .not_unhidden };
                log.info("shown again: {s}", .{e.title});
                return .{ .done = .reload };
            },
            .confirm_hide => {
                assert(s.asking == .hide);
                if (!hide(a, e)) return .{ .done = .not_hidden };
                log.info("hidden: {s}", .{e.title});
                return .{ .done = .reload };
            },
            .confirm_remove => {
                assert(s.asking == .remove);
                assert(e.in_store()); // Only a store's own book is offered it
                platform.store.remove_download(e);
                a.downloads.over(&a.health, e); // It came, whatever was heard of it
                log.info("removed download: {s}", .{e.title});
                return .{ .done = .other };
            },
            .download => return .{ .done = download(a, e) },
            .mark_read, .mark_unread => |choice| {
                // The library's copy: read again from the index, merged, as the sheet ends
                var progress: catalog.Progress = .of(e.*);
                const was_marked = mark_read(a, e, &progress, choice == .mark_read, .closed);
                return .{ .done = if (was_marked) .other else .not_marked };
            },
        }
    }
};

/// The card offering `next`, the next of a series just finished, to read now, over
/// the screen as it is (the page just left); null when it isn't on the device. Its
/// small cover is let go of with `up_next_closed`.
pub fn up_next(a: *app.App, next: *const catalog.Entry, offer: *UpNext) ?screen.Frame {
    if (next.availability != .local) return null;
    // The next of a series (`next_in_series`), so always in one
    const label = catalog.series_label(&offer.label_buffer, next.*).?;
    offer.subtitle = std.fmt.bufPrint(&offer.subtitle_buffer, "Up next in {s}", .{label}) catch
        "Up next";
    log.info("up next: {s}", .{next.title});
    // Over the page just left, kept apart from the screen for the card's dimming
    offer.under = a.display.keep_screen();
    // Its cover beside the title, half the grid's size, when it has one
    const cover_width = style.cover.width / 2;
    const cover_height = style.cover.height / 2;
    offer.small = null;
    if (next.cover_picture()) |t| {
        const size = Size{ .width = cover_width, .height = cover_height };
        offer.small = cover_image.load(a.alloc, t, size);
    }
    var book_cover: ?card.Cover = null;
    if (offer.small) |pixels| {
        assert(pixels.len == cover_width * cover_height);
        book_cover = .{ .pixels = pixels, .width = cover_width, .height = cover_height };
    }
    const rows = &up_next_rows;
    const head: card.Head = .{ .cover = book_cover };
    offer.card = card_screen.over(a, offer.under, next.title, offer.subtitle, rows, head);
    return screen.open(&offer.card, &offer.ending);
}

/// Once the up-next card has ended: whether to read the book now. Either way the
/// screen is drawn afresh after (the book, or the library), so nothing's shown here.
pub fn up_next_closed(a: *app.App, offer: *UpNext) bool {
    if (offer.small) |pixels| a.alloc.free(pixels);
    offer.small = null;
    card_screen.closed_quietly(a, offer.under);
    switch (offer.ending.?) {
        .done => |row| {
            assert(row < up_next_rows.len);
            return true;
        },
        .closed, .interrupted => return false,
    }
}

const up_next_rows = [_]card.Row{.{ .label = "Read it now" }};

/// The up-next card and what it shows, kept while it's open.
pub const UpNext = struct {
    label_buffer: [160]u8 = undefined,
    subtitle_buffer: [200]u8 = undefined,
    subtitle: []const u8 = "",
    small: ?[]u8 = null, // Its cover, half the grid's size
    under: display.Backdrop = undefined, // The page just left, kept as the card opens
    card: card_screen.Card = undefined,
    ending: ?screen.Ending(u32) = null,
};
