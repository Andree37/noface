//! The words a catalog is searched for, typed on the keyboard (screens/opds_browse.zig):
//! shown in the search bar as they're typed, with what's searched under it, and handed
//! to the browsing, which fetches the catalog's results for them.
const std = @import("std");
const assert = std.debug.assert;
const keyboard = @import("../ui/keyboard.zig");
const search_sheet = @import("../ui/search_sheet.zig");
const style = @import("../ui/style.zig");
const app = @import("../app.zig");
const screen = @import("screen.zig");
const typing = @import("typing.zig");
const input_mod = @import("../input/action.zig");
const line_of = @import("../text/line.zig").of;
const source_lines = @import("../source_lines.zig");
const search = @import("../model/search.zig");
const Query = search.Query;

/// Typing the words to search the catalog named `catalog` for.
pub fn make(a: *app.App, catalog: []const u8) Entry {
    assert(catalog.len > 0);
    assert(catalog.len <= source_lines.title_bytes_max);
    var entry: Entry = .{ .a = a };
    entry.note_len = @intCast(line_of(&entry.note_buffer, "Search {s}", .{catalog}).len);
    return entry;
}

pub const Entry = struct {
    pub const Result = Query;
    pub const touches = typing.touches;
    a: *app.App,
    typed: Query = .{},
    typist: typing.Typist = .{ .keys = .{ .enter = .search } },
    /// What's searched, said under the bar.
    note_buffer: [note_bytes_max]u8 = undefined,
    note_len: u32 = 0,

    pub fn draw(e: *Entry, part: screen.Part) !void {
        assert(e.typed.len <= e.typed.buf.len);
        assert(e.note_len > 0);
        const a = e.a;
        const page = a.display.on_screen();
        const top = sheet_from;
        try search_sheet.render_bar(a.ui, page, top, e.typed.slice(), "Words to find", .search);
        const note_height = keyboard.top - search_sheet.content_top;
        page.fill_rect(0, search_sheet.content_top, page.width, note_height, style.white);
        const note = e.note_buffer[0..e.note_len];
        try a.ui.small.draw(page, style.margin, search_sheet.note_baseline(a.ui.small, 0), note);
        const keys_due = e.typist.redraw_keys(part == .all);
        if (keys_due) try keyboard.render(a.ui, page, e.typist.keys);
        const bottom: u32 = if (keys_due) a.display.screen.height else keyboard.top;
        assert(bottom > top);
        try a.display.show_band(top, bottom - top);
    }

    pub fn on_tap(e: *Entry, t: screen.Tap) !screen.Step(Query) {
        assert(e.typed.len <= e.typed.buf.len);
        if (search_sheet.bar_hit(sheet_from, t.x, t.y)) |h| {
            return if (h == .cancel) .close else .stay;
        }
        return e.edited(e.typist.tap(&e.typed, t.x, t.y, typing.anything));
    }

    /// A key held: its accents, as words may have them.
    pub fn on_action(e: *Entry, action: input_mod.Action) !screen.Step(Query) {
        if (action != .hold) return .stay;
        const h = action.hold;
        if (h.y < keyboard.top) return e.on_tap(.{ .x = h.x, .y = h.y, .us = 0 });
        return e.edited(e.typist.hold(&e.typed, h.x, h.y, typing.anything));
    }

    /// What a key did: the words for Search, when something's typed; else redrawn.
    fn edited(e: *Entry, edit: typing.Edit) screen.Step(Query) {
        assert(e.typed.len <= e.typed.buf.len);
        if (edit.enter and e.typed.len > 0) return .{ .done = e.typed };
        return .{ .redraw = .changing };
    }
};

/// Where the sheet is drawn from: the screen's top, as it opens over a catalog's page,
/// which has no status strip to leave showing above it (search_sheet.zig `render_bar`).
const sheet_from = 0;

/// The most the note under the bar takes: the catalog's name, its longest.
const note_bytes_max = "Search ".len + source_lines.title_bytes_max;
