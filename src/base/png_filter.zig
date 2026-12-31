//! A PNG row's filter undone (PNG specification, 9): for a PNG picture's rows, and for
//! a PDF stream's PNG predictors (ISO 32000-1, 7.4.4.4), which are the same five.
const std = @import("std");
const assert = std.debug.assert;

/// A row's filter, the format's five by their numbers.
pub const Filter = enum(u8) {
    none,
    sub,
    up,
    average,
    paeth,

    /// The filter a row's first byte names, null past the five.
    pub fn of(byte: u8) ?Filter {
        if (byte > @backingInt(Filter.paeth)) return null;
        return @fromBackingInt(byte);
    }
};

/// Undoes the filter of a row with `prior` above it: `raw`'s bytes, filtered, into
/// `current`, which may lie over `raw` starting no later, `step` bytes a pixel.
pub fn unfilter_row(
    filter: Filter,
    raw: []const u8,
    current: []u8,
    prior: []const u8,
    step: u32,
) void {
    assert(raw.len == current.len);
    assert(prior.len == current.len);
    assert(step >= 1);
    assert(@intFromPtr(current.ptr) <= @intFromPtr(raw.ptr) or apart(current, raw));
    assert(apart(current, prior));
    const length = current.len;
    const first = @min(step, length);
    switch (filter) {
        .none => std.mem.copyForwards(u8, current, raw),
        .sub => sub(raw, current, step),
        .up => for (0..length) |index| {
            current[index] = raw[index] +% prior[index];
        },
        .average => {
            for (0..first) |index| current[index] = raw[index] +% (prior[index] >> 1);
            for (first..length) |index| {
                const sum = @as(u32, prior[index]) + current[index - step];
                current[index] = raw[index] +% @as(u8, @intCast(sum >> 1));
            }
        },
        .paeth => {
            for (0..first) |index| current[index] = raw[index] +% prior[index];
            for (first..length) |index| {
                const predicted = paeth(current[index - step], prior[index], prior[index - step]);
                current[index] = raw[index] +% predicted;
            }
        },
    }
}

/// Undoes the filter of a picture's first row, the row above it counting as zeros;
/// `current` may lie over `raw` as for `unfilter_row`.
pub fn unfilter_first_row(filter: Filter, raw: []const u8, current: []u8, step: u32) void {
    assert(raw.len == current.len);
    assert(step >= 1);
    assert(@intFromPtr(current.ptr) <= @intFromPtr(raw.ptr) or apart(current, raw));
    switch (filter) {
        .none, .up => std.mem.copyForwards(u8, current, raw),
        .sub, .paeth => sub(raw, current, step),
        .average => {
            const first = @min(step, current.len);
            std.mem.copyForwards(u8, current[0..first], raw[0..first]);
            for (first..current.len) |index| {
                current[index] = raw[index] +% (current[index - step] >> 1);
            }
        },
    }
}

/// The sub filter undone: each byte added to the one a pixel to its left.
fn sub(raw: []const u8, current: []u8, step: u32) void {
    assert(raw.len == current.len);
    assert(step >= 1);
    const first = @min(step, current.len);
    std.mem.copyForwards(u8, current[0..first], raw[0..first]);
    for (first..current.len) |index| current[index] = raw[index] +% current[index - step];
}

/// The Paeth predictor (PNG specification, 9.4).
fn paeth(left: u8, above: u8, above_left: u8) u8 {
    const left_signed: i32 = left;
    const above_signed: i32 = above;
    const corner_signed: i32 = above_left;
    const threshold = corner_signed * 3 - (left_signed + above_signed);
    const low = @min(left_signed, above_signed);
    const high = @max(left_signed, above_signed);
    const unless_low = if (high <= threshold) low else corner_signed;
    const predicted = if (threshold <= low) high else unless_low;
    assert(predicted >= 0);
    assert(predicted <= std.math.maxInt(u8));
    return @intCast(predicted);
}

/// Whether `a` and `b` share no byte.
fn apart(a: []const u8, b: []const u8) bool {
    const a_start = @intFromPtr(a.ptr);
    const b_start = @intFromPtr(b.ptr);
    return a_start + a.len <= b_start or b_start + b.len <= a_start;
}

test "the Paeth predictor is the nearest to the estimate, ties to the left, then above" {
    for (0..256) |left| for (0..256) |above| for (0..256) |corner| {
        const estimate: i32 = @as(i32, @intCast(left)) + @as(i32, @intCast(above)) -
            @as(i32, @intCast(corner));
        const to_left = @abs(estimate - @as(i32, @intCast(left)));
        const to_above = @abs(estimate - @as(i32, @intCast(above)));
        const to_corner = @abs(estimate - @as(i32, @intCast(corner)));
        const nearest: u64 = if (to_left <= to_above and to_left <= to_corner)
            left
        else if (to_above <= to_corner) above else corner;
        const got = paeth(@intCast(left), @intCast(above), @intCast(corner));
        try std.testing.expectEqual(nearest, got);
    };
}

test "a first row is undone as a row of zeros above it would be" {
    const raw = [_]u8{ 9, 200, 3, 250, 17, 4, 99 };
    const zeros: [raw.len]u8 = @splat(0);
    for (0..5) |byte| for (1..4) |step| {
        const filter = Filter.of(@intCast(byte)).?;
        var first: [raw.len]u8 = undefined;
        var above: [raw.len]u8 = undefined;
        unfilter_first_row(filter, &raw, &first, @intCast(step));
        unfilter_row(filter, &raw, &above, &zeros, @intCast(step));
        try std.testing.expectEqualSlices(u8, &above, &first);
    };
    try std.testing.expect(Filter.of(5) == null);
}

test "a row is undone over its own filtered bytes, written a byte before them, as a PDF's are" {
    const prior = [_]u8{ 1, 2, 3, 4, 5, 6 };
    const filtered = [_]u8{ 7, 9, 11, 13, 15, 17 };
    for (0..5) |byte| {
        const filter = Filter.of(@intCast(byte)).?;
        var apart_row: [filtered.len]u8 = undefined;
        unfilter_row(filter, &filtered, &apart_row, &prior, 2);
        var overlapping: [filtered.len + 1]u8 = undefined;
        @memcpy(overlapping[1..], &filtered);
        unfilter_row(filter, overlapping[1..], overlapping[0..filtered.len], &prior, 2);
        try std.testing.expectEqualSlices(u8, &apart_row, overlapping[0..filtered.len]);
    }
}
