//! A PDF stream's filters (ISO 32000-1, 7.4): what its bytes are undone through to the
//! data they carry, no more of it than its caller's `size_max`. The general ones are here:
//! Flate and LZW with their predictors, the two ASCII ones and run length. The picture
//! codecs (`Codec`) are left for the picture decoders, which take their bytes as they are.
const std = @import("std");
const assert = std.debug.assert;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const postscript = @import("../base/postscript.zig");
const object = @import("object.zig");
const hex = @import("hex.zig");
const base_inflate = @import("../base/inflate.zig");
const png_filter = @import("../base/png_filter.zig");
const test_files = @import("test_files.zig");
const Bits = @import("bits.zig").Bits;

pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

pub const Filter = enum {
    flate,
    lzw,
    ascii_hex,
    ascii85,
    run_length,
    /// Left as they are, for the picture decoders.
    dct,
    jpx,
    ccitt,
    jbig2,

    /// The filter a name gives, in full or as inline images abbreviate it (8.9.7): null for
    /// `/Crypt`, which the document undoes before any filter (document.zig `filter_chain`).
    pub fn of_name(name: []const u8) ?Filter {
        const names = [_]struct { []const u8, Filter }{
            .{ "FlateDecode", .flate },          .{ "Fl", .flate },
            .{ "LZWDecode", .lzw },              .{ "LZW", .lzw },
            .{ "ASCIIHexDecode", .ascii_hex },   .{ "AHx", .ascii_hex },
            .{ "ASCII85Decode", .ascii85 },      .{ "A85", .ascii85 },
            .{ "RunLengthDecode", .run_length }, .{ "RL", .run_length },
            .{ "DCTDecode", .dct },              .{ "DCT", .dct },
            .{ "JPXDecode", .jpx },              .{ "CCITTFaxDecode", .ccitt },
            .{ "CCF", .ccitt },                  .{ "JBIG2Decode", .jbig2 },
        };
        const without_short_name = [_]Filter{ .jpx, .jbig2 };
        const filter_count = @typeInfo(Filter).@"enum".field_names.len;
        comptime assert(names.len == 2 * filter_count - without_short_name.len);
        for (names) |entry| {
            assert(entry[0].len > 0);
            if (std.mem.eql(u8, entry[0], name)) return entry[1];
        }
        return null;
    }

    /// The picture codec it is, whose bytes go to a picture decoder as they are; null
    /// for a filter undone here.
    pub fn codec(filter: Filter) ?Codec {
        return switch (filter) {
            .dct => .dct,
            .jpx => .jpx,
            .ccitt => .ccitt,
            .jbig2 => .jbig2,
            .flate, .lzw, .ascii_hex, .ascii85, .run_length => null,
        };
    }
};

/// A picture codec (8.9.5): a filter whose bytes are left as they are, for a picture
/// decoder.
pub const Codec = enum { dct, jpx, ccitt, jbig2 };

/// A Flate or LZW stream's predictor and the rows it works on (7.4.4.4).
pub const Params = struct {
    predictor: u32 = 1,
    colors: u32 = 1,
    bits: u32 = 8,
    columns: u32 = 1,
    /// LZW's alone (table 8).
    early_change: u32 = 1,

    /// The parameters a `/DecodeParms` dictionary gives, defaults where it gives none.
    pub fn of(given: ?object.Object) Params {
        var params: Params = .{};
        const decode_parms = (given orelse return params);
        if (decode_parms != .dict) return params;
        const fields = .{
            .{ "Predictor", "predictor" },      .{ "Colors", "colors" },
            .{ "BitsPerComponent", "bits" },    .{ "Columns", "columns" },
            .{ "EarlyChange", "early_change" },
        };
        inline for (fields) |field| {
            if (decode_parms.dict.get(field[0])) |value| {
                if (value.int_in(u32, .{ .min = 0, .max = param_max })) |number| {
                    @field(params, field[1]) = number;
                }
            }
        }
        assert(params.predictor <= param_max);
        assert(params.columns <= param_max);
        return params;
    }
};

/// The most any of `Params` is taken as: past any real row's.
const param_max = 1 << 20;

/// What a Flate stream read as it's undone (`Streamed`) is inflated through, its history
/// (RFC 1951, 3.2.5) and what it makes after: the caller's, for one stream after another.
pub const Window = base_inflate.Window;

/// The most a predictor's row may hold.
const row_bytes_max = 1 << 20;
/// The most colour components a predictor's pixel is read with (`/Colors`): DeviceN's
/// (annex C, table C.1).
const colors_max = 32;

/// `data` undone through `filter` into `alloc`, no more than `size_max` bytes; the work it
/// took, whether it decodes or fails, added to `made_bytes` (document.zig `bytes_decoded`).
pub fn decode(
    alloc: std.mem.Allocator,
    data: []const u8,
    filter: Filter,
    params: Params,
    size_max: u32,
    made_bytes: *u64,
) Error![]u8 {
    assert(size_max > 0);
    assert(filter.codec() == null);
    const made_before = made_bytes.*;
    defer assert(made_bytes.* >= made_before);
    const out = switch (filter) {
        .flate => try predicted(try inflate(alloc, data, size_max, made_bytes), params),
        .lzw => try predicted(try lzw(alloc, data, params, size_max, made_bytes), params),
        .ascii_hex => try ascii_hex(alloc, data, size_max, made_bytes),
        .ascii85 => try ascii85(alloc, data, size_max, made_bytes),
        .run_length => try run_length(alloc, data, size_max, made_bytes),
        .dct, .jpx, .ccitt, .jbig2 => unreachable,
    };
    if (out.len > size_max) return error.TooLarge;
    return out;
}

