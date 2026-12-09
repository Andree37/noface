//! JBIG2's generic region decoding procedure (ITU-T T.88 | ISO/IEC 14492, 6.2) and its
//! generic refinement region decoding procedure (6.3): a bitmap a pixel at a time, each
//! decoded through the MQ decoder (gfx/mq.zig) in the context its template's pixels make
//! (6.2.5.3, 6.3.5.3), the adaptive ones where they're placed (6.2.5.4, 6.3.5.4), a
//! typical row copied or predicted (6.2.5.5, 6.3.5.5); or, MMR coded, as T.6 codes it
//! (6.2.6), through noface's CCITT decoder (ccitt.zig).
//!
//! The order a template's pixels are gathered into a context in is noface's (6.2.5.7
//! leaves it free): reading order, the first pixel the highest bit, the adaptive pixels
//! where their nominal places fall, and for refinement the region's pixels before the
//! reference's (as 6.3.5.6's example does). So the contexts typical prediction reuses
//! (figures 8 to 11, 14 and 15) are the numbers their pictures read as.
const std = @import("std");
const assert = std.debug.assert;
const mq = @import("../gfx/mq.zig");
const ccitt = @import("ccitt.zig");
const bitmap = @import("jbig2_bitmap.zig");
const Bitmap = bitmap.Bitmap;
const Memory = bitmap.Memory;
const Work = bitmap.Work;
const Error = bitmap.Error;

/// An adaptive template pixel's place, from the pixel decoded (6.2.5.4, 6.3.5.4).
pub const At = struct { x: i32, y: i32 };

/// No adaptive pixel: the places a template of one leaves unused.
const no_at: At = .{ .x = 0, .y = 0 };

/// The adaptive pixels' nominal places (table 5): template 0's four, the others' one.
pub const nominal_at = [4][4]At{
    .{ .{ .x = 3, .y = -1 }, .{ .x = -3, .y = -1 }, .{ .x = 2, .y = -2 }, .{ .x = -2, .y = -2 } },
    .{ .{ .x = 3, .y = -1 }, no_at, no_at, no_at },
    .{ .{ .x = 2, .y = -1 }, no_at, no_at, no_at },
    .{ .{ .x = 2, .y = -1 }, no_at, no_at, no_at },
};

/// The adaptive pixels a generic template has (6.2.5.3): template 0's four, one else.
pub fn at_count(template: u2) u32 {
    return if (template == 0) 4 else 1;
}

/// The arithmetic generic region decoding's parameters (table 2, MMR 0).
pub const Generic = struct {
    template: u2,
    typical: bool,
    at: [4]At,
    /// A bitmap of the pixels not decoded, 0 each (USESKIP and SKIP, 6.2.5.6).
    skip: ?*const Bitmap = null,
};

/// The contexts a generic template's pixels make: 16, 13, 10 and 10 pixels (6.2.5.3).
pub fn generic_contexts(template: u2) u32 {
    return switch (template) {
        0 => 1 << 16,
        1 => 1 << 13,
        2, 3 => 1 << 10,
    };
}

/// The contexts typical prediction's bit is decoded in (6.2.5.7 3b): figures 8 to 11's
/// pictures, read in the template's order.
const typical_contexts = [4]u32{ 0x9b25, 0x0795, 0x00e5, 0x0195 };

/// `region` decoded by arithmetic coding (6.2.5.7) in `contexts`, which hold
/// `generic_contexts(params.template)` at least, as other decodings left them or reset;
/// its work paid a row at a time.
pub fn decode_generic(
    decoder: *mq.Decoder,
    contexts: []mq.Context,
    region: *Bitmap,
    params: *const Generic,
    work: *Work,
) error{Spent}!void {
    assert(contexts.len >= generic_contexts(params.template));
    if (params.skip) |skip| assert(skip.width == region.width);
    decoder.contexts = contexts;
    switch (params.template) {
        inline else => |template| try decode_rows(template, decoder, region, params, work),
    }
}

/// A template's rows of fixed pixels: the row two above's, the row above's and the
/// row's own, each a window of `bits` pixels whose rightmost is `right` from the pixel
/// decoded (none for a row the template leaves out).
const Window = struct { bits: u5, right: i32 };
const Shape = struct { two_above: Window, above: Window, own: Window };

