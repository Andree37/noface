//! A JPEG 2000 tile-component's samples from its subbands (ITU-T T.800 | ISO/IEC
//! 15444-1, Annex F): the inverse discrete wavelet transform, 5-3 reversible on whole
//! numbers or 9-7 irreversible on reals, one resolution level after another (F.3.1's
//! IDWT), each the subbands of the level below put together into the next (F.3.2's
//! 2D_SR): every row filtered (HOR_SR), then every column (VER_SR), each signal
//! extended symmetrically past its ends (F.3.7) and lifted (F.3.8).
//!
//! The coefficients are kept in one plane, as wide as the resolution made last: each
//! level's low-pass subband in its top left corner, its high-pass ones right of and
//! below it (HL, LH, HH), as `Level` places them, so each level's samples are made in
//! place, the corner the next one starts from.
const std = @import("std");
const assert = std.debug.assert;

/// How far a signal is extended past each end (F.3.7): the most the 9-7 filter's lifting
/// reaches, four steps of one sample each, an even count so a sample's place in the
/// extended signal has its own parity.
const extension = 4;
/// The columns filtered at once, as a strip, so a row of them is read at a time; and the
/// rows filtered at once, a lane each, so a row's lifting is a vector's.
pub const lanes = 8;

comptime {
    assert(extension % 2 == 0);
    assert(lanes > 0);
}

/// The lifting parameters of the 9-7 irreversible filter (F.3.8.2, table F.4).
const alpha: f32 = -1.586134342059924;
const beta: f32 = -0.052980118572961;
const gamma: f32 = 0.882911075530934;
const delta: f32 = 0.443506852043971;
const kappa: f32 = 1.230174104914001;

/// A resolution level made from the one below: its samples' coordinates (B.5's trx0,
/// trx1, try0, try1), whose parity says which are low-pass.
pub const Level = struct {
    x0: u32,
    x1: u32,
    y0: u32,
    y1: u32,

    pub fn width(level: Level) u32 {
        return level.x1 - level.x0;
    }

    pub fn height(level: Level) u32 {
        return level.y1 - level.y0;
    }

    /// The low-pass samples across: the level below's width (B.5).
    fn low_width(level: Level) u32 {
        return ceil_half(level.x1) - ceil_half(level.x0);
    }

    fn low_height(level: Level) u32 {
        return ceil_half(level.y1) - ceil_half(level.y0);
    }
};

fn ceil_half(value: u32) u32 {
    return value / 2 + value % 2;
}

/// The filter's buffer for a signal as long as `side`, the longest side of a plane,
/// extended at both ends: as many rows of `lanes` samples.
pub fn line_length(side: u32) u32 {
    return side + 2 * extension;
}

/// A row of a strip's samples, a lane a column.
pub fn Lanes(comptime T: type) type {
    return @Vector(lanes, T);
}

/// The tile-component's samples made from its subbands in `plane`, `stride` wide, level
/// by level as `levels` go up, each through the 5-3 filter or the 9-7 one as `T` is a
/// whole number or a real; `line` the filter's buffer, `line_length` of the widest.
pub fn inverse(
    comptime T: type,
    plane: []T,
    stride: u32,
    levels: []const Level,
    line: []Lanes(T),
) void {
    for (levels) |level| {
        if (level.width() == 0 or level.height() == 0) continue;
        assert(level.width() <= stride);
        assert(@as(u64, level.height() - 1) * stride + level.width() <= plane.len);
        assert(line.len >= line_length(@max(level.width(), level.height())));
        var y: u32 = 0;
        while (y < level.height()) : (y += lanes) {
            const rows = @min(lanes, level.height() - y);
            filter_rows(T, plane[y * stride ..], stride, rows, level, line);
        }
        var x: u32 = 0;
        while (x < level.width()) : (x += lanes) {
            const strip = @min(lanes, level.width() - x);
            filter_strip(T, plane[x..], stride, strip, level, line);
        }
    }
}

