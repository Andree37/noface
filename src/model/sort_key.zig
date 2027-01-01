//! Keys that sort as bytes do: texts ignoring case, numbers and places in a series, written
//! one after another, the first to differ deciding.
const std = @import("std");
const assert = std.debug.assert;
const unicode = @import("../text/unicode.zig");

/// The longest text in a key: as much as the library's index keeps of one.
pub const text_bytes_max: u32 = 256;
/// A character's most bytes as folded for each it had: a damaged byte is written as two.
const folded_bytes_a_byte = 2;
/// The most texts in a key, and the most its numbers take beside them.
const texts_max = 2;
const numbers_bytes_max = 16;
/// What a byte no character starts at is written after: past every character's first.
const no_character = 0xff;

/// A key being written, in memory of its own.
pub const Key = struct {
    buffer: [bytes_max]u8 = undefined,
    len: u32 = 0,

    pub const bytes_max: u32 =
        texts_max * (folded_bytes_a_byte * text_bytes_max + 1) + numbers_bytes_max;

    pub fn bytes(key: *const Key) []const u8 {
        assert(key.len <= bytes_max);
        return key.buffer[0..key.len];
    }

    /// Adds `text` ignoring case, as `unicode.order_ignoring_case` orders texts: its start, as
    /// much as the index keeps.
    pub fn add_text(key: *Key, text: []const u8) void {
        const kept: u32 = @intCast(@min(text.len, text_bytes_max));
        const end = unicode.start_at_or_before(text, kept);
        assert(key.len + folded_bytes_a_byte * end + 1 <= bytes_max);
        var at: u32 = 0;
        while (at < end) {
            const c = unicode.character_at(text[0..end], at) orelse {
                key.add_bytes(&.{ no_character, text[at] });
                at += 1;
                continue;
            };
            var folded: [4]u8 = undefined;
            key.add_bytes(unicode.encode(unicode.fold_case(c.cp), &folded).?);
            at += c.len;
        }
        assert(at == end);
        key.add_bytes(&.{0});
    }

    /// Adds `number`, the smaller first.
    pub fn add_number(key: *Key, comptime T: type, number: T) void {
        comptime assert(@typeInfo(T).int.signedness == .unsigned);
        key.add_bytes(&std.mem.toBytes(std.mem.nativeToBig(T, number)));
    }

    /// Adds `number`, the larger first.
    pub fn add_number_falling(key: *Key, comptime T: type, number: T) void {
        key.add_number(T, ~number);
    }

    /// Adds `place`, a number, the smaller first.
    pub fn add_place(key: *Key, place: f32) void {
        assert(!std.math.isNan(place));
        const sign: u32 = 1 << 31;
        const no_negative_zero = place + 0.0;
        const bits: u32 = @bitCast(no_negative_zero);
        const in_order = if (bits & sign != 0) ~bits else bits | sign;
        assert((in_order >= sign) == (place >= 0));
        key.add_number(u32, in_order);
    }

    fn add_bytes(key: *Key, added: []const u8) void {
        assert(key.len + added.len <= bytes_max);
        @memcpy(key.buffer[key.len..][0..added.len], added);
        key.len += @intCast(added.len);
    }
};

test "texts' keys sort as the texts do ignoring case, damaged ones too" {
    const texts = [_][]const u8{
        "",          "a",    "A",     "ab",
        "Élan",
        "élan",
        "zebra",     "\xc3", "\xc4",  "a\xc3b",
        "\u{23a}",
        "Σο",
        "\u{1f600}", "the",  "The b", "\xff",
    };
    for (texts) |a| for (texts) |b| {
        var key_a: Key = .{};
        var key_b: Key = .{};
        key_a.add_text(a);
        key_b.add_text(b);
        const wanted = unicode.order_ignoring_case(a, b);
        try std.testing.expectEqual(wanted, std.mem.order(u8, key_a.bytes(), key_b.bytes()));
    };
}

test "the longest texts fit a key, whatever is in them" {
    for ([_][]const u8{ "\xff", "\u{23a}", "a" }) |unit| {
        var text: [text_bytes_max + 8]u8 = undefined;
        for (&text, 0..) |*byte, i| byte.* = unit[i % unit.len];
        var key: Key = .{};
        for (0..texts_max) |_| key.add_text(&text);
        key.add_number(u64, 1);
        key.add_number_falling(u64, 1);
        try std.testing.expect(key.len <= Key.bytes_max);
    }
}

test "numbers' and places' keys sort as the numbers do" {
    const inf = std.math.inf(f32);
    const places = [_]f32{ -inf, -2, -0.5, 0, 0.1, 1, 1.5, 200, inf };
    const numbers = [_]u64{ 0, 1, 255, 256, std.math.maxInt(u32) + 1, std.math.maxInt(u64) };
    for (places[0 .. places.len - 1], places[1..]) |a, b| {
        var keys: [2]Key = @splat(.{});
        keys[0].add_place(a);
        keys[1].add_place(b);
        try std.testing.expect(std.mem.lessThan(u8, keys[0].bytes(), keys[1].bytes()));
    }
    for (numbers[0 .. numbers.len - 1], numbers[1..]) |a, b| {
        var keys: [2]Key = @splat(.{});
        keys[0].add_number(u64, a);
        keys[1].add_number(u64, b);
        try std.testing.expect(std.mem.lessThan(u8, keys[0].bytes(), keys[1].bytes()));
        keys = @splat(.{});
        keys[0].add_number_falling(u64, a);
        keys[1].add_number_falling(u64, b);
        try std.testing.expect(std.mem.lessThan(u8, keys[1].bytes(), keys[0].bytes()));
    }
    var zeros: [2]Key = @splat(.{});
    zeros[0].add_place(0);
    zeros[1].add_place(-0.0);
    try std.testing.expectEqualSlices(u8, zeros[0].bytes(), zeros[1].bytes());
}
