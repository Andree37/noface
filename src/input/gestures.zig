//! Raw touches into actions: which finger is down where, and when a press becomes a tap,
//! a hold, a drag or a swipe. These are `Touch`'s methods, which input.zig names each, and
//! the state they keep is Touch's.
const std = @import("std");
const assert = std.debug.assert;
const input = @import("input.zig");
const evdev = @import("../sys/evdev.zig");
const touch_zones = @import("touch.zig");
const os = @import("../sys/os.zig");
const device = @import("../model/device.zig");
const Touch = input.Touch;
const Action = input.Action;
const Press = input.Press;
const Point = input.Point;
const InputEvent = evdev.InputEvent;
const now_us = os.now_us;
const ev_abs = evdev.ev_abs;
const abs_mt_x = evdev.abs_mt_x;
const abs_mt_slot = evdev.abs_mt_slot;
const ev_syn = evdev.ev_syn;
const abs_mt_y = evdev.abs_mt_y;
const abs_mt_tracking = evdev.abs_mt_tracking;
const slots_count = Touch.slots_count;

comptime {
    assert(slots_count >= 1);
    assert(ev_syn != ev_abs);
    assert(ev_syn != evdev.ev_key);
}

/// Whether a touch at (x, y) is taken for a resting thumb and ignored.
pub fn ignores(in: *const Touch, x: i32, y: i32) bool {
    const grip = in.edge_zones and in.grips and touch_zones.is_grip(x, y, in.width, in.height);
    if (!grip) return false;
    if (in.grip_exempt) |zone| {
        assert(zone.w > 0);
        assert(zone.h > 0);
        assert(zone.within(@intCast(in.width), @intCast(in.height)));
        if (zone.contains(x, y)) return false;
    }
    return true;
}

/// A press that may be held and stayed put long enough: a hold, followed from here as a drag.
pub fn held_long_enough(in: *Touch) ?Action {
    const down = in.top orelse return null;
    assert(down.slot < slots_count);
    if (!down.holds or down.moved) return null;
    if (now_us() -| down.us < touch_zones.hold_ms * 1000) return null;
    in.top = null;
    in.drag_slot = down.slot;
    in.invariants();
    return .{ .hold = .{ .x = down.x, .y = down.y, .us = down.us } };
}

/// One raw event from the touch panel, turned into an action when one is complete.
pub fn handle(in: *Touch, event: InputEvent) ?Action {
    in.invariants();
    defer in.invariants();
    if (event.kind == ev_abs) return on_axis(in, event);
    if (event.kind == ev_syn) return on_packet_end(in);
    return null;
}

/// Where the finger in `slot` is, from the panel's range to the screen's, as the
/// model's panel lies against its screen (model/device.zig `touch_axes`).
pub fn screen_point(in: *const Touch, slot: u32) Point {
    assert(slot < slots_count);
    const panel: PanelPoint = .{ .x = in.xs[slot], .y = in.ys[slot] };
    const range: PanelPoint = .{ .x = in.x_max, .y = in.y_max };
    const axes = comptime device.touch_axes(device.target);
    return panel_to_screen(axes, panel, range, in.width, in.height);
}

/// A place on the touch panel, or its range, in its own units.
const PanelPoint = struct { x: i32, y: i32 };

/// The panel's place `panel`, its axes running 0 to `range`, as a pixel of a `width` by
/// `height` screen, its axes swapped and mirrored as `axes` says, held to the screen's edges.
fn panel_to_screen(
    axes: device.TouchAxes,
    panel: PanelPoint,
    range: PanelPoint,
    width: i32,
    height: i32,
) Point {
    const along_width: PanelAxis = if (axes.swap_xy)
        .{ .at = panel.y, .max = range.y }
    else
        .{ .at = panel.x, .max = range.x };
    const along_height: PanelAxis = if (axes.swap_xy)
        .{ .at = panel.x, .max = range.x }
    else
        .{ .at = panel.y, .max = range.y };
    const x = to_screen(along_width, width);
    const y = to_screen(along_height, height);
    const point: Point = .{
        .x = if (axes.mirror_x) width - 1 - x else x,
        .y = if (axes.mirror_y) height - 1 - y else y,
    };
    assert(point.x >= 0);
    assert(point.x < width);
    assert(point.y >= 0);
    assert(point.y < height);
    return point;
}