/// HOR_SR on `rows` rows from the plane's start, `stride` wide, a lane each: their
/// low-pass samples, then their high-pass ones, interleaved by the parity of their place
/// from the level's `x0`, filtered a column of the rows at a time, and written back in
/// order. Each row's samples go through the same steps as a row filtered alone.
fn filter_rows(
    comptime T: type,
    plane: []T,
    stride: u32,
    rows: u32,
    level: Level,
    line: []Lanes(T),
) void {
    assert(rows > 0);
    assert(rows <= lanes);
    const length = level.width();
    assert(line.len >= length + 2 * extension);
    const signal = line[0 .. length + 2 * extension];
    const low = level.low_width();
    var lows: u32 = 0;
    var highs: u32 = low;
    for (0..length) |index| {
        const even = (level.x0 + index) % 2 == 0;
        const from = if (even) lows else highs;
        var values: [lanes]T = @splat(0);
        for (values[0..rows], 0..) |*value, r| value.* = plane[r * stride + from];
        signal[extension + index] = values;
        if (even) lows += 1 else highs += 1;
    }
    assert(lows == low);
    filter(Lanes(T), signal, level.x0 % 2, length);
    for (0..length) |index| {
        const values: [lanes]T = signal[extension + index];
        for (values[0..rows], 0..) |value, r| plane[r * stride + index] = value;
    }
}

/// VER_SR on `strip` columns from the plane's start, `stride` wide: their low-pass rows,
/// then their high-pass ones, interleaved by the parity of their place from the level's
/// `y0`, filtered a row of the strip at a time, and written back in order.
fn filter_strip(
    comptime T: type,
    plane: []T,
    stride: u32,
    strip: u32,
    level: Level,
    line: []Lanes(T),
) void {
    assert(strip > 0);
    assert(strip <= lanes);
    const height = level.height();
    const signal = line[0 .. height + 2 * extension];
    const low = level.low_height();
    var lows: u32 = 0;
    var highs: u32 = low;
    for (0..height) |index| {
        const even = (level.y0 + index) % 2 == 0;
        const from = if (even) lows else highs;
        var values: [lanes]T = @splat(0);
        @memcpy(values[0..strip], plane[from * stride ..][0..strip]);
        signal[extension + index] = values;
        if (even) lows += 1 else highs += 1;
    }
    assert(lows == low);
    filter(Lanes(T), signal, level.y0 % 2, height);
    for (0..height) |index| {
        const values: [lanes]T = signal[extension + index];
        @memcpy(plane[index * stride ..][0..strip], values[0..strip]);
    }
}

/// The sample type of a signal's elements: a sample, or a strip's row of them.
fn Sample(comptime E: type) type {
    return switch (@typeInfo(E)) {
        .vector => |vector| vector.child,
        else => E,
    };
}

/// `value` as a signal's element: a strip's row of it, or itself.
fn constant(comptime E: type, comptime value: anytype) E {
    return switch (@typeInfo(E)) {
        .vector => @splat(value),
        else => value,
    };
}

/// What a signal's whole-number elements are shifted by: a strip's row of it, or itself.
fn Shift(comptime E: type) type {
    return switch (@typeInfo(E)) {
        .vector => |vector| @Vector(vector.len, std.math.Log2Int(vector.child)),
        else => std.math.Log2Int(E),
    };
}

/// 1D_SR (F.3.6) on a signal of `length` samples from `signal[extension]`, `parity`
/// that of its first sample's place: extended (F.3.7), lifted (F.3.8), the samples in
/// place; each element a sample, or a strip's row of them.
fn filter(comptime E: type, signal: []E, parity: u32, length: u32) void {
    assert(signal.len == length + 2 * extension);
    assert(parity < 2);
    if (length == 1) {
        // A single sample: a low-pass one as it is, a high-pass one halved (F.3.6)
        if (parity == 1) signal[extension] = halved(E, signal[extension]);
        return;
    }
    extend(E, signal, length);
    // Index `j` of the extended signal is at a place of parity `(j + parity) % 2`, as
    // `extension` is even: the first even place is at index `parity`
    switch (Sample(E)) {
        i32 => lift_reversible(E, signal, parity),
        f32 => lift_irreversible(E, signal, parity),
        else => @compileError("a wavelet's samples are i32 (5-3) or f32 (9-7)"),
    }
}

