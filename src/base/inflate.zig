//! Deflate (RFC 1951) inflated, into a buffer its caller gives: one as large as the data
//! (`exact`), one grown as it fills, or a window slid along it (`Stream`). The bytes before
//! where it goes on are what it made before, which its copies look back over (3.2.5). A
//! damaged stream gives what it made before the damage, and stops.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub const Error = error{Corrupt};

/// What deflate's copies look back over at most: a distance's most (RFC 1951, 3.2.5).
pub const history_len = 32 * 1024;
/// A window inflating is streamed through (`Stream`): the history, and as much again
/// made after it before it's slid back.
pub const window_len = 2 * history_len;
pub const Window = [window_len]u8;

/// The longest copy deflate codes, and the fewest bits it can be coded in: a length code
/// and a distance code of a bit each, the least a code has (RFC 1951, 3.2.5 and 3.2.7).
const copy_length_max = 258;
const copy_bits_min = 1 + 1;
/// The most bytes a byte of raw deflate inflates to: all its bits in the longest copies,
/// with no block's header, literal or end among them.
pub const expansion_max = copy_length_max * 8 / copy_bits_min;

/// The most bytes a stored block holds: its length is 16 bits (RFC 1951, 3.2.4).
pub const stored_size_max = std.math.maxInt(u16);
/// A stored block's header byte (3.2.3): whether it's the last in its first bit, the rest
/// zeros, stored's type and padding.
const stored_header_last = 1;
const stored_header_more = 0;

/// A block's type, the two bits after its first (3.2.3).
const BlockType = enum(u2) { stored = 0, fixed = 1, dynamic = 2, reserved = 3 };

/// The longest code (3.2.2), and the most bits a copy takes: a length's code and its extra
/// bits, then a distance's code and its own (3.2.5).
const code_bits_most = 15;
const length_extra_most = 5;
const distance_extra_most = 13;
const copy_bits_most = 2 * code_bits_most + length_extra_most + distance_extra_most;

/// The literal/length alphabet (3.2.5): 256 literals, the end of a block, and 29 length
/// codes, the fixed code's 286 and 287 never used (3.2.6), as distances 30 and 31.
const literal_symbols = 256;
const end_of_block = 256;
const length_codes = 29;
const length_symbols = 288;
const distance_codes = 30;
const distance_symbols = 32;
const copy_length_least = 3;
/// The code lengths' own code (3.2.7): 19 symbols, each length 3 bits, sent in this order.
const code_length_symbols = 19;
const code_length_bits = 3;
const code_length_order = [code_length_symbols]u8{
    16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
};
/// The bits of a dynamic block's counts, and the least and most those stand for (3.2.7).
const hlit_bits = 5;
const hdist_bits = 5;
const hclen_bits = 4;
const hlit_least = 257;
const hlit_most = 286;
const hdist_least = 1;
const hclen_least = 4;
/// The code lengths' code's symbols that repeat (3.2.7): the last length, or a zero.
const repeat_last = 16;
const repeat_zero = 17;
const repeat_zero_long = 18;
/// Lengths the code lengths code at most: every literal/length code and every distance.
const code_lengths_most = hlit_most + distance_codes;

/// The bits a code's table is first looked up with, and its entries: one for each value of
/// those bits, then the second tables of longer codes.
const length_primary_bits = 10;
const distance_primary_bits = 8;
const code_length_primary_bits = 7;
const length_entries = (1 << length_primary_bits) +
    linked_most(hlit_most, length_primary_bits);
const distance_entries = (1 << distance_primary_bits) +
    linked_most(distance_codes, distance_primary_bits);

/// The bits read ahead, in a word of the processor's own size, so shifted in one register:
/// at most a word less a bit, refilled to a word less a byte at least.
const Word = @Int(.unsigned, builtin.target.ptrBitWidth());
const word_bytes = @sizeOf(Word);
const bit_buffer_most = @bitSizeOf(Word) - 1;
const refilled_least = @bitSizeOf(Word) - 8;
/// The input a code read at full speed may read from where it starts: three refills of a
/// word, the bits of a copy's codes between them.
const fast_input_room = 3 * word_bytes + copy_bits_most / 8 + 1;
/// The most a copy may write past its end, and the room codes read at full speed need: the
/// longest copy and that.
const copy_chunk = 16;
const fast_room = copy_length_max + copy_chunk;

comptime {
    assert(expansion_max == 1032);
    assert(refilled_least >= code_bits_most + length_extra_most);
    assert(refilled_least >= distance_extra_most);
    assert(refilled_least + 8 - 1 == bit_buffer_most);
    assert(code_length_primary_bits == (1 << code_length_bits) - 1);
    assert(length_entries == 2536);
    assert(distance_entries == 672);
}

/// The most entries second tables take, for a complete code of `symbols`: tables as deep as
/// may be, each a whole binary tree of codes, which takes a symbol more than it's deep.
fn linked_most(symbols: u32, primary_bits: u32) u32 {
    const depth_most = code_bits_most - primary_bits;
    var left = symbols;
    var entries: u32 = 0;
    for (0..symbols) |_| {
        if (left < 2) break;
        const depth: u32 = @min(depth_most, left - 1);
        const tree_entries = @as(u32, 1) << @intCast(depth);
        const tree_symbols_least = depth + 1;
        entries += tree_entries;
        left -= tree_symbols_least;
    }
    assert(left < 2);
    assert(entries > 0);
    return entries;
}

/// What a code's table entry means.
const Kind = enum(u4) { literal, length, end, link, distance, invalid };

const Entry = packed struct(u32) {
    /// A literal's byte, a length's or distance's base, or where a linked table starts.
    value: u16,
    /// The bits its code takes, a link's those of the first look-up.
    code_bits: u8,
    /// The extra bits after its code (3.2.5), or a linked table's index bits.
    extra_bits: u4,
    kind: Kind,
};

const invalid_entry: Entry = .{ .value = 0, .code_bits = 0, .extra_bits = 0, .kind = .invalid };

/// A block's two codes' tables.
const Tables = struct {
    lengths: [length_entries]Entry,
    distances: [distance_entries]Entry,
};

/// The literal/length alphabet's meanings, by the table of 3.2.5: each length code's base
/// follows what the last's extra bits reach, the longest copy's code its own.
const length_meanings: [length_symbols]Entry = meanings: {
    var meanings: [length_symbols]Entry = @splat(invalid_entry);
    for (0..literal_symbols) |byte| {
        meanings[byte] = .{ .value = byte, .code_bits = 0, .extra_bits = 0, .kind = .literal };
    }
    meanings[end_of_block] = .{ .value = 0, .code_bits = 0, .extra_bits = 0, .kind = .end };
    var base = copy_length_least;
    const longest = length_codes - 1;
    for (0..length_codes) |index| {
        const extra_bits = if (index < 8 or index == longest) 0 else (index - 4) / 4;
        const value = if (index == longest) copy_length_max else base;
        meanings[end_of_block + 1 + index] = .{
            .value = value,
            .code_bits = 0,
            .extra_bits = extra_bits,
            .kind = .length,
        };
        base += 1 << extra_bits;
    }
    const before_longest = meanings[end_of_block + 1 + longest - 1];
    assert(before_longest.value + (1 << before_longest.extra_bits) - 1 == copy_length_max);
    break :meanings meanings;
};

