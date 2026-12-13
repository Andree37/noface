//! Deflate (RFC 1951) inflated: the one inflater every reader uses, for an EPUB's
//! deflated file, a picture a book keeps deflated, a PNG's picture data and a PDF's
//! Flate streams. It writes into a buffer its caller gives, whose bytes before where it
//! starts are what it made before, the last `history_len` of them at least, which its
//! copies look back over (3.2.5): a buffer as large as the data (`exact`), one grown as
//! it fills, or a window slid along it (`Stream`). A damaged stream gives what it made
//! before the damage, and stops.
//!
//! Its codes are read through tables of `length_primary_bits` (and of
//! `distance_primary_bits`) at once, each entry the code's whole meaning: a literal, a
//! length's base and extra bits, a distance's, or the end of the block. Codes longer
//! than that are found in a second table the first entry links to. While the input holds
//! a refill's bytes and the buffer room for the longest copy, codes are read without a
//! check of either per code (`codes_fast`), the rest one at a time with every check
//! (`code_careful`).
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub const Error = error{Corrupt};

/// What deflate's copies look back over at most (RFC 1951, 3.2.5: a distance is up to
/// 32768 bytes).
pub const history_len = 32 * 1024;
/// A window inflating is streamed through (`Stream`): the history, and as much again
/// made after it before it's slid back.
pub const window_len = 2 * history_len;
pub const Window = [window_len]u8;

/// The longest copy deflate codes, and the fewest bits it can be coded in (RFC 1951,
/// 3.2.5 and 3.2.7): length 258 by a length code of one bit with no extra bits, and a
/// distance code of one bit, as a lone distance code is still given one bit, never none.
const copy_length_max = 258;
const copy_bits_min = 1 + 1;
/// The most bytes a byte of raw deflate inflates to: every bit of it in copies of 258
/// coded in two bits. Block headers, the literal a copy first needs and the end of a
/// block only take bits from that, so no stream reaches it.
pub const expansion_max = copy_length_max * 8 / copy_bits_min;

/// The most bytes a stored block holds: its length is 16 bits (RFC 1951, 3.2.4).
pub const stored_size_max = std.math.maxInt(u16);
/// A stored block's header (3.2.3): its first bit says it's the last, its next two are
/// its type, stored's zeros, and the rest of its byte pads it to the byte's edge.
const stored_header_last = 1;
const stored_header_more = 0;

/// A block's type, the two bits after its first (3.2.3).
const BlockType = enum(u2) { stored = 0, fixed = 1, dynamic = 2, reserved = 3 };

/// The longest code (3.2.2: code lengths are 0 to 15) and the most bits one code with
/// its extra bits takes: a length's code and 5 extra bits, then a distance's code and
/// 13 (3.2.5).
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
/// A dynamic block's counts (3.2.7): HLIT, HDIST and HCLEN, then the code lengths' code
/// symbols that repeat: the last length 3 to 6 times, a zero 3 to 10 or 11 to 138.
const hlit_bits = 5;
const hdist_bits = 5;
const hclen_bits = 4;
const hlit_least = 257;
const hlit_most = 286;
const hdist_least = 1;
const hclen_least = 4;
const repeat_last = 16;
const repeat_zero = 17;
const repeat_zero_long = 18;
/// Lengths the code lengths code at most: every literal/length code and every distance.
const code_lengths_most = hlit_most + distance_codes;

/// The bits a code's table is first looked up with, and what a second table it links to
/// may hold at most: one for each code longer than that, in tables of up to
/// `code_bits_most` less those bits, the most such tables add up to (`linked_most`).
const length_primary_bits = 10;
const distance_primary_bits = 8;
const code_length_primary_bits = 7;
const length_entries = (1 << length_primary_bits) +
    linked_most(hlit_most, length_primary_bits);
const distance_entries = (1 << distance_primary_bits) +
    linked_most(distance_codes, distance_primary_bits);

