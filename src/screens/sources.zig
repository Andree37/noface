//! The Sources page, opened from the library's panel: the reading lists followed, a page
//! of them at a time read from disk, each with how many of its posts wait to be got. A
//! list tapped shows its articles alone in the library; one held asks whether to stop
//! following it; Check now and Add are the library's to do once the page has closed, as
//! a check runs while the library is in front (screens/library.zig `sources_ended`).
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
const source_lines = @import("../source_lines.zig");
const screen = @import("screen.zig");
const sources_ui = @import("../ui/sources.zig");

/// How the page ended, but for closing: a list tapped, by its row on the page shown, or
/// one of its buttons.
pub const Chosen = union(enum) { list: u32, check, add };

/// The page, its first rows read.
pub fn make(a: *app.App) Sources {
    var s: Sources = .{ .a = a };
    s.read();
    return s;
}

/// The rows a card asking to stop following a list has: Stop following, then Cancel.
const remove_rows = [_]card.Row{
    .{ .label = "Stop following", .danger = true },
    .{ .label = "Cancel" },
};
const Removing = enum { stop, cancel };
const removing = [_]Removing{ .stop, .cancel };

comptime {
    assert(remove_rows.len == removing.len); // A row an option
}

pub const Sources = struct {
    pub const Result = Chosen;
    /// A row is held as well as tapped, as a book in the library is.
    pub const touches = input_modes.Modes.held;
    a: *app.App,
    pages: goto.Pages = .{},
    /// The lists of the page shown, read from disk, and how many are followed in all.
    shown: [goto.rows]source_lines.Named = undefined,
    waiting: [goto.rows]u32 = @splat(0),
    filled: u32 = 0,
    count: u32 = 0,
    /// The row held, on the page shown, while its card asks what to do with it.
    held: u32 = 0,
    under: display.Backdrop = undefined,
    remove: card_screen.Card = undefined,
    remove_ending: ?screen.Ending(u32) = null,

    /// The page shown read again from disk: the last one there is, should the lists be
    /// fewer than it now.
    fn read(s: *Sources) void {
        assert(s.a.state_dir.len > 0);
        const dir = s.a.state_dir;
        var read_now = reading_lists.sources(dir, s.pages.page * goto.rows, &s.shown, &s.waiting);
        // The page past the last now, a list on it no longer followed: the last read
        // instead, once the count says which that is
        const last = goto.page_count(read_now.count) - 1;
        if (s.pages.page > last) {
            s.pages.page = last;
            read_now = reading_lists.sources(dir, last * goto.rows, &s.shown, &s.waiting);
        }
        s.filled = read_now.filled;
        s.count = read_now.count;
        // Every page but the last is full
        assert(s.filled == @min(goto.rows, s.count -| s.pages.page * goto.rows));
    }

    /// The list on row `row` of the page shown.
    fn list(s: *const Sources, row: u32) *const source_lines.Named {
        assert(row < s.filled);
        return &s.shown[row];
    }

    pub fn draw(s: *Sources, _: screen.Part) !void {
        assert(s.filled <= goto.rows);
        var rows: [goto.rows]goto.Row = undefined;
        var notes: [goto.rows][note_bytes_max]u8 = undefined;
        for (s.shown[0..s.filled], s.waiting[0..s.filled], 0..) |*source, waiting, i| {
            const note = if (waiting > 0) line_of(&notes[i], "{d} new", .{waiting}) else "";
            rows[i] = .{ .label = source.name(), .page = 0, .note = note };
        }
        var about_buffer: [about_bytes_max]u8 = undefined;
        const about = if (s.count == 0)
            "Follow a site's feed: its new posts wait under Articles."
        else
            line_of(&about_buffer, "{d} followed. Hold one to stop following it.", .{s.count});
        const page = s.a.display.on_screen();
        const shown = rows[0..s.filled];
        try sources_ui.render(s.a.ui, page, about, shown, s.count, s.pages.page);
        try s.a.display.show_band(0, s.a.display.screen.height);
        assert(shown.len <= s.count);
    }

    pub fn on_tap(s: *Sources, t: screen.Tap) !screen.Step(Chosen) {
        assert(s.filled <= s.count);
        assert(s.pages.page < goto.page_count(s.count)); // A page there is
        if (sources_ui.hit(t.x, t.y)) |button| return .{ .done = switch (button) {
            .check => .check,
            .add => .add,
        } };
        return switch (s.pages.tap(t.x, t.y, s.count)) {
            .none, .tab => .stay,
            .close => .close, // "Library" along the top
            .turned => turned: {
                s.read();
                break :turned .{ .redraw = .all };
            },
            .row => |index| .{ .done = .{ .list = s.on_page(index) } },
        };
    }

    /// A list held asks first whether to stop following it; anything else held is
    /// taken as a tap.
    pub fn on_action(s: *Sources, action: input_mod.Action) !screen.Step(Chosen) {
        if (action != .hold) return .stay; // A finger followed after a hold does nothing
        const h = action.hold;
        const as_tap: screen.Tap = .{ .x = h.x, .y = h.y, .us = 0 };
        const index = switch (goto.hit(h.x, h.y, s.pages.page, s.count)) {
            .row => |index| index,
            .none, .close, .tab, .prev, .next => return s.on_tap(as_tap),
        };
        // A button's place is above the list: a held row is never one
        assert(sources_ui.hit(h.x, h.y) == null);
        s.held = s.on_page(index);
        assert(s.held < s.filled);
        const source = s.list(s.held);
        s.under = s.a.display.keep_screen();
        const subtitle = "Stop following it? Its saved articles stay.";
        s.remove = card_screen.over(s.a, s.under, source.name(), subtitle, &remove_rows, null);
        return .{ .push = screen.open(&s.remove, &s.remove_ending) };
    }

    /// The card asking about the list held ended: stopped following, the page read again.
    pub fn on_resume(s: *Sources) !screen.Step(Chosen) {
        assert(s.remove_ending != null); // Its card, the one screen it opens, ended
        assert(s.held < s.filled);
        card_screen.closed_quietly(s.a, s.under);
        const picked = card_screen.picked(Removing, s.remove_ending.?, &removing);
        if (picked == .stop) {
            // Unwritten, the list shows still followed when read again below, and the
            // log says so (`unfollow`)
            _ = reading_lists.unfollow(s.a.state_dir, s.list(s.held).key);
            s.read();
        }
        return .{ .redraw = .all };
    }

    /// Row `index` of the whole list, as its row on the page shown.
    fn on_page(s: *const Sources, index: u32) u32 {
        const first = s.pages.page * goto.rows;
        assert(index >= first);
        assert(index - first < s.filled); // A row tapped has a list on it
        return index - first;
    }
};

/// The most a row's note takes: "N new".
const note_bytes_max = std.fmt.count("{d} new", .{std.math.maxInt(u32)});
/// The most the line under the heading takes.
const about_bytes_max = std.fmt.count(
    "{d} followed. Hold one to stop following it.",
    .{std.math.maxInt(u32)},
);
