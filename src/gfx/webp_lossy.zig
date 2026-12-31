//! VP8 key frames (RFC 6386), the bitstream of a lossy WebP (RFC 9649, 2.5), decoded to
//! their luma alone, their chroma read past: a row of macroblocks at a time, each handed on
//! once the row below it is filtered, in the memory of two rows. A frame whose data runs out
//! shows the rows of macroblocks it reached; one that reaches none is refused.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const rows = @import("rows.zig");
const tables = @import("webp_lossy_tables.zig");

pub const Error = error{ BadWebp, OutOfMemory };

/// What a key frame starts with, uncompressed (9.1): the frame tag, the start code, and
/// the width and height.
pub const header_bytes = frame_tag_bytes + start_code.len + 2 * dimension_bytes;
const frame_tag_bytes = 3;
const start_code = [_]u8{ 0x9d, 0x01, 0x2a };
const dimension_bytes = 2;
/// The low 14 bits of each dimension are its size, the 2 above an upscaling, which
/// doesn't change the decoding (9.1).
const dimension_mask = (1 << 14) - 1;
/// The frame tag's fields (9.1): the frame type (0 for a key frame), the version, the
/// show flag, and the first partition's size.
const version_max = 3;
const show_bit = 1 << 4;
const first_size_shift = 5;

/// A macroblock is 16 luma samples a side, made of 4 x 4 subblocks 4 samples a side
/// (2, 13).
const macroblock_side = 16;
const subblock_side = 4;
const subblocks_across = macroblock_side / subblock_side;
const subblock_count = subblocks_across * subblocks_across;
/// A block's coefficients (13): 4 x 4, each dequantized kept in 16 bits, as the
/// inverse transforms take them (14.1, 14.3, 14.4).
const coefficient_count = subblock_side * subblock_side;
const Block = [coefficient_count]i16;
/// Chroma's subblocks a side in a macroblock, in each of U and V (2).
const chroma_across = 2;
/// The segments a frame's macroblocks may be put in (9.3), and the most token
/// partitions (9.5).
const segment_count = 4;
const partitions_max = 8;
/// The two rows of macroblocks kept: the one filtered last, waiting for the row below's
/// filter to finish its lower edge, and the one under way.
const window_rows = 2 * macroblock_side;

/// What intra prediction takes for the samples above a frame's top row and left of its
/// left column, and a top-left macroblock's DC (12.2, 12.3).
const above_frame: u8 = 127;
const left_of_frame: u8 = 129;
const dc_alone: u8 = 128;

comptime {
    assert(header_bytes == 10);
    assert(subblock_count == 16);
    assert(tables.subblock_modes == std.enums.values(SubblockMode).len);
}

/// A picture's size, from its frame's uncompressed chunk (9.1): null for data that
/// isn't a key frame shown, or whose width or height is none.
pub fn frame_size(data: []const u8) ?rows.Size {
    if (data.len < header_bytes) return null;
    const tag = @as(u32, data[0]) | @as(u32, data[1]) << 8 | @as(u32, data[2]) << 16;
    const key_frame = tag & 1 == 0;
    const version = (tag >> 1) & 0b111;
    if (!key_frame or version > version_max or tag & show_bit == 0) return null;
    if (!std.mem.eql(u8, data[frame_tag_bytes..][0..start_code.len], &start_code)) return null;
    const at = frame_tag_bytes + start_code.len;
    const width = std.mem.readInt(u16, data[at..][0..2], .little) & dimension_mask;
    const height = std.mem.readInt(u16, data[at + 2 ..][0..2], .little) & dimension_mask;
    if (width == 0 or height == 0) return null;
    assert(width <= dimension_mask);
    assert(height <= dimension_mask);
    return .{ .width = width, .height = height };
}

/// How far a frame's rows reached: all of them, or those of the rows of macroblocks
/// before its data ran out.
pub const Reached = enum { whole, cut };

/// Decodes the key frame in `data`, handing its luma to `out` row by row, top to bottom
/// (`out.put_row(luma)`): every row, or those its data reached. The memory is `work`'s.
pub fn decode(work: Allocator, data: []const u8, out: anytype) Error!Reached {
    const size = frame_size(data) orelse return error.BadWebp;
    const tag = @as(u32, data[0]) | @as(u32, data[1]) << 8 | @as(u32, data[2]) << 16;
    const after_header = data[header_bytes..];
    const first_size_told = tag >> first_size_shift;
    const first_size = @min(first_size_told, after_header.len);
    var first = BoolReader.init(after_header[0..first_size]);
    const header = try read_header(&first);
    var frame = try Frame.init(work, size, &header);
    try frame.split_partitions(after_header[first_size..]);
    var emitted: u32 = 0;
    for (0..frame.rows) |row_index| {
        const row: u32 = @intCast(row_index);
        const tokens = &frame.partitions[row % frame.partition_count];
        frame.reconstruct_row(&first, tokens, row);
        if (first.ran_out() or tokens.ran_out()) {
            const nothing_to_show = row == 0;
            if (nothing_to_show) return error.BadWebp;
            frame.emit_waiting(out, row - 1, &emitted);
            return .cut;
        }
        frame.save_top();
        frame.filter_row(row);
        if (row > 0) frame.emit_waiting(out, row - 1, &emitted);
        frame.shift_window();
    }
    frame.emit_waiting(out, frame.rows - 1, &emitted);
    assert(emitted == size.height);
    // RFC 6386, 9.1
    assert(emitted > (frame.rows - 1) * macroblock_side);
    return .whole;
}

/// The boolean entropy decoder (7.3): `value` holds the bits read ahead, a decision made on
/// the 8 above the last `bits`, and `range` is the interval's width. Past its data, zeros.
const BoolReader = struct {
    data: []const u8,
    at: u32 = 0,
    past_end: u32 = 0,
    value: u64 = 0,
    bits: i32 = -byte_bits,
    range: u32 = range_whole,

    const byte_bits = 8;
    const range_whole = 255;
    /// Bits read ahead at the most: `value` keeps the decision's 8 above them, in 64.
    const ahead_most = 48;
    /// The bytes past a partition's end its last decisions may read: the two the RFC's
    /// decoder reads before its first (7.3). A partition cut shorter reads further.
    const end_slack = 2;
    const even_odds = 128;

    fn init(data: []const u8) BoolReader {
        assert(data.len <= std.math.maxInt(u32));
        const reader: BoolReader = .{ .data = data };
        assert(reader.bits < 0);
        return reader;
    }

    /// Reads bytes ahead until `ahead_most` bits are, zeros past the data.
    fn load(reader: *BoolReader) void {
        assert(reader.bits < ahead_most);
        for (0..(ahead_most + byte_bits) / byte_bits) |_| {
            if (reader.bits >= ahead_most) break;
            var byte: u8 = 0;
            if (reader.at < reader.data.len) {
                byte = reader.data[reader.at];
                reader.at += 1;
            } else {
                reader.past_end += 1;
            }
            reader.value = reader.value << byte_bits | byte;
            reader.bits += byte_bits;
        }
        assert(reader.bits >= 0);
    }

    /// A bool whose chance of being false is `probability` / 256 (7.3, `read_bool`).
    fn read(reader: *BoolReader, probability: u8) bool {
        if (reader.bits < 0) reader.load();
        assert(reader.range >= even_odds);
        assert(reader.range <= range_whole);
        const split = 1 + (((reader.range - 1) * probability) >> byte_bits);
        const split_at = @as(u64, split) << @intCast(reader.bits);
        var bit = false;
        if (reader.value >= split_at) {
            reader.range -= split;
            reader.value -= split_at;
            bit = true;
        } else {
            reader.range = split;
        }
        const doublings_to_even_odds = @clz(@as(u8, @intCast(reader.range)));
        reader.range <<= @intCast(doublings_to_even_odds);
        reader.bits -= doublings_to_even_odds;
        return bit;
    }

    /// A flag: a bool at even odds (8, `F`).
    fn flag(reader: *BoolReader) bool {
        return reader.read(even_odds);
    }

    /// An unsigned `count`-bit number, its highest bit first (8, `L(n)`).
    fn literal(reader: *BoolReader, count: u5) u32 {
        assert(count > 0);
        var value: u32 = 0;
        for (0..count) |_| value = value << 1 | @intFromBool(reader.flag());
        assert(value < @as(u64, 1) << count);
        return value;
    }

    /// A magnitude of `count` bits, then its sign, negative when set (9.3, 9.6).
    fn signed(reader: *BoolReader, count: u5) i32 {
        const magnitude: i32 = @intCast(reader.literal(count));
        const value = if (reader.flag()) -magnitude else magnitude;
        assert(@abs(value) < @as(u64, 1) << count);
        return value;
    }

    /// A flag, then if it's set a magnitude of `count` bits and its sign: zero without.
    fn signed_if_flagged(reader: *BoolReader, count: u5) i32 {
        return if (reader.flag()) reader.signed(count) else 0;
    }

    /// Whether the decisions read so far needed more of the data than there is.
    fn ran_out(reader: *const BoolReader) bool {
        assert(reader.at <= reader.data.len);
        const taken = @as(i64, reader.at) + reader.past_end;
        const needed = taken - @divFloor(reader.bits, byte_bits);
        assert(needed >= 0);
        return needed > @as(i64, @intCast(reader.data.len)) + end_slack;
    }
};