/// The bits read ahead, held in a word of the processor's own size, so a 32-bit one
/// shifts them in one register: up to a word less a bit held, refilled to a word less a
/// byte at least. That holds a literal/length code with its extra bits, then after a
/// refill a distance's code, then after another its extra bits; a 64-bit word all of
/// them at once, its refills before the distance's never needed.
const Word = @Int(.unsigned, builtin.target.ptrBitWidth());
const word_bytes = @sizeOf(Word);
const bit_buffer_most = @bitSizeOf(Word) - 1;
const refilled_least = @bitSizeOf(Word) - 8;
/// The input codes read at full speed may read past where one starts: a word refilled
/// from where the bits read ahead end, at each of up to three refills a code takes, with
/// the bits of a copy's codes between them.
const fast_input_room = 3 * word_bytes + copy_bits_most / 8 + 1;
/// The room the buffer has past where codes are read at full speed: the longest copy and
/// the `copy_chunk` bytes a copy may write past its end.
const copy_chunk = 16;
const fast_room = copy_length_max + copy_chunk;

comptime {
    assert(expansion_max == 1032);
    // A refill holds a literal/length code with its extra bits, or a distance's code
    assert(refilled_least >= code_bits_most + length_extra_most);
    assert(refilled_least >= distance_extra_most);
    assert(refilled_least + 8 - 1 == bit_buffer_most);
    assert(code_length_bits * 3 > 7); // A code length's code is 7 bits at most
    assert(length_entries == 2536);
    assert(distance_entries == 672);
}

/// The most entries second tables take, for a complete code of `symbols` with tables
/// first looked up with `primary_bits`. Under each first entry that links, the codes
/// form a whole binary tree as deep as its table's index bits, `d`, and so take `d + 1`
/// symbols at least for its `2^d` entries: the most entries come of tables as deep as
/// they may be, and one of the symbols left. A code that isn't complete is refused
/// unless it's a single code of one bit (`shape_of`), which links nothing.
fn linked_most(symbols: u32, primary_bits: u32) u32 {
    const depth_most = code_bits_most - primary_bits;
    var left = symbols;
    var entries: u32 = 0;
    for (0..symbols) |_| {
        if (left < 2) break;
        const depth: u32 = @min(depth_most, left - 1);
        entries += @as(u32, 1) << @intCast(depth);
        left -= depth + 1;
    }
    assert(left < 2);
    assert(entries > 0);
    return entries;
}

/// What a code's table entry means: a literal byte, a copy's length (and of a distance
/// table, its distance), the end of the block, a link to a second table, or a code that
/// isn't one.
const Kind = enum(u4) { literal, length, end, link, distance, invalid };

/// A table entry: the code's meaning, the bits its code takes (a link's: those of the
/// first look-up), and the extra bits after it (3.2.5); a literal's byte, a length's or
/// distance's base, or for a link, where its table starts and its index bits.
const Entry = packed struct(u32) {
    value: u16,
    code_bits: u8,
    extra_bits: u4,
    kind: Kind,
};

const invalid_entry: Entry = .{ .value = 0, .code_bits = 0, .extra_bits = 0, .kind = .invalid };

/// A block's two codes' tables.
const Tables = struct {
    lengths: [length_entries]Entry,
    distances: [distance_entries]Entry,
};

