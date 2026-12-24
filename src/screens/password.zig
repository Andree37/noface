//! A book's password typed on the keyboard, for a PDF locked to open: shown as dots, kept
//! only in memory, and handed to the library, which opens the book with it. Said when
//! the last one typed didn't open it.
const std = @import("std");
const assert = std.debug.assert;
const keyboard = @import("../ui/keyboard.zig");
const search_sheet = @import("../ui/search_sheet.zig");
const style = @import("../ui/style.zig");
const app = @import("../app.zig");
const screen = @import("screen.zig");
const typing = @import("typing.zig");
const input_mod = @import("../input/action.zig");
const search = @import("../model/search.zig");
const Query = search.Query;

/// The dot shown for each character typed, here and for a PIN (screens/pin.zig).
pub const dot = "\u{2022}";

/// What the sheet says under its field: why it's asked, or that the last one was wrong.
pub const Ask = enum { first, wrong };

pub const Entry = struct {
    pub const Result = Query;
    pub const touches = typing.touches;
    /// Drawn under the status strip (`search_sheet.top`), which goes on being read.
    pub const leaves_strip = true;
    a: *app.App,
    ask: Ask,
    typed: Query = .{},
    typist: typing.Typist = .{ .keys = .{ .enter = .open } },

    pub fn draw(e: *Entry, part: screen.Part) !void {
        assert(e.typed.len <= e.typed.buf.len);
        const a = e.a;
        const page = a.display.on_screen();
        var dots_buffer: [search.query_bytes_max * dot.len]u8 = undefined;
        const dots = shown(&dots_buffer, e.typed.slice());
        const top = search_sheet.top;
        assert(dots.len % dot.len == 0); // Whole dots, a character each
        try search_sheet.render_bar(a.ui, page, top, dots, "Password", .none);
        const note_height = keyboard.top - search_sheet.content_top;
        page.fill_rect(0, search_sheet.content_top, page.width, note_height, style.white);
        const note = switch (e.ask) {
            .first => "This book is locked with a password.",
            .wrong => "That password didn't open it. Try again.",
        };
        try a.ui.small.draw(page, style.margin, search_sheet.note_baseline(a.ui.small, 0), note);
        const keys_due = e.typist.redraw_keys(part == .all);
        if (keys_due) try keyboard.render(a.ui, page, e.typist.keys);
        const bottom: u32 = if (keys_due) a.display.screen.height else keyboard.top;
        assert(bottom > top);
        try a.display.show_band(top, bottom - top);
    }

    pub fn on_tap(e: *Entry, t: screen.Tap) !screen.Step(Query) {
        assert(e.typed.len <= e.typed.buf.len);
        // Above the sheet, the library's strip, which a tap leaves be, as the library's
        // search does: only Cancel closes it
        if (search_sheet.bar_hit(search_sheet.top, t.x, t.y)) |h| {
            return if (h == .cancel) .close else .stay;
        }
        return e.edited(e.typist.tap(&e.typed, t.x, t.y, typing.anything));
    }

    /// A key held: its accents, as a password may have them.
    pub fn on_action(e: *Entry, action: input_mod.Action) !screen.Step(Query) {
        if (action != .hold) return .stay;
        const h = action.hold;
        if (h.y < keyboard.top) return e.on_tap(.{ .x = h.x, .y = h.y, .us = 0 });
        return e.edited(e.typist.hold(&e.typed, h.x, h.y, typing.anything));
    }

    /// What a key did: the password for Enter, when something's typed; else redrawn.
    fn edited(e: *Entry, edit: typing.Edit) screen.Step(Query) {
        assert(e.typed.len <= e.typed.buf.len);
        if (edit.enter and e.typed.len > 0) return .{ .done = e.typed };
        return .{ .redraw = .changing };
    }
};

/// A dot for each character of `typed`, never the characters themselves.
pub fn shown(buffer: []u8, typed: []const u8) []const u8 {
    const count = std.unicode.utf8CountCodepoints(typed) catch typed.len;
    assert(count * dot.len <= buffer.len);
    for (0..count) |i| @memcpy(buffer[i * dot.len ..][0..dot.len], dot);
    return buffer[0 .. count * dot.len];
}

test "a password shows as a dot a character" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings(dot ++ dot ++ dot, shown(&buffer, "a\u{e9}b"));
    try std.testing.expectEqualStrings("", shown(&buffer, ""));
}
