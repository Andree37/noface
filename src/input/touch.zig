//! Tells a holding thumb from a tap by where it lands, and a tap from a stroke by how far it
//! goes. Every distance is a length on the glass, in points (a 72nd of an inch), as this
//! device's pixels.
const std = @import("std");
const assert = std.debug.assert;
const device = @import("../model/device.zig");

const screen = device.screen(device.target);
/// Its size, signed, as touches are.
const screen_width: i32 = @intCast(screen.width_px);
const screen_height: i32 = @intCast(screen.height_px);

/// `points` as this screen's pixels.
fn pt(comptime points: comptime_float) i32 {
    return comptime @intCast(screen.px_from_pt(points));
}

/// Along the whole bottom edge.
const bottom_strip = pt(28.8);
/// The bottom corners, where thumbs sit higher.
const corner_width = pt(72);
const corner_height = pt(60);

/// The top edge, where a tap opens the toolbar and a pull the panel.
pub const top_zone = pt(48);
/// How long a press lasts before it's a hold.
pub const hold_ms = 450;
/// The most a finger moves and still holds still.
const hold_slop = pt(8.64);
const pull_distance = pt(19.2);

/// True once a touch that began at the top has dragged far enough down.
pub fn is_pull(start_y: i32, y: i32) bool {
    return y - start_y >= pull_distance;
}

/// The least sideways travel of a swipe.
const swipe_distance = pt(24);

/// The least travel of a stroke: a tap that rolls goes less far.
const stroke_distance = pt(21.6);

comptime {
    assert(hold_slop < stroke_distance);
    assert(stroke_distance <= swipe_distance);
    assert(hold_slop < pull_distance);
    assert(bottom_strip < corner_height);
    assert(corner_width * 2 < screen.width_px);
    assert(top_zone + corner_height < screen.height_px);
}

/// Whether a finger travelled far enough to mean a movement, not a tap that rolled.
pub fn is_stroke(from_x: i32, from_y: i32, to_x: i32, to_y: i32) bool {
    const travel = @max(@abs(to_x - from_x), @abs(to_y - from_y));
    const stroke = travel >= stroke_distance;
    return stroke;
}

/// Which way a finger that went from (from_x, from_y) to (to_x, to_y) and lifted swiped: 1
/// left (on), -1 right (back), null for a stroke steeper than it's wide or too short.
pub fn swipe_direction(from_x: i32, from_y: i32, to_x: i32, to_y: i32) ?i32 {
    const across = to_x - from_x;
    const down = to_y - from_y;
    if (@abs(across) < swipe_distance or @abs(across) < @abs(down)) return null;
    assert(across != 0);
    assert(is_stroke(from_x, from_y, to_x, to_y));
    return if (across < 0) 1 else -1;
}

test "a sideways stroke swipes, at most as steep as it is wide" {
    const x = @divTrunc(screen_width, 2);
    const y = @divTrunc(screen_height, 2);
    const far = swipe_distance + hold_slop;
    try std.testing.expectEqual(@as(?i32, 1), swipe_direction(x, y, x - far, y + hold_slop));
    try std.testing.expectEqual(@as(?i32, -1), swipe_direction(x, y, x + far, y - hold_slop));
    const short = swipe_distance - 1;
    try std.testing.expect(swipe_direction(x, y, x + short, y) == null);
}

test "a thumb's arc swipes while it goes across at least as far as down" {
    const x = @divTrunc(screen_width, 2);
    const y = @divTrunc(screen_height, 2);
    const far = swipe_distance + hold_slop;
    try std.testing.expectEqual(@as(?i32, -1), swipe_direction(x, y, x + far, y + far - 1));
    try std.testing.expect(swipe_direction(x, y, x + far, y + far + 1) == null);
}

/// True when a finger has wandered too far to count as a hold.
pub fn moved_off(from_x: i32, from_y: i32, to_x: i32, to_y: i32) bool {
    return @abs(to_x - from_x) > hold_slop or @abs(to_y - from_y) > hold_slop;
}

pub fn is_grip(x: i32, y: i32, width: i32, height: i32) bool {
    assert(width >= 0);
    assert(height >= 0);
    if (y >= height - bottom_strip) return true;
    if (y < height - corner_height) return false;
    return x < corner_width or x >= width - corner_width;
}

test "a thumb along the bottom edge, or in a bottom corner, is a grip" {
    const w = screen_width;
    const h = screen_height;
    try std.testing.expect(is_grip(@divTrunc(w, 2), h - 1, w, h));
    try std.testing.expect(is_grip(@divTrunc(w, 2), h - bottom_strip, w, h));
    try std.testing.expect(is_grip(0, h - corner_height, w, h));
    try std.testing.expect(is_grip(corner_width - 1, h - corner_height, w, h));
    try std.testing.expect(is_grip(w - corner_width, h - corner_height, w, h));
    try std.testing.expect(is_grip(w - 1, h - 1, w, h));
}

test "a tap on the page, above the corners or between them, still turns it" {
    const w = screen_width;
    const h = screen_height;
    try std.testing.expect(!is_grip(0, h - corner_height - 1, w, h));
    try std.testing.expect(!is_grip(w - 1, h - corner_height - 1, w, h));
    try std.testing.expect(!is_grip(corner_width, h - bottom_strip - 1, w, h));
    try std.testing.expect(!is_grip(w - corner_width - 1, h - bottom_strip - 1, w, h));
    try std.testing.expect(!is_grip(@divTrunc(w, 2), top_zone, w, h));
}

test "dragging down from the top counts as a pull, up never does" {
    try std.testing.expect(!is_pull(0, pull_distance - 1));
    try std.testing.expect(is_pull(0, pull_distance));
    try std.testing.expect(!is_pull(pull_distance, 0));
}

test "small wobble still counts as holding" {
    try std.testing.expect(!moved_off(100, 100, 100 + hold_slop, 100 - hold_slop));
    try std.testing.expect(moved_off(100, 100, 100 + hold_slop + 1, 100));
    try std.testing.expect(moved_off(100, 100, 100, 100 - hold_slop - 1));
}

test "a rolled tap isn't a stroke, a real movement is" {
    try std.testing.expect(!is_stroke(100, 100, 100 + stroke_distance - 1, 100));
    try std.testing.expect(is_stroke(100, 100, 100 + hold_slop, 100 + stroke_distance));
}

/// Left third goes back a page, the rest forward.
pub fn turn_direction(x: i32, width: i32) i32 {
    assert(width >= 0);
    const direction: i32 = if (x < @divTrunc(width, 3)) -1 else 1;
    assert(direction == 1 or direction == -1);
    return direction;
}
