//! The PIN's own screen (screens/pin.zig), drawn and tapped: under the status strip, a
//! lock, its title, a line saying what to do, a dot for each digit, and a pad of round
//! keys, the digits, Cancel and Delete, with how to reset it at the foot. A calm screen
//! of its own, not the keyboard: a PIN is four digits, typed on keys a finger finds.
const std = @import("std");
const assert = std.debug.assert;
const Page = @import("../gfx/page.zig").Page;
const style = @import("style.zig");
const icons = @import("icons.zig");
const draw = @import("draw.zig");
const Fonts = @import("fonts.zig").Fonts;
const hidden_pin = @import("../model/hidden_pin.zig");

/// The digits a PIN has, a dot for each.
const digits_count = hidden_pin.digits_count;

/// A key on the pad: a digit, Cancel, which leaves the screen, or Delete, which takes
/// the last digit back.
pub const Key = union(enum) { digit: u8, cancel, delete };

/// The pad's keys, row by row, as a phone's: 1 to 9, then Cancel, 0 and Delete.
const pad_rows = 4;
const pad_columns = 3;
const keys = [pad_rows][pad_columns]Key{
    .{ .{ .digit = 1 }, .{ .digit = 2 }, .{ .digit = 3 } },
    .{ .{ .digit = 4 }, .{ .digit = 5 }, .{ .digit = 6 } },
    .{ .{ .digit = 7 }, .{ .digit = 8 }, .{ .digit = 9 } },
    .{ .cancel, .{ .digit = 0 }, .delete },
};

const middle_x = style.screen_width / 2;
/// Down from the status strip, which stays: the middles of the lock, the title, the
/// line saying what to do and the dots, then the pad's top.
const top = style.status_height;
const lock_cy = top + style.space.tall;
const title_cy = lock_cy + style.space.band + style.space.snug;
const note_cy = title_cy + style.space.wider;
const dots_cy = note_cy + style.space.band;
const pad_top = dots_cy + style.space.band;
/// A key: a circle this far across, a gap from the next; each takes taps to the middle
/// of the gaps round it.
const key_size = style.space.tall;
const key_gap = style.space.roomy;
const key_step = key_size + key_gap;
const pad_width = pad_columns * key_size + (pad_columns - 1) * key_gap;
const pad_height = pad_rows * key_size + (pad_rows - 1) * key_gap;
const pad_left = middle_x - pad_width / 2;
/// The dots: each this round, this far from the next's middle.
const dot_radius = style.space.snug;
const dot_step = style.space.wider;
/// The reset line's middle, up from the screen's foot.
const foot_cy = style.screen_height - style.space.wider;
/// What changes as digits are typed, the line saying what to do and the dots: drawn
/// again alone, between the title and the pad.
pub const changing_top = note_cy - style.space.roomy;
pub const changing_bottom = dots_cy + style.space.roomy;

comptime {
    // Every key a fingertip and more, the pad between the margins
    assert(key_size >= style.fingertip);
    assert(pad_left >= style.margin);
    assert(pad_left + pad_width <= style.screen_width - style.margin);
    // Top to bottom, apart: the lock under the strip, the changing band between the
    // title and the pad, and the pad above the reset line, on the smallest screen
    assert(lock_cy - style.space.band / 2 > top);
    assert(title_cy + style.space.snug < changing_top);
    assert(changing_bottom < pad_top);
    assert(pad_top + pad_height + style.space.wide < foot_cy);
    assert(2 * dot_radius < dot_step);
}

/// Draws the whole screen under the status strip into `page`: the line `note` and a dot
/// filled for each of the `typed` digits as `render_changing` draws them, and `foot`,
/// how to reset the PIN, at the foot.
pub fn render(fonts: Fonts, page: Page, note: []const u8, typed: u32, foot: []const u8) !void {
    assert(page.height == style.screen_height);
    assert(foot.len > 0);
    page.fill_rect(0, top, page.width, page.height - top, style.white);
    icons.lock(page, middle_x, lock_cy);
    const title_y = fonts.title.centred_on(title_cy);
    try draw.centered(fonts.title, page, middle_x, title_y, "Hidden books");
    for (keys, 0..) |row, r| {
        for (row, 0..) |key, c| {
            try draw_key(fonts, page, key, key_middle(@intCast(r), @intCast(c)));
        }
    }
    const foot_y = fonts.caption.centred_on(foot_cy);
    try draw.centered(fonts.caption, page, middle_x, foot_y, foot);
    const avail: u32 = page.width - 2 * style.margin;
    fonts.caption.fade(page, style.margin, foot_y, avail, style.quiet);
    try render_changing(fonts, page, note, typed);
}