/// A tree-coded value (8.1): `tree` the RFC's array of pairs, a positive entry the index
/// of a deeper pair and any other a leaf, negated; `probabilities` one per pair.
fn read_tree(reader: *BoolReader, tree: []const i8, probabilities: []const u8) u8 {
    assert(tree.len == 2 * probabilities.len);
    assert(tree.len > 0);
    var index: u32 = 0;
    const levels_most = probabilities.len;
    for (0..levels_most) |_| {
        const next = tree[index + @intFromBool(reader.read(probabilities[index / 2]))];
        if (next <= 0) return @intCast(-next);
        index = @intCast(next);
    }
    unreachable;
}

/// The luma modes of a macroblock (8.2): the four that predict it whole, and the one
/// that predicts each subblock on its own.
const LumaMode = enum(u8) { dc, vertical, horizontal, true_motion, subblocks };
/// The subblock modes (11.2), in the RFC's order.
const SubblockMode = enum(u8) {
    dc,
    true_motion,
    vertical,
    horizontal,
    down_left,
    down_right,
    vertical_right,
    vertical_left,
    horizontal_down,
    horizontal_up,
};

/// The key frame's luma mode tree and its probabilities (11.2).
const luma_tree = [_]i8{ -4, 2, 4, 6, 0, -1, -2, -3 };
const luma_probabilities = [_]u8{ 145, 156, 163, 128 };
/// The subblock mode tree (11.2).
const subblock_tree = [_]i8{ 0, 2, -1, 4, -2, 6, 8, 12, -3, 10, -5, -6, -4, 14, -7, 16, -8, -9 };
/// The chroma mode tree and a key frame's probabilities (11.4): read past.
const chroma_tree = [_]i8{ 0, 2, -1, 4, -2, -3 };
const chroma_probabilities = [_]u8{ 142, 114, 183 };
/// The segment tree (10).
const segment_tree = [_]i8{ 2, 4, 0, -1, -2, -3 };

comptime {
    assert(luma_tree.len == 2 * luma_probabilities.len);
    assert(subblock_tree.len == 2 * tables.subblock_nodes);
    assert(chroma_tree.len == 2 * chroma_probabilities.len);
    assert(segment_tree.len == 2 * (segment_count - 1));
    assert(@backingInt(LumaMode.subblocks) == 4);
}

/// The subblock mode a macroblock predicted whole stands for, for its neighbours'
/// contexts (11.3, item 4).
fn standing_mode(luma: LumaMode) SubblockMode {
    assert(luma != .subblocks);
    return switch (luma) {
        .dc => .dc,
        .vertical => .vertical,
        .horizontal => .horizontal,
        .true_motion => .true_motion,
        .subblocks => unreachable,
    };
}

/// What the frame header says (9.2 to 9.11, 19.2).
const Header = struct {
    segmentation: Segmentation = .{},
    filter: FilterHeader = .{},
    partition_count: u32 = 1,
    quantizers: Quantizers = .{},
    probabilities: tables.Probabilities = tables.coefficient_defaults,
    /// The chance of a macroblock having coefficients (9.11): null when every one has.
    skip_probability: ?u8 = null,
};

/// Segments (9.3): each segment's quantizer and filter level, absolute or added to the
/// frame's, and the probabilities of the tree each macroblock's is read with.
const Segmentation = struct {
    enabled: bool = false,
    update_map: bool = false,
    absolute: bool = false,
    quantizer: [segment_count]i32 = @splat(0),
    filter_level: [segment_count]i32 = @splat(0),
    tree: [segment_count - 1]u8 = @splat(255),
};

/// The loop filter (9.4): its type, level and sharpness, and the level's adjustments
/// for a key frame's reference frame and for the subblock luma mode.
const FilterHeader = struct {
    simple: bool = false,
    level: u32 = 0,
    sharpness: u32 = 0,
    reference_delta: i32 = 0,
    subblocks_delta: i32 = 0,
};

/// The quantizer indices (9.6): the base, and each other's delta from it.
const Quantizers = struct {
    base: i32 = 0,
    y_dc: i32 = 0,
    y2_dc: i32 = 0,
    y2_ac: i32 = 0,
    uv_dc: i32 = 0,
    uv_ac: i32 = 0,
};

/// The frame header, read from the first partition (19.2): refused when it isn't one a
/// key frame has.
fn read_header(reader: *BoolReader) Error!Header {
    var header: Header = .{};
    const is_yuv = !reader.flag();
    if (!is_yuv) return error.BadWebp;
    const clamping_needless = reader.flag();
    _ = clamping_needless;
    if (reader.flag()) read_segmentation(reader, &header.segmentation);
    read_filter(reader, &header.filter);
    header.partition_count = @as(u32, 1) << @intCast(reader.literal(2));
    read_quantizers(reader, &header.quantizers);
    const lasts_past_this_frame = reader.flag();
    _ = lasts_past_this_frame;
    read_probabilities(reader, &header.probabilities);
    if (reader.flag()) header.skip_probability = @intCast(reader.literal(8));
    assert(header.partition_count <= partitions_max);
    assert(header.filter.level <= std.math.maxInt(u6));
    return header;
}

/// `update_segmentation()` (19.2).
fn read_segmentation(reader: *BoolReader, segmentation: *Segmentation) void {
    segmentation.enabled = true;
    segmentation.update_map = reader.flag();
    const update_data = reader.flag();
    if (update_data) {
        const stands_alone = reader.flag();
        segmentation.absolute = stands_alone;
        for (&segmentation.quantizer) |*value| value.* = reader.signed_if_flagged(7);
        for (&segmentation.filter_level) |*value| value.* = reader.signed_if_flagged(6);
    }
    if (segmentation.update_map) {
        for (&segmentation.tree) |*probability| {
            probability.* = if (reader.flag()) @intCast(reader.literal(8)) else 255;
        }
    }
    assert(segmentation.enabled);
    assert(segmentation.tree.len == segment_count - 1);
}

/// The filter type, level and sharpness, then `mb_lf_adjustments()` (19.2): of the
/// adjustments only the intra frame's and the subblock mode's matter to a key frame.
fn read_filter(reader: *BoolReader, filter: *FilterHeader) void {
    filter.simple = reader.flag();
    filter.level = reader.literal(6);
    filter.sharpness = reader.literal(3);
    const adjust = reader.flag();
    if (adjust and reader.flag()) {
        const reference_count = 4;
        const mode_count = 4;
        for (0..reference_count) |index| {
            const delta = reader.signed_if_flagged(6);
            if (index == 0) filter.reference_delta = delta;
        }
        for (0..mode_count) |index| {
            const delta = reader.signed_if_flagged(6);
            if (index == 0) filter.subblocks_delta = delta;
        }
    }
    assert(filter.level < 1 << 6);
    assert(filter.sharpness < 1 << 3);
}

/// `quant_indices()` (19.2).
fn read_quantizers(reader: *BoolReader, quantizers: *Quantizers) void {
    quantizers.base = @intCast(reader.literal(7));
    quantizers.y_dc = reader.signed_if_flagged(4);
    quantizers.y2_dc = reader.signed_if_flagged(4);
    quantizers.y2_ac = reader.signed_if_flagged(4);
    quantizers.uv_dc = reader.signed_if_flagged(4);
    quantizers.uv_ac = reader.signed_if_flagged(4);
    assert(quantizers.base < tables.quantizer_indices);
    assert(@abs(quantizers.uv_ac) < 1 << 4);
}