fn halved(comptime E: type, value: E) E {
    return switch (Sample(E)) {
        i32 => value >> constant(Shift(E), 1),
        f32 => value * constant(E, 0.5),
        else => @compileError("a wavelet's samples are i32 (5-3) or f32 (9-7)"),
    };
}

/// The signal extended past both ends by `extension`, periodically and symmetrically
/// about its first and last samples (F.3.7, PSE), as many times over as a short one
/// needs.
fn extend(comptime E: type, signal: []E, length: u32) void {
    assert(length >= 2);
    assert(signal.len == length + 2 * extension);
    const period = 2 * (length - 1);
    for (0..extension) |k| {
        const before = reflected(@as(i64, @intCast(k)) - extension, period);
        signal[k] = signal[extension + before];
        const after = reflected(@as(i64, length) + @as(i64, @intCast(k)), period);
        signal[extension + length + k] = signal[extension + after];
    }
}

/// PSE's place within the signal for place `place` outside it (F.3.7, F-4).
fn reflected(place: i64, period: u32) u32 {
    assert(period >= 2);
    const wrapped: u32 = @intCast(@mod(place, period));
    const inside = @min(wrapped, period - wrapped);
    assert(inside <= period / 2);
    return inside;
}

/// The first index past 0 of the extended signal at a place of parity `odd`, its first
/// sample's being `parity`: every lifting step leaves the signal's two ends alone.
fn first_of(parity: u32, odd: u32) u32 {
    assert(parity < 2);
    assert(odd < 2);
    const first = (parity + odd) % 2;
    return if (first == 0) 2 else first;
}

/// The 5-3 reversible filter's lifting (F.3.8.1, F-5 and F-6): each even sample less a
/// quarter of its neighbours' sum, rounded down, then each odd one plus half of its
/// neighbours'. Wrapping: a damaged file's coefficients near 31 bits (Mb of 30, A.6.4)
/// sum past an i32, and draw wrong grays instead of stopping the reader; a picture as
/// coded never comes near.
fn lift_reversible(comptime E: type, signal: []E, parity: u32) void {
    assert(parity < 2);
    assert(signal.len > 2 * extension);
    const end = signal.len - 1;
    var j = first_of(parity, 0);
    while (j < end) : (j += 2) {
        const around = signal[j - 1] +% signal[j + 1] +% constant(E, 2);
        signal[j] -%= around >> constant(Shift(E), 2);
    }
    j = first_of(parity, 1);
    while (j < end) : (j += 2) {
        signal[j] +%= (signal[j - 1] +% signal[j + 1]) >> constant(Shift(E), 1);
    }
}

/// The 9-7 irreversible filter's lifting (F.3.8.2, F-7): the even samples scaled by K
/// and the odd by its reciprocal, then four lifting steps, even and odd in turn.
fn lift_irreversible(comptime E: type, signal: []E, parity: u32) void {
    assert(parity < 2);
    assert(signal.len > 2 * extension);
    // Even places first from index `parity`, as `first_of` counts them; odd ones from
    // the other
    var j: u32 = parity;
    while (j < signal.len) : (j += 2) signal[j] *= constant(E, kappa);
    j = 1 - parity;
    while (j < signal.len) : (j += 2) signal[j] *= constant(E, 1 / kappa);
    lift_step(E, signal, first_of(parity, 0), delta);
    lift_step(E, signal, first_of(parity, 1), gamma);
    lift_step(E, signal, first_of(parity, 0), beta);
    lift_step(E, signal, first_of(parity, 1), alpha);
}