/// The distance alphabet's meanings (3.2.5): none extra for the first four, one more
/// each two codes, each base the last's plus what its extra bits reach.
const distance_meanings: [distance_symbols]Entry = meanings: {
    var meanings: [distance_symbols]Entry = @splat(invalid_entry);
    var base = 1;
    for (0..distance_codes) |index| {
        const extra_bits = if (index < 4) 0 else (index - 2) / 2;
        meanings[index] = .{
            .value = base,
            .code_bits = 0,
            .extra_bits = extra_bits,
            .kind = .distance,
        };
        base += 1 << extra_bits;
    }
    assert(base - 1 == history_len);
    break :meanings meanings;
};

/// The code lengths' code's meanings: each its symbol, read as a literal is.
const code_length_meanings: [code_length_symbols]Entry = meanings: {
    var meanings: [code_length_symbols]Entry = undefined;
    for (&meanings, 0..) |*meaning, symbol| {
        meaning.* = .{ .value = symbol, .code_bits = 0, .extra_bits = 0, .kind = .literal };
    }
    break :meanings meanings;
};

/// The fixed codes' tables (3.2.6): literals 0 to 143 in 8 bits, 144 to 255 in 9, 256
/// to 279 in 7, the rest in 8; every distance in 5.
const fixed_tables: Tables = tables: {
    @setEvalBranchQuota(1 << 20);
    var lengths: [length_symbols]u4 = undefined;
    for (&lengths, 0..) |*length, symbol| {
        length.* = if (symbol < 144) 8 else if (symbol < 256) 9 else if (symbol < 280) 7 else 8;
    }
    const distances: [distance_symbols]u4 = @splat(5);
    assert(shape_of(&lengths) == .complete);
    assert(shape_of(&distances) == .complete);
    var tables: Tables = undefined;
    build(&tables.lengths, length_primary_bits, &lengths, &length_meanings);
    build(&tables.distances, distance_primary_bits, &distances, &distance_meanings);
    break :tables tables;
};

/// What a code's lengths make (3.2.2): a complete code, a single code of one bit, no code,
/// or lengths past what codes of them can number, or short of it.
const Shape = enum { complete, lone, empty, broken };

fn shape_of(lengths: []const u4) Shape {
    assert(lengths.len <= length_symbols);
    var counts: [code_bits_most + 1]u32 = @splat(0);
    for (lengths) |length| counts[length] += 1;
    const codes = lengths.len - counts[0];
    if (codes == 0) return .empty;
    var codes_left: u32 = 1;
    for (counts[1..]) |count| {
        codes_left *= 2;
        if (count > codes_left) return .broken;
        codes_left -= count;
    }
    if (codes_left == 0) return .complete;
    if (codes == 1 and counts[1] == 1) return .lone;
    return .broken;
}

/// `table` filled for the code `lengths` give (3.2.2), its entries `meanings` with each
/// code's bits, codes longer than `primary_bits` in second tables their first bits link to.
fn build(table: []Entry, primary_bits: u4, lengths: []const u4, meanings: []const Entry) void {
    assert(lengths.len <= meanings.len);
    assert(shape_of(lengths) != .broken);
    const primary_size = @as(u32, 1) << primary_bits;
    @memset(table[0..primary_size], invalid_entry);
    var firsts = first_codes(lengths);
    var second_table_bits: [1 << length_primary_bits]u8 = @splat(0);
    var codes = firsts;
    for (lengths) |length| {
        if (length <= primary_bits) continue;
        const code = reversed(codes[length], length);
        codes[length] += 1;
        const prefix = code & (primary_size - 1);
        second_table_bits[prefix] = @max(second_table_bits[prefix], length - primary_bits);
    }
    var next: u32 = primary_size;
    for (second_table_bits[0..primary_size], 0..) |bits, prefix| {
        if (bits == 0) continue;
        table[prefix] = .{
            .value = @intCast(next),
            .code_bits = primary_bits,
            .extra_bits = @intCast(bits),
            .kind = .link,
        };
        next += @as(u32, 1) << @intCast(bits);
    }
    assert(next <= table.len);
    for (lengths, meanings[0..lengths.len]) |length, meaning| {
        if (length == 0) continue;
        const code = reversed(firsts[length], length);
        firsts[length] += 1;
        var entry = meaning;
        entry.code_bits = length;
        if (length <= primary_bits) {
            fill(table[0..primary_size], code, length, entry);
        } else {
            const link = table[code & (primary_size - 1)];
            assert(link.kind == .link);
            const second = table[link.value..][0 .. @as(u32, 1) << link.extra_bits];
            fill(second, code >> primary_bits, length - primary_bits, entry);
        }
    }
}

/// Each length's first code (3.2.2, step 2): the codes of each length follow those of
/// the length before, one bit longer.
fn first_codes(lengths: []const u4) [code_bits_most + 1]u32 {
    var counts: [code_bits_most + 1]u32 = @splat(0);
    for (lengths) |length| counts[length] += 1;
    counts[0] = 0;
    var firsts: [code_bits_most + 1]u32 = @splat(0);
    var code: u32 = 0;
    for (1..code_bits_most + 1) |bits| {
        code = (code + counts[bits - 1]) << 1;
        firsts[bits] = code;
    }
    assert(firsts[0] == 0);
    assert(code <= 1 << (code_bits_most + 1));
    return firsts;
}

/// `code`'s `length` bits in the order they're read: deflate packs a code's most
/// significant bit first into a stream read from each byte's least (3.1.1).
fn reversed(code: u32, length: u4) u32 {
    assert(length > 0);
    assert(code < @as(u32, 1) << length);
    return @bitReverse(@as(u16, @intCast(code))) >> @intCast(16 - @as(u5, length));
}

/// `entry` in every entry of `table` whose low `bits` bits are `code`.
fn fill(table: []Entry, code: u32, bits: u32, entry: Entry) void {
    assert(code < table.len);
    assert(bits <= code_bits_most);
    const step = @as(u32, 1) << @intCast(bits);
    var index = code;
    while (index < table.len) : (index += step) table[index] = entry;
}

/// The literal/length table's entry for the code at the start of `peek`, the bits read
/// next: its second table's when it links to one.
inline fn length_entry(tables: *const Tables, peek: u32) Entry {
    const entry = tables.lengths[@as(u10, @truncate(peek))];
    if (entry.kind != .link) return entry;
    const index = (peek >> length_primary_bits) & low_bits(entry.extra_bits);
    return tables.lengths[entry.value + index];
}

/// The distance table's entry for the code at the start of `peek`, as `length_entry`.
inline fn distance_entry(tables: *const Tables, peek: u32) Entry {
    const entry = tables.distances[@as(u8, @truncate(peek))];
    if (entry.kind != .link) return entry;
    const index = (peek >> distance_primary_bits) & low_bits(entry.extra_bits);
    return tables.distances[entry.value + index];
}