/// `token_prob_update()` (13.4), over the defaults.
fn read_probabilities(reader: *BoolReader, probabilities: *tables.Probabilities) void {
    const updates = std.mem.asBytes(&tables.coefficient_updates);
    const each = std.mem.asBytes(probabilities);
    assert(updates.len == each.len);
    for (each, updates) |*probability, chance| {
        if (reader.read(chance)) probability.* = @intCast(reader.literal(8));
    }
    assert(each.len == @sizeOf(tables.Probabilities));
}

/// A segment's dequantization factors, DC's then AC's (14.1, `dequant_init`): luma's,
/// the luma DCs' (Y2) and chroma's.
const Dequant = struct { y: [2]i32, y2: [2]i32, uv: [2]i32 };

/// How the tables' factors are scaled and kept for the luma DCs' block (Y2) and for chroma
/// (14.1, `dequant_init`).
const y2_dc_times = 2;
const y2_ac_hundredths = 155;
const y2_ac_least = 8;
const uv_dc_most = 132;

/// The factors of a segment whose quantizer index is `index`.
fn dequant_of(index: i32, quantizers: *const Quantizers) Dequant {
    const y2_ac = ac_factor(index + quantizers.y2_ac) * y2_ac_hundredths;
    const dequant: Dequant = .{
        .y = .{ dc_factor(index + quantizers.y_dc), ac_factor(index) },
        .y2 = .{
            dc_factor(index + quantizers.y2_dc) * y2_dc_times,
            @max(@divTrunc(y2_ac, 100), y2_ac_least),
        },
        .uv = .{
            @min(dc_factor(index + quantizers.uv_dc), uv_dc_most),
            ac_factor(index + quantizers.uv_ac),
        },
    };
    assert(dequant.y[0] > 0);
    assert(dequant.y2[1] >= y2_ac_least);
    return dequant;
}

fn dc_factor(index: i32) i32 {
    return tables.dc_quantizers[@intCast(std.math.clamp(index, 0, tables.quantizer_indices - 1))];
}

fn ac_factor(index: i32) i32 {
    return tables.ac_quantizers[@intCast(std.math.clamp(index, 0, tables.quantizer_indices - 1))];
}

/// A macroblock's loop filter (15.4), at its level: none at level 0 (15).
const Strength = struct {
    level: u32 = 0,
    interior: i32 = 0,
    hev_threshold: i32 = 0,
    macroblock_edge: i32 = 0,
    subblock_edge: i32 = 0,
};

/// The filter's sharpness (15.4): the most the interior limit is only halved at, and what
/// it's kept to less the sharpness; then a key frame's levels of a higher hev threshold.
const sharpness_halved_most = 4;
const interior_sharp_most = 9;
const hev_level_low = 15;
const hev_level_high = 40;

/// The filter of a macroblock of `segment`, predicted by subblocks or not (15.4, 9.3, 9.4):
/// the frame's level or its segment's, adjusted, and kept within 6 bits.
fn strength_of(header: *const Header, segment: u32, subblocks: bool) Strength {
    assert(segment < segment_count);
    const filter = &header.filter;
    var level: i32 = @intCast(filter.level);
    const segmentation = &header.segmentation;
    if (segmentation.enabled) {
        level = segmentation.filter_level[segment];
        if (!segmentation.absolute) level += @intCast(filter.level);
    }
    level += filter.reference_delta;
    if (subblocks) level += filter.subblocks_delta;
    const kept: u32 = @intCast(std.math.clamp(level, 0, std.math.maxInt(u6)));
    if (kept == 0) return .{};
    var interior: i32 = @intCast(kept);
    if (filter.sharpness > 0) {
        interior >>= if (filter.sharpness > sharpness_halved_most) 2 else 1;
        interior = @min(interior, interior_sharp_most - @as(i32, @intCast(filter.sharpness)));
    }
    interior = @max(interior, 1);
    const level_signed: i32 = @intCast(kept);
    var hev_threshold: i32 = 0;
    if (kept >= hev_level_low) hev_threshold = 1;
    if (kept >= hev_level_high) hev_threshold = 2;
    const strength: Strength = .{
        .level = kept,
        .interior = interior,
        .hev_threshold = hev_threshold,
        .macroblock_edge = (level_signed + 2) * 2 + interior,
        .subblock_edge = level_signed * 2 + interior,
    };
    assert(strength.interior >= 1);
    assert(strength.macroblock_edge > strength.subblock_edge);
    return strength;
}

/// Which of a block's neighbours had coefficients (13.3): the 4 luma blocks, 2 of each
/// chroma plane's and the luma DCs' block along one side of a macroblock.
const NonZero = struct {
    y: [subblocks_across]bool = @splat(false),
    u: [chroma_across]bool = @splat(false),
    v: [chroma_across]bool = @splat(false),
    y2: bool = false,
};

/// What a macroblock's neighbour along one side leaves it: its subblock modes along
/// that side (11.3) and which of its blocks there had coefficients.
const Side = struct {
    modes: [subblocks_across]SubblockMode = @splat(.dc),
    nonzero: NonZero = .{},
};

/// A macroblock's prediction record (19.3).
const Macroblock = struct {
    segment: u32,
    skip: bool,
    luma: LumaMode,
    /// Each subblock's mode, in raster order: read, or the one the luma mode stands for.
    modes: [subblock_count]SubblockMode,
};

/// What a macroblock's filter needs: its strength, and whether its subblocks' edges are
/// filtered too (15.1).
const MacroblockFilter = struct { strength: Strength, inner: bool };