fn shape_of(comptime template: u2) Shape {
    const shape: Shape = switch (template) {
        0 => .{
            .two_above = .{ .bits = 3, .right = 1 },
            .above = .{ .bits = 5, .right = 2 },
            .own = .{ .bits = 4, .right = -1 },
        },
        1 => .{
            .two_above = .{ .bits = 4, .right = 2 },
            .above = .{ .bits = 5, .right = 2 },
            .own = .{ .bits = 3, .right = -1 },
        },
        2 => .{
            .two_above = .{ .bits = 3, .right = 1 },
            .above = .{ .bits = 4, .right = 1 },
            .own = .{ .bits = 2, .right = -1 },
        },
        3 => .{
            .two_above = .{ .bits = 0, .right = 0 },
            .above = .{ .bits = 5, .right = 1 },
            .own = .{ .bits = 4, .right = -1 },
        },
    };
    // Each template's pixels and its adaptive ones, its contexts' bits
    const fixed = shape.two_above.bits + shape.above.bits + shape.own.bits;
    comptime assert(@as(u32, 1) << (fixed + at_count(template)) == generic_contexts(template));
    comptime assert(shape.own.right == -1);
    return shape;
}

/// The context of the pixel whose fixed pixels are `two_above`, `above` and `own` and
/// whose adaptive pixels are `at`, gathered in reading order (figures 3 to 6).
// Assertions: every window's bits and adaptive pixels make a context of its template's.
inline fn context_of(
    comptime template: u2,
    two_above: u32,
    above: u32,
    own: u32,
    at: [4]u32,
) u32 {
    return switch (template) {
        0 => at[3] << 15 | two_above << 12 | at[2] << 11 | at[1] << 10 | above << 5 |
            at[0] << 4 | own,
        1 => two_above << 9 | above << 4 | at[0] << 3 | own,
        2 => two_above << 7 | above << 3 | at[0] << 2 | own,
        3 => above << 5 | at[0] << 4 | own,
    };
}

fn decode_rows(
    comptime template: u2,
    decoder: *mq.Decoder,
    region: *Bitmap,
    params: *const Generic,
    work: *Work,
) error{Spent}!void {
    assert(decoder.contexts.len >= generic_contexts(template));
    var typical: u1 = 0;
    for (0..region.height) |row_index| {
        const y: i64 = @intCast(row_index);
        try work.arithmetic(decoder); // The row before
        try work.spend(1); // The row begun
        if (params.typical) typical ^= decoder.decode(typical_contexts[template]);
        if (typical == 1) {
            try work.made(region.width, 1);
            region.copy_row_above(@intCast(y));
            continue;
        }
        var at: Adaptive = .{ .rows = undefined, .x = undefined };
        for (0..comptime at_count(template)) |index| {
            at.rows[index] = row_at(region, y + params.at[index].y);
            at.x[index] = params.at[index].x;
        }
        const rows: Rows = .{
            .own = region.row(@intCast(y)),
            .above = row_at(region, y - 1),
            .two_above = row_at(region, y - 2),
            .skip = if (params.skip) |skip| row_at(skip, y) else &.{},
        };
        decode_row(template, decoder, &rows, &at, region.width);
    }
    try work.arithmetic(decoder); // The last row
    assert(decoder.decisions == 0);
}

/// The rows a pixel's template reads, and its own, written as it's decoded; each
/// empty above the region's first, every pixel 0 there.
const Rows = struct { own: []u8, above: []const u8, two_above: []const u8, skip: []const u8 };
/// The adaptive pixels' rows, and their offsets across.
const Adaptive = struct { rows: [4][]const u8, x: [4]i64 };

/// Row `y` of `map`: empty outside it, as every pixel there is 0 (6.2.5.2).
fn row_at(map: *const Bitmap, y: i64) []const u8 {
    if (y < 0 or y >= map.height) return &.{};
    return map.row(@intCast(y));
}

/// One row decoded (6.2.5.7 3d), pixel by pixel, each in the context its template's
/// windows and adaptive pixels make, the decoder's registers kept here for the row,
/// where nothing else reaches them.
fn decode_row(
    comptime template: u2,
    decoder: *mq.Decoder,
    rows: *const Rows,
    at: *const Adaptive,
    width: u32,
) void {
    const shape = comptime shape_of(template);
    assert(rows.own.len * 8 >= width);
    var two_above = window_at(rows.two_above, shape.two_above);
    var above = window_at(rows.above, shape.above);
    var own: u32 = 0;
    var coder = decoder.*;
    defer decoder.* = coder;
    assert(coder.contexts.len >= generic_contexts(template));
    const two_above_next = shape.two_above.right + 1;
    const above_next = shape.above.right + 1;
    for (0..width) |column| {
        const x: i64 = @intCast(column);
        var pixels: [4]u32 = @splat(0);
        inline for (0..comptime at_count(template)) |index| {
            pixels[index] = bit_at(at.rows[index], x + at.x[index]);
        }
        const context = context_of(template, two_above, above, own, pixels);
        const pixel: u1 = if (bit_at(rows.skip, x) == 1) 0 else coder.decode(context);
        rows.own[column / 8] |= @as(u8, pixel) << @intCast(7 - column % 8);
        two_above = slide(two_above, shape.two_above, bit_at(rows.two_above, x + two_above_next));
        above = slide(above, shape.above, bit_at(rows.above, x + above_next));
        own = slide(own, shape.own, pixel);
    }
}

