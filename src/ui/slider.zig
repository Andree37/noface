//! The one slider used everywhere.
const std = @import("std");
const assert = std.debug.assert;
const style = @import("style.zig");
const page_mod = @import("../gfx/page.zig");
const Page = page_mod.Page;

pub const Slider = struct { left: u32, right: u32, y: u32 };

const half_height = style.space.tiny;
const outline = style.stroke;
const knob_outer = style.space.medium;
const knob_inner = knob_outer - 2 * style.border; // A ring as thick as two borders
/// White kept clear around the knob, so the bar never touches its ring.
const knob_gap = style.border;
/// A step's dot, inside the bar.
const tick_radius = style.border;

comptime {
    // The outline leaves the bar a white middle, and the knob a white hole.
    assert(outline < half_height);
    assert(knob_inner < knob_outer);
    // A dot fits inside the bar's white middle
    assert(tick_radius < half_height);
}

/// How far the knob's drawing reaches from its middle, its white gap round it included.
pub const knob_reach = knob_outer + knob_gap;

/// What drawing the knob at `to` changes of the slider drawn with it at `from`: the
/// bar between them, both knobs, and, when either is near its start, the bar's rounded
/// end, which shows only once the knob leaves room for it (`draw`).
pub fn changed(s: Slider, from: u32, to: u32) style.Rect {
    assert(from >= s.left);
    assert(from <= s.right);
    assert(to >= s.left);
    assert(to <= s.right);
    const low = @min(from, to);
    const high = @max(from, to);
    const bar_start = s.left - half_height;
    // Past this, the bar's start is drawn the same whichever knob is at `low`
    const end_settled = s.left + knob_reach + 2 * half_height;
    assert(low >= knob_reach); // The knob is drawn whole on the screen
    const knob_left = low - knob_reach;
    // Near its start, the bar's rounded end too, which the knob may not reach over
    const x = if (low <= end_settled) @min(bar_start, knob_left) else knob_left;
    const right = high + knob_reach + 1; // The pixel a smooth edge rounds onto
    const rect: style.Rect = .{
        .x = x,
        .y = s.y - knob_reach,
        .w = right - x,
        .h = 2 * knob_reach + 1,
    };
    assert(rect.within(style.screen_width, style.screen_height));
    return rect;
}

/// Knob position for `value` out of `max`.
pub fn knob_at(s: Slider, value: u32, max: u32) u32 {
    assert(s.left < s.right);
    if (max == 0) return s.left;
    const span = s.right - s.left;
    const knob = s.left + @min(value, max) * span / max;
    assert(knob <= s.right);
    return knob;
}

/// Nearest value out of `max` for a finger at `x`.
pub fn value_at(s: Slider, x: i32, max: u32) u32 {
    assert(s.left < s.right);
    const left: i32 = @intCast(s.left);
    const span: i32 = @intCast(s.right - s.left);
    const at: u32 = @intCast(std.math.clamp(x - left, 0, span));
    const span_px: u32 = @intCast(span);
    const value = (at * max + span_px / 2) / span_px;
    assert(value <= max);
    return value;
}

/// Marks each step with a dot inside the bar, for sliders with only a few positions:
/// white on the filled part, before `knob`, and black after it. Call after `draw`.
pub fn draw_ticks(page: Page, s: Slider, max: u32, knob: u32) void {
    assert(knob >= s.left);
    assert(knob <= s.right);
    const y: f32 = @floatFromInt(s.y);
    var i: u32 = 1;
    while (i < max) : (i += 1) {
        const x = knob_at(s, i, max);
        const from_knob = @abs(@as(i32, @intCast(x)) - @as(i32, @intCast(knob)));
        // Under the knob or its gap: a dot there would stick out of it
        if (from_knob < knob_outer + knob_gap + tick_radius) continue;
        const shade: u8 = if (x < knob) 0xff else 0x00;
        page.pill(@floatFromInt(x), @floatFromInt(x), y, tick_radius, shade);
    }
}