/// What `entry` comes to with the extra bits after its code at the start of `peek`: its
/// base and those bits as a number, least significant first (3.2.5).
inline fn with_extra(entry: Entry, peek: u32) u32 {
    const after_code = peek >> @as(u5, @truncate(entry.code_bits));
    return entry.value + (after_code & low_bits(entry.extra_bits));
}

/// A number's low `count` bits set.
inline fn low_bits(count: u5) u32 {
    return (@as(u32, 1) << count) - 1;
}

/// The input after the first piece, a piece at a time: a PNG's picture data, in its
/// chunks. `next` gives the next piece, empty past the last, never before.
pub const Pieces = struct {
    context: *anyopaque,
    next: *const fn (context: *anyopaque) []const u8,
};

/// Where an inflater is: at a block's header, in a stored block or one of codes, or done,
/// at the stream's end or at damage.
const State = enum { header, stored, codes, ended, damaged };

/// What an inflater stopped at: the buffer full with more to make, the stream's end, or
/// damage.
pub const Status = enum { going, ended, damaged };

pub const Inflater = struct {
    input: []const u8,
    /// The next byte of `input` to read.
    at: u32,
    pieces: ?Pieces,
    /// The bits read ahead, the next first, `count` of them; those above are zeros or the
    /// input's next bits.
    bits: Word,
    count: u32,
    state: State,
    /// Whether the block being read is the stream's last (3.2.3, BFINAL).
    last: bool,
    /// Whether the block's codes are the fixed ones, else `dynamic`'s.
    fixed: bool,
    /// What of a stored block is left to copy.
    stored_left: u32,
    /// What of a copy is left to make, the buffer full before it all was, and from how far.
    copy_left: u32,
    copy_distance: u32,
    dynamic: Tables,

    /// Raw deflate in `input`, then in each of `pieces`, if any.
    pub fn init(input: []const u8, pieces: ?Pieces) Inflater {
        assert(input.len <= std.math.maxInt(u32));
        return .{
            .input = input,
            .at = 0,
            .pieces = pieces,
            .bits = 0,
            .count = 0,
            .state = .header,
            .last = false,
            .fixed = false,
            .stored_left = 0,
            .copy_left = 0,
            .copy_distance = 0,
            .dynamic = undefined,
        };
    }

    pub fn status(inflater: *const Inflater) Status {
        return switch (inflater.state) {
            .header, .stored, .codes => .going,
            .ended => .ended,
            .damaged => .damaged,
        };
    }

    /// Inflates into `buffer` from `end`, after the last `history_len` bytes it made or all
    /// of them, until it's full (`going`), or the stream's end or damage. The new end.
    pub fn inflate(inflater: *Inflater, buffer: []u8, end: u32) u32 {
        assert(buffer.len <= std.math.maxInt(u32));
        assert(end <= buffer.len);
        var at = end;
        while (inflater.status() == .going) {
            switch (inflater.state) {
                .header => inflater.header(),
                .stored => {
                    at = inflater.stored(buffer, at);
                    if (inflater.state == .stored) break;
                },
                .codes => {
                    const tables = if (inflater.fixed) &fixed_tables else &inflater.dynamic;
                    at = inflater.codes(tables, buffer, at);
                    if (inflater.state == .codes) break;
                },
                .ended, .damaged => unreachable,
            }
        }
        assert(at >= end);
        if (inflater.status() == .going) assert(at == buffer.len);
        return at;
    }

    /// A block's header (3.2.3), and a stored one's lengths or a dynamic one's codes.
    fn header(inflater: *Inflater) void {
        assert(inflater.state == .header);
        assert(inflater.copy_left == 0);
        const head = inflater.take(3) orelse return inflater.damage();
        inflater.last = head & 1 == 1;
        switch (@as(BlockType, @fromBackingInt(@intCast(@as(u2, @intCast(head >> 1)))))) {
            .stored => inflater.stored_header(),
            .fixed => {
                inflater.fixed = true;
                inflater.state = .codes;
            },
            .dynamic => {
                inflater.fixed = false;
                if (inflater.dynamic_header()) inflater.state = .codes else inflater.damage();
            },
            .reserved => inflater.damage(),
        }
    }

    fn damage(inflater: *Inflater) void {
        assert(inflater.status() == .going);
        inflater.state = .damaged;
    }

    /// A stored block's lengths (3.2.4), from the byte's edge after its header: its
    /// length, and that length's complement.
    fn stored_header(inflater: *Inflater) void {
        const partial: u3 = @intCast(inflater.count % 8);
        inflater.bits >>= partial;
        inflater.count -= partial;
        const length = inflater.take(16) orelse return inflater.damage();
        const complement = inflater.take(16) orelse return inflater.damage();
        if (length != ~complement & std.math.maxInt(u16)) return inflater.damage();
        inflater.stored_left = length;
        inflater.state = .stored;
        assert(inflater.count % 8 == 0);
    }

    /// A stored block's bytes into `buffer` from `end`, as many as it holds or the buffer
    /// takes: those the bits read ahead hold, then the input's. The new end.
    fn stored(inflater: *Inflater, buffer: []u8, end: u32) u32 {
        assert(inflater.state == .stored);
        assert(inflater.count % 8 == 0);
        var at = end;
        for (0..word_bytes) |_| {
            if (inflater.stored_left == 0 or inflater.count == 0 or at == buffer.len) break;
            buffer[at] = @truncate(inflater.bits);
            inflater.consume(8);
            inflater.stored_left -= 1;
            at += 1;
        }
        while (inflater.stored_left > 0 and at < buffer.len) {
            assert(inflater.count == 0);
            inflater.drop_read_ahead();
            if (inflater.at == inflater.input.len and !inflater.next_piece()) {
                inflater.damage();
                return at;
            }
            const left = inflater.input.len - inflater.at;
            const count: u32 = @intCast(@min(inflater.stored_left, buffer.len - at, left));
            @memcpy(buffer[at..][0..count], inflater.input[inflater.at..][0..count]);
            at += count;
            inflater.at += count;
            inflater.stored_left -= count;
        }
        if (inflater.stored_left == 0) inflater.state = if (inflater.last) .ended else .header;
        assert(at <= buffer.len);
        return at;
    }

    /// Clears the input's next bits a word's refill left above those counted, as the bytes
    /// they're of are copied and passed.
    fn drop_read_ahead(inflater: *Inflater) void {
        assert(inflater.count == 0);
        inflater.bits = 0;
    }

    /// A dynamic block's codes (3.2.7), read and made tables: false when they can't be, or
    /// code no end of the block.
    fn dynamic_header(inflater: *Inflater) bool {
        assert(inflater.state == .header);
        const counts = inflater.take(hlit_bits + hdist_bits + hclen_bits) orelse return false;
        const literal_count = (counts & low_bits(hlit_bits)) + hlit_least;
        const distance_count = ((counts >> hlit_bits) & low_bits(hdist_bits)) + hdist_least;
        const code_length_count = (counts >> (hlit_bits + hdist_bits)) + hclen_least;
        if (literal_count > hlit_most or distance_count > distance_codes) return false;
        var lengths: [code_lengths_most]u4 = @splat(0);
        const total = literal_count + distance_count;
        if (!inflater.code_lengths(lengths[0..total], code_length_count)) return false;
        const literals = lengths[0..literal_count];
        const distances = lengths[literal_count..total];
        if (literals[end_of_block] == 0) return false;
        const literal_shape = shape_of(literals);
        if (literal_shape != .complete and literal_shape != .lone) return false;
        if (shape_of(distances) == .broken) return false;
        build(&inflater.dynamic.lengths, length_primary_bits, literals, &length_meanings);
        build(&inflater.dynamic.distances, distance_primary_bits, distances, &distance_meanings);
        return true;
    }

    /// A dynamic block's code lengths into `lengths`, all of them, read through a code of
    /// their own of `code_length_count` lengths: false when they can't be.
    fn code_lengths(inflater: *Inflater, lengths: []u4, code_length_count: u32) bool {
        assert(lengths.len <= code_lengths_most);
        assert(code_length_count <= code_length_symbols);
        var code_length_lengths: [code_length_symbols]u4 = @splat(0);
        for (code_length_order[0..code_length_count]) |symbol| {
            const length = inflater.take(code_length_bits) orelse return false;
            code_length_lengths[symbol] = @intCast(length);
        }
        if (shape_of(&code_length_lengths) != .complete) return false;
        var table: [1 << code_length_primary_bits]Entry = undefined;
        build(&table, code_length_primary_bits, &code_length_lengths, &code_length_meanings);
        var index: u32 = 0;
        while (index < lengths.len) {
            inflater.refill();
            const entry = table[@as(u7, @truncate(inflater.bits))];
            if (entry.code_bits > inflater.count) return false;
            inflater.consume(entry.code_bits);
            const repeat = switch (entry.value) {
                repeat_last => 3 + (inflater.take(2) orelse return false),
                repeat_zero => 3 + (inflater.take(3) orelse return false),
                repeat_zero_long => 11 + (inflater.take(7) orelse return false),
                else => 1,
            };
            if (index + repeat > lengths.len) return false;
            const length: u4 = switch (entry.value) {
                repeat_last => if (index == 0) return false else lengths[index - 1],
                repeat_zero, repeat_zero_long => 0,
                else => @intCast(entry.value),
            };
            @memset(lengths[index..][0..repeat], length);
            index += repeat;
        }
        assert(index == lengths.len);
        return true;
    }

    /// A block's codes into `buffer` from `end`, what's left of a copy first, until the
    /// block's end, the buffer's, or damage. The new end.
    fn codes(inflater: *Inflater, tables: *const Tables, buffer: []u8, end: u32) u32 {
        assert(inflater.state == .codes);
        var at = inflater.copy_pending(buffer, end);
        while (inflater.state == .codes and inflater.copy_left == 0) {
            at = codes_fast(inflater, tables, buffer, at);
            if (inflater.state != .codes) break;
            if (!inflater.code_careful(tables, buffer, &at)) break;
        }
        assert(at <= buffer.len);
        return at;
    }

    /// One code read with every check, near the input's end or the buffer's. False when the
    /// buffer has no room for its literal, or it's damage; a copy may be left part made.
    fn code_careful(inflater: *Inflater, tables: *const Tables, buffer: []u8, at: *u32) bool {
        assert(inflater.copy_left == 0);
        inflater.refill();
        const entry = length_entry(tables, @truncate(inflater.bits));
        if (entry.kind == .invalid or entry.code_bits + entry.extra_bits > inflater.count) {
            inflater.damage();
            return false;
        }
        switch (entry.kind) {
            .literal => {
                if (at.* == buffer.len) return false;
                buffer[at.*] = @intCast(entry.value);
                at.* += 1;
                inflater.consume(entry.code_bits);
            },
            .end => {
                inflater.consume(entry.code_bits);
                inflater.state = if (inflater.last) .ended else .header;
            },
            .length => {
                const length = with_extra(entry, @truncate(inflater.bits));
                inflater.consume(entry.code_bits + entry.extra_bits);
                inflater.refill();
                const far = distance_entry(tables, @truncate(inflater.bits));
                if (far.kind != .distance or far.code_bits > inflater.count) {
                    inflater.damage();
                    return false;
                }
                inflater.consume(far.code_bits);
                inflater.refill();
                const extra_bits = @as(u32, @truncate(inflater.bits)) & low_bits(far.extra_bits);
                const distance = far.value + extra_bits;
                if (far.extra_bits > inflater.count or distance > at.*) {
                    inflater.damage();
                    return false;
                }
                inflater.consume(far.extra_bits);
                inflater.copy_left = length;
                inflater.copy_distance = distance;
                at.* = inflater.copy_pending(buffer, at.*);
            },
            .link, .distance, .invalid => unreachable,
        }
        return true;
    }

    /// What's left of a copy into `buffer` from `end`, as much as it takes, a byte at a time,
    /// as it may reach into what it makes. The new end.
    fn copy_pending(inflater: *Inflater, buffer: []u8, end: u32) u32 {
        assert(inflater.copy_distance <= end or inflater.copy_left == 0);
        const count: u32 = @min(inflater.copy_left, buffer.len - end);
        const distance = inflater.copy_distance;
        for (end..end + count) |index| buffer[index] = buffer[index - distance];
        inflater.copy_left -= count;
        assert(end + count <= buffer.len);
        return end + count;
    }

    /// The bits read ahead refilled a byte at a time, to `refilled_least` or the input's
    /// end, from the next piece when one runs out.
    fn refill(inflater: *Inflater) void {
        assert(inflater.count <= bit_buffer_most);
        for (0..word_bytes) |_| {
            if (inflater.count >= refilled_least) break;
            if (inflater.at == inflater.input.len and !inflater.next_piece()) break;
            const byte: Word = inflater.input[inflater.at];
            inflater.bits |= byte << @intCast(inflater.count);
            inflater.at += 1;
            inflater.count += 8;
        }
        assert(inflater.count <= bit_buffer_most);
    }

    /// The next piece of input, the last read all: false past the last.
    fn next_piece(inflater: *Inflater) bool {
        assert(inflater.at == inflater.input.len);
        const pieces = inflater.pieces orelse return false;
        const piece = pieces.next(pieces.context);
        assert(piece.len <= std.math.maxInt(u32));
        inflater.input = piece;
        inflater.at = 0;
        return piece.len > 0;
    }

    /// The next `count` bits as a number, taken: null past the input's end.
    fn take(inflater: *Inflater, count: u5) ?u32 {
        assert(count <= 16);
        if (inflater.count < count) inflater.refill();
        if (inflater.count < count) return null;
        const value = @as(u32, @truncate(inflater.bits)) & ((@as(u32, 1) << count) - 1);
        inflater.consume(count);
        return value;
    }

    fn consume(inflater: *Inflater, count: u32) void {
        assert(count <= inflater.count);
        inflater.bits >>= @intCast(count);
        inflater.count -= count;
    }
};

