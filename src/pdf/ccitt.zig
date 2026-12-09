//! CCITT facsimile data (ISO 32000-1, 7.4.6, the CCITTFaxDecode filter): bilevel rows
//! coded by ITU-T T.4 (Group 3: each row's runs one-dimensionally, by modified Huffman
//! codes, or two-dimensionally against the row above, by modified READ, the two mixed
//! with a tag bit before each row) or T.6 (Group 4: every row two-dimensional, without
//! ends of line), decoded a row at a time into its changing elements: where its colour
//! turns, from white, the colour a row starts in. Every parameter of table 11 is taken
//! (`Params`): EOLs are always accepted, fill before them skipped, rows begun on a byte
//! boundary when asked; the data ends at an end of block (T.6's EOFB, T.4's RTC), at its
//! last byte, or at `/Rows` when no end of block is expected. The uncompressed mode both
//! define (T.4's extension, entered from either coding) is read too. A row whose codes
//! can't be read, or that runs past the data, is damaged: with ends of line, up to
//! `/DamagedRowsBeforeError` of them are stood in for, as table 11 says, the next row
//! found at the next EOL; past that, or without ends of line, the rows decoded before it
//! are all there is. Every read is bounded by the data, and every row's work by its
//! width, whatever the codes say.
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");
const lexer = @import("lexer.zig");
const Object = object.Object;

/// The widest row decoded: past an A0 sheet scanned at 1200 dpi (841 mm, under 40,000
/// samples), so a row's changing elements, 4 bytes each, take 256 KB at most.
pub const columns_max = 1 << 16;
/// A row's width unless `/Columns` gives one (table 11): a fax's, A4 at 8 dots a mm.
const columns_default = 1728;
/// The most rows `/Rows` and `/DamagedRowsBeforeError` are read as: any more than a
/// picture can have.
const rows_max = std.math.maxInt(i32);

/// How rows are coded (`/K`, table 11): T.6's two-dimensional coding (K < 0), T.4's
/// one-dimensional (K = 0), or T.4's two mixed, each row tagged (K > 0).
pub const Coding = enum { group_4, one_dimensional, mixed };

/// A CCITTFaxDecode filter's parameters (table 11), each its default where its
/// `/DecodeParms` gives none or one that isn't of its type.
pub const Params = struct {
    coding: Coding = .one_dimensional,
    /// Whether EOLs mark each row: then a damaged row's end is found by the next.
    end_of_line: bool = false,
    /// Whether each row begins on a byte boundary, 0 bits before it.
    encoded_byte_align: bool = false,
    columns: u32 = columns_default,
    /// The rows there are, when no end of block is expected; 0 for as many as the data has.
    rows: u32 = 0,
    /// Whether the data ends with an end of block (EOFB or RTC) rather than at `rows`.
    end_of_block: bool = true,
    /// Whether a black pixel is a 1 sample, as the picture reads it; else a 0.
    black_is_1: bool = false,
    damaged_rows_before_error: u32 = 0,

    /// The parameters `given` (a `/DecodeParms` dictionary, or none) names. Null when its
    /// `/Columns` isn't a width a row may have, which no row can be decoded at.
    pub fn of(given: ?Object) ?Params {
        var params: Params = .{};
        const decode_parms = given orelse return params;
        if (decode_parms != .dict) return params;
        const dict = decode_parms.dict;
        if (dict.get("K")) |k| {
            const any: lexer.Bounds = .{ .min = std.math.minInt(i32), .max = std.math.maxInt(i32) };
            if (k.int_in(i32, any)) |value| params.coding = coding_of(value);
        }
        if (dict.get("Columns")) |columns| {
            params.columns = columns.int_in(u32, .{ .min = 1, .max = columns_max }) orelse
                return null;
        }
        const counts = .{
            .{ "Rows", "rows" },
            .{ "DamagedRowsBeforeError", "damaged_rows_before_error" },
        };
        inline for (counts) |field| {
            if (dict.get(field[0])) |value| {
                if (value.int_in(u32, .{ .min = 0, .max = rows_max })) |count| {
                    @field(params, field[1]) = count;
                }
            }
        }
        const flags = .{
            .{ "EndOfLine", "end_of_line" },   .{ "EncodedByteAlign", "encoded_byte_align" },
            .{ "EndOfBlock", "end_of_block" }, .{ "BlackIs1", "black_is_1" },
        };
        inline for (flags) |field| {
            if (dict.get(field[0])) |value| {
                if (value == .boolean) @field(params, field[1]) = value.boolean;
            }
        }
        assert(params.columns >= 1);
        assert(params.columns <= columns_max);
        return params;
    }
};

fn coding_of(k: i32) Coding {
    if (k < 0) return .group_4;
    if (k == 0) return .one_dimensional;
    assert(k > 0);
    return .mixed;
}

const Colour = enum(u1) {
    white = 0,
    black = 1,

    fn other(colour: Colour) Colour {
        return if (colour == .white) .black else .white;
    }
};

/// An EOL (T.4, end of line): eleven 0s and a 1, after any number of 0s of fill.
const eol_zeros = 11;
/// The EOLs in a row that end the data: T.6's EOFB is two, T.4's RTC six, of which
/// two in a row are already more than any row is begun with.
const block_end_eols = 2;
/// A make-up code's run is a multiple of this (T.4, one-dimensional coding): a row of
/// `columns` takes no more of them than that over it, and its terminating code.
const makeup_step = 64;
/// The longest code a run is read with: T.4's black make-up codes.
const code_bits_most = 13;
/// A changing element past each row's last, three of them, at its width: so `b1` and
/// `b2` are always found (T.4, two-dimensional coding), the row's end where it has none.
const sentinels = 3;

/// A row's changing elements as it's decoded: each where the colour turns, in order,
/// the first to black; then, once it's done, `sentinels` at its width.
const Line = struct {
    changes: []u32,
    count: u32 = 0,
    /// Where the next pixel goes: every one before it is written.
    at: u32 = 0,
    columns: u32,

    /// The colour of the last pixel written, white before the row's first.
    fn colour(line: *const Line) Colour {
        return if (line.count % 2 == 0) .white else .black;
    }

    /// The pixels from `at` to before `end` written in `colour`: a changing element at
    /// `at` when it turns there.
    fn fill(line: *Line, colour_written: Colour, end: u32) void {
        assert(end >= line.at);
        assert(end <= line.columns);
        if (end == line.at) return;
        if (colour_written != line.colour()) {
            line.changes[line.count] = line.at;
            line.count += 1;
        }
        line.at = end;
        assert(line.count <= line.columns);
    }

    /// Ended at its width: the sentinels put after its changing elements.
    fn finish(line: *Line) void {
        assert(line.at == line.columns);
        assert(line.count + sentinels <= line.changes.len);
        @memset(line.changes[line.count..][0..sentinels], line.columns);
    }

    fn reset(line: *Line) void {
        line.count = 0;
        line.at = 0;
    }
};

