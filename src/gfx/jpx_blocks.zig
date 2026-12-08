//! A JPEG 2000 code-block's coefficients from its coded data (ITU-T T.800 | ISO/IEC
//! 15444-1, Annexes C and D): the MQ arithmetic decoder (C.3) and the raw bits of the
//! arithmetic coding bypass (D.6), and the three coding passes over each bit-plane
//! (D.3): significance propagation, magnitude refinement and cleanup, with every
//! code-block style (D.6, D.7, table A.19): the bypass, contexts reset at each pass,
//! each pass terminated, vertically causal contexts and segmentation symbols.
//!
//! What's given is the code-block's bytes and its codeword segments' lengths, as its
//! packets brought them (jpx_packets.zig); a segment short of its passes' data reads
//! 0xff past its end, as C.3.4 has the decoder do, so damaged data decodes to some
//! coefficients, never past its buffers. The coefficients come out signed, each its
//! magnitude's bits and, where the passes stopped above its last bit-plane, half of
//! the step below them (E.1.1.2's reconstruction at one half).
const std = @import("std");
const assert = std.debug.assert;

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
/// The passes of the arithmetic coding bypass's first codeword segment: the four most
/// significant bit-planes' (D.6, table D.9), after which each bit-plane's significance
/// and refinement passes are raw.
const bypass_first_raw = 10;
/// A code-block's flags with a border of one all round, so every neighbour is read
/// without a test: the most a code-block of `samples_max` samples, at most `side_max` a
/// side, has.
const bordered_max = samples_max + 2 * (side_max + samples_max / side_max) + 4;

