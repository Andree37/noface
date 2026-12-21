//! The Sources page, opened from the library's panel: the reading lists followed, each
//! with how many of its posts wait to be got, then the catalogs browsed (opds_catalogs.zig),
//! a page of them at a time read from disk. A list tapped shows its articles alone in
//! the library, and a catalog tapped is browsed; a list held asks whether to stop
//! following it, and a catalog held whether to type the address its search results are
//! at (its line's search, screens/opds_search.zig `AddressEntry`), or remove it; Check
//! now and Add are the library's to do once the page has closed, as a check runs while
//! the library is in front (screens/library.zig `sources_ended`).
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../app.zig");
const card = @import("../ui/card.zig");
const card_screen = @import("card.zig");
const display = @import("../display.zig");
const goto = @import("../ui/goto.zig");
const input_mod = @import("../input/action.zig");
const input_modes = @import("../input/modes.zig");
const line_of = @import("../text/line.zig").of;
const reading_lists = @import("../reading_lists.zig");
const opds_catalogs = @import("../opds_catalogs.zig");
const source_lines = @import("../source_lines.zig");
const screen = @import("screen.zig");
const sources_ui = @import("../ui/sources.zig");
const opds_search = @import("opds_search.zig");
const url = @import("../web/url.zig");

/// How the page ended, but for closing: a list or a catalog tapped, by its row among
/// its kind's on the page shown, or one of its buttons.
pub const Chosen = union(enum) { list: u32, catalog: u32, check, add };

/// The page, its first rows read.
pub fn make(a: *app.App) Sources {
    var s: Sources = .{ .a = a };
    s.read();
    return s;
}

/// A row of the page shown: a list's, or a catalog's, by its place among its kind's.
const Row = union(enum) { list: u32, catalog: u32 };

/// The rows a card asking to stop following a list has: Stop following, then Cancel;
/// and one asking what to do with a catalog: set its Search address, Remove catalog, or
/// Cancel.
const list_rows = [_]card.Row{
    .{ .label = "Stop following", .danger = true },
    .{ .label = "Cancel" },
};
const catalog_rows = [_]card.Row{
    .{ .label = "Search address" },
    .{ .label = "Remove catalog", .danger = true },
    .{ .label = "Cancel" },
};
const Choice = enum { search_address, remove, cancel };
/// The options of each card, a row each.
const list_choices = [_]Choice{ .remove, .cancel };
const catalog_choices = [_]Choice{ .search_address, .remove, .cancel };

comptime {
    // A row an option, the one that removes marked
    assert(list_rows.len == list_choices.len);
    assert(catalog_rows.len == catalog_choices.len);
    assert(list_rows[0].danger);
    assert(catalog_rows[1].danger);
    assert(catalog_choices[1] == .remove);
}