/// The Flate stream's bytes, zlib-wrapped as PDFs keep them, up to any damage; none for
/// one without a zlib header. `made_bytes` counts those it reads and those it makes.
fn inflate(
    alloc: std.mem.Allocator,
    data: []const u8,
    size_max: u32,
    made_bytes: *u64,
) Error![]u8 {
    assert(size_max > 0);
    assert(data.len <= std.math.maxInt(u32));
    var inflater: base_inflate.Inflater = .init(base_inflate.zlib_body(data) orelse &.{}, null);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    made_bytes.* += data.len;
    while (inflater.status() == .going) {
        if (out.items.len == out.capacity) {
            if (out.items.len == size_max) return error.TooLarge;
            try grown(alloc, &out, size_max);
        }
        const before = out.items.len;
        const room = out.allocatedSlice()[0..@min(out.capacity, size_max)];
        out.items.len = inflater.inflate(room, @intCast(before));
        made_bytes.* += out.items.len - before;
        if (inflater.status() == .going) assert(out.items.len > before);
    }
    assert(out.items.len <= size_max);
    return kept(alloc, &out);
}

/// Room in `out` past its own, `size_max` at most: twice what it holds, from a window's
/// worth, or a window's worth more when memory can't give that.
fn grown(alloc: std.mem.Allocator, out: *std.ArrayList(u8), size_max: u32) Error!void {
    assert(out.items.len == out.capacity);
    assert(out.capacity < size_max);
    const doubled = @min(@max(base_inflate.window_len, 2 * out.capacity), size_max);
    const more = @min(out.capacity + base_inflate.window_len, size_max);
    out.ensureTotalCapacityPrecise(alloc, doubled) catch |err| switch (err) {
        error.OutOfMemory => try out.ensureTotalCapacityPrecise(alloc, more),
    };
    assert(out.capacity > out.items.len);
}

/// What `out` was grown to hold, at its length: the room it was grown past that given
/// back.
fn kept(alloc: std.mem.Allocator, out: *std.ArrayList(u8)) Error![]u8 {
    const length = out.items.len;
    const bytes = try out.toOwnedSlice(alloc);
    assert(bytes.len == length);
    assert(out.capacity == 0);
    return bytes;
}