comptime {
    assert(passes_max == 88);
    assert(bypass_first_raw == 1 + 3 * 3);
    // A code-block of the most samples, the longest a side and the shortest the other
    assert((side_max + 2) * (samples_max / side_max + 2) <= bordered_max);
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

/// The pass after the last of the codeword segment that pass `pass` is in (D.4.1): one
/// segment for every pass, unless each pass is terminated, or the bypass splits them.
pub fn segment_end(style: Style, pass: u32) u32 {
    assert(pass < passes_max);
    var end: u32 = passes_max;
    if (style.terminate_each) {
        end = pass + 1;
    } else if (style.bypass and pass < bypass_first_raw) {
        end = bypass_first_raw;
    } else if (style.bypass) {
        end = switch (kind_of(pass)) {
            .significance => pass + 2, // With its bit-plane's refinement, raw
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

// The MQ decoder (C.3).

/// A context's state: its index into `states`, and its more probable symbol.
const Context = struct { state: u8, more_probable: u1 };

/// A row of the probability estimation table (C.2, table C.2): the less probable
/// symbol's probability, the state after the more and the less probable symbol, and
/// whether the less probable one switches which symbol is more probable.
const State = struct { qe: u16, next_more: u8, next_less: u8, switches: bool };

fn row(qe: u16, next_more: u8, next_less: u8, switches: u1) State {
    return .{ .qe = qe, .next_more = next_more, .next_less = next_less, .switches = switches == 1 };
}

const states = [_]State{
    row(0x5601, 1, 1, 1),   row(0x3401, 2, 6, 0),   row(0x1801, 3, 9, 0),
    row(0x0ac1, 4, 12, 0),  row(0x0521, 5, 29, 0),  row(0x0221, 38, 33, 0),
    row(0x5601, 7, 6, 1),   row(0x5401, 8, 14, 0),  row(0x4801, 9, 14, 0),
    row(0x3801, 10, 14, 0), row(0x3001, 11, 17, 0), row(0x2401, 12, 18, 0),
    row(0x1c01, 13, 20, 0), row(0x1601, 29, 21, 0), row(0x5601, 15, 14, 1),
    row(0x5401, 16, 14, 0), row(0x5101, 17, 15, 0), row(0x4801, 18, 16, 0),
    row(0x3801, 19, 17, 0), row(0x3401, 20, 18, 0), row(0x3001, 21, 19, 0),
    row(0x2801, 22, 19, 0), row(0x2401, 23, 20, 0), row(0x2201, 24, 21, 0),
    row(0x1c01, 25, 22, 0), row(0x1801, 26, 23, 0), row(0x1601, 27, 24, 0),
    row(0x1401, 28, 25, 0), row(0x1201, 29, 26, 0), row(0x1101, 30, 27, 0),
    row(0x0ac1, 31, 28, 0), row(0x09c1, 32, 29, 0), row(0x08a1, 33, 30, 0),
    row(0x0521, 34, 31, 0), row(0x0441, 35, 32, 0), row(0x02a1, 36, 33, 0),
    row(0x0221, 37, 34, 0), row(0x0141, 38, 35, 0), row(0x0111, 39, 36, 0),
    row(0x0085, 40, 37, 0), row(0x0049, 41, 38, 0), row(0x0025, 42, 39, 0),
    row(0x0015, 43, 40, 0), row(0x0009, 44, 41, 0), row(0x0005, 45, 42, 0),
    row(0x0001, 45, 43, 0), row(0x5601, 46, 46, 0),
};

comptime {
    assert(states.len == 47);
    for (states) |state| {
        assert(state.next_more < states.len);
        assert(state.next_less < states.len);
    }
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
    var contexts: [contexts_count]Context = @splat(.{ .state = 0, .more_probable = 0 });
    contexts[uniform_context].state = 46;
    contexts[run_context].state = 3;
    contexts[zero_first].state = 4;
    break :first contexts;
};

/// The byte a marker's second byte is above (C.3.4): the end of a segment's data.
const marker_least = 0x8f;
/// The interval's least register value, below which it's renormalised (C.3.2).
const interval_half = 0x8000;

/// The MQ decoder's registers (C.3, figure C.15's conventions): C, A, CT and the byte
/// pointer, over one codeword segment's bytes, 0xff past their end.
const Mq = struct {
    bytes: []const u8,
    at: u32,
    c: u32,
    a: u32,
    ct: u32,
    contexts: *[contexts_count]Context,

    /// INITDEC (C.3.5).
    fn init(bytes: []const u8, contexts: *[contexts_count]Context) Mq {
        assert(bytes.len <= std.math.maxInt(u32));
        var mq: Mq = .{ .bytes = bytes, .at = 0, .c = 0, .a = 0, .ct = 0, .contexts = contexts };
        mq.c = @as(u32, mq.byte(0)) << 16;
        mq.byte_in();
        mq.c <<= 7;
        mq.ct -= 7;
        mq.a = interval_half;
        assert(mq.ct <= 8);
        return mq;
    }

    /// The segment's byte at `index`: 0xff past its end (C.3.4).
    fn byte(mq: *const Mq, index: u32) u8 {
        return if (index < mq.bytes.len) mq.bytes[index] else 0xff;
    }

    /// BYTEIN (C.3.4): a byte after 0xff gives seven bits, and a marker none.
    fn byte_in(mq: *Mq) void {
        assert(mq.at <= mq.bytes.len);
        if (mq.byte(mq.at) == 0xff) {
            if (mq.byte(mq.at + 1) > marker_least) {
                mq.c +%= 0xff00;
                mq.ct = 8;
            } else {
                mq.at += 1;
                mq.c +%= @as(u32, mq.byte(mq.at)) << 9;
                mq.ct = 7;
            }
        } else {
            mq.at += 1;
            mq.c +%= @as(u32, mq.byte(mq.at)) << 8;
            mq.ct = 8;
        }
        assert(mq.at <= mq.bytes.len);
    }

    /// DECODE (C.3.2): a symbol in context `index`.
    inline fn decode(mq: *Mq, index: u8) u1 {
        assert(index < contexts_count);
        assert(mq.a >= interval_half);
        const context = &mq.contexts[index];
        const state = states[context.state];
        mq.a -= state.qe;
        var symbol: u1 = undefined;
        if ((mq.c >> 16) < state.qe) {
            // LPS_EXCHANGE: the lower interval's
            if (mq.a < state.qe) {
                symbol = context.more_probable;
                context.state = state.next_more;
            } else {
                symbol = 1 - context.more_probable;
                if (state.switches) context.more_probable = 1 - context.more_probable;
                context.state = state.next_less;
            }
            mq.a = state.qe;
        } else {
            mq.c -%= @as(u32, state.qe) << 16;
            if (mq.a >= interval_half) return context.more_probable;
            // MPS_EXCHANGE: the upper interval's
            if (mq.a < state.qe) {
                symbol = 1 - context.more_probable;
                if (state.switches) context.more_probable = 1 - context.more_probable;
                context.state = state.next_less;
            } else {
                symbol = context.more_probable;
                context.state = state.next_more;
            }
        }
        mq.renormalise();
        return symbol;
    }

    /// RENORMD (C.3.3): the interval doubled until it's at least half again.
    /// The doublings are made as many at once as the bits left in C allow, a byte read
    /// in between.
    fn renormalise(mq: *Mq) void {
        assert(mq.a > 0);
        assert(mq.a < interval_half);
        // A is never 0 (Qe never is, nor A - Qe when kept): at most 15 doublings, each
        // turn but the last taking all of CT's bits
        var doublings: u32 = @clz(@as(u16, @intCast(mq.a)));
        for (0..16) |_| {
            if (mq.ct == 0) mq.byte_in();
            const now = @min(doublings, mq.ct);
            mq.a <<= @intCast(now);
            mq.c <<= @intCast(now);
            mq.ct -= now;
            doublings -= now;
            if (doublings == 0) break;
        } else unreachable;
        assert(mq.a >= interval_half);
        assert(mq.a < 2 * interval_half);
    }

    fn zero_coding(mq: *Mq, context: u8) u1 {
        return mq.decode(context);
    }

    fn sign(mq: *Mq, context: u8, flip: u1) u1 {
        return mq.decode(context) ^ flip;
    }

    fn refinement(mq: *Mq, context: u8) u1 {
        return mq.decode(context);
    }
};

/// The raw bits of the arithmetic coding bypass (D.6): a byte's bits from the most
/// significant, seven of the byte after 0xff, whose first is a stuffed 0; 0xff past the
/// segment's end.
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

    fn zero_coding(raw: *Raw, context: u8) u1 {
        assert(context < sign_first);
        return raw.bit();
    }

    /// A raw sign is the sign itself: no context, nothing to flip (D.6).
    fn sign(raw: *Raw, context: u8, flip: u1) u1 {
        assert(context >= sign_first);
        assert(context < refine_first);
        _ = flip;
        return raw.bit();
    }

    fn refinement(raw: *Raw, context: u8) u1 {
        assert(context >= refine_first);
        return raw.bit();
    }
};

// The code-block's flags, and the contexts its neighbours give.

/// A coefficient's flags: its own state (significant, negative, coded in this
/// bit-plane's significance pass, refined at least once), then which of its eight
/// neighbours are significant, and which of the four beside, above and below it are
/// negative, kept as each neighbour becomes significant (`Pass.become_significant`) so
/// a context is one look-up.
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

/// The sign contexts by the significance and sign of the neighbours beside, above and
/// below (west, east, north, south, then their signs): the signs' sums across and up
/// and down, each held to one either way (table D.2), give the context (table D.3).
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
    const flip: u1 = if (h < 0 or (h == 0 and v < 0)) 1 else 0;
    // Flipped, the sums are the other way round: the context of their negation
    const across = if (flip == 1) -h else h;
    const up = if (flip == 1) -v else v;
    if (across == 0) return .{ .context = 10, .flip = flip };
    return .{ .context = @intCast(12 + up), .flip = flip };
}

/// The index into `sign_contexts` of a coefficient's flags.
fn sign_index(flags: Flags) u8 {
    const beside = (flags >> neighbour_shift) & 0xf;
    const signs = (flags >> 12) & 0xf;
    return @intCast(beside | signs << 4);
}

/// What a code-block's passes are decoded in: its flags with a border, and its
/// magnitudes, made once for a picture's code-blocks.
pub const Scratch = struct {
    flags: [bordered_max]Flags,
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

/// The code-block's coefficients, decoded from its passes, into `out` a row of `stride`
/// at a time: each a magnitude and its sign, and half the step below the last bit-plane
/// decoded where that's above the least.
pub fn decode(scratch: *Scratch, block: *const Block, out: []i32, stride: u32) void {
    assert(block.width > 0);
    assert(block.height > 0);
    assert(@as(u64, block.width) * block.height <= samples_max);
    assert(block.planes <= planes_max);
    assert(out.len >= @as(u64, block.height - 1) * stride + block.width);
    const count = block.width * block.height;
    const bordered = (block.width + 2) * (block.height + 2);
    @memset(scratch.flags[0..bordered], 0);
    @memset(scratch.magnitudes[0..count], 0);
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

/// Writes the magnitudes out with their signs, each significant one with half the step
/// below its last bit-plane decoded when that's above the least (E.1.1.2, a
/// reconstruction at one half): the last pass's, or, when that was a significance
/// propagation, the one above it for those it didn't code.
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
    const flags_stride = block.width + 2;
    for (0..block.height) |y| {
        const line = out[y * stride ..][0..block.width];
        const magnitudes = scratch.magnitudes[y * block.width ..][0..block.width];
        const flags = scratch.flags[(y + 1) * flags_stride + 1 ..][0..block.width];
        for (line, magnitudes, flags) |*value, magnitude, flag| {
            const half = if (flag & visited != 0) half_coded else half_above;
            const whole: i32 = @intCast(if (magnitude == 0) 0 else magnitude + half);
            value.* = if (flag & negative != 0) -whole else whole;
        }
    }
}

/// One coding pass over a code-block at bit-plane `plane`.
const Pass = struct {
    scratch: *Scratch,
    block: *const Block,
    plane: u32,

    fn stride(pass: *const Pass) u32 {
        return pass.block.width + 2;
    }

    /// The flags' index of the coefficient at `x`, `y`.
    fn at(pass: *const Pass, x: u32, y: u32) u32 {
        assert(x < pass.block.width);
        assert(y < pass.block.height);
        return (y + 1) * pass.stride() + x + 1;
    }

    /// The coefficient's flags at `index`, row `y`, as its contexts see them: the
    /// neighbours below a stripe left out when its contexts are vertically causal (D.7).
    fn seen(pass: *const Pass, index: u32, y: u32) Flags {
        const flags = pass.scratch.flags[index];
        const last_row = y % stripe_rows == stripe_rows - 1;
        if (pass.block.style.causal and last_row) return flags & ~below_all;
        return flags;
    }

    fn zero_context(pass: *const Pass, flags: Flags) u8 {
        const group: u8 = switch (pass.block.orientation) {
            .ll, .lh => 0,
            .hl => 1,
            .hh => 2,
        };
        const context = zero_contexts[group][(flags & neighbours_any) >> neighbour_shift];
        assert(context < sign_first);
        return context;
    }

    /// The coefficient at `index`, `count` in the magnitudes, seen as `flags`, made
    /// significant at this bit-plane with its sign decoded (D.3.2), and its neighbours'
    /// flags told.
    fn become_significant(pass: *Pass, coder: anytype, index: u32, count: u32, flags: Flags) void {
        const all = &pass.scratch.flags;
        assert(all[index] & significant == 0);
        const coded = sign_contexts[sign_index(flags)];
        const minus = coder.sign(coded.context, coded.flip) == 1;
        const s = pass.stride();
        all[index] |= significant | (if (minus) negative else 0);
        all[index - 1] |= east | (if (minus) east_negative else 0);
        all[index + 1] |= west | (if (minus) west_negative else 0);
        all[index - s] |= south | (if (minus) south_negative else 0);
        all[index + s] |= north | (if (minus) north_negative else 0);
        all[index - s - 1] |= south_east;
        all[index - s + 1] |= south_west;
        all[index + s - 1] |= north_east;
        all[index + s + 1] |= north_west;
        pass.scratch.magnitudes[count] |= @as(u32, 1) << @intCast(pass.plane);
        assert(pass.scratch.magnitudes[count] != 0);
    }

    /// Significance propagation (D.3.1): each coefficient not yet significant with a
    /// significant neighbour is coded, and marked as coded in this bit-plane.
    fn significance(pass: *Pass, coder: anytype) void {
        const block = pass.block;
        assert(block.height > 0);
        var stripe: u32 = 0;
        while (stripe < block.height) : (stripe += stripe_rows) {
            const rows = @min(stripe_rows, block.height - stripe);
            for (0..block.width) |x_index| {
                const x: u32 = @intCast(x_index);
                for (stripe..stripe + rows) |y_index| {
                    const y: u32 = @intCast(y_index);
                    pass.significance_one(coder, x, y);
                }
            }
        }
        assert(stripe >= block.height);
    }

    fn significance_one(pass: *Pass, coder: anytype, x: u32, y: u32) void {
        const index = pass.at(x, y);
        const flags = pass.seen(index, y);
        if (flags & significant != 0) return;
        if (flags & neighbours_any == 0) return;
        pass.scratch.flags[index] |= visited;
        if (coder.zero_coding(pass.zero_context(flags)) == 1) {
            pass.become_significant(coder, index, y * pass.block.width + x, flags);
        }
        assert(pass.scratch.flags[index] & visited != 0);
    }

    /// Magnitude refinement (D.3.3): each coefficient significant before this bit-plane
    /// gets its bit there.
    fn refinement(pass: *Pass, coder: anytype) void {
        const block = pass.block;
        const all = &pass.scratch.flags;
        assert(block.width > 0);
        var stripe: u32 = 0;
        while (stripe < block.height) : (stripe += stripe_rows) {
            const rows = @min(stripe_rows, block.height - stripe);
            for (0..block.width) |x_index| {
                const x: u32 = @intCast(x_index);
                for (stripe..stripe + rows) |y_index| {
                    const y: u32 = @intCast(y_index);
                    const index = pass.at(x, y);
                    if (all[index] & (significant | visited) != significant) continue;
                    const bit = coder.refinement(refine_context(pass.seen(index, y)));
                    all[index] |= refined;
                    const count = y * block.width + x;
                    pass.scratch.magnitudes[count] |= @as(u32, bit) << @intCast(pass.plane);
                }
            }
        }
        assert(stripe >= block.height);
    }

    /// Cleanup (D.3.4): every coefficient the significance pass didn't code, a column of
    /// a stripe with none significant around in one run-length symbol, then the marks of
    /// this bit-plane cleared, and the segmentation symbol read when the style has it.
    fn cleanup(pass: *Pass, mq: *Mq) void {
        const block = pass.block;
        assert(block.height > 0);
        var stripe: u32 = 0;
        while (stripe < block.height) : (stripe += stripe_rows) {
            const rows = @min(stripe_rows, block.height - stripe);
            for (0..block.width) |x_index| {
                const x: u32 = @intCast(x_index);
                var first = stripe;
                if (rows == stripe_rows and pass.column_quiet(x, stripe)) {
                    first = pass.run_length(mq, x, stripe) orelse continue;
                }
                for (first..stripe + rows) |y_index| pass.cleanup_one(mq, x, @intCast(y_index));
            }
        }
        const bordered = (block.width + 2) * (block.height + 2);
        for (pass.scratch.flags[0..bordered]) |*flag| flag.* &= ~visited;
        if (block.style.segmentation) {
            // Four uniform symbols, 1010, which only a checker reads (D.5)
            for (0..4) |_| _ = mq.decode(uniform_context);
        }
        assert(stripe >= block.height);
    }

    /// Whether the stripe's column at `x` from row `top` is coded by run length: none of
    /// its four coefficients significant or coded yet, and none with a significant
    /// neighbour (D.3.4).
    fn column_quiet(pass: *const Pass, x: u32, top: u32) bool {
        assert(top % stripe_rows == 0);
        assert(top + stripe_rows <= pass.block.height);
        const s = pass.stride();
        const first = pass.at(x, top);
        const all = &pass.scratch.flags;
        const busy = significant | visited | neighbours_any;
        var any = all[first] | all[first + s] | all[first + 2 * s];
        // The last row's neighbours below are left out when contexts are causal
        any |= pass.seen(first + 3 * s, top + 3);
        return any & busy == 0;
    }

    /// The run-length symbol of a quiet column: null when all four stay insignificant,
    /// else the row after the first significant one, which is made so: the column is
    /// coded on from there as usual.
    fn run_length(pass: *Pass, mq: *Mq, x: u32, top: u32) ?u32 {
        assert(top + stripe_rows <= pass.block.height);
        if (mq.decode(run_context) == 0) return null;
        const high: u32 = mq.decode(uniform_context);
        const low: u32 = mq.decode(uniform_context);
        const y = top + (high << 1 | low);
        const index = pass.at(x, y);
        pass.become_significant(mq, index, y * pass.block.width + x, pass.seen(index, y));
        assert(y < top + stripe_rows);
        return y + 1;
    }

    /// One coefficient of the cleanup: coded unless it's significant or was coded in
    /// this bit-plane.
    fn cleanup_one(pass: *Pass, mq: *Mq, x: u32, y: u32) void {
        const index = pass.at(x, y);
        const flags = pass.seen(index, y);
        if (flags & (significant | visited) != 0) return;
        if (mq.decode(pass.zero_context(flags)) == 1) {
            pass.become_significant(mq, index, y * pass.block.width + x, flags);
        }
        assert(index < bordered_max);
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
    // LL: two across is 8, one across and one up is 7, one diagonal alone is 1
    try std.testing.expectEqual(@as(u8, 8), zero_contexts[0][at(west | east)]);
    try std.testing.expectEqual(@as(u8, 7), zero_contexts[0][at(west | north)]);
    try std.testing.expectEqual(@as(u8, 1), zero_contexts[0][at(south_east)]);
    // HL swaps across and up and down
    try std.testing.expectEqual(@as(u8, 8), zero_contexts[1][at(north | south)]);
    try std.testing.expectEqual(@as(u8, 4), zero_contexts[1][at(west | east)]);
    // HH: three diagonals is 8, one diagonal and one across is 4
    const three = north_west | north_east | south_west;
    try std.testing.expectEqual(@as(u8, 8), zero_contexts[2][at(three)]);
    try std.testing.expectEqual(@as(u8, 4), zero_contexts[2][at(west | north_west)]);
    try std.testing.expectEqual(@as(u8, 0), zero_contexts[2][0]);
    // A negative neighbour west alone: context 12, flipped; nothing around: 9
    const minus_west = sign_contexts[sign_index(west | west_negative)];
    try std.testing.expectEqual(@as(u8, 12), minus_west.context);
    try std.testing.expectEqual(@as(u1, 1), minus_west.flip);
    try std.testing.expectEqual(@as(u8, 9), sign_contexts[sign_index(0)].context);
    // Positive east and positive north: 13, not flipped
    try std.testing.expectEqual(@as(u8, 13), sign_contexts[sign_index(east | north)].context);
}

test "the MQ decoder decodes T.800's own test sequence" {
    // The example of ITU-T T.88 H.2 and T.800 J.10's encoder test: 256 bits coded in
    // context 0 from its first state, which every MQ decoder reproduces
    const coded = [_]u8{
        0x84, 0xc7, 0x3b, 0xfc, 0xe1, 0xa1, 0x43, 0x04, 0x02, 0x20, 0x00, 0x00, 0x41, 0x0d,
        0xbb, 0x86, 0xf4, 0x31, 0x7f, 0xff, 0x88, 0xff, 0x37, 0x47, 0x1a, 0xdb, 0x6a, 0xdf,
        0xff, 0xac,
    };
    const expected = [_]u8{
        0x00, 0x02, 0x00, 0x51, 0x00, 0x00, 0x00, 0xc0, 0x03, 0x52, 0x87, 0x2a, 0xaa, 0xaa,
        0xaa, 0xaa, 0x82, 0xc0, 0x20, 0x00, 0xfc, 0xd7, 0x9e, 0xf6, 0xbf, 0x7f, 0xed, 0x90,
        0x4f, 0x46, 0xa3, 0xbf,
    };
    var contexts: [contexts_count]Context = @splat(.{ .state = 0, .more_probable = 0 });
    var mq: Mq = .init(&coded, &contexts);
    for (expected) |byte| {
        var decoded: u8 = 0;
        for (0..8) |_| decoded = decoded << 1 | mq.decode(0);
        try std.testing.expectEqual(byte, decoded);
    }
}
