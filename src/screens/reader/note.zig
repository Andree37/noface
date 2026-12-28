//! Notes shown in a panel over the page, from a tapped reference. The reader keeps a
//! Footnote while one is open and brings it the taps on it.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.note);
const book_model = @import("../../model/book.zig");
const Page = @import("../../gfx/page.zig").Page;
const note_rules = @import("../../model/notes.zig");
const notes = @import("../../ui/notes.zig");
const app = @import("../../app.zig");
const sess = @import("session.zig");

/// The note open over the page: its paragraphs, copied to be drawn as a note's text,
/// and the panel on screen.
pub const Footnote = struct {
    parts: [note_rules.max_note_parts]book_model.Paragraph = undefined,
    len: u32 = 0,
    /// The panel's top on screen.
    top: u32 = 0,
    /// Where the next part of a note too long for the panel starts.
    next: ?book_model.Pos = null,

    /// Opens the note at paragraph `target`, a reference's, in a panel over the page.
    pub fn open(f: *Footnote, a: *app.App, s: *sess.Session, target: u32) !void {
        // Layout keeps only references to paragraphs of the book
        assert(target < s.paragraphs.len);
        f.len = note_rules.note_length(s.paragraphs, target);
        assert(f.len > 0);
        assert(f.len <= f.parts.len);
        const sources = s.paragraphs[target..][0..f.len];
        for (sources, f.parts[0..f.len]) |source, *part| {
            part.* = source;
            part.note = false;
            part.note_start = false;
            part.hidden = false; // Shown here, though the book hides it in its text
            part.page_start = false; // A note's parts run on in its panel
            part.links = &.{};
        }
        try f.show(a, s, .{}, null);
    }

    /// A tap at height `y`: on the panel of a note with more to it, shows the next part
    /// in a panel the same height, and is true; false when the tap closes the note.
    pub fn tap(f: *Footnote, a: *app.App, s: *sess.Session, y: i32) !bool {
        assert(f.len > 0);
        assert(f.top <= a.display.screen.height);
        if (y < f.top) return false;
        const next = f.next orelse return false;
        try f.show(a, s, next, a.display.screen.height - f.top);
        return true;
    }

    /// Puts the page back where the panel was, its clock with it.
    pub fn close(f: *Footnote, a: *app.App, s: *sess.Session) !void {
        assert(f.top <= a.display.screen.height);
        assert(s.current < s.paging.pages.len);
        log.info("note closed", .{});
        @memcpy(a.display.screen.pixels, try s.ensure(s.current, s.current));
        a.stamp_clock(); // Over the page, as a turn draws it (session.zig `show`)
        try a.display.show_band(f.top, a.display.screen.height - f.top);
        f.* = .{};
    }

    /// Shows the note from `start`, in a panel of the height it needs or `fixed`.
    fn show(
        f: *Footnote,
        a: *app.App,
        s: *sess.Session,
        start: book_model.Pos,
        fixed: ?u32,
    ) !void {
        assert(f.len > 0);
        assert(f.len <= f.parts.len);
        if (fixed) |height| assert(height <= a.display.screen.height);
        const font = a.note_font;
        const parts = f.parts[0..f.len];
        const whole = a.display.compose(try s.lend_current());
        const stride = a.display.screen.stride;
        const fitted = try notes.fit(font, parts, start, a.display.screen.width, stride, fixed);
        assert(fitted.height <= a.display.screen.height);
        const top = a.display.screen.height - fitted.height;
        const panel = Page{
            .buf = whole.buf[top * stride ..],
            .width = a.display.screen.width,
            .height = fitted.height,
            .stride = stride,
            .shapes = whole.shapes,
        };
        try notes.render(font, a.ui, panel, parts, start, fitted.next != null);
        a.display.put_composed();
        a.stamp_clock(); // The page composed is the book's, its clock not on it
        try a.display.show_band(top, fitted.height);
        f.top = top;
        f.next = fitted.next;
        log.info(
            "note parts {d} panel {d} more {}",
            .{ f.len, fitted.height, fitted.next != null },
        );
    }
};
