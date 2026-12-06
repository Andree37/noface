//! UTF-16BE as a PDF writes text (ISO 32000-1, 7.9.2.2 and 9.10.3): a text string after
//! its byte order mark, and a `ToUnicode` map's characters. Read here alone, a
//! surrogate pair joined into the one character it stands for.
const std = @import("std");
const assert = std.debug.assert;

/// The characters of big-endian UTF-16 `bytes`, one at a time.
pub const Decoder = struct {
    bytes: []const u8,
    at: u32 = 0,

    /// The next character, a high and a low surrogate joined; one standing alone comes
    /// as itself, for the caller to pass over, as it stands for nothing. Null at the
    /// end, an odd last byte left.
    pub fn next(d: *Decoder) ?u21 {
        assert(d.at <= d.bytes.len);
        const first = d.next_unit() orelse return null;
        if (first >= high_first and first <= high_last) {
            const saved = d.at;
            if (d.next_unit()) |low| {
                if (low >= low_first and low <= low_last) {
                    const high_bits = @as(u21, first - high_first) << 10;
                    return pairs_first + high_bits + (low - low_first);
                }
            }
            d.at = saved; // Not its pair: read on its own next
        }
        assert(d.at <= d.bytes.len);
        return first;
    }

    fn next_unit(d: *Decoder) ?u16 {
        if (d.at + 2 > d.bytes.len) return null;
        const u = std.mem.readInt(u16, d.bytes[d.at..][0..2], .big);
        d.at += 2;
        return u;
    }
};

/// Whether `cp` is a surrogate: half a pair, no character by itself.
pub fn is_surrogate(cp: u21) bool {
    return cp >= high_first and cp <= low_last;
}

const high_first = 0xd800;
const high_last = 0xdbff;
const low_first = 0xdc00;
const low_last = 0xdfff;
/// The first character a pair stands for, past the 16-bit plane.
const pairs_first = 0x10000;

test "pairs are joined, a surrogate alone comes as itself, an odd byte is left" {
    var d: Decoder = .{ .bytes = "\x00D\xD8\x3D\xDE\x00\xD8\x00\x00A\x00" };
    try std.testing.expectEqual(@as(?u21, 'D'), d.next());
    try std.testing.expectEqual(@as(?u21, 0x1F600), d.next());
    const lone = d.next().?;
    try std.testing.expect(is_surrogate(lone));
    try std.testing.expectEqual(@as(?u21, 'A'), d.next());
    try std.testing.expectEqual(@as(?u21, null), d.next());
}