/// The data's bits, the first of each byte first, read no further than its end: 0s
/// past it, which no row's codes end in (`past_end`).
const Bits = struct {
    data: []const u8,
    at: u64 = 0,

    fn total(bits: *const Bits) u64 {
        return @as(u64, bits.data.len) * 8;
    }

    /// The next `count` bits, the first the highest, without reading them.
    fn peek(bits: *const Bits, comptime count: u5) u16 {
        comptime assert(count >= 1);
        comptime assert(count <= 16);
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

    fn skip(bits: *Bits, count: u32) void {
        assert(count <= code_bits_most + eol_zeros);
        bits.at += count;
    }

    fn read_bit(bits: *Bits) u1 {
        const bit: u1 = @intCast(bits.peek(1));
        bits.skip(1);
        return bit;
    }

    /// The 0 bits from here, to `most` at most, and only within the data.
    fn zeros(bits: *const Bits, most: u64) u64 {
        var count: u64 = 0;
        while (count < most and bits.at + count < bits.total()) : (count += 1) {
            if (bits.one_at(bits.at + count)) break;
        }
        assert(count <= most);
        // Stopped by a 1, unless by `most` or the data's end
        if (count < most and bits.at + count < bits.total()) assert(bits.one_at(bits.at + count));
        return count;
    }

    /// Whether bit `at` of the data is a 1.
    fn one_at(bits: *const Bits, at: u64) bool {
        assert(at < bits.total());
        return bits.data[@intCast(at / 8)] >> @intCast(7 - at % 8) & 1 == 1;
    }

    fn align_byte(bits: *Bits) void {
        bits.at = std.mem.alignForward(u64, bits.at, 8);
        assert(bits.at % 8 == 0);
    }

    /// Whether what was read ran past the data: into the 0s after it.
    fn past_end(bits: *const Bits) bool {
        return bits.at > bits.total();
    }
};

/// How a row is coded: by its runs, or against the row above.
const Kind = enum { one_dimensional, two_dimensional };

/// A row that can't be read as its coding says.
const Damage = error{Damaged};

/// The rows of CCITT data, decoded one at a time (`next`), each into its changing
/// elements, the row before kept as the next's reference line.
pub const Decoder = struct {
    params: Params,
    bits: Bits,
    /// The row decoded last, the reference line for the next; and the one being decoded.
    reference: Line,
    coding: Line,
    rows_done: u32 = 0,
    damaged_count: u32 = 0,
    /// Whether the row before was damaged, a white row standing for the next damaged.
    last_damaged: bool = false,
    ended: bool = false,
    /// The codes read, each one a piece of the decoding's work, as is each row begun.
    codes: u64 = 0,

    /// A decoder of `data` as `params` says, its two rows' room one block of `alloc`.
    pub fn init(alloc: std.mem.Allocator, data: []const u8, params: Params) !Decoder {
        assert(params.columns >= 1);
        assert(params.columns <= columns_max);
        const room = params.columns + sentinels;
        const rows = try alloc.alloc(u32, 2 * room);
        var decoder: Decoder = .{
            .params = params,
            .bits = .{ .data = data },
            .reference = .{ .changes = rows[0..room], .columns = params.columns },
            .coding = .{ .changes = rows[room..], .columns = params.columns },
        };
        // The row above the first is white (T.4, two-dimensional coding)
        decoder.reference.at = params.columns;
        decoder.reference.finish();
        return decoder;
    }

    /// Its rows' room given back: the one block, begun by whichever row is first in it.
    pub fn deinit(decoder: *Decoder, alloc: std.mem.Allocator) void {
        const room = decoder.coding.changes.len;
        assert(decoder.reference.changes.len == room);
        assert(room == decoder.params.columns + sentinels);
        const reference = decoder.reference.changes.ptr;
        const coding = decoder.coding.changes.ptr;
        const start = if (@intFromPtr(reference) < @intFromPtr(coding)) reference else coding;
        alloc.free(start[0 .. 2 * room]);
    }

    /// The next row's changing elements, each where its colour turns, the first to
    /// black: borrowed, until the next call. Null past the last row: the data's end,
    /// its end of block, `/Rows` without one, or a damaged row past those it stands in for.
    pub fn next(decoder: *Decoder) ?[]const u32 {
        assert(decoder.reference.at == decoder.params.columns); // The row above, whole
        if (decoder.ended) return null;
        const params = decoder.params;
        if (!params.end_of_block and params.rows > 0 and decoder.rows_done >= params.rows) {
            decoder.ended = true;
            return null;
        }
        decoder.codes += 1; // The row begun
        const kind = decoder.begun() orelse {
            decoder.ended = true;
            return null;
        };
        assert(decoder.bits.at <= decoder.bits.total());
        decoder.coding.reset();
        const read = switch (kind) {
            .one_dimensional => decoder.row_one_dimensional(),
            .two_dimensional => decoder.row_two_dimensional(),
        };
        if (read) |_| {
            if (decoder.bits.past_end()) return decoder.damaged();
            decoder.last_damaged = false;
            return decoder.finished();
        } else |err| switch (err) {
            error.Damaged => return decoder.damaged(),
        }
    }

    /// The row decoded, made the reference line, and given.
    fn finished(decoder: *Decoder) []const u32 {
        decoder.coding.finish();
        std.mem.swap(Line, &decoder.reference, &decoder.coding);
        decoder.rows_done += 1;
        assert(decoder.reference.changes[decoder.reference.count] == decoder.params.columns);
        const row = decoder.reference.changes[0..decoder.reference.count];
        for (row[0..row.len -| 1], row[@min(1, row.len)..]) |before, after| {
            assert(before < after);
        }
        return row;
    }

    /// A damaged row: stood in for, as table 11 says, by the row above when that wasn't
    /// damaged, else a white row, its end found at the next EOL; or, past
    /// `/DamagedRowsBeforeError` of them or without EOLs, the end of the rows.
    fn damaged(decoder: *Decoder) ?[]const u32 {
        assert(!decoder.ended);
        const params = decoder.params;
        const tolerated = params.end_of_line and params.coding != .group_4 and
            decoder.damaged_count < params.damaged_rows_before_error;
        if (!tolerated or !decoder.found_eol()) {
            decoder.ended = true;
            return null;
        }
        decoder.damaged_count += 1;
        const coding = &decoder.coding;
        coding.reset();
        if (!decoder.last_damaged) {
            const above = decoder.reference.changes[0..decoder.reference.count];
            @memcpy(coding.changes[0..above.len], above);
            coding.count = @intCast(above.len);
        }
        coding.at = coding.columns;
        decoder.last_damaged = true;
        assert(decoder.damaged_count <= params.damaged_rows_before_error);
        return decoder.finished();
    }

    /// Whether an EOL is somewhere ahead, read up to its start: false, and nothing read,
    /// when the data ends first.
    fn found_eol(decoder: *Decoder) bool {
        const bits = &decoder.bits;
        if (bits.past_end()) return false;
        var run: u64 = 0;
        var at = bits.at;
        while (at < bits.total()) : (at += 1) {
            const one = bits.one_at(at);
            if (one and run >= eol_zeros) {
                bits.at = at - run;
                assert(bits.at + eol_zeros < bits.total()); // The EOL whole in the data
                return true;
            }
            run = if (one) 0 else run + 1;
        }
        assert(at == bits.total());
        return false;
    }

    /// What begins a row: its EOL, when it has one, after fill; then 0s to a byte
    /// boundary when rows are aligned and it has none (an EOL is aligned by its fill);
    /// then, coded mixed, its tag bit. Null at the end of the data or of its block.
    fn begun(decoder: *Decoder) ?Kind {
        assert(!decoder.ended);
        const bits = &decoder.bits;
        var eols: u32 = 0;
        var tag: ?u1 = null;
        for (0..block_end_eols) |_| {
            const zeros = bits.zeros(bits.total());
            if (zeros < eol_zeros or bits.at + zeros >= bits.total()) break;
            bits.at += zeros + 1; // The fill, the EOL's 0s and its 1
            assert(bits.at <= bits.total());
            eols += 1;
            if (decoder.params.coding == .mixed) tag = bits.read_bit();
        }
        if (eols == block_end_eols) return null; // EOFB, or the start of RTC
        if (eols == 0 and decoder.params.encoded_byte_align) bits.align_byte();
        if (bits.at >= bits.total()) return null;
        return switch (decoder.params.coding) {
            .group_4 => .two_dimensional,
            .one_dimensional => .one_dimensional,
            .mixed => if ((tag orelse bits.read_bit()) == 1) .one_dimensional else .two_dimensional,
        };
    }

    /// A row coded by its runs, white first, each of make-up codes and a terminating code
    /// in its colour (T.4, one-dimensional coding), or uncompressed for a while.
    fn row_one_dimensional(decoder: *Decoder) Damage!void {
        const line = &decoder.coding;
        assert(line.at == 0); // A row begun
        assert(line.count == 0);
        var colour: Colour = .white;
        // A run a pixel at least, but the first, which may be none
        for (0..line.columns + 2) |_| {
            if (line.at == line.columns) return;
            switch (try decoder.run_code(colour)) {
                .run => |length| {
                    if (length > line.columns - line.at) return error.Damaged;
                    line.fill(colour, line.at + length);
                    colour = colour.other();
                },
                .uncompressed => colour = try decoder.uncompressed(),
            }
        }
        return error.Damaged;
    }

    /// A row coded against the one above (T.4 two-dimensional coding, T.6): each mode
    /// code places the next changing element `a1` from `a0`, the last placed, by the
    /// reference line's `b1` and `b2`, until `a0` reaches the row's end.
    fn row_two_dimensional(decoder: *Decoder) Damage!void {
        const line = &decoder.coding;
        assert(line.at == 0); // A row begun
        assert(line.count == 0);
        const columns = line.columns;
        var a0: i64 = -1; // Before the row's first pixel, white
        var colour: Colour = .white;
        var b_index: u32 = 0;
        // Each mode moves `a0` right, from before the row to its end
        for (0..columns + 2) |_| {
            if (a0 >= columns) return;
            const mode = try decoder.mode_code();
            const before = a0;
            switch (mode) {
                .pass => {
                    const b = b_elements(&decoder.reference, &b_index, a0, colour);
                    line.fill(colour, b[1]);
                    a0 = b[1];
                },
                .horizontal => {
                    const first = try decoder.run_length(colour);
                    const second = try decoder.run_length(colour.other());
                    if (first > columns - line.at) return error.Damaged;
                    if (second > columns - line.at - first) return error.Damaged;
                    line.fill(colour, line.at + first);
                    line.fill(colour.other(), line.at + second);
                    a0 = line.at;
                },
                .vertical => |offset| {
                    const b = b_elements(&decoder.reference, &b_index, a0, colour);
                    const a1 = @as(i64, b[0]) + offset;
                    if (a1 <= a0 or a1 > columns) return error.Damaged;
                    line.fill(colour, @intCast(a1));
                    a0 = a1;
                    colour = colour.other();
                },
                .uncompressed => {
                    colour = try decoder.uncompressed();
                    a0 = line.at;
                },
            }
            if (a0 <= before) return error.Damaged; // Nothing placed
            assert(line.at == @max(a0, 0));
        } else unreachable; // `a0` moved right each turn, to the end at the latest
    }

    const Mode = union(enum) { pass, horizontal, vertical: i8, uncompressed };

    /// The next mode code (T.4, two-dimensional coding): V(0) `1`; VR(1) `011`, VL(1)
    /// `010`; H `001`; P `0001`; VR(2) `000011`, VL(2) `000010`; VR(3) `0000011`, VL(3)
    /// `0000010`; and the extension `0000001`, of which `111` is uncompressed mode. Told
    /// apart by their 0s first, then the bit after the 1.
    fn mode_code(decoder: *Decoder) Damage!Mode {
        assert(decoder.coding.at < decoder.coding.columns); // A changing element to place
        const bits = &decoder.bits;
        const code: u7 = @intCast(bits.peek(7));
        const zeros = @clz(code);
        decoder.codes += 1;
        if (zeros == 0) {
            bits.skip(1);
            return .{ .vertical = 0 };
        }
        if (zeros == 2 or zeros == 3) {
            bits.skip(zeros + 1);
            return if (zeros == 2) .horizontal else .pass;
        }
        if (zeros == 1 or zeros == 4 or zeros == 5) {
            // `1` past the 0s, then which side: 1 right, 0 left
            const length = zeros + 2;
            assert(length <= 7); // The longest vertical mode codes, VR(3) and VL(3)
            const right = code >> @intCast(7 - length) & 1 == 1;
            const distance: i8 = if (zeros == 1) 1 else @intCast(zeros - 2);
            bits.skip(length);
            return .{ .vertical = if (right) distance else -distance };
        }
        if (zeros == 6) {
            bits.skip(7);
            const extension: u3 = @intCast(bits.peek(3));
            bits.skip(3);
            if (extension == uncompressed_extension) return .uncompressed;
        }
        return error.Damaged; // An EOL inside a row, or an extension T.4 doesn't define
    }

    /// A run in `colour` read whole (make-up codes and a terminating code), its length.
    fn run_length(decoder: *Decoder, colour: Colour) Damage!u32 {
        return switch (try decoder.run_code(colour)) {
            .run => |length| length,
            .uncompressed => error.Damaged, // Entered only where a row's run may begin
        };
    }

    const Run = union(enum) { run: u32, uncompressed };

    /// A run in `colour`: its make-up codes, each a multiple of 64, and its terminating
    /// code, 0 to 63 (T.4, one-dimensional coding, with the extended make-up codes both
    /// colours share past 1728); or the code that enters uncompressed mode in its place.
    fn run_code(decoder: *Decoder, colour: Colour) Damage!Run {
        const table = switch (colour) {
            .white => &white_table,
            .black => &black_table,
        };
        assert(decoder.coding.at < decoder.coding.columns); // A run to read
        var length: u32 = 0;
        for (0..decoder.coding.columns / makeup_step + 2) |turn| {
            const entry = table[decoder.bits.peek(code_bits_most)];
            if (entry.length == 0) return error.Damaged; // No code
            decoder.bits.skip(entry.length);
            decoder.codes += 1;
            if (entry.value == uncompressed_value) {
                return if (turn == 0) .uncompressed else error.Damaged;
            }
            length += entry.value;
            assert(length % makeup_step == entry.value % makeup_step); // Make-ups before
            if (entry.value < makeup_step) return .{ .run = length };
            if (length > decoder.coding.columns) return error.Damaged;
        }
        return error.Damaged;
    }

    /// Pixels coded uncompressed until its exit code (T.4's uncompressed mode): k 0s and
    /// a 1 are k white pixels and a black one, for k up to 4; five 0s and a 1, five white
    /// pixels; 6 + k 0s and a 1, k white pixels and the exit, for k up to 4, then a bit:
    /// the colour coding goes on in, given back.
    fn uncompressed(decoder: *Decoder) Damage!Colour {
        const line = &decoder.coding;
        const bits = &decoder.bits;
        assert(line.at < line.columns); // Entered where a run or a mode would be read
        // Each code but the exit writes a pixel at least
        for (0..line.columns + 2) |_| {
            const zeros: u32 = @intCast(bits.zeros(exit_zeros_most + 1));
            if (zeros > exit_zeros_most) return error.Damaged;
            bits.skip(zeros + 1);
            decoder.codes += 1;
            const whites = if (zeros >= exit_zeros_least) zeros - exit_zeros_least else zeros;
            if (whites > line.columns - line.at) return error.Damaged;
            line.fill(.white, line.at + whites);
            assert(line.at <= line.columns);
            if (zeros >= exit_zeros_least) return @fromBackingInt(@intCast(bits.read_bit()));
            if (zeros < whites_only_zeros) {
                if (line.at == line.columns) return error.Damaged;
                line.fill(.black, line.at + 1);
            }
        }
        return error.Damaged;
    }
};

/// The extension code (`0000001` and three bits) that enters uncompressed mode.
const uncompressed_extension = 0b111;
/// In uncompressed mode, the 0s of the code that is five white pixels alone, of the
/// shortest exit code, and of the longest.
const whites_only_zeros = 5;
const exit_zeros_least = 6;
const exit_zeros_most = 10;

/// The reference line's `b1`, the first changing element right of `a0` of the colour
/// other than `a0`'s, and `b2`, the next (T.4, two-dimensional coding), found from
/// where `b1` was last: `a0` moves right, but a vertical mode may place it left of the
/// last `b1`, so the search steps back first.
fn b_elements(reference: *const Line, index: *u32, a0: i64, colour: Colour) [2]u32 {
    const changes = reference.changes;
    assert(a0 < reference.columns);
    var at = index.*;
    while (at > 0 and changes[at - 1] > a0) at -= 1;
    // The sentinels, at the row's width, end it
    while (changes[at] <= a0) at += 1;
    // Its changing elements turn to black at even places, to white at odd
    if (at % 2 != @backingInt(colour)) at += 1;
    index.* = at;
    assert(at + 1 < reference.count + sentinels);
    return .{ changes[at], changes[at + 1] };
}

/// A run code's entry in a colour's table: its length in bits (0 for no code there)
/// and the run, or `uncompressed_value`.
const Entry = packed struct(u16) { value: u12, length: u4 };
/// The value standing for the code that enters uncompressed mode, past every run's.
const uncompressed_value = std.math.maxInt(u12);

/// A code: its bits, the first the highest, how many, and the run it is.
const Code = struct { bits: u16, length: u4, value: u12 };

/// Each colour's run codes, looked up by the next `code_bits_most` bits: every code's
/// entry at every index its bits begin. Two codes never share one: each colour's codes
/// are prefix-free, which this checks as it's made.
fn table_of(comptime codes: []const Code) [1 << code_bits_most]Entry {
    @setEvalBranchQuota(1 << 16);
    var table: [1 << code_bits_most]Entry = @splat(.{ .value = 0, .length = 0 });
    for (codes) |code| {
        assert(code.length >= 2);
        assert(code.length <= code_bits_most);
        const shift = code_bits_most - code.length;
        const first = @as(u32, code.bits) << shift;
        for (first..first + (1 << shift)) |index| {
            assert(table[index].length == 0); // Prefix-free
            table[index] = .{ .value = code.value, .length = code.length };
        }
    }
    return table;
}

/// T.4's white terminating codes, runs 0 to 63.
const white_terminating = [_]Code{
    .{ .bits = 0b00110101, .length = 8, .value = 0 },
    .{ .bits = 0b000111, .length = 6, .value = 1 },
    .{ .bits = 0b0111, .length = 4, .value = 2 },
    .{ .bits = 0b1000, .length = 4, .value = 3 },
    .{ .bits = 0b1011, .length = 4, .value = 4 },
    .{ .bits = 0b1100, .length = 4, .value = 5 },
    .{ .bits = 0b1110, .length = 4, .value = 6 },
    .{ .bits = 0b1111, .length = 4, .value = 7 },
    .{ .bits = 0b10011, .length = 5, .value = 8 },
    .{ .bits = 0b10100, .length = 5, .value = 9 },
    .{ .bits = 0b00111, .length = 5, .value = 10 },
    .{ .bits = 0b01000, .length = 5, .value = 11 },
    .{ .bits = 0b001000, .length = 6, .value = 12 },
    .{ .bits = 0b000011, .length = 6, .value = 13 },
    .{ .bits = 0b110100, .length = 6, .value = 14 },
    .{ .bits = 0b110101, .length = 6, .value = 15 },
    .{ .bits = 0b101010, .length = 6, .value = 16 },
    .{ .bits = 0b101011, .length = 6, .value = 17 },
    .{ .bits = 0b0100111, .length = 7, .value = 18 },
    .{ .bits = 0b0001100, .length = 7, .value = 19 },
    .{ .bits = 0b0001000, .length = 7, .value = 20 },
    .{ .bits = 0b0010111, .length = 7, .value = 21 },
    .{ .bits = 0b0000011, .length = 7, .value = 22 },
    .{ .bits = 0b0000100, .length = 7, .value = 23 },
    .{ .bits = 0b0101000, .length = 7, .value = 24 },
    .{ .bits = 0b0101011, .length = 7, .value = 25 },
    .{ .bits = 0b0010011, .length = 7, .value = 26 },
    .{ .bits = 0b0100100, .length = 7, .value = 27 },
    .{ .bits = 0b0011000, .length = 7, .value = 28 },
    .{ .bits = 0b00000010, .length = 8, .value = 29 },
    .{ .bits = 0b00000011, .length = 8, .value = 30 },
    .{ .bits = 0b00011010, .length = 8, .value = 31 },
    .{ .bits = 0b00011011, .length = 8, .value = 32 },
    .{ .bits = 0b00010010, .length = 8, .value = 33 },
    .{ .bits = 0b00010011, .length = 8, .value = 34 },
    .{ .bits = 0b00010100, .length = 8, .value = 35 },
    .{ .bits = 0b00010101, .length = 8, .value = 36 },
    .{ .bits = 0b00010110, .length = 8, .value = 37 },
    .{ .bits = 0b00010111, .length = 8, .value = 38 },
    .{ .bits = 0b00101000, .length = 8, .value = 39 },
    .{ .bits = 0b00101001, .length = 8, .value = 40 },
    .{ .bits = 0b00101010, .length = 8, .value = 41 },
    .{ .bits = 0b00101011, .length = 8, .value = 42 },
    .{ .bits = 0b00101100, .length = 8, .value = 43 },
    .{ .bits = 0b00101101, .length = 8, .value = 44 },
    .{ .bits = 0b00000100, .length = 8, .value = 45 },
    .{ .bits = 0b00000101, .length = 8, .value = 46 },
    .{ .bits = 0b00001010, .length = 8, .value = 47 },
    .{ .bits = 0b00001011, .length = 8, .value = 48 },
    .{ .bits = 0b01010010, .length = 8, .value = 49 },
    .{ .bits = 0b01010011, .length = 8, .value = 50 },
    .{ .bits = 0b01010100, .length = 8, .value = 51 },
    .{ .bits = 0b01010101, .length = 8, .value = 52 },
    .{ .bits = 0b00100100, .length = 8, .value = 53 },
    .{ .bits = 0b00100101, .length = 8, .value = 54 },
    .{ .bits = 0b01011000, .length = 8, .value = 55 },
    .{ .bits = 0b01011001, .length = 8, .value = 56 },
    .{ .bits = 0b01011010, .length = 8, .value = 57 },
    .{ .bits = 0b01011011, .length = 8, .value = 58 },
    .{ .bits = 0b01001010, .length = 8, .value = 59 },
    .{ .bits = 0b01001011, .length = 8, .value = 60 },
    .{ .bits = 0b00110010, .length = 8, .value = 61 },
    .{ .bits = 0b00110011, .length = 8, .value = 62 },
    .{ .bits = 0b00110100, .length = 8, .value = 63 },
};

/// T.4's white make-up codes, runs 64 to 1728.
const white_makeup = [_]Code{
    .{ .bits = 0b11011, .length = 5, .value = 64 },
    .{ .bits = 0b10010, .length = 5, .value = 128 },
    .{ .bits = 0b010111, .length = 6, .value = 192 },
    .{ .bits = 0b0110111, .length = 7, .value = 256 },
    .{ .bits = 0b00110110, .length = 8, .value = 320 },
    .{ .bits = 0b00110111, .length = 8, .value = 384 },
    .{ .bits = 0b01100100, .length = 8, .value = 448 },
    .{ .bits = 0b01100101, .length = 8, .value = 512 },
    .{ .bits = 0b01101000, .length = 8, .value = 576 },
    .{ .bits = 0b01100111, .length = 8, .value = 640 },
    .{ .bits = 0b011001100, .length = 9, .value = 704 },
    .{ .bits = 0b011001101, .length = 9, .value = 768 },
    .{ .bits = 0b011010010, .length = 9, .value = 832 },
    .{ .bits = 0b011010011, .length = 9, .value = 896 },
    .{ .bits = 0b011010100, .length = 9, .value = 960 },
    .{ .bits = 0b011010101, .length = 9, .value = 1024 },
    .{ .bits = 0b011010110, .length = 9, .value = 1088 },
    .{ .bits = 0b011010111, .length = 9, .value = 1152 },
    .{ .bits = 0b011011000, .length = 9, .value = 1216 },
    .{ .bits = 0b011011001, .length = 9, .value = 1280 },
    .{ .bits = 0b011011010, .length = 9, .value = 1344 },
    .{ .bits = 0b011011011, .length = 9, .value = 1408 },
    .{ .bits = 0b010011000, .length = 9, .value = 1472 },
    .{ .bits = 0b010011001, .length = 9, .value = 1536 },
    .{ .bits = 0b010011010, .length = 9, .value = 1600 },
    .{ .bits = 0b011000, .length = 6, .value = 1664 },
    .{ .bits = 0b010011011, .length = 9, .value = 1728 },
};

/// T.4's black terminating codes, runs 0 to 63.
const black_terminating = [_]Code{
    .{ .bits = 0b0000110111, .length = 10, .value = 0 },
    .{ .bits = 0b010, .length = 3, .value = 1 },
    .{ .bits = 0b11, .length = 2, .value = 2 },
    .{ .bits = 0b10, .length = 2, .value = 3 },
    .{ .bits = 0b011, .length = 3, .value = 4 },
    .{ .bits = 0b0011, .length = 4, .value = 5 },
    .{ .bits = 0b0010, .length = 4, .value = 6 },
    .{ .bits = 0b00011, .length = 5, .value = 7 },
    .{ .bits = 0b000101, .length = 6, .value = 8 },
    .{ .bits = 0b000100, .length = 6, .value = 9 },
    .{ .bits = 0b0000100, .length = 7, .value = 10 },
    .{ .bits = 0b0000101, .length = 7, .value = 11 },
    .{ .bits = 0b0000111, .length = 7, .value = 12 },
    .{ .bits = 0b00000100, .length = 8, .value = 13 },
    .{ .bits = 0b00000111, .length = 8, .value = 14 },
    .{ .bits = 0b000011000, .length = 9, .value = 15 },
    .{ .bits = 0b0000010111, .length = 10, .value = 16 },
    .{ .bits = 0b0000011000, .length = 10, .value = 17 },
    .{ .bits = 0b0000001000, .length = 10, .value = 18 },
    .{ .bits = 0b00001100111, .length = 11, .value = 19 },
    .{ .bits = 0b00001101000, .length = 11, .value = 20 },
    .{ .bits = 0b00001101100, .length = 11, .value = 21 },
    .{ .bits = 0b00000110111, .length = 11, .value = 22 },
    .{ .bits = 0b00000101000, .length = 11, .value = 23 },
    .{ .bits = 0b00000010111, .length = 11, .value = 24 },
    .{ .bits = 0b00000011000, .length = 11, .value = 25 },
    .{ .bits = 0b000011001010, .length = 12, .value = 26 },
    .{ .bits = 0b000011001011, .length = 12, .value = 27 },
    .{ .bits = 0b000011001100, .length = 12, .value = 28 },
    .{ .bits = 0b000011001101, .length = 12, .value = 29 },
    .{ .bits = 0b000001101000, .length = 12, .value = 30 },
    .{ .bits = 0b000001101001, .length = 12, .value = 31 },
    .{ .bits = 0b000001101010, .length = 12, .value = 32 },
    .{ .bits = 0b000001101011, .length = 12, .value = 33 },
    .{ .bits = 0b000011010010, .length = 12, .value = 34 },
    .{ .bits = 0b000011010011, .length = 12, .value = 35 },
    .{ .bits = 0b000011010100, .length = 12, .value = 36 },
    .{ .bits = 0b000011010101, .length = 12, .value = 37 },
    .{ .bits = 0b000011010110, .length = 12, .value = 38 },
    .{ .bits = 0b000011010111, .length = 12, .value = 39 },
    .{ .bits = 0b000001101100, .length = 12, .value = 40 },
    .{ .bits = 0b000001101101, .length = 12, .value = 41 },
    .{ .bits = 0b000011011010, .length = 12, .value = 42 },
    .{ .bits = 0b000011011011, .length = 12, .value = 43 },
    .{ .bits = 0b000001010100, .length = 12, .value = 44 },
    .{ .bits = 0b000001010101, .length = 12, .value = 45 },
    .{ .bits = 0b000001010110, .length = 12, .value = 46 },
    .{ .bits = 0b000001010111, .length = 12, .value = 47 },
    .{ .bits = 0b000001100100, .length = 12, .value = 48 },
    .{ .bits = 0b000001100101, .length = 12, .value = 49 },
    .{ .bits = 0b000001010010, .length = 12, .value = 50 },
    .{ .bits = 0b000001010011, .length = 12, .value = 51 },
    .{ .bits = 0b000000100100, .length = 12, .value = 52 },
    .{ .bits = 0b000000110111, .length = 12, .value = 53 },
    .{ .bits = 0b000000111000, .length = 12, .value = 54 },
    .{ .bits = 0b000000100111, .length = 12, .value = 55 },
    .{ .bits = 0b000000101000, .length = 12, .value = 56 },
    .{ .bits = 0b000001011000, .length = 12, .value = 57 },
    .{ .bits = 0b000001011001, .length = 12, .value = 58 },
    .{ .bits = 0b000000101011, .length = 12, .value = 59 },
    .{ .bits = 0b000000101100, .length = 12, .value = 60 },
    .{ .bits = 0b000001011010, .length = 12, .value = 61 },
    .{ .bits = 0b000001100110, .length = 12, .value = 62 },
    .{ .bits = 0b000001100111, .length = 12, .value = 63 },
};

/// T.4's black make-up codes, runs 64 to 1728.
const black_makeup = [_]Code{
    .{ .bits = 0b0000001111, .length = 10, .value = 64 },
    .{ .bits = 0b000011001000, .length = 12, .value = 128 },
    .{ .bits = 0b000011001001, .length = 12, .value = 192 },
    .{ .bits = 0b000001011011, .length = 12, .value = 256 },
    .{ .bits = 0b000000110011, .length = 12, .value = 320 },
    .{ .bits = 0b000000110100, .length = 12, .value = 384 },
    .{ .bits = 0b000000110101, .length = 12, .value = 448 },
    .{ .bits = 0b0000001101100, .length = 13, .value = 512 },
    .{ .bits = 0b0000001101101, .length = 13, .value = 576 },
    .{ .bits = 0b0000001001010, .length = 13, .value = 640 },
    .{ .bits = 0b0000001001011, .length = 13, .value = 704 },
    .{ .bits = 0b0000001001100, .length = 13, .value = 768 },
    .{ .bits = 0b0000001001101, .length = 13, .value = 832 },
    .{ .bits = 0b0000001110010, .length = 13, .value = 896 },
    .{ .bits = 0b0000001110011, .length = 13, .value = 960 },
    .{ .bits = 0b0000001110100, .length = 13, .value = 1024 },
    .{ .bits = 0b0000001110101, .length = 13, .value = 1088 },
    .{ .bits = 0b0000001110110, .length = 13, .value = 1152 },
    .{ .bits = 0b0000001110111, .length = 13, .value = 1216 },
    .{ .bits = 0b0000001010010, .length = 13, .value = 1280 },
    .{ .bits = 0b0000001010011, .length = 13, .value = 1344 },
    .{ .bits = 0b0000001010100, .length = 13, .value = 1408 },
    .{ .bits = 0b0000001010101, .length = 13, .value = 1472 },
    .{ .bits = 0b0000001011010, .length = 13, .value = 1536 },
    .{ .bits = 0b0000001011011, .length = 13, .value = 1600 },
    .{ .bits = 0b0000001100100, .length = 13, .value = 1664 },
    .{ .bits = 0b0000001100101, .length = 13, .value = 1728 },
};

/// T.4's extended make-up codes, runs 1792 to 2560, both colours'; and the code that
/// enters uncompressed mode where a run's would begin.
const shared_codes = [_]Code{
    .{ .bits = 0b00000001000, .length = 11, .value = 1792 },
    .{ .bits = 0b00000001100, .length = 11, .value = 1856 },
    .{ .bits = 0b00000001101, .length = 11, .value = 1920 },
    .{ .bits = 0b000000010010, .length = 12, .value = 1984 },
    .{ .bits = 0b000000010011, .length = 12, .value = 2048 },
    .{ .bits = 0b000000010100, .length = 12, .value = 2112 },
    .{ .bits = 0b000000010101, .length = 12, .value = 2176 },
    .{ .bits = 0b000000010110, .length = 12, .value = 2240 },
    .{ .bits = 0b000000010111, .length = 12, .value = 2304 },
    .{ .bits = 0b000000011100, .length = 12, .value = 2368 },
    .{ .bits = 0b000000011101, .length = 12, .value = 2432 },
    .{ .bits = 0b000000011110, .length = 12, .value = 2496 },
    .{ .bits = 0b000000011111, .length = 12, .value = 2560 },
    .{ .bits = 0b000000001111, .length = 12, .value = uncompressed_value },
};

const white_table = table_of(&(white_terminating ++ white_makeup ++ shared_codes));
const black_table = table_of(&(black_terminating ++ black_makeup ++ shared_codes));

comptime {
    // Every run from 0 to 63 has a terminating code, and every multiple of 64 to 2560 a
    // make-up code, in each colour
    for ([_][]const Code{ &white_terminating, &black_terminating }) |codes| {
        for (codes, 0..) |code, run| assert(code.value == run);
    }
    for ([_][]const Code{ &white_makeup, &black_makeup }) |codes| {
        for (codes, 1..) |code, multiple| assert(code.value == multiple * makeup_step);
    }
    for (shared_codes[0 .. shared_codes.len - 1], 1..) |code, index| {
        assert(code.value == (white_makeup.len + index) * makeup_step);
    }
}

/// `data` decoded as `params` says into rows of bits, black 1, each a whole number of
/// bytes, as a PBM keeps them; the rows decoded counted in `rows`.
fn test_rows(data: []const u8, params: Params, out: []u8, rows: *u32) !void {
    assert(params.columns > 0);
    assert(out.len > 0);
    const alloc = std.testing.allocator;
    var decoder: Decoder = try .init(alloc, data, params);
    defer decoder.deinit(alloc);
    const row_bytes = (params.columns + 7) / 8;
    @memset(out, 0);
    rows.* = 0;
    while (decoder.next()) |changes| : (rows.* += 1) {
        if ((rows.* + 1) * row_bytes > out.len) return error.TestUnexpectedResult;
        const row = out[rows.* * row_bytes ..][0..row_bytes];
        var index: u32 = 0;
        while (index < changes.len) : (index += 2) {
            const end = if (index + 1 < changes.len) changes[index + 1] else params.columns;
            for (changes[index]..end) |x| row[x / 8] |= @as(u8, 0x80) >> @intCast(x % 8);
        }
    }
}

/// A PBM's width, height and rows.
// Assertions: it only reads a test's own file, which its test checks.
fn test_pbm(pbm: []const u8) !struct { u32, u32, []const u8 } {
    var lines = std.mem.splitScalar(u8, pbm, '\n');
    if (!std.mem.eql(u8, lines.next().?, "P4")) return error.TestUnexpectedResult;
    var size = std.mem.tokenizeScalar(u8, lines.next().?, ' ');
    const width = try std.fmt.parseInt(u32, size.next().?, 10);
    const height = try std.fmt.parseInt(u32, size.next().?, 10);
    return .{ width, height, lines.rest() };
}

/// The bytes of a string of 0s and 1s, the last byte filled with 0s.
fn test_bits(comptime text: []const u8) [(text.len + 7) / 8]u8 {
    var bytes: [(text.len + 7) / 8]u8 = @splat(0);
    for (text, 0..) |bit, index| {
        if (bit == '1') bytes[index / 8] |= @as(u8, 0x80) >> @intCast(index % 8);
    }
    return bytes;
}

test "libtiff's G4, G3 and G3 2-D pictures, EOLs filled or not, decode to their rows" {
    const pictures = [_]struct { []const u8, [5][]const u8 }{
        .{ @embedFile("testdata/ccitt/noise.pbm"), .{
            @embedFile("testdata/ccitt/noise.g4"),       @embedFile("testdata/ccitt/noise.g3"),
            @embedFile("testdata/ccitt/noise.g3fill"),   @embedFile("testdata/ccitt/noise.g32d"),
            @embedFile("testdata/ccitt/noise.g32dfill"),
        } },
        .{ @embedFile("testdata/ccitt/wide.pbm"), .{
            @embedFile("testdata/ccitt/wide.g4"),       @embedFile("testdata/ccitt/wide.g3"),
            @embedFile("testdata/ccitt/wide.g3fill"),   @embedFile("testdata/ccitt/wide.g32d"),
            @embedFile("testdata/ccitt/wide.g32dfill"),
        } },
        .{ @embedFile("testdata/ccitt/text.pbm"), .{
            @embedFile("testdata/ccitt/text.g4"),       @embedFile("testdata/ccitt/text.g3"),
            @embedFile("testdata/ccitt/text.g3fill"),   @embedFile("testdata/ccitt/text.g32d"),
            @embedFile("testdata/ccitt/text.g32dfill"),
        } },
    };
    // G3 rows as libtiff writes them have an EOL before each, a fill's 0s before it
    // ending it on a byte: read with and without EncodedByteAlign, which an EOL's fill
    // already meets
    const codings = [5]Coding{ .group_4, .one_dimensional, .one_dimensional, .mixed, .mixed };
    var out: [4096]u8 = undefined;
    for (pictures) |picture| {
        const width, const height, const expected = try test_pbm(picture[0]);
        for (picture[1], codings, 0..) |data, coding, index| {
            for ([_]bool{ false, true }) |aligned| {
                const params: Params = .{
                    .coding = coding,
                    .columns = width,
                    .end_of_line = coding != .group_4,
                    .encoded_byte_align = aligned and index % 2 == 0 and index > 0,
                };
                var rows: u32 = 0;
                try test_rows(data, params, &out, &rows);
                try std.testing.expectEqual(height, rows);
                try std.testing.expectEqualSlices(u8, expected, out[0..expected.len]);
            }
        }
    }
}

test "uncompressed mode, entered from one- and two-dimensional coding" {
    var out: [2]u8 = undefined;
    var rows: u32 = 0;
    // Its entrance; a black pixel; a white and a black; five whites; a white and the
    // exit, black next; then a black run of 1 (1-D) or V(0) to the row's end (2-D)
    const one_dimensional = test_bits("000000001111" ++ "1" ++ "01" ++ "000001" ++
        "00000001" ++ "1" ++ "010");
    try test_rows(&one_dimensional, .{ .columns = 10 }, &out, &rows);
    try std.testing.expectEqual(1, rows);
    try std.testing.expectEqualSlices(u8, &.{ 0b10100000, 0b01000000 }, &out);
    const two_dimensional = test_bits("0000001111" ++ "1" ++ "01" ++ "000001" ++
        "00000001" ++ "1" ++ "1");
    try test_rows(&two_dimensional, .{ .coding = .group_4, .columns = 10 }, &out, &rows);
    try std.testing.expectEqual(1, rows);
    try std.testing.expectEqualSlices(u8, &.{ 0b10100000, 0b01000000 }, &out);
}

test "a damaged row stands in as the one above, up to DamagedRowsBeforeError of them" {
    const eol = "000000000001";
    // White 8; a make-up of 64, past the row; white 0 then black 8; white 8
    const data = test_bits(eol ++ "10011" ++ eol ++ "11011" ++ eol ++ "00110101" ++
        "000101" ++ eol ++ "10011");
    var out: [4]u8 = undefined;
    var rows: u32 = 0;
    const tolerant: Params = .{ .columns = 8, .end_of_line = true, .damaged_rows_before_error = 1 };
    try test_rows(&data, tolerant, &out, &rows);
    try std.testing.expectEqual(4, rows);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0xff, 0 }, &out);
    // None tolerated: the rows before it are all there are
    var strict = tolerant;
    strict.damaged_rows_before_error = 0;
    try test_rows(&data, strict, &out, &rows);
    try std.testing.expectEqual(1, rows);
    // Without EOLs no row's end can be found
    var without = tolerant;
    without.end_of_line = false;
    try test_rows(&data, without, &out, &rows);
    try std.testing.expectEqual(1, rows);
}

