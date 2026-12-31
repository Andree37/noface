//! Search: type a word, see where it appears, and jump there. The last query stays for the
//! next search in this book.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.search);
const line_of = @import("../../text/line.zig").of;
const goto = @import("../../ui/goto.zig");
const keyboard = @import("../../ui/keyboard.zig");
const search_sheet = @import("../../ui/search_sheet.zig");
const style = @import("../../ui/style.zig");
const toolbar = @import("../../ui/toolbar.zig");
const search = @import("../../model/search.zig");
const unicode = @import("../../text/unicode.zig");
const book_model = @import("../../model/book.zig");
const Page = @import("../../gfx/page.zig").Page;
const app = @import("../../app.zig");
const sess = @import("session.zig");
const screen = @import("../screen.zig");
const typing = @import("../typing.zig");
const input_mod = @import("../../input/action.zig");

/// The most results a search lists.
const results_max = 500;
/// A result's line, which holds its match past its lead in and a character cut at its end.
const snippet_bytes = 160;

comptime {
    assert(snippet_bytes > search.snippet_lead + unicode.character_bytes_max);
}
/// The sheet starts under the reader's status row, so is drawn and hit-tested from there.
const sheet_top = toolbar.status_row;

comptime {
    assert(sheet_top <= search_sheet.top);
    assert(search_sheet.content_top < keyboard.top);
    assert(search_sheet.content_top < goto.list_top);
}

/// Searching the book, to open over the page, its results in `alloc`: typing, from the
/// search `last` on, then the results. Done with the page of the result tapped.
pub fn make(
    a: *app.App,
    s: *sess.Session,
    last: *search.Query,
    alloc: std.mem.Allocator,
) Search {
    assert(s.paging.pages.len > 0);
    assert(s.current < s.paging.pages.len);
    return .{ .a = a, .s = s, .last = last, .typed = last.*, .alloc = alloc };
}

