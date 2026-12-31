//! The toolbar's bookmark button: marks the page, or unmarks it.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.bookmark);
const book_model = @import("../../model/book.zig");
const bookmarks = @import("../../model/bookmarks.zig");
const app = @import("../../app.zig");
const platform = @import("../../platform.zig");
const records = @import("records.zig");
const sess = @import("session.zig");

/// Adds a bookmark at the top of the page, or removes every one on it, those gone before
/// one that couldn't be. What changed is sent by the device's sync.
pub fn toggle(
    a: *app.App,
    s: *sess.Session,
    alloc: std.mem.Allocator,
) !void {
    assert(s.current < s.paging.pages.len);
    defer a.display.forget_pages();
    const from = s.paging.pages[s.current];
    const to = s.page_end(s.current);
    if (s.is_bookmarked(s.current)) {
        var index: u32 = 0;
        while (index < s.notes.bookmarks.items.len) {
            const b = s.notes.bookmarks.items[index];
            if (!bookmarks.is_on_page(b, from, to)) {
                index += 1;
                continue;
            }
            if (!s.notes.store.remove(.bookmark, b.id)) {
                s.notes.store.sync(a);
                return app.show_notice(a, "This bookmark couldn't be removed.");
            }
            _ = s.notes.bookmarks.orderedRemove(index);
        }
        assert(!s.is_bookmarked(s.current));
        log.info("bookmark removed", .{});
    } else {
        const page_index: u32 = @intCast(s.current);
        const at = first_position(s, page_index) orelse {
            return app.show_notice(a, "This page can't be bookmarked.");
        };
        const point = records.point_for(s, at.para, at.byte) orelse {
            return app.show_notice(a, "This page can't be bookmarked.");
        };
        const prefix = platform.notes.bookmark_prefix;
        const id = try std.fmt.allocPrint(alloc, "{s}{d}", .{ prefix, point.short });
        if (!s.notes.store.put(.bookmark, id, point, point)) {
            return app.show_notice(a, "This bookmark couldn't be saved.");
        }
        try s.notes.bookmarks.append(alloc, .{ .id = id, .para = at.para, .byte = at.byte });
        assert(s.is_bookmarked(s.current));
        log.info("bookmark added", .{});
    }
    s.notes.store.sync(a);
}

/// The first place on a page that the book numbers, past any heading or picture it doesn't,
/// but never on the next page.
fn first_position(s: *const sess.Session, page_index: u32) ?book_model.Pos {
    assert(page_index < s.paging.pages.len);
    const from = s.paging.pages[page_index];
    const to = s.page_end(page_index);
    var para = from.para;
    while (para < s.paragraphs.len) : (para += 1) {
        const byte = if (para == from.para) from.byte else 0;
        const at: book_model.Pos = .{ .para = para, .byte = byte };
        if (to) |end| if (!at.is_before(end)) return null;
        const numbered = s.paragraphs[para].position != null;
        if (!numbered) continue;
        assert(para >= from.para);
        assert(at.byte <= s.paragraphs[para].text.len);
        return at;
    }
    return null;
}
