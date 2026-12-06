//! What can be done to a book from the library: its sheet of actions (download,
//! remove, mark read), and the card offering the next of a series.
const std = @import("std");
const assert = std.debug.assert;
const card_screen = @import("card.zig");
const card = @import("../ui/card.zig");
const catalog = @import("../model/catalog.zig");
const book_actions = @import("../ui/book_actions.zig");
const state = @import("../sys/state.zig");
const outside_place = @import("reader/outside_place.zig");
const file = @import("../sys/file.zig");
const platform = @import("../platform.zig");
const hidden = @import("../model/hidden.zig");
const files = @import("../library/files.zig");
const calls = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const app = @import("../app.zig");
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
/// place. Marked unread, it starts again from the beginning: a book at its last page
/// is read, marked or not. Whether it was marked: not when its place, needed for it,
/// can't be saved, and then nothing changes, its journal neither. `progress` is the
/// book's, which it changes.
pub fn mark_read(
    a: *app.App,
    e: *const catalog.Entry,
    progress: *catalog.Progress,
    done: bool,
    place: Place,
) bool {
    const counted = progress.finished; // The journal counts a book while it's finished
    // Read, a mark the store keeps is the store's alone; anything else needs its place
    if (!platform.store.keeps_mark(e) or (!done and e.is_local())) {
        save_marked(a, e, done, place) catch |err| {
            std.debug.print("mark not saved with its place: {s}\n", .{@errorName(err)});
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
    std.debug.print("marked {s}\n", .{if (done) "read" else "unread"});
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
        std.debug.print("marked unread: its place outside noface not started over\n", .{});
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
};

/// Asks the store for book `e`, in the cloud: what its Download, or a tap on it, does.
pub fn download(e: *const catalog.Entry) Change {
    assert(e.availability == .cloud); // Only a book in the cloud is offered it
    // Paired with the catalog's reading, which lists no book in the cloud without its key
    assert(e.in_store());
    platform.store.download(e);
    std.debug.print("download requested: {s}\n", .{e.title});
    return .downloading;
}

/// Said when a book couldn't be hidden: the drive didn't take it.
pub const not_hidden_notice = "This book couldn't be hidden.";
/// Said when a hidden book couldn't be shown again: likewise.
pub const not_unhidden_notice = "This book couldn't be shown again.";

/// Hides book `e`, in the cloud, from the library: its name added to the hidden books'
/// file (model/hidden.zig), which the next library build reads. Whether it landed: not
/// for a book whose ids the file can't hold, which is never offered it.
fn hide(a: *const app.App, e: *const catalog.Entry) bool {
    assert(e.availability == .cloud); // Only a book in the cloud is offered it
    assert(e.in_store()); // And only one the store knows by its key
    assert(a.state_dir.len > 0);
    // Catalog data: names a line holds whole, or nothing written
    if (!hidden.holds(e.key, e.kind)) return false;
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = hidden.file_path(&path_buffer, a.state_dir) catch return false;
    var name_buffer: [hidden.name_bytes_max(catalog.id_bytes_max)]u8 = undefined;
    const book = hidden.name(&name_buffer, e.key, e.kind) catch return false;
    return file.append_line(path, book);
}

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
    var name_buffer: [hidden.name_bytes_max(catalog.id_bytes_max)]u8 = undefined;
    const book = hidden.name(&name_buffer, e.key, e.kind) catch return false;
    var new_buffer: [file.own_path_bytes_max]u8 = undefined;
    const new = std.fmt.bufPrintSentinel(&new_buffer, "{s}.new", .{path}, 0) catch return false;
    var read_buffer: [line_buffer_bytes]u8 = undefined;
    const reader = files.Reader.open(path, &read_buffer) catch return false;
    var lines: files.Lines = .{ .reader = reader };
    defer lines.close();
    var write_buffer: [line_buffer_bytes]u8 = undefined;
    var w = files.Writer.create(new, &write_buffer) catch return false;
    defer w.abandon(); // Closed by `finish`, unless left before it
    const kept = copy_others(&lines, &w, book) catch {
        files.remove(new);
        return false;
    };
    _ = w.finish() catch {
        files.remove(new);
        return false;
    };
    if (kept == 0) {
        files.remove(new);
        return !os.failed(calls.unlink(path));
    }
    files.replace(new, path) catch {
        files.remove(new);
        return false;
    };
    return true;
}

/// A line of the hidden books' file at most, with room to spare, read or written.
const line_buffer_bytes = 4096;

comptime {
    assert(hidden.name_bytes_max(catalog.id_bytes_max) + 1 <= line_buffer_bytes);
}

/// Writes every book `lines` names but `book` to `w`, a line each: how many.
fn copy_others(lines: *files.Lines, w: *files.Writer, book: []const u8) !u32 {
    assert(book.len > 0);
    assert(lines.at == 0);
    var kept: u32 = 0;
    // Each line moves on through the file, so there are fewer than it has bytes
    const lines_max: u64 = lines.reader.size + 1;
    var line_index: u64 = 0;
    while (line_index < lines_max) : (line_index += 1) {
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
/// or the series lists. Ends with what they changed.
pub fn begin_sheet(
    s: *Sheet,
    a: *app.App,
    e: *const catalog.Entry,
    lib: *books.Library,
    background: display.Backdrop,
) void {
    assert(background.holds(&a.display));
    s.* = .{ .a = a, .e = e, .lib = lib, .background = background };
    assert(s.round == 0);
    assert(s.phase == .card);
}

pub const Sheet = struct {
    pub const Result = Change;
    /// Taken by the series lists and keyboard it opens, so a row or key pressed a little
    /// long acts as it lands, never as a hold the library's touches would make of it.
    pub const touches = input_modes.Modes.sheet;
    a: *app.App,
    e: *const catalog.Entry,
    lib: *books.Library,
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

    /// Never shown itself: its card is.
    pub fn draw(s: *Sheet, part: screen.Part) !void {
        assert(part == .all);
        assert(s.round == 0);
    }

    pub fn on_tap(s: *Sheet, _: screen.Tap) !screen.Step(Change) {
        assert(s.round < sheet_rounds_max);
        unreachable; // Never in front: its card or the series lists always are
    }

    pub fn on_open(s: *Sheet) !screen.Step(Change) {
        std.debug.print("sheet: {s}\n", .{s.e.title});
        assert(s.round == 0);
        return s.show_round();
    }

    /// The card for this round: the book's actions, or the question.
    fn show_round(s: *Sheet) screen.Step(Change) {
        assert(s.round < sheet_rounds_max);
        assert((s.round == 1) == (s.asking != null)); // Asked on the second round only
        const e = s.e;
        s.list = book_actions.options(e, s.asking, platform.offers, &s.list_buffer);
        assert(s.list.len <= s.list_buffer.len);
        // A book being downloaded has nothing to pick: its card says so, and a tap
        // above it closes it
        const subtitle = book_actions.subtitle(&s.subtitle_buffer, e, s.asking, platform.offers);
        const rows = book_actions.rows(s.list, platform.offers, &s.row_buffer);
        s.card = card_screen.over(s.a, s.background, e.title, subtitle, rows, null);
        s.phase = .card;
        return .{ .push = screen.open(&s.card, &s.card_ending) };
    }

    pub fn on_resume(s: *Sheet) !screen.Step(Change) {
        assert(s.background.holds(&s.a.display)); // What its cards sit over
        switch (s.phase) {
            .card => {
                const picked = switch (s.card_ending.?) {
                    .done => |picked| picked,
                    .closed, .interrupted => {
                        try card_screen.closed(s.a, s.background);
                        return .{ .done = .none };
                    },
                };
                assert(picked < s.list.len);
                const option = s.list[picked];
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

    /// The books on this device, their ids in the library's scratch, where the series
    /// lists are made too, all emptied when they end: null, the log saying so, when
    /// there's no room there for them all.
    fn local_books(s: *Sheet) ?books.LocalBooks {
        const scratch = &s.a.regions.library_scratch_budget;
        assert(scratch.live == 0); // The library is read in it only between screens
        scratch.restart();
        assert(s.a.regions.book.empty()); // Never beside an open book, as setup.zig counts
        const listed = s.lib.local_books(scratch.allocator()) catch |err| {
            std.debug.print("series: books not listed ({s})\n", .{@errorName(err)});
            scratch.reset(.give_back);
            return null;
        };
        assert(listed.count() == s.lib.local_count());
        return listed;
    }

    /// What the action picked on the card does.
    fn act(s: *Sheet, option: book_actions.Option) screen.Step(Change) {
        const a = s.a;
        const e = s.e;
        switch (option) {
            .cancel => return .{ .done = .none },
            .remove, .hide => |asked| {
                assert(s.asking == null);
                s.asking = if (asked == .remove) .remove else .hide;
                s.round += 1;
                return s.show_round();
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
                std.debug.print("shown again: {s}\n", .{e.title});
                return .{ .done = .reload };
            },
            .confirm_hide => {
                assert(s.asking == .hide);
                if (!hide(a, e)) return .{ .done = .not_hidden };
                std.debug.print("hidden: {s}\n", .{e.title});
                return .{ .done = .reload };
            },
            .confirm_remove => {
                assert(s.asking == .remove);
                assert(e.in_store()); // Only a store's own book is offered it
                platform.store.remove_download(e);
                std.debug.print("removed download: {s}\n", .{e.title});
                return .{ .done = .other };
            },
            .download => return .{ .done = download(e) },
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
    std.debug.print("up next: {s}\n", .{next.title});
    // Over the page just left, kept apart from the screen for the card's dimming
    offer.under = a.display.keep_screen();
    // Its cover beside the title, half the grid's size, when it has one
    const cover_width = style.cover.width / 2;
    const cover_height = style.cover.height / 2;
    offer.small = null;
    if (next.cover_picture()) |t| {
        const size = cover_image.Size{ .width = cover_width, .height = cover_height };
        offer.small = cover_image.load(a.alloc, t, size);
    }
    var book_cover: ?card.Cover = null;
    if (offer.small) |pixels| {
        assert(pixels.len == cover_width * cover_height);
        book_cover = .{ .pixels = pixels, .width = cover_width, .height = cover_height };
    }
    const rows = &up_next_rows;
    offer.card = card_screen.over(a, offer.under, next.title, offer.subtitle, rows, book_cover);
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
