//! Running's two icons, the pause button and the dial, their sizes in points as every other.
//! Their edges are smooth as the letters' beside them are: the text waveform changes so small
//! a gray cleanly. Where they go is running's screen's (screens/reader/run_view.zig).
const std = @import("std");
const assert = std.debug.assert;
const page_mod = @import("../gfx/page.zig");
const style = @import("style.zig");

const Page = page_mod.Page;
const Trace = page_mod.Trace;

/// The dial's, to the outside of its ring.
pub const dial_radius_px = style.pt(5.25);
const ring_px = style.stroke;
/// How thick the ring is where it has swept.
const sweep_px = style.pt(1.75);
/// The dial's arrow's half width, and its height.
const arrow_half_px = style.pt(1.75);
/// Steps of the sweep, as a clock's hours: each a refresh of the dial alone.
pub const dial_steps = 12;
pub const pause_radius_px = style.pt(5.75);
/// Each pause bar's inner side, out from the button's middle.
const pause_bar_gap_half_px = style.pt(0.75);
const pause_bar_width_px = style.pt(1);
/// How far right of the button's middle the carry-on triangle's is, to look centred.
const play_shift_px = style.pt(0.75);
/// Twelve o'clock, as an angle y down, and a whole turn round from it.
const twelve = -std.math.pi / 2.0;
const turn = 2 * std.math.pi;

comptime {
    assert(ring_px < sweep_px);
    assert(sweep_px + arrow_half_px < dial_radius_px);
    assert(dial_radius_px < pause_radius_px);
    assert(pause_bar_gap_half_px + pause_bar_width_px < pause_radius_px - ring_px);
    assert(play_shift_px < pause_radius_px / 2);
}

/// Which way the dial's arrow points: up for a quicker pace, down for a slower.
pub const Arrow = enum { up, down };

/// Paints the square `radius` pixels either side of pixel (`cx`, `cy`) white, and
/// `shape` round that pixel's middle on it in black, as smooth as the text.
fn paint(page: Page, cx: i32, cy: i32, radius: i32, shape: anytype) void {
    assert(cx - radius >= 0);
    assert(cy - radius >= 0);
    const left: u32 = @intCast(cx - radius);
    const top: u32 = @intCast(cy - radius);
    const side: u32 = @intCast(2 * radius + 1);
    assert(left + side <= page.width);
    assert(top + side <= page.height);
    page.fill_rect(left, top, side, side, style.white);
    const x: f32 = @floatFromInt(left);
    const y: f32 = @floatFromInt(top);
    const size: f32 = @floatFromInt(side);
    const box: page_mod.Bounds = .{ .left = x, .top = y, .right = x + size, .bottom = y + size };
    page.fill(box, style.black, shape);
}

/// An icon's middle: pixel (`cx`, `cy`)'s, in the page's pixels.
const Middle = struct {
    centre: page_mod.Point,

    fn of(cx: i32, cy: i32) Middle {
        assert(cx >= 0);
        assert(cy >= 0);
        const x: f32 = @floatFromInt(cx);
        const y: f32 = @floatFromInt(cy);
        return .{ .centre = .{ .x = x + 0.5, .y = y + 0.5 } };
    }

    /// The point `x` across and `y` down from the middle.
    fn at(middle: Middle, x: f32, y: f32) [2]f32 {
        assert(std.math.isFinite(x));
        assert(std.math.isFinite(y));
        return .{ middle.centre.x + x, middle.centre.y + y };
    }

    /// An upright bar from `left` to `right` across the middle, `half` above and below it.
    fn bar(middle: Middle, t: *Trace, left: f32, right: f32, half: f32) void {
        assert(left < right);
        assert(half > 0);
        t.polygon(&.{
            middle.at(left, -half), middle.at(right, -half),
            middle.at(right, half), middle.at(left, half),
        });
    }
};

/// The pause button: a ring like the dial's, a little larger, with two bars in it while
/// the phrases go on, and a triangle to carry on once stopped.
const PauseShape = struct {
    middle: Middle,
    stopped: bool,

    pub fn trace(shape: PauseShape, t: *Trace) void {
        const r: f32 = pause_radius_px;
        const m = shape.middle;
        t.ring(m.centre, r, r - ring_px);
        const half_height = r / 2;
        assert(half_height > pause_bar_gap_half_px + pause_bar_width_px);
        if (shape.stopped) {
            const from = -half_height + play_shift_px;
            const tip = from + 2 * half_height;
            t.polygon(&.{ m.at(from, -half_height), m.at(tip, 0), m.at(from, half_height) });
            return;
        }
        const bar_in: f32 = pause_bar_gap_half_px;
        const bar_out = bar_in + pause_bar_width_px;
        m.bar(t, bar_in, bar_out, half_height);
        m.bar(t, -bar_out, -bar_in, half_height);
    }
};

