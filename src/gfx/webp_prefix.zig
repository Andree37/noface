//! The bits of a lossless WebP (RFC 9649, 3.2: each byte's least significant first) and
//! its prefix codes (3.7.2.1): read from their code lengths, simple or normal, checked
//! to be complete, and decoded a symbol at a time, the codes 8 bits long or shorter in
//! one look-up and the longer ones a bit at a time, canonically (as DEFLATE's are).
const std = @import("std");
const assert = std.debug.assert;

pub const Error = error{BadWebp};

/// The bits of a stream, least significant first (3.2), read ahead into a buffer. Past
/// its data it reads zeros, counted, so a stream cut short is seen (`overran`) rather
/// than read on.
pub const BitReader = struct {
    data: []const u8,
    at: u32 = 0,
    past_end: u32 = 0,
    buffer: u64 = 0,
    count: u32 = 0,

    const byte_bits = 8;
    /// Bits the buffer is kept above when it's filled: a read of up to 32 always fits.
    const filled_least = @bitSizeOf(u64) - byte_bits;
    /// The most bits read at once.
    pub const read_most = 32;

    pub fn init(data: []const u8) BitReader {
        assert(data.len <= std.math.maxInt(u32));
        const reader: BitReader = .{ .data = data };
        assert(reader.count == 0);
        return reader;
    }

    fn fill(reader: *BitReader) void {
        assert(reader.count <= @bitSizeOf(u64));
        for (0..@bitSizeOf(u64) / byte_bits) |_| {
            if (reader.count > filled_least) break;
            var byte: u64 = 0;
            if (reader.at < reader.data.len) {
                byte = reader.data[reader.at];
                reader.at += 1;
            } else {
                reader.past_end += 1;
            }
            reader.buffer |= byte << @intCast(reader.count);
            reader.count += byte_bits;
        }
        assert(reader.count > filled_least);
    }

    /// The next `count` bits, not taken.
    pub fn peek(reader: *BitReader, count: u6) u32 {
        assert(count <= read_most);
        if (reader.count < count) reader.fill();
        const mask = (@as(u64, 1) << count) - 1;
        return @intCast(reader.buffer & mask);
    }

    /// Takes `count` bits, peeked.
    pub fn skip(reader: *BitReader, count: u6) void {
        assert(count <= reader.count);
        reader.buffer >>= count;
        reader.count -= count;
    }

    /// `ReadBits(count)` (3.2).
    pub fn read(reader: *BitReader, count: u6) u32 {
        const value = reader.peek(count);
        reader.skip(count);
        assert(value < @as(u64, 1) << count);
        return value;
    }

    pub fn flag(reader: *BitReader) bool {
        return reader.read(1) == 1;
    }

    /// Whether the bits taken so far needed more than the data has.
    pub fn overran(reader: *const BitReader) bool {
        assert(reader.at <= reader.data.len);
        const loaded = (@as(u64, reader.at) + reader.past_end) * byte_bits;
        assert(loaded >= reader.count);
        return loaded - reader.count > @as(u64, reader.data.len) * byte_bits;
    }
};

/// The longest code (3.7.2.1.2: code lengths 1 to 15).
pub const length_most = 15;
/// Codes this long or shorter are looked up in one step.
const fast_bits = 8;
const fast_size = 1 << fast_bits;
/// A look-up entry's length when the code is longer than `fast_bits`: decoded bit by bit.
const length_long = length_most + 1;

/// A symbol and its code's length, as one look-up gives it.
const Entry = struct { symbol: u16, length: u8 };

/// A prefix code: a look-up by the next `fast_bits` bits, and, for its longer codes, by
/// length how many codes there are, the first canonical code, and where its symbols
/// start among `sorted`, which are by length, then by symbol.
pub const Code = struct {
    fast: [fast_size]Entry,
    counts: [length_most + 1]u16,
    firsts: [length_most + 1]u16,
    offsets: [length_most + 1]u16,
    sorted: []const u16,

    /// Decodes a symbol.
    pub fn decode(code: *const Code, reader: *BitReader) u16 {
        const entry = code.fast[reader.peek(fast_bits)];
        if (entry.length < length_long) {
            reader.skip(@intCast(entry.length));
            return entry.symbol;
        }
        // Longer than a look-up: its bits one by one, the code's most significant first
        var canonical: u32 = 0;
        for (1..length_most + 1) |length| {
            canonical = canonical << 1 | reader.read(1);
            const first = code.firsts[length];
            if (canonical >= first and canonical - first < code.counts[length]) {
                const index = code.offsets[length] + canonical - first;
                assert(length > fast_bits);
                return code.sorted[index];
            }
        }
        unreachable; // A complete code (`build`) has a symbol for every 15 bits
    }
};

