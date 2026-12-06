//! Hexadecimal digits as a PDF writes them (ISO 32000-1, 7.3.4.3 and 7.3.5): in hex
//! strings, `#xx` name escapes, the ASCIIHex filter and a CMap's codes. Each digit is
//! read here alone, `0`–`9`, `a`–`f` or `A`–`F`: nothing a number parser also takes (a
//! sign, an underscore) is one.
const std = @import("std");
const assert = std.debug.assert;

/// The value of hex digit `c`; null for any other byte.
// Assertions: a switch on one byte, each arm its own range: nothing of ours to check.
pub fn digit(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}

/// The byte two hex digits make, the high one first; null unless both are digits.
pub fn byte(high: u8, low: u8) ?u8 {
    const h = digit(high) orelse return null;
    const l = digit(low) orelse return null;
    const out = @as(u8, h) << 4 | l;
    assert(out >> 4 == h);
    assert(out & 0xf == l);
    return out;
}

test "hex digits are the sixteen alone, either case" {
    try std.testing.expectEqual(@as(?u4, 10), digit('a'));
    try std.testing.expectEqual(@as(?u4, 15), digit('F'));
    try std.testing.expectEqual(@as(?u4, 9), digit('9'));
    for ("+-_ gG/#") |c| try std.testing.expect(digit(c) == null);
    try std.testing.expectEqual(@as(?u8, 0x4a), byte('4', 'A'));
    try std.testing.expect(byte('+', '1') == null);
    try std.testing.expect(byte('1', '_') == null);
}