/// The literal/length alphabet's meanings (3.2.5): each length code's extra bits, none
/// for the first eight and for 258, one more each four codes; its base the last's
/// plus what the last's extra bits reach, but 258's.
const length_meanings: [length_symbols]Entry = meanings: {
    var meanings: [length_symbols]Entry = @splat(invalid_entry);
    for (0..literal_symbols) |byte| {
        meanings[byte] = .{ .value = byte, .code_bits = 0, .extra_bits = 0, .kind = .literal };
    }
    meanings[end_of_block] = .{ .value = 0, .code_bits = 0, .extra_bits = 0, .kind = .end };
    var base = copy_length_least;
    for (0..length_codes) |index| {
        const extra_bits = if (index < 8 or index == length_codes - 1) 0 else (index - 4) / 4;
        const value = if (index == length_codes - 1) copy_length_max else base;
        meanings[end_of_block + 1 + index] = .{
            .value = value,
            .code_bits = 0,
            .extra_bits = extra_bits,
            .kind = .length,
        };
        base += 1 << extra_bits;
    }
    // Code 284's extra bits reach 258 too, as 285 codes it alone
    assert(meanings[284].value + (1 << meanings[284].extra_bits) - 1 == copy_length_max);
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

/// What a code's lengths make (3.2.2): a complete code, a single code of one bit, no
/// code at all, or one that can't be, its lengths past what codes of them can number
/// or short of it otherwise. Which a block takes is the block's to say.
const Shape = enum { complete, lone, empty, broken };

fn shape_of(lengths: []const u4) Shape {
    assert(lengths.len <= length_symbols);
    var counts: [code_bits_most + 1]u32 = @splat(0);
    for (lengths) |length| counts[length] += 1;
    const codes = lengths.len - counts[0];
    if (codes == 0) return .empty;
    // Codes of each length taken from what one more bit leaves
    var left: u32 = 1;
    for (counts[1..]) |count| {
        left *= 2;
        if (count > left) return .broken;
        left -= count;
    }
    if (left == 0) return .complete;
    if (codes == 1 and counts[1] == 1) return .lone;
    return .broken;
}

/// `table` filled for the code `lengths` give (3.2.2), its entries `meanings` with each
/// code's bits: a code of `primary_bits` or fewer in every entry its bits end, read the
/// least significant first, a longer one in the second table its first `primary_bits`
/// link to. Every entry no code reaches is invalid. The code's shape is the caller's to
/// have checked: complete, lone or empty.
fn build(table: []Entry, primary_bits: u4, lengths: []const u4, meanings: []const Entry) void {
    assert(lengths.len <= meanings.len);
    assert(shape_of(lengths) != .broken);
    const primary_size = @as(u32, 1) << primary_bits;
    @memset(table[0..primary_size], invalid_entry);
    var firsts = first_codes(lengths);
    // The second tables' index bits: as many as the longest code under each first entry
    var linked_bits: [1 << length_primary_bits]u8 = @splat(0);
    var codes = firsts;
    for (lengths) |length| {
        if (length <= primary_bits) continue;
        const code = reversed(codes[length], length);
        codes[length] += 1;
        const prefix = code & (primary_size - 1);
        linked_bits[prefix] = @max(linked_bits[prefix], length - primary_bits);
    }
    var next: u32 = primary_size;
    for (linked_bits[0..primary_size], 0..) |bits, prefix| {
        if (bits == 0) continue;
        table[prefix] = .{
            .value = @intCast(next),
            .code_bits = primary_bits,
            .extra_bits = @intCast(bits),
            .kind = .link,
        };
        next += @as(u32, 1) << @intCast(bits);
    }
    assert(next <= table.len); // `linked_most`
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

/// What `entry` comes to with the extra bits after its code at the start of `peek`
/// (3.2.5): a length's or a distance's base and those bits as a number, least
/// significant first.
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

/// What an inflater stopped at: the buffer full, with more to make; the stream's end;
/// damage, what it made before standing.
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

    /// Inflates into `buffer` from `end`, the bytes before it what it made before (the
    /// last `history_len` of them at least, or all): the new end. Stops with the buffer
    /// full and more to make (`going`), or at the stream's end or damage.
    pub fn inflate(inflater: *Inflater, buffer: []u8, end: u32) u32 {
        assert(buffer.len <= std.math.maxInt(u32));
        assert(end <= buffer.len);
        var at = end;
        // Each turn reads a block's header, taking 3 bits at least, or reads a block to
        // its end or the buffer's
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
                .ended, .damaged => unreachable, // Not going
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
        // Each turn copies what's left of a piece, or finds the input's end
        while (inflater.stored_left > 0 and at < buffer.len) {
            assert(inflater.count == 0);
            inflater.bits = 0; // Read ahead of the bytes copied past it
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

    /// A dynamic block's codes (3.2.7), read and made tables: false when they can't be.
    /// The literal/length code must have the end of a block, and be complete or a single
    /// code of one bit, the distance code too or none at all.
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

    /// The code lengths of a dynamic block into `lengths`, all of them, read through the
    /// code lengths' own code of `code_length_count` lengths: false when they can't be,
    /// its code not complete, a repeat with nothing before it or past the last length.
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
        // Each turn sets a length at least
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

    /// A block's codes into `buffer` from `end`, a copy the buffer filled before first:
    /// at full speed while they may be, then one with every check, until the block's
    /// end, the buffer's, or damage. The new end.
    fn codes(inflater: *Inflater, tables: *const Tables, buffer: []u8, end: u32) u32 {
        assert(inflater.state == .codes);
        var at = inflater.copy_pending(buffer, end);
        // Each turn reads a code at least
        while (inflater.state == .codes and inflater.copy_left == 0) {
            at = codes_fast(inflater, tables, buffer, at);
            if (inflater.state != .codes) break;
            if (!inflater.code_careful(tables, buffer, &at)) break;
        }
        assert(at <= buffer.len);
        return at;
    }

    /// One code read with every check: the input refilled a byte at a time to its end,
    /// a code past it damage, as is a copy from before the start. False when the buffer
    /// has no room for its literal, or the code was damage; a copy fills what room there
    /// is, the rest left for the next call.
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
            .link, .distance, .invalid => unreachable, // Not a literal/length code's
        }
        return true;
    }

    /// What's left of a copy into `buffer` from `end`, as much as it takes, a byte at a
    /// time from before, as a copy may reach into what it makes. The new end.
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

/// A block's codes into `buffer` from `end`, read without a check of the input or the
/// buffer per code while the input holds `fast_input_room` and the buffer `fast_room`:
/// the bits refilled a word at a time, and a copy made in chunks that may write past its
/// end into that room. Each code is looked up as soon as the one before it is taken,
/// before the refill, so the look-up never waits for it. Stops before those run short,
/// at the block's end or at damage. The new end. A function of its own, its state in
/// locals, so the compiler keeps them in registers.
fn codes_fast(inflater: *Inflater, tables: *const Tables, buffer: []u8, end: u32) u32 {
    assert(inflater.state == .codes);
    assert(inflater.copy_left == 0);
    assert(end <= buffer.len);
    if (buffer.len < fast_room or inflater.input.len < fast_input_room) return end;
    const out_last = buffer.len - fast_room;
    const in_last = inflater.input.len - fast_input_room;
    if (end > out_last or inflater.at > in_last) return end; // Not room for one code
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
    // Each turn reads a code, a bit at least, and a byte of input at least each eight.
    // The sums can't wrap: each stays within what the loop's test bounds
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
    assert(at <= buffer.len);
    return at;
}

/// The bits `codes_fast` reads ahead, in locals: refilled from a word read whole, the
/// bytes past those counted read again, the same bits or'd in place. Never past the
/// input, as `codes_fast` reads only while it holds `fast_input_room`.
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

/// `length` bytes copied to `target` from `distance` before it, which may reach into
/// what it makes, in chunks that may write up to a chunk past its end, the room past it
/// the caller's. A copy from nearer than a chunk repeats its first `distance` bytes: a
/// chunk of them repeated (`repeats_of`) is written at each whole number of them.
inline fn copy_fast(target: [*]u8, distance: u32, length: u32) void {
    const Chunk = @Vector(copy_chunk, u8);
    const source = target - distance;
    if (distance < copy_chunk) {
        const repeats = repeats_of(source[0..copy_chunk].*, distance);
        const step = chunk_repeats[distance];
        var index: u32 = 0;
        // In the buffer's room, so the sums can't wrap
        while (index < length) : (index +%= step) target[index..][0..copy_chunk].* = repeats;
    } else {
        var index: u32 = 0;
        // Each chunk read whole before it's written, from before what it writes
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
        else => unreachable, // Nearer than a chunk
    }
}

/// The most bytes of a distance's repeats a chunk holds whole, for each distance nearer
/// than a chunk: a copy from that near is made a chunk of its repeats at a time.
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
        // Each two turns give a byte at least, or the stream has stopped
        for (0..2 * out.len + 2) |_| {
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
        } else unreachable; // Filled, or stopped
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

/// A zlib stream's deflate data (RFC 1950, 2.2): what follows its two header bytes when
/// they name deflate (CM 8) with a window of 32 KB or less (CINFO 7 or less), null when
/// not. Its check bits and its dictionary flag aren't read, as a PDF's stream is kept
/// with neither checked: a header made wrong leaves its data readable.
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

/// Whether `compressed_size` bytes of raw deflate can inflate to `size` bytes. A size
/// past that is a container's damage: turned down before memory is taken for it, as a
/// book of 1.5 KB can say a file of its is 2 GB.
pub fn could_inflate_to(compressed_size: u64, size: u64) bool {
    assert(compressed_size <= std.math.maxInt(u32));
    return size <= compressed_size * expansion_max;
}

/// Inflates `compressed`, raw deflate, into `out`, which it must fill exactly: what
/// makes more or fewer, or is damaged, is corrupt. `out` holds the history itself.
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

/// `data` as deflate's stored blocks, written from a byte's edge: each block its header
/// byte, its lengths and up to `stored_size_max` of the bytes as they are, the last
/// block saying it's the stream's last when `last`. No data is one empty block. The
/// stream is left at a byte's edge, `data.len` and 5 bytes a block longer.
pub fn write_stored(
    writer: *std.Io.Writer,
    data: []const u8,
    last: bool,
) std.Io.Writer.Error!void {
    assert(data.len <= std.math.maxInt(u32));
    var rest = data;
    // Each turn writes a block, the last once the rest fits in it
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
    assert(deflated.len > 0); // A block's header at least
    try writer.writeAll(&zlib_header);
    try writer.writeAll(deflated);
    try writer.writeInt(u32, std.hash.Adler32.hash(data), .big);
}

/// An empty fixed-code block, the last: its header's three bits and the end-of-block
/// code's seven, zeros, as zlib's finish writes it after a flush.
const test_final_fixed = [_]u8{ 0x03, 0x00 };

test "stored blocks hold their bytes as they are, as many as the data needs" {
    var buffer: [stored_size_max * 2 + 32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_stored(&writer, "abc", true);
    try std.testing.expectEqualSlices(u8, "\x01\x03\x00\xfc\xffabc", writer.buffered());
    // None is one empty block: zlib's flush marker, or Go's last
    writer = .fixed(&buffer);
    try write_stored(&writer, "", false);
    try std.testing.expectEqualSlices(u8, "\x00\x00\x00\xff\xff", writer.buffered());
    // More than a block holds goes on in the next, only the last of them the last
    const zeros: [stored_size_max + 1]u8 = @splat(0);
    writer = .fixed(&buffer);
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
    // Adler-32 of "abc": its sums 589 (0x24d) and 1 + 97 + 98 + 99 (0x127)
    const expected = "\x78\x01" ++ "\x01\x03\x00\xfc\xffabc" ++ "\x02\x4d\x01\x27";
    try std.testing.expectEqualSlices(u8, expected, writer.buffered());
    var out: [3]u8 = undefined;
    try exact(zlib_body(writer.buffered()).?, &out);
    try std.testing.expectEqualStrings("abc", &out);
}

test "deflate data inflates only to exactly its size" {
    var buffer: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_stored(&writer, "abcdef", true);
    const stored = writer.buffered();
    var out: [8]u8 = undefined;
    try exact(stored, out[0..6]);
    try std.testing.expectEqualStrings("abcdef", out[0..6]);
    // More than the size given, or fewer, is corrupt: never the start of it kept
    try std.testing.expectError(error.Corrupt, exact(stored, out[0..3]));
    try std.testing.expectError(error.Corrupt, exact(stored, out[0..7]));
    try std.testing.expectError(error.Corrupt, exact("not deflate", out[0..6]));
}

test "a size past what deflate can make of the data is corrupt, refused before it's read" {
    const alloc = std.testing.allocator;
    // Zeros, deflate's best case: the compressor's stream stays within the bound
    const zeros: [64 * 1024]u8 = @splat(0);
    const compressed = try test_deflated(alloc, &zeros, false);
    defer alloc.free(compressed);
    try std.testing.expect(could_inflate_to(compressed.len, zeros.len));
    try std.testing.expect(compressed.len * 100 < zeros.len); // Far past most files
    // A byte of deflate makes 1032 bytes at the most, none at all makes nothing
    try std.testing.expect(could_inflate_to(1, expansion_max));
    try std.testing.expect(!could_inflate_to(1, expansion_max + 1));
    try std.testing.expect(could_inflate_to(0, 0));
    try std.testing.expect(!could_inflate_to(0, 1));
    // Refused before a byte is read
    var out: [expansion_max * 2 + 1]u8 = undefined;
    try std.testing.expectError(error.Corrupt, exact(compressed[0..2], &out));
}

test "a stream ending in an empty block after its last byte inflates whole" {
    var out: [6]u8 = undefined;
    // Go's: the data's blocks, then an empty stored one, the last, to end
    var go_buffer: [32]u8 = undefined;
    var go_writer: std.Io.Writer = .fixed(&go_buffer);
    try write_stored(&go_writer, "abcdef", false);
    try write_stored(&go_writer, "", true);
    const go = go_writer.buffered();
    try exact(go, &out);
    try std.testing.expectEqualStrings("abcdef", &out);
    // A sync flush by zlib (an empty stored block, not the last), then its finish with
    // nothing more: an empty fixed block
    var sync_buffer: [32]u8 = undefined;
    var sync_writer: std.Io.Writer = .fixed(&sync_buffer);
    try write_stored(&sync_writer, "abcdef", false);
    try write_stored(&sync_writer, "", false);
    try sync_writer.writeAll(&test_final_fixed);
    try exact(sync_writer.buffered(), &out);
    try std.testing.expectEqualStrings("abcdef", &out);
    // An empty file deflated, as Go writes one: a single empty final block
    try exact(go[go.len - 5 ..], out[0..0]);
    try exact(&test_final_fixed, out[0..0]);
    // Still exact: a byte more asked for than the blocks hold is corrupt
    try std.testing.expectError(error.Corrupt, exact(go, out[0..5]));
    try std.testing.expectError(error.Corrupt, exact(&test_final_fixed, out[0..1]));
}

/// `text` deflated by the standard library's compressor, `finish`ed as the last block
/// unless `flushed`, when its blocks are brought to a byte's edge and the stream left
/// open for more. Freed by the caller.
fn test_deflated(alloc: std.mem.Allocator, text: []const u8, flushed: bool) ![]u8 {
    assert(text.len > 0);
    // The compressor asks for room to write into from the start
    var compressed: std.Io.Writer.Allocating = try .initCapacity(alloc, text.len);
    errdefer compressed.deinit();
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(window);
    const Compress = std.compress.flate.Compress;
    var compress: Compress = try .init(&compressed.writer, window, .raw, .default);
    try compress.writer.writeAll(text);
    if (flushed) try compress.writer.flush() else try compress.finish();
    // Never empty: even a flush leaves the blocks it wrote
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

test "flushed streams inflate whole, however they end" {
    const alloc = std.testing.allocator;
    // Longer than the window, so the end's copies reach back past what one window holds
    var text: [3 * history_len]u8 = undefined;
    test_text(&text);
    const half = text.len / 2;
    const first = try test_deflated(alloc, text[0..half], true);
    defer alloc.free(first);
    // A full flush: what follows starts afresh, never looking back past the marker, an
    // empty stored block, not the last
    const rest = try test_deflated(alloc, text[half..], false);
    defer alloc.free(rest);
    var marker_buffer: [5]u8 = undefined;
    var marker_writer: std.Io.Writer = .fixed(&marker_buffer);
    try write_stored(&marker_writer, "", false);
    const marker = marker_writer.buffered();
    var final_buffer: [5]u8 = undefined;
    var final_writer: std.Io.Writer = .fixed(&final_buffer);
    try write_stored(&final_writer, "", true);
    const full = try std.mem.concat(alloc, u8, &.{ first, marker, rest });
    defer alloc.free(full);
    const out = try alloc.alloc(u8, text.len);
    defer alloc.free(out);
    try exact(full, out);
    try std.testing.expectEqualSlices(u8, &text, out);
    // A sync flush after all of it, then a finish with nothing more to write
    const whole = try test_deflated(alloc, &text, true);
    defer alloc.free(whole);
    const ends = [_][]const u8{ &test_final_fixed, final_writer.buffered() };
    for (ends) |end| {
        const sync = try std.mem.concat(alloc, u8, &.{ whole, marker, end });
        defer alloc.free(sync);
        @memset(out, 0);
        try exact(sync, out);
        try std.testing.expectEqualSlices(u8, &text, out);
    }
}

/// Bytes of every kind a stream codes: runs repeating every 1 to 9 bytes, copies from
/// near and far, and stretches whose bytes are drawn so unevenly that the rarest take
/// codes past the tables' first look-up, up to the longest.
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
                // Each bit halves the odds of the next: a byte of 15 is drawn once in 32768
                byte.* = @intCast(@min(@ctz(random.int(u16) | 0x8000), 15));
            },
        }
        index += span;
    }
}