/// A frame under way: its size in macroblocks, what its header settles, its token
/// partitions, and the memory its rows are reconstructed and filtered in.
const Frame = struct {
    size: rows.Size,
    columns: u32,
    rows: u32,
    header: *const Header,
    dequant: [segment_count]Dequant,
    /// Each segment's filter, for a macroblock predicted whole and by subblocks.
    strengths: [segment_count][2]Strength,
    partitions: [partitions_max]BoolReader = undefined,
    partition_count: u32,
    /// Two rows of macroblocks' luma, `columns` macroblocks wide: the last row
    /// filtered, then the row under way.
    window: []u8,
    /// The unfiltered last line of the row of macroblocks above.
    top: []u8,
    /// Each column's neighbour above.
    above: []Side,
    /// The row under way's macroblocks' filters.
    filters: []MacroblockFilter,

    fn init(work: Allocator, size: rows.Size, header: *const Header) Error!Frame {
        assert(size.width > 0);
        assert(size.height > 0);
        const columns = div_ceil(u32, size.width, macroblock_side);
        const line_bytes = columns * macroblock_side;
        var frame: Frame = .{
            .size = size,
            .columns = columns,
            .rows = div_ceil(u32, size.height, macroblock_side),
            .header = header,
            .dequant = undefined,
            .strengths = undefined,
            .partition_count = header.partition_count,
            .window = try work.alloc(u8, window_rows * line_bytes),
            .top = try work.alloc(u8, line_bytes),
            .above = try work.alloc(Side, columns),
            .filters = try work.alloc(MacroblockFilter, columns),
        };
        @memset(frame.above, .{});
        for (0..segment_count) |segment| {
            const segmentation = &header.segmentation;
            var index = header.quantizers.base;
            if (segmentation.enabled) {
                index = segmentation.quantizer[segment];
                if (!segmentation.absolute) index += header.quantizers.base;
            }
            frame.dequant[segment] = dequant_of(index, &header.quantizers);
            for (0..2) |subblocks| {
                frame.strengths[segment][subblocks] =
                    strength_of(header, @intCast(segment), subblocks == 1);
            }
        }
        assert(frame.rows * macroblock_side >= size.height);
        return frame;
    }

    fn stride(frame: *const Frame) u32 {
        return frame.columns * macroblock_side;
    }

    /// The token partitions in `data`, after the first (9.5): each's size in 3 bytes but the
    /// last's, which is the rest. One past the data's end is read as far as it goes.
    fn split_partitions(frame: *Frame, data: []const u8) Error!void {
        const count = frame.partition_count;
        assert(count >= 1);
        assert(count <= partitions_max);
        const sizes_bytes = 3 * (count - 1);
        if (data.len < sizes_bytes) return error.BadWebp;
        var rest = data[sizes_bytes..];
        for (0..count - 1) |index| {
            const size_at = data[3 * index ..][0..3];
            const size = std.mem.readInt(u24, size_at, .little);
            const kept = @min(size, rest.len);
            frame.partitions[index] = .init(rest[0..kept]);
            rest = rest[kept..];
        }
        frame.partitions[count - 1] = .init(rest);
    }

    /// Reads and reconstructs row `row` of macroblocks into the window's second half,
    /// unfiltered, each macroblock's filter kept.
    fn reconstruct_row(frame: *Frame, first: *BoolReader, tokens: *BoolReader, row: u32) void {
        assert(row < frame.rows);
        var left: Side = .{};
        for (0..frame.columns) |column_index| {
            const column: u32 = @intCast(column_index);
            const above = &frame.above[column];
            const macroblock = read_macroblock(first, frame.header, above, &left);
            var residue: Residue = undefined;
            const probabilities = &frame.header.probabilities;
            const dequant = &frame.dequant[macroblock.segment];
            if (macroblock.skip) {
                residue.clear(&macroblock, &above.nonzero, &left.nonzero);
            } else {
                residue.read(tokens, probabilities, &macroblock, dequant, above, &left);
            }
            var local: Local = undefined;
            frame.edges_into(&local, column, row);
            local.reconstruct(&macroblock, &residue, column, row);
            frame.place(&local, column);
            const subblocks = macroblock.luma == .subblocks;
            frame.filters[column] = .{
                .strength = frame.strengths[macroblock.segment][@intFromBool(subblocks)],
                .inner = subblocks or residue.nonzero,
            };
        }
        assert(left.modes.len == subblocks_across);
    }

    /// The samples a macroblock is predicted from, into `local`'s first row and column, as the
    /// frame's edges have them (12.2, 12.3): the row above's last line unfiltered.
    fn edges_into(frame: *const Frame, local: *Local, column: u32, row: u32) void {
        assert(column < frame.columns);
        assert(row < frame.rows);
        const x = column * macroblock_side;
        const line = local.samples[0..Local.stride];
        if (row == 0) {
            @memset(line, above_frame);
        } else {
            line[0] = if (column == 0) left_of_frame else frame.top[x - 1];
            @memcpy(line[1..][0..macroblock_side], frame.top[x..][0..macroblock_side]);
            const right = line[1 + macroblock_side ..][0..subblock_side];
            if (column + 1 < frame.columns) {
                @memcpy(right, frame.top[x + macroblock_side ..][0..subblock_side]);
            } else {
                @memset(right, frame.top[x + macroblock_side - 1]);
            }
        }
        const under_way = macroblock_side * frame.stride();
        for (0..macroblock_side) |line_index| {
            const at = under_way + line_index * frame.stride() + x;
            const left = if (column == 0) left_of_frame else frame.window[at - 1];
            local.samples[Local.index(@intCast(line_index + 1), 0)] = left;
        }
    }

    /// A reconstructed macroblock's luma, from `local` into the window's row under way.
    fn place(frame: *Frame, local: *const Local, column: u32) void {
        assert(column < frame.columns);
        const stride_now = frame.stride();
        const x = column * macroblock_side;
        for (0..macroblock_side) |line_index| {
            const target = frame.window[(macroblock_side + line_index) * stride_now + x ..];
            const source = local.samples[Local.index(@intCast(line_index + 1), 1)..];
            @memcpy(target[0..macroblock_side], source[0..macroblock_side]);
        }
        assert(x + macroblock_side <= stride_now);
    }

    /// The row under way's last line, unfiltered, kept for the row below's prediction.
    fn save_top(frame: *Frame) void {
        const stride_now = frame.stride();
        const last = (window_rows - 1) * stride_now;
        @memcpy(frame.top, frame.window[last..][0..stride_now]);
        assert(frame.top.len == stride_now);
    }

    /// The loop filter over row `row`, in the window's second half, macroblock by macroblock
    /// (15.1), each one's top edge reaching into the row above. None at level 0.
    fn filter_row(frame: *Frame, row: u32) void {
        assert(row < frame.rows);
        if (frame.header.filter.level == 0) return;
        const simple = frame.header.filter.simple;
        const stride_now = frame.stride();
        const under_way = macroblock_side * stride_now;
        for (frame.filters, 0..) |filter, column_index| {
            if (filter.strength.level == 0) continue;
            const x: u32 = @intCast(column_index * macroblock_side);
            const corner = under_way + x;
            const across: Edge = .{ .at = corner, .step = 1, .along = stride_now };
            const down: Edge = .{ .at = corner, .step = stride_now, .along = 1 };
            const strength = filter.strength;
            const window = frame.window;
            if (column_index > 0) filter_edge(window, across, strength, .macroblock, simple);
            if (filter.inner) filter_inner(window, across, subblock_side, strength, simple);
            if (row > 0) filter_edge(window, down, strength, .macroblock, simple);
            const lines_apart = subblock_side * stride_now;
            if (filter.inner) filter_inner(window, down, lines_apart, strength, simple);
        }
        assert(frame.window.len == window_rows * stride_now);
    }

    /// Hands on the lines of macroblock row `row`, waiting in the window's first half, cropped
    /// to the picture (9.1), counted in `emitted`.
    fn emit_waiting(frame: *const Frame, out: anytype, row: u32, emitted: *u32) void {
        assert(row < frame.rows);
        assert(emitted.* == row * macroblock_side);
        const stride_now = frame.stride();
        const lines = @min(macroblock_side, frame.size.height - emitted.*);
        for (0..lines) |line| {
            out.put_row(frame.window[line * stride_now ..][0..frame.size.width]);
        }
        emitted.* += lines;
        assert(emitted.* <= frame.size.height);
    }

    /// The row under way, filtered, made the one waiting: copied to the window's first
    /// half, where the row below's filter reaches it.
    fn shift_window(frame: *Frame) void {
        const half = macroblock_side * frame.stride();
        assert(frame.window.len == 2 * half);
        @memcpy(frame.window[0..half], frame.window[half..]);
    }
};

/// A macroblock's prediction record (19.3), its chroma mode read past. The modes along its
/// right and lower sides are left in `left` and `above` for the macroblocks after it.
fn read_macroblock(
    reader: *BoolReader,
    header: *const Header,
    above: *Side,
    left: *Side,
) Macroblock {
    var macroblock: Macroblock = .{
        .segment = 0,
        .skip = false,
        .luma = .dc,
        .modes = undefined,
    };
    const segmentation = &header.segmentation;
    if (segmentation.update_map) {
        macroblock.segment = read_tree(reader, &segment_tree, &segmentation.tree);
    }
    if (header.skip_probability) |probability| macroblock.skip = reader.read(probability);
    macroblock.luma = @fromBackingInt(read_tree(reader, &luma_tree, &luma_probabilities));
    if (macroblock.luma == .subblocks) {
        for (0..subblock_count) |index| {
            const across = index % subblocks_across;
            const down = index / subblocks_across;
            const probabilities = &tables.subblock_mode_probabilities[
                @backingInt(above.modes[across])
            ][@backingInt(left.modes[down])];
            const read = read_tree(reader, &subblock_tree, probabilities);
            const mode: SubblockMode = @fromBackingInt(read);
            macroblock.modes[index] = mode;
            above.modes[across] = mode;
            left.modes[down] = mode;
        }
    } else {
        const mode = standing_mode(macroblock.luma);
        @memset(&macroblock.modes, mode);
        @memset(&above.modes, mode);
        @memset(&left.modes, mode);
    }
    _ = read_tree(reader, &chroma_tree, &chroma_probabilities);
    assert(macroblock.segment < segment_count);
    const last_column = left.modes[subblocks_across - 1];
    const last_row = above.modes[subblocks_across - 1];
    assert(last_column == macroblock.modes[subblock_count - 1]);
    assert(last_row == macroblock.modes[subblock_count - 1]);
    return macroblock;
}

