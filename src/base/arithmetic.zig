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

/// The unsigned number `bytes` make, the first the most significant (big-endian): no
/// more of them than a `T` holds.
pub fn big_endian(comptime T: type, bytes: []const u8) T {
    comptime assert(@typeInfo(T).int.signedness == .unsigned);
    comptime assert(@bitSizeOf(T) > 8); // A byte shifted in whole
    assert(bytes.len <= @sizeOf(T));
    var value: T = 0;
    for (bytes) |byte| value = value << 8 | byte;
    if (bytes.len < @sizeOf(T)) {
        assert(value >> @intCast(bytes.len * 8) == 0); // No more than its bytes hold
    }
    return value;
}

test "bytes make a number, the first the most significant" {
    try std.testing.expectEqual(@as(u32, 0), big_endian(u32, ""));
    try std.testing.expectEqual(@as(u32, 0x0102), big_endian(u32, "\x01\x02"));
    try std.testing.expectEqual(@as(u32, 0xffffffff), big_endian(u32, "\xff\xff\xff\xff"));
    const eight = "\x01\x02\x03\x04\x05\x06\x07\x08";
    try std.testing.expectEqual(@as(u64, 0x0102030405060708), big_endian(u64, eight));
}

test "a division rounded up holds what's divided, and takes no more" {
    try std.testing.expectEqual(@as(u32, 0), div_ceil(u32, 0, 4));
    try std.testing.expectEqual(@as(u32, 1), div_ceil(u32, 1, 4));
    try std.testing.expectEqual(@as(u32, 1), div_ceil(u32, 4, 4));
    try std.testing.expectEqual(@as(u32, 2), div_ceil(u32, 5, 4));
    const most = std.math.maxInt(u8);
    try std.testing.expectEqual(@as(u8, most), div_ceil(u8, most, 1));
}