/// A stream's data undone through its last filter as it's read (`read`): the bytes
/// `decode` makes of it whole, a piece at a time. Made where it stays (`begin`).
pub const Streamed = struct {
    source: Source,
    /// Its predictor's rows, null for none.
    rows: ?PredictedRows,
    /// The bytes made so far are added here as they're given (document.zig
    /// `bytes_decoded`).
    made_bytes: *u64,

    /// What each filter it undoes holds between reads.
    const Source = union(enum) {
        /// Its inflating, its input in it.
        flate: base_inflate.Stream,
        /// Its codes, its last code's string, and how much of that is given.
        lzw: struct { codes: LzwCodes, string: [lzw_string_max]u8, length: u32, given: u32 },
        /// Its runs, the run under way, and how much of that is given.
        run_length: struct { runs: Runs, run: ?Run, given: u32 },
    };

    /// Whether `filter` is undone as it's read: the ones whose data grows as it's undone.
    pub fn streams(filter: Filter) bool {
        return switch (filter) {
            .flate, .lzw, .run_length => true,
            .ascii_hex, .ascii85, .dct, .jpx, .ccitt, .jbig2 => false,
        };
    }

    /// `data` to be undone through `filter`, Flate's inflating through `window`, which it
    /// holds until it's done, and its predictor's rows, if it takes any, in `alloc`.
    pub fn begin(
        streamed: *Streamed,
        alloc: std.mem.Allocator,
        data: []const u8,
        filter: Filter,
        params: Params,
        window: *Window,
        made_bytes: *u64,
    ) Error!void {
        assert(data.len <= std.math.maxInt(u32));
        assert(streams(filter));
        streamed.* = .{ .source = undefined, .rows = null, .made_bytes = made_bytes };
        switch (filter) {
            .flate => {
                const body = base_inflate.zlib_body(data) orelse &.{};
                streamed.source = .{ .flate = .init(window, body, null) };
                made_bytes.* += data.len;
            },
            .lzw => streamed.source = .{ .lzw = .{
                .codes = .of(data, params),
                .string = undefined,
                .length = 0,
                .given = 0,
            } },
            .run_length => {
                const runs: Runs = .{ .data = data };
                streamed.source = .{ .run_length = .{ .runs = runs, .run = null, .given = 0 } };
                return;
            },
            .ascii_hex, .ascii85, .dct, .jpx, .ccitt, .jbig2 => unreachable,
        }
        const predictor = try predictor_of(params) orelse return;
        streamed.rows = try .init(alloc, predictor);
    }

    /// The rows' room given back to `alloc`, as `begin` took it.
    pub fn deinit(streamed: *Streamed, alloc: std.mem.Allocator) void {
        if (streamed.rows) |*rows| rows.deinit(alloc);
        streamed.rows = null;
    }

    /// The next bytes into `out`: all of it, or fewer at the data's end.
    pub fn read(streamed: *Streamed, out: []u8) Error!u32 {
        const made_before = streamed.made_bytes.*;
        var given: u32 = 0;
        while (given < out.len) {
            const more = if (streamed.rows) |*rows|
                try streamed.predicted(rows, out[given..])
            else
                try streamed.undone(out[given..]);
            if (more == 0) break;
            given += more;
        }
        assert(given <= out.len);
        assert(streamed.made_bytes.* >= made_before);
        return given;
    }

    /// Bytes undone by the filter into `out`, as many as come at once: none past the
    /// data's end.
    fn undone(streamed: *Streamed, out: []u8) Error!u32 {
        assert(out.len > 0);
        const count = switch (streamed.source) {
            .flate => |*inflating| inflating.read(out),
            .lzw => |*lzw_state| try lzw_given(lzw_state, out),
            .run_length => |*runs_state| try runs_given(runs_state, out),
        };
        streamed.made_bytes.* += count;
        assert(count <= out.len);
        return count;
    }

    /// The next code's string's bytes into `out`, the next code read when the last's
    /// are all given: none past the data's end.
    fn lzw_given(lzw_state: *@FieldType(Source, "lzw"), out: []u8) Error!u32 {
        assert(out.len > 0);
        if (lzw_state.given == lzw_state.length) {
            const string = try lzw_state.codes.next(&lzw_state.string) orelse return 0;
            lzw_state.length = @intCast(string.len);
            lzw_state.given = 0;
        }
        const left = lzw_state.length - lzw_state.given;
        const count: u32 = @intCast(@min(left, out.len));
        @memcpy(out[0..count], lzw_state.string[lzw_state.given..][0..count]);
        lzw_state.given += count;
        assert(lzw_state.given <= lzw_state.length);
        return count;
    }

    /// The run under way's bytes into `out`, the next run read when the last's are all
    /// given: none past the data's end.
    fn runs_given(runs_state: *@FieldType(Source, "run_length"), out: []u8) Error!u32 {
        assert(out.len > 0);
        const run = if (runs_state.run) |run| run else run: {
            const next = try runs_state.runs.next() orelse return 0;
            runs_state.run = next;
            runs_state.given = 0;
            break :run next;
        };
        const left = run.length() - runs_state.given;
        const count: u32 = @min(left, @as(u32, @intCast(out.len)));
        switch (run) {
            .bytes => |bytes| @memcpy(out[0..count], bytes[runs_state.given..][0..count]),
            .repeated => |repeated| @memset(out[0..count], repeated.byte),
        }
        runs_state.given += count;
        if (runs_state.given == run.length()) runs_state.run = null;
        assert(count > 0);
        return count;
    }

    /// The undone rows' bytes into `out`, the next row undone when the last is all
    /// given: none past the data's last row.
    fn predicted(streamed: *Streamed, rows: *PredictedRows, out: []u8) Error!u32 {
        assert(out.len > 0);
        if (rows.held == 0) {
            rows.held = try streamed.next_row(rows);
            rows.length = rows.held;
        }
        const count = @min(rows.held, @as(u32, @intCast(out.len)));
        const from = rows.length - rows.held;
        @memcpy(out[0..count], rows.line[from..][0..count]);
        rows.held -= count;
        assert(rows.held <= rows.length);
        return count;
    }

    /// The next row undone by the filter and its predictor into `rows.line`: its bytes,
    /// none past the last. A row cut short is left as it is by TIFF's, dropped by PNG's.
    fn next_row(streamed: *Streamed, rows: *PredictedRows) Error!u32 {
        const predictor = rows.predictor;
        assert(rows.held == 0);
        std.mem.swap([]u8, &rows.line, &rows.above);
        const raw = switch (predictor.kind) {
            .tiff => rows.line,
            .png => rows.raw,
        };
        var filled: u32 = 0;
        while (filled < raw.len) {
            const more = try streamed.undone(raw[filled..]);
            if (more == 0) break;
            filled += more;
        }
        assert(filled <= raw.len);
        switch (predictor.kind) {
            .tiff => {
                if (filled == raw.len) tiff_row(rows.line, predictor.params);
                rows.first = false;
                return filled;
            },
            .png => {
                if (filled < raw.len) return 0;
                const filter = png_filter.Filter.of(raw[0]) orelse return error.Malformed;
                const pixel = predictor.pixel;
                if (rows.first) {
                    png_filter.unfilter_first_row(filter, raw[1..], rows.line, pixel);
                } else {
                    png_filter.unfilter_row(filter, raw[1..], rows.line, rows.above, pixel);
                }
                rows.first = false;
                assert(rows.line.len == predictor.row);
                return predictor.row;
            },
        }
    }
};

/// A predictor's rows as they're undone (`Streamed`): a row as stored, the row undone
/// and the one above it, and how much of the row undone is still to be given.
const PredictedRows = struct {
    predictor: Predictor,
    /// The memory the rows below are in, one block given back at once.
    block: []u8,
    /// A PNG predictor's row as stored, its filter's byte first.
    raw: []u8,
    line: []u8,
    above: []u8,
    /// Whether no row has been undone yet: the first has none above.
    first: bool = true,
    /// The undone row's bytes, and how many of them, from its end, aren't given yet.
    length: u32 = 0,
    held: u32 = 0,

    fn init(alloc: std.mem.Allocator, predictor: Predictor) Error!PredictedRows {
        assert(predictor.row > 0);
        const raw_bytes = switch (predictor.kind) {
            .tiff => 0,
            .png => predictor.row + 1,
        };
        const block = try alloc.alloc(u8, raw_bytes + 2 * predictor.row);
        const rows: PredictedRows = .{
            .predictor = predictor,
            .block = block,
            .raw = block[0..raw_bytes],
            .line = block[raw_bytes..][0..predictor.row],
            .above = block[raw_bytes + predictor.row ..][0..predictor.row],
        };
        assert(rows.held == 0);
        return rows;
    }

    fn deinit(rows: *PredictedRows, alloc: std.mem.Allocator) void {
        assert(rows.block.len == rows.raw.len + 2 * rows.predictor.row);
        alloc.free(rows.block);
        rows.block = &.{};
    }
};

/// How a predictor's rows are undone (7.4.4.4, table 8): TIFF's or PNG's, its row's
/// bytes, a pixel's bytes, and its parameters.
const Predictor = struct {
    kind: enum { tiff, png },
    row: u32,
    pixel: u32,
    params: Params,
};

