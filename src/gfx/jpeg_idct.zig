//! A JPEG block's inverse DCT (ISO/IEC 10918-1, A.3.3): the IJG's integer one
//! (jidctint), as the decoder ported from wrote it, its order of operations and its
//! wrapping kept, so its samples are the same; and a block transformed straight to fewer
//! samples, of its coefficients, the coarsest (`idct_reduced`), for a picture decoded
//! smaller (jpeg.zig).
const std = @import("std");
const assert = std.debug.assert;

/// A block's side and its samples (A.1.3).
pub const block_side = 8;
pub const block_length = block_side * block_side;

/// The whole transform's factors are in fixed point with this many bits of fraction,
/// and the values between its two passes keep this many more than a sample's.
const idct_fraction_bits = 12;
const idct_kept_bits = 2;
/// What the columns' pass shifts its sums down by, keeping `idct_kept_bits`, and what
/// the rows' pass shifts by: those kept, the fraction, and the two passes' scale, the
/// DC coefficient's 8 (`dc_shift`).
const idct_column_shift = idct_fraction_bits - idct_kept_bits;
const idct_row_shift = idct_fraction_bits + idct_kept_bits + dc_shift;

comptime {
    // The jidctint's own: CONST_BITS 13 less the one the decoder ported from took out
    // of its factors, and PASS1_BITS 2
    assert(idct_column_shift == 10);
    assert(idct_row_shift == 17);
}

/// A factor in fixed point (`idct_fraction_bits`), rounded toward zero after adding a
/// half, so negative ones come out a step smaller than the IJG's, as the samples it
/// was checked against were made.
fn fixed(comptime x: f32) i32 {
    comptime assert(x > -4);
    comptime assert(x < 4);
    return @intFromFloat(@as(f64, x * (1 << idct_fraction_bits)) + 0.5);
}

comptime {
    assert(fixed(0.5411961) == 2217);
    assert(fixed(-1.847759065) == -7567);
    assert(fixed(0.765366865) == 3135);
    assert(fixed(1.175875602) == 4816);
    assert(fixed(0.298631336) == 1223);
    assert(fixed(2.053119869) == 8410);
    assert(fixed(3.072711026) == 12586);
    assert(fixed(1.501321110) == 6149);
    assert(fixed(-0.899976223) == -3685);
    assert(fixed(-2.562915447) == -10497);
    assert(fixed(-1.961570560) == -8034);
    assert(fixed(-0.390180644) == -1597);
}

/// One pass's sums for a line of 8: output `i` is `even[i] + odd[i]`, and output
/// `7 - i` is `even[i] - odd[i]`, for `i` below 4.
const Idct = struct { even: [4]i32, odd: [4]i32 };

/// One 8-point inverse DCT: the even part from inputs 0, 2, 4 and 6, the odd part from
/// 1, 3, 5 and 7, each a rotation shared between pairs of outputs.
inline fn idct_1d(input: [8]i32) Idct {
    const one = 1 << idct_fraction_bits;
    const rotation = (input[2] +% input[6]) *% fixed(0.5411961);
    const even_inner = rotation +% input[6] *% fixed(-1.847759065);
    const even_outer = rotation +% input[2] *% fixed(0.765366865);
    const sum_04 = (input[0] +% input[4]) *% one;
    const difference_04 = (input[0] -% input[4]) *% one;
    const sum_73 = input[7] +% input[3];
    const sum_51 = input[5] +% input[1];
    const shared = (sum_73 +% sum_51) *% fixed(1.175875602);
    const turned_71 = shared +% (input[7] +% input[1]) *% fixed(-0.899976223);
    const turned_53 = shared +% (input[5] +% input[3]) *% fixed(-2.562915447);
    const turned_73 = sum_73 *% fixed(-1.961570560);
    const turned_51 = sum_51 *% fixed(-0.390180644);
    return .{
        .even = .{
            sum_04 +% even_outer,
            difference_04 +% even_inner,
            difference_04 -% even_inner,
            sum_04 -% even_outer,
        },
        .odd = .{
            input[1] *% fixed(1.501321110) +% (turned_71 +% turned_51),
            input[3] *% fixed(3.072711026) +% (turned_53 +% turned_73),
            input[5] *% fixed(2.053119869) +% (turned_53 +% turned_51),
            input[7] *% fixed(0.298631336) +% (turned_71 +% turned_73),
        },
    };
}

fn clamp_sample(x: i32) u8 {
    return @intCast(std.math.clamp(x, 0, 255));
}

/// Transforms a block of coefficients into 8 x 8 samples, rows `stride` apart.
pub fn idct_block(target: []u8, stride: u32, block: *const [block_length]i16) void {
    assert(stride >= block_side);
    assert(target.len >= (block_side - 1) * stride + block_side);
    if (only_dc(block)) {
        // Every sample the same, as the passes make them: a flat block, common in a
        // picture's even parts, for a fraction of the work
        const sample = clamp_sample(rounded_shift(block[0], dc_shift) + level_shift);
        for (0..block_side) |row| @memset(target[row * stride ..][0..block_side], sample);
        return;
    }
    idct_block_passes(target, stride, block);
}

