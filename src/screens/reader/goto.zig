//! Go To: the contents, or the bookmarks and highlights, over the page.
//! Returns the page to jump to, if any.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.goto);
const book_model = @import("../../model/book.zig");
const goto = @import("../../ui/goto.zig");
const highlights = @import("../../model/highlights.zig");
const app = @import("../../app.zig");
const display = @import("../../display.zig");
const sess = @import("session.zig");
const chapters_mod = @import("chapters.zig");
const screen = @import("../screen.zig");

const excerpt_bytes = 160;

/// Go To, to open over the page (`screen.open`), its rows in `alloc`: done with the
/// page of the row tapped.
pub fn make(
    a: *app.App,
    s: *sess.Session,
    alloc: std.mem.Allocator,
    chapters: []const book_model.Chapter,
) !GoTo {
    assert(s.current < s.paging.pages.len);
    assert(chapters.len <= std.math.maxInt(u32));
    const reading = goto.current(chapters, s.paging.pages[s.current].para);
    if (reading) |r| assert(r < chapters.len);
    return .{
        .a = a,
        .background = try s.lend_current(),
        .contents = try contents_rows(alloc, s, chapters),
        .notes = try notes_rows(alloc, s),
        .reading = reading,
        .pages = .{ .page = if (reading) |r| goto.lines.list_page_of(r) else 0 },
    };
}

/// Two lists under the toolbar: the contents, with the chapter being read marked, and
/// the bookmarks and highlights. The page of the row tapped.
pub const GoTo = struct {
    pub const Result = u32;
    a: *app.App,
    background: display.Backdrop, // The page under it
    contents: []const goto.Row,
    notes: []const goto.Row,
    reading: ?u32, // The chapter being read, in the contents
    tab: goto.Tab = .contents,
    pages: goto.Pages(goto.lines),

    fn list(go: *const GoTo) []const goto.Row {
        if (go.reading) |r| assert(r < go.contents.len);
        return if (go.tab == .contents) go.contents else go.notes;
    }

    pub fn draw(go: *GoTo, _: screen.Part) !void {
        const a = go.a;
        assert(goto.top < a.display.screen.height);
        const page = a.display.compose(go.background);
        // The toolbar stays drawn above, from what's on screen now
        const toolbar_bytes = goto.top * a.display.screen.stride;
        @memcpy(page.buf[0..toolbar_bytes], a.display.screen.pixels[0..toolbar_bytes]);
        // The chapter being read is marked in the contents only
        const marked = go.tab == .contents and go.reading != null;
        try goto.render(
            a.ui,
            page,
            go.tab,
            go.list(),
            if (marked) go.reading.? else null,
            go.pages.page,
        );
        a.display.put_composed();
        try a.display.show_band(goto.top, a.display.screen.height - goto.top);
    }

    pub fn on_tap(go: *GoTo, t: screen.Tap) !screen.Step(u32) {
        const rows = go.list();
        // Pages turn only within the list, and open on one of its rows
        const count: u32 = @intCast(rows.len);
        assert(go.pages.page <= goto.lines.list_page_of(count));
        switch (go.pages.tap(t.x, t.y, count)) {
            .none => return .stay,
            .close => return .close,
            .turned => return .{ .redraw = .all },
            .row => |i| {
                assert(i < rows.len);
                const page = rows[i].page;
                log.info(
                    "goto {s} row {d} of {d}: page {d}",
                    .{ @tagName(go.tab), i + 1, rows.len, page + 1 },
                );
                return .{ .done = page };
            },
            .tab => |tab| {
                if (tab == go.tab) return .stay;
                go.tab = tab;
                const reading_page = if (go.reading) |r| goto.lines.list_page_of(r) else 0;
                go.pages.page = if (tab == .contents) reading_page else 0;
                return .{ .redraw = .all };
            },
        }
    }
};

fn contents_rows(
    alloc: std.mem.Allocator,
    s: *const sess.Session,
    chapters: []const book_model.Chapter,
) ![]goto.Row {
    assert(s.paging.pages.len > 0);
    const out = try alloc.alloc(goto.Row, chapters.len);
    for (chapters, out) |c, *r| {
        // Where the toolbar's chapter skip goes too (chapters.zig `skip`)
        const page = chapters_mod.page_of(s.paging.pages, c);
        r.* = .{ .label = c.title, .page = page, .depth = c.depth };
    }
    return out;
}

const Placed = struct { para: u32, byte: u32, row: goto.Row };

fn before(_: void, x: Placed, y: Placed) bool {
    if (x.para != y.para) return x.para < y.para;
    return x.byte < y.byte;
}

/// Bookmarks and highlights in reading order, each with the text where it starts.
fn notes_rows(alloc: std.mem.Allocator, s: *const sess.Session) ![]goto.Row {
    assert(s.paging.pages.len > 0);
    var placed: std.ArrayList(Placed) = .empty;
    for (s.notes.bookmarks.items) |b| {
        const words = highlights.excerpt(s.paragraphs[b.para].text[b.byte..], excerpt_bytes);
        const page = book_model.page_containing(s.paging.pages, b.para, b.byte);
        try placed.append(alloc, .{
            .para = b.para,
            .byte = b.byte,
            .row = .{ .label = words, .page = page, .mark = .bookmark },
        });
    }
    // A highlight has a mark per paragraph it covers; list it once, from its start.
    for (s.notes.highlights.items, 0..) |h, i| {
        if (!highlights.first_of_id(s.notes.highlights.items, @intCast(i))) continue;
        const span = highlights.extent(s.notes.highlights.items, h.id) orelse continue;
        const para = s.paragraphs[span.first_para].text;
        const last = if (span.last_para == span.first_para) span.last_byte else para.len;
        const end = @min(last, para.len);
        const start = @min(span.first_byte, end); // A damaged record can end before it starts
        assert(start <= end);
        const words = highlights.excerpt(para[start..end], excerpt_bytes);
        const page = book_model.page_containing(s.paging.pages, span.first_para, span.first_byte);
        try placed.append(alloc, .{
            .para = span.first_para,
            .byte = span.first_byte,
            .row = .{ .label = words, .page = page, .mark = .highlight },
        });
    }
    std.mem.sort(Placed, placed.items, {}, before);
    if (placed.items.len > 1) {
        const earlier = placed.items[0 .. placed.items.len - 1];
        for (earlier, placed.items[1..]) |x, y| assert(!before({}, y, x));
    }
    const out = try alloc.alloc(goto.Row, placed.items.len);
    for (placed.items, out) |p, *r| r.* = p.row;
    assert(out.len == placed.items.len);
    return out;
}