/// The dial: a thin ring, thick where it has swept, traced as one outline and its hole, so no
/// two shapes overlap (`Page.fill`), with an arrow up or down in it.
const DialShape = struct {
    middle: Middle,
    /// How far round it has swept from twelve o'clock, in radians.
    swept: f32,
    arrow: ?Arrow,

    pub fn trace(shape: DialShape, t: *Trace) void {
        assert(shape.swept >= 0);
        assert(shape.swept < turn);
        const r: f32 = dial_radius_px;
        const m = shape.middle;
        t.arc(m.centre, r, twelve, twelve + turn);
        t.close();
        const swept_to = twelve + shape.swept;
        t.arc(m.centre, r - ring_px, twelve + turn, swept_to);
        t.arc(m.centre, r - sweep_px, swept_to, twelve);
        t.close();
        const way = shape.arrow orelse return;
        const h: f32 = arrow_half_px;
        const point: f32 = switch (way) {
            .up => -h / 2,
            .down => h / 2,
        };
        t.polygon(&.{ m.at(0, point), m.at(h, -point), m.at(-h, -point) });
    }
};

/// The pause button centred on (`cx`, `cy`) on `page`, with bars while the phrases go
/// on and a triangle once `stopped`.
pub fn pause_button(page: Page, cx: i32, cy: i32, stopped: bool) void {
    const r = pause_radius_px;
    assert(cx - r >= 0);
    assert(cy + r < page.height);
    paint(page, cx, cy, r, PauseShape{ .middle = .of(cx, cy), .stopped = stopped });
}

/// The dial centred on (`cx`, `cy`) on `page`, swept `step` of `dial_steps` of the way
/// round, with `arrow` in its middle, up or down, when there is one.
pub fn dial(page: Page, cx: i32, cy: i32, step: u32, arrow: ?Arrow) void {
    assert(step < dial_steps);
    const r = dial_radius_px;
    assert(cx - r >= 0);
    assert(cy + r < page.height);
    const swept = @as(f32, @floatFromInt(step)) / dial_steps * turn;
    const shape: DialShape = .{ .middle = .of(cx, cy), .swept = swept, .arrow = arrow };
    paint(page, cx, cy, r, shape);
}

/// The ink in a square of `side` from (`left`, `top`): how dark it is, all told.
fn ink(page: Page, left: u32, top: u32, side: u32) u64 {
    var total: u64 = 0;
    for (top..top + side) |row| {
        for (page.buf[row * page.stride + left ..][0..side]) |pixel| total += 255 - pixel;
    }
    return total;
}

test "the dial darkens as it sweeps, and its arrow and the button's stop show" {
    const side = 2 * pause_radius_px + 1;
    var pixels: [side * side]u8 = undefined;
    var shapes: page_mod.Shapes = try .init(std.testing.allocator);
    defer shapes.deinit(std.testing.allocator);
    const page: Page = .{
        .buf = &pixels,
        .width = side,
        .height = side,
        .stride = side,
        .shapes = &shapes,
    };
    const middle = pause_radius_px;
    const corner = pause_radius_px - dial_radius_px;
    const dial_side = 2 * dial_radius_px + 1;
    var last: u64 = 0;
    for (0..dial_steps) |step| {
        @memset(&pixels, 0xff);
        dial(page, middle, middle, @intCast(step), null);
        const now = ink(page, corner, corner, dial_side);
        try std.testing.expect(now > last or step == 0);
        last = now;
    }
    @memset(&pixels, 0xff);
    dial(page, middle, middle, 0, null);
    const plain = ink(page, corner, corner, dial_side);
    @memset(&pixels, 0xff);
    dial(page, middle, middle, 0, .up);
    try std.testing.expect(ink(page, corner, corner, dial_side) > plain);
    @memset(&pixels, 0xff);
    pause_button(page, middle, middle, false);
    const bars = ink(page, 0, 0, side);
    @memset(&pixels, 0xff);
    pause_button(page, middle, middle, true);
    try std.testing.expect(ink(page, 0, 0, side) != bars);
}