/// The predictor `params` name: null for none (1), refused for one not taken or a row
/// no picture has.
fn predictor_of(params: Params) Error!?Predictor {
    if (params.predictor == 1) return null;
    if (params.colors == 0 or params.colors > colors_max or params.columns == 0) {
        return error.Malformed;
    }
    if (params.bits != 1 and params.bits != 2 and params.bits != 4 and params.bits != 8 and
        params.bits != 16)
    {
        return error.Malformed;
    }
    const row_bits: u64 = @as(u64, params.colors) * params.bits * params.columns;
    if (row_bits > row_bytes_max * 8) return error.Unsupported;
    const row: u32 = @intCast(div_ceil(u64, row_bits, 8));
    const pixel: u32 = @max(1, div_ceil(u32, params.colors * params.bits, 8));
    assert(row > 0);
    assert(pixel <= row);
    const png_numbers = params.predictor >= 10 and params.predictor <= 15;
    if (params.predictor != 2 and !png_numbers) return error.Unsupported;
    const kind: @FieldType(Predictor, "kind") = if (png_numbers) .png else .tiff;
    return .{ .kind = kind, .row = row, .pixel = pixel, .params = params };
}

/// Rows undone through their predictor, PNG's or TIFF's, where they are.
fn predicted(data: []u8, params: Params) Error![]u8 {
    const predictor = try predictor_of(params) orelse return data;
    return switch (predictor.kind) {
        .tiff => tiff(data, predictor.row, params),
        .png => png(data, predictor.row, predictor.pixel),
    };
}

/// TIFF predictor 2 (7.4.4.4, table 8; TIFF 6.0, section 14) on each of the whole rows
/// of `data`, `row` bytes each (`tiff_row`); bytes past them are left as they are.
fn tiff(data: []u8, row: u32, params: Params) []u8 {
    assert(row > 0);
    const rows = data.len / row;
    for (0..rows) |row_index| tiff_row(data[row_index * row ..][0..row], params);
    assert(rows * row <= data.len);
    return data;
}

/// TIFF predictor 2 undone on one row, where it is: each sample but its first pixel's
/// added to the same component's a pixel to its left, modulo 2 to the `bits`.
fn tiff_row(line: []u8, params: Params) void {
    assert(params.bits >= 1);
    assert(params.bits <= sample_bits_max);
    const bits = params.bits;
    const most = (@as(u32, 1) << @intCast(bits)) - 1;
    const row_samples = params.colors * params.columns;
    assert(div_ceil(u64, @as(u64, row_samples) * bits, 8) == line.len);
    for (params.colors..row_samples) |index| {
        const at = @as(u64, index) * bits;
        const left = sample(line, at - @as(u64, params.colors) * bits, bits);
        put_sample(line, at, bits, (sample(line, at, bits) + left) & most);
    }
}

/// The most bits a sample has, a picture's or a predictor's (8.9.5.1, table 8).
pub const sample_bits_max = 16;

/// The `bits`-wide sample starting at bit `at` of `row`, high bits first (8.9.3): a
/// picture's, a predictor's, a function's (7.10.2) or a mesh's number (8.7.4.5.5).
pub fn sample(row: []const u8, at: u64, bits: u32) u32 {
    assert(bits >= 1);
    assert(bits <= @bitSizeOf(u32));
    assert(at + bits <= @as(u64, row.len) * 8);
    if (bits == 8) return row[@intCast(at / 8)];
    if (bits == 16) return @as(u32, row[@intCast(at / 8)]) << 8 | row[@intCast(at / 8 + 1)];
    var value: u32 = 0;
    for (0..bits) |index| {
        const bit = at + index;
        value = value << 1 | (row[@intCast(bit / 8)] >> @intCast(7 - bit % 8) & 1);
    }
    return value;
}

/// `value` written as the `bits`-wide sample at bit `at` of `row`: `sample`'s other way.
fn put_sample(row: []u8, at: u64, bits: u32, value: u32) void {
    assert(at + bits <= @as(u64, row.len) * 8);
    assert(value >> @intCast(bits) == 0);
    const byte_at: u32 = @intCast(at / 8);
    if (bits == 8) {
        row[byte_at] = @intCast(value);
    } else if (bits == 16) {
        row[byte_at] = @intCast(value >> 8);
        row[byte_at + 1] = @truncate(value);
    } else for (0..bits) |index| {
        const bit = at + index;
        const shift: u3 = @intCast(7 - bit % 8);
        const set: u8 = @intCast(value >> @intCast(bits - 1 - index) & 1);
        const byte = &row[@intCast(bit / 8)];
        byte.* = byte.* & ~(@as(u8, 1) << shift) | set << shift;
    }
}

/// PNG predictors (7.4.4.4): each row starts with its filter byte, the row above the first
/// zero. Undone where the rows are, each written before where its own bytes are read from.
fn png(data: []u8, row: u32, pixel: u32) Error![]u8 {
    assert(row > 0);
    assert(pixel > 0);
    const rows = data.len / (row + 1);
    for (0..rows) |row_index| {
        const in = data[row_index * (row + 1) ..][0 .. row + 1];
        const line = data[row_index * row ..][0..row];
        const filter = png_filter.Filter.of(in[0]) orelse return error.Malformed;
        if (row_index == 0) {
            png_filter.unfilter_first_row(filter, in[1..], line, pixel);
        } else {
            const above = data[(row_index - 1) * row ..][0..row];
            png_filter.unfilter_row(filter, in[1..], line, above, pixel);
        }
    }
    assert(rows * row <= data.len);
    return data[0 .. rows * row];
}