/// One lifting step: each sample from index `first`, every other one, less `factor`
/// times its two neighbours' sum.
fn lift_step(comptime E: type, signal: []E, first: u32, comptime factor: f32) void {
    assert(first == 1 or first == 2);
    assert(signal.len > 2 * extension);
    const end = signal.len - 1;
    var j = first;
    while (j < end) : (j += 2) signal[j] -= constant(E, factor) * (signal[j - 1] + signal[j + 1]);
}

test "a 5-3 level puts back the signal a forward transform split" {
    // A row of 7 at an odd start: lows at the even places 2, 4, 6 and 8 (4 of them)
    const samples = [_]i32{ 10, 200, 33, -5, 77, 0, 128 };
    const x0: u32 = 3;
    var forward: [7]i32 = undefined;
    test_forward_53(&samples, x0, &forward);
    var plane = forward;
    var line: [line_length(7)]Lanes(i32) = undefined;
    const level: Level = .{ .x0 = x0, .x1 = x0 + 7, .y0 = 0, .y1 = 1 };
    // One row only: VER_SR of a single sample at an even place keeps it
    inverse(i32, &plane, 7, &.{level}, &line);
    try std.testing.expectEqualSlices(i32, &samples, &plane);
}

test "a 5-3 level of coefficients near 31 bits, as a damaged file has, wraps" {
    // A cleanup pass at plane 29 of Mb 30 writes 2^29 and half a step: lows one sign,
    // highs the other, whose neighbours' sums pass an i32
    const one_pass: i32 = (1 << 29) + (1 << 28);
    var plane: [8]i32 = .{ -one_pass, -one_pass, -one_pass, -one_pass } ++
        .{ one_pass, one_pass, one_pass, one_pass };
    var line: [line_length(8)]Lanes(i32) = undefined;
    inverse(i32, &plane, 8, &.{.{ .x0 = 0, .x1 = 8, .y0 = 0, .y1 = 1 }}, &line);
    // Two high-pass samples at the top of 31 bits, around a low one
    const most: i32 = std.math.maxInt(i32) >> 1;
    var row: [4]i32 = .{ 0, 0, most, most };
    inverse(i32, &row, 4, &.{.{ .x0 = 0, .x1 = 4, .y0 = 0, .y1 = 1 }}, &line);
}

/// The forward 5-3 transform of one row (F.4.8.1, as an encoder makes it), its lows
/// first, then its highs: to test the inverse against.
fn test_forward_53(samples: []const i32, x0: u32, out: []i32) void {
    const n = samples.len;
    var extended: [7 + 2 * extension]i32 = undefined;
    for (0..n + 2 * extension) |k| {
        const place = @as(i64, @intCast(k)) - extension;
        const period: u32 = @intCast(2 * (n - 1));
        const within = place >= 0 and place < n;
        const inside = if (within) @as(u32, @intCast(place)) else reflected(place, period);
        extended[k] = samples[inside];
    }
    // Odd places first, then even ones (F-8 and F-9)
    var k: u32 = 1;
    while (k < extended.len - 1) : (k += 1) {
        if ((x0 + k) % 2 == 1) extended[k] -= (extended[k - 1] + extended[k + 1]) >> 1;
    }
    k = 1;
    while (k < extended.len - 1) : (k += 1) {
        if ((x0 + k) % 2 == 0) extended[k] += (extended[k - 1] + extended[k + 1] + 2) >> 2;
    }
    var lows: u32 = 0;
    var highs: u32 = @intCast(ceil_half(x0 + @as(u32, @intCast(n))) - ceil_half(x0));
    for (0..n) |index| {
        if ((x0 + index) % 2 == 0) {
            out[lows] = extended[extension + index];
            lows += 1;
        } else {
            out[highs] = extended[extension + index];
            highs += 1;
        }
    }
}
