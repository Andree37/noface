//! Coded data's bits, the first of each byte first (T.4 and T.6's codes, T.88 5.4.1's bit
//! packing, ISO 32000-1's LZW codes, 7.4.4.2, and meshes, 8.7.4.5.5). Past the data's end
//! they're 0s, told by `past_end`.
const std = @import("std");
const assert = std.debug.assert;

/// The most bits read at once: a JBIG2 value's 32 (T.88 B.4, A.2's widest field).
pub const read_bits_most = 32;
/// The most bits `peek` gives at once, half of `read`'s.
const peek_bits_most = 16;

pub const Bits = struct {
    data: []const u8,
    at: u64 = 0,

    pub fn total(bits: *const Bits) u64 {
        return @as(u64, bits.data.len) * 8;
    }

    /// The next `count` bits, the first the highest, without reading them.
    pub fn peek(bits: *const Bits, comptime count: u5) u16 {
        comptime assert(count >= 1);
        comptime assert(count <= peek_bits_most);
        const byte = bits.at / 8;
        var window: u32 = 0;
        for (0..3) |index| {
            const at = byte + index;
            const value: u32 = if (at < bits.data.len) bits.data[@intCast(at)] else 0;
            window = window << 8 | value;
        }
        const shift: u5 = @intCast(24 - bits.at % 8 - count);
        const mask = (@as(u32, 1) << count) - 1;
        return @intCast(window >> shift & mask);
    }

    pub fn skip(bits: *Bits, count: u32) void {
        assert(count <= read_bits_most);
        bits.at += count;
    }

    pub fn read_bit(bits: *Bits) u1 {
        const bit: u1 = @intCast(bits.peek(1));
        bits.skip(1);
        return bit;
    }

    /// The next `count` bits read, the first the highest: up to 32 of them.
    pub fn read(bits: *Bits, count: u6) u32 {
        assert(count <= read_bits_most);
        var value: u32 = 0;
        var left = count;
        for (0..read_bits_most / peek_bits_most) |_| {
            if (left == 0) break;
            const now: u5 = @intCast(@min(left, peek_bits_most));
            const high: u32 = switch (now) {
                inline 1...peek_bits_most => |n| bits.peek(n),
                else => unreachable,
            };
            value = value << now | high;
            bits.skip(now);
            left -= now;
        }
        assert(left == 0);
        return value;
    }

    /// The next `count` bits read, as `read` reads them: null, and nothing read, when
    /// fewer than `count` are left in the data.
    pub fn read_within(bits: *Bits, count: u6) ?u32 {
        assert(count <= read_bits_most);
        if (bits.at + count > bits.total()) return null;
        const value = bits.read(count);
        assert(!bits.past_end());
        return value;
    }

    /// The 0 bits from here, to `most` at most, and only within the data.
    pub fn zeros(bits: *const Bits, most: u64) u64 {
        var count: u64 = 0;
        while (count < most and bits.at + count < bits.total()) : (count += 1) {
            if (bits.one_at(bits.at + count)) break;
        }
        assert(count <= most);
        if (count < most and bits.at + count < bits.total()) assert(bits.one_at(bits.at + count));
        return count;
    }

    /// Whether bit `at` of the data is a 1.
    pub fn one_at(bits: *const Bits, at: u64) bool {
        assert(at < bits.total());
        return bits.data[@intCast(at / 8)] >> @intCast(7 - at % 8) & 1 == 1;
    }

    pub fn align_byte(bits: *Bits) void {
        bits.at = std.mem.alignForward(u64, bits.at, 8);
        assert(bits.at % 8 == 0);
    }

    /// The next `count` whole bytes, read past: what's of them in the data (T.88, 6.4.11).
    pub fn bytes(bits: *Bits, count: u64) []const u8 {
        bits.align_byte();
        const start = @min(bits.at / 8, bits.data.len);
        const end = @min(start + count, bits.data.len);
        bits.at += count * 8;
        assert(end >= start);
        assert(end <= bits.data.len);
        return bits.data[@intCast(start)..@intCast(end)];
    }

    /// Whether what was read ran past the data: into the 0s after it.
    pub fn past_end(bits: *const Bits) bool {
        return bits.at > bits.total();
    }
};

test "bits are read across bytes, 32 at once, and as 0s past the end" {
    var bits: Bits = .{ .data = &.{ 0x2f, 0x05, 0xc1, 0xff, 0x80 } };
    try std.testing.expectEqual(@as(u32, 0b001), bits.read(3));
    try std.testing.expectEqual(@as(u32, 0b01111_0000_0101_1100_0001_1111_1111_100), bits.read(32));
    try std.testing.expect(!bits.past_end());
    try std.testing.expectEqual(@as(u32, 0), bits.read(8));
    try std.testing.expect(bits.past_end());
}

test "whole bytes are read from the next one that starts" {
    var bits: Bits = .{ .data = &.{ 0xff, 1, 2, 3 }, .at = 3 };
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, bits.bytes(2));
    try std.testing.expectEqual(@as(u32, 3), bits.read(8));
}

test "more bits than are left are not read within the data, and leave it where it was" {
    var within: Bits = .{ .data = &.{ 0xab, 0xcd } };
    try std.testing.expectEqual(@as(?u32, 0xabc), within.read_within(12));
    try std.testing.expectEqual(@as(?u32, null), within.read_within(5));
    try std.testing.expectEqual(@as(?u32, 0xd), within.read_within(4));
    try std.testing.expect(!within.past_end());
}
