//! A JPEG 2000 tile-component's samples from its subbands (ITU-T T.800, annex F): the
//! inverse wavelet transform (F.3.1), 5-3 on whole numbers or 9-7 on reals, a resolution
//! level after another, in one plane: each level's low-pass subband in its top left corner,
//! its high-pass ones right of and below it, as `Level` places them.
const std = @import("std");
const assert = std.debug.assert;

/// How far a signal is extended past each end (F.3.7): the most the 9-7 filter's lifting
/// reaches, a sample a step, and an even count, so an index has its place's parity.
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

/// The tile-component's samples made from its subbands in `plane`, `stride` wide, level by
/// level as `levels` go up; `line` the filter's buffer, `line_length` of the widest.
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

/// HOR_SR on `rows` rows from the plane's start, `stride` wide, a lane each: their low-pass
/// samples and high-pass ones interleaved by their places' parity, and filtered in order.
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

/// VER_SR on `strip` columns from the plane's start, `stride` wide: their low-pass rows and
/// high-pass ones interleaved by their places' parity, filtered a row of the strip at once.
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

/// 1D_SR (F.3.6), in place, on `length` samples (or a strip's rows of them) from
/// `signal[extension]`, `parity` its first sample's place's.
fn filter(comptime E: type, signal: []E, parity: u32, length: u32) void {
    assert(signal.len == length + 2 * extension);
    assert(parity < 2);
    const single_sample = length == 1;
    if (single_sample) {
        const high_pass = parity == 1;
        if (high_pass) signal[extension] = halved(E, signal[extension]);
        return;
    }
    extend(E, signal, length);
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

/// The signal extended past both ends by `extension`, symmetrically about its first and last
/// samples (F.3.7, PSE), as many times over as a short one needs.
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

/// The 5-3 reversible filter's lifting (F.3.8.1, F-5 and F-6), wrapping: only a damaged
/// file's coefficients near 31 bits sum past an i32, and those draw wrong grays.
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
    const first_even = parity;
    const first_odd = 1 - parity;
    var j: u32 = first_even;
    while (j < signal.len) : (j += 2) signal[j] *= constant(E, kappa);
    j = first_odd;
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

test "a 5-3 level puts back the signal a forward transform split, from an odd start" {
    const samples = [_]i32{ 10, 200, 33, -5, 77, 0, 128 };
    const x0: u32 = 3;
    var forward: [7]i32 = undefined;
    test_forward_53(&samples, x0, &forward);
    var plane = forward;
    var line: [line_length(7)]Lanes(i32) = undefined;
    const one_row: Level = .{ .x0 = x0, .x1 = x0 + 7, .y0 = 0, .y1 = 1 };
    inverse(i32, &plane, 7, &.{one_row}, &line);
    try std.testing.expectEqualSlices(i32, &samples, &plane);
}

test "a 5-3 level of coefficients near 31 bits, as a damaged file has, wraps" {
    const plane_29_and_half_a_step: i32 = (1 << 29) + (1 << 28);
    const one_pass = plane_29_and_half_a_step;
    var plane: [8]i32 = .{ -one_pass, -one_pass, -one_pass, -one_pass } ++
        .{ one_pass, one_pass, one_pass, one_pass };
    var line: [line_length(8)]Lanes(i32) = undefined;
    inverse(i32, &plane, 8, &.{.{ .x0 = 0, .x1 = 8, .y0 = 0, .y1 = 1 }}, &line);
    const most: i32 = std.math.maxInt(i32) >> 1;
    var highs_around_a_low: [4]i32 = .{ 0, 0, most, most };
    const four: Level = .{ .x0 = 0, .x1 = 4, .y0 = 0, .y1 = 1 };
    inverse(i32, &highs_around_a_low, 4, &.{four}, &line);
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
    const odd = 1;
    const even = 0;
    var k: u32 = 1;
    while (k < extended.len - 1) : (k += 1) {
        if ((x0 + k) % 2 == odd) extended[k] -= (extended[k - 1] + extended[k + 1]) >> 1;
    }
    k = 1;
    while (k < extended.len - 1) : (k += 1) {
        if ((x0 + k) % 2 == even) extended[k] += (extended[k - 1] + extended[k + 1] + 2) >> 2;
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
