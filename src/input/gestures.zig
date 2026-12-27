//! Raw touches into actions: which finger is down where, and when a press becomes a
//! tap, a hold, a drag or a swipe. These are `Touch`'s methods (input.zig names each
//! one), kept here as they're their own subject; the state they keep is Touch's.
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
const abs_mt_slot = evdev.abs_mt_slot;
const abs_mt_x = evdev.abs_mt_x;
const abs_mt_y = evdev.abs_mt_y;
const abs_mt_tracking = evdev.abs_mt_tracking;
const slots_count = Touch.slots_count;

comptime {
    // A slot number from the panel is clamped to the last slot: there must be one
    assert(slots_count >= 1);
    // The kind of event that ends a packet (EV_SYN) is none of the others handled
    assert(ev_abs != 0);
    assert(evdev.ev_key != 0);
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
    // A packet of events ends with a SYN: a new touch's place is known only then
    if (event.kind == 0) return on_packet_end(in);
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
/// `height` screen, its axes swapped and mirrored as `axes` says: a value past the
/// panel's range (outside data) is held to its edge, so the point is always on the
/// screen.
fn panel_to_screen(
    axes: device.TouchAxes,
    panel: PanelPoint,
    range: PanelPoint,
    width: i32,
    height: i32,
) Point {
    // The panel's axis along the screen's width, and the one along its height
    const across: [2]i32 = if (axes.swap_xy) .{ panel.y, range.y } else .{ panel.x, range.x };
    const down: [2]i32 = if (axes.swap_xy) .{ panel.x, range.x } else .{ panel.y, range.y };
    const x = to_screen(across[0], across[1], width);
    const y = to_screen(down[0], down[1], height);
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

test "a panel lying otherwise than its screen is turned into the screen's pixels" {
    const s = device.screen(device.target);
    const width: i32 = @intCast(s.width_px);
    const height: i32 = @intCast(s.height_px);
    // A panel of its own units, finer than the screen, lying each way
    const range: PanelPoint = .{ .x = 4 * height, .y = 4 * width };
    const corner: PanelPoint = .{ .x = 0, .y = range.y }; // Its x least, its y most
    const swapped: device.TouchAxes = .{ .swap_xy = true, .mirror_x = false, .mirror_y = false };
    const top_right: Point = .{ .x = width - 1, .y = 0 };
    try std.testing.expectEqual(top_right, panel_to_screen(swapped, corner, range, width, height));
    const turned: device.TouchAxes = .{ .swap_xy = true, .mirror_x = true, .mirror_y = false };
    const top_left: Point = .{ .x = 0, .y = 0 };
    try std.testing.expectEqual(top_left, panel_to_screen(turned, corner, range, width, height));
    // Upright, its y running up the screen: its far corner the screen's top right
    const flipped: device.TouchAxes = .{ .swap_xy = false, .mirror_x = false, .mirror_y = true };
    const far = range;
    try std.testing.expectEqual(top_right, panel_to_screen(flipped, far, range, width, height));
}

/// A panel value, 0 to `panel_max`, as a screen pixel, 0 to `screen` less one: in 64
/// bits, so no value the panel sends can overflow.
fn to_screen(value: i32, panel_max: i32, screen: i32) i32 {
    assert(panel_max >= 1);
    assert(screen >= 1);
    const held: i64 = std.math.clamp(value, 0, panel_max);
    const scaled = @divTrunc(held * screen, panel_max);
    return @intCast(@min(scaled, screen - 1)); // The panel's last value: the last pixel
}

test "a touch past the panel's range is held to the screen's edge" {
    try std.testing.expectEqual(@as(i32, 0), to_screen(-50, 1000, 600));
    try std.testing.expectEqual(@as(i32, 599), to_screen(std.math.maxInt(i32), 1000, 600));
    try std.testing.expectEqual(@as(i32, 599), to_screen(1000, 1000, 600));
    try std.testing.expectEqual(@as(i32, 300), to_screen(500, 1000, 600));
}

/// A finger's slot, place, or touching down or lifting.
pub fn on_axis(in: *Touch, event: InputEvent) ?Action {
    assert(event.kind == ev_abs);
    switch (event.code) {
        abs_mt_slot => {
            // The panel's slot, clamped to the ones there are
            const slot_reported: u32 = @intCast(@max(event.value, 0));
            in.slot = @min(slot_reported, slots_count - 1);
        },
        abs_mt_x => in.xs[in.slot] = event.value,
        abs_mt_y => in.ys[in.slot] = event.value,
        abs_mt_tracking => {
            if (event.value < 0) return finger_up(in, event_us(event));
            in.pending = in.slot; // Down: where is known at the packet's end
            in.down_us = event_us(event);
        },
        else => {},
    }
    assert(in.slot < slots_count);
    return null;
}

/// When the panel says an event happened, in microseconds: its microseconds, from the
/// kernel, held below a second.
fn event_us(event: InputEvent) u64 {
    const usec = @min(event.usec, std.time.us_per_s - 1);
    const us = @as(u64, event.sec) * std.time.us_per_s + usec;
    assert(us >= @as(u64, event.sec) * std.time.us_per_s);
    return us;
}

/// A finger lifting, at `up_us` by the panel's clock.
pub fn finger_up(in: *Touch, up_us: u64) ?Action {
    assert(in.slot < slots_count);
    // Any finger's, followed or not, taken or ignored: a test waits on its lift
    in.lifted_us = up_us;
    in.busy = true;
    if (in.drag_slot == in.slot) {
        in.drag_slot = null;
        return .drag_end;
    }
    const down = in.top orelse return null;
    if (down.slot != in.slot) return null; // Another finger, not watched
    in.top = null;
    return lifted(in, down, up_us);
}

/// A finger lifted that nothing was following: a sideways stroke is a swipe, and a
/// finger that stayed put or only rolled a little a tap where it began. A real
/// stroke some other way is neither: turning a page by where an arc began would be
/// a guess, often the wrong way.
pub fn lifted(in: *Touch, down: Press, up_us: u64) ?Action {
    assert(down.slot == in.slot); // The finger that lifted
    const point = screen_point(in, in.slot);
    // Both times from the panel's events, however late they're read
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
        assert(slot < slots_count); // One of the panel's, as `begin_drag` took it
        in.pending = null;
        const point = screen_point(in, slot);
        return .{ .drag = .{ .x = point.x, .y = point.y } };
    }
    if (in.top) |*down| {
        assert(down.slot < slots_count); // One of the panel's, as `touched_down` took it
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

/// A new touch: ignored as a resting thumb, a tap at once, or (on a book page, on a
/// control that is held too, and at the top edge) a press to watch until it lifts, moves
/// or is held.
pub fn touched_down(in: *Touch, slot: u32) ?Action {
    assert(slot < slots_count);
    // Taken from `pending`, which is let go of first so it lands once
    assert(in.pending == null);
    in.last_touched = slot;
    const point = screen_point(in, slot);
    const x = point.x;
    const y = point.y;
    if (ignores(in, x, y)) return null;
    const holds = in.deferred or (if (in.held_zone) |zone| zone.contains(x, y) else false);
    const watch = holds or (in.edge_zones and y < touch_zones.top_zone);
    if (!watch) {
        in.top = null; // Acted on, it ends another finger's press still waiting
        return .{ .tap = .{ .x = x, .y = y, .us = in.down_us } };
    }
    const earlier = in.top;
    in.top = .{ .slot = slot, .x = x, .y = y, .us = in.down_us, .holds = holds };
    // Typing with two thumbs: the first finger's key, still down, is typed now
    if (in.rolls_over) if (earlier) |first| if (first.slot != slot) {
        return .{ .tap = .{ .x = first.x, .y = first.y, .us = first.us } };
    };
    return null;
}

/// A panel the size of the screen this build is laid out for, in its pixels, with no
/// device behind it, for the tests below and watchers'.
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
/// Places on it the tests touch, as shares of it: its middle, a quarter and three
/// quarters across, and a row low on the page, above the bottom edge's grip.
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
    // Every distance the tests move tells what it's meant to on this screen
    assert(touch_zones.swipe_direction(right_x, mid_y, right_x - swipe_dx, mid_y) == 1);
    assert(!touch_zones.is_stroke(right_x, mid_y, right_x + wobble, mid_y));
    assert(!touch_zones.is_stroke(left_x, low_y, left_x + roll, low_y));
    assert(!touch_zones.is_grip(mid_x, mid_y, test_w, test_h));
    assert(!touch_zones.is_grip(left_x, low_y, test_w, test_h));
    assert(touch_zones.is_grip(0, test_h - 1, test_w, test_h)); // A thumb in the corner
}

pub fn ev(kind: u16, code: u16, value: i32) InputEvent {
    // The kinds the tests feed: a packet's end (0), an axis, or a key
    assert(kind == 0 or kind == ev_abs or kind == evdev.ev_key);
    if (kind == 0) assert(code == 0);
    return .{ .sec = 0, .usec = 0, .kind = kind, .code = code, .value = value };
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
    _ = handle(in, ev(ev_abs, abs_mt_slot, f.slot)); // Choosing a slot gives no action
    if (f.how == .up) return handle(in, tracked) orelse handle(in, ev(0, 0, 0));
    if (f.how == .down) _ = handle(in, tracked); // Its place comes with the packet's end
    _ = handle(in, ev(ev_abs, abs_mt_x, f.x));
    _ = handle(in, ev(ev_abs, abs_mt_y, f.y));
    return handle(in, ev(0, 0, 0));
}

/// Feeds one finger's down (or move) packet, returning what it produced.
pub fn press(in: *Touch, slot: i32, x: i32, y: i32, new: bool) ?Action {
    assert(slot >= 0);
    assert(slot < slots_count);
    _ = handle(in, ev(ev_abs, abs_mt_slot, slot)); // Only a packet's end gives an action
    if (new) _ = handle(in, ev(ev_abs, abs_mt_tracking, 7));
    _ = handle(in, ev(ev_abs, abs_mt_x, x));
    _ = handle(in, ev(ev_abs, abs_mt_y, y));
    return handle(in, ev(0, 0, 0));
}

pub fn lift(in: *Touch, slot: i32) ?Action {
    assert(slot >= 0);
    assert(slot < slots_count);
    _ = handle(in, ev(ev_abs, abs_mt_slot, slot)); // Choosing a slot gives no action
    const up = handle(in, ev(ev_abs, abs_mt_tracking, -1));
    const synced = handle(in, ev(0, 0, 0));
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
    try std.testing.expect(!in.finger_down()); // Taken as it landed
    _ = lift(&in, 0);
    const x = left_x + wobble;
    const y = mid_y + wobble;
    try std.testing.expect(press(&in, 0, x, y, true) == null);
    try std.testing.expect(in.finger_down());
    in.top.?.us = now_us(); // The panel's own clock, which the test's events don't give
    os.fake_us.? += touch_zones.hold_ms * std.time.us_per_ms - 1;
    try std.testing.expect(held_long_enough(&in) == null);
    try std.testing.expectEqual(x, lift(&in, 0).?.tap.x);
    try std.testing.expect(!in.finger_down());
    try std.testing.expect(press(&in, 0, x, y, true) == null);
    in.top.?.us = now_us();
    os.fake_us.? += touch_zones.hold_ms * std.time.us_per_ms;
    try std.testing.expectEqual(y, held_long_enough(&in).?.hold.y);
    try std.testing.expect(in.finger_down()); // Followed till it lifts
    try std.testing.expect(lift(&in, 0).? == .drag_end);
    try std.testing.expect(!in.finger_down());
    // The top edge, watched for a pull, is no control: never a hold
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
    // The other's tap begins a drag, as a slider's does: followed, whatever the first does
    try std.testing.expect(press(&in, 1, right_x, low_y, true).? == .tap);
    in.begin_drag();
    os.fake_us.? += 2 * touch_zones.hold_ms * std.time.us_per_ms;
    try std.testing.expect(held_long_enough(&in) == null);
    try std.testing.expectEqual(mid_x, press(&in, 1, mid_x, low_y, false).?.drag.x);
    try std.testing.expect(lift(&in, 0).? != .drag_end); // The followed one is still down
    try std.testing.expect(lift(&in, 1).? == .drag_end);
}

test "a tap that waits for the lift says how long the finger stayed, by the panel's clock" {
    var in = test_input();
    in.deferred = true;
    // Down at 1.000 s and up at 1.090 s, as the panel stamps them, whenever they're read
    var down = ev(ev_abs, abs_mt_tracking, 7);
    down.sec = 1;
    _ = handle(&in, ev(ev_abs, abs_mt_slot, 0));
    _ = handle(&in, down);
    _ = handle(&in, ev(ev_abs, abs_mt_x, mid_x));
    _ = handle(&in, ev(ev_abs, abs_mt_y, mid_y));
    try std.testing.expect(handle(&in, ev(0, 0, 0)) == null);
    var up = ev(ev_abs, abs_mt_tracking, -1);
    up.sec = 1;
    up.usec = 90_000;
    const tap = handle(&in, up).?.tap;
    try std.testing.expectEqual(@as(?u64, 90_000), tap.held_us);
    try std.testing.expectEqual(@as(u64, std.time.us_per_s), tap.us);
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
    // Down past the top edge, as far as it's deep and more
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
    try std.testing.expect(press(&in, 0, right_x, mid_y, true) == null);
    _ = press(&in, 0, right_x + wobble, mid_y, false); // A wobble
    try std.testing.expectEqual(right_x, lift(&in, 0).?.tap.x);
    // A thumb's arc, nearly as far down as across, still swipes
    try std.testing.expect(press(&in, 0, right_x, mid_y, true) == null);
    _ = press(&in, 0, right_x - @divTrunc(swipe_dx, 2), mid_y + @divTrunc(swipe_dx, 4), false);
    _ = press(&in, 0, right_x - swipe_dx, mid_y + @divTrunc(swipe_dx * 5, 8), false);
    try std.testing.expectEqual(@as(i32, 1), lift(&in, 0).?.swipe.direction);
    // Moved, but mostly up or down: nothing, not a tap where it began
    try std.testing.expect(press(&in, 0, mid_x, mid_y, true) == null);
    _ = press(&in, 0, mid_x + wobble, mid_y + swipe_dx, false);
    try std.testing.expect(lift(&in, 0) == null);
    // A finger that rolls a little is still a tap
    try std.testing.expect(press(&in, 0, left_x, low_y, true) == null);
    _ = press(&in, 0, left_x + roll, low_y, false);
    try std.testing.expectEqual(left_x, lift(&in, 0).?.tap.x);
}

test "a second finger taps while a thumb rests" {
    var in = test_input();
    _ = press(&in, 0, 0, test_h - 1, true); // Thumb, ignored
    try std.testing.expectEqual(mid_x, press(&in, 1, mid_x, mid_y, true).?.tap.x);
}

test "typing with two thumbs types both keys, in the order they landed" {
    var in = test_input();
    in.take(.{ .grips = false, .deferred = true, .edge_zones = true, .rolls_over = true });
    // Left thumb on a key, the right lands on another before the left lifts
    try std.testing.expect(press(&in, 0, left_x, low_y, true) == null);
    const first = press(&in, 1, right_x, low_y, true).?;
    try std.testing.expectEqual(left_x, first.tap.x); // The first key, typed now
    try std.testing.expect(lift(&in, 0) == null); // Its lift: typed already
    try std.testing.expectEqual(right_x, lift(&in, 1).?.tap.x);
    // A key pressed and slid off sideways still types where it landed
    try std.testing.expect(press(&in, 0, left_x, low_y, true) == null);
    _ = press(&in, 0, left_x + swipe_dx, low_y, false);
    try std.testing.expectEqual(left_x, lift(&in, 0).?.tap.x);
}

test "on a book's pages a second finger doesn't turn the first into a tap" {
    var in = test_input();
    in.deferred = true; // As a book's pages take touches: no rolling over
    try std.testing.expect(press(&in, 0, left_x, mid_y, true) == null);
    try std.testing.expect(press(&in, 1, right_x, mid_y, true) == null);
}