/// The positions' bands (13.3), and the order they're in the block, the zigzag (13).
/// The coefficient tokens' tree (13.2) is read by hand (`read_block`).
const bands = [coefficient_count]u8{ 0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7 };
const zigzag = [coefficient_count]u8{ 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15 };
/// The extra bits' probabilities of the tokens `dct_cat1` to `dct_cat6`, and the least
/// value each stands for (13.2).
const category_probabilities = [_][]const u8{
    &.{159},
    &.{ 165, 145 },
    &.{ 173, 148, 140 },
    &.{ 176, 155, 140, 135 },
    &.{ 180, 157, 141, 134, 130 },
    &.{ 254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129 },
};
const category_bases = [_]i32{ 5, 7, 11, 19, 35, 67 };
/// The block types the coefficient probabilities are kept by (13.3).
const BlockType = enum(u8) { y_after_y2, y2, chroma, y_whole };
/// One block type's coefficient probabilities: by band, context and the tree's node.
const TypeProbabilities = [tables.bands][tables.contexts][tables.token_nodes]u8;

/// The most a token's magnitude comes to, its last category's extra bits all set, and the
/// most it's dequantized by.
const magnitude_most = most: {
    const last = category_bases.len - 1;
    break :most category_bases[last] + (1 << category_probabilities[last].len) - 1;
};
const factor_most = most: {
    const last = tables.quantizer_indices - 1;
    const dc_most = tables.dc_quantizers[last] * y2_dc_times;
    const ac_most = @divTrunc(tables.ac_quantizers[last] * y2_ac_hundredths, 100);
    break :most @max(dc_most, ac_most);
};

comptime {
    assert(magnitude_most == 2114);
    assert(magnitude_most * factor_most <= std.math.maxInt(i32));
    assert(category_probabilities.len == category_bases.len);
    assert(bands.len == coefficient_count);
    var seen: [coefficient_count]bool = @splat(false);
    for (zigzag) |position| seen[position] = true;
    for (seen) |each| assert(each);
}

/// The tokens of a block (13.2, 13.3) from position `first`, `context_first` how many of its
/// neighbours had any, dequantized by `factors` (DC's, AC's) into `out`: the position after.
fn read_block(
    reader: *BoolReader,
    probabilities: *const TypeProbabilities,
    first: u32,
    context_first: u32,
    factors: [2]i32,
    out: *Block,
) u32 {
    assert(first <= 1);
    assert(context_first < tables.contexts);
    var context = context_first;
    var after_zero = false;
    for (first..coefficient_count) |position| {
        const node = &probabilities[bands[position]][context];
        const may_end = !after_zero;
        if (may_end and !reader.read(node[0])) return @intCast(position);
        if (!reader.read(node[1])) {
            context = 0;
            after_zero = true;
            continue;
        }
        const magnitude = read_magnitude(reader, node);
        context = if (magnitude == 1) 1 else 2;
        after_zero = false;
        const value = if (reader.flag()) -magnitude else magnitude;
        out[zigzag[position]] = @truncate(value * factors[@intFromBool(position > 0)]);
    }
    return coefficient_count;
}

/// A token's magnitude past `DCT_0` (13.2): the tree below its node 4, and a
/// category's extra bits.
fn read_magnitude(reader: *BoolReader, node: *const [tables.token_nodes]u8) i32 {
    if (!reader.read(node[2])) return 1;
    if (!reader.read(node[3])) {
        if (!reader.read(node[4])) return 2;
        return 3 + @as(i32, @intFromBool(reader.read(node[5])));
    }
    var category: u32 = 0;
    if (!reader.read(node[6])) {
        category = @intFromBool(reader.read(node[7]));
    } else if (!reader.read(node[8])) {
        category = 2 + @as(u32, @intFromBool(reader.read(node[9])));
    } else {
        category = 4 + @as(u32, @intFromBool(reader.read(node[10])));
    }
    assert(category < category_bases.len);
    var extra: i32 = 0;
    for (category_probabilities[category]) |probability| {
        extra = 2 * extra + @intFromBool(reader.read(probability));
    }
    const magnitude = category_bases[category] + extra;
    assert(magnitude >= category_bases[0]);
    assert(magnitude <= magnitude_most);
    return magnitude;
}

/// A macroblock's luma residue: each subblock's dequantized coefficients in raster order, and
/// whether any block had any, for the loop filter to filter its inner edges (15.1).
const Residue = struct {
    y: [subblock_count]Block,
    nonzero: bool,

    /// A macroblock without coefficients (11.1): none for its neighbours' contexts either, but
    /// the luma DCs' of one predicted by subblocks, which has no such block to leave.
    fn clear(
        residue: *Residue,
        macroblock: *const Macroblock,
        above: *NonZero,
        left: *NonZero,
    ) void {
        assert(macroblock.skip);
        residue.* = .{ .y = @splat(@splat(0)), .nonzero = false };
        const y2_above = above.y2;
        const y2_left = left.y2;
        above.* = .{};
        left.* = .{};
        if (macroblock.luma == .subblocks) {
            above.y2 = y2_above;
            left.y2 = y2_left;
        }
        assert(!residue.nonzero);
    }

    /// A macroblock's coefficients (19.3, `residual_data()`), chroma's read past. The contexts
    /// along its sides are left in `above` and `left`.
    fn read(
        residue: *Residue,
        reader: *BoolReader,
        probabilities: *const tables.Probabilities,
        macroblock: *const Macroblock,
        dequant: *const Dequant,
        above: *Side,
        left: *Side,
    ) void {
        assert(!macroblock.skip);
        residue.* = .{ .y = @splat(@splat(0)), .nonzero = false };
        var luma_type: BlockType = .y_whole;
        var first: u32 = 0;
        if (macroblock.luma != .subblocks) {
            const dcs = &probabilities[@backingInt(BlockType.y2)];
            residue.read_dcs(reader, dcs, dequant, above, left);
            luma_type = .y_after_y2;
            first = 1;
        }
        const luma = &probabilities[@backingInt(luma_type)];
        for (&residue.y, 0..) |*block, index| {
            const across = index % subblocks_across;
            const down = index / subblocks_across;
            const context = @as(u32, @intFromBool(above.nonzero.y[across])) +
                @intFromBool(left.nonzero.y[down]);
            const end = read_block(reader, luma, first, context, dequant.y, block);
            const had = end > first;
            above.nonzero.y[across] = had;
            left.nonzero.y[down] = had;
            if (had or block[0] != 0) residue.nonzero = true;
        }
        const chroma = &probabilities[@backingInt(BlockType.chroma)];
        const nonzero = &above.nonzero;
        const u = read_chroma(reader, chroma, dequant, &nonzero.u, &left.nonzero.u);
        const v = read_chroma(reader, chroma, dequant, &nonzero.v, &left.nonzero.v);
        if (u or v) residue.nonzero = true;
        assert(first <= 1);
    }

    /// The luma DCs' block (13, 14.3), each subblock's DC.
    fn read_dcs(
        residue: *Residue,
        reader: *BoolReader,
        probabilities: *const TypeProbabilities,
        dequant: *const Dequant,
        above: *Side,
        left: *Side,
    ) void {
        var dcs: Block = @splat(0);
        const context = @as(u32, @intFromBool(above.nonzero.y2)) +
            @intFromBool(left.nonzero.y2);
        const end = read_block(reader, probabilities, 0, context, dequant.y2, &dcs);
        above.nonzero.y2 = end > 0;
        left.nonzero.y2 = end > 0;
        const spread = inverse_walsh(&dcs);
        for (&residue.y, spread) |*block, dc| block[0] = dc;
        assert(spread.len == subblock_count);
        assert(context < tables.contexts);
    }
};

/// A chroma plane's 4 blocks of a macroblock, read past: whether any had coefficients.
fn read_chroma(
    reader: *BoolReader,
    probabilities: *const TypeProbabilities,
    dequant: *const Dequant,
    above: *[chroma_across]bool,
    left: *[chroma_across]bool,
) bool {
    var any = false;
    for (0..chroma_across * chroma_across) |index| {
        const across = index % chroma_across;
        const down = index / chroma_across;
        var unused: Block = undefined;
        const context = @as(u32, @intFromBool(above[across])) + @intFromBool(left[down]);
        assert(context < tables.contexts);
        const end = read_block(reader, probabilities, 0, context, dequant.uv, &unused);
        above[across] = end > 0;
        left[down] = end > 0;
        any = any or end > 0;
    }
    assert(above.len == chroma_across);
    return any;
}