/// Hex digits up to `>`, as hex.zig decodes them: refused before they're read when
/// they'd make more than `size_max`.
fn ascii_hex(
    alloc: std.mem.Allocator,
    data: []const u8,
    size_max: u32,
    made_bytes: *u64,
) Error![]u8 {
    assert(data.len <= std.math.maxInt(u32));
    const digits = data[0 .. std.mem.indexOfScalar(u8, data, '>') orelse data.len];
    if (hex.decoded_max(digits) > size_max) return error.TooLarge;
    const out = try alloc.alloc(u8, hex.decoded_max(digits));
    made_bytes.* += out.len;
    const length = hex.decode(out, digits) orelse return error.Malformed;
    assert(length <= out.len);
    return out[0..length];
}

/// The digits of a base-85 group, and the bytes they make (7.4.3).
const group85_digits = 5;
const group85_bytes = 4;
const digit85_most = 'u' - '!';

/// Base-85 groups (7.4.3), `z` one of zeros, up to `~>`, the last perhaps partial.
fn ascii85(
    alloc: std.mem.Allocator,
    data: []const u8,
    size_max: u32,
    made_bytes: *u64,
) Error![]u8 {
    assert(size_max > 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    errdefer made_bytes.* += out.items.len;
    var group: [group85_digits]u8 = undefined;
    var filled: u32 = 0;
    for (data) |char| {
        if (out.items.len > size_max) return error.TooLarge;
        if (char == '~') break;
        if (postscript.is_space(char)) continue;
        if (char == 'z' and filled == 0) {
            try out.appendNTimes(alloc, 0, group85_bytes);
            continue;
        }
        if (char < '!' or char > 'u') return error.Malformed;
        assert(filled < group85_digits);
        group[filled] = char - '!';
        filled += 1;
        if (filled == group85_digits) {
            try out.appendSlice(alloc, &word85(group));
            filled = 0;
        }
    }
    if (filled == 1) return error.Malformed;
    assert(filled < group85_digits);
    if (filled > 1) {
        @memset(group[filled..], digit85_most);
        try out.appendSlice(alloc, word85(group)[0 .. filled - 1]);
    }
    if (out.items.len > size_max) return error.TooLarge;
    made_bytes.* += out.items.len;
    return kept(alloc, &out);
}

/// The bytes a base-85 `group` makes, its number past what they hold wrapped.
fn word85(group: [group85_digits]u8) [group85_bytes]u8 {
    var value: u64 = 0;
    for (group) |digit| {
        assert(digit <= digit85_most);
        value = value * (digit85_most + 1) + digit;
    }
    var word: [group85_bytes]u8 = undefined;
    std.mem.writeInt(u32, &word, @truncate(value), .big);
    return word;
}

/// Run length's length byte (7.4.5) that is the data's end: below it, that many bytes and
/// one more, as they are.
const run_end = 128;
/// Above it, one byte repeated as many times as the length is below this.
const run_repeated_from = 257;

comptime {
    const repeats_fewest = run_repeated_from - std.math.maxInt(u8);
    const repeats_most = run_repeated_from - (run_end + 1);
    assert(repeats_fewest == 2);
    assert(repeats_most == run_end);
}

/// Run length's data undone (7.4.5), a run at a time (`Runs`).
fn run_length(
    alloc: std.mem.Allocator,
    data: []const u8,
    size_max: u32,
    made_bytes: *u64,
) Error![]u8 {
    assert(size_max > 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    errdefer made_bytes.* += out.items.len;
    var runs: Runs = .{ .data = data };
    while (try runs.next()) |run| {
        switch (run) {
            .bytes => |bytes| try out.appendSlice(alloc, bytes),
            .repeated => |repeated| try out.appendNTimes(alloc, repeated.byte, repeated.count),
        }
        if (out.items.len > size_max) return error.TooLarge;
    }
    assert(out.items.len <= size_max);
    made_bytes.* += out.items.len;
    return kept(alloc, &out);
}

/// A run of run length's data: bytes as they are, or one byte repeated.
const Run = union(enum) {
    bytes: []const u8,
    repeated: struct { byte: u8, count: u32 },

    fn length(run: Run) u32 {
        const count: u32 = switch (run) {
            .bytes => |bytes| @intCast(bytes.len),
            .repeated => |repeated| repeated.count,
        };
        assert(count >= 1);
        assert(count <= run_end);
        return count;
    }
};

/// Run length's runs, read one at a time: each a length byte and what it says.
const Runs = struct {
    data: []const u8,
    at: u32 = 0,

    /// The next run: null past the data's end, or at its end marker. Refused for a run
    /// the data cuts short.
    fn next(runs: *Runs) Error!?Run {
        assert(runs.at <= runs.data.len);
        if (runs.at == runs.data.len) return null;
        const length = runs.data[runs.at];
        runs.at += 1;
        if (length == run_end) {
            runs.at = @intCast(runs.data.len);
            return null;
        }
        assert(runs.at <= runs.data.len);
        if (length < run_end) {
            const end = runs.at + @as(u32, length) + 1;
            if (end > runs.data.len) return error.Malformed;
            const bytes = runs.data[runs.at..end];
            runs.at = end;
            return .{ .bytes = bytes };
        }
        if (runs.at >= runs.data.len) return error.Malformed;
        const byte = runs.data[runs.at];
        runs.at += 1;
        return .{ .repeated = .{ .byte = byte, .count = run_repeated_from - @as(u32, length) } };
    }
};

/// LZW's codes (7.4.4.2) for the bytes themselves.
const lzw_literals = 256;
/// The code that empties the table.
const lzw_clear = lzw_literals;
/// The code that ends the data.
const lzw_end = lzw_literals + 1;
/// The first of the strings the table adds.
const lzw_first = lzw_literals + 2;
const lzw_width_min = 9;
const lzw_width_max = 12;
const lzw_codes_max = 1 << lzw_width_max;

comptime {
    const bits_a_literal_takes = std.math.log2(lzw_literals);
    assert(lzw_width_min == bits_a_literal_takes + 1);
}

/// The longest string an LZW code stands for: a byte for each code the table holds,
/// and one more.
const lzw_string_max = lzw_codes_max + 1;

/// LZW's data undone (7.4.4.2), a code at a time (`LzwCodes`).
fn lzw(
    alloc: std.mem.Allocator,
    data: []const u8,
    params: Params,
    size_max: u32,
    made_bytes: *u64,
) Error![]u8 {
    assert(size_max > 0);
    var codes: LzwCodes = .of(data, params);
    var string: [lzw_string_max]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    errdefer made_bytes.* += out.items.len;
    while (try codes.next(&string)) |bytes| {
        try out.appendSlice(alloc, bytes);
        if (out.items.len > size_max) return error.TooLarge;
    }
    assert(out.items.len <= size_max);
    made_bytes.* += out.items.len;
    return kept(alloc, &out);
}

/// LZW's codes read one at a time, each the string it stands for.
const LzwCodes = struct {
    bits: Bits,
    table: Lzw = .{},
    previous: ?u16 = null,
    /// How many codes early codes widen, one or none (`/EarlyChange`, table 8).
    early: u32,

    fn of(data: []const u8, params: Params) LzwCodes {
        const codes: LzwCodes = .{
            .bits = .{ .data = data },
            .early = if (params.early_change == 0) 0 else 1,
        };
        assert(codes.early <= 1);
        assert(codes.bits.at == 0);
        return codes;
    }

    /// The next code's string, written into `string`, past any that clear the table: null
    /// at the data's end or its end code.
    fn next(codes: *LzwCodes, string: *[lzw_string_max]u8) Error!?[]const u8 {
        while (codes.bits.read_within(codes.table.width(codes.early))) |read| {
            const code: u16 = @intCast(read);
            if (code == lzw_end) return null;
            if (code == lzw_clear) {
                codes.table.clear();
                codes.previous = null;
                continue;
            }
            const length = try codes.table.emit(string, code, codes.previous);
            codes.previous = code;
            return string[0..length];
        }
        return null;
    }
};

/// LZW's table of strings, each a code's string before it plus one byte.
const Lzw = struct {
    prefix: [lzw_codes_max]u16 = undefined,
    last: [lzw_codes_max]u8 = undefined,
    first: [lzw_codes_max]u8 = undefined,
    count: u16 = lzw_first,

    fn clear(table: *Lzw) void {
        assert(table.count >= lzw_first);
        assert(table.count <= lzw_codes_max);
        table.count = lzw_first;
    }

    /// The width the next code is read at: the fewest bits that hold the string the table
    /// adds next, or the one `early` after it.
    fn width(table: *const Lzw, early: u32) u4 {
        const next = table.count + early;
        for (lzw_width_min..lzw_width_max) |bits| {
            if (next < @as(u32, 1) << @intCast(bits)) return @intCast(bits);
        }
        return lzw_width_max;
    }

    /// Writes `code`'s string into `string`, its length returned, and adds the string it
    /// makes with the one before.
    fn emit(
        table: *Lzw,
        string: *[lzw_string_max]u8,
        code: u16,
        previous: ?u16,
    ) Error!u32 {
        assert(table.count <= lzw_codes_max);
        if (code > table.count or (code == table.count and previous == null)) {
            return error.Malformed;
        }
        const being_added = code == table.count;
        if (being_added) assert(previous != null);
        var length = try table.write(string, if (being_added) previous.? else code);
        if (being_added) {
            string[length] = string[0];
            length += 1;
        }
        const before = previous orelse return length;
        const full = table.count == lzw_codes_max;
        if (full) return length;
        table.prefix[table.count] = before;
        table.last[table.count] = string[0];
        table.first[table.count] = table.first_of(before);
        table.count += 1;
        assert(length <= lzw_string_max);
        return length;
    }

    fn first_of(table: *const Lzw, code: u16) u8 {
        return if (code < lzw_literals) @intCast(code) else table.first[code];
    }

    /// `code`'s string written into `string` from its end back through its prefixes, to the
    /// byte their chain ends at: its length.
    fn write(table: *const Lzw, string: *[lzw_string_max]u8, code: u16) Error!u32 {
        assert(table.count <= lzw_codes_max);
        var length: u32 = 1;
        var link = code;
        while (link >= lzw_literals) : (length += 1) {
            if (link == lzw_clear or link == lzw_end) return error.Malformed;
            if (length >= lzw_codes_max) return error.Malformed;
            link = table.prefix[link];
        }
        var at = length;
        link = code;
        while (link >= lzw_literals) {
            at -= 1;
            string[at] = table.last[link];
            link = table.prefix[link];
        }
        string[0] = @intCast(link);
        assert(at == 1);
        return length;
    }
};

/// `data` as `decode` undoes it, the work it took left uncounted.
fn test_decode(
    alloc: std.mem.Allocator,
    data: []const u8,
    filter: Filter,
    params: Params,
    size_max: u32,
) Error![]u8 {
    var made: u64 = 0;
    return decode(alloc, data, filter, params, size_max, &made);
}

test "Flate with PNG predictors, as cross-reference streams keep their rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const unfiltered = [_]u8{ 0, 1, 2, 3 };
    const ones_filtered_up = [_]u8{ 2, 1, 1, 1 };
    const compressed = try test_files.flate(alloc, &(unfiltered ++ ones_filtered_up));
    const up: Params = .{ .predictor = 12, .columns = 3 };
    const out = try test_decode(alloc, compressed, .flate, up, 1024);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 2, 3, 4 }, out);
    const small = test_decode(alloc, compressed, .flate, .{}, 4);
    try std.testing.expectError(error.TooLarge, small);
}