/// `idct_block` by its two passes: the columns', then the rows'.
pub fn idct_block_passes(target: []u8, stride: u32, block: *const [block_length]i16) void {
    assert(stride >= block_side);
    assert(target.len >= (block_side - 1) * stride + block_side);
    var values: [block_length]i32 = undefined;
    for (0..block_side) |column| idct_column(block, &values, @intCast(column));
    // Rounds to the nearest as it shifts, and moves -128..127 to 0..255
    const bias: i32 = (1 << (idct_row_shift - 1)) + (level_shift << idct_row_shift);
    for (0..block_side) |row| {
        const sums = idct_1d(values[row * block_side ..][0..block_side].*);
        const out = target[row * stride ..][0..block_side];
        inline for (0..4) |i| {
            const even = sums.even[i] +% bias;
            out[i] = clamp_sample((even +% sums.odd[i]) >> idct_row_shift);
            out[block_side - 1 - i] = clamp_sample((even -% sums.odd[i]) >> idct_row_shift);
        }
    }
}

/// Whether every coefficient but the DC one is zero.
fn only_dc(block: *const [block_length]i16) bool {
    var ac: @Vector(block_length, i16) = block.*;
    ac[0] = 0;
    return @reduce(.Or, ac) == 0;
}

fn idct_column(block: *const [block_length]i16, values: *[block_length]i32, column: u8) void {
    assert(column < block_side);
    const from = block[column..];
    var samples: [block_side]i32 = undefined;
    for (&samples, 0..) |*value, row| value.* = from[row * block_side];
    var all_zero = true;
    for (samples[1..]) |value| {
        if (value != 0) all_zero = false;
    }
    if (all_zero) {
        // Only the DC term: the whole column is that, with the bits kept for the rows
        for (0..block_side) |row| {
            values[row * block_side + column] = samples[0] *% (1 << idct_kept_bits);
        }
        return;
    }
    const sums = idct_1d(samples);
    // Back down from the fraction, rounded to the nearest, keeping `idct_kept_bits`
    const half = 1 << (idct_column_shift - 1);
    inline for (0..4) |i| {
        const even = sums.even[i] +% half;
        const last = block_side - 1 - i;
        values[i * block_side + column] = (even +% sums.odd[i]) >> idct_column_shift;
        values[last * block_side + column] = (even -% sums.odd[i]) >> idct_column_shift;
    }
}

// The reduced inverse DCTs, for a picture decoded smaller: written from the transform's
// definition (ISO/IEC 10918-1, A.3.3), not ported.

/// The reduced transforms' factors are in fixed point with this many bits of fraction,
/// and the values between their two passes keep this many.
const reduced_fraction_bits = 13;
const reduced_kept_bits = 2;
/// The bits a reduced transform's samples come out with, past the sample.
const reduced_total_bits = reduced_fraction_bits + reduced_kept_bits;
/// The DC coefficient is 8 times the block's mean, less the level shift (A.3.1).
const dc_shift = 3;
const level_shift = 128;

/// An 8-bit picture's coefficients, dequantized, are within 2^11 either way (A.3.1).
const coefficient_bits = 11;
/// A reduced transform sums at most four terms (2 bits), each a factor of at most a half.
const reduced_sum_bits = 2;

comptime {
    // The sums stay inside 32 bits for every coefficient an 8-bit picture has: a
    // damaged one's wrap, as the whole transform's do, into wrong samples, nothing worse
    const factor_bits = reduced_fraction_bits - 1;
    const column_bits = coefficient_bits + factor_bits + reduced_sum_bits;
    const kept_bits = column_bits - (reduced_fraction_bits - reduced_kept_bits);
    assert(kept_bits + factor_bits + reduced_sum_bits < 31);
    assert(reduced_total_bits > dc_shift);
}

/// The factors of a transform straight to `side` x `side` samples, from the block's
/// top-left `side` x `side` coefficients: row `i` and column `u` of the one-dimensional
/// transform both passes use, so each sample is the mean of the `8 / side` square of
/// samples it stands for in the whole transform, of those coefficients' part of it. The
/// DC coefficient's share, the same in every sample, `idct_reduced` adds exactly.
fn reduced_factors(comptime side: u8) [side][side]i32 {
    comptime assert(side * (8 / side) == 8);
    comptime assert(side < 8);
    @setEvalBranchQuota(10000);
    const span = 8 / side;
    var factors: [side][side]i32 = undefined;
    for (0..side) |i| {
        for (0..side) |u| {
            // C(u) / 2 times the transform's cosine (A.3.3) at each sample of the span,
            // averaged
            const c: f64 = if (u == 0) @sqrt(0.5) else 1;
            var sum: f64 = 0;
            for (i * span..(i + 1) * span) |x| {
                const angle = @as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16;
                sum += @cos(angle);
            }
            const factor = c / 2 * sum / span * (1 << reduced_fraction_bits);
            factors[i][u] = @intFromFloat(@round(factor));
        }
    }
    return factors;
}