/// The inverse Walsh-Hadamard transform of the luma DCs' block (14.3): each luma
/// subblock's DC, in raster order.
fn inverse_walsh(input: *const Block) Block {
    var middle: [coefficient_count]i32 = undefined;
    for (0..subblock_side) |i| {
        const a1 = @as(i32, input[i]) + input[12 + i];
        const b1 = @as(i32, input[4 + i]) + input[8 + i];
        const c1 = @as(i32, input[4 + i]) - input[8 + i];
        const d1 = @as(i32, input[i]) - input[12 + i];
        middle[i] = a1 + b1;
        middle[4 + i] = c1 + d1;
        middle[8 + i] = a1 - b1;
        middle[12 + i] = d1 - c1;
    }
    var output: Block = undefined;
    for (0..subblock_side) |i| {
        const line = middle[4 * i ..][0..4];
        const a1 = line[0] + line[3];
        const b1 = line[1] + line[2];
        const c1 = line[1] - line[2];
        const d1 = line[0] - line[3];
        // RFC 6386, 14.3
        output[4 * i] = @truncate((a1 + b1 + 3) >> 3);
        output[4 * i + 1] = @truncate((c1 + d1 + 3) >> 3);
        output[4 * i + 2] = @truncate((a1 - b1 + 3) >> 3);
        output[4 * i + 3] = @truncate((d1 - c1 + 3) >> 3);
    }
    assert(output.len == coefficient_count);
    assert(middle.len == coefficient_count);
    return output;
}

/// The 16-bit fixed-point multipliers of the inverse DCT (14.4): sqrt(2) cos(pi/8) less
/// one, and sqrt(2) sin(pi/8).
const cos_less_one = 20091;
const sin_times = 35468;

/// A value times one of those, in 64 bits: a damaged picture's sums run past 32.
fn times_cos(value: i32) i32 {
    return value + @as(i32, @intCast((@as(i64, value) * cos_less_one) >> 16));
}

fn times_sin(value: i32) i32 {
    return @intCast((@as(i64, value) * sin_times) >> 16);
}

/// The inverse DCT of a subblock's coefficients (14.4, `short_idct4x4llm_c`), into
/// `out` in raster order: false, and `out` untouched, when every coefficient is zero.
fn inverse_dct(input: *const Block, out: *[coefficient_count]i32) bool {
    var any_ac = false;
    for (input[1..]) |value| any_ac = any_ac or value != 0;
    if (!any_ac) {
        if (input[0] == 0) return false;
        @memset(out, dc_alone_spread(input[0]));
        return true;
    }
    inverse_dct_whole(input, out);
    return true;
}

/// What the transform gives everywhere for a DC alone.
fn dc_alone_spread(dc: i16) i32 {
    return (@as(i32, dc) + 4) >> 3;
}

fn inverse_dct_whole(input: *const Block, out: *[coefficient_count]i32) void {
    var middle: [coefficient_count]i32 = undefined;
    for (0..subblock_side) |i| {
        const a1 = @as(i32, input[i]) + input[8 + i];
        const b1 = @as(i32, input[i]) - input[8 + i];
        const c1 = times_sin(input[4 + i]) - times_cos(input[12 + i]);
        const d1 = times_cos(input[4 + i]) + times_sin(input[12 + i]);
        middle[i] = a1 + d1;
        middle[12 + i] = a1 - d1;
        middle[4 + i] = b1 + c1;
        middle[8 + i] = b1 - c1;
    }
    for (0..subblock_side) |i| {
        const line = middle[4 * i ..][0..4];
        const a1 = line[0] + line[2];
        const b1 = line[0] - line[2];
        const c1 = times_sin(line[1]) - times_cos(line[3]);
        const d1 = times_cos(line[1]) + times_sin(line[3]);
        out[4 * i] = (a1 + d1 + 4) >> 3;
        out[4 * i + 3] = (a1 - d1 + 4) >> 3;
        out[4 * i + 1] = (b1 + c1 + 4) >> 3;
        out[4 * i + 2] = (b1 - c1 + 4) >> 3;
    }
    assert(middle.len == coefficient_count);
    assert(out.len == coefficient_count);
}

fn clamp_byte(value: i32) u8 {
    return @intCast(std.math.clamp(value, 0, std.math.maxInt(u8)));
}

fn average2(x: i32, y: i32) i32 {
    return (x + y + 1) >> 1;
}

fn average3(x: i32, y: i32, z: i32) i32 {
    return (x + y + y + z + 2) >> 2;
}

/// A macroblock reconstructed with the samples it's predicted from (12.3): the line above it,
/// from above-left to the 4 above-right, then its own, each after the sample to its left.
const Local = struct {
    samples: [lines * stride]u8,

    const stride = 1 + macroblock_side + subblock_side;
    const lines = 1 + macroblock_side;

    fn index(line: u32, column: u32) u32 {
        assert(line < lines);
        assert(column < stride);
        return line * stride + column;
    }

    /// Predicts the macroblock and adds its residue (12, 14.5): whole, or a subblock at
    /// a time, each predicted from those before it.
    fn reconstruct(
        local: *Local,
        macroblock: *const Macroblock,
        residue: *const Residue,
        column: u32,
        row: u32,
    ) void {
        if (macroblock.skip) assert(!residue.nonzero);
        if (macroblock.luma != .subblocks) {
            local.predict_whole(macroblock.luma, column > 0, row > 0);
            for (&residue.y, 0..) |*block, index_block| {
                local.add_residue(@intCast(index_block), block);
            }
            return;
        }
        // RFC 6386, 12.3
        const above_right_at = Local.index(0, 1 + macroblock_side);
        for (1..subblocks_across) |down| {
            const line: u32 = @intCast(down * subblock_side);
            const target = Local.index(line, 1 + macroblock_side);
            @memcpy(
                local.samples[target..][0..subblock_side],
                local.samples[above_right_at..][0..subblock_side],
            );
        }
        for (macroblock.modes, &residue.y, 0..) |mode, *block, index_block| {
            local.predict_subblock(@intCast(index_block), mode);
            local.add_residue(@intCast(index_block), block);
        }
        assert(macroblock.luma == .subblocks);
    }

    /// The 16 x 16 prediction of `mode` (12.2, 12.3).
    fn predict_whole(local: *Local, mode: LumaMode, has_left: bool, has_above: bool) void {
        assert(mode != .subblocks);
        var above: [macroblock_side]u8 = undefined;
        @memcpy(&above, local.samples[Local.index(0, 1)..][0..macroblock_side]);
        const corner: i32 = local.samples[Local.index(0, 0)];
        const dc = if (mode == .dc) local.dc_whole(has_left, has_above) else dc_alone;
        for (0..macroblock_side) |line_index| {
            const line: u32 = @intCast(line_index + 1);
            const left = local.samples[Local.index(line, 0)];
            const target = local.samples[Local.index(line, 1)..][0..macroblock_side];
            switch (mode) {
                .dc => @memset(target, dc),
                .vertical => @memcpy(target, &above),
                .horizontal => @memset(target, left),
                .true_motion => for (target, above) |*sample, up| {
                    sample.* = clamp_byte(@as(i32, left) + up - corner);
                },
                .subblocks => unreachable,
            }
        }
        assert(above.len == macroblock_side);
    }

    /// A whole macroblock's DC prediction (12.2): the mean of its samples above and to the
    /// left, of one side's at the frame's top or left edge, or `dc_alone` in its corner.
    fn dc_whole(local: *const Local, has_left: bool, has_above: bool) u8 {
        var sum: u32 = 0;
        var count: u32 = 0;
        if (has_above) {
            const above = local.samples[Local.index(0, 1)..][0..macroblock_side];
            for (above) |sample| sum += sample;
            count += macroblock_side;
        }
        if (has_left) {
            for (1..macroblock_side + 1) |line| {
                sum += local.samples[Local.index(@intCast(line), 0)];
            }
            count += macroblock_side;
        }
        if (count == 0) return dc_alone;
        const shift = std.math.log2_int(u32, count);
        assert(@as(u32, 1) << shift == count);
        const mean = (sum + count / 2) >> shift;
        assert(mean <= std.math.maxInt(u8));
        return @intCast(mean);
    }

    /// Subblock `index_block`'s prediction in `mode` (12.3): from the 8 samples above it
    /// (4 above, 4 above-right), the 4 to its left, and the one above-left.
    fn predict_subblock(local: *Local, index_block: u32, mode: SubblockMode) void {
        assert(index_block < subblock_count);
        const line: u32 = 1 + (index_block / subblocks_across) * subblock_side;
        const column: u32 = 1 + (index_block % subblocks_across) * subblock_side;
        var edge: SubblockEdge = undefined;
        const left_bottom_up = edge[0..subblock_side];
        for (left_bottom_up, 0..) |*sample, i| {
            const down: u32 = @intCast(subblock_side - 1 - i);
            sample.* = local.samples[Local.index(line + down, column - 1)];
        }
        const corner_and_above = edge[subblock_side..];
        const above_at = Local.index(line - 1, column - 1);
        for (corner_and_above, 0..) |*sample, i| sample.* = local.samples[above_at + i];
        var block: Subblock = undefined;
        subblock_prediction(&block, &edge, mode);
        for (block, 0..) |values, down| {
            const at = Local.index(line + @as(u32, @intCast(down)), column);
            for (local.samples[at..][0..subblock_side], values) |*sample, value| {
                sample.* = @intCast(value);
            }
        }
        assert(edge.len == 3 * subblock_side + 1);
    }

    /// Adds a subblock's residue, inverse-transformed (14.4, 14.5), clamped to a byte.
    fn add_residue(
        local: *Local,
        index_block: u32,
        coefficients: *const Block,
    ) void {
        assert(index_block < subblock_count);
        const line: u32 = 1 + (index_block / subblocks_across) * subblock_side;
        const column: u32 = 1 + (index_block % subblocks_across) * subblock_side;
        var residue: [coefficient_count]i32 = undefined;
        const any = inverse_dct(coefficients, &residue);
        if (!any) return;
        for (0..subblock_side) |down| {
            const at = Local.index(line + @as(u32, @intCast(down)), column);
            const values = residue[down * subblock_side ..][0..subblock_side];
            for (local.samples[at..][0..subblock_side], values) |*sample, value| {
                sample.* = clamp_byte(@as(i32, sample.*) + value);
            }
        }
        assert(line + subblock_side <= Local.lines);
    }
};

