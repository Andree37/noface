//! The Back button: where the reader was before jumping elsewhere, and the button on the
//! page that returns there. This file keeps the place and draws the button; the session
//! says when the reader moves and puts the button on its pages.
const std = @import("std");
const assert = std.debug.assert;
const book_model = @import("../../model/book.zig");
const Page = @import("../../gfx/page.zig").Page;
const Font = @import("../../gfx/font.zig").Font;
const draw = @import("../../ui/draw.zig");
const icons = @import("../../ui/icons.zig");
const style = @import("../../ui/style.zig");

/// Turns from a jump after which the button goes: the reader is reading there.
const turns_max = 10;
/// The button, at the bottom left over the footer.
const x_px = style.space.tiny + style.space.roomy;
/// "Back to p. 123" and its arrow.
const width_px = style.button_width + style.space.roomy;
const height_px = style.space.snug + style.space.wider;
/// From the button's top to the screen's bottom.
pub const above_bottom_px = style.space.band;
/// A fingertip's margin around the button, where a touch still counts.
const reach_px = style.space.small;
/// Inside the button: its arrow's middle and its label's left, in from its left.
const arrow_inset_px = style.space.wide;
const label_inset_px = style.space.small + style.space.wider;
/// The footer cleared round it: from this far over it, to this far right of it.
pub const clear_above_px = style.space.tiny;
const clear_right_px = style.space.medium;

comptime {
    assert(turns_max > 0);
    assert(x_px >= reach_px);
    assert(reach_px > 0);
    assert(above_bottom_px >= height_px + reach_px);
    assert(x_px + width_px + clear_right_px < style.screen.width_px);
    assert(arrow_inset_px < label_inset_px);
    assert(label_inset_px < width_px);
}

/// A page turned, a jump to another, or the book begun again from its start (marked
/// unread), which leaves nothing behind to go back to.
pub const Move = enum { turn, jump, start_over };

pub const Back = struct {
    /// Where the reader was before the first jump kept; null with no button.
    place: ?book_model.Pos = null,
    turns_since_jump: u32 = 0,

    /// Follows a move from page `from` to `to`, `settled` once page numbers are final. A first
    /// jump keeps `from`; arriving back or reading on drops it. Whether the button changed.
    pub fn note_move(
        b: *Back,
        pages: []const book_model.Pos,
        from: u32,
        to: u32,
        move: Move,
        settled: bool,
    ) bool {
        assert(from < pages.len);
        assert(to < pages.len);
        const shown_before = b.place != null;
        const turning = switch (move) {
            .turn => true,
            .jump => false,
            .start_over => {
                b.place = null;
                b.turns_since_jump = 0;
                return shown_before;
            },
        };
        if (b.place) |kept| {
            const kept_page = book_model.page_containing(pages, kept.para, kept.byte);
            const arrived_back = settled and kept_page == to;
            if (arrived_back) {
                b.place = null;
            } else if (to != from) {
                b.turns_since_jump = if (turning) b.turns_since_jump + 1 else 0;
                const reading_here = b.turns_since_jump >= turns_max;
                if (reading_here) b.place = null;
            }
        } else if (!turning and to != from) {
            b.place = pages[from];
            b.turns_since_jump = 0;
        }
        if (b.place == null) assert(shown_before or turning or to == from);
        return shown_before != (b.place != null);
    }

    /// The page the button returns to.
    pub fn page(b: Back, pages: []const book_model.Pos) ?u32 {
        const kept = b.place orelse return null;
        const index = book_model.page_containing(pages, kept.para, kept.byte);
        assert(index < pages.len);
        return index;
    }

    /// Where touches count as the button although a resting thumb's are passed over there:
    /// its rectangle and a fingertip around it. Null with no button.
    pub fn zone(b: Back, screen_height: u32) ?style.Rect {
        if (b.place == null) return null;
        const r = rect(screen_height);
        assert(r.x >= reach_px);
        assert(r.y >= reach_px);
        const z: style.Rect = .{
            .x = r.x - reach_px,
            .y = r.y - reach_px,
            .w = r.w + 2 * reach_px,
            .h = r.h + 2 * reach_px,
        };
        assert(z.within(style.screen_width, screen_height));
        return z;
    }

    /// Whether a touch at x, y is on the button, a fingertip's margin around it counted.
    pub fn hit(b: Back, screen_height: u32, x: i32, y: i32) bool {
        const z = b.zone(screen_height) orelse return false;
        assert(z.w > 0);
        assert(z.h > 0);
        return z.contains(x, y);
    }

    /// Draws the button over the footer of a page, the footer's text under it cleared:
    /// "Back to p. 12" once page numbers are final, "Back" until then.
    pub fn draw_on(
        b: Back,
        target: Page,
        font: *Font,
        pages: []const book_model.Pos,
        settled: bool,
    ) !void {
        assert(b.place != null);
        const r = rect(target.height);
        assert(r.y >= clear_above_px);
        const clear_top = r.y - clear_above_px;
        const clear_width = r.x + r.w + clear_right_px;
        target.fill_rect(0, clear_top, clear_width, target.height - clear_top, style.white);
        draw.box(target, r.x, r.y, r.w, r.h);
        var label_buffer: [32]u8 = undefined;
        var label: []const u8 = "Back";
        if (settled) {
            const number = b.page(pages).? + 1;
            label = std.fmt.bufPrint(&label_buffer, "Back to p. {d}", .{number}) catch "Back";
        }
        const center_y: f32 = @floatFromInt(r.y + r.h / 2);
        icons.back(target, @floatFromInt(r.x + arrow_inset_px), center_y);
        const label_x: f32 = @floatFromInt(r.x + label_inset_px);
        const baseline = font.centred_on(@intFromFloat(center_y));
        try font.draw(target, label_x, baseline, label);
    }
};

