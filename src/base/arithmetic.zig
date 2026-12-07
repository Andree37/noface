//! Whole-number arithmetic the language leaves to be written out: one way each, so a
//! rounding is never spelt two ways that differ at an edge.
const std = @import("std");
const assert = std.debug.assert;

/// `a / b`, rounded up: how many `b`s it takes to hold `a`.
pub fn div_ceil(comptime T: type, a: T, b: T) T {
    comptime assert(@typeInfo(T).int.signedness == .unsigned);
    assert(b > 0);
    assert(a <= std.math.maxInt(T) - (b - 1)); // `a + b - 1` fits
    const quotient = (a + (b - 1)) / b;
    assert(quotient * b >= a); // Holds it
    return quotient;
}

test "a division rounded up holds what's divided, and takes no more" {
    try std.testing.expectEqual(@as(u32, 0), div_ceil(u32, 0, 4));
    try std.testing.expectEqual(@as(u32, 1), div_ceil(u32, 1, 4));
    try std.testing.expectEqual(@as(u32, 1), div_ceil(u32, 4, 4));
    try std.testing.expectEqual(@as(u32, 2), div_ceil(u32, 5, 4));
    const most = std.math.maxInt(u8);
    try std.testing.expectEqual(@as(u8, most), div_ceil(u8, most, 1));
}