/// What the standard library's inflater makes of raw deflate `data`, the bytes before any
/// damage kept, as `Inflater` keeps them: the reference it's held to.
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

/// `data` given to `Stream` in pieces of random sizes, some a byte, read in pieces of
/// random sizes too: what it makes, until it stops.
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

test "a stream inflates whole however its input and output are split, its codes up to 15 bits" {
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
    // The uneven bytes alone: the fixed literals' 9 bits outgrown by a dynamic block's
    for (text) |*byte| byte.* = @intCast(@min(@ctz(random.int(u16) | 0x8000), 15));
    const uneven = try test_deflated(alloc, text, false);
    defer alloc.free(uneven);
    const out = try alloc.alloc(u8, text.len);
    defer alloc.free(out);
    try exact(uneven, out);
    try std.testing.expectEqualSlices(u8, text, out);
}

test "a damaged stream gives what it made before the damage, as the standard library's does" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x64616d61);
    const random = prng.random();
    var text: [5000]u8 = undefined;
    for (0..300) |round| {
        const size = 16 + random.uintLessThan(u32, text.len - 16); // The compressor's least
        test_mixed(random, text[0..size]);
        const compressed = try test_deflated(alloc, text[0..size], round % 3 == 0);
        defer alloc.free(compressed);
        // Cut short, or a few of its bytes changed
        var damaged = compressed;
        if (round % 2 == 0) {
            damaged = compressed[0..random.uintLessThan(u32, @intCast(compressed.len))];
        } else {
            for (0..1 + random.uintLessThan(u32, 3)) |_| {
                damaged[random.uintLessThan(u32, @intCast(damaged.len))] ^= random.int(u8);
            }
        }
        const expected = try test_reference(alloc, damaged);
        defer alloc.free(expected);
        // Into a buffer as large as anything it could make, and streamed in pieces
        const buffer = try alloc.alloc(u8, damaged.len * expansion_max);
        defer alloc.free(buffer);
        var inflater: Inflater = .init(damaged, null);
        const end = inflater.inflate(buffer, 0);
        try std.testing.expect(inflater.status() != .going);
        try std.testing.expectEqualSlices(u8, expected, buffer[0..end]);
        const streamed = try TestPieces.streamed(alloc, random, damaged);
        defer alloc.free(streamed);
        try std.testing.expectEqualSlices(u8, expected, streamed);
    }
}

test "a buffer filled stops inflating, and goes on from there when given more room" {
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
    // Each turn gives a little more room, a copy cut where the room ends
    for (0..text.len + 1) |_| {
        const room = @min(text.len, end + 1 + random.uintLessThan(u32, 300));
        end = inflater.inflate(out[0..room], end);
        if (inflater.status() != .going) break;
        try std.testing.expectEqual(room, end);
    } else unreachable;
    try std.testing.expectEqual(Status.ended, inflater.status());
    try std.testing.expectEqualSlices(u8, &text, out[0..end]);
}

test "a zlib header is read for its method and window, its data after it" {
    try std.testing.expectEqualStrings("data", zlib_body(zlib_header ++ "data").?);
    // A window of 32 KB and of 256 bytes, the most and the least
    try std.testing.expect(zlib_body("\x78\x9c") != null);
    try std.testing.expect(zlib_body("\x08\x1d") != null);
    // Not deflate, a window past 32 KB, or too short to say
    try std.testing.expect(zlib_body("\x79\x01") == null);
    try std.testing.expect(zlib_body("\x88\x01") == null);
    try std.testing.expect(zlib_body("\x78") == null);
}