/// The middle of the button, on a screen this tall.
pub fn place(screen_height: u32) style.Point {
    const r = rect(screen_height);
    return .{ .x = @intCast(r.x + r.w / 2), .y = @intCast(r.y + r.h / 2) };
}

/// The button's place on a screen: the bottom left, over the footer.
fn rect(screen_height: u32) style.Rect {
    assert(screen_height > above_bottom_px);
    assert(above_bottom_px >= clear_above_px);
    return .{
        .x = x_px,
        .y = screen_height - above_bottom_px,
        .w = width_px,
        .h = height_px,
    };
}

/// Twenty pages of a paragraph each, for moves between them.
const test_pages: [20]book_model.Pos = pages: {
    var pages: [20]book_model.Pos = undefined;
    for (&pages, 0..) |*p, i| p.* = .{ .para = i };
    break :pages pages;
};

test "a jump keeps the place left, through a second jump, and a turn keeps none" {
    var b: Back = .{};
    try std.testing.expect(!b.note_move(&test_pages, 2, 3, .turn, true));
    try std.testing.expect(b.note_move(&test_pages, 2, 9, .jump, true));
    try std.testing.expectEqual(@as(?u32, 2), b.page(&test_pages));
    try std.testing.expect(!b.note_move(&test_pages, 9, 5, .jump, true));
    try std.testing.expectEqual(@as(?u32, 2), b.page(&test_pages));
}

test "arriving back, by turning even, lets go of the place" {
    var b: Back = .{};
    try std.testing.expect(b.note_move(&test_pages, 2, 5, .jump, true));
    try std.testing.expect(!b.note_move(&test_pages, 5, 4, .turn, true));
    try std.testing.expect(b.note_move(&test_pages, 4, 2, .turn, true));
    try std.testing.expectEqual(@as(?u32, null), b.page(&test_pages));
}

test "the place is kept on arriving back while page numbers aren't final" {
    var b: Back = .{};
    try std.testing.expect(b.note_move(&test_pages, 2, 5, .jump, false));
    try std.testing.expect(!b.note_move(&test_pages, 5, 2, .jump, false));
    try std.testing.expect(b.place != null);
}

test "reading on for `turns_max` turns lets go of the place, a second jump counting afresh" {
    var b: Back = .{};
    try std.testing.expect(b.note_move(&test_pages, 2, 7, .jump, true));
    try std.testing.expect(!b.note_move(&test_pages, 7, 8, .turn, true));
    try std.testing.expect(!b.note_move(&test_pages, 8, 9, .jump, true));
    for (0..turns_max - 1) |i| {
        const from: u32 = @intCast(9 + i);
        try std.testing.expect(!b.note_move(&test_pages, from, from + 1, .turn, true));
    }
    try std.testing.expect(!b.note_move(&test_pages, 18, 18, .jump, true));
    try std.testing.expect(b.note_move(&test_pages, 18, 19, .turn, true));
    try std.testing.expectEqual(@as(?u32, null), b.page(&test_pages));
}

test "the button's place is a touch on it" {
    const b: Back = .{ .place = .{} };
    const p = place(style.screen_height);
    try std.testing.expect(b.hit(style.screen_height, p.x, p.y));
}

test "the button takes a fingertip's touches around it, and none with no place kept" {
    const height = style.screen.height_px;
    var b: Back = .{};
    const r = rect(height);
    const middle_x: i32 = @intCast(r.x + r.w / 2);
    const middle_y: i32 = @intCast(r.y + r.h / 2);
    try std.testing.expect(!b.hit(height, middle_x, middle_y));
    b.place = .{};
    try std.testing.expect(b.hit(height, middle_x, middle_y));
    try std.testing.expect(b.hit(height, @intCast(r.x - reach_px), middle_y));
    try std.testing.expect(!b.hit(height, @intCast(r.x - reach_px - 1), middle_y));
}