/// A block's codes into `buffer` from `end`, with no check of either per code while the input
/// holds `fast_input_room` and the buffer `fast_room`. The new end.
fn codes_fast(inflater: *Inflater, tables: *const Tables, buffer: []u8, end: u32) u32 {
    assert(inflater.state == .codes);
    assert(inflater.copy_left == 0);
    assert(end <= buffer.len);
    if (buffer.len < fast_room or inflater.input.len < fast_input_room) return end;
    const out_last = buffer.len - fast_room;
    const in_last = inflater.input.len - fast_input_room;
    if (end > out_last or inflater.at > in_last) return end;
    const out = buffer.ptr;
    var ahead: Ahead = .{
        .in = inflater.input.ptr,
        .at = inflater.at,
        .bits = inflater.bits,
        .count = inflater.count,
    };
    var at = end;
    ahead.refill();
    var entry = length_entry(tables, @truncate(ahead.bits));
    while (at <= out_last and ahead.at <= in_last) {
        if (entry.kind == .literal) {
            out[at] = @truncate(entry.value);
            at +%= 1;
            ahead.consume(entry.code_bits);
            if (ahead.count < code_bits_most) ahead.refill();
            entry = length_entry(tables, @truncate(ahead.bits));
            ahead.refill();
        } else if (entry.kind == .length) {
            const length = with_extra(entry, @truncate(ahead.bits));
            ahead.consume(entry.code_bits + entry.extra_bits);
            if (ahead.count < code_bits_most) ahead.refill();
            const far = distance_entry(tables, @truncate(ahead.bits));
            if (far.kind != .distance) {
                inflater.state = .damaged;
                break;
            }
            ahead.consume(far.code_bits);
            if (ahead.count < far.extra_bits) ahead.refill();
            const extra_bits = @as(u32, @truncate(ahead.bits)) & low_bits(far.extra_bits);
            const distance = far.value + extra_bits;
            if (distance > at) {
                inflater.state = .damaged;
                break;
            }
            ahead.consume(far.extra_bits);
            copy_fast(out + at, distance, length);
            at +%= length;
            ahead.refill();
            entry = length_entry(tables, @truncate(ahead.bits));
        } else if (entry.kind == .end) {
            ahead.consume(entry.code_bits);
            inflater.state = if (inflater.last) .ended else .header;
            break;
        } else {
            inflater.state = .damaged;
            break;
        }
    }
    inflater.at = ahead.at;
    inflater.bits = ahead.bits;
    inflater.count = ahead.count;
    assert(ahead.count <= bit_buffer_most);
    assert(ahead.at <= inflater.input.len);
    assert(at <= buffer.len);
    return at;
}