/// The pixel of `row` at `x`: 0 outside it. A row's bits past its width are 0, so its
/// bytes bound it.
inline fn bit_at(row: []const u8, x: i64) u32 {
    if (x < 0) return 0;
    const index: u64 = @intCast(x >> 3);
    if (index >= row.len) return 0;
    return row[@intCast(index)] >> @intCast(7 - (x & 7)) & 1;
}

/// A window's pixels for a row's first pixel, column 0: those up to its right.
fn window_at(row: []const u8, window: Window) u32 {
    var bits: u32 = 0;
    var column: i64 = window.right - window.bits + 1;
    for (0..window.bits) |_| {
        bits = bits << 1 | bit_at(row, column);
        column += 1;
    }
    assert(bits < @as(u32, 1) << window.bits);
    assert(column == window.right + 1);
    return bits;
}

/// A window moved a pixel right, `entering` its new rightmost.
inline fn slide(bits: u32, comptime window: Window, entering: u32) u32 {
    if (window.bits == 0) return 0;
    const mask = (@as(u32, 1) << window.bits) - 1;
    return (bits << 1 | entering) & mask;
}

/// `region` decoded by MMR coding (6.2.6, T.6) from `data`, black 1: rows past those
/// the data gives left 0; its codes paid for a row at a time. The bytes read, through
/// its end of block when it has one: so a gray-scale image's next bitplane begins after
/// them (C.5).
pub fn decode_mmr(memory: *Memory, data: []const u8, region: *Bitmap, work: *Work) Error!u64 {
    if (region.width == 0 or region.height == 0) return 0;
    if (region.width > ccitt.columns_max) return error.Damaged;
    const params: ccitt.Params = .{
        .coding = .group_4,
        .columns = region.width,
        .end_of_block = true,
    };
    const rows_bytes = 2 * (@as(u64, region.width) + ccitt.sentinels) * @sizeOf(u32);
    const alloc = try memory.lend(rows_bytes);
    var decoder: ccitt.Decoder = try .init(alloc, data, params);
    assert(decoder.codes == 0);
    for (0..region.height) |y| {
        const codes_before = decoder.codes;
        const changes = decoder.next();
        try work.spend((decoder.codes - codes_before) * bitmap.mmr_code_pieces);
        try work.made(region.width, 1);
        set_runs(region.row(@intCast(y)), changes orelse break, region.width);
    } else {
        _ = decoder.next(); // Its end of block, when it has one (6.2.6)
    }
    const read = decoder.bytes_read();
    assert(read <= data.len);
    return read;
}

/// A row's black runs, from each change at an even place to the next or its end, set:
/// whole bytes at once.
fn set_runs(row: []u8, changes: []const u32, width: u32) void {
    assert(@as(u64, row.len) * 8 >= width);
    var index: u32 = 0;
    // A run a turn, two changes each
    for (0..changes.len / 2 + 1) |_| {
        if (index >= changes.len) break;
        const end = if (index + 1 < changes.len) changes[index + 1] else width;
        set_run(row, changes[index], end);
        index += 2;
    }
    assert(index >= changes.len);
}

/// The pixels `first` to before `end` of `row` set.
fn set_run(row: []u8, first: u32, end: u32) void {
    assert(first < end);
    assert(end <= @as(u64, row.len) * 8);
    const first_byte = first / 8;
    const last_byte = (end - 1) / 8;
    const head = @as(u8, 0xff) >> @intCast(first % 8);
    const tail: u8 = @truncate(@as(u16, 0xff00) >> @intCast((end - 1) % 8 + 1));
    if (first_byte == last_byte) {
        row[first_byte] |= head & tail;
        return;
    }
    row[first_byte] |= head;
    @memset(row[first_byte + 1 .. last_byte], 0xff);
    row[last_byte] |= tail;
}

/// The generic refinement region decoding's parameters (table 6).
pub const Refinement = struct {
    template: u1,
    reference: *const Bitmap,
    /// GRREFERENCEDX and GRREFERENCEDY: where the reference lies from the region.
    dx: i64,
    dy: i64,
    typical: bool,
    at: [2]At,
};

/// The refinement adaptive pixels' nominal places (6.3.5.3, figure 12).
pub const nominal_refinement_at = [2]At{ .{ .x = -1, .y = -1 }, .{ .x = -1, .y = -1 } };

/// The contexts a refinement template's pixels make: 13 and 10 pixels (6.3.5.3).
pub fn refinement_contexts(template: u1) u32 {
    return if (template == 0) 1 << 13 else 1 << 10;
}

/// The contexts typical prediction's bit is decoded in (6.3.5.6 3b): figures 14 and
/// 15's pictures, the reference's centre pixel alone 1.
const typical_refinement_contexts = [2]u32{ 0x0010, 0x0008 };

