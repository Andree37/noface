//! A JPEG 2000 code-block's coefficients from its coded data (ITU-T T.800, annexes C and D):
//! the three coding passes over each bit-plane (D.3), through the MQ decoder (C.3, mq.zig) or
//! the bypass's raw bits (D.6), in every code-block style (table A.19). A segment short of
//! its passes' data reads 0xff past its end (C.3.4), so damaged data makes some coefficients.
const std = @import("std");
const assert = std.debug.assert;
const mq_decoder = @import("mq.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const Mq = mq_decoder.Decoder;
const Context = mq_decoder.Context;

/// The widest or tallest a code-block is: 2 to the 10 samples (A.6.1, table A.18: an
/// exponent of at most 8, plus 2).
pub const side_max = 1 << 10;
/// The most samples a code-block holds: its exponents add up to at most 12 (A.6.1).
pub const samples_max = 1 << 12;
/// The most magnitude bit-planes a coefficient has: its bits, its half step and its sign
/// fit an i32, and every dequantized value an f32's range.
pub const planes_max = 30;
/// The most coding passes a code-block has: a cleanup for its first bit-plane, then three
/// for each after it (D.3).
pub const passes_max = 3 * planes_max - 2;
/// The rows of a stripe, scanned a column at a time (D.1).
const stripe_rows = 4;
/// The passes of the arithmetic coding bypass's first codeword segment, the four most
/// significant bit-planes', after which significance and refinement are raw (D.6, table D.9).
const bypass_first_raw = 10;
/// The columns of the most stripes a code-block has (`Column`), with a border of one all
/// round, so every neighbour is read without a test.
const bordered_max: u32 = most: {
    @setEvalBranchQuota(16 * side_max);
    var most: u32 = 0;
    for (1..side_max + 1) |height| {
        const width: u32 = @min(side_max, samples_max / height);
        const stripes = div_ceil(u32, height, stripe_rows);
        most = @max(most, (stripes + 2) * (width + 2));
    }
    break :most most;
};

comptime {
    assert(passes_max == 88);
    assert(bypass_first_raw == 1 + 3 * 3);
    const widest_a_stripe_tall = (1 + 2) * (side_max + 2);
    const tallest_a_column_wide = (side_max / stripe_rows + 2) * (1 + 2);
    assert(bordered_max >= widest_a_stripe_tall);
    assert(bordered_max >= tallest_a_column_wide);
}

/// How a code-block's passes are coded (A.6.1, table A.19): Scod's code-block style.
pub const Style = packed struct(u8) {
    /// Selective arithmetic coding bypass (D.6).
    bypass: bool,
    /// Contexts reset to their first states after each pass (D.6).
    reset: bool,
    /// A codeword segment for each pass (D.6).
    terminate_each: bool,
    /// Vertically causal contexts: no neighbour below a stripe counts (D.7).
    causal: bool,
    /// Predictable termination: for checking a stream, nothing to a decoder.
    predictable: bool,
    /// A segmentation symbol after each cleanup pass (D.5).
    segmentation: bool,
    above: u2,
};

/// What a subband's coefficients are, for the contexts their significance is coded in
/// (D.3.1, table D.1).
pub const Orientation = enum { ll, hl, lh, hh };

/// The pass after the last of the codeword segment that pass `pass` is in (D.4.1): one for
/// every pass, each pass's own where each is terminated, or as the bypass splits them.
pub fn segment_end(style: Style, pass: u32) u32 {
    assert(pass < passes_max);
    var end: u32 = passes_max;
    if (style.terminate_each) {
        end = pass + 1;
    } else if (style.bypass and pass < bypass_first_raw) {
        end = bypass_first_raw;
    } else if (style.bypass) {
        const with_its_refinement = pass + 2;
        end = switch (kind_of(pass)) {
            .significance => with_its_refinement,
            .refinement, .cleanup => pass + 1,
        };
    }
    assert(end > pass);
    assert(end <= passes_max);
    return end;
}

/// Whether the codeword segment starting at pass `first` is raw bits, not arithmetic
/// coded: the bypass's significance and refinement passes past its first ten (D.6).
fn segment_raw(style: Style, first: u32) bool {
    assert(first < passes_max);
    if (!style.bypass) return false;
    if (first < bypass_first_raw) return false;
    return kind_of(first) != .cleanup;
}

/// A coding pass (D.3): pass 0 is the first bit-plane's cleanup, then each bit-plane's
/// significance propagation, magnitude refinement and cleanup in turn.
const Kind = enum { significance, refinement, cleanup };

fn kind_of(pass: u32) Kind {
    assert(pass < passes_max);
    return switch ((pass + 2) % 3) {
        0 => .significance,
        1 => .refinement,
        2 => .cleanup,
        else => unreachable,
    };
}

/// The bit-plane pass `pass` codes, counted below the code-block's first.
fn plane_below_first(pass: u32) u32 {
    assert(pass < passes_max);
    return (pass + 2) / 3;
}

/// The contexts (D.3, table D.7): nine for significance, five for signs, three for
/// refinement, then the run-length context and the uniform one.
const zero_first = 0;
const sign_first = 9;
const refine_first = 14;
const run_context = 17;
const uniform_context = 18;
const contexts_count = 19;

/// Every context's first state (table D.7): the uniform context's 46, the run-length
/// context's 3, the significance context of no significant neighbours 4, any other 0.
const first_contexts: [contexts_count]Context = first: {
    var contexts: [contexts_count]Context = @splat(mq_decoder.reset);
    contexts[uniform_context].state = 46;
    contexts[run_context].state = 3;
    contexts[zero_first].state = 4;
    break :first contexts;
};

/// The raw bits of the arithmetic coding bypass (D.6), most significant first, seven of the
/// byte after 0xff, whose first is a stuffed 0; 0xff past the segment's end.
const Raw = struct {
    bytes: []const u8,
    at: u32 = 0,
    current: u8 = 0,
    left: u4 = 0,

    fn bit(raw: *Raw) u1 {
        assert(raw.left <= 8);
        if (raw.left == 0) {
            const stuffed = raw.current == 0xff;
            raw.current = if (raw.at < raw.bytes.len) raw.bytes[raw.at] else 0xff;
            raw.at +|= 1;
            raw.left = if (stuffed) 7 else 8;
        }
        raw.left -= 1;
        assert(raw.left < 8);
        return @intCast((raw.current >> @intCast(raw.left)) & 1);
    }

    /// A raw bit coded where a context would be (D.6): a significance's or a
    /// refinement's, never a sign's (`sign_of`).
    fn decide(raw: *Raw, context: u32) u1 {
        assert(context < contexts_count);
        assert(context < sign_first or context >= refine_first);
        return raw.bit();
    }
};

/// A newly significant coefficient's sign (D.3.2): decoded in its context and flipped as
/// table D.3 says, or, in the arithmetic coding bypass, its raw bit itself (D.6).
fn sign_of(coder: anytype, coded: SignContext) u1 {
    return switch (@TypeOf(coder)) {
        *Raw => coder.bit(),
        *Mq => coder.decide(coded.context) ^ coded.flip,
        else => @compileError("a pass's coder: the MQ decoder or the bypass's raw bits"),
    };
}

/// A coefficient's flags: its own state, then which of its eight neighbours are significant
/// and which of the four beside it negative (`Pass.become_significant`), for one look-up.
const Flags = u16;
const significant: Flags = 1 << 0;
const negative: Flags = 1 << 1;
const visited: Flags = 1 << 2;
const refined: Flags = 1 << 3;
/// The neighbours' significance, from the eighth bit's place `neighbour_shift`: west,
/// east, north, south, then north-west, north-east, south-west, south-east.
const neighbour_shift = 4;
const west: Flags = 1 << 4;
const east: Flags = 1 << 5;
const north: Flags = 1 << 6;
const south: Flags = 1 << 7;
const north_west: Flags = 1 << 8;
const north_east: Flags = 1 << 9;
const south_west: Flags = 1 << 10;
const south_east: Flags = 1 << 11;
/// The neighbours beside, above and below that are negative.
const west_negative: Flags = 1 << 12;
const east_negative: Flags = 1 << 13;
const north_negative: Flags = 1 << 14;
const south_negative: Flags = 1 << 15;
const neighbours_any: Flags = 0xff << neighbour_shift;
/// What a vertically causal context leaves out of the last row of a stripe: the
/// neighbours below, in the next stripe (D.7).
const below_all: Flags = south | south_west | south_east | south_negative;

comptime {
    assert(neighbours_any == west | east | north | south | north_west | north_east |
        south_west | south_east);
    assert(south_negative == 1 << 15);
}

/// The significance contexts by orientation (table D.1): LL's and LH's, HL's (across
/// and up and down swapped), and HH's, by which neighbours are significant.
const zero_contexts: [3][256]u8 = made: {
    @setEvalBranchQuota(20_000);
    var table: [3][256]u8 = undefined;
    for (0..256) |byte| {
        const bits: Flags = @as(Flags, byte) << neighbour_shift;
        const h = count_of(bits, west) + count_of(bits, east);
        const v = count_of(bits, north) + count_of(bits, south);
        const d = count_of(bits, north_west) + count_of(bits, north_east) +
            count_of(bits, south_west) + count_of(bits, south_east);
        table[0][byte] = zero_context_lh(h, v, d);
        table[1][byte] = zero_context_lh(v, h, d);
        table[2][byte] = zero_context_hh(h + v, d);
    }
    for (table) |contexts| {
        for (contexts) |context| assert(context < sign_first);
    }
    break :made table;
};

fn count_of(comptime bits: Flags, comptime bit: Flags) u8 {
    return if (bits & bit != 0) 1 else 0;
}

fn zero_context_lh(comptime h: u8, comptime v: u8, comptime d: u8) u8 {
    if (h == 2) return 8;
    if (h == 1) return if (v >= 1) 7 else if (d >= 1) 6 else 5;
    if (v == 2) return 4;
    if (v == 1) return 3;
    return if (d >= 2) 2 else d;
}

fn zero_context_hh(comptime hv: u8, comptime d: u8) u8 {
    if (d >= 3) return 8;
    if (d == 2) return if (hv >= 1) 7 else 6;
    if (d == 1) return if (hv >= 2) 5 else 3 + hv;
    return @min(hv, 2);
}

/// A sign's context and what's flipped (table D.3).
const SignContext = struct { context: u8, flip: u1 };

/// The sign contexts by the significance and sign of the neighbours west, east, north and
/// south: the signs' sums across and up and down (table D.2) give the context (table D.3).
const sign_contexts: [256]SignContext = made: {
    @setEvalBranchQuota(20_000);
    var table: [256]SignContext = undefined;
    for (0..256) |byte| {
        const bits: Flags = @intCast(byte);
        const h = contribution(bits, 0) + contribution(bits, 1);
        const v = contribution(bits, 2) + contribution(bits, 3);
        table[byte] = sign_context(std.math.clamp(h, -1, 1), std.math.clamp(v, -1, 1));
    }
    break :made table;
};

/// Neighbour `which` (west, east, north, south) of a sign table's index: 1 for a
/// significant positive one, -1 negative, 0 for none.
fn contribution(comptime bits: Flags, comptime which: u4) i8 {
    if (bits & (@as(Flags, 1) << which) == 0) return 0;
    return if (bits & (@as(Flags, 1) << (which + 4)) != 0) -1 else 1;
}

fn sign_context(comptime h: i8, comptime v: i8) SignContext {
    if (h == 0 and v == 0) return .{ .context = 9, .flip = 0 };
    const flipped = h < 0 or (h == 0 and v < 0);
    const flip: u1 = if (flipped) 1 else 0;
    const across_unflipped = if (flipped) -h else h;
    const up_unflipped = if (flipped) -v else v;
    if (across_unflipped == 0) return .{ .context = 10, .flip = flip };
    return .{ .context = @intCast(12 + up_unflipped), .flip = flip };
}

/// The index into `sign_contexts` of a coefficient's flags.
fn sign_index(flags: Flags) u8 {
    const beside = (flags >> neighbour_shift) & 0xf;
    const signs = (flags >> 12) & 0xf;
    return @intCast(beside | signs << 4);
}

/// A column of a stripe (D.1): the flags of its four coefficients, the stripe's first
/// row's in the lowest 16 bits, so what a pass asks of a column is one read.
const Column = u64;
const lane_bits = @bitSizeOf(Flags);

comptime {
    assert(@bitSizeOf(Column) == stripe_rows * lane_bits);
}

/// `flags` as the coefficient on row `row` of a stripe holds them in its column.
fn lane(flags: Flags, row: u2) Column {
    return @as(Column, flags) << @as(u6, row) * lane_bits;
}

/// `flags` held by every coefficient of a column.
fn every_lane(comptime flags: Flags) Column {
    var column: Column = 0;
    for (0..stripe_rows) |row| column |= lane(flags, @intCast(row));
    return column;
}

/// The flags of the coefficient on row `row` of a stripe, from its column.
fn flags_in(column: Column, row: u2) Flags {
    return @truncate(column >> @as(u6, row) * lane_bits);
}

/// The lanes of a stripe's first `rows` rows: a stripe at a block's foot may have fewer
/// than four.
fn lanes_of(rows: u32) Column {
    assert(rows >= 1);
    assert(rows <= stripe_rows);
    if (rows == stripe_rows) return ~@as(Column, 0);
    return (@as(Column, 1) << @intCast(rows * lane_bits)) - 1;
}

/// What a picture's code-blocks are decoded in: a block's stripes' columns with a border,
/// and its magnitudes, never cleared: each is written as its coefficient becomes significant.
pub const Scratch = struct {
    columns: [bordered_max]Column,
    magnitudes: [samples_max]u32,
};

/// A code-block as its packets left it.
pub const Block = struct {
    width: u32,
    height: u32,
    orientation: Orientation,
    style: Style,
    /// Its subband's magnitude bit-planes (E.1.1.1's Mb), a region of interest's shift
    /// with them.
    planes: u32,
    /// Its most significant bit-planes with nothing coded (B.10.5).
    zero_planes: u32,
    /// The coding passes its packets brought.
    passes: u32,
    /// Its codeword segments' bytes, one after another.
    data: []const u8,
    /// Each segment's length, in order: as many as its passes are in.
    lengths: []const u32,
};

/// The code-block's coefficients, decoded from its passes, into `out` a row of `stride` at a
/// time.
pub fn decode(scratch: *Scratch, block: *const Block, out: []i32, stride: u32) void {
    assert(block.width > 0);
    assert(block.height > 0);
    assert(@as(u64, block.width) * block.height <= samples_max);
    assert(block.planes <= planes_max);
    assert(out.len >= @as(u64, block.height - 1) * stride + block.width);
    const stripes = div_ceil(u32, block.height, stripe_rows);
    const bordered = (stripes + 2) * (block.width + 2);
    assert(bordered <= bordered_max);
    @memset(scratch.columns[0..bordered], 0);
    var last: ?Last = null;
    if (block.zero_planes < block.planes) last = decode_passes(scratch, block);
    write_out(scratch, block, last, out, stride);
}

/// The last pass decoded: its bit-plane and kind, which say how far down each
/// coefficient is known.
const Last = struct { plane: u32, kind: Kind };

/// The block's passes, each segment begun where the last ended: the last decoded, null
/// for none.
fn decode_passes(scratch: *Scratch, block: *const Block) ?Last {
    assert(block.zero_planes < block.planes);
    const top = block.planes - 1 - block.zero_planes;
    const passes = @min(block.passes, 3 * (top + 1) - 2);
    var contexts = first_contexts;
    var segment: Segment = .{ .block = block };
    var mq: Mq = undefined;
    var raw: Raw = undefined;
    var coder_raw = false;
    var last: ?Last = null;
    for (0..passes) |pass_index| {
        const pass: u32 = @intCast(pass_index);
        if (pass == segment.end) {
            const bytes = segment.next(pass);
            coder_raw = segment_raw(block.style, pass);
            if (coder_raw) raw = .{ .bytes = bytes } else mq = .init(bytes, &contexts);
        }
        if (block.style.reset and pass > 0) contexts = first_contexts;
        const plane = top - plane_below_first(pass);
        var at: Pass = .{ .scratch = scratch, .block = block, .plane = plane };
        switch (kind_of(pass)) {
            .significance => if (coder_raw) at.significance(&raw) else at.significance(&mq),
            .refinement => if (coder_raw) at.refinement(&raw) else at.refinement(&mq),
            .cleanup => at.cleanup(&mq),
        }
        last = .{ .plane = plane, .kind = kind_of(pass) };
    }
    if (passes > 0) assert(last != null);
    return last;
}

/// Where a block's codeword segments are: each one's bytes after the last's, as its
/// lengths say, empty past them.
const Segment = struct {
    block: *const Block,
    /// The pass the segment under way ends before: the first begins one at pass 0.
    end: u32 = 0,
    index: u32 = 0,
    offset: u32 = 0,

    /// The bytes of the segment starting at pass `pass`.
    fn next(segment: *Segment, pass: u32) []const u8 {
        assert(pass == segment.end);
        const block = segment.block;
        segment.end = segment_end(block.style, pass);
        const length = if (segment.index < block.lengths.len) block.lengths[segment.index] else 0;
        segment.index += 1;
        const start = @min(segment.offset, block.data.len);
        const stop = @min(@as(u64, start) + length, block.data.len);
        segment.offset = @intCast(stop);
        assert(segment.end > pass);
        return block.data[start..@intCast(stop)];
    }
};

/// Writes the magnitudes out with their signs, each significant one with half the step below
/// the last bit-plane it was coded in, a reconstruction at one half (E.1.1.2).
fn write_out(
    scratch: *const Scratch,
    block: *const Block,
    last: ?Last,
    out: []i32,
    stride: u32,
) void {
    assert(block.width <= side_max);
    assert(block.height <= side_max);
    var half_coded: u32 = 0;
    var half_above: u32 = 0;
    if (last) |pass| {
        half_coded = (@as(u32, 1) << @intCast(pass.plane)) >> 1;
        const above = @as(u32, 1) << @intCast(pass.plane);
        half_above = if (pass.kind == .significance) above else half_coded;
    }
    const columns_stride = block.width + 2;
    for (0..block.height) |y_index| {
        const y: u32 = @intCast(y_index);
        const line = out[y * stride ..][0..block.width];
        const magnitudes = scratch.magnitudes[y * block.width ..][0..block.width];
        const stripe = y / stripe_rows;
        const columns = scratch.columns[(stripe + 1) * columns_stride + 1 ..][0..block.width];
        const row: u2 = @intCast(y % stripe_rows);
        for (line, magnitudes, columns) |*value, magnitude, column| {
            const flag = flags_in(column, row);
            const half = if (flag & visited != 0) half_coded else half_above;
            const is_written = flag & significant != 0;
            const whole: i32 = @intCast(if (is_written) magnitude + half else 0);
            value.* = if (flag & negative != 0) -whole else whole;
        }
    }
}

/// One coding pass over a code-block at bit-plane `plane`, a stripe at a time, down each of
/// its columns in turn (D.1): one with nothing the pass codes is passed over whole.
const Pass = struct {
    scratch: *Scratch,
    block: *const Block,
    plane: u32,

    /// The columns from one stripe to the next.
    fn stride(pass: *const Pass) u32 {
        return pass.block.width + 2;
    }

    /// The index of the stripe from row `top`'s first column.
    fn first_column(pass: *const Pass, top: u32) u32 {
        assert(top % stripe_rows == 0);
        assert(top < pass.block.height);
        return (top / stripe_rows + 1) * pass.stride() + 1;
    }

    /// What each row of a stripe sees of its coefficients' flags: all of them, or all but the
    /// neighbours below the last row where contexts are vertically causal (D.7).
    fn row_masks(pass: *const Pass) [stripe_rows]Flags {
        var masks: [stripe_rows]Flags = @splat(~@as(Flags, 0));
        if (pass.block.style.causal) masks[stripe_rows - 1] = ~below_all;
        assert(masks[0] == ~@as(Flags, 0));
        return masks;
    }

    /// The significance contexts of the block's orientation (table D.1), by its
    /// neighbours' byte of the flags.
    fn zero_table(pass: *const Pass) *const [256]u8 {
        const group: u8 = switch (pass.block.orientation) {
            .ll, .lh => 0,
            .hl => 1,
            .hh => 2,
        };
        return &zero_contexts[group];
    }

    /// The coefficient on row `row` of the stripe's column `column`, `count` in the
    /// magnitudes, made significant with its sign decoded (D.3.2), and its neighbours told.
    fn become_significant(
        pass: *Pass,
        coder: anytype,
        column: u32,
        row: u2,
        count: u32,
        flags: Flags,
    ) void {
        const all = &pass.scratch.columns;
        assert(flags_in(all[column], row) & significant == 0);
        const coded = sign_contexts[sign_index(flags)];
        const minus = sign_of(coder, coded) == 1;
        const s = pass.stride();
        const own: Flags = significant | (if (minus) negative else 0);
        const to_west: Flags = east | (if (minus) east_negative else 0);
        const to_east: Flags = west | (if (minus) west_negative else 0);
        const to_north: Flags = south | (if (minus) south_negative else 0);
        const to_south: Flags = north | (if (minus) north_negative else 0);
        all[column] |= lane(own, row);
        all[column - 1] |= lane(to_west, row);
        all[column + 1] |= lane(to_east, row);
        const up = if (row > 0) column else column - s;
        const up_row = if (row > 0) row - 1 else stripe_rows - 1;
        all[up] |= lane(to_north, up_row);
        all[up - 1] |= lane(south_east, up_row);
        all[up + 1] |= lane(south_west, up_row);
        const down = if (row < stripe_rows - 1) column else column + s;
        const down_row = if (row < stripe_rows - 1) row + 1 else 0;
        all[down] |= lane(to_south, down_row);
        all[down - 1] |= lane(north_east, down_row);
        all[down + 1] |= lane(north_west, down_row);
        const first_bit = @as(u32, 1) << @intCast(pass.plane);
        pass.scratch.magnitudes[count] = first_bit;
    }

    /// Significance propagation (D.3.1): each coefficient not yet significant with a
    /// significant neighbour is coded, and marked so. A column with none such is passed over.
    fn significance(pass: *Pass, coder_lent: anytype) void {
        const block = pass.block;
        assert(block.height > 0);
        var registers = coder_lent.*;
        defer coder_lent.* = registers;
        const all = &pass.scratch.columns;
        const masks = pass.row_masks();
        const zeros = pass.zero_table();
        var stripe: u32 = 0;
        while (stripe < block.height) : (stripe += stripe_rows) {
            const rows = @min(stripe_rows, block.height - stripe);
            const lanes = lanes_of(rows);
            const first = pass.first_column(stripe);
            const counts = stripe * block.width;
            for (all[first..][0..block.width], first.., counts..) |column, at, count| {
                if (column & lanes & every_lane(neighbours_any) == 0) continue;
                for (0..rows) |row_index| {
                    const row: u2 = @intCast(row_index);
                    const flags = flags_in(all[at], row) & masks[row];
                    if (flags & significant != 0) continue;
                    if (flags & neighbours_any == 0) continue;
                    all[at] |= lane(visited, row);
                    const context = zeros[(flags & neighbours_any) >> neighbour_shift];
                    if (registers.decide(context) == 1) {
                        const here: u32 = @intCast(count + row * block.width);
                        pass.become_significant(&registers, @intCast(at), row, here, flags);
                    }
                }
            }
        }
        assert(stripe >= block.height);
    }

    /// Magnitude refinement (D.3.3): each coefficient significant before this bit-plane
    /// gets its bit there. A column with none significant has none to refine.
    fn refinement(pass: *Pass, coder_lent: anytype) void {
        const block = pass.block;
        assert(block.width > 0);
        var registers = coder_lent.*;
        defer coder_lent.* = registers;
        const all = &pass.scratch.columns;
        const magnitudes = &pass.scratch.magnitudes;
        const masks = pass.row_masks();
        const bit_place: u5 = @intCast(pass.plane);
        var stripe: u32 = 0;
        while (stripe < block.height) : (stripe += stripe_rows) {
            const rows = @min(stripe_rows, block.height - stripe);
            const lanes = lanes_of(rows);
            const first = pass.first_column(stripe);
            const counts = stripe * block.width;
            for (all[first..][0..block.width], counts..) |*column, count| {
                if (column.* & lanes & every_lane(significant) == 0) continue;
                for (0..rows) |row_index| {
                    const row: u2 = @intCast(row_index);
                    const flags = flags_in(column.*, row);
                    if (flags & (significant | visited) != significant) continue;
                    const bit = registers.decide(refine_context(flags & masks[row]));
                    column.* |= lane(refined, row);
                    magnitudes[count + row * block.width] |= @as(u32, bit) << bit_place;
                }
            }
        }
        assert(stripe >= block.height);
    }

    /// Cleanup (D.3.4): every coefficient the significance pass didn't code, a quiet column in
    /// one run-length symbol, this bit-plane's marks cleared, and any segmentation symbol read.
    fn cleanup(pass: *Pass, mq_lent: *Mq) void {
        const block = pass.block;
        assert(block.height > 0);
        var registers = mq_lent.*;
        defer mq_lent.* = registers;
        const all = &pass.scratch.columns;
        const masks = pass.row_masks();
        const zeros = pass.zero_table();
        var seen: Column = 0;
        for (masks, 0..) |mask, row| seen |= lane(mask, @intCast(row));
        const not_by_run_length = every_lane(significant | visited | neighbours_any);
        var stripe: u32 = 0;
        while (stripe < block.height) : (stripe += stripe_rows) {
            const rows = @min(stripe_rows, block.height - stripe);
            const first = pass.first_column(stripe);
            const counts = stripe * block.width;
            for (first..first + block.width, counts..) |at_index, count_index| {
                const at: u32 = @intCast(at_index);
                const count: u32 = @intCast(count_index);
                var from: u32 = 0;
                const whole_column = rows == stripe_rows;
                if (whole_column and all[at] & seen & not_by_run_length == 0) {
                    from = pass.run_length(&registers, at, count) orelse stripe_rows;
                }
                for (from..rows) |row_index| {
                    const row: u2 = @intCast(row_index);
                    const flags = flags_in(all[at], row) & masks[row];
                    if (flags & (significant | visited) != 0) continue;
                    const context = zeros[(flags & neighbours_any) >> neighbour_shift];
                    if (registers.decide(context) == 1) {
                        const here = count + row * block.width;
                        pass.become_significant(&registers, at, row, here, flags);
                    }
                }
                all[at] &= ~every_lane(visited);
            }
        }
        if (block.style.segmentation) {
            const segmentation_symbols = 4;
            for (0..segmentation_symbols) |_| _ = registers.decide(uniform_context);
        }
        assert(stripe >= block.height);
    }

    /// The run-length symbol of a quiet column `column`, `count` in the magnitudes: null when
    /// all four stay insignificant, else the row after the first significant one, made so.
    fn run_length(pass: *Pass, mq: *Mq, column: u32, count: u32) ?u32 {
        if (mq.decide(run_context) == 0) return null;
        const high: u32 = mq.decide(uniform_context);
        const low: u32 = mq.decide(uniform_context);
        const row: u2 = @intCast(high << 1 | low);
        const nothing_around: Flags = 0;
        const here = count + row * pass.block.width;
        pass.become_significant(mq, column, row, here, nothing_around);
        return @as(u32, row) + 1;
    }
};

/// The refinement context (table D.4): a coefficient's first refinement by whether any
/// neighbour is significant, a later one its own.
fn refine_context(flags: Flags) u8 {
    assert(flags & significant != 0);
    if (flags & refined != 0) return refine_first + 2;
    return if (flags & neighbours_any != 0) refine_first + 1 else refine_first;
}

test "segments: one for every pass, each pass's own, or the bypass's" {
    const plain: Style = @bitCast(@as(u8, 0));
    try std.testing.expectEqual(@as(u32, passes_max), segment_end(plain, 0));
    try std.testing.expectEqual(@as(u32, passes_max), segment_end(plain, 40));
    const each: Style = @bitCast(@as(u8, 0x04));
    try std.testing.expectEqual(@as(u32, 6), segment_end(each, 5));
    const bypass: Style = @bitCast(@as(u8, 0x01));
    try std.testing.expectEqual(@as(u32, 10), segment_end(bypass, 0));
    try std.testing.expectEqual(@as(u32, 10), segment_end(bypass, 9));
    try std.testing.expectEqual(@as(u32, 12), segment_end(bypass, 10));
    try std.testing.expectEqual(@as(u32, 13), segment_end(bypass, 12));
    try std.testing.expect(segment_raw(bypass, 10));
    try std.testing.expect(!segment_raw(bypass, 12));
    try std.testing.expect(!segment_raw(bypass, 0));
}

test "the significance and sign contexts are tables D.1 and D.3's" {
    const at = struct {
        fn byte(bits: Flags) u8 {
            return @intCast(bits >> neighbour_shift);
        }
    }.byte;
    const ll = zero_contexts[0];
    const two_across = west | east;
    const one_diagonal = south_east;
    try std.testing.expectEqual(@as(u8, 8), ll[at(two_across)]);
    try std.testing.expectEqual(@as(u8, 7), ll[at(west | north)]);
    try std.testing.expectEqual(@as(u8, 1), ll[at(one_diagonal)]);
    const hl_swaps_across_and_down = zero_contexts[1];
    try std.testing.expectEqual(@as(u8, 8), hl_swaps_across_and_down[at(north | south)]);
    try std.testing.expectEqual(@as(u8, 4), hl_swaps_across_and_down[at(west | east)]);
    const hh = zero_contexts[2];
    const three_diagonals = north_west | north_east | south_west;
    try std.testing.expectEqual(@as(u8, 8), hh[at(three_diagonals)]);
    try std.testing.expectEqual(@as(u8, 4), hh[at(west | north_west)]);
    try std.testing.expectEqual(@as(u8, 0), hh[0]);
    const minus_west = sign_contexts[sign_index(west | west_negative)];
    try std.testing.expectEqual(@as(u8, 12), minus_west.context);
    try std.testing.expectEqual(@as(u1, 1), minus_west.flip);
    const nothing_around = sign_contexts[sign_index(0)];
    try std.testing.expectEqual(@as(u8, 9), nothing_around.context);
    const plus_east_and_north = sign_contexts[sign_index(east | north)];
    try std.testing.expectEqual(@as(u8, 13), plus_east_and_north.context);
    try std.testing.expectEqual(@as(u1, 0), plus_east_and_north.flip);
}