/// The bits `codes_fast` reads ahead, in locals: refilled from a word read whole, the bytes
/// past those counted read again, the same bits or'd in place.
const Ahead = struct {
    in: [*]const u8,
    at: u32,
    bits: Word,
    count: u32,

    const Shift = std.math.Log2Int(Word);

    inline fn refill(ahead: *Ahead) void {
        const word = std.mem.readInt(Word, ahead.in[ahead.at..][0..word_bytes], .little);
        ahead.bits |= word << @as(Shift, @truncate(ahead.count));
        ahead.at +%= (bit_buffer_most -% ahead.count) / 8;
        ahead.count |= refilled_least;
    }

    inline fn consume(ahead: *Ahead, count: u32) void {
        ahead.bits >>= @as(Shift, @truncate(count));
        ahead.count -%= count;
    }
};

/// `length` bytes copied to `target` from `distance` before it, which may reach into what
/// it makes, in chunks that may write up to a chunk past its end.
inline fn copy_fast(target: [*]u8, distance: u32, length: u32) void {
    const Chunk = @Vector(copy_chunk, u8);
    const source = target - distance;
    if (distance < copy_chunk) {
        const repeats = repeats_of(source[0..copy_chunk].*, distance);
        const step = chunk_repeats[distance];
        var index: u32 = 0;
        while (index < length) : (index +%= step) target[index..][0..copy_chunk].* = repeats;
    } else {
        var index: u32 = 0;
        while (index < length) : (index +%= copy_chunk) {
            const chunk: Chunk = source[index..][0..copy_chunk].*;
            target[index..][0..copy_chunk].* = chunk;
        }
    }
}

/// A chunk of `first`'s first `distance` bytes, repeated: what a copy from that near
/// makes, its bytes taken in turn.
inline fn repeats_of(first: @Vector(copy_chunk, u8), distance: u32) @Vector(copy_chunk, u8) {
    switch (distance) {
        inline 1...copy_chunk - 1 => |near| {
            const order = comptime order: {
                var order: [copy_chunk]i32 = undefined;
                for (&order, 0..) |*at, index| at.* = index % near;
                break :order order;
            };
            return @shuffle(u8, first, undefined, order);
        },
        else => unreachable,
    }
}

/// The most bytes of a distance's repeats a chunk holds whole, for each distance nearer than
/// a chunk.
const chunk_repeats: [copy_chunk]u8 = repeats: {
    var repeats: [copy_chunk]u8 = @splat(0);
    for (1..copy_chunk) |distance| repeats[distance] = copy_chunk / distance * distance;
    break :repeats repeats;
};

/// Inflating streamed through a window: what's made given out as it's read, the window
/// slid back to its last `history_len` bytes when it's full and all given.
pub const Stream = struct {
    inflater: Inflater,
    window: *Window,
    /// What's made in the window, and of it what's given.
    end: u32,
    given: u32,

    /// Raw deflate in `input`, then in each of `pieces`, inflated through `window`.
    pub fn init(window: *Window, input: []const u8, pieces: ?Pieces) Stream {
        assert(input.len <= std.math.maxInt(u32));
        return .{ .inflater = .init(input, pieces), .window = window, .end = 0, .given = 0 };
    }

    /// The next bytes into `out`: all of it, or fewer at the stream's end or damage
    /// (`inflater.status()` says which).
    pub fn read(stream: *Stream, out: []u8) u32 {
        var count: u32 = 0;
        const turns_max = 2 * out.len + 2;
        for (0..turns_max) |_| {
            if (count == out.len) break;
            if (stream.given == stream.end) {
                if (stream.inflater.status() != .going) break;
                stream.make();
                continue;
            }
            const given: u32 = @intCast(@min(stream.end - stream.given, out.len - count));
            @memcpy(out[count..][0..given], stream.window[stream.given..][0..given]);
            stream.given += given;
            count += given;
        } else unreachable;
        assert(count <= out.len);
        assert(stream.given <= stream.end);
        return count;
    }

    /// More made into the window, all it held given: slid back first when full.
    fn make(stream: *Stream) void {
        assert(stream.given == stream.end);
        if (stream.end == window_len) {
            @memcpy(stream.window[0..history_len], stream.window[window_len - history_len ..]);
            stream.end = history_len;
            stream.given = history_len;
        }
        stream.end = stream.inflater.inflate(stream.window, stream.end);
        assert(stream.end >= stream.given);
    }
};