test "a panel finer than its screen, and lying otherwise, is turned into the screen's pixels" {
    const s = device.screen(device.target);
    const width: i32 = @intCast(s.width_px);
    const height: i32 = @intCast(s.height_px);
    const range: PanelPoint = .{ .x = 4 * height, .y = 4 * width };
    const x_least_y_most: PanelPoint = .{ .x = 0, .y = range.y };
    const swapped: device.TouchAxes = .{ .swap_xy = true, .mirror_x = false, .mirror_y = false };
    const top_right: Point = .{ .x = width - 1, .y = 0 };
    const from_swapped = panel_to_screen(swapped, x_least_y_most, range, width, height);
    try std.testing.expectEqual(top_right, from_swapped);
    const turned: device.TouchAxes = .{ .swap_xy = true, .mirror_x = true, .mirror_y = false };
    const top_left: Point = .{ .x = 0, .y = 0 };
    const from_turned = panel_to_screen(turned, x_least_y_most, range, width, height);
    try std.testing.expectEqual(top_left, from_turned);
    const upright_y_up: device.TouchAxes = .{
        .swap_xy = false,
        .mirror_x = false,
        .mirror_y = true,
    };
    const x_most_y_most = range;
    const from_upright = panel_to_screen(upright_y_up, x_most_y_most, range, width, height);
    try std.testing.expectEqual(top_right, from_upright);
}

/// Where a finger is along one of the panel's axes, which runs from 0 to `max`.
const PanelAxis = struct { at: i32, max: i32 };

/// A place on one of the panel's axes as a pixel, 0 to `screen` less one.
fn to_screen(axis: PanelAxis, screen: i32) i32 {
    assert(axis.max >= 1);
    assert(screen >= 1);
    const held: i64 = std.math.clamp(axis.at, 0, axis.max);
    const scaled = @divTrunc(held * screen, axis.max);
    return @intCast(@min(scaled, screen - 1));
}

test "a touch past the panel's range is held to the screen's edge" {
    const int_max = std.math.maxInt(i32);
    try std.testing.expectEqual(@as(i32, 0), to_screen(.{ .at = -50, .max = 1000 }, 600));
    try std.testing.expectEqual(@as(i32, 599), to_screen(.{ .at = int_max, .max = 1000 }, 600));
    try std.testing.expectEqual(@as(i32, 599), to_screen(.{ .at = 1000, .max = 1000 }, 600));
    try std.testing.expectEqual(@as(i32, 300), to_screen(.{ .at = 500, .max = 1000 }, 600));
}

test "no value or range the panel may tell of overflows" {
    const int_max = std.math.maxInt(i32);
    const farthest = to_screen(.{ .at = int_max, .max = int_max }, int_max);
    try std.testing.expectEqual(int_max - 1, farthest);
}

/// A finger's slot, place, or touching down or lifting.
pub fn on_axis(in: *Touch, event: InputEvent) ?Action {
    assert(event.kind == ev_abs);
    switch (event.code) {
        abs_mt_slot => {
            const slot_reported: u32 = @intCast(@max(event.value, 0));
            in.slot = @min(slot_reported, slots_count - 1);
        },
        abs_mt_x => in.xs[in.slot] = event.value,
        abs_mt_y => in.ys[in.slot] = event.value,
        abs_mt_tracking => {
            if (event.value < 0) return finger_up(in, event_us(event));
            in.pending = in.slot;
            in.down_us = event_us(event);
        },
        else => {},
    }
    assert(in.slot < slots_count);
    return null;
}

/// When the panel says an event happened, in microseconds, its part of a second held
/// below one.
fn event_us(event: InputEvent) u64 {
    const usec = @min(event.usec, std.time.us_per_s - 1);
    const us = @as(u64, event.sec) * std.time.us_per_s + usec;
    assert(us >= @as(u64, event.sec) * std.time.us_per_s);
    return us;
}

