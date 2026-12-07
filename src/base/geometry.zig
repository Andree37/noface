//! Places and rectangles on the screen, in its pixels, from its top left: where a touch
//! lands, where something is drawn and so takes taps, and what a refresh covers. One
//! of each for every folder, so a rectangle drawn is the one hit-tested and refreshed.
//! A page's own boxes, in its units or in shares of it, are the page's (pdf/document.zig
//! `Box`, model/page_ink.zig `Box`); a glyph's bitmap, placed off its origin, is the
//! font's (gfx/truetype.zig `Bitmap`), and the pixels a shape reaches the raster's
//! (gfx/raster.zig `Box`).
const std = @import("std");
const assert = std.debug.assert;

/// A place on the screen. Signed: a touch is mapped onto the screen, but a place worked
/// out from one (a word's nearest edge, a drag's start) may fall off it.
pub const Point = struct { x: i32, y: i32 };

/// Whether `at` falls in the span from `start`, `length` long: from its start, up to
/// but not taking in its end, along one side of a rectangle, a word or a picture laid
/// out. Wide enough for any pixel's place, signed or not.
pub fn in_span(at: i64, start: i64, length: i64) bool {
    assert(length >= 0);
    return at >= start and at - start < length;
}

/// A rectangle of the screen: from its top left corner (`x`, `y`), `w` across and `h`
/// down. Wholly on the screen, so never at a negative place: asserted (`within`)
/// wherever the screen's size is known.
pub const Rect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,

    /// The smallest rectangle holding both, each holding a pixel at least.
    pub fn joined(r: Rect, other: Rect) Rect {
        assert(r.w > 0);
        assert(r.h > 0);
        assert(other.w > 0);
        assert(other.h > 0);
        const left = @min(r.x, other.x);
        const top = @min(r.y, other.y);
        const right = @max(r.x + r.w, other.x + other.w);
        const bottom = @max(r.y + r.h, other.y + other.h);
        const both: Rect = .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
        assert(both.w >= r.w);
        assert(both.h >= r.h);
        return both;
    }

    /// Whether the place (`x`, `y`) falls in it: from its top left, up to but not
    /// taking in its right and bottom edges. A place off the screen falls in none.
    pub fn contains(r: Rect, x: i32, y: i32) bool {
        return in_span(x, r.x, r.w) and in_span(y, r.y, r.h);
    }

    /// Whether it lies wholly on a screen `width` by `height` pixels, as every one does.
    pub fn within(r: Rect, width: u32, height: u32) bool {
        assert(width > 0);
        assert(height > 0);
        return r.x + r.w <= width and r.y + r.h <= height;
    }

    /// Whether the two share a pixel.
    pub fn overlaps(r: Rect, other: Rect) bool {
        const across = r.x < other.x + other.w and other.x < r.x + r.w;
        const down = r.y < other.y + other.h and other.y < r.y + r.h;
        return across and down;
    }
};

test "a rectangle holds its top left and not its far edges, nor a place off the screen" {
    const r: Rect = .{ .x = 10, .y = 20, .w = 5, .h = 3 };
    try std.testing.expect(r.contains(10, 20));
    try std.testing.expect(r.contains(14, 22));
    try std.testing.expect(!r.contains(15, 22));
    try std.testing.expect(!r.contains(14, 23));
    try std.testing.expect(!r.contains(9, 20));
    try std.testing.expect(!r.contains(-1, 20));
    const empty: Rect = .{ .x = 10, .y = 20, .w = 0, .h = 3 };
    try std.testing.expect(!empty.contains(10, 20));
}

test "rectangles touching at an edge don't overlap; joined, they hold both" {
    const a: Rect = .{ .x = 0, .y = 0, .w = 4, .h = 4 };
    const b: Rect = .{ .x = 4, .y = 2, .w = 4, .h = 4 };
    try std.testing.expect(!a.overlaps(b));
    try std.testing.expect(a.overlaps(.{ .x = 3, .y = 3, .w = 1, .h = 1 }));
    const both = a.joined(b);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 8, .h = 6 }, both);
    try std.testing.expect(both.within(8, 6));
    try std.testing.expect(!both.within(7, 6));
    try std.testing.expect(!both.within(8, 5));
}