/// A zlib stream's deflate data: what follows its two header bytes when they name deflate
/// with a window of 32 KB or less, null when not (RFC 1950, 2.2).
pub fn zlib_body(stream: []const u8) ?[]const u8 {
    if (stream.len < zlib_header.len) return null;
    const method = stream[0] & 0x0f;
    const window_bits = stream[0] >> 4;
    if (method != zlib_method_deflate or window_bits > zlib_window_bits_most) return null;
    assert(stream.len >= 2);
    return stream[zlib_header.len..];
}

/// RFC 1950, 2.2: CM 8 is deflate, and CINFO, the window's size as a power of two less
/// eight, is 7 at most.
pub const zlib_method_deflate = 8;
const zlib_window_bits_most = 7;

/// Whether `compressed_size` bytes of raw deflate can inflate to `size` bytes: one past that
/// is a container's damage, turned down before memory is taken for it.
pub fn could_inflate_to(compressed_size: u64, size: u64) bool {
    assert(compressed_size <= std.math.maxInt(u32));
    return size <= compressed_size * expansion_max;
}

/// Inflates `compressed`, raw deflate, into `out`, which it must fill exactly: more or
/// fewer bytes, or damage, is corrupt.
pub fn exact(compressed: []const u8, out: []u8) Error!void {
    assert(compressed.len <= std.math.maxInt(u32));
    assert(out.len <= std.math.maxInt(u32));
    if (!could_inflate_to(compressed.len, out.len)) return error.Corrupt;
    var inflater: Inflater = .init(compressed, null);
    const end = inflater.inflate(out, 0);
    if (inflater.status() != .ended) return error.Corrupt;
    if (end != out.len) return error.Corrupt;
    assert(end <= out.len);
}

/// A stored block's length and that length's complement, little-endian, as they follow
/// its header from a byte's edge (3.2.4).
pub fn stored_lengths(size: u16) [4]u8 {
    var lengths: [4]u8 = undefined;
    std.mem.writeInt(u16, lengths[0..2], size, .little);
    std.mem.writeInt(u16, lengths[2..4], ~size, .little);
    assert(lengths[0] ^ lengths[2] == 0xff);
    return lengths;
}

/// `data` as deflate's stored blocks (3.2.4), written from a byte's edge to one, the last
/// the stream's last when `last`: `data.len` and 5 bytes a block. No data is an empty block.
pub fn write_stored(
    writer: *std.Io.Writer,
    data: []const u8,
    last: bool,
) std.Io.Writer.Error!void {
    assert(data.len <= std.math.maxInt(u32));
    var rest = data;
    for (0..data.len / stored_size_max + 1) |_| {
        const size: u16 = @intCast(@min(rest.len, stored_size_max));
        const final = size == rest.len;
        const header: u8 = if (last and final) stored_header_last else stored_header_more;
        try writer.writeByte(header);
        try writer.writeAll(&stored_lengths(size));
        try writer.writeAll(rest[0..size]);
        rest = rest[size..];
        if (final) break;
    }
    assert(rest.len == 0);
}

/// The header of a zlib stream (RFC 1950, 2.2): deflate with a 32 KB window and no
/// dictionary, its check bits making the two bytes, read as one number, a multiple of 31.
pub const zlib_header = [_]u8{ 0x78, 0x01 };

comptime {
    assert(std.mem.readInt(u16, &zlib_header, .big) % 31 == 0);
}

/// `deflated`, a deflate stream of `data`, written as a zlib stream (RFC 1950): zlib's
/// header before it and `data`'s Adler-32 after, `deflated.len` and 6 bytes long.
pub fn write_zlib(
    writer: *std.Io.Writer,
    data: []const u8,
    deflated: []const u8,
) std.Io.Writer.Error!void {
    assert(data.len <= std.math.maxInt(u32));
    assert(deflated.len > 0);
    try writer.writeAll(&zlib_header);
    try writer.writeAll(deflated);
    try writer.writeInt(u32, std.hash.Adler32.hash(data), .big);
}

/// An empty block of the fixed codes, the last: its header's three bits and the end's seven.
const test_final_fixed = [_]u8{ 0x03, 0x00 };

test "stored blocks hold their bytes as they are" {
    var buffer: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_stored(&writer, "abc", true);
    try std.testing.expectEqualSlices(u8, "\x01\x03\x00\xfc\xffabc", writer.buffered());
}

test "no data is one empty stored block" {
    var buffer: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_stored(&writer, "", false);
    try std.testing.expectEqualSlices(u8, "\x00\x00\x00\xff\xff", writer.buffered());
}

test "more than a stored block holds goes on in the next, only the last of them the last" {
    var buffer: [stored_size_max * 2 + 32]u8 = undefined;
    const zeros: [stored_size_max + 1]u8 = @splat(0);
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_stored(&writer, &zeros, true);
    const written = writer.buffered();
    try std.testing.expectEqual(zeros.len + 2 * 5, written.len);
    try std.testing.expectEqual(@as(u8, stored_header_more), written[0]);
    const second = written[5 + stored_size_max ..];
    try std.testing.expectEqualSlices(u8, "\x01\x01\x00\xfe\xff\x00", second);
    var out: [zeros.len]u8 = undefined;
    try exact(written, &out);
    try std.testing.expectEqualSlices(u8, &zeros, &out);
}

test "a zlib stream is its header, the deflate stream, and the data's Adler-32" {
    var deflated_buffer: [16]u8 = undefined;
    var deflated: std.Io.Writer = .fixed(&deflated_buffer);
    try write_stored(&deflated, "abc", true);
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_zlib(&writer, "abc", deflated.buffered());
    const sums_of_abc = "\x02\x4d\x01\x27";
    const expected = "\x78\x01" ++ "\x01\x03\x00\xfc\xffabc" ++ sums_of_abc;
    try std.testing.expectEqualSlices(u8, expected, writer.buffered());
    var out: [3]u8 = undefined;
    try exact(zlib_body(writer.buffered()).?, &out);
    try std.testing.expectEqualStrings("abc", &out);
}

test "deflate data inflates only to exactly its size, more or fewer bytes corrupt" {
    var buffer: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_stored(&writer, "abcdef", true);
    const stored = writer.buffered();
    var out: [8]u8 = undefined;
    try exact(stored, out[0..6]);
    try std.testing.expectEqualStrings("abcdef", out[0..6]);
    try std.testing.expectError(error.Corrupt, exact(stored, out[0..3]));
    try std.testing.expectError(error.Corrupt, exact(stored, out[0..7]));
    try std.testing.expectError(error.Corrupt, exact("not deflate", out[0..6]));
}

test "zeros, deflate's best case, inflate to no more than it can make" {
    const alloc = std.testing.allocator;
    const zeros: [64 * 1024]u8 = @splat(0);
    const compressed = try test_deflated(alloc, &zeros, false);
    defer alloc.free(compressed);
    try std.testing.expect(could_inflate_to(compressed.len, zeros.len));
    try std.testing.expect(compressed.len * 100 < zeros.len);
}

