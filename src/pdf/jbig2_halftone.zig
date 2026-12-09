//! JBIG2's pattern dictionary decoding procedure (ITU-T T.88 | ISO/IEC 14492, 6.7):
//! patterns of one size, cut from one collective bitmap; its halftone region decoding
//! procedure (6.6): a grid of gray-scale values, each a pattern drawn where the grid
//! places it; and the gray-scale image decoding procedure the values come from
//! (Annex C): Gray-coded bitplanes, each a generic region (jbig2_generic.zig).
const std = @import("std");
const assert = std.debug.assert;
const mq = @import("../gfx/mq.zig");
const bitmap = @import("jbig2_bitmap.zig");
const generic = @import("jbig2_generic.zig");
const integer = @import("jbig2_integer.zig");
const Bitmap = bitmap.Bitmap;
const Memory = bitmap.Memory;
const Work = bitmap.Work;
const Error = bitmap.Error;
const Operator = bitmap.Operator;

/// A pattern dictionary's patterns (HDPATS), each `width` by `height`.
pub const Patterns = struct { patterns: []const Bitmap, width: u32, height: u32 };

/// A pattern dictionary's parameters (table 24).
pub const PatternDictionary = struct {
    mmr: bool,
    template: u2,
    width: u8,
    height: u8,
    gray_max: u32,
};

/// What a procedure decodes with: the generic contexts lent for arithmetic coding,
/// reset for its segment (7.4.4.2 step 2, 7.4.5.2 step 3), and the work it pays.
pub const Lent = struct { contexts: []mq.Context, work: *Work };

/// The patterns `params` gives (6.7.5), decoded from `data` into `memory`.
pub fn decode_patterns(
    memory: *Memory,
    data: []const u8,
    params: *const PatternDictionary,
    lent: Lent,
) Error!Patterns {
    if (params.width == 0 or params.height == 0) return error.Damaged; // 7.4.4.1.2, .3
    assert(lent.contexts.len >= generic.generic_contexts(params.template));
    const count = @as(u64, params.gray_max) + 1;
    const total_width = count * params.width;
    if (total_width > std.math.maxInt(u32)) return error.Damaged;
    try lent.work.drawn(total_width, params.height); // Made, then cut into its patterns
    var whole: Bitmap = try .init(memory, @intCast(total_width), params.height, 0);
    if (params.mmr) {
        _ = try generic.decode_mmr(memory, data, &whole, lent.work);
    } else {
        // Table 27: the first adaptive pixel a pattern's width to the left
        var at = generic.nominal_at[params.template];
        at[0] = .{ .x = -@as(i32, params.width), .y = 0 };
        const coded: generic.Generic = .{ .template = params.template, .typical = false, .at = at };
        var decoder: mq.Decoder = .init(data, lent.contexts);
        try generic.decode_generic(&decoder, lent.contexts, &whole, &coded, lent.work);
    }
    const patterns = try memory.alloc(Bitmap, count);
    for (patterns, 0..) |*pattern, gray| {
        pattern.* = try whole.columns(memory, @intCast(gray * params.width), params.width);
    }
    assert(patterns.len == count);
    return .{ .patterns = patterns, .width = params.width, .height = params.height };
}

/// A halftone region's parameters (table 20), but its patterns.
pub const Halftone = struct {
    width: u32,
    height: u32,
    mmr: bool,
    template: u2,
    skip_enabled: bool,
    operator: Operator,
    default_pixel: u1,
    grid_width: u32,
    grid_height: u32,
    /// HGX and HGY: 256 times the grid's origin.
    grid_x: i32,
    grid_y: i32,
    /// HRX and HRY: 256 times the grid's vector.
    step_x: u16,
    step_y: u16,
};

/// The bits of a grid's fixed-point coordinates below the point (6.6.5).
const grid_fraction_bits = 8;

/// What a halftone region is decoded with: its dictionary's patterns, and what a
/// procedure is lent.
pub const Drawing = struct { patterns: *const Patterns, contexts: []mq.Context, work: *Work };

/// The halftone region `params` gives (6.6.5), its gray-scale values decoded from
/// `data`, each drawn as its pattern.
pub fn decode_halftone(
    memory: *Memory,
    data: []const u8,
    params: *const Halftone,
    drawing: Drawing,
) Error!Bitmap {
    const patterns = drawing.patterns;
    if (patterns.patterns.len == 0) return error.Damaged;
    assert(drawing.contexts.len >= generic.generic_contexts(params.template));
    const work = drawing.work;
    try work.made(params.width, params.height);
    var region: Bitmap = try .init(memory, params.width, params.height, params.default_pixel);
    const planes = integer.code_length_of(patterns.patterns.len) orelse return error.Damaged;
    var skip: ?Bitmap = null;
    if (params.skip_enabled) skip = try skipped(memory, params, patterns, work);
    const gray: Gray = .{
        .mmr = params.mmr,
        .template = params.template,
        .planes = planes,
        .width = params.grid_width,
        .height = params.grid_height,
        .skip = if (skip) |*cells| cells else null,
    };
    const lent: Lent = .{ .contexts = drawing.contexts, .work = work };
    const values = try decode_gray(memory, data, &gray, lent);
    for (0..params.grid_height) |m| {
        for (0..params.grid_width) |n| {
            const value = values[m * params.grid_width + n];
            if (value >= patterns.patterns.len) return error.Damaged;
            const pattern = &patterns.patterns[value];
            try work.drawn(pattern.width, pattern.height);
            const place = grid_place(params, @intCast(m), @intCast(n));
            region.draw(pattern, place[0], place[1], params.operator);
        }
    }
    assert(region.width == params.width);
    return region;
}