test "a Flate stream read a piece at a time gives the bytes it gives whole, its predictor too" {
    var prng = std.Random.DefaultPrng.init(0x696e666c);
    const random = prng.random();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const window = try alloc.create(Window);
    const columns = 9;
    const rows = 7;
    const none = 1;
    const tiff_2 = 2;
    const png_first = 10;
    const png_last = 15;
    const png_filters = 5;
    const png_filter_unknown = 7;
    for ([_]u32{ none, tiff_2, png_first, png_last }) |number| {
        for (std.enums.values(enum { whole, last_row_cut_short, row_filter_damaged })) |damage| {
            const params: Params = .{ .predictor = number, .colors = 3, .columns = columns };
            const is_png = number >= png_first;
            const stored: u32 = if (is_png) columns * 3 + 1 else columns * 3;
            const cut: u32 = if (damage == .last_row_cut_short) 5 else 0;
            const plain = try alloc.alloc(u8, stored * rows - cut);
            random.bytes(plain);
            if (is_png) for (0..rows) |row| {
                plain[row * stored] = random.uintLessThan(u8, png_filters);
            };
            if (is_png and damage == .row_filter_damaged) plain[stored] = png_filter_unknown;
            const compressed = try test_files.flate(alloc, plain);
            try test_streamed_as_whole(alloc, random, compressed, .flate, params, window);
        }
    }
}