/// A rounded bar, filled up to the knob, with a ring for a knob. Smooth edges at rest;
/// the drag frames threshold them back to black and white.
pub fn draw(page: Page, s: Slider, knob: u32) void {
    assert(knob >= s.left);
    assert(knob <= s.right);
    const left: f32 = @floatFromInt(s.left);
    const right: f32 = @floatFromInt(s.right);
    const y: f32 = @floatFromInt(s.y);
    const x: f32 = @floatFromInt(knob);
    const r: f32 = half_height;
    page.pill(left, right, y, r, style.black);
    page.pill(left, right, y, r - outline, style.white);
    // Left of the knob's ring, the bar shows only once there's room for its whole
    // rounded end: shorter, it would peek out as a sliver beside the ring, so it's
    // cleared, and the bar seems to start at the knob
    const ring: f32 = knob_outer + knob_gap;
    const stub = (x - ring) - (left - r);
    if (stub >= 2 * r) {
        page.pill(left, x, y, r, style.black);
    } else if (stub > 0) {
        const stub_left: u32 = @intFromFloat(@floor(left - r));
        const stub_top: u32 = @intFromFloat(@floor(y - r));
        // And the pixel rounding leaves beside the ring
        const stub_px: u32 = @as(u32, @intFromFloat(@ceil(stub))) + 1;
        // Not a size: the row pixel rounding leaves under the bar's floor, as beside it
        page.fill_rect(stub_left, stub_top, stub_px, 2 * half_height + 1, style.white);
    }
    page.pill(x, x, y, knob_outer + knob_gap, style.white);
    page.pill(x, x, y, knob_outer, style.black);
    page.pill(x, x, y, knob_inner, style.white);
}

test "value and knob agree" {
    const s = Slider{ .left = 100, .right = 1100, .y = 50 };
    try std.testing.expectEqual(@as(u32, 100), knob_at(s, 0, 24));
    try std.testing.expectEqual(@as(u32, 1100), knob_at(s, 24, 24));
    try std.testing.expectEqual(@as(u32, 600), knob_at(s, 12, 24));
    try std.testing.expectEqual(@as(u32, 0), value_at(s, 0, 24));
    try std.testing.expectEqual(@as(u32, 24), value_at(s, 2000, 24));
    try std.testing.expectEqual(@as(u32, 12), value_at(s, 600, 24));
}

test "small ranges snap to the nearest step" {
    const s = Slider{ .left = 0, .right = 900, .y = 50 };
    try std.testing.expectEqual(@as(u32, 1), value_at(s, 260, 3));
    try std.testing.expectEqual(@as(u32, 2), value_at(s, 500, 3));
}

test "moving the knob changes nothing outside what `changed` says, at the bar's start too" {
    const width = style.screen_width;
    const height = 2 * knob_reach + 2;
    const left = 2 * knob_reach;
    const right = width - 2 * knob_reach;
    const s = Slider{ .left = left, .right = right, .y = knob_reach + 1 };
    var before_pixels: [width * height]u8 = undefined;
    var after_pixels: [width * height]u8 = undefined;
    var shapes: page_mod.Shapes = try .init(std.testing.allocator);
    defer shapes.deinit(std.testing.allocator);
    const w = width; // Short, so each page fits a line
    var before: Page = .{ .buf = &before_pixels, .width = w, .height = height, .stride = w };
    before.shapes = &shapes;
    var after: Page = .{ .buf = &after_pixels, .width = w, .height = height, .stride = w };
    after.shapes = &shapes;
    const middle = (left + right) / 2;
    // At the start and leaving it, past its rounded end, mid-bar, back, and at the end
    const moves = [_][2]u32{
        .{ left, left + 1 },
        .{ left + 2, left + knob_reach },
        .{ left + knob_reach, left + 3 * knob_reach },
        .{ middle, middle + 2 },
        .{ right - knob_reach, middle },
        .{ right - 1, right },
    };
    for (moves) |m| {
        @memset(&before_pixels, 0xff);
        @memset(&after_pixels, 0xff);
        draw(before, s, m[0]);
        draw(after, s, m[1]);
        const r = changed(s, m[0], m[1]);
        for (0..height) |y| for (0..width) |x| {
            const inside = r.contains(@intCast(x), @intCast(y));
            if (inside) continue;
            const at = y * width + x;
            try std.testing.expectEqual(before_pixels[at], after_pixels[at]);
        };
    }
}