/// Where the pattern of grid cell `m`, `n` is drawn (6.6.5.1 and 6.6.5.2 step 1a i).
fn grid_place(params: *const Halftone, m: u32, n: u32) [2]i64 {
    assert(m < params.grid_height);
    assert(n < params.grid_width);
    const across = @as(i64, m) * params.step_y + @as(i64, n) * params.step_x;
    const down = @as(i64, m) * params.step_x - @as(i64, n) * params.step_y;
    const x = @as(i64, params.grid_x) + across;
    const y = @as(i64, params.grid_y) + down;
    return .{ x >> grid_fraction_bits, y >> grid_fraction_bits };
}

/// HSKIP (6.6.5.1): 1 for each grid cell whose pattern falls wholly outside the region.
fn skipped(
    memory: *Memory,
    params: *const Halftone,
    patterns: *const Patterns,
    work: *Work,
) Error!Bitmap {
    assert(patterns.width > 0);
    try work.pixels(params.grid_width, params.grid_height); // A place worked out a cell
    var skip: Bitmap = try .init(memory, params.grid_width, params.grid_height, 0);
    for (0..params.grid_height) |m| {
        for (0..params.grid_width) |n| {
            const place = grid_place(params, @intCast(m), @intCast(n));
            const left_of = place[0] + patterns.width <= 0;
            const above = place[1] + patterns.height <= 0;
            const outside = left_of or place[0] >= params.width or
                above or place[1] >= params.height;
            if (outside) skip.set(@intCast(n), @intCast(m), 1);
        }
    }
    assert(skip.width == params.grid_width);
    return skip;
}

/// A gray-scale image's parameters (table C.1).
const Gray = struct {
    mmr: bool,
    template: u2,
    planes: u5,
    width: u32,
    height: u32,
    skip: ?*const Bitmap,
};

/// The gray-scale values (C.5): each bitplane decoded, most significant first, Gray-coded
/// against the one above it, its bits added in at its place. MMR coded, each bitplane's
/// data follows the last's end of block (6.2.6); arithmetically coded, they're one
/// decoding in one set of contexts.
fn decode_gray(memory: *Memory, data: []const u8, gray: *const Gray, lent: Lent) Error![]u32 {
    if (gray.skip) |skip| assert(skip.width == gray.width);
    const values = try memory.alloc(u32, @as(u64, gray.width) * gray.height);
    @memset(values, 0);
    if (gray.planes == 0) return values;
    var plane: Bitmap = try .init(memory, gray.width, gray.height, 0);
    var above: Bitmap = try .init(memory, gray.width, gray.height, 0);
    // Table C.4: the first adaptive pixel 3 or 2 to the right, the rest nominal
    var at = generic.nominal_at[0];
    at[0].x = if (gray.template <= 1) 3 else 2;
    const coded: generic.Generic = .{
        .template = gray.template,
        .typical = false,
        .at = at,
        .skip = gray.skip,
    };
    var decoder: mq.Decoder = .init(data, lent.contexts);
    var offset: u64 = 0;
    var index: u5 = gray.planes;
    for (0..gray.planes) |_| {
        index -= 1;
        try lent.work.pixels(gray.width, gray.height); // Its values added in after
        plane.fill(0);
        if (gray.mmr) {
            const rest = data[@intCast(@min(offset, data.len))..];
            offset += try generic.decode_mmr(memory, rest, &plane, lent.work);
        } else {
            try generic.decode_generic(&decoder, lent.contexts, &plane, &coded, lent.work);
        }
        // Its true value: its coded one XORed with the plane above's (C.5 step 3b)
        for (plane.bytes, above.bytes) |*byte, byte_above| byte.* ^= byte_above;
        add_plane(values, &plane, index);
        std.mem.swap(Bitmap, &plane, &above);
    }
    assert(index == 0);
    return values;
}

/// Bitplane `index`'s bits added into the values, each at its place.
fn add_plane(values: []u32, plane: *const Bitmap, index: u5) void {
    assert(values.len == @as(u64, plane.width) * plane.height);
    for (0..plane.height) |y| {
        const row = plane.row(@intCast(y));
        const line = values[y * plane.width ..][0..plane.width];
        for (line, 0..) |*value, x| {
            const bit: u32 = row[x / 8] >> @intCast(7 - x % 8) & 1;
            value.* |= bit << index;
        }
    }
    assert(plane.height == 0 or values.len >= plane.width);
}