test "LZW and run length read a piece at a time give the bytes they give whole" {
    var prng = std.Random.DefaultPrng.init(0x6c7a7772);
    const random = prng.random();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const window = try alloc.create(Window);
    const up: Params = .{ .predictor = 12, .columns = 4 };
    try test_streamed_as_whole(alloc, random, &test_lzw, .lzw, .{}, window);
    try test_streamed_as_whole(alloc, random, &test_lzw, .lzw, up, window);
    var noise: [300]u8 = undefined;
    for (0..200) |_| {
        random.bytes(&noise);
        const length = 1 + random.uintLessThan(u32, noise.len);
        try test_streamed_as_whole(alloc, random, noise[0..length], .lzw, .{}, window);
        try test_streamed_as_whole(alloc, random, noise[0..length], .run_length, .{}, window);
    }
}

/// `data` read through `filter` in pieces of any size, as `Streamed` reads it, is what
/// `decode` makes of it whole, or fails as it does.
fn test_streamed_as_whole(
    alloc: std.mem.Allocator,
    random: std.Random,
    data: []const u8,
    filter: Filter,
    params: Params,
    window: *Window,
) !void {
    const size_max = 1 << 20;
    var made: u64 = 0;
    const whole = decode(alloc, data, filter, params, size_max, &made);
    var streamed: Streamed = undefined;
    try streamed.begin(alloc, data, filter, params, window, &made);
    defer streamed.deinit(alloc);
    var pieces: std.ArrayList(u8) = .empty;
    const got: Error![]const u8 = for (0..size_max + 1) |_| {
        var piece: [11]u8 = undefined;
        const asked = 1 + random.uintLessThan(u32, piece.len);
        const count = streamed.read(piece[0..asked]) catch |err| break err;
        try pieces.appendSlice(alloc, piece[0..count]);
        if (count < asked) break pieces.items;
    } else unreachable;
    if (whole) |expected| {
        try std.testing.expectEqualSlices(u8, expected, try got);
    } else |err| {
        try std.testing.expectError(err, got);
    }
}

test "a Flate stream near its memory's size is unpacked whole, its memory its length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const zeros = try arena.allocator().alloc(u8, 6 << 20);
    @memset(zeros, 0);
    const compressed = try test_files.flate(arena.allocator(), zeros);
    const memory_less_than_twice_that = try arena.allocator().alloc(u8, 7 << 20);
    var fixed = std.heap.FixedBufferAllocator.init(memory_less_than_twice_that);
    const size_max = 32 << 20;
    const out = try test_decode(fixed.allocator(), compressed, .flate, .{}, size_max);
    try std.testing.expectEqualSlices(u8, zeros, out);
    try std.testing.expectEqual(zeros.len, fixed.end_index);
}

test "Flate's stored blocks are read to the end, however many there are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const blocks = 200;
    const block_len = 100;
    const xs = try alloc.alloc(u8, blocks * block_len);
    @memset(xs, 'x');
    var deflated: std.Io.Writer.Allocating = .init(alloc);
    for (0..blocks) |i| {
        const block = xs[i * block_len ..][0..block_len];
        try base_inflate.write_stored(&deflated.writer, block, i == blocks - 1);
    }
    var zlib: std.Io.Writer.Allocating = .init(alloc);
    try base_inflate.write_zlib(&zlib.writer, xs, deflated.written());
    const out = try test_decode(alloc, zlib.written(), .flate, .{}, 1 << 20);
    try std.testing.expectEqualSlices(u8, xs, out);
    const small = test_decode(alloc, zlib.written(), .flate, .{}, blocks * block_len - 1);
    try std.testing.expectError(error.TooLarge, small);
}

test "a Flate stream cut short or damaged keeps what it made before the damage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const xs = try alloc.alloc(u8, 2000);
    for (xs, 0..) |*x, i| x.* = @truncate(i *% 7);
    var deflated: std.Io.Writer.Allocating = .init(alloc);
    try base_inflate.write_stored(&deflated.writer, xs, true);
    var zlib: std.Io.Writer.Allocating = .init(alloc);
    try base_inflate.write_zlib(&zlib.writer, xs, deflated.written());
    const whole = zlib.written();
    const checksum_bytes = 4;
    const checksum_lost = whole[0 .. whole.len - checksum_bytes];
    const all = try test_decode(alloc, checksum_lost, .flate, .{}, 1 << 20);
    try std.testing.expectEqualSlices(u8, xs, all);
    const half_its_block_lost = whole[0 .. whole.len - xs.len / 2];
    const part = try test_decode(alloc, half_its_block_lost, .flate, .{}, 1 << 20);
    try std.testing.expect(part.len > 0);
    try std.testing.expectEqualSlices(u8, xs[0..part.len], part);
}

