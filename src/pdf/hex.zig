//! Hexadecimal digits as a PDF writes them (ISO 32000-1, 7.3.4.3 and 7.3.5): in hex
//! strings, `#xx` name escapes, the ASCIIHex filter and a CMap's codes. Each digit is
//! read here alone, `0`–`9`, `a`–`f` or `A`–`F`: nothing a number parser also takes (a
//! sign, an underscore) is one.
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");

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

/// The bytes the hex digits `raw` make, into `out`, white space passed over and an odd
/// last digit taken as followed by 0 (7.3.4.3): as many as `out` holds, the rest left.
/// How many; null for a byte that's neither a digit nor white space.
pub fn decode(out: []u8, raw: []const u8) ?u32 {
    var n: u32 = 0;
    var high: ?u4 = null;
    for (raw) |c| {
        if (lexer.is_space(c)) continue;
        const v = digit(c) orelse return null;
        if (high) |h| {
            if (n == out.len) return n;
            out[n] = @as(u8, h) << 4 | v;
            n += 1;
            high = null;
        } else high = v;
    }
    if (high) |h| {
        if (n < out.len) {
            out[n] = @as(u8, h) << 4;
            n += 1;
        }
    }
    assert(n <= out.len);
    assert(n <= decoded_max(raw));
    return n;
}

/// The bytes `decode` makes of `raw` at most: half its digits, rounded up.
pub fn decoded_max(raw: []const u8) u32 {
    assert(raw.len <= std.math.maxInt(u32));
    return @intCast(raw.len / 2 + 1);
}

/// The hex digits `raw` as one number, white space passed over: a code a CMap gives.
/// Null for a byte that's no digit, or for more digits than 32 bits hold.
pub fn value(raw: []const u8) ?u32 {
    const digits_max = 8; // A u32's
    comptime assert(digits_max * 4 == @bitSizeOf(u32));
    var v: u32 = 0;
    var digits: u32 = 0;
    for (raw) |c| {
        if (lexer.is_space(c)) continue;
        const d = digit(c) orelse return null;
        if (digits == digits_max) return null;
        v = v << 4 | d;
        digits += 1;
    }
    assert(digits <= digits_max);
    return v;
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

test "hex strings decode to bytes, an odd last digit followed by 0; codes to numbers" {
    var out: [4]u8 = undefined;
    try std.testing.expectEqual(@as(?u32, 3), decode(&out, "41 42\n3"));
    try std.testing.expectEqualSlices(u8, "AB0", out[0..3]);
    try std.testing.expectEqual(@as(?u32, 4), decode(&out, "0102030405"));
    try std.testing.expect(decode(&out, "4g") == null);
    try std.testing.expectEqual(@as(?u32, 0x1f600), value("0001 F600"));
    try std.testing.expect(value("123456789") == null);
}