/// A subblock's samples, line by line.
const Subblock = [subblock_side][subblock_side]i32;
/// A subblock's edge, the RFC's E (12.3): the left column bottom up, the corner, the 4 above
/// and the 4 above-right. The RFC's A[i] is `[5 + i]` and its L[i] is `[3 - i]`.
const SubblockEdge = [3 * subblock_side + 1]i32;
const corner_at = subblock_side;
const above_from = subblock_side + 1;

/// A subblock's prediction in `mode` (12.3, `subblock_intra_predict`).
fn subblock_prediction(block: *Subblock, e: *const SubblockEdge, mode: SubblockMode) void {
    const a = e[above_from..];
    switch (mode) {
        .dc => {
            var sum: i32 = 4;
            for (0..subblock_side) |i| sum += a[i] + e[3 - i];
            for (block) |*line| @memset(line, sum >> 3);
        },
        .true_motion => for (block, 0..) |*line, r| {
            for (line, 0..) |*value, c| value.* = clamp_byte(e[3 - r] + a[c] - e[corner_at]);
        },
        .vertical => for (0..subblock_side) |c| {
            const smoothed = average3(e[corner_at + c], a[c], a[c + 1]);
            for (block) |*line| line[c] = smoothed;
        },
        .horizontal => {
            const corner = e[corner_at];
            const l = [_]i32{ e[3], e[2], e[1], e[0] };
            const lefts = [_]i32{
                average3(corner, l[0], l[1]),
                average3(l[0], l[1], l[2]),
                average3(l[1], l[2], l[3]),
                average3(l[2], l[3], l[3]),
            };
            for (block, lefts) |*line, value| @memset(line, value);
        },
        .down_left, .down_right, .vertical_right => diagonal_prediction(block, e, mode),
        .vertical_left, .horizontal_down, .horizontal_up => diagonal_rest(block, e, mode),
    }
}

/// The diagonal modes down-left, down-right and vertical-right (12.3), each line along
/// its diagonal one value.
fn diagonal_prediction(b: *Subblock, e: *const SubblockEdge, mode: SubblockMode) void {
    const a = e[above_from..];
    switch (mode) {
        .down_left => {
            b[0][0] = average3(a[0], a[1], a[2]);
            b[0][1] = average3(a[1], a[2], a[3]);
            b[1][0] = b[0][1];
            b[0][2] = average3(a[2], a[3], a[4]);
            b[1][1] = b[0][2];
            b[2][0] = b[0][2];
            b[0][3] = average3(a[3], a[4], a[5]);
            b[1][2] = b[0][3];
            b[2][1] = b[0][3];
            b[3][0] = b[0][3];
            b[1][3] = average3(a[4], a[5], a[6]);
            b[2][2] = b[1][3];
            b[3][1] = b[1][3];
            b[2][3] = average3(a[5], a[6], a[7]);
            b[3][2] = b[2][3];
            b[3][3] = average3(a[6], a[7], a[7]);
        },
        .down_right => {
            b[3][0] = average3(e[0], e[1], e[2]);
            b[3][1] = average3(e[1], e[2], e[3]);
            b[2][0] = b[3][1];
            b[3][2] = average3(e[2], e[3], e[4]);
            b[2][1] = b[3][2];
            b[1][0] = b[3][2];
            b[3][3] = average3(e[3], e[4], e[5]);
            b[2][2] = b[3][3];
            b[1][1] = b[3][3];
            b[0][0] = b[3][3];
            b[2][3] = average3(e[4], e[5], e[6]);
            b[1][2] = b[2][3];
            b[0][1] = b[2][3];
            b[1][3] = average3(e[5], e[6], e[7]);
            b[0][2] = b[1][3];
            b[0][3] = average3(e[6], e[7], e[8]);
        },
        .vertical_right => {
            b[3][0] = average3(e[1], e[2], e[3]);
            b[2][0] = average3(e[2], e[3], e[4]);
            b[3][1] = average3(e[3], e[4], e[5]);
            b[1][0] = b[3][1];
            b[2][1] = average2(e[4], e[5]);
            b[0][0] = b[2][1];
            b[3][2] = average3(e[4], e[5], e[6]);
            b[1][1] = b[3][2];
            b[2][2] = average2(e[5], e[6]);
            b[0][1] = b[2][2];
            b[3][3] = average3(e[5], e[6], e[7]);
            b[1][2] = b[3][3];
            b[2][3] = average2(e[6], e[7]);
            b[0][2] = b[2][3];
            b[1][3] = average3(e[6], e[7], e[8]);
            b[0][3] = average2(e[7], e[8]);
        },
        else => unreachable,
    }
}

/// The diagonal modes vertical-left, horizontal-down and horizontal-up (12.3).
fn diagonal_rest(b: *Subblock, e: *const SubblockEdge, mode: SubblockMode) void {
    const a = e[above_from..];
    switch (mode) {
        .vertical_left => {
            b[0][0] = average2(a[0], a[1]);
            b[1][0] = average3(a[0], a[1], a[2]);
            b[2][0] = average2(a[1], a[2]);
            b[0][1] = b[2][0];
            b[1][1] = average3(a[1], a[2], a[3]);
            b[3][0] = b[1][1];
            b[2][1] = average2(a[2], a[3]);
            b[0][2] = b[2][1];
            b[3][1] = average3(a[2], a[3], a[4]);
            b[1][2] = b[3][1];
            b[2][2] = average2(a[3], a[4]);
            b[0][3] = b[2][2];
            b[3][2] = average3(a[3], a[4], a[5]);
            b[1][3] = b[3][2];
            b[2][3] = average3(a[4], a[5], a[6]);
            b[3][3] = average3(a[5], a[6], a[7]);
        },
        .horizontal_down => {
            b[3][0] = average2(e[0], e[1]);
            b[3][1] = average3(e[0], e[1], e[2]);
            b[2][0] = average2(e[1], e[2]);
            b[3][2] = b[2][0];
            b[2][1] = average3(e[1], e[2], e[3]);
            b[3][3] = b[2][1];
            b[2][2] = average2(e[2], e[3]);
            b[1][0] = b[2][2];
            b[2][3] = average3(e[2], e[3], e[4]);
            b[1][1] = b[2][3];
            b[1][2] = average2(e[3], e[4]);
            b[0][0] = b[1][2];
            b[1][3] = average3(e[3], e[4], e[5]);
            b[0][1] = b[1][3];
            b[0][2] = average3(e[4], e[5], e[6]);
            b[0][3] = average3(e[5], e[6], e[7]);
        },
        .horizontal_up => {
            const l = [_]i32{ e[3], e[2], e[1], e[0] };
            b[0][0] = average2(l[0], l[1]);
            b[0][1] = average3(l[0], l[1], l[2]);
            b[0][2] = average2(l[1], l[2]);
            b[1][0] = b[0][2];
            b[0][3] = average3(l[1], l[2], l[3]);
            b[1][1] = b[0][3];
            b[1][2] = average2(l[2], l[3]);
            b[2][0] = b[1][2];
            b[1][3] = average3(l[2], l[3], l[3]);
            b[2][1] = b[1][3];
            const lowest_left = l[3];
            b[2][2] = lowest_left;
            b[2][3] = lowest_left;
            for (&b[3]) |*value| value.* = lowest_left;
        },
        else => unreachable,
    }
}