pub const Sources = struct {
    pub const Result = Chosen;
    /// A row is held as well as tapped, as a book in the library is.
    pub const touches = input_modes.Modes.held;
    a: *app.App,
    pages: goto.Pages(goto.lines) = .{},
    /// The lists of the page shown, read from disk, with their posts waiting, and how
    /// many are followed in all; then the catalogs on the rows left, and how many there
    /// are in all.
    lists: [goto.lines.rows]source_lines.Named = undefined,
    lists_waiting: [goto.lines.rows]u32 = @splat(0),
    lists_filled: u32 = 0,
    lists_count: u32 = 0,
    catalogs: [goto.lines.rows]opds_catalogs.Catalog = undefined,
    catalogs_filled: u32 = 0,
    catalogs_count: u32 = 0,
    /// The row held, on the page shown, while its card asks what to do with it.
    held: Row = .{ .list = 0 },
    under: display.Backdrop = undefined,
    asking: card_screen.Card = undefined,
    asking_ending: ?screen.Ending(u32) = null,
    /// A held catalog's search address typed (screens/opds_search.zig), and which screen
    /// over the page is open.
    address: opds_search.AddressEntry = undefined,
    address_ending: ?screen.Ending(opds_search.Address) = null,
    over: enum { asking, address } = .asking,

    /// The rows of both kinds, in all.
    fn count(s: *const Sources) u32 {
        return s.lists_count + s.catalogs_count;
    }

    /// The page shown read again from disk: the last one there is, should the rows be
    /// fewer than it now.
    fn read(s: *Sources) void {
        assert(s.a.state_dir.len > 0);
        s.read_page();
        // The page past the last now, a row on it gone: the last read instead, once the
        // count says which that is
        const last = goto.lines.page_count(s.count()) - 1;
        if (s.pages.page > last) {
            s.pages.page = last;
            s.read_page();
        }
        // Every page but the last is full
        const filled = s.lists_filled + s.catalogs_filled;
        assert(filled == @min(goto.lines.rows, s.count() -| s.pages.page * goto.lines.rows));
    }

    /// The page `pages.page` says read: the lists from its first row on, then the
    /// catalogs from where they start among its rows, on the rows the lists leave.
    fn read_page(s: *Sources) void {
        const dir = s.a.state_dir;
        const first = s.pages.page * goto.lines.rows;
        const lists = reading_lists.sources(dir, first, &s.lists, &s.lists_waiting);
        s.lists_filled = lists.filled;
        s.lists_count = lists.count;
        const left = goto.lines.rows - lists.filled;
        const catalogs_first = first -| lists.count; // Among the catalogs
        const catalogs = opds_catalogs.store.page(dir, catalogs_first, s.catalogs[0..left]);
        s.catalogs_filled = catalogs.filled;
        s.catalogs_count = catalogs.count;
        // The catalogs follow the lists: none on a page before the last list's
        if (s.catalogs_filled > 0) assert(first + s.lists_filled >= s.lists_count);
        assert(s.lists_filled + s.catalogs_filled <= goto.lines.rows);
    }

    /// What row `row` of the page shown holds.
    fn row_of(s: *const Sources, row: u32) Row {
        assert(row < s.lists_filled + s.catalogs_filled);
        if (row < s.lists_filled) return .{ .list = row };
        return .{ .catalog = row - s.lists_filled };
    }

    /// The list on row `row` of the lists of the page shown.
    fn list(s: *const Sources, row: u32) *const source_lines.Named {
        assert(row < s.lists_filled);
        return &s.lists[row];
    }

    /// The catalog on row `row` of the catalogs of the page shown.
    fn catalog(s: *const Sources, row: u32) *const opds_catalogs.Catalog {
        assert(row < s.catalogs_filled);
        return &s.catalogs[row];
    }

    pub fn draw(s: *Sources, _: screen.Part) !void {
        assert(s.lists_filled + s.catalogs_filled <= goto.lines.rows);
        var rows: [goto.lines.rows]goto.Row = undefined;
        var notes: [goto.lines.rows][note_bytes_max]u8 = undefined;
        const filled = s.lists_filled + s.catalogs_filled;
        for (0..filled) |i| {
            rows[i] = switch (s.row_of(@intCast(i))) {
                .list => |row| .{
                    .label = s.list(row).name(),
                    .page = 0,
                    .note = waiting_note(&notes[i], s.lists_waiting[row]),
                },
                .catalog => |row| .{ .label = s.catalog(row).name(), .page = 0, .note = "Catalog" },
            };
        }
        var about_buffer: [about_bytes_max]u8 = undefined;
        const page = s.a.display.on_screen();
        const shown = rows[0..filled];
        const said = s.about(&about_buffer);
        try sources_ui.render(s.a.ui, page, said, shown, s.count(), s.pages.page);
        try s.a.display.show_band(0, s.a.display.screen.height);
        assert(shown.len <= s.count());
    }

    /// The line under the heading: what the page is for, with nothing on it, else how
    /// many lists are followed and catalogs listed.
    fn about(s: *const Sources, buffer: *[about_bytes_max]u8) []const u8 {
        if (s.count() == 0) return "Follow a site's feed, or add a catalog of books.";
        const plural = if (s.catalogs_count == 1) "" else "s";
        const lists = s.lists_count;
        const catalogs = s.catalogs_count;
        const hold_note = " Hold one to remove it.";
        var said: []const u8 = undefined;
        if (catalogs == 0) {
            said = line_of(buffer, "{d} followed." ++ hold_note, .{lists});
        } else if (lists == 0) {
            said = line_of(buffer, "{d} catalog{s}." ++ hold_note, .{ catalogs, plural });
        } else {
            said = line_of(buffer, about_format, .{ lists, catalogs, plural });
        }
        assert(said.len > 0);
        return said;
    }

    pub fn on_tap(s: *Sources, t: screen.Tap) !screen.Step(Chosen) {
        assert(s.lists_filled + s.catalogs_filled <= s.count());
        assert(s.pages.page < goto.lines.page_count(s.count())); // A page there is
        if (sources_ui.hit(t.x, t.y)) |button| return .{ .done = switch (button) {
            .check => .check,
            .add => .add,
        } };
        return switch (s.pages.tap(t.x, t.y, s.count())) {
            .none, .tab => .stay,
            .close => .close, // "Library" along the top
            .turned => turned: {
                s.read();
                break :turned .{ .redraw = .all };
            },
            .row => |index| .{ .done = switch (s.row_of(s.on_page(index))) {
                .list => |row| .{ .list = row },
                .catalog => |row| .{ .catalog = row },
            } },
        };
    }

    /// A row held asks first whether to stop following its list, or remove its
    /// catalog: set its search address, or remove it; anything else held is a tap.
    pub fn on_action(s: *Sources, action: input_mod.Action) !screen.Step(Chosen) {
        if (action != .hold) return .stay; // A finger followed after a hold does nothing
        const h = action.hold;
        const as_tap: screen.Tap = .{ .x = h.x, .y = h.y, .us = 0 };
        const index = switch (goto.lines.hit(h.x, h.y, s.pages.page, s.count())) {
            .row => |index| index,
            .none, .close, .tab, .prev, .next => return s.on_tap(as_tap),
        };
        // A button's place is above the list: a held row is never one
        assert(sources_ui.hit(h.x, h.y) == null);
        s.held = s.row_of(s.on_page(index));
        s.under = s.a.display.keep_screen();
        const name = switch (s.held) {
            .list => |row| s.list(row).name(),
            .catalog => |row| s.catalog(row).name(),
        };
        const note = switch (s.held) {
            .list => list_note,
            .catalog => catalog_note,
        };
        const rows: []const card.Row = switch (s.held) {
            .list => &list_rows,
            .catalog => &catalog_rows,
        };
        s.asking = card_screen.over(s.a, s.under, name, note, rows, null);
        s.over = .asking;
        return .{ .push = screen.open(&s.asking, &s.asking_ending) };
    }

    /// The screen over the page ended: the card asking about the row held, or a held
    /// catalog's search address typed.
    pub fn on_resume(s: *Sources) !screen.Step(Chosen) {
        assert(s.lists_filled + s.catalogs_filled <= goto.lines.rows);
        return switch (s.over) {
            .asking => s.asked(),
            .address => s.address_typed(),
        };
    }

    /// The card asking about the row held ended: its list followed no more, or its
    /// catalog removed, the page read again; or the catalog's search address to type.
    fn asked(s: *Sources) screen.Step(Chosen) {
        assert(s.asking_ending != null); // Its card ended
        card_screen.closed_quietly(s.a, s.under);
        const dir = s.a.state_dir;
        const choices: []const Choice = switch (s.held) {
            .list => &list_choices,
            .catalog => &catalog_choices,
        };
        switch (card_screen.picked(Choice, s.asking_ending.?, choices) orelse .cancel) {
            .cancel => {},
            // Unwritten, the row shows still there when read again below, and the log
            // says so (`unfollow`, `remove`)
            .remove => switch (s.held) {
                .list => |row| _ = reading_lists.unfollow(dir, s.list(row).key),
                .catalog => |row| _ = opds_catalogs.remove(dir, s.catalog(row).key),
            },
            .search_address => return s.address_asked(s.held.catalog),
        }
        s.read();
        return .{ .redraw = .all };
    }

    /// The search address of the catalog on row `row` of the catalogs shown to type,
    /// from the one its line gives, if any.
    fn address_asked(s: *Sources, row: u32) screen.Step(Chosen) {
        assert(s.held == .catalog); // Asked only of a catalog's card
        const catalog_held = s.catalog(row);
        var address_buffer: [url.address_bytes_max]u8 = undefined;
        var search_buffer: [url.address_bytes_max]u8 = undefined;
        const dir = s.a.state_dir;
        const found = opds_catalogs.listed(dir, catalog_held.key, &address_buffer, &search_buffer);
        const line = found orelse {
            s.read(); // Listed no more
            return .{ .redraw = .all };
        };
        s.address = opds_search.make_address(s.a, catalog_held.name(), line.search);
        s.over = .address;
        return .{ .push = screen.open(&s.address, &s.address_ending) };
    }

    /// A held catalog's search address typed, or not: its line written with it, the
    /// page read again.
    fn address_typed(s: *Sources) screen.Step(Chosen) {
        assert(s.address_ending != null);
        assert(s.held == .catalog);
        switch (s.address_ending.?) {
            // Unwritten, the log says so (`set_search`)
            .done => |typed| {
                const key = s.catalog(s.held.catalog).key;
                _ = opds_catalogs.set_search(s.a.state_dir, key, typed.slice());
            },
            .closed, .interrupted => {},
        }
        s.over = .asking;
        s.read();
        return .{ .redraw = .all };
    }

    /// Row `index` of the whole page's rows, as its row on the page shown.
    fn on_page(s: *const Sources, index: u32) u32 {
        const first = s.pages.page * goto.lines.rows;
        assert(index >= first);
        assert(index - first < s.lists_filled + s.catalogs_filled); // A row tapped is one
        return index - first;
    }
};

/// What a list's row says on its right: how many of its posts wait, when any do.
fn waiting_note(buffer: *[note_bytes_max]u8, waiting: u32) []const u8 {
    if (waiting == 0) return "";
    const note = line_of(buffer, "{d} new", .{waiting});
    assert(note.len > 0);
    return note;
}

/// What the cards asking about a row say under its name.
const list_note = "Stop following it? Its saved articles stay.";
const catalog_note = "Set where it's searched, or remove it. Books got from it stay.";

/// The most a row's note takes: "N new".
const note_bytes_max = std.fmt.count("{d} new", .{std.math.maxInt(u32)});
/// The longest line under the heading, with rows of both kinds, and the most it takes.
const about_format = "{d} followed, {d} catalog{s}. Hold one to remove it.";
const about_bytes_max = std.fmt.count(about_format, .{
    std.math.maxInt(u32),
    std.math.maxInt(u32),
    "s",
});