/// A finger lifting, at `up_us` by the panel's clock.
pub fn finger_up(in: *Touch, up_us: u64) ?Action {
    assert(in.slot < slots_count);
    in.note_lift(up_us);
    if (in.drag_slot == in.slot) {
        in.drag_slot = null;
        return .drag_end;
    }
    const watched = in.top orelse return null;
    if (watched.slot != in.slot) return null;
    in.top = null;
    return lifted(in, watched, up_us);
}

/// A finger lifted that nothing was following, at `up_us`, as `down` by the panel's clock: a
/// sideways stroke is a swipe, any other stroke nothing, and the rest a tap where it began.
pub fn lifted(in: *Touch, down: Press, up_us: u64) ?Action {
    assert(down.slot == in.slot);
    const point = screen_point(in, in.slot);
    const held_us = up_us -| down.us;
    if (down.moved and !in.rolls_over) {
        const swipe = touch_zones.swipe_direction(down.x, down.y, point.x, point.y);
        if (swipe) |direction| {
            assert(direction == 1 or direction == -1);
            return .{ .swipe = .{ .direction = direction, .us = down.us, .held_us = held_us } };
        }
        if (touch_zones.is_stroke(down.x, down.y, point.x, point.y)) return null;
    }
    return .{ .tap = .{ .x = down.x, .y = down.y, .us = down.us, .held_us = held_us } };
}

/// The end of a packet: a followed finger moved, a pressed one moved or pulled
/// down from the top, or a new touch landed.
pub fn on_packet_end(in: *Touch) ?Action {
    if (in.drag_slot) |slot| {
        assert(slot < slots_count);
        in.pending = null;
        const point = screen_point(in, slot);
        return .{ .drag = .{ .x = point.x, .y = point.y } };
    }
    if (in.top) |*down| {
        assert(down.slot < slots_count);
        const point = screen_point(in, down.slot);
        if (touch_zones.moved_off(down.x, down.y, point.x, point.y)) down.moved = true;
        if (down.y < touch_zones.top_zone and touch_zones.is_pull(down.y, point.y)) {
            in.top = null;
            return .pull;
        }
    }
    const touched = in.pending orelse return null;
    in.pending = null;
    return touched_down(in, touched);
}

/// A new touch: ignored as a resting thumb, a tap at once, or a press to watch until it
/// lifts, moves or is held.
pub fn touched_down(in: *Touch, slot: u32) ?Action {
    assert(slot < slots_count);
    assert(in.pending == null);
    in.last_touched = slot;
    const point = screen_point(in, slot);
    const x = point.x;
    const y = point.y;
    if (ignores(in, x, y)) return null;
    const holds = in.deferred or (if (in.held_zone) |zone| zone.contains(x, y) else false);
    const watch = holds or (in.edge_zones and y < touch_zones.top_zone);
    if (!watch) {
        in.top = null;
        return .{ .tap = .{ .x = x, .y = y, .us = in.down_us } };
    }
    const earlier = in.top;
    in.top = .{ .slot = slot, .x = x, .y = y, .us = in.down_us, .holds = holds };
    if (in.rolls_over) if (earlier) |first_key| if (first_key.slot != slot) {
        return .{ .tap = .{ .x = first_key.x, .y = first_key.y, .us = first_key.us } };
    };
    return null;
}

/// A panel the size of the screen this build is laid out for, with no device behind it, for
/// the tests below and watchers'.
pub fn test_input() Touch {
    const in: Touch = .{
        .touch = -1,
        .width = test_w,
        .height = test_h,
        .x_max = test_w,
        .y_max = test_h,
    };
    in.invariants();
    assert(in.script == null);
    return in;
}

/// The tests' screen, signed as touches are: the layout's, so each runs on every layout.
const test_w: i32 = @intCast(device.screen(device.target).width_px);
const test_h: i32 = @intCast(device.screen(device.target).height_px);
/// Places on it the tests touch: its middle, a quarter and three quarters across, and a
/// row low on the page.
const mid_x = @divTrunc(test_w, 2);
const mid_y = @divTrunc(test_h, 2);
const left_x = @divTrunc(test_w, 4);
const right_x = test_w - left_x;
const low_y = @divTrunc(test_h * 4, 5);
/// A swipe's sideways travel, a wobble that stays a tap, and a finger's roll.
const swipe_dx = @divTrunc(test_w, 4);
const wobble = @divTrunc(test_w, 64);
const roll = @divTrunc(test_w, 32);