test "TIFF's predictor is undone at every depth it takes, each component to its own left" {
    var prng = std.Random.DefaultPrng.init(0x74696666);
    const colors = 3;
    const columns = 7;
    const rows = 4;
    for ([_]u32{ 1, 2, 4, 8, 16 }) |bits| {
        const most = (@as(u32, 1) << @intCast(bits)) - 1;
        const row: u32 = @intCast(div_ceil(u32, colors * columns * bits, 8));
        var plain: [rows * colors * columns]u32 = undefined;
        for (&plain) |*value| value.* = prng.random().int(u32) & most;
        var data: [rows * colors * columns * 2]u8 = @splat(0);
        for (0..rows) |y| {
            const line = data[y * row ..][0..row];
            const values = plain[y * colors * columns ..][0 .. colors * columns];
            for (values, 0..) |value, index| {
                const left = if (index < colors) 0 else values[index - colors];
                put_sample(line, index * bits, bits, (value -% left) & most);
            }
        }
        const params: Params = .{
            .predictor = 2,
            .colors = colors,
            .bits = bits,
            .columns = columns,
        };
        const out = try predicted(data[0 .. rows * row], params);
        for (0..rows) |y| {
            const values = plain[y * colors * columns ..][0 .. colors * columns];
            for (values, 0..) |value, index| {
                const read = sample(out[y * row ..][0..row], index * bits, bits);
                try std.testing.expectEqual(value, read);
            }
        }
    }
}

test "a run of ASCII85's z past the most is refused as it grows" {
    const zs: [4096]u8 = @splat('z');
    var less_than_they_make: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&less_than_they_make);
    const alloc = fixed.allocator();
    const too_large = test_decode(alloc, &zs, .ascii85, .{}, 64);
    try std.testing.expectError(error.TooLarge, too_large);
    fixed.reset();
    const four = try test_decode(alloc, zs[0..4], .ascii85, .{}, 4 * group85_bytes);
    try std.testing.expectEqual(4 * group85_bytes, four.len);
}

test "the ASCII filters undo their encodings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const from_hex = try test_decode(alloc, "41 42 3>", .ascii_hex, .{}, 64);
    try std.testing.expectEqualStrings("AB0", from_hex);
    const from_85 = try test_decode(alloc, "9jqo^F*2M7~>", .ascii85, .{}, 64);
    try std.testing.expectEqualStrings("Man sure", from_85);
    const zeros = try test_decode(alloc, "z~>", .ascii85, .{}, 64);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, zeros);
}

test "a base-85 group past four bytes wraps, and one of a single digit is damaged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const past = try test_decode(arena.allocator(), "uuuuu~>", .ascii85, .{}, 64);
    const highest: u32 = @truncate(std.math.pow(u64, digit85_most + 1, group85_digits) - 1);
    try std.testing.expectEqual(highest, std.mem.readInt(u32, past[0..4], .big));
    const single = test_decode(arena.allocator(), "9jqo^F~>", .ascii85, .{}, 64);
    try std.testing.expectError(error.Malformed, single);
}

test "run length's bytes as they are, one repeated, and nothing past its end" {
    const abc = [_]u8{ 2, 'a', 'b', 'c' };
    const three_xs = [_]u8{ run_repeated_from - 3, 'x' };
    const data = abc ++ three_xs ++ [_]u8{ run_end, 0, 'y' };
    const undone = try test_decode(std.testing.allocator, &data, .run_length, .{}, 64);
    defer std.testing.allocator.free(undone);
    try std.testing.expectEqualStrings("abcxxx", undone);
}

// ISO 32000-1, 7.4.4.2
const test_lzw = [_]u8{ 0x80, 0x0B, 0x60, 0x50, 0x22, 0x0C, 0x0C, 0x85, 0x01 };

test "LZW reads its codes back, the spec's own example" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try test_decode(arena.allocator(), &test_lzw, .lzw, .{}, 64);
    try std.testing.expectEqualSlices(u8, &.{ 45, 45, 45, 45, 45, 65, 45, 45, 45, 66 }, out);
}

test "LZW data of nothing but codes that clear the table ends with its bytes" {
    const clears: [900]u8 = @splat(0);
    var bits = clears;
    for (0..clears.len * 8 / lzw_width_min) |index| {
        put_sample(&bits, index * lzw_width_min, lzw_width_min, lzw_clear);
    }
    const out = try test_decode(std.testing.allocator, &bits, .lzw, .{}, 64);
    try std.testing.expectEqual(0, out.len);
}

test "a Flate stream that makes nothing counts the bytes it read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const empty = try test_files.flate_of_nothing(alloc, 1000);
    var made: u64 = 0;
    const out = try decode(alloc, empty, .flate, .{}, 64, &made);
    try std.testing.expectEqual(0, out.len);
    try std.testing.expectEqual(empty.len, made);
    var window: Window = undefined;
    var streamed: Streamed = undefined;
    var counted: u64 = 0;
    try streamed.begin(alloc, empty, .flate, .{}, &window, &counted);
    defer streamed.deinit(alloc);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(0, try streamed.read(&byte));
    try std.testing.expectEqual(empty.len, counted);
}

test "random data through every filter is refused or bounded, never a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(0x666c74);
    var bytes: [200]u8 = undefined;
    const filters = [_]Filter{ .flate, .lzw, .ascii_hex, .ascii85, .run_length };
    for (0..500) |_| {
        prng.random().bytes(&bytes);
        for (filters) |filter| {
            const params: Params = .{ .predictor = 12, .columns = 4 };
            const out = test_decode(arena.allocator(), &bytes, filter, params, 4096) catch
                continue;
            try std.testing.expect(out.len <= 4096);
        }
    }
}