test "a size past what deflate can make of the data is corrupt, refused before it's read" {
    try std.testing.expect(could_inflate_to(1, expansion_max));
    try std.testing.expect(!could_inflate_to(1, expansion_max + 1));
    try std.testing.expect(could_inflate_to(0, 0));
    try std.testing.expect(!could_inflate_to(0, 1));
    var out: [expansion_max * 2 + 1]u8 = undefined;
    try std.testing.expectError(error.Corrupt, exact("ab", &out));
}

test "a stream ending in an empty stored block, as Go ends one, inflates whole" {
    var out: [6]u8 = undefined;
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_stored(&writer, "abcdef", false);
    try write_stored(&writer, "", true);
    const go = writer.buffered();
    try exact(go, &out);
    try std.testing.expectEqualStrings("abcdef", &out);
    try std.testing.expectError(error.Corrupt, exact(go, out[0..5]));
}

test "a stream flushed then finished with nothing more, as zlib does, inflates whole" {
    var out: [6]u8 = undefined;
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_stored(&writer, "abcdef", false);
    try write_stored(&writer, "", false);
    try writer.writeAll(&test_final_fixed);
    try exact(writer.buffered(), &out);
    try std.testing.expectEqualStrings("abcdef", &out);
}

test "an empty file deflated is a single empty block, stored or of codes" {
    var out: [1]u8 = undefined;
    var buffer: [5]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_stored(&writer, "", true);
    try exact(writer.buffered(), out[0..0]);
    try exact(&test_final_fixed, out[0..0]);
    try std.testing.expectError(error.Corrupt, exact(&test_final_fixed, &out));
}

/// `text` deflated by the standard library's compressor, `flushed` to a byte's edge and left
/// open for more, or finished. Freed by the caller.
fn test_deflated(alloc: std.mem.Allocator, text: []const u8, flushed: bool) ![]u8 {
    assert(text.len > 0);
    var compressed: std.Io.Writer.Allocating = try .initCapacity(alloc, text.len);
    errdefer compressed.deinit();
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(window);
    const Compress = std.compress.flate.Compress;
    var compress: Compress = try .init(&compressed.writer, window, .raw, .default);
    try compress.writer.writeAll(text);
    if (flushed) try compress.writer.flush() else try compress.finish();
    assert(compressed.written().len > 0);
    return compressed.toOwnedSlice();
}

/// Text that repeats with a change every few thousand bytes, so most of it deflates to
/// copies back over what came out before.
fn test_text(text: []u8) void {
    const phrase = "the quick brown fox ";
    for (text, 0..) |*byte, index| {
        byte.* = phrase[index % phrase.len] ^ @as(u8, @intCast(index / 4000));
    }
}

test "compressed data that looks back over its own output inflates whole" {
    const alloc = std.testing.allocator;
    var text: [20_000]u8 = undefined;
    test_text(&text);
    const compressed = try test_deflated(alloc, &text, false);
    defer alloc.free(compressed);
    try std.testing.expect(compressed.len * 10 < text.len);
    const out = try alloc.alloc(u8, text.len);
    defer alloc.free(out);
    try exact(compressed, out);
    try std.testing.expectEqualSlices(u8, &text, out);
    try std.testing.expectError(error.Corrupt, exact(compressed, out[0 .. text.len - 1]));
}

/// A text longer than the window, so its end's copies reach past what one window holds.
fn test_long_text(alloc: std.mem.Allocator) ![]u8 {
    const text = try alloc.alloc(u8, 3 * history_len);
    test_text(text);
    return text;
}

test "a stream flushed full inflates whole, what follows the flush starting afresh" {
    const alloc = std.testing.allocator;
    const text = try test_long_text(alloc);
    defer alloc.free(text);
    const half = text.len / 2;
    const first = try test_deflated(alloc, text[0..half], true);
    defer alloc.free(first);
    const rest = try test_deflated(alloc, text[half..], false);
    defer alloc.free(rest);
    var marker: std.Io.Writer.Allocating = .init(alloc);
    defer marker.deinit();
    try write_stored(&marker.writer, "", false);
    const full = try std.mem.concat(alloc, u8, &.{ first, marker.written(), rest });
    defer alloc.free(full);
    const out = try alloc.alloc(u8, text.len);
    defer alloc.free(out);
    try exact(full, out);
    try std.testing.expectEqualSlices(u8, text, out);
}

test "a stream flushed whole then finished with nothing more inflates whole" {
    const alloc = std.testing.allocator;
    const text = try test_long_text(alloc);
    defer alloc.free(text);
    const whole = try test_deflated(alloc, text, true);
    defer alloc.free(whole);
    var stored_end: std.Io.Writer.Allocating = .init(alloc);
    defer stored_end.deinit();
    try write_stored(&stored_end.writer, "", false);
    try write_stored(&stored_end.writer, "", true);
    const fixed_end = "\x00\x00\x00\xff\xff" ++ test_final_fixed;
    const out = try alloc.alloc(u8, text.len);
    defer alloc.free(out);
    for ([_][]const u8{ fixed_end, stored_end.written() }) |end| {
        const flushed = try std.mem.concat(alloc, u8, &.{ whole, end });
        defer alloc.free(flushed);
        @memset(out, 0);
        try exact(flushed, out);
        try std.testing.expectEqualSlices(u8, text, out);
    }
}

/// Bytes of every kind a stream codes: runs, copies from near and far, and bytes so unevenly
/// drawn (`test_uneven`) that the rarest take codes past the tables' first look-up.
fn test_mixed(random: std.Random, text: []u8) void {
    var index: u32 = 0;
    for (0..text.len) |_| {
        if (index == text.len) break;
        const left: u32 = @intCast(text.len - index);
        const span = @min(left, 1 + random.uintLessThan(u32, 600));
        const piece = text[index..][0..span];
        switch (random.uintLessThan(u32, 3)) {
            0 => {
                const period = 1 + random.uintLessThan(u32, 9);
                for (piece, 0..) |*byte, at| byte.* = @truncate(at % period *% 37 +% period);
            },
            1 => if (index >= span) {
                const from = random.uintLessThan(u32, index - span + 1);
                @memcpy(piece, text[from..][0..span]);
            } else random.bytes(piece),
            else => for (piece) |*byte| {
                byte.* = test_uneven(random);
            },
        }
        index += span;
    }
}

/// A byte from 0 to 15, the odds halving with each: the last of 1 in 32768.
fn test_uneven(random: std.Random) u8 {
    return @min(@ctz(random.int(u16)), 15);
}