/// Draws what changes as digits are typed into `page`, alone, between `changing_top` and
/// `changing_bottom`: the line `note`, and the dots, the first `typed` filled.
pub fn render_changing(fonts: Fonts, page: Page, note: []const u8, typed: u32) !void {
    assert(note.len > 0);
    assert(typed <= digits_count);
    page.fill_rect(0, changing_top, page.width, changing_bottom - changing_top, style.white);
    try draw.centered(fonts.small, page, middle_x, fonts.small.centred_on(note_cy), note);
    const first_x = middle_x - (digits_count - 1) * dot_step / 2;
    const r: f32 = dot_radius;
    const cy: f32 = dots_cy;
    for (0..digits_count) |i| {
        const cx: f32 = @floatFromInt(first_x + @as(i32, @intCast(i)) * dot_step);
        page.pill(cx, cx, cy, r, style.black);
        if (i >= typed) page.pill(cx, cx, cy, r - style.stroke, style.white);
    }
}

/// The middle of the key in row `row`, column `column` of the pad.
fn key_middle(row: u32, column: u32) style.Point {
    assert(row < pad_rows);
    assert(column < pad_columns);
    const point: style.Point = .{
        .x = pad_left + @as(i32, @intCast(column)) * key_step + key_size / 2,
        .y = pad_top + @as(i32, @intCast(row)) * key_step + key_size / 2,
    };
    assert(point.y < foot_cy);
    return point;
}

/// A round key, outlined, its digit, Cancel or the delete mark in its middle.
fn draw_key(fonts: Fonts, page: Page, key: Key, middle: style.Point) !void {
    assert(middle.x > style.margin);
    assert(middle.y > pad_top);
    const cx: f32 = @floatFromInt(middle.x);
    const cy: f32 = @floatFromInt(middle.y);
    const r: f32 = key_size / 2;
    page.pill(cx, cx, cy, r, style.black);
    page.pill(cx, cx, cy, r - style.stroke, style.white);
    switch (key) {
        .digit => |d| {
            const label = [1]u8{'0' + d};
            try draw.centered(fonts.title, page, cx, fonts.title.centred_on(middle.y), &label);
        },
        .cancel => {
            const y = fonts.caption.centred_on(middle.y);
            try draw.centered(fonts.caption, page, cx, y, "Cancel");
        },
        .delete => icons.backspace(page, cx, cy),
    }
}

/// Which key a tap at `x`,`y` lands on: each takes taps to the middle of the gaps round
/// it. Null off the pad.
pub fn hit(x: i32, y: i32) ?Key {
    const half_gap = key_gap / 2;
    const left = pad_left - half_gap;
    const above = pad_top - half_gap;
    if (x < left or y < above) return null;
    const column: u32 = @intCast(@divTrunc(x - left, key_step));
    const row: u32 = @intCast(@divTrunc(y - above, key_step));
    if (column >= pad_columns or row >= pad_rows) return null;
    return keys[row][column];
}

/// The middle of `key`, for a script to tap.
pub fn place(key: Key) style.Point {
    for (keys, 0..) |row, r| {
        for (row, 0..) |k, c| {
            if (std.meta.eql(k, key)) {
                const point = key_middle(@intCast(r), @intCast(c));
                assert(std.meta.eql(hit(point.x, point.y), key));
                return point;
            }
        }
    }
    unreachable; // Every key is on the pad
}

test "every key's place is a tap on it, and the pad's gaps are its keys' to their middle" {
    for (0..10) |d| {
        const key: Key = .{ .digit = @intCast(d) };
        const p = place(key);
        try std.testing.expectEqual(@as(?Key, key), hit(p.x, p.y));
    }
    try std.testing.expectEqual(@as(?Key, .cancel), hit(place(.cancel).x, place(.cancel).y));
    try std.testing.expectEqual(@as(?Key, .delete), hit(place(.delete).x, place(.delete).y));
    // From the middle of the gap right of 1 is 2, just short of it 1; left of the pad
    // and over it, nothing
    const one = place(.{ .digit = 1 });
    const gap_middle = pad_left - key_gap / 2 + key_step;
    try std.testing.expectEqual(@as(?Key, .{ .digit = 2 }), hit(gap_middle, one.y));
    try std.testing.expectEqual(@as(?Key, .{ .digit = 1 }), hit(gap_middle - 1, one.y));
    try std.testing.expectEqual(@as(?Key, null), hit(pad_left - key_gap, one.y));
    try std.testing.expectEqual(@as(?Key, null), hit(one.x, changing_bottom));
}
