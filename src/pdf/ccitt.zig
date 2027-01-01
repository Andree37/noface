//! CCITT facsimile data (ISO 32000-1, 7.4.6, the CCITTFaxDecode filter): bilevel rows
//! coded by ITU-T T.4 (Group 3, one-dimensional or mixed with two-dimensional) or T.6
//! (Group 4), decoded a row at a time into its changing elements: where its colour turns,
//! from white, the colour a row starts in.
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");
const lexer = @import("lexer.zig");
const bits_mod = @import("bits.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const Object = object.Object;
const Bits = bits_mod.Bits;

/// The widest row decoded, past any sheet's as scanned.
pub const columns_max = 1 << 16;

comptime {
    const a0_width_mm = 841;
    const scan_dots_per_inch = 1200;
    const inch_tenths_of_mm = 254;
    assert(columns_max > a0_width_mm * 10 * scan_dots_per_inch / inch_tenths_of_mm);
}

/// The width of a fax's rows (table 11), A4 at 8 dots a mm: that of rows given none.
const columns_default = 1728;
/// The most rows `/Rows` and `/DamagedRowsBeforeError` are read as, past any picture's.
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
const eol_end_bits = 1;
/// The EOLs in a row that end the data: T.6's EOFB, and the first of the six in T.4's RTC.
const block_end_eols = 2;
/// A make-up code's run is a multiple of this (T.4, one-dimensional coding).
const makeup_step = 64;
/// The longest code a run is read with: T.4's black make-up codes.
const code_bits_most = 13;
/// The changing elements at the width put after each row's own, for `b1` and `b2` to be
/// found among (T.4, two-dimensional coding).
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

    /// The memory `init` takes for rows of `columns`: two rows' changing elements and
    /// sentinels, in one block.
    pub fn memory_bytes(columns: u32) u64 {
        assert(columns >= 1);
        return 2 * (@as(u64, columns) + sentinels) * @sizeOf(u32);
    }

    /// A decoder of `data` as `params` says, the row above its first white (T.4,
    /// two-dimensional coding).
    pub fn init(alloc: std.mem.Allocator, data: []const u8, params: Params) !Decoder {
        assert(params.columns >= 1);
        assert(params.columns <= columns_max);
        const room = params.columns + sentinels;
        const rows = try alloc.alloc(u32, 2 * room);
        assert(rows.len * @sizeOf(u32) == memory_bytes(params.columns));
        var decoder: Decoder = .{
            .params = params,
            .bits = .{ .data = data },
            .reference = .{ .changes = rows[0..room], .columns = params.columns },
            .coding = .{ .changes = rows[room..], .columns = params.columns },
        };
        decoder.reference.at = params.columns;
        decoder.reference.finish();
        return decoder;
    }

    /// Its rows' room given back: one block, whichever row is first in it.
    pub fn deinit(decoder: *Decoder, alloc: std.mem.Allocator) void {
        const room = decoder.coding.changes.len;
        assert(decoder.reference.changes.len == room);
        assert(room == decoder.params.columns + sentinels);
        const reference = decoder.reference.changes.ptr;
        const coding = decoder.coding.changes.ptr;
        const start = if (@intFromPtr(reference) < @intFromPtr(coding)) reference else coding;
        alloc.free(start[0 .. 2 * room]);
    }

    /// The bytes read so far, the last begun among them.
    pub fn bytes_read(decoder: *const Decoder) u64 {
        const read = div_ceil(u64, decoder.bits.at, 8);
        assert(decoder.bits.data.len <= std.math.maxInt(u32));
        return @min(read, decoder.bits.data.len);
    }

    /// The next row's changing elements, borrowed until the next call: null past the last
    /// row, or once damage isn't stood in for.
    pub fn next(decoder: *Decoder) ?[]const u32 {
        assert(decoder.reference.at == decoder.params.columns);
        if (decoder.ended) return null;
        const params = decoder.params;
        if (!params.end_of_block and params.rows > 0 and decoder.rows_done >= params.rows) {
            decoder.ended = true;
            return null;
        }
        decoder.codes += 1;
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

    /// A damaged row, stood in for as table 11 says (`DamagedRowsBeforeError`): by the row
    /// above, or a white one below another damaged. Null when it ends the rows.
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
                assert(bits.at + eol_zeros < bits.total());
                return true;
            }
            run = if (one) 0 else run + 1;
        }
        assert(at == bits.total());
        return false;
    }

    /// What begins a row read, and how the row is coded: fill and an EOL, or 0s to a byte
    /// boundary, then a mixed row's tag bit. Null at the end of the data or its block.
    fn begun(decoder: *Decoder) ?Kind {
        assert(!decoder.ended);
        const bits = &decoder.bits;
        const eols = decoder.eols_read();
        if (eols.count == block_end_eols) return null;
        if (eols.count == 0 and decoder.params.encoded_byte_align) bits.align_byte();
        if (bits.at >= bits.total()) return null;
        const tag = eols.tag;
        return switch (decoder.params.coding) {
            .group_4 => .two_dimensional,
            .one_dimensional => .one_dimensional,
            .mixed => if ((tag orelse bits.read_bit()) == 1) .one_dimensional else .two_dimensional,
        };
    }

    /// The EOLs read before a row, and the tag bit after the last of a mixed row's.
    const Eols = struct { count: u32 = 0, tag: ?u1 = null };

    /// The EOLs next in the data, the fill before each with it, read up to a block's end.
    fn eols_read(decoder: *Decoder) Eols {
        const bits = &decoder.bits;
        const start = bits.at;
        var eols: Eols = .{};
        for (0..block_end_eols) |_| {
            const zeros = bits.zeros(bits.total());
            if (zeros < eol_zeros or bits.at + zeros >= bits.total()) break;
            bits.at += zeros + eol_end_bits;
            assert(bits.at <= bits.total());
            eols.count += 1;
            if (decoder.params.coding == .mixed) eols.tag = bits.read_bit();
        }
        assert(eols.count > 0 or bits.at == start);
        return eols;
    }

    /// Ends the rows where they are, an end of block read when it's next in the data, which
    /// is left at the last row's end when it isn't.
    pub fn end_rows(decoder: *Decoder) void {
        assert(decoder.params.end_of_block);
        const rows_end = decoder.bits.at;
        const block_ends = !decoder.ended and decoder.eols_read().count == block_end_eols;
        if (!block_ends) decoder.bits.at = rows_end;
        decoder.ended = true;
        assert(decoder.bits.at >= rows_end);
    }

    /// A row coded by its runs, white first, each of make-up codes and a terminating code
    /// in its colour (T.4, one-dimensional coding), or uncompressed for a while.
    fn row_one_dimensional(decoder: *Decoder) Damage!void {
        const line = &decoder.coding;
        assert(line.at == 0);
        assert(line.count == 0);
        var colour: Colour = .white;
        const first_run_of_none = 1;
        const runs_max = line.columns + first_run_of_none;
        for (0..runs_max + 1) |_| {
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
    /// code places the changing element after `a0`, until that reaches the row's end.
    fn row_two_dimensional(decoder: *Decoder) Damage!void {
        const line = &decoder.coding;
        assert(line.at == 0);
        assert(line.count == 0);
        const columns = line.columns;
        const before_row: i64 = -1;
        var a0 = before_row;
        var colour: Colour = .white;
        var b_index: u32 = 0;
        const modes_max = columns + 1;
        for (0..modes_max + 1) |_| {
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
            const placed = a0 > before;
            if (!placed) return error.Damaged;
            assert(line.at == @max(a0, 0));
        } else unreachable;
    }

    const Mode = union(enum) { pass, horizontal, vertical: i8, uncompressed };

    /// The next mode code (T.4, two-dimensional coding), told by its 0s first, then, a
    /// vertical one, by the bit after its 1: right or left.
    fn mode_code(decoder: *Decoder) Damage!Mode {
        assert(decoder.coding.at < decoder.coding.columns);
        const bits = &decoder.bits;
        const code: u7 = @intCast(bits.peek(mode_bits_most));
        const zeros = @clz(code);
        decoder.codes += 1;
        switch (zeros) {
            0 => {
                bits.skip(1);
                return .{ .vertical = 0 };
            },
            2, 3 => {
                bits.skip(zeros + 1);
                return if (zeros == 2) .horizontal else .pass;
            },
            1, 4, 5 => {
                const length = zeros + 2;
                assert(length <= mode_bits_most);
                const right = code >> @intCast(mode_bits_most - length) & 1 == 1;
                const distance: i8 = if (zeros == 1) 1 else @intCast(zeros - 2);
                bits.skip(length);
                return .{ .vertical = if (right) distance else -distance };
            },
            6 => {
                bits.skip(mode_bits_most);
                const extension: u3 = @intCast(bits.peek(3));
                bits.skip(3);
                return if (extension == uncompressed_extension) .uncompressed else error.Damaged;
            },
            7 => return error.Damaged,
        }
    }

    /// A run in `colour` read whole (make-up codes and a terminating code), its length.
    fn run_length(decoder: *Decoder, colour: Colour) Damage!u32 {
        return switch (try decoder.run_code(colour)) {
            .run => |length| length,
            .uncompressed => error.Damaged,
        };
    }

    const Run = union(enum) { run: u32, uncompressed };

    /// A run in `colour`, its make-up codes and its terminating code (T.4, one-dimensional
    /// coding), or the code that enters uncompressed mode in its place.
    fn run_code(decoder: *Decoder, colour: Colour) Damage!Run {
        const table = switch (colour) {
            .white => &white_table,
            .black => &black_table,
        };
        assert(decoder.coding.at < decoder.coding.columns);
        var length: u32 = 0;
        const makeups_max = decoder.coding.columns / makeup_step + 1;
        for (0..makeups_max + 1) |turn| {
            const entry = table[decoder.bits.peek(code_bits_most)];
            const is_code = entry.length > 0;
            if (!is_code) return error.Damaged;
            decoder.bits.skip(entry.length);
            decoder.codes += 1;
            if (entry.value == uncompressed_value) {
                return if (turn == 0) .uncompressed else error.Damaged;
            }
            length += entry.value;
            assert(length % makeup_step == entry.value % makeup_step);
            if (entry.value < makeup_step) return .{ .run = length };
            if (length > decoder.coding.columns) return error.Damaged;
        }
        return error.Damaged;
    }

    /// Pixels coded uncompressed (T.4's uncompressed mode), to the exit code that ends
    /// them: the colour the coding goes on in.
    fn uncompressed(decoder: *Decoder) Damage!Colour {
        const line = &decoder.coding;
        const bits = &decoder.bits;
        assert(line.at < line.columns);
        const codes_max = line.columns + 1;
        for (0..codes_max + 1) |_| {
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

/// The longest mode codes: VR(3), VL(3), and the extension's before its own three bits.
const mode_bits_most = 7;
/// The extension that is uncompressed mode, the one T.4 defines.
const uncompressed_extension = 0b111;
/// In uncompressed mode, the 0s of the code that is five white pixels and no black one,
/// of the shortest exit code, and of the longest: each 0 past that is a white pixel.
const whites_only_zeros = 5;
const exit_zeros_least = 6;
const exit_zeros_most = 10;

/// The reference line's `b1`, the first changing element right of `a0` that turns to the
/// colour other than `a0`'s, and `b2`, the next (T.4), looked for from `index` on.
fn b_elements(reference: *const Line, index: *u32, a0: i64, colour: Colour) [2]u32 {
    const changes = reference.changes;
    assert(a0 < reference.columns);
    var at = index.*;
    while (at > 0 and changes[at - 1] > a0) at -= 1;
    while (changes[at] <= a0) at += 1;
    const turns_to: Colour = if (at % 2 == 0) .black else .white;
    if (turns_to == colour) at += 1;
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
/// entry at every index its bits begin.
fn table_of(comptime codes: []const Code) [1 << code_bits_most]Entry {
    @setEvalBranchQuota(1 << 16);
    var table: [1 << code_bits_most]Entry = @splat(.{ .value = 0, .length = 0 });
    for (codes) |code| {
        assert(code.length >= 2);
        assert(code.length <= code_bits_most);
        const shift = code_bits_most - code.length;
        const first = @as(u32, code.bits) << shift;
        for (first..first + (1 << shift)) |index| {
            const prefix_free = table[index].length == 0;
            assert(prefix_free);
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
    for ([_][]const Code{ &white_terminating, &black_terminating }) |codes| {
        assert(codes.len == makeup_step);
        for (codes, 0..) |code, run| assert(code.value == run);
    }
    for ([_][]const Code{ &white_makeup, &black_makeup }) |codes| {
        for (codes, 1..) |code, multiple| assert(code.value == multiple * makeup_step);
    }
    for (shared_codes[0 .. shared_codes.len - 1], 1..) |code, index| {
        assert(code.value == (white_makeup.len + index) * makeup_step);
    }
}

/// `data` decoded as `params` says into rows of bits, as a PBM keeps them: black 1, each
/// a whole number of bytes. The rows decoded are counted in `rows`.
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

test "libtiff's G4, G3 and G3 2-D pictures, EOLs filled to a byte or not, decode to their rows" {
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
    const codings = [5]Coding{ .group_4, .one_dimensional, .one_dimensional, .mixed, .mixed };
    const filled = [5]bool{ false, false, true, false, true };
    var out: [4096]u8 = undefined;
    for (pictures) |picture| {
        const width, const height, const expected = try test_pbm(picture[0]);
        for (picture[1], codings, filled) |data, coding, on_byte| {
            for ([_]bool{ false, true }) |aligned| {
                const params: Params = .{
                    .coding = coding,
                    .columns = width,
                    .end_of_line = coding != .group_4,
                    .encoded_byte_align = aligned and on_byte,
                };
                var rows: u32 = 0;
                try test_rows(data, params, &out, &rows);
                try std.testing.expectEqual(height, rows);
                try std.testing.expectEqualSlices(u8, expected, out[0..expected.len]);
            }
        }
    }
}

/// The codes the tests write rows with, as T.4 and T.6 name them.
const test_code = struct {
    const eol = "000000000001";
    const white_0 = "00110101";
    const white_3 = "1000";
    const white_8 = "10011";
    const white_64 = "11011";
    const black_0 = "0000110111";
    const black_1 = "010";
    const black_2 = "11";
    const black_8 = "000101";
    const pass = "0001";
    const horizontal = "001";
    const vertical = "1";
    const vertical_right_1 = "011";
    const vertical_left_1 = "010";
    const vertical_right_2 = "000011";
    const vertical_left_2 = "000010";
    const vertical_right_3 = "0000011";
    const vertical_left_3 = "0000010";
    const extension = "0000001";
    const enter_uncompressed_from_run = "000000001111";
    const enter_uncompressed_from_mode = extension ++ "111";
};
/// A Group 4 row of 8 pixels below a white one: 3 white, 2 black, 3 white.
const test_two_black = test_code.horizontal ++ test_code.white_3 ++ test_code.black_2 ++
    test_code.vertical;
/// A Group 4 row the same as the one above, which turns twice.
const test_same_row = test_code.vertical ++ test_code.vertical ++ test_code.vertical;

test "each two-dimensional mode code is told from the others, and read whole" {
    const modes = .{
        .{ test_code.vertical, Decoder.Mode{ .vertical = 0 } },
        .{ test_code.vertical_right_1, Decoder.Mode{ .vertical = 1 } },
        .{ test_code.vertical_left_1, Decoder.Mode{ .vertical = -1 } },
        .{ test_code.vertical_right_2, Decoder.Mode{ .vertical = 2 } },
        .{ test_code.vertical_left_2, Decoder.Mode{ .vertical = -2 } },
        .{ test_code.vertical_right_3, Decoder.Mode{ .vertical = 3 } },
        .{ test_code.vertical_left_3, Decoder.Mode{ .vertical = -3 } },
        .{ test_code.horizontal, Decoder.Mode.horizontal },
        .{ test_code.pass, Decoder.Mode.pass },
        .{ test_code.enter_uncompressed_from_mode, Decoder.Mode.uncompressed },
    };
    inline for (modes) |mode| {
        const data = test_bits(mode[0]);
        var decoder: Decoder = try .init(std.testing.allocator, &data, .{ .columns = 8 });
        defer decoder.deinit(std.testing.allocator);
        try std.testing.expectEqual(mode[1], try decoder.mode_code());
        try std.testing.expectEqual(mode[0].len, decoder.bits.at);
    }
}

test "damaged rows: codes that place no pixel, an EOL inside, an unknown extension" {
    const columns = 8;
    const run_codes_of_none = test_code.white_0 ++ test_code.black_0;
    const one_dimensional = [_][]const u8{
        &test_bits(run_codes_of_none ++ run_codes_of_none ++ run_codes_of_none ++
            run_codes_of_none ++ run_codes_of_none ++ run_codes_of_none ++ test_code.white_8),
        &test_bits(test_code.white_3 ++ test_code.eol ++ test_code.white_8),
        &test_bits(test_code.white_3 ++ test_code.enter_uncompressed_from_run ++
            "00000000000" ++ "1"),
    };
    const two_dimensional = [_][]const u8{
        &test_bits(test_code.horizontal ++ run_codes_of_none ++ test_code.horizontal ++
            run_codes_of_none ++ test_code.vertical),
        &test_bits(test_code.horizontal ++ test_code.white_3 ++ test_code.black_0 ++
            test_code.eol ++ test_code.vertical),
        &test_bits(test_code.extension ++ "110" ++ test_code.vertical),
        &test_bits(test_code.vertical_left_1 ++ test_code.vertical_left_1 ++
            test_code.vertical_right_1 ++ test_code.vertical),
    };
    var out: [4]u8 = undefined;
    var rows: u32 = 0;
    for (one_dimensional) |data| {
        try test_rows(data, .{ .columns = columns }, &out, &rows);
        try std.testing.expectEqual(0, rows);
    }
    for (two_dimensional) |data| {
        try test_rows(data, .{ .coding = .group_4, .columns = columns }, &out, &rows);
        try std.testing.expectEqual(0, rows);
    }
}

test "uncompressed mode, entered from one- and two-dimensional coding" {
    const black = "1";
    const white_black = "01";
    const five_whites = "000001";
    const white_then_exit_to_black = "0000000" ++ "1" ++ "1";
    const pixels = black ++ white_black ++ five_whites ++ white_then_exit_to_black;
    var out: [2]u8 = undefined;
    var rows: u32 = 0;
    const one_dimensional =
        test_bits(test_code.enter_uncompressed_from_run ++ pixels ++ test_code.black_1);
    try test_rows(&one_dimensional, .{ .columns = 10 }, &out, &rows);
    try std.testing.expectEqual(1, rows);
    try std.testing.expectEqualSlices(u8, &.{ 0b10100000, 0b01000000 }, &out);
    const two_dimensional =
        test_bits(test_code.enter_uncompressed_from_mode ++ pixels ++ test_code.vertical);
    try test_rows(&two_dimensional, .{ .coding = .group_4, .columns = 10 }, &out, &rows);
    try std.testing.expectEqual(1, rows);
    try std.testing.expectEqualSlices(u8, &.{ 0b10100000, 0b01000000 }, &out);
}

/// Four rows of 8 pixels behind EOLs, the second's run longer than a row.
const test_second_row_damaged = test_bits(test_code.eol ++ test_code.white_8 ++
    test_code.eol ++ test_code.white_64 ++
    test_code.eol ++ test_code.white_0 ++ test_code.black_8 ++
    test_code.eol ++ test_code.white_8);
const test_one_damaged_row_tolerated: Params = .{
    .columns = 8,
    .end_of_line = true,
    .damaged_rows_before_error = 1,
};

test "a damaged row stands in as the one above, up to DamagedRowsBeforeError of them" {
    var out: [4]u8 = undefined;
    var rows: u32 = 0;
    const tolerant = test_one_damaged_row_tolerated;
    try test_rows(&test_second_row_damaged, tolerant, &out, &rows);
    try std.testing.expectEqual(4, rows);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0xff, 0 }, &out);
    var strict = tolerant;
    strict.damaged_rows_before_error = 0;
    try test_rows(&test_second_row_damaged, strict, &out, &rows);
    try std.testing.expectEqual(1, rows);
}

test "a damaged row below another stands in as a white one" {
    const data = test_bits(test_code.eol ++ test_code.white_0 ++ test_code.black_8 ++
        test_code.eol ++ test_code.white_64 ++ test_code.eol ++ test_code.white_64 ++
        test_code.eol ++ test_code.white_8);
    var out: [4]u8 = undefined;
    var rows: u32 = 0;
    var params = test_one_damaged_row_tolerated;
    params.damaged_rows_before_error = 2;
    try test_rows(&data, params, &out, &rows);
    try std.testing.expectEqual(4, rows);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 0, 0 }, &out);
}

test "a damaged row without EOLs, past which no next can be found, ends the rows" {
    var out: [4]u8 = undefined;
    var rows: u32 = 0;
    var params = test_one_damaged_row_tolerated;
    params.end_of_line = false;
    try test_rows(&test_second_row_damaged, params, &out, &rows);
    try std.testing.expectEqual(1, rows);
}

test "rows begun on a byte are read past the 0s before it" {
    var out: [4]u8 = undefined;
    var rows: u32 = 0;
    const to_a_byte = "000000";
    const data = test_bits(test_two_black ++ to_a_byte ++ test_same_row);
    const params: Params = .{ .coding = .group_4, .columns = 8, .encoded_byte_align = true };
    try test_rows(&data, params, &out, &rows);
    try std.testing.expectEqual(2, rows);
    try std.testing.expectEqualSlices(u8, &.{ 0b00011000, 0b00011000 }, out[0..2]);
}

test "an end of block ends the rows, whatever comes after" {
    var out: [4]u8 = undefined;
    var rows: u32 = 0;
    const data = test_bits(test_two_black ++ test_code.eol ++ test_code.eol ++ test_same_row);
    try test_rows(&data, .{ .coding = .group_4, .columns = 8 }, &out, &rows);
    try std.testing.expectEqual(1, rows);
}

test "/Rows ends the rows when no end of block is expected, and is passed over when one is" {
    var out: [4]u8 = undefined;
    var rows: u32 = 0;
    const three_rows = test_bits(test_two_black ++ test_same_row ++ test_same_row);
    var params: Params = .{ .coding = .group_4, .columns = 8, .rows = 2, .end_of_block = false };
    try test_rows(&three_rows, params, &out, &rows);
    try std.testing.expectEqual(2, rows);
    params.end_of_block = true;
    try test_rows(&three_rows, params, &out, &rows);
    try std.testing.expectEqual(3, rows);
}

test "a mixed row's tag bit says how it's coded" {
    var out: [4]u8 = undefined;
    var rows: u32 = 0;
    const one_dimensional_tag = "1";
    const two_dimensional_tag = "0";
    const data = test_bits(one_dimensional_tag ++ test_code.white_3 ++ test_code.black_2 ++
        test_code.white_3 ++ two_dimensional_tag ++ test_same_row);
    try test_rows(&data, .{ .coding = .mixed, .columns = 8 }, &out, &rows);
    try std.testing.expectEqual(2, rows);
    try std.testing.expectEqualSlices(u8, &.{ 0b00011000, 0b00011000 }, out[0..2]);
}

test "the parameters a /DecodeParms names, one of no count its default, a width no row has none" {
    const entries = [_]object.Entry{
        .{ .key = "K", .value = .{ .integer = -1 } },
        .{ .key = "Columns", .value = .{ .integer = 2550 } },
        .{ .key = "BlackIs1", .value = .{ .boolean = true } },
        .{ .key = "Rows", .value = .{ .integer = -3 } },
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