comptime {
    assert(touch_zones.swipe_direction(right_x, mid_y, right_x - swipe_dx, mid_y) == 1);
    assert(!touch_zones.is_stroke(right_x, mid_y, right_x + wobble, mid_y));
    assert(!touch_zones.is_stroke(left_x, low_y, left_x + roll, low_y));
    assert(!touch_zones.is_grip(mid_x, mid_y, test_w, test_h));
    assert(!touch_zones.is_grip(left_x, low_y, test_w, test_h));
    const corner_thumb: Point = .{ .x = 0, .y = test_h - 1 };
    assert(touch_zones.is_grip(corner_thumb.x, corner_thumb.y, test_w, test_h));
}

pub fn ev(kind: u16, code: u16, value: i32) InputEvent {
    assert(kind == ev_syn or kind == ev_abs or kind == evdev.ev_key);
    if (kind == ev_syn) assert(code == 0);
    return .{ .sec = 0, .usec = 0, .kind = kind, .code = code, .value = value };
}

/// Has the panel tell of an event that completes no gesture by itself.
fn tell(in: *Touch, code: u16, value: i32) void {
    assert(code != abs_mt_tracking or value >= 0);
    assert(handle(in, ev(ev_abs, code, value)) == null);
}

/// Has the panel end a packet: what the events before it come to.
fn end_packet(in: *Touch) ?Action {
    return handle(in, ev(ev_syn, 0, 0));
}

/// A scenario's finger (action.zig `Finger`), as the panel tells of it, at `at_us`: what it
/// comes to, if anything yet.
pub fn finger(in: *Touch, f: input.Finger, at_us: u64) ?Action {
    assert(f.slot < slots_count);
    const s = device.screen(device.target);
    assert(in.width == s.width_px);
    var tracked = ev(ev_abs, abs_mt_tracking, if (f.how == .up) -1 else f.slot);
    tracked.sec = @intCast(at_us / std.time.us_per_s);
    tracked.usec = @intCast(at_us % std.time.us_per_s);
    tell(in, abs_mt_slot, f.slot);
    if (f.how == .up) return handle(in, tracked) orelse end_packet(in);
    if (f.how == .down) assert(handle(in, tracked) == null);
    tell(in, abs_mt_x, f.x);
    tell(in, abs_mt_y, f.y);
    return end_packet(in);
}

/// Feeds one finger's down (or move) packet, returning what it produced.
pub fn press(in: *Touch, slot: i32, x: i32, y: i32, new: bool) ?Action {
    assert(slot >= 0);
    assert(slot < slots_count);
    tell(in, abs_mt_slot, slot);
    if (new) tell(in, abs_mt_tracking, 7);
    tell(in, abs_mt_x, x);
    tell(in, abs_mt_y, y);
    return end_packet(in);
}

pub fn lift(in: *Touch, slot: i32) ?Action {
    assert(slot >= 0);
    assert(slot < slots_count);
    tell(in, abs_mt_slot, slot);
    const up = handle(in, ev(ev_abs, abs_mt_tracking, -1));
    const synced = end_packet(in);
    return up orelse synced;
}

test "a touch in the middle taps at once" {
    var in = test_input();
    const a = press(&in, 0, mid_x, mid_y, true).?;
    try std.testing.expectEqual(mid_x, a.tap.x);
    try std.testing.expect(lift(&in, 0) == null);
}

test "on book pages a tap waits for the finger to lift" {
    var in = test_input();
    in.deferred = true;
    try std.testing.expect(press(&in, 0, mid_x, mid_y, true) == null);
    try std.testing.expectEqual(mid_y, lift(&in, 0).?.tap.y);
}