test "rows begun on a byte, an end of block, /Rows and mixed rows' tags" {
    var out: [4]u8 = undefined;
    var rows: u32 = 0;
    // G4: H white 3 black 2, V(0); then V(0) three times, each row on a byte
    const aligned = test_bits("001" ++ "1000" ++ "11" ++ "1" ++ "000000" ++ "111");
    const g4: Params = .{ .coding = .group_4, .columns = 8, .encoded_byte_align = true };
    try test_rows(&aligned, g4, &out, &rows);
    try std.testing.expectEqual(2, rows);
    try std.testing.expectEqualSlices(u8, &.{ 0b00011000, 0b00011000 }, out[0..2]);
    // EOFB ends the rows, whatever comes after
    const eol = "000000000001";
    const eofb = test_bits("001" ++ "1000" ++ "11" ++ "1" ++ eol ++ eol ++ "111");
    try test_rows(&eofb, .{ .coding = .group_4, .columns = 8 }, &out, &rows);
    try std.testing.expectEqual(1, rows);
    // Without an end of block, /Rows ends them; with one, /Rows is passed over
    const three = test_bits("001" ++ "1000" ++ "11" ++ "1" ++ "111" ++ "111");
    const counted: Params = .{ .coding = .group_4, .columns = 8, .rows = 2, .end_of_block = false };
    try test_rows(&three, counted, &out, &rows);
    try std.testing.expectEqual(2, rows);
    var blocked = counted;
    blocked.end_of_block = true;
    try test_rows(&three, blocked, &out, &rows);
    try std.testing.expectEqual(3, rows);
    // Mixed: a 1-D row (tag 1: white 3, black 2, white 3), a 2-D one (tag 0: V(0) x3)
    const mixed = test_bits("1" ++ "1000" ++ "11" ++ "1000" ++ "0" ++ "111");
    try test_rows(&mixed, .{ .coding = .mixed, .columns = 8 }, &out, &rows);
    try std.testing.expectEqual(2, rows);
    try std.testing.expectEqualSlices(u8, &.{ 0b00011000, 0b00011000 }, out[0..2]);
}

test "the parameters a /DecodeParms names, and a width no row may have refused" {
    const entries = [_]object.Entry{
        .{ .key = "K", .value = .{ .integer = -1 } },
        .{ .key = "Columns", .value = .{ .integer = 2550 } },
        .{ .key = "BlackIs1", .value = .{ .boolean = true } },
        .{ .key = "Rows", .value = .{ .integer = -3 } }, // Not a count: its default
    };
    const params = Params.of(.{ .dict = .{ .entries = &entries } }).?;
    try std.testing.expectEqual(Coding.group_4, params.coding);
    try std.testing.expectEqual(2550, params.columns);
    try std.testing.expect(params.black_is_1);
    try std.testing.expectEqual(0, params.rows);
    try std.testing.expect(params.end_of_block);
    try std.testing.expectEqual(columns_default, Params.of(null).?.columns);
    const wide = [_]object.Entry{.{ .key = "Columns", .value = .{ .integer = columns_max + 1 } }};
    try std.testing.expect(Params.of(.{ .dict = .{ .entries = &wide } }) == null);
}
