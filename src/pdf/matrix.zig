//! A 2D affine transformation (ISO 32000-1, 8.3.3 and 8.3.4): how a PDF's spaces map
//! one onto the next, from glyph to text to user space to the page and the device, and
//! a rectangle lying square to one of them.
const std = @import("std");
const assert = std.debug.assert;
const Object = @import("object.zig").Object;

/// A 2D affine matrix [a b c d e f] (8.3.4): x' = a x + c y + e, y' = b x + d y + f.
pub const Matrix = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f32 = 0,
    f: f32 = 0,

    /// Its six numbers, in the order it's written.
    pub fn numbers(matrix: Matrix) [6]f32 {
        return .{ matrix.a, matrix.b, matrix.c, matrix.d, matrix.e, matrix.f };
    }

    /// `matrix` then `other`: a point through `matrix` first.
    pub fn then(matrix: Matrix, other: Matrix) Matrix {
        return .{
            .a = matrix.a * other.a + matrix.b * other.c,
            .b = matrix.a * other.b + matrix.b * other.d,
            .c = matrix.c * other.a + matrix.d * other.c,
            .d = matrix.c * other.b + matrix.d * other.d,
            .e = matrix.e * other.a + matrix.f * other.c + other.e,
            .f = matrix.e * other.b + matrix.f * other.d + other.f,
        };
    }

    pub fn apply(matrix: Matrix, x: f32, y: f32) [2]f32 {
        return .{
            matrix.a * x + matrix.c * y + matrix.e,
            matrix.b * x + matrix.d * y + matrix.f,
        };
    }

    /// Its determinant: the area a unit square takes through it, negative where it
    /// turns the plane over.
    pub fn determinant(matrix: Matrix) f32 {
        return matrix.a * matrix.d - matrix.b * matrix.c;
    }

    /// The area a unit square takes through it.
    pub fn area(matrix: Matrix) f32 {
        return @abs(matrix.determinant());
    }

    /// How much it stretches a length, as one number: the side of the square whose
    /// area a unit square's takes, as a line's width and a picture's size are drawn.
    pub fn scale(matrix: Matrix) f32 {
        return @sqrt(matrix.area());
    }

    /// The box the corners of `box` bound through it: their least and most x and y.
    pub fn bounds(matrix: Matrix, box: Box) Box {
        const corners = [4][2]f32{
            matrix.apply(box.x0, box.y0), matrix.apply(box.x1, box.y0),
            matrix.apply(box.x0, box.y1), matrix.apply(box.x1, box.y1),
        };
        var low = corners[0];
        var high = corners[0];
        for (corners[1..]) |corner| {
            low = .{ @min(low[0], corner[0]), @min(low[1], corner[1]) };
            high = .{ @max(high[0], corner[0]), @max(high[1], corner[1]) };
        }
        return .{ .x0 = low[0], .y0 = low[1], .x1 = high[0], .y1 = high[1] };
    }

    /// The matrix undoing `matrix`; null for one that squashes the plane flat.
    pub fn inverted(matrix: Matrix) ?Matrix {
        const signed_area = matrix.determinant();
        const has_area = @abs(signed_area) > 0;
        if (!has_area) return null;
        return .{
            .a = matrix.d / signed_area,
            .b = -matrix.b / signed_area,
            .c = -matrix.c / signed_area,
            .d = matrix.a / signed_area,
            .e = (matrix.c * matrix.f - matrix.d * matrix.e) / signed_area,
            .f = (matrix.b * matrix.e - matrix.a * matrix.f) / signed_area,
        };
    }

    /// Six numbers as a matrix; null when they aren't.
    pub fn of(operands: []const Object) ?Matrix {
        if (operands.len != 6) return null;
        var values: [6]f32 = undefined;
        for (operands, &values) |item, *out| out.* = @floatCast(item.number() orelse return null);
        return .{
            .a = values[0],
            .b = values[1],
            .c = values[2],
            .d = values[3],
            .e = values[4],
            .f = values[5],
        };
    }
};

/// A rectangle lying square to a space (a page's units, user space, a shading's space,
/// device pixels): its least corner, then its most.
pub const Box = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    /// `box`, asserted to be a page's: finite, with room between its corners.
    pub fn checked(box: Box) Box {
        assert(box.x0 < box.x1);
        assert(box.y0 < box.y1);
        assert(std.math.isFinite(box.x1 - box.x0));
        assert(std.math.isFinite(box.y1 - box.y0));
        return box;
    }

    pub fn width(box: Box) f32 {
        assert(box.x0 < box.x1);
        return box.x1 - box.x0;
    }

    pub fn height(box: Box) f32 {
        assert(box.y0 < box.y1);
        return box.y1 - box.y0;
    }

    /// Whether `x`, `y` lies in it, its edges too.
    pub fn holds(box: Box, x: f32, y: f32) bool {
        return x >= box.x0 and x <= box.x1 and y >= box.y0 and y <= box.y1;
    }

    /// The part of `box` inside `other`, its corners together where they don't meet.
    pub fn intersection(box: Box, other: Box) Box {
        const both: Box = .{
            .x0 = @max(box.x0, other.x0),
            .y0 = @max(box.y0, other.y0),
            .x1 = @max(@max(box.x0, other.x0), @min(box.x1, other.x1)),
            .y1 = @max(@max(box.y0, other.y0), @min(box.y1, other.y1)),
        };
        if (!std.math.isNan(both.x0) and !std.math.isNan(both.x1)) assert(both.x0 <= both.x1);
        if (!std.math.isNan(both.y0) and !std.math.isNan(both.y1)) assert(both.y0 <= both.y1);
        return both;
    }
};

test "a matrix and its inverse take a point there and back" {
    const matrix: Matrix = .{ .a = 0, .b = 2, .c = -3, .d = 0, .e = 10, .f = 20 };
    const back = matrix.inverted().?;
    const there = matrix.apply(5, 7);
    const again = back.apply(there[0], there[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 5), again[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 7), again[1], 0.001);
}

test "a matrix that squashes the plane flat, or has no number for its area, isn't undone" {
    try std.testing.expect((Matrix{ .a = 0, .d = 0 }).inverted() == null);
    try std.testing.expect((Matrix{ .a = std.math.nan(f32) }).inverted() == null);
    try std.testing.expect((Matrix{ .a = std.math.inf(f32), .d = 0 }).inverted() == null);
}

test "boxes that don't meet share an empty one" {
    const box: Box = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 };
    const apart = box.intersection(.{ .x0 = 20, .y0 = 4, .x1 = 30, .y1 = 6 });
    try std.testing.expectEqual(apart.x0, apart.x1);
    try std.testing.expectEqual(Box{ .x0 = 20, .y0 = 4, .x1 = 20, .y1 = 6 }, apart);
}
