//! The toolbar's bookmark button: marks the page, or unmarks it.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.bookmark);
const bookmarks = @import("../../model/bookmarks.zig");
const app = @import("../../app.zig");
const platform = @import("../../platform.zig");
const records = @import("records.zig");
const sess = @import("session.zig");

/// Adds a bookmark at the top of the page, or removes every one on it. Both sync.
pub fn toggle(
    a: *app.App,
    s: *sess.Session,
    alloc: std.mem.Allocator,
) !void {
    assert(s.current < s.paging.pages.len);
    defer a.display.forget_pages(); // The ribbon is drawn into the page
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
                // Those already removed from the page are sent all the same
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
        // A place the book numbers has a point, unless a damaged book numbers it past
        // the largest position a record holds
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

/// The first place on a page that the book numbers. Pages can open on a heading
/// or image it doesn't, so look further down the page, but never onto the next one.
fn first_position(s: *const sess.Session, page_index: u32) ?struct { para: u32, byte: u32 } {
    assert(page_index < s.paging.pages.len);
    const from = s.paging.pages[page_index];
    const to = s.page_end(page_index);
    var para = from.para;
    while (para < s.paragraphs.len) : (para += 1) {
        const byte = if (para == from.para) from.byte else 0;
        // Stop where the next page begins: at its paragraph, unless this page holds its start.
        if (to) |end| {
            if (para > end.para) return null;
            if (para == end.para and byte >= end.byte) return null;
        }
        if (s.paragraphs[para].position == null) continue; // Not numbered: no place to mark
        assert(para >= from.para);
        assert(byte <= s.paragraphs[para].text.len);
        return .{ .para = @intCast(para), .byte = @intCast(byte) };
    }
    return null;
}