pub const Search = struct {
    pub const Result = u32;
    pub const touches = typing.touches;
    a: *app.App,
    s: *sess.Session,
    /// The reader's last search, written only when Enter searches, so a search given up
    /// keeps the one before.
    last: *search.Query,
    /// What's typed in the bar, from the last search on.
    typed: search.Query,
    alloc: std.mem.Allocator,
    typist: typing.Typist = .{},
    shown: Shown = .keyboard,
    /// The last search's results, in `alloc`, kept while the keyboard is over them and let
    /// go of when another search replaces them.
    found: []const goto.Row = &.{},

    /// Under the bar: the keyboard, or a search's results, a page of them at a time.
    const Shown = union(enum) {
        keyboard,
        results: struct { rows: []const goto.Row, pages: goto.Pages(goto.lines) = .{} },
    };

    /// The bar always; under it the results, or the keyboard when all is drawn or its keys
    /// changed.
    pub fn draw(se: *Search, part: screen.Part) !void {
        const a = se.a;
        assert(a.display.screen.height > search_sheet.content_top);
        const page = a.display.on_screen();
        const top = sheet_top;
        const query = se.typed.slice();
        try search_sheet.render_bar(a.ui, page, top, query, "Search this book", .search);
        const keys_due = se.shown == .keyboard and se.typist.redraw_keys(part == .all);
        if (part == .all) switch (se.shown) {
            .keyboard => {
                const keyboard_gap = keyboard.top - search_sheet.content_top;
                page.fill_rect(0, search_sheet.content_top, page.width, keyboard_gap, style.white);
            },
            .results => |r| try se.draw_results(page, r.rows, r.pages),
        };
        if (keys_due) try keyboard.render(a.ui, page, se.typist.keys);
        const all = part == .all or keys_due;
        const bottom: u32 = if (all) a.display.screen.height else search_sheet.content_top;
        try a.display.show_band(top, bottom - top);
    }

    fn draw_results(
        se: *Search,
        page: Page,
        rows: []const goto.Row,
        pages: goto.Pages(goto.lines),
    ) !void {
        assert(rows.len <= results_max);
        const a = se.a;
        const count_height = goto.list_top - search_sheet.content_top;
        page.fill_rect(0, search_sheet.content_top, page.width, count_height, style.white);
        var count_buffer: [32]u8 = undefined;
        const n = rows.len;
        var count: []const u8 = std.fmt.comptimePrint("{d}+ results", .{results_max});
        if (n < results_max) {
            const plural = if (n == 1) "" else "s";
            count = line_of(&count_buffer, "{d} result{s}", .{ n, plural });
        }
        const baseline = a.ui.caption.centred_baseline(search_sheet.content_top, count_height);
        try a.ui.caption.draw(page, style.margin, baseline, count);
        const empty = "No matches in this book.";
        const shown = goto.lines.on_page(rows, pages.page);
        try goto.render_list(a.ui, page, shown, @intCast(rows.len), null, pages.page, empty);
    }

    /// A tap in the bar's field brings the keyboard back over the results.
    pub fn on_tap(se: *Search, t: screen.Tap) !screen.Step(u32) {
        assert(se.s.current < se.s.paging.pages.len);
        const above_the_sheet = t.y < sheet_top;
        if (above_the_sheet) return .close;
        if (search_sheet.bar_hit(sheet_top, t.x, t.y)) |h| {
            if (h == .cancel) return .close;
            if (se.shown == .keyboard) return .stay;
            se.shown = .keyboard;
            return .{ .redraw = .all };
        }
        return switch (se.shown) {
            .keyboard => se.on_keyboard(t),
            .results => |*r| se.on_results(t, r.rows, &r.pages),
        };
    }

    /// A key held shows its letter's accents; held anywhere else, it's a tap there. No
    /// other action does anything here.
    pub fn on_action(se: *Search, action: input_mod.Action) !screen.Step(u32) {
        if (action != .hold) return .stay;
        const h = action.hold;
        if (se.shown == .keyboard and h.y >= keyboard.top) {
            return se.keyboard_edit(se.typist.hold(&se.typed, h.x, h.y, typing.anything));
        }
        return se.on_tap(.{ .x = h.x, .y = h.y, .us = 0 });
    }

    fn on_keyboard(se: *Search, t: screen.Tap) !screen.Step(u32) {
        assert(se.shown == .keyboard);
        return se.keyboard_edit(se.typist.tap(&se.typed, t.x, t.y, typing.anything));
    }

    /// What a key did, as the screen goes on: Enter searches, any other key is drawn.
    fn keyboard_edit(se: *Search, edit: typing.Edit) !screen.Step(u32) {
        assert(se.shown == .keyboard);
        if (!edit.enter) return if (edit.any()) .{ .redraw = .changing } else .stay;
        const words = se.typed.words();
        if (words.len == 0) return .stay;
        se.last.* = se.typed;
        se.alloc.free(se.found);
        se.found = &.{};
        const rows = try find(se.alloc, se.s, words);
        se.found = rows;
        assert(rows.len <= results_max);
        log.info("search: {d} results", .{rows.len});
        se.shown = .{ .results = .{ .rows = rows } };
        return .{ .redraw = .all };
    }

    /// A tap under the bar, on the results. None there closes the search.
    fn on_results(
        se: *const Search,
        t: screen.Tap,
        rows: []const goto.Row,
        pages: *goto.Pages(goto.lines),
    ) screen.Step(u32) {
        assert(rows.len <= results_max);
        assert(se.s.paging.pages.len > 0);
        return switch (pages.tap(t.x, t.y, @intCast(rows.len))) {
            .row => |i| row: {
                assert(i < rows.len);
                assert(rows[i].page < se.s.paging.pages.len);
                break :row .{ .done = rows[i].page };
            },
            .turned => .{ .redraw = .all },
            .close, .none, .tab => .stay,
        };
    }
};

/// Where `query` is in the book, a row for each match in `alloc`, up to `results_max`.
fn find(alloc: std.mem.Allocator, s: *const sess.Session, query: []const u8) ![]const goto.Row {
    assert(query.len > 0);
    const matches = try search.find(alloc, s.paragraphs, query, results_max);
    defer alloc.free(matches);
    assert(matches.len <= results_max);
    const rows = try alloc.alloc(goto.Row, matches.len);
    for (matches, rows) |m, *r| {
        const text = s.paragraphs[m.para].text;
        const label = search.snippet(text, m.byte, snippet_bytes);
        const start: u32 = @intCast(@intFromPtr(label.ptr) - @intFromPtr(text.ptr));
        assert(start <= m.byte);
        const at = m.byte - start;
        const shown_len: u32 = @intCast(@min(m.len, label.len - at));
        assert(shown_len > 0);
        r.* = .{
            .label = label,
            .page = book_model.page_containing(s.paging.pages, m.para, m.byte),
            .found = .{ .start = at, .len = shown_len },
        };
    }
    return rows;
}
