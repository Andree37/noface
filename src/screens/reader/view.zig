//! What the reader shows, the page alone or something over it, and what each view means for
//! the rest of the reader: how it takes touches, and which actions wait for the whole book
//! to be laid out. The reader keeps the view.
const std = @import("std");
const assert = std.debug.assert;
const book_model = @import("../../model/book.zig");
const aa = @import("../../ui/aa.zig");
const toolbar = @import("../../ui/toolbar.zig");
const touch_zones = @import("../../input/touch.zig");
const input_mod = @import("../../input/action.zig");
const input_modes = @import("../../input/modes.zig");
const paginate = @import("paginate.zig");
const sess = @import("session.zig");
const pagination = @import("pagination.zig");

/// What the reader shows: the page alone, or something over it, with what that one holds.
pub const View = union(enum) {
    page,
    toolbar: struct { sheet_open: bool = false },
    note,
    highlight: struct {
        id: []const u8,
        /// Where its Delete bubble is, when there is one.
        delete_top: ?u32 = null,
    },

    /// The Aa sheet's tab, while it's open.
    pub fn sheet(v: View, kept: aa.Tab) ?aa.Tab {
        return switch (v) {
            .toolbar => |t| if (t.sheet_open) kept else null,
            .page, .note, .highlight => null,
        };
    }
};

/// How each view takes touches. The page waits for the finger to lift, as a press may
/// become a hold, and a resting thumb is passed over, which a runner has none of.
pub fn touches_for(view: View, running: bool) input_modes.Modes {
    const modes: input_modes.Modes = switch (view) {
        .page => .{ .grips = !running, .deferred = true, .edge_zones = true },
        .toolbar => input_modes.Modes.sheet,
        .highlight => .{ .grips = true, .deferred = false, .edge_zones = false },
        .note => .{ .grips = true, .deferred = false, .edge_zones = true },
    };
    const waits_for_lift = view == .page;
    assert(modes.deferred == waits_for_lift);
    return modes;
}

/// Whether an action needs every page laid out first, as whatever counts pages from the
/// start of the book does. What locks, leaves or acts on the page on screen doesn't.
pub fn needs_all_pages(
    action: input_mod.Action,
    view: View,
    sheet: ?aa.Tab,
    s: *const sess.Session,
) bool {
    assert(s.layout_pending());
    assert(s.current < s.paging.pages.len);
    return switch (action) {
        .tick, .drag, .drag_end => false,
        .tap => |t| tap_needs_all_pages(t, view, sheet, s),
        .swipe => |swipe| swipe.direction < 0 and s.current == 0,
        .page_key => |key| key.direction < 0 and s.current == 0,
        .lock, .unlock, .computer, .stop, .hold, .charger, .pull => false,
    };
}

/// Whether a tap needs every page laid out first: on the page, for the toolbar, the page
/// before the first laid out, or the Back button; on the toolbar, for all that counts pages.
fn tap_needs_all_pages(
    t: input_mod.Tap,
    view: View,
    sheet: ?aa.Tab,
    s: *const sess.Session,
) bool {
    switch (view) {
        .page => {
            const opens_toolbar = t.y < touch_zones.top_zone;
            if (opens_toolbar or s.on_back(t.x, t.y)) return true;
            const turns_back = touch_zones.turn_direction(t.x, s.app.input.panel.width) < 0;
            return turns_back and s.current == 0;
        },
        .toolbar => return switch (toolbar.hit(t.x, t.y, sheet)) {
            .sheet, .close, .stay, .text => false,
            .home, .goto, .bookmark, .search, .more => true,
            .chapter_prev, .chapter_next, .scrub => true,
        },
        .note, .highlight => return false,
    }
}

test "the charger, the quick panel, and taps on a note or a highlight never wait for layout" {
    var progress: paginate.Progressive = undefined;
    const pages = [_]book_model.Pos{.{}};
    const flowing: pagination.Flowing = .{
        .pages_path = "",
        .book_print = 0,
        .progress = &progress,
    };
    const s = sess.Session{
        .app = undefined,
        .paragraphs = &.{},
        .tables = &.{},
        .paging = .{ .pages = &pages, .kind = .{ .flowing = flowing } },
        .pace = .{ .words = .{} },
        .current = 0,
        .anchor = .{},
        .place = undefined,
        .hyphenator = null,
        .saved = .{},
    };
    try std.testing.expect(!needs_all_pages(.charger, .page, null, &s));
    try std.testing.expect(!needs_all_pages(.pull, .page, null, &s));
    const tap: input_mod.Action = .{ .tap = .{ .x = 0, .y = 0, .us = 0 } };
    try std.testing.expect(!needs_all_pages(tap, .note, null, &s));
    const highlight: View = .{ .highlight = .{ .id = "h1" } };
    try std.testing.expect(!needs_all_pages(tap, highlight, null, &s));
}
