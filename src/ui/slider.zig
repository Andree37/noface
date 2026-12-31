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
const ring_thick = 2 * style.border;
const knob_inner = knob_outer - ring_thick;
/// White kept clear around the knob, so the bar never touches its ring.
const knob_gap = style.border;
/// A step's dot, inside the bar.
const tick_radius = style.border;
/// The pixel past a shape's side that its smooth edge may round onto.
const smooth_edge_px = style.fine_line;

comptime {
    assert(outline < half_height);
    assert(knob_inner < knob_outer);
    assert(tick_radius < half_height);
}

/// How far the knob's drawing reaches from its middle, its white gap round it included.
pub const knob_reach = knob_outer + knob_gap;

/// What drawing the knob at `to` changes of the slider drawn with it at `from`: both knobs,
/// the bar between them, and its rounded end when that comes or goes (`draw`).
pub fn changed(s: Slider, from: u32, to: u32) style.Rect {
    assert(from >= s.left);
    assert(from <= s.right);
    assert(to >= s.left);
    assert(to <= s.right);
    const low = @min(from, to);
    const high = @max(from, to);
    const bar_start = s.left - half_height;
    const start_shown_from = s.left + knob_reach + 2 * half_height;
    assert(low >= knob_reach);
    const knob_left = low - knob_reach;
    const x = if (low <= start_shown_from) @min(bar_start, knob_left) else knob_left;
    const right = high + knob_reach + smooth_edge_px;
    const rect: style.Rect = .{
        .x = x,
        .y = s.y - knob_reach,
        .w = right - x,
        .h = 2 * knob_reach + smooth_edge_px,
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

/// Marks each step clear of the knob with a dot inside the bar drawn by `draw`: white on the
/// filled part, before `knob`, and black after it.
pub fn draw_ticks(page: Page, s: Slider, max: u32, knob: u32) void {
    assert(knob >= s.left);
    assert(knob <= s.right);
    const y: f32 = @floatFromInt(s.y);
    var i: u32 = 1;
    while (i < max) : (i += 1) {
        const x = knob_at(s, i, max);
        const from_knob = @abs(@as(i32, @intCast(x)) - @as(i32, @intCast(knob)));
        const clear_of_knob = from_knob >= knob_reach + tick_radius;
        if (!clear_of_knob) continue;
        const shade: u8 = if (x < knob) style.white else style.black;
        page.pill(@floatFromInt(x), @floatFromInt(x), y, tick_radius, shade);
    }
}

/// A rounded bar with a ring for a knob, filled up to it where there's room for the bar's
/// whole rounded end before the ring, the bar seeming to start at the knob where not.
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
    const stub = (x - knob_reach) - (left - r);
    const rounded_end = 2 * r;
    if (stub >= rounded_end) {
        page.pill(left, x, y, r, style.black);
    } else if (stub > 0) {
        const stub_left: u32 = @intFromFloat(@floor(left - r));
        const stub_top: u32 = @intFromFloat(@floor(y - r));
        const stub_width = @as(u32, @intFromFloat(@ceil(stub))) + smooth_edge_px;
        const stub_height = 2 * half_height + smooth_edge_px;
        page.fill_rect(stub_left, stub_top, stub_width, stub_height, style.white);
    }
    page.pill(x, x, y, knob_reach, style.white);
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
    var before: Page = .{
        .buf = &before_pixels,
        .width = width,
        .height = height,
        .stride = width,
    };
    before.shapes = &shapes;
    var after = before;
    after.buf = &after_pixels;
    const middle = (left + right) / 2;
    const leaving_start = [_][2]u32{ .{ left, left + 1 }, .{ left + 2, left + knob_reach } };
    const past_rounded_end = [_][2]u32{.{ left + knob_reach, left + 3 * knob_reach }};
    const mid_bar = [_][2]u32{ .{ middle, middle + 2 }, .{ right - knob_reach, middle } };
    const at_end = [_][2]u32{.{ right - 1, right }};
    for (leaving_start ++ past_rounded_end ++ mid_bar ++ at_end) |m| {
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
