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

    /// `m` then `n`: a point through `m` first.
    // Assertions: arithmetic on the file's own numbers, which may be anything finite.
    pub fn then(m: Matrix, n: Matrix) Matrix {
        return .{
            .a = m.a * n.a + m.b * n.c,
            .b = m.a * n.b + m.b * n.d,
            .c = m.c * n.a + m.d * n.c,
            .d = m.c * n.b + m.d * n.d,
            .e = m.e * n.a + m.f * n.c + n.e,
            .f = m.e * n.b + m.f * n.d + n.f,
        };
    }

    pub fn apply(m: Matrix, x: f32, y: f32) [2]f32 {
        return .{ m.a * x + m.c * y + m.e, m.b * x + m.d * y + m.f };
    }

    /// The matrix undoing `m`; null for one that squashes the plane flat.
    // Assertions: arithmetic on the file's own numbers, which may be anything finite.
    pub fn inverted(m: Matrix) ?Matrix {
        const det = m.a * m.d - m.b * m.c;
        if (!(@abs(det) > 0)) return null; // None, or a NaN
        return .{
            .a = m.d / det,
            .b = -m.b / det,
            .c = -m.c / det,
            .d = m.a / det,
            .e = (m.c * m.f - m.d * m.e) / det,
            .f = (m.b * m.e - m.a * m.f) / det,
        };
    }

    /// Six numbers as a matrix; null when they aren't.
    pub fn of(o: []const Object) ?Matrix {
        if (o.len != 6) return null;
        var v: [6]f32 = undefined;
        for (o, &v) |item, *out| out.* = @floatCast(item.number() orelse return null);
        return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
    }
};

test "a matrix and its inverse take a point there and back" {
    const m: Matrix = .{ .a = 0, .b = 2, .c = -3, .d = 0, .e = 10, .f = 20 };
    const back = m.inverted().?;
    const there = m.apply(5, 7);
    const again = back.apply(there[0], there[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 5), again[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 7), again[1], 0.001);
    try std.testing.expect((Matrix{ .a = 0, .d = 0 }).inverted() == null);
}