/// What the standard library's inflater makes of raw deflate `data`, the bytes before any
/// damage kept: the reference `Inflater` is held to.
fn test_reference(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    var input: std.Io.Reader = .fixed(data);
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(window);
    var reference: std.compress.flate.Decompress = .init(&input, .raw, window);
    var made: std.ArrayList(u8) = .empty;
    errdefer made.deinit(alloc);
    for (0..data.len * expansion_max + 2) |_| {
        const more = reference.reader.peekGreedy(1) catch {
            try made.appendSlice(alloc, reference.reader.buffered());
            break;
        };
        try made.appendSlice(alloc, more);
        reference.reader.toss(more.len);
    } else unreachable;
    return made.toOwnedSlice(alloc);
}

/// `data` given to `Stream` in pieces of random sizes, some a byte.
const TestPieces = struct {
    data: []const u8,
    random: std.Random,

    fn next(context: *anyopaque) []const u8 {
        const pieces: *TestPieces = @ptrCast(@alignCast(context));
        const size = @min(pieces.data.len, 1 + pieces.random.uintLessThan(u32, 40));
        const piece = pieces.data[0..size];
        pieces.data = pieces.data[size..];
        return piece;
    }

    fn streamed(alloc: std.mem.Allocator, random: std.Random, data: []const u8) ![]u8 {
        var pieces: TestPieces = .{ .data = data, .random = random };
        const first = TestPieces.next(&pieces);
        const window = try alloc.create(Window);
        defer alloc.destroy(window);
        var stream: Stream = .init(window, first, .{ .context = &pieces, .next = next });
        var made: std.ArrayList(u8) = .empty;
        errdefer made.deinit(alloc);
        var piece: [700]u8 = undefined;
        for (0..data.len * expansion_max + 2) |_| {
            const asked = 1 + random.uintLessThan(u32, piece.len);
            const count = stream.read(piece[0..asked]);
            try made.appendSlice(alloc, piece[0..count]);
            if (count < asked) break;
        } else unreachable;
        try std.testing.expect(stream.inflater.status() != .going);
        return made.toOwnedSlice(alloc);
    }
};

test "a stream inflates whole however its input and output are split" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x696e666c);
    const random = prng.random();
    const text = try alloc.alloc(u8, 3 * history_len);
    defer alloc.free(text);
    for (0..6) |_| {
        test_mixed(random, text);
        const compressed = try test_deflated(alloc, text, false);
        defer alloc.free(compressed);
        const made = try TestPieces.streamed(alloc, random, compressed);
        defer alloc.free(made);
        try std.testing.expectEqualSlices(u8, text, made);
    }
}

test "codes of 15 bits, longer than a table's first look-up, inflate whole" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x3135);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..code_bits_most) |byte| {
        const as_many_as_those_rarer_and_the_end = @as(u32, 1) << @intCast(byte);
        try text.appendNTimes(alloc, @intCast(byte), as_many_as_those_rarer_and_the_end);
    }
    prng.random().shuffle(u8, text.items);
    var compressed: std.Io.Writer.Allocating = try .initCapacity(alloc, text.items.len);
    defer compressed.deinit();
    const Huffman = std.compress.flate.Compress.Huffman;
    var coded: Huffman = try .init(&compressed.writer, &.{}, .raw);
    try coded.writer.writeAll(text.items);
    try coded.finish();
    const deflated = compressed.written();
    try std.testing.expectEqual(@as(u32, code_bits_most), test_first_block_longest(deflated));
    const out = try alloc.alloc(u8, text.items.len);
    defer alloc.free(out);
    try exact(deflated, out);
    try std.testing.expectEqualSlices(u8, text.items, out);
}

/// The bits of the longest code of a byte or a length in the first block of raw deflate
/// `data`, one with codes of its own.
fn test_first_block_longest(data: []const u8) u32 {
    var inflater: Inflater = .init(data, null);
    inflater.header();
    assert(inflater.state == .codes);
    assert(!inflater.fixed);
    var longest: u32 = 0;
    for (0..1 << code_bits_most) |peek| {
        longest = @max(longest, length_entry(&inflater.dynamic, @intCast(peek)).code_bits);
    }
    return longest;
}

test "a damaged stream gives what it made before the damage, as the standard library's does" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x64616d61);
    const random = prng.random();
    var text: [5000]u8 = undefined;
    for (0..300) |round| {
        const compressor_least = 16;
        const size = compressor_least + random.uintLessThan(u32, text.len - compressor_least);
        test_mixed(random, text[0..size]);
        const compressed = try test_deflated(alloc, text[0..size], round % 3 == 0);
        defer alloc.free(compressed);
        const damaged = if (round % 2 == 0)
            compressed[0..random.uintLessThan(u32, @intCast(compressed.len))]
        else changed: {
            for (0..1 + random.uintLessThan(u32, 3)) |_| {
                compressed[random.uintLessThan(u32, @intCast(compressed.len))] ^= random.int(u8);
            }
            break :changed compressed;
        };
        const expected = try test_reference(alloc, damaged);
        defer alloc.free(expected);
        const largest = try alloc.alloc(u8, damaged.len * expansion_max);
        defer alloc.free(largest);
        var inflater: Inflater = .init(damaged, null);
        const end = inflater.inflate(largest, 0);
        try std.testing.expect(inflater.status() != .going);
        try std.testing.expectEqualSlices(u8, expected, largest[0..end]);
        const streamed = try TestPieces.streamed(alloc, random, damaged);
        defer alloc.free(streamed);
        try std.testing.expectEqualSlices(u8, expected, streamed);
    }
}

test "a buffer filled stops inflating, in a copy too, and goes on when given more room" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x726f6f6d);
    const random = prng.random();
    var text: [20_000]u8 = undefined;
    test_mixed(random, &text);
    const compressed = try test_deflated(alloc, &text, false);
    defer alloc.free(compressed);
    var out: [text.len]u8 = undefined;
    var inflater: Inflater = .init(compressed, null);
    var end: u32 = 0;
    for (0..text.len + 1) |_| {
        const room = @min(text.len, end + 1 + random.uintLessThan(u32, 300));
        end = inflater.inflate(out[0..room], end);
        if (inflater.status() != .going) break;
        try std.testing.expectEqual(room, end);
    } else unreachable;
    try std.testing.expectEqual(Status.ended, inflater.status());
    try std.testing.expectEqualSlices(u8, &text, out[0..end]);
}

test "a zlib stream is read when it's deflate with a window of 256 bytes to 32 KB" {
    try std.testing.expectEqualStrings("data", zlib_body(zlib_header ++ "data").?);
    const window_most = "\x78\x9c";
    const window_least = "\x08\x1d";
    for ([_][]const u8{ window_most, window_least }) |header| {
        try std.testing.expect(zlib_body(header) != null);
    }
    const not_deflate = "\x79\x01";
    const window_larger = "\x88\x01";
    const too_short = "\x78";
    for ([_][]const u8{ not_deflate, window_larger, too_short }) |header| {
        try std.testing.expect(zlib_body(header) == null);
    }
}

test "a zlib header wrong in its check bits, or naming a dictionary, leaves its data readable" {
    const check_wrong = "\x78\x02";
    const with_dictionary = "\x78\x20";
    for ([_][]const u8{ check_wrong, with_dictionary }) |header| {
        try std.testing.expectEqual(0, zlib_body(header).?.len);
    }
}
