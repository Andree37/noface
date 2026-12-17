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
    pub fn next(decoder: *Decoder) ?u21 {
        assert(decoder.at <= decoder.bytes.len);
        const first = decoder.next_unit() orelse return null;
        if (first >= high_first and first <= high_last) {
            const saved = decoder.at;
            if (decoder.next_unit()) |low| {
                if (low >= low_first and low <= low_last) {
                    const high_bits = @as(u21, first - high_first) << 10;
                    return pairs_first + high_bits + (low - low_first);
                }
            }
            decoder.at = saved; // Not its pair: read on its own next
        }
        assert(decoder.at <= decoder.bytes.len);
        return first;
    }

    fn next_unit(decoder: *Decoder) ?u16 {
        if (decoder.at + 2 > decoder.bytes.len) return null;
        const unit = std.mem.readInt(u16, decoder.bytes[decoder.at..][0..2], .big);
        decoder.at += 2;
        return unit;
    }
};

/// Whether `code_point` is a surrogate: half a pair, no character by itself.
pub fn is_surrogate(code_point: u21) bool {
    return code_point >= high_first and code_point <= low_last;
}

/// The first and last surrogates, the high ones' first and the low ones' last.
pub const surrogate_first = high_first;
pub const surrogate_last = low_last;

const high_first = 0xd800;
const high_last = 0xdbff;
const low_first = 0xdc00;
const low_last = 0xdfff;
/// The first character a pair stands for, past the 16-bit plane.
const pairs_first = 0x10000;
/// The most one unit holds: the last character of the 16-bit plane.
pub const unit_max = pairs_first - 1;

test "pairs are joined, a surrogate alone comes as itself, an odd byte is left" {
    var decoder: Decoder = .{ .bytes = "\x00D\xD8\x3D\xDE\x00\xD8\x00\x00A\x00" };
    try std.testing.expectEqual(@as(?u21, 'D'), decoder.next());
    try std.testing.expectEqual(@as(?u21, 0x1F600), decoder.next());
    const lone = decoder.next().?;
    try std.testing.expect(is_surrogate(lone));
    try std.testing.expectEqual(@as(?u21, 'A'), decoder.next());
    try std.testing.expectEqual(@as(?u21, null), decoder.next());
}