test "a control held too taps on the lift or is held, the rest of the screen taps at once" {
    defer os.fake_us = null;
    os.fake_us = std.time.us_per_s;
    var in = test_input();
    const side: u32 = @intCast(wobble * 2);
    in.held_zone = .{ .x = @intCast(left_x), .y = @intCast(mid_y), .w = side, .h = side };
    try std.testing.expect(press(&in, 0, mid_x, mid_y, true).? == .tap);
    try std.testing.expect(!in.finger_down());
    _ = lift(&in, 0);
    const x = left_x + wobble;
    const y = mid_y + wobble;
    try std.testing.expect(press(&in, 0, x, y, true) == null);
    try std.testing.expect(in.finger_down());
    in.top.?.us = now_us();
    os.fake_us.? += touch_zones.hold_ms * std.time.us_per_ms - 1;
    try std.testing.expect(held_long_enough(&in) == null);
    try std.testing.expectEqual(x, lift(&in, 0).?.tap.x);
    try std.testing.expect(!in.finger_down());
    try std.testing.expect(press(&in, 0, x, y, true) == null);
    in.top.?.us = now_us();
    os.fake_us.? += touch_zones.hold_ms * std.time.us_per_ms;
    try std.testing.expectEqual(y, held_long_enough(&in).?.hold.y);
    try std.testing.expect(in.finger_down());
    try std.testing.expect(lift(&in, 0).? == .drag_end);
    try std.testing.expect(!in.finger_down());
}

test "a press on the top edge, watched for a pull, is never a hold" {
    defer os.fake_us = null;
    os.fake_us = std.time.us_per_s;
    var in = test_input();
    try std.testing.expect(press(&in, 0, mid_x, @divTrunc(touch_zones.top_zone, 2), true) == null);
    in.top.?.us = 0;
    try std.testing.expect(held_long_enough(&in) == null);
}

test "a finger waiting to be a hold is let go of once another's touch is acted on" {
    defer os.fake_us = null;
    os.fake_us = std.time.us_per_s;
    var in = test_input();
    const side: u32 = @intCast(wobble * 2);
    in.held_zone = .{ .x = @intCast(left_x), .y = @intCast(mid_y), .w = side, .h = side };
    const x = left_x + wobble;
    try std.testing.expect(press(&in, 0, x, mid_y + wobble, true) == null);
    in.top.?.us = now_us();
    try std.testing.expect(press(&in, 1, right_x, low_y, true).? == .tap);
    in.begin_drag();
    os.fake_us.? += 2 * touch_zones.hold_ms * std.time.us_per_ms;
    try std.testing.expect(held_long_enough(&in) == null);
    try std.testing.expectEqual(mid_x, press(&in, 1, mid_x, low_y, false).?.drag.x);
    try std.testing.expect(lift(&in, 0).? != .drag_end);
    try std.testing.expect(lift(&in, 1).? == .drag_end);
}

test "a tap that waits for the lift says how long the finger stayed, by the panel's clock" {
    var in = test_input();
    in.deferred = true;
    const down_at = std.time.us_per_s;
    var down = ev(ev_abs, abs_mt_tracking, 7);
    down.sec = down_at / std.time.us_per_s;
    tell(&in, abs_mt_slot, 0);
    try std.testing.expect(handle(&in, down) == null);
    tell(&in, abs_mt_x, mid_x);
    tell(&in, abs_mt_y, mid_y);
    try std.testing.expect(end_packet(&in) == null);
    var up = ev(ev_abs, abs_mt_tracking, -1);
    up.sec = down.sec;
    up.usec = 90_000;
    const tap = handle(&in, up).?.tap;
    try std.testing.expectEqual(@as(?u64, 90_000), tap.held_us);
    try std.testing.expectEqual(@as(u64, down_at), tap.us);
}

test "the top edge taps on lift, unless edge zones are off" {
    var in = test_input();
    const top_y = @divTrunc(touch_zones.top_zone, 2);
    try std.testing.expect(press(&in, 0, mid_x, top_y, true) == null);
    try std.testing.expectEqual(top_y, lift(&in, 0).?.tap.y);
    in.edge_zones = false;
    try std.testing.expectEqual(top_y, press(&in, 0, mid_x, top_y, true).?.tap.y);
}

test "a resting thumb is ignored, unless edge zones are off" {
    var in = test_input();
    try std.testing.expect(press(&in, 1, 0, test_h - 1, true) == null);
    try std.testing.expect(lift(&in, 1) == null);
    in.edge_zones = false;
    try std.testing.expect(press(&in, 1, 0, test_h - 1, true) != null);
}

