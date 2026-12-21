//! What a catalog is searched by, typed on the keyboard: the words searched for
//! (`Entry`, screens/opds_browse.zig), handed to the browsing, which fetches the
//! catalog's results for them; and the address its results are at (`AddressEntry`,
//! screens/sources.zig), its line's search, refused until it's one. Each shows what's
//! typed in the search bar, with what it's for under it (`draw_typing`).
const std = @import("std");
const assert = std.debug.assert;
const keyboard = @import("../ui/keyboard.zig");
const search_sheet = @import("../ui/search_sheet.zig");
const draw_ui = @import("../ui/draw.zig");
const style = @import("../ui/style.zig");
const app = @import("../app.zig");
const screen = @import("screen.zig");
const typing = @import("typing.zig");
const input_mod = @import("../input/action.zig");
const line_of = @import("../text/line.zig").of;
const source_lines = @import("../source_lines.zig");
const search = @import("../model/search.zig");
const opensearch = @import("../web/opensearch.zig");
const url = @import("../web/url.zig");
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
        assert(e.note_len > 0);
        const note = e.note_buffer[0..e.note_len];
        try draw_typing(e.a, &e.typist, &e.typed, "Words to find", note, part);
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

/// Typing the address the results of the catalog named `catalog` are at, starting from
/// `current`, the one its line gives, where it gives one that fits the field.
pub fn make_address(a: *app.App, catalog: []const u8, current: []const u8) AddressEntry {
    assert(catalog.len > 0);
    assert(catalog.len <= source_lines.title_bytes_max);
    var entry: AddressEntry = .{ .a = a };
    if (current.len <= entry.typed.buf.len) {
        @memcpy(entry.typed.buf[0..current.len], current);
        entry.typed.len = @intCast(current.len);
    }
    entry.said(address_note, .{catalog});
    return entry;
}

/// A catalog's search address as typed (opensearch.zig `typed_template`).
pub const Address = struct {
    buffer: [url.typed_bytes_max]u8 = undefined,
    len: u32 = 0,

    pub fn slice(t: *const Address) []const u8 {
        assert(t.len > 0);
        return t.buffer[0..t.len];
    }
};

pub const AddressEntry = struct {
    pub const Result = Address;
    pub const touches = typing.touches;
    a: *app.App,
    typed: Query = .{},
    typist: typing.Typist = .{ .keys = .{ .enter = .done } },
    /// What's typed for, or why what was typed is refused, said under the bar.
    note_buffer: [note_bytes_max]u8 = undefined,
    note_len: u32 = 0,

    pub fn draw(e: *AddressEntry, part: screen.Part) !void {
        assert(e.note_len > 0);
        const note = e.note_buffer[0..e.note_len];
        try draw_typing(e.a, &e.typist, &e.typed, "Search address", note, part);
    }

    pub fn on_tap(e: *AddressEntry, t: screen.Tap) !screen.Step(Address) {
        assert(e.typed.len <= e.typed.buf.len);
        if (search_sheet.bar_hit(sheet_from, t.x, t.y)) |h| {
            return if (h == .cancel) .close else .stay;
        }
        return e.edited(e.typist.tap(&e.typed, t.x, t.y, typing.anything));
    }

    /// A key held: its accents, as anywhere typing is.
    pub fn on_action(e: *AddressEntry, action: input_mod.Action) !screen.Step(Address) {
        if (action != .hold) return .stay;
        const h = action.hold;
        if (h.y < keyboard.top) return e.on_tap(.{ .x = h.x, .y = h.y, .us = 0 });
        return e.edited(e.typist.hold(&e.typed, h.x, h.y, typing.anything));
    }

    /// What a key did: on Done, the address typed, when it's one a search is made from,
    /// else why not said under the bar; else redrawn.
    fn edited(e: *AddressEntry, edit: typing.Edit) screen.Step(Address) {
        assert(e.typed.len <= e.typed.buf.len);
        if (!edit.enter) return .{ .redraw = .changing };
        var address: Address = .{};
        const made = opensearch.typed_template(&address.buffer, e.typed.slice()) orelse {
            e.said(refused_note, .{});
            return .{ .redraw = .all };
        };
        assert(@intFromPtr(made.ptr) == @intFromPtr(&address.buffer));
        address.len = @intCast(made.len);
        return .{ .done = address };
    }

    /// The note under the bar made `format` of `args`.
    fn said(e: *AddressEntry, comptime format: []const u8, args: anytype) void {
        e.note_len = @intCast(line_of(&e.note_buffer, format, args).len);
        assert(e.note_len > 0);
    }
};

/// What the address's note says: where it goes, and what to type.
const address_note = "{s}'s search results: {{searchTerms}} where the words go";
/// What it says of an address that isn't one a search is made from.
const refused_note = "That's no web address with {{searchTerms}} in it. Type it again.";

/// The search bar with `typed` in it, `hint` when it's empty, `note` under it, and the
/// keyboard as `typist` has it, drawn: all of it, or what changes as it's typed.
fn draw_typing(
    a: *app.App,
    typist: *typing.Typist,
    typed: *const Query,
    hint: []const u8,
    note: []const u8,
    part: screen.Part,
) !void {
    assert(typed.len <= typed.buf.len);
    assert(note.len > 0);
    const page = a.display.on_screen();
    const top = sheet_from;
    try search_sheet.render_bar(a.ui, page, top, typed.slice(), hint, .search);
    const note_height = keyboard.top - search_sheet.content_top;
    page.fill_rect(0, search_sheet.content_top, page.width, note_height, style.white);
    const baseline = search_sheet.note_baseline(a.ui.small, 0);
    const width: f32 = @floatFromInt(page.width - 2 * style.margin);
    try draw_ui.clipped(a.ui.small, page, style.margin, baseline, note, width);
    const keys_due = typist.redraw_keys(part == .all);
    if (keys_due) try keyboard.render(a.ui, page, typist.keys);
    const bottom: u32 = if (keys_due) a.display.screen.height else keyboard.top;
    assert(bottom > top);
    try a.display.show_band(top, bottom - top);
}

/// Where the sheet is drawn from: the screen's top, as it opens over a catalog's page,
/// which has no status strip to leave showing above it (search_sheet.zig `render_bar`).
const sheet_from = 0;

/// The most the note under the bar takes: the catalog's name, its longest, with what's
/// said of it, or the refusal.
const note_bytes_max = @max(
    address_note.len + source_lines.title_bytes_max,
    refused_note.len,
);