/// An edge the loop filter crosses: the sample just after it at its start, `step` apart
/// across it and `along` apart along it.
const Edge = struct { at: u32, step: u32, along: u32 };

/// Whether an edge is between macroblocks or between subblocks (15.1).
const EdgeKind = enum { macroblock, subblock };

/// The filter across a macroblock's 16 samples along `edge` (15.2, 15.3).
fn filter_edge(samples: []u8, edge: Edge, strength: Strength, kind: EdgeKind, simple: bool) void {
    assert(edge.at >= 4 * edge.step);
    assert(strength.level > 0);
    for (0..macroblock_side) |i| {
        const at = edge.at + @as(u32, @intCast(i)) * edge.along;
        if (simple) {
            const limit = switch (kind) {
                .macroblock => strength.macroblock_edge,
                .subblock => strength.subblock_edge,
            };
            simple_segment(samples, at, edge.step, limit);
        } else switch (kind) {
            .macroblock => macroblock_segment(samples, at, edge.step, strength),
            .subblock => subblock_segment(samples, at, edge.step, strength),
        }
    }
}

/// The filter across a macroblock's three inner edges parallel to `edge`, `apart` apart
/// (15.1).
fn filter_inner(samples: []u8, edge: Edge, apart: u32, strength: Strength, simple: bool) void {
    assert(apart > 0);
    assert(strength.level > 0);
    for (1..subblocks_across) |index| {
        const inner: Edge = .{
            .at = edge.at + @as(u32, @intCast(index)) * apart,
            .step = edge.step,
            .along = edge.along,
        };
        filter_edge(samples, inner, strength, .subblock, simple);
    }
}

/// A sample as a signed number (15.2, `u2s`), and back, clamped (`s2u`).
fn signed_of(sample: u8) i32 {
    return @as(i32, sample) - 128;
}

fn sample_of(value: i32) u8 {
    return @intCast(clamp_signed(value) + 128);
}

/// Clamped to a signed byte (15.2, `c`).
fn clamp_signed(value: i32) i32 {
    return std.math.clamp(value, std.math.minInt(i8), std.math.maxInt(i8));
}

/// A segment's four samples nearest the edge at `at`, signed: p1, p0 before it, q0, q1
/// after.
const Four = struct { p1: i32, p0: i32, q0: i32, q1: i32 };

fn four_at(samples: []const u8, at: u32, step: u32) Four {
    assert(at >= 2 * step);
    assert(at + step < samples.len);
    return .{
        .p1 = signed_of(samples[at - 2 * step]),
        .p0 = signed_of(samples[at - step]),
        .q0 = signed_of(samples[at]),
        .q1 = signed_of(samples[at + step]),
    };
}

/// Whether the edge's difference is within `limit` (15.2, `simple_segment`'s test).
fn edge_within(four: Four, limit: i32) bool {
    return @abs(four.p0 - four.q0) * 2 + @abs(four.p1 - four.q1) / 2 <= limit;
}

/// Brings p0 and q0 closer (15.2, `common_adjust`), with p1 and q1 when `outer`: the
/// adjustment subtracted from q0.
fn common_adjust(samples: []u8, at: u32, step: u32, four: Four, outer: bool) i32 {
    const outer_taps = if (outer) clamp_signed(four.p1 - four.q1) else 0;
    const base = clamp_signed(outer_taps + 3 * (four.q0 - four.p0));
    const b = clamp_signed(base + 3) >> 3;
    const a = clamp_signed(base + 4) >> 3;
    samples[at] = sample_of(four.q0 - a);
    samples[at - step] = sample_of(four.p0 + b);
    assert(a >= -16);
    assert(a <= 15);
    return a;
}

/// The simple filter's segment (15.2).
fn simple_segment(samples: []u8, at: u32, step: u32, limit: i32) void {
    const four = four_at(samples, at, step);
    if (!edge_within(four, limit)) return;
    _ = common_adjust(samples, at, step, four, true);
}

/// Whether the normal filter filters the segment (15.3, `filter_yes`): its edge within
/// `limit`, and each pair of neighbours on either side within the interior limit.
fn normal_filters(samples: []const u8, at: u32, step: u32, limit: i32, interior: i32) bool {
    assert(at >= 4 * step);
    assert(at + 3 * step < samples.len);
    const four = four_at(samples, at, step);
    if (!edge_within(four, limit)) return false;
    const p3 = signed_of(samples[at - 4 * step]);
    const p2 = signed_of(samples[at - 3 * step]);
    const q2 = signed_of(samples[at + 2 * step]);
    const q3 = signed_of(samples[at + 3 * step]);
    const differences = [_]i32{
        p3 - p2, p2 - four.p1, four.p1 - four.p0,
        q3 - q2, q2 - four.q1, four.q1 - four.q0,
    };
    for (differences) |difference| {
        if (@abs(difference) > interior) return false;
    }
    return true;
}

/// Whether the edge's variance is high (15.3, `hev`).
fn high_variance(four: Four, threshold: i32) bool {
    return @abs(four.p1 - four.p0) > threshold or @abs(four.q1 - four.q0) > threshold;
}

/// The normal filter's segment across an edge between subblocks (15.3,
/// `subblock_filter`).
fn subblock_segment(samples: []u8, at: u32, step: u32, strength: Strength) void {
    assert(strength.level > 0);
    assert(strength.subblock_edge > strength.interior);
    if (!normal_filters(samples, at, step, strength.subblock_edge, strength.interior)) return;
    const four = four_at(samples, at, step);
    const high = high_variance(four, strength.hev_threshold);
    const a = (common_adjust(samples, at, step, four, high) + 1) >> 1;
    if (!high) {
        samples[at + step] = sample_of(four.q1 - a);
        samples[at - 2 * step] = sample_of(four.p1 + a);
    }
}

/// The normal filter's segment across an edge between macroblocks (15.3, `MBfilter`).
fn macroblock_segment(samples: []u8, at: u32, step: u32, strength: Strength) void {
    assert(strength.level > 0);
    assert(strength.macroblock_edge > strength.interior);
    if (!normal_filters(samples, at, step, strength.macroblock_edge, strength.interior)) {
        return;
    }
    const four = four_at(samples, at, step);
    if (high_variance(four, strength.hev_threshold)) {
        _ = common_adjust(samples, at, step, four, true);
        return;
    }
    const p2 = signed_of(samples[at - 3 * step]);
    const q2 = signed_of(samples[at + 2 * step]);
    const difference = clamp_signed(clamp_signed(four.p1 - four.q1) + 3 * (four.q0 - four.p0));
    const a0 = clamp_signed((27 * difference + 63) >> 7);
    samples[at] = sample_of(four.q0 - a0);
    samples[at - step] = sample_of(four.p0 + a0);
    const a1 = clamp_signed((18 * difference + 63) >> 7);
    samples[at + step] = sample_of(four.q1 - a1);
    samples[at - 2 * step] = sample_of(four.p1 + a1);
    const a2 = clamp_signed((9 * difference + 63) >> 7);
    samples[at + 2 * step] = sample_of(q2 - a2);
    samples[at - 3 * step] = sample_of(p2 + a2);
}

test "a DC alone spreads as the whole transform spreads it" {
    for ([_]i16{ std.math.minInt(i16), -2114, -5, -4, 1, 3, 4, 157, std.math.maxInt(i16) }) |dc| {
        var input: Block = @splat(0);
        input[0] = dc;
        var whole: [coefficient_count]i32 = undefined;
        inverse_dct_whole(&input, &whole);
        for (whole) |value| try std.testing.expectEqual(dc_alone_spread(dc), value);
    }
}
