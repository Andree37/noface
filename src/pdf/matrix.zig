//! A 2D affine transformation (ISO 32000-1, 8.3.3 and 8.3.4): how a PDF's spaces map
//! one onto the next, from glyph to text to user space to the page and the device. Plain
//! geometry, shared by the text the walk places and the renderer that draws it.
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

    /// `matrix` then `other`: a point through `matrix` first.
    // Assertions: arithmetic on the file's own numbers, which may be anything finite.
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

    /// The matrix undoing `matrix`; null for one that squashes the plane flat.
    // Assertions: arithmetic on the file's own numbers, which may be anything finite.
    pub fn inverted(matrix: Matrix) ?Matrix {
        const determinant = matrix.a * matrix.d - matrix.b * matrix.c;
        if (!(@abs(determinant) > 0)) return null; // None, or a NaN
        return .{
            .a = matrix.d / determinant,
            .b = -matrix.b / determinant,
            .c = -matrix.c / determinant,
            .d = matrix.a / determinant,
            .e = (matrix.c * matrix.f - matrix.d * matrix.e) / determinant,
            .f = (matrix.b * matrix.e - matrix.a * matrix.f) / determinant,
        };
    }

    /// Six numbers as a matrix; null when they aren't.
    // Assertions: a reading of the content's operands, any of which may be anything.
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

test "a matrix and its inverse take a point there and back" {
    const matrix: Matrix = .{ .a = 0, .b = 2, .c = -3, .d = 0, .e = 10, .f = 20 };
    const back = matrix.inverted().?;
    const there = matrix.apply(5, 7);
    const again = back.apply(there[0], there[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 5), again[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 7), again[1], 0.001);
    try std.testing.expect((Matrix{ .a = 0, .d = 0 }).inverted() == null);
}
