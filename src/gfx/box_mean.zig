//! The one box mean: a picture's samples brought to pixels of another size or place,
//! each pixel the mean of the samples its footprint covers, each sample weighted by the
//! share of it the footprint covers (its area: its shares along the two sides
//! multiplied), summed in whole numbers and rounded to the nearest gray. Every
//! reduction of a picture's samples to pixels is this one: a decoded picture fitted to
//! its size as its rows come (rows.zig), the picture viewer zoomed out
//! (picture_zoom.zig), and a PDF's pictures drawn on its page (render/picture.zig).
//!
//! A footprint along one side is a `Side`: the samples it covers, from `first` to before
//! `end`, the first and the last in part (`first_share` and `last_share` of a whole
//! sample's `unit`) and those between whole. A side of `source` samples cut into
//! `target` pixels gives each pixel exactly `source / target` samples, its ends whole
//! numbers of `target`ths of a sample (`Side.exact`), so every share is exact. A
//! footprint placed anywhere, as a page's pixel through a picture's transform or a
//! zoomed view's is, has its ends rounded to the nearest `fine`th of a sample
//! (`Side.within`).
//!
//! Rounded to the nearest, half up, a mean is off by half a gray at most either way,
//! where rounded down it was darker by half a gray on average.
//!
//! Sums, shares and totals are added and multiplied with wrapping operators: every
//! picture is at most `decoded.pixels_max` samples, so a box's sum at a whole `fine` of
//! each, times the lightest gray, stays inside 64 bits (the comptime below), and the
//! app's safe build need not check each step on the device's 32-bit core, where the
//! checks cost more than the sums, a pixel's mean being worked out for every pixel.
const std = @import("std");
const assert = std.debug.assert;
const decoded = @import("decoded.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;

/// The lightest gray: a sum is at most its weights' total times this.
const gray_max = std.math.maxInt(u8);

/// The shares of a sample a placed footprint's ends are rounded to: the fewest that keep
/// a pixel mixing two samples within half a gray of their exact mean (a share off by
/// half a `fine`th moves it by `gray_max / (2 * fine)`).
pub const fine: u32 = gray_max + 1;

comptime {
    assert(gray_max < fine); // So `gray_max / (2 * fine)` is under half a gray
    // A box's sum: every sample of the largest picture at a whole `fine` squared
    assert(@as(u128, decoded.pixels_max) * fine * fine * gray_max <= std.math.maxInt(u64));
}

/// The samples a pixel's footprint covers along one side, and how much of each, in
/// shares of `unit`: the first and the last in part, those between whole.
pub const Side = struct {
    first: u32,
    end: u32,
    /// The first sample's share, and the last's: the same sample's for one alone.
    first_share: u32,
    last_share: u32,
    /// A whole sample's share.
    unit: u32,

    /// Pixel `index` of `target` along a side of `source` samples: exactly the samples
    /// from `index * source / target` to `(index + 1) * source / target`, in shares of
    /// `target`ths of a sample, `source` of them in all.
    pub fn exact(index: u32, source: u32, target: u32) Side {
        assert(index < target);
        assert(source > 0);
        const start = @as(u64, index) * source; // In `target`ths of a sample
        const finish = start + source;
        const first: u32 = @intCast(start / target);
        const end: u32 = @intCast(div_ceil(u64, finish, target));
        const side = shared(first, end, start, finish, target);
        assert(side.total() == source);
        return side;
    }

    /// The footprint from `start` to `finish` samples along a side `count` long, its ends
    /// rounded to the nearest `fine`th of a sample, and at least one apart, so a footprint
    /// thinner than that still takes some of the sample under it. Null where it covers
    /// none of the side (or isn't a number); a part past either end is left out.
    pub fn within(start: f32, finish: f32, count: u32) ?Side {
        assert(count > 0);
        assert(count <= decoded.side_max);
        const length: f32 = @floatFromInt(count);
        if (!(start < length)) return null; // Past the far end, or no number
        if (!(finish > 0)) return null; // Before the near end
        // On the side, in `fine`ths
        const most = @as(u64, count) * fine;
        const low: u64 = @intFromFloat(@round(@max(start, 0) * fine));
        const high: u64 = @intFromFloat(@round(@min(finish, length) * fine));
        const from = @min(low, most - 1);
        const to = std.math.clamp(high, from + 1, most);
        const first: u32 = @intCast(from / fine);
        const side = shared(first, @intCast(div_ceil(u64, to, fine)), from, to, fine);
        assert(side.end <= count);
        return side;
    }

    /// The side from `start` to `finish`, in `unit`ths of a sample, which cover the
    /// samples `first` to before `end`.
    fn shared(first: u32, end: u32, start: u64, finish: u64, unit: u32) Side {
        assert(first < end);
        assert(start < finish);
        const side: Side = if (end - first == 1) .{
            .first = first,
            .end = end,
            .first_share = @intCast(finish - start),
            .last_share = @intCast(finish - start),
            .unit = unit,
        } else .{
            .first = first,
            .end = end,
            .first_share = @intCast(@as(u64, first + 1) * unit - start),
            .last_share = @intCast(finish - @as(u64, end - 1) * unit),
            .unit = unit,
        };
        side.invariants();
        return side;
    }

    fn invariants(side: Side) void {
        assert(side.first < side.end);
        assert(side.first_share > 0);
        assert(side.first_share <= side.unit);
        assert(side.last_share > 0);
        assert(side.last_share <= side.unit);
        if (side.end - side.first == 1) assert(side.first_share == side.last_share);
    }

    /// Sample `index`'s share: whole between the first and the last.
    pub fn share(side: Side, index: u32) u32 {
        assert(index >= side.first);
        assert(index < side.end);
        if (index == side.first) return side.first_share;
        if (index + 1 == side.end) return side.last_share;
        return side.unit;
    }

    /// Every sample's share added up: the footprint's length in shares.
    pub fn total(side: Side) u64 {
        assert(side.first < side.end);
        if (side.end - side.first == 1) return side.first_share;
        const between = @as(u64, side.end - side.first - 2) *% side.unit;
        return between +% side.first_share +% side.last_share;
    }

    /// The shares of the samples before sample `index` added up: none before the first,
    /// all after the last.
    pub fn before(side: Side, index: u32) u64 {
        side.invariants();
        if (index <= side.first) return 0;
        if (index >= side.end) return side.total();
        // Past the first, before the last: the first's share and whole ones after it
        const shares = side.first_share + @as(u64, index - side.first - 1) * side.unit;
        assert(shares < side.total());
        return shares;
    }
};

/// The samples of `values` that `side` covers, each times its share, added up: a row
/// of a picture's grays across, or a column's sums so far down.
pub fn weighted(comptime Value: type, values: []const Value, side: Side) u64 {
    assert(side.first < side.end);
    assert(side.end <= values.len);
    const first: u64 = values[side.first];
    if (side.end - side.first == 1) return first *% side.first_share;
    var between: u64 = 0;
    for (values[side.first + 1 .. side.end - 1]) |value| between +%= value;
    const last: u64 = values[side.end - 1];
    return first *% side.first_share +% between *% side.unit +% last *% side.last_share;
}

/// The mean of the samples of one row of grays, `values`, under the footprint across
/// `side`: a footprint down within one sample, whose share of it is the same for every
/// sample across and divides out. The one sample's own gray for a footprint within one,
/// as the mean of one is.
pub fn across(values: []const u8, side: Side) u8 {
    assert(side.first < side.end);
    assert(side.end <= values.len);
    if (side.end - side.first == 1) return values[side.first];
    return mean(weighted(u8, values, side), side.total());
}

/// A footprint across of at most three samples, as a pixel of a picture drawn larger
/// than its samples, near their size, or up to half of it has: three samples in a row
/// from `first` and their shares worked out once, so a row of such pixels' means
/// (`narrow_means`) is three multiplies, two adds and a divide each, in 32 bits, with
/// nothing checked along the way. The same means `weighted` and `mean` give: a sample
/// of the three it doesn't cover has a share of none. Twelve bytes, its shares and
/// total in 16 bits each, as the device's loads are most of a pixel's time, measured.
pub const Narrow = extern struct {
    first: u32,
    shares: [3]u16,
    /// The footprint's total, none for a pixel outside the picture.
    total: u16,

    /// The pixel outside the picture: no mean.
    pub const outside: Narrow = .{ .first = 0, .shares = @splat(0), .total = 0 };

    /// `side`, of a row `samples` long, as a narrow footprint: its three samples from
    /// its first, or from the third from the row's end where that's before it, so the
    /// three lie in the row. Null for one of more than three samples, of shares past
    /// `fine` (an exact footprint's, whose unit may be anything), or of a row too short.
    pub fn of(side: Side, samples: u32) ?Narrow {
        assert(side.first < side.end);
        assert(side.end <= samples);
        const count = side.end - side.first;
        if (count > 3) return null;
        if (side.unit > fine) return null;
        if (samples < 3) return null;
        var narrow: Narrow = .{
            .first = @min(side.first, samples - 3),
            .shares = @splat(0),
            .total = 0,
        };
        for (&narrow.shares, narrow.first..) |*share, index| {
            if (index < side.first or index >= side.end) continue; // Not covered: none
            share.* = @intCast(side.share(@intCast(index))); // A `fine` at most
        }
        narrow.total = @intCast(side.total());
        assert(narrow.total <= narrow_most);
        const shares = narrow.shares;
        assert(@as(u32, narrow.total) == @as(u32, shares[0]) + shares[1] + shares[2]);
        return narrow;
    }
};

/// The most a narrow footprint's shares add up to: three whole samples.
const narrow_most: u32 = 3 * fine;

comptime {
    assert(narrow_most <= std.math.maxInt(u16)); // A narrow footprint's total in 16 bits
}
/// The most a footprint's shares down may add up to for `narrow_means`: its sums, of
/// `values` at most the lightest gray times that, times a narrow footprint's shares,
/// and half the product of their totals, all stay in 32 bits.
pub const narrow_down_most: u32 = std.math.maxInt(u32) / (narrow_most * (gray_max + 1));

/// Each pixel's mean, into `means`, of `values` (a row of grays, or each column's sums
/// down a footprint whose shares add up to `total_down`) under its narrow footprint
/// across: as `mean(weighted(...), narrow.total * total_down)` gives it. The bounds that
/// keep every step in 32 bits (`narrow_down_most`) and every sample inside `values`
/// (`samples`, the row's length, its footprints made for: `Narrow.of`) are checked once
/// here, not each step. A footprint within the first of its samples, of a row of grays,
/// is that sample.
pub fn narrow_means(
    comptime Value: type,
    means: []u8,
    narrows: []const Narrow,
    values: []const Value,
    samples: u32,
    total_down: u32,
) void {
    assert(means.len == narrows.len);
    assert(samples <= values.len);
    assert(samples >= 3); // As every narrow footprint's row is
    assert(total_down > 0);
    assert(total_down <= narrow_down_most);
    assert(@as(u64, narrow_most) * total_down * (gray_max + 1) <= std.math.maxInt(u32));
    const at = values.ptr; // Every footprint's three samples are before `samples`
    for (means, narrows) |*value, narrow| {
        if (narrow.total == 0) continue; // Outside the picture: no mean
        const w = narrow.shares;
        const three = at + narrow.first;
        if (Value == u8 and w[0] == narrow.total) {
            value.* = @truncate(three[0]); // One sample of one row: its own gray
            continue;
        }
        const sum = @as(u32, three[0]) *% w[0] +% @as(u32, three[1]) *% w[1] +%
            @as(u32, three[2]) *% w[2];
        const total = @as(u32, narrow.total) *% total_down;
        value.* = @truncate((sum +% total / 2) / total);
    }
}

/// The grays added at once by `add_down`: as many as the target's vector registers hold.
const row_lanes = std.simd.suggestVectorLength(u8) orelse 1;

/// A row of grays, each times `share` (a row's share of a footprint down), added to the
/// sum below each, `row_lanes` at a time: so a box's rows are summed down whole rows at
/// once, then each sum weighted across (`weighted`). A hot loop: plain arguments.
/// Wrapping, as the caller's `Sum` holds a column's sums, its shares down adding up to
/// its footprint's total at most, times the lightest gray: the checks would only cost.
pub fn add_down(comptime Sum: type, sums: []Sum, row: []const u8, share: u32) void {
    assert(sums.len == row.len);
    assert(share > 0);
    const Lanes = @Vector(row_lanes, Sum);
    const by: Lanes = @splat(share);
    const whole: u32 = @intCast(row.len - row.len % row_lanes);
    var at: u32 = 0;
    while (at < whole) : (at += row_lanes) {
        const values: @Vector(row_lanes, u8) = row[at..][0..row_lanes].*;
        const before: Lanes = sums[at..][0..row_lanes].*;
        sums[at..][0..row_lanes].* = before +% @as(Lanes, values) *% by;
    }
    for (sums[whole..], row[whole..]) |*sum, value| sum.* +%= @as(Sum, value) *% share;
}

/// The mean gray of a box whose samples' grays times their weights add up to `sum`,
/// the weights to `total`: rounded to the nearest, half up. In 32 bits where both fit,
/// a single instruction on the device where 64 bits are a call into its C library.
pub fn mean(sum: u64, total: u64) u8 {
    assert(total > 0);
    assert(sum <= total *% gray_max); // A mean of grays is a gray
    const rounded = sum +% total / 2;
    // In 32 bits only when both fit: a mean under half a gray has a total past its
    // rounded sum
    const quotient = if (@max(rounded, total) <= std.math.maxInt(u32))
        @as(u32, @truncate(rounded)) / @as(u32, @truncate(total))
    else
        rounded / total;
    return @truncate(quotient); // At most `gray_max`, as the sum is
}

/// The mean of the grays of the picture `pixels`, `width` across, under the footprint
/// `columns` by `rows`: each sample weighted by its share across times its share down.
pub fn of(pixels: []const u8, width: u32, columns: Side, rows: Side) u8 {
    assert(columns.end <= width);
    assert(@as(u64, rows.end) * width <= pixels.len);
    var sum: u64 = 0;
    for (rows.first..rows.end) |row| {
        const line = pixels[row * width ..][0..width];
        sum +%= weighted(u8, line, columns) *% rows.share(@intCast(row));
    }
    return mean(sum, columns.total() *% rows.total());
}

test "exact footprints tile their side, each sample's shares adding up to a whole" {
    var prng = std.Random.DefaultPrng.init(0x74696c65);
    const random = prng.random();
    for (0..500) |_| {
        const source = 1 + random.uintLessThan(u32, 300);
        const target = 1 + random.uintLessThan(u32, 300);
        var given: [300]u64 = @splat(0);
        for (0..target) |index| {
            const side: Side = .exact(@intCast(index), source, target);
            try std.testing.expectEqual(@as(u64, source), side.total());
            for (side.first..side.end) |sample| given[sample] += side.share(@intCast(sample));
        }
        // Every sample given out whole, a `target`th at a time: no more, no less
        for (given[0..source]) |shares| try std.testing.expectEqual(@as(u64, target), shares);
    }
}

test "a placed footprint's shares are its overlap with each sample, to a fine-th" {
    // From 1.25 to 3.5 samples: three quarters of sample 1, all of 2, half of 3
    const side = Side.within(1.25, 3.5, 10).?;
    try std.testing.expectEqual(@as(u32, 1), side.first);
    try std.testing.expectEqual(@as(u32, 4), side.end);
    try std.testing.expectEqual(fine * 3 / 4, side.share(1));
    try std.testing.expectEqual(fine, side.share(2));
    try std.testing.expectEqual(fine / 2, side.share(3));
    try std.testing.expectEqual(@as(u64, fine * 9 / 4), side.total());
    try std.testing.expectEqual(@as(u64, fine * 7 / 4), side.before(3));
    // Within one sample, past the side's ends, outside it, and of no width
    try std.testing.expectEqual(@as(u64, fine / 4), Side.within(5.5, 5.75, 10).?.total());
    const clipped = Side.within(-2, 0.5, 10).?;
    try std.testing.expectEqual(@as(u64, fine / 2), clipped.total());
    try std.testing.expectEqual(@as(?Side, null), Side.within(10, 11, 10));
    try std.testing.expectEqual(@as(?Side, null), Side.within(-3, 0, 10));
    try std.testing.expectEqual(@as(?Side, null), Side.within(std.math.nan(f32), 1, 10));
    try std.testing.expectEqual(@as(u64, 1), Side.within(4, 4, 10).?.total());
}

test "a mean is rounded to the nearest gray, half up, in 32 bits or 64 alike" {
    try std.testing.expectEqual(@as(u8, 34), mean(101, 3)); // 33.67
    try std.testing.expectEqual(@as(u8, 33), mean(100, 3)); // 33.33
    try std.testing.expectEqual(@as(u8, 2), mean(3, 2)); // 1.5, half up
    try std.testing.expectEqual(@as(u8, 255), mean(255 * 7, 7));
    // A box of a hundred million white samples, its sum past 32 bits
    const many: u64 = 100_000_000;
    try std.testing.expectEqual(@as(u8, 255), mean(255 * many, many));
    try std.testing.expectEqual(@as(u8, 128), mean(255 * many / 2, many)); // 127.5
}

test "a mean in 32 bits is the one 64 bits give, and a dark box past 32 bits is black" {
    // Totals either side of where 32 bits end, each with sums from black to white
    const limit: u64 = std.math.maxInt(u32);
    var prng = std.Random.DefaultPrng.init(0x6d65616e);
    const random = prng.random();
    for (0..20_000) |index| {
        const near = random.uintAtMost(u64, 4096);
        const far = 1 + random.uintAtMost(u64, limit * 3);
        const total = if (index % 2 == 0) far else limit - near;
        const sum = random.uintAtMost(u64, total * gray_max);
        const wanted: u8 = @intCast((sum + total / 2) / total);
        try std.testing.expectEqual(wanted, mean(sum, total));
    }
    // Small boxes, every sum
    for (1..64) |total| {
        for (0..total * gray_max + 1) |sum| {
            const wanted: u8 = @intCast((sum + total / 2) / total);
            try std.testing.expectEqual(wanted, mean(sum, total));
        }
    }
    // 2^32 black samples: their rounded sum fits 32 bits, their total doesn't
    try std.testing.expectEqual(@as(u8, 0), mean(0, limit + 1));
    try std.testing.expectEqual(@as(u8, 0), mean(0, limit + 3));
    try std.testing.expectEqual(@as(u8, 1), mean(limit + 3, limit + 3));
}

test "a picture's box mean weighs each sample by its share across times its share down" {
    // A 2 by 2 picture under a footprint of the right half of its left column and
    // all of its right one, and its bottom row: (100 * 1/2 + 200) / 1.5
    const pixels = [_]u8{ 0, 0, 100, 200 };
    const columns = Side.within(0.5, 2, 2).?;
    const rows = Side.within(1, 2, 2).?;
    try std.testing.expectEqual(@as(u8, 167), of(&pixels, 2, columns, rows));
    // A footprint within one sample is that sample's gray
    const inside = Side.within(1.2, 1.3, 2).?;
    try std.testing.expectEqual(@as(u8, 200), of(&pixels, 2, inside, inside));
}

test "a narrow footprint's mean is the one the general sums give, a row or a column's sums" {
    var prng = std.Random.DefaultPrng.init(0x6e6172);
    const random = prng.random();
    var row: [16]u8 = undefined;
    for (0..2000) |_| {
        random.bytes(&row);
        // A footprint of up to three samples across, and one down of any shares
        const start = random.float(f32) * 13;
        const side = Side.within(start, start + random.float(f32) * 2, row.len).?;
        const narrow = Narrow.of(side, row.len) orelse continue;
        var means: [1]u8 = undefined;
        narrow_means(u8, &means, &.{narrow}, &row, row.len, 1);
        try std.testing.expectEqual(mean(weighted(u8, &row, side), side.total()), means[0]);
        const total_down = 1 + random.uintLessThan(u32, 2 * fine);
        var sums: [16]u32 = undefined;
        for (&sums, row) |*sum, gray| sum.* = @as(u32, gray) * total_down;
        narrow_means(u32, &means, &.{narrow}, &sums, row.len, total_down);
        const general = mean(weighted(u32, &sums, side), side.total() * total_down);
        try std.testing.expectEqual(general, means[0]);
    }
}