/// `region` decoded by refinement of `params.reference` (6.3.5.6) in `contexts`, which
/// hold `refinement_contexts(params.template)` at least; its work paid a row at a time.
pub fn decode_refinement(
    decoder: *mq.Decoder,
    contexts: []mq.Context,
    region: *Bitmap,
    params: *const Refinement,
    work: *Work,
) error{Spent}!void {
    assert(contexts.len >= refinement_contexts(params.template));
    const reference = params.reference;
    assert(reference.bytes.len == @as(u64, reference.stride) * reference.height);
    decoder.contexts = contexts;
    switch (params.template) {
        inline else => |template| try refine_rows(template, decoder, region, params, work),
    }
}

fn refine_rows(
    comptime template: u1,
    decoder: *mq.Decoder,
    region: *Bitmap,
    params: *const Refinement,
    work: *Work,
) error{Spent}!void {
    const reference = params.reference;
    assert(decoder.contexts.len >= refinement_contexts(template));
    var typical: u1 = 0;
    for (0..region.height) |row_index| {
        const y: i64 = @intCast(row_index);
        try work.arithmetic(decoder); // The row before
        try work.spend(@as(u64, region.width) * bitmap.refined_pixel_pieces + 1);
        if (params.typical) typical ^= decoder.decode(typical_refinement_contexts[template]);
        const reference_y = y - params.dy;
        const rows: RefinementRows = .{
            .own = region.row(@intCast(y)),
            .above = row_at(region, y - 1),
            .at_own = row_at(region, y + params.at[0].y),
            .reference = .{
                row_at(reference, reference_y - 1),
                row_at(reference, reference_y),
                row_at(reference, reference_y + 1),
            },
            .at_reference = row_at(reference, reference_y + params.at[1].y),
        };
        refine_row(template, decoder, &rows, params, typical == 1, region.width);
    }
    try work.arithmetic(decoder); // The last row
    assert(decoder.decisions == 0);
}

/// The rows a refinement pixel's template reads: the region's, its own written as it's
/// decoded, and the reference's above, at and below where the pixel lies there; each
/// empty outside its bitmap, every pixel 0 there.
const RefinementRows = struct {
    own: []u8,
    above: []const u8,
    at_own: []const u8,
    reference: [3][]const u8,
    at_reference: []const u8,
};

/// One row of a refinement (6.3.5.6 3c and 3d): each pixel predicted, on a typical row,
/// where the reference is all one value around it, else decoded in its context.
fn refine_row(
    comptime template: u1,
    decoder: *mq.Decoder,
    rows: *const RefinementRows,
    params: *const Refinement,
    typical: bool,
    width: u32,
) void {
    assert(@as(u64, rows.own.len) * 8 >= width);
    // The decoder's registers kept here for the row, where nothing else reaches them
    var coder = decoder.*;
    defer decoder.* = coder;
    for (0..width) |column| {
        const x: i64 = @intCast(column);
        const reference_x = x - params.dx;
        // Each reference row's three pixels around where the pixel lies there
        var threes: [3]u32 = undefined;
        for (&threes, rows.reference) |*three, row| {
            three.* = bitmap.bits_at(row, reference_x - 1) >> 5;
        }
        const uniform = threes[0] == threes[1] and threes[1] == threes[2];
        const predicted = typical and uniform and (threes[0] == 0 or threes[0] == 7);
        const pixel: u1 = if (predicted)
            @intCast(threes[0] & 1)
        else
            coder.decode(refinement_context(template, rows, params, x, threes));
        rows.own[column / 8] |= @as(u8, pixel) << @intCast(7 - column % 8);
    }
    assert(coder.a >= 0x8000); // Renormalised after each decision (E.3.3)
}

/// The context of the pixel at `x` (figures 12 and 13): the region's pixels decoded
/// around it, then the reference's around where it lies there, `threes` its rows'.
// Assertions: one, of the context made; its pixels are any a bitmap holds.
inline fn refinement_context(
    comptime template: u1,
    rows: *const RefinementRows,
    params: *const Refinement,
    x: i64,
    threes: [3]u32,
) u32 {
    const above: u32 = bitmap.bits_at(rows.above, x - 1) >> 5;
    const left = bit_at(rows.own, x - 1);
    const context: u32 = switch (template) {
        0 => bit_at(rows.at_own, x + params.at[0].x) << 12 | (above & 3) << 10 | left << 9 |
            bit_at(rows.at_reference, x - params.dx + params.at[1].x) << 8 |
            (threes[0] & 3) << 6 | threes[1] << 3 | threes[2],
        1 => above << 7 | left << 6 | (threes[0] >> 1 & 1) << 5 | threes[1] << 2 |
            (threes[2] & 3),
    };
    assert(context < refinement_contexts(template));
    return context;
}