/// Builds `code` from each symbol's code length (0: none) as a canonical prefix code,
/// its sorted symbols kept in `sorted`, which it borrows: refused unless the code is
/// complete, or one symbol alone, which takes no bits (3.7.2.1).
pub fn build(code: *Code, lengths: []const u8, sorted: []u16) Error!void {
    assert(sorted.len >= lengths.len);
    assert(lengths.len <= std.math.maxInt(u16) + 1);
    code.counts = @splat(0);
    var last: u16 = 0;
    for (lengths, 0..) |length, symbol| {
        assert(length <= length_most);
        code.counts[length] += 1;
        if (length > 0) last = @intCast(symbol);
    }
    code.counts[0] = 0;
    var symbols: u32 = 0;
    for (code.counts) |count| symbols += count;
    if (symbols == 0) return error.BadWebp;
    if (symbols == 1) {
        // One symbol alone: no bits (3.7.2.1)
        code.fast = @splat(.{ .symbol = last, .length = 0 });
        sorted[0] = last;
        code.sorted = sorted[0..1];
        return;
    }
    // The bit strings of each length no shorter code starts, as the lengths go
    var unclaimed: i32 = 1;
    for (code.counts[1..]) |count| {
        unclaimed = 2 * unclaimed - count;
        if (unclaimed < 0) return error.BadWebp; // More codes than bits for them
    }
    if (unclaimed != 0) return error.BadWebp; // Bit strings no code starts
    sort_symbols(code, lengths, sorted);
    fill_fast(code);
    assert(code.sorted.len == symbols);
}

/// Each length's first canonical code and its symbols' place, and the symbols sorted
/// by length, then by symbol (as DEFLATE's codes are assigned, RFC 1951, 3.2.2).
fn sort_symbols(code: *Code, lengths: []const u8, sorted: []u16) void {
    var offset: u16 = 0;
    var canonical: u16 = 0;
    code.offsets[0] = 0;
    code.firsts[0] = 0;
    for (1..length_most + 1) |length| {
        canonical = (canonical + code.counts[length - 1]) << 1;
        code.firsts[length] = canonical;
        code.offsets[length] = offset;
        offset += code.counts[length];
    }
    var next = code.offsets;
    for (lengths, 0..) |length, symbol| {
        if (length == 0) continue;
        sorted[next[length]] = @intCast(symbol);
        next[length] += 1;
    }
    code.sorted = sorted[0..offset];
    assert(next[length_most] == offset);
    assert(offset >= 2);
}

/// The one-step look-up: each code of `fast_bits` or fewer at every entry its bits
/// start, read least significant first; the others' entries say to go bit by bit.
fn fill_fast(code: *Code) void {
    code.fast = @splat(.{ .symbol = 0, .length = length_long });
    for (1..fast_bits + 1) |length| {
        const count = code.counts[length];
        for (0..count) |index| {
            const canonical: u16 = @intCast(code.firsts[length] + index);
            const symbol = code.sorted[code.offsets[length] + index];
            const shift: u4 = @intCast(@bitSizeOf(u16) - length);
            const reversed = @bitReverse(canonical) >> shift;
            var at: u32 = reversed;
            const step = @as(u32, 1) << @intCast(length);
            for (0..@as(u32, fast_size) >> @intCast(length)) |_| {
                code.fast[at] = .{ .symbol = symbol, .length = @intCast(length) };
                at += step;
            }
            assert(at - step < fast_size);
        }
    }
    assert(code.fast.len == fast_size);
}

/// The code lengths' own code: its alphabet, and the order its lengths are written in
/// (3.7.2.1.2, `kCodeLengthCodeOrder`).
const length_codes = 19;
const length_code_order = [length_codes]u8{
    17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
};
/// The code-length codes that repeat (3.7.2.1.2): the last length, or zeros, each with
/// its extra bits and the least repeat.
const repeat_last = 16;
const repeat_zeros_short = 17;
const repeat_zeros_long = 18;
/// The length code 16 repeats before any length but zero is read.
const length_unread = 8;

/// The most symbols a code has: green's with the largest colour cache (3.6.2.3).
pub const alphabet_most = 256 + 24 + (1 << 11);

/// Reads a prefix code of `alphabet` symbols (3.7.2.1) into `code`, its sorted symbols
/// in `sorted`, which it borrows.
pub fn read(code: *Code, reader: *BitReader, alphabet: u32, sorted: []u16) Error!void {
    assert(alphabet >= 2);
    assert(alphabet <= alphabet_most);
    var lengths: [alphabet_most]u8 = undefined;
    const these = lengths[0..alphabet];
    @memset(these, 0);
    if (reader.flag()) {
        // Simple: one or two symbols, of length 1 (3.7.2.1.1)
        const two = reader.flag();
        const first_bits: u6 = if (reader.flag()) 8 else 1;
        const first = reader.read(first_bits);
        if (first >= alphabet) return error.BadWebp;
        these[first] = 1;
        if (two) {
            const second = reader.read(8);
            if (second >= alphabet) return error.BadWebp;
            these[second] = 1;
        }
    } else {
        try read_lengths(reader, these);
    }
    try build(code, these, sorted);
    assert(code.sorted.len <= alphabet);
}