test "dragging down from the top pulls the panel" {
    var in = test_input();
    const top_y = @divTrunc(touch_zones.top_zone, 2);
    try std.testing.expect(press(&in, 0, mid_x, top_y, true) == null);
    const pulled_y = top_y + 2 * touch_zones.top_zone;
    try std.testing.expect(press(&in, 0, mid_x, pulled_y, false).? == .pull);
}

test "a followed finger drags, then ends on lift" {
    var in = test_input();
    _ = press(&in, 0, left_x, mid_y, true);
    in.begin_drag();
    const at = press(&in, 0, left_x + roll, mid_y + wobble, false).?.drag;
    try std.testing.expectEqual(left_x + roll, at.x);
    try std.testing.expectEqual(mid_y + wobble, at.y);
    try std.testing.expect(lift(&in, 0).? == .drag_end);
}

test "on waiting pages a sideways stroke swipes instead of tapping" {
    var in = test_input();
    in.deferred = true;
    try std.testing.expect(press(&in, 0, right_x, mid_y, true) == null);
    _ = press(&in, 0, right_x - swipe_dx, mid_y + wobble, false);
    try std.testing.expectEqual(@as(i32, 1), lift(&in, 0).?.swipe.direction);
}

test "on waiting pages a finger that wobbles or rolls a little taps where it began" {
    var in = test_input();
    in.deferred = true;
    for ([_]i32{ wobble, roll }) |moved| {
        try std.testing.expect(press(&in, 0, left_x, low_y, true) == null);
        try std.testing.expect(press(&in, 0, left_x + moved, low_y, false) == null);
        try std.testing.expectEqual(left_x, lift(&in, 0).?.tap.x);
    }
}

test "on waiting pages a thumb's arc, nearly as far down as across, still swipes" {
    var in = test_input();
    in.deferred = true;
    try std.testing.expect(press(&in, 0, right_x, mid_y, true) == null);
    _ = press(&in, 0, right_x - @divTrunc(swipe_dx, 2), mid_y + @divTrunc(swipe_dx, 4), false);
    _ = press(&in, 0, right_x - swipe_dx, mid_y + @divTrunc(swipe_dx * 5, 8), false);
    try std.testing.expectEqual(@as(i32, 1), lift(&in, 0).?.swipe.direction);
}

test "on waiting pages a stroke mostly up or down is nothing, not a tap where it began" {
    var in = test_input();
    in.deferred = true;
    try std.testing.expect(press(&in, 0, mid_x, mid_y, true) == null);
    _ = press(&in, 0, mid_x + wobble, mid_y + swipe_dx, false);
    try std.testing.expect(lift(&in, 0) == null);
}

test "a second finger taps while a thumb rests" {
    var in = test_input();
    try std.testing.expect(press(&in, 0, 0, test_h - 1, true) == null);
    try std.testing.expectEqual(mid_x, press(&in, 1, mid_x, mid_y, true).?.tap.x);
}

test "typing with two thumbs types both keys, in the order they landed" {
    var in = test_input();
    in.take(.{ .grips = false, .deferred = true, .edge_zones = true, .rolls_over = true });
    try std.testing.expect(press(&in, 0, left_x, low_y, true) == null);
    const typed_as_second_lands = press(&in, 1, right_x, low_y, true).?;
    try std.testing.expectEqual(left_x, typed_as_second_lands.tap.x);
    try std.testing.expect(lift(&in, 0) == null);
    try std.testing.expectEqual(right_x, lift(&in, 1).?.tap.x);
}

test "a key pressed and slid off sideways still types where it landed" {
    var in = test_input();
    in.take(.{ .grips = false, .deferred = true, .edge_zones = true, .rolls_over = true });
    try std.testing.expect(press(&in, 0, left_x, low_y, true) == null);
    _ = press(&in, 0, left_x + swipe_dx, low_y, false);
    try std.testing.expectEqual(left_x, lift(&in, 0).?.tap.x);
}

test "on a book's pages a second finger doesn't turn the first into a tap" {
    var in = test_input();
    in.deferred = true;
    try std.testing.expect(!in.rolls_over);
    try std.testing.expect(press(&in, 0, left_x, mid_y, true) == null);
    try std.testing.expect(press(&in, 1, right_x, mid_y, true) == null);
}