/// Transforms a block's coefficients straight to `side` x `side` samples, rows `stride`
/// apart, from its top-left `side` x `side` coefficients alone: what transforming the
/// whole block and averaging squares of it gives, but for the finer coefficients' part.
pub fn idct_reduced(
    comptime side: u8,
    target: []u8,
    stride: u32,
    block: *const [block_length]i16,
) void {
    comptime assert(side < 8);
    assert(target.len >= (side - 1) * stride + side);
    const factors = comptime reduced_factors(side);
    // The columns' pass, the DC coefficient left out
    var columns: [side][side]i32 = undefined;
    inline for (0..side) |u| {
        inline for (0..side) |i| {
            var sum: i32 = 0;
            inline for (0..side) |v| {
                const coefficient: i32 = if (u == 0 and v == 0) 0 else block[v * block_side + u];
                sum +%= coefficient *% factors[i][v];
            }
            columns[i][u] = rounded_shift(sum, reduced_fraction_bits - reduced_kept_bits);
        }
    }
    // The rows' pass, from the DC coefficient's share, exact, and the level shift
    const dc = @as(i32, block[0]) << (reduced_total_bits - dc_shift);
    const base = dc +% (level_shift << reduced_total_bits);
    for (0..side) |i| {
        const out = target[i * stride ..][0..side];
        inline for (0..side) |j| {
            var sum: i32 = base;
            inline for (0..side) |u| sum +%= columns[i][u] *% factors[j][u];
            out[j] = clamp_sample(rounded_shift(sum, reduced_total_bits));
        }
    }
}

/// `value` divided by 2^`bits`, rounded half up.
fn rounded_shift(value: i32, comptime bits: u5) i32 {
    comptime assert(bits >= 1);
    return (value +% (1 << (bits - 1))) >> bits;
}

/// The mean of the `8 / side` square of samples sample (`x`, `y`) of a block made
/// `side` a side stands for, of the block's top-left `side` x `side` coefficients'
/// transform (A.3.3) in floating point, level shifted, rounded and clamped.
fn test_reduced_sample(block: *const [block_length]i16, side: u8, x: u8, y: u8) u8 {
    assert(x < side);
    assert(y < side);
    const span = 8 / side;
    var sum: f64 = 0;
    for (y * span..(y + 1) * span) |sample_y| {
        for (x * span..(x + 1) * span) |sample_x| {
            for (0..side) |v| {
                for (0..side) |u| {
                    const cu: f64 = if (u == 0) @sqrt(0.5) else 1;
                    const cv: f64 = if (v == 0) @sqrt(0.5) else 1;
                    const across = @cos(@as(f64, @floatFromInt((2 * sample_x + 1) * u)) *
                        std.math.pi / 16);
                    const down = @cos(@as(f64, @floatFromInt((2 * sample_y + 1) * v)) *
                        std.math.pi / 16);
                    sum += cu * cv / 4 * @as(f64, @floatFromInt(block[v * 8 + u])) *
                        across * down;
                }
            }
        }
    }
    const mean = sum / @as(f64, @floatFromInt(@as(u32, span) * span)) + level_shift;
    return @intFromFloat(std.math.clamp(@round(mean), 0, 255));
}

test "blocks transformed straight to fewer samples are their coarse part averaged" {
    var prng = std.Random.DefaultPrng.init(0x726564);
    const random = prng.random();
    inline for ([_]u8{ 4, 2, 1 }) |side| {
        for (0..2000) |_| {
            // Coefficients an 8-bit picture can have, the coarser the larger, and finer
            // ones the transform leaves out
            var block: [block_length]i16 = undefined;
            for (&block, 0..) |*coefficient, index| {
                const most: i16 = @intCast(@as(i32, 1024) >> @intCast(index / 8 + index % 8));
                coefficient.* = random.intRangeAtMost(i16, -most, most);
            }
            var samples: [side * side]u8 = undefined;
            idct_reduced(side, &samples, side, &block);
            for (0..side) |y| {
                for (0..side) |x| {
                    const want = test_reduced_sample(&block, side, @intCast(x), @intCast(y));
                    const got = samples[y * side + x];
                    // Within a level: the factors are rounded to 13 bits and the values
                    // between the passes to a quarter, a quarter of a level at most
                    try std.testing.expect(@abs(@as(i32, got) - want) <= 1);
                }
            }
        }
    }
}

test "a flat block is the same, transformed whole, at any size, or by its DC alone" {
    for (0..1 << 16) |bits| {
        var block: [block_length]i16 = @splat(0);
        block[0] = @bitCast(@as(u16, @intCast(bits)));
        var whole: [block_length]u8 = undefined;
        idct_block_passes(&whole, 8, &block);
        var flat: [block_length]u8 = undefined;
        idct_block(&flat, 8, &block);
        try std.testing.expectEqualSlices(u8, &whole, &flat);
        var four: [16]u8 = undefined;
        idct_reduced(4, &four, 4, &block);
        var one: [1]u8 = undefined;
        idct_reduced(1, &one, 1, &block);
        for (four) |sample| try std.testing.expectEqual(whole[0], sample);
        try std.testing.expectEqual(whole[0], one[0]);
    }
}