/// A normal code's lengths (3.7.2.1.2), read through the code lengths' code.
fn read_lengths(reader: *BitReader, lengths: []u8) Error!void {
    assert(lengths.len >= 2);
    var length_lengths: [length_codes]u8 = @splat(0);
    const count = 4 + reader.read(4);
    for (length_code_order[0..count]) |symbol| length_lengths[symbol] = @intCast(reader.read(3));
    var length_code: Code = undefined;
    var length_sorted: [length_codes]u16 = undefined;
    try build(&length_code, &length_lengths, &length_sorted);
    var most: u32 = @intCast(lengths.len);
    if (reader.flag()) {
        const bits: u6 = @intCast(2 + 2 * reader.read(3));
        most = 2 + reader.read(bits);
        if (most > lengths.len) return error.BadWebp;
    }
    var symbol: u32 = 0;
    var previous: u8 = length_unread;
    // Each turn reads a length or a repeat, at least one symbol's: at most one a symbol
    for (0..lengths.len) |_| {
        if (symbol >= lengths.len or most == 0) break;
        most -= 1;
        const coded = length_code.decode(reader);
        if (coded < repeat_last) {
            lengths[symbol] = @intCast(coded);
            if (coded != 0) previous = @intCast(coded);
            symbol += 1;
            continue;
        }
        const repeat: Repeat = switch (coded) {
            repeat_last => .{ .value = previous, .extra = 2, .least = 3 },
            repeat_zeros_short => .{ .value = 0, .extra = 3, .least = 3 },
            repeat_zeros_long => .{ .value = 0, .extra = 7, .least = 11 },
            else => unreachable, // The code-length code has 19 symbols
        };
        const times = repeat.least + reader.read(repeat.extra);
        if (symbol + times > lengths.len) return error.BadWebp;
        @memset(lengths[symbol..][0..times], repeat.value);
        symbol += times;
    }
    assert(symbol <= lengths.len);
}

/// A repeat of the code-length code: the length it repeats, its extra bits, and the
/// least it repeats.
const Repeat = struct { value: u8, extra: u6, least: u32 };

test "a canonical code decodes each symbol from its bits, least significant first" {
    // Lengths 2, 1, 3, 3: codes 10, 0, 110, 111 (RFC 1951, 3.2.2's way)
    var code: Code = undefined;
    var sorted: [4]u16 = undefined;
    try build(&code, &.{ 2, 1, 3, 3 }, &sorted);
    // Symbols 1, 0, 2, 3: bits 0, 1 0, 1 1 0, 1 1 1, packed least significant first
    const bits = [_]u8{ 0b1101_1010, 0b0000_0001 };
    var reader = BitReader.init(&bits);
    try std.testing.expectEqual(@as(u16, 1), code.decode(&reader));
    try std.testing.expectEqual(@as(u16, 0), code.decode(&reader));
    try std.testing.expectEqual(@as(u16, 2), code.decode(&reader));
    try std.testing.expectEqual(@as(u16, 3), code.decode(&reader));
    try std.testing.expect(!reader.overran());
}

test "a code is refused unless it's complete, or a symbol alone" {
    var code: Code = undefined;
    var sorted: [4]u16 = undefined;
    try std.testing.expectError(error.BadWebp, build(&code, &.{ 1, 1, 1 }, &sorted));
    try std.testing.expectError(error.BadWebp, build(&code, &.{ 1, 2, 0 }, &sorted));
    try std.testing.expectError(error.BadWebp, build(&code, &.{ 0, 0, 0 }, &sorted));
    try build(&code, &.{ 0, 3, 0 }, &sorted);
    var reader = BitReader.init(&.{});
    try std.testing.expectEqual(@as(u16, 1), code.decode(&reader));
    try std.testing.expect(!reader.overran()); // A symbol alone takes no bits
}

test "codes longer than a look-up are decoded bit by bit" {
    // Lengths 1, 2, ..., 14, 15, 15: a code down to 15 bits
    var lengths: [16]u8 = undefined;
    for (&lengths, 0..) |*length, index| length.* = @intCast(@min(index + 1, length_most));
    var code: Code = undefined;
    var sorted: [16]u16 = undefined;
    try build(&code, &lengths, &sorted);
    // Symbol 12's code is twelve ones and a zero (13 bits), least significant first
    const bits = [_]u8{ 0xff, 0b0000_1111 };
    var reader = BitReader.init(&bits);
    try std.testing.expectEqual(@as(u16, 12), code.decode(&reader));
    try std.testing.expect(!reader.overran());
    // The byte's last 3 bits are three symbol 0s; a fourth is past the data
    for (0..3) |_| try std.testing.expectEqual(@as(u16, 0), code.decode(&reader));
    try std.testing.expect(!reader.overran());
    _ = code.decode(&reader);
    try std.testing.expect(reader.overran());
}
