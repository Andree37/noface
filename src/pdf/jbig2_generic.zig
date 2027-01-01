//! JBIG2's generic region decoding procedure (ITU-T T.88 | ISO/IEC 14492, 6.2) and its
//! generic refinement region decoding procedure (6.3). A context's bits, in an order
//! 6.2.5.7 leaves free, are its template's pixels in reading order, the first the highest,
//! adaptive ones where their nominal places fall, a region's before its reference's.
const std = @import("std");
const assert = std.debug.assert;
const mq = @import("../gfx/mq.zig");
const ccitt = @import("ccitt.zig");
const bitmap = @import("jbig2_bitmap.zig");
const Bitmap = bitmap.Bitmap;
const Memory = bitmap.Memory;
const Work = bitmap.Work;
const Error = bitmap.Error;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;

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

/// The contexts typical prediction's bit is decoded in (6.2.5.7 3b), as figures 8 to 11's
/// pictures read.
const typical_contexts = [4]u32{ 0x9b25, 0x0795, 0x00e5, 0x0195 };

/// `region` decoded by arithmetic coding (6.2.5.7) in `contexts`, as other decodings left
/// them or reset; its work paid a row at a time.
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
    const slide: Slide = .of(params.template, &params.at);
    var typical: u1 = 0;
    for (0..region.height) |row_index| {
        const y: u32 = @intCast(row_index);
        try work.arithmetic(decoder);
        try work.spend(bitmap.row_begun_pieces);
        if (params.typical) typical ^= decoder.decode(typical_contexts[params.template]);
        if (typical == 1) {
            try work.made(region.width, 1);
            region.copy_row_above(y);
            continue;
        }
        try work.spend(slide.row_pieces(region.width));
        var fed: [slots_max][]const u8 = undefined;
        for (slide.feeds[0..slide.feed_count], fed[0..slide.feed_count]) |feed, *row| {
            row.* = row_at(region, @as(i64, y) + feed.y);
        }
        const rows: Rows = .{
            .own = region.row(y),
            .fed = fed[0..slide.feed_count],
            .skip = if (params.skip) |skip| row_at(skip, y) else &.{},
        };
        const first = slide.context_at(region, 0, y);
        if (params.skip == null) {
            decode_row(false, &slide, decoder, &rows, first, region.width);
        } else {
            decode_row(true, &slide, decoder, &rows, first, region.width);
        }
    }
    try work.arithmetic(decoder);
    assert(decoder.decisions == 0);
}

/// The most pixels a generic template has: template 0's 16 (6.2.5.3, figure 3).
const slots_max = 16;

/// A template's pixel: a fixed one, at its place from the pixel decoded, or adaptive
/// pixel `adaptive`, at the place the region gives it (6.2.5.4).
const Slot = union(enum) { fixed: At, adaptive: u2 };

/// A template's pixels (figures 3 to 6), its context's bits, the first the highest:
/// in reading order, its adaptive pixels where their nominal places fall.
fn slots_of(comptime template: u2) [@ctz(generic_contexts(template))]Slot {
    const own_left: i32 = switch (template) {
        0, 3 => -4,
        1 => -3,
        2 => -2,
    };
    const own = row_slots(0, own_left, -1);
    const slots = switch (template) {
        0 => [_]Slot{.{ .adaptive = 3 }} ++ row_slots(-2, -1, 1) ++
            [_]Slot{ .{ .adaptive = 2 }, .{ .adaptive = 1 } } ++ row_slots(-1, -2, 2) ++
            [_]Slot{.{ .adaptive = 0 }} ++ own,
        1 => row_slots(-2, -1, 2) ++ row_slots(-1, -2, 2) ++ [_]Slot{.{ .adaptive = 0 }} ++ own,
        2 => row_slots(-2, -1, 1) ++ row_slots(-1, -2, 1) ++ [_]Slot{.{ .adaptive = 0 }} ++ own,
        3 => row_slots(-1, -3, 1) ++ [_]Slot{.{ .adaptive = 0 }} ++ own,
    };
    comptime assert(slots.len <= slots_max);
    comptime {
        var adaptive = 0;
        for (slots) |slot| adaptive += @intFromBool(slot == .adaptive);
        assert(adaptive == at_count(template));
    }
    return slots;
}

/// The fixed pixels of row `y` from `left` to `right`, from the pixel decoded.
fn row_slots(comptime y: i32, comptime left: i32, comptime right: i32) [right - left + 1]Slot {
    comptime assert(left <= right);
    comptime assert(y <= 0);
    var slots: [right - left + 1]Slot = undefined;
    var x = left;
    for (&slots) |*slot| {
        slot.* = .{ .fixed = .{ .x = x, .y = y } };
        x += 1;
    }
    return slots;
}

/// How a template's context moves a pixel right, as 6.2.5.7 leaves free to do: each bit
/// kept from the one on its right, taken from the decision just made, or fed from a row.
const Slide = struct {
    /// The template's pixels, `count` of them, each at its context bit's place.
    places: [slots_max]At,
    count: u32,
    /// The bits that take what the bit on their right held: the next pixel on one row.
    keep: u32,
    /// The bits that take the pixel just decoded.
    decided: u32,
    /// The bits fed from a row, `feed_count` of them.
    feeds: [slots_max]Feed,
    feed_count: u32,
    /// The runs a row's first context is read by, `run_count` of them.
    runs: [slots_max]Run,
    run_count: u32,
    /// How many pixels are fed at a time: any they read on their own row lie before them.
    group: u32,

    /// Template `template`'s, its adaptive pixels at `at`.
    fn of(template: u2, at: *const [4]At) Slide {
        var slide: Slide = .{
            .places = undefined,
            .count = 0,
            .keep = 0,
            .decided = 0,
            .feeds = undefined,
            .feed_count = 0,
            .runs = undefined,
            .run_count = 0,
            .group = group_max,
        };
        switch (template) {
            inline else => |comptime_template| {
                const slots = comptime slots_of(comptime_template);
                slide.count = slots.len;
                for (slots, 0..) |slot, index| {
                    slide.places[slots.len - 1 - index] = switch (slot) {
                        .fixed => |place| place,
                        .adaptive => |adaptive| at[adaptive],
                    };
                }
            },
        }
        for (slide.places[0..slide.count], 0..) |place, bit| slide.feed(place, @intCast(bit));
        assert(slide.group >= 1);
        const left_neighbour_bit = 1;
        assert(slide.decided & left_neighbour_bit != 0);
        for (slide.runs[0..slide.run_count]) |run| assert(run.count <= group_max);
        return slide;
    }

    /// How the context's `bit`, the pixel at `place`, is moved on (`keep`, `decided` or
    /// `feeds`), and the run it's read by: the one before, or its own.
    fn feed(slide: *Slide, place: At, bit: u5) void {
        assert(bit < slide.count);
        assert(slide.feed_count <= bit);
        const right: At = if (bit > 0) slide.places[bit - 1] else .{ .x = 0, .y = 0 };
        const entering: At = .{ .x = place.x + 1, .y = place.y };
        if (bit > 0 and right.x == entering.x and right.y == entering.y) {
            slide.keep |= @as(u32, 1) << bit;
            const run = &slide.runs[slide.run_count - 1];
            run.x = place.x;
            run.count += 1;
            return;
        }
        slide.runs[slide.run_count] = .{ .x = place.x, .y = place.y, .bit = bit, .count = 1 };
        slide.run_count += 1;
        const just_decoded = entering.x == 0 and entering.y == 0;
        if (just_decoded) {
            slide.decided |= @as(u32, 1) << bit;
        } else {
            const on_own_row = entering.y == 0 and entering.x < 0;
            if (on_own_row) slide.group = @min(slide.group, @as(u32, @intCast(-entering.x)));
            slide.feeds[slide.feed_count] = .{ .x = entering.x, .y = entering.y, .bit = bit };
            slide.feed_count += 1;
        }
    }

    /// The context of the pixel at `x`, `y`, each run of its pixels read where it lies.
    fn context_at(slide: *const Slide, region: *const Bitmap, x: u32, y: u32) u32 {
        assert(x <= region.width);
        assert(y < region.height);
        var context: u32 = 0;
        for (slide.runs[0..slide.run_count]) |run| {
            const row = row_at(region, @as(i64, y) + run.y);
            const bits: u32 = bitmap.bits_at(row, @as(i64, x) + run.x) >> @intCast(8 - run.count);
            context |= bits << run.bit;
        }
        assert(context < @as(u32, 1) << @intCast(slide.count));
        return context;
    }

    /// The pieces of work (`Work`) a row `width` pixels wide takes past its decisions:
    /// its first context's runs, its feeds' rows found, and each feed of each group read.
    fn row_pieces(slide: *const Slide, width: u32) u64 {
        assert(slide.run_count >= slide.feed_count);
        assert(slide.group >= 1);
        const runs_read = (slide.run_count + slide.feed_count) * bitmap.context_run_pieces;
        const feeds_read = @as(u64, div_ceil(u32, width, slide.group)) * slide.feed_count;
        return runs_read + div_ceil(u64, feeds_read, bitmap.context_feeds_per_piece);
    }

    /// The bits the contexts of the group from pixel `x` take from the rows, `fed` the
    /// feeds' rows: its first pixel's first.
    fn entering_at(slide: *const Slide, fed: []const []const u8, x: u32) [group_max]u32 {
        assert(fed.len == slide.feed_count);
        assert(slide.group <= group_max);
        var entering: [group_max]u32 = @splat(0);
        for (slide.feeds[0..slide.feed_count], fed) |feed_from, row| {
            const bits: u32 = bitmap.bits_at(row, @as(i64, x) + feed_from.x);
            for (&entering, 0..) |*bits_entering, index| {
                bits_entering.* |= (bits >> @intCast(group_max - 1 - index) & 1) << feed_from.bit;
            }
        }
        return entering;
    }

    /// Whether the rows, `fed` the feeds' rows, are 0 wherever the group from pixel `x`
    /// is fed from, were it `group_max` pixels long: then `entering_at` is all 0.
    fn nothing_entering(slide: *const Slide, fed: []const []const u8, x: u32) bool {
        assert(fed.len == slide.feed_count);
        assert(slide.group <= group_max);
        for (slide.feeds[0..slide.feed_count], fed) |feed_from, row| {
            if (bitmap.bits_at(row, @as(i64, x) + feed_from.x) != 0) return false;
        }
        return true;
    }

    /// The context of the pixel after the one whose context is `context`, decoded as
    /// `pixel`, `entering` the bits it takes from the rows.
    inline fn moved(slide: *const Slide, context: u32, entering: u32, pixel: u1) u32 {
        return (context << 1 & slide.keep) | entering | (slide.decided & -%@as(u32, pixel));
    }
};

/// A context's bit fed from a row: at the next pixel it holds the one at `x`, `y` from
/// the pixel decoded.
const Feed = struct { x: i32, y: i32, bit: u5 };

/// A context's bits from `bit` up holding `count` pixels next to each other on one row,
/// the leftmost at `x`, `y` from the pixel decoded, the highest bit's.
const Run = struct { x: i32, y: i32, bit: u5, count: u5 };

/// The most pixels in a group: the pixels a read of a row gives (`bitmap.bits_at`).
const group_max = 8;

/// The rows a row's pixels are decoded from: its own, written as it's decoded, each
/// feed's (empty above the region's first, every pixel 0 there), and the pixels skipped.
const Rows = struct { own: []u8, fed: []const []const u8, skip: []const u8 };

/// Row `y` of `map`: empty outside it, as every pixel there is 0 (6.2.5.2).
fn row_at(map: *const Bitmap, y: i64) []const u8 {
    if (y < 0 or y >= map.height) return &.{};
    return map.row(@intCast(y));
}

/// One row decoded (6.2.5.7 3d), pixel by pixel from the context `first`, moved on as
/// `slide` says; with `skipping` (USESKIP), its skipped pixels 0.
fn decode_row(
    comptime skipping: bool,
    slide: *const Slide,
    decoder: *mq.Decoder,
    rows: *const Rows,
    first: u32,
    width: u32,
) void {
    assert(@as(u64, rows.own.len) * 8 >= width);
    assert(rows.fed.len == slide.feed_count);
    if (!skipping) assert(rows.skip.len == 0);
    var coder = decoder.*;
    defer decoder.* = coder;
    var context = first;
    var x: u32 = 0;
    var skipped_count: u32 = 0;
    const groups = div_ceil(u32, width, slide.group);
    for (0..groups) |_| {
        const count = @min(slide.group, width - x);
        const skipped: u32 =
            if (skipping) bitmap.bits_at(rows.skip, x) >> @intCast(group_max - count) else 0;
        skipped_count += @popCount(skipped);
        const paper_around =
            context == 0 and skipped == 0 and slide.nothing_entering(rows.fed, x);
        if (paper_around and coder.more_probable_run(0, count, 0)) {
            x += count;
            continue;
        }
        const entering = slide.entering_at(rows.fed, x);
        var decoded: u32 = 0;
        for (entering[0..count], 0..) |bits, index| {
            const pixel: u1 = pixel: {
                if (skipping) {
                    const shift: u5 = @intCast(count - 1 - index);
                    if (skipped >> shift & 1 == 1) break :pixel 0;
                }
                break :pixel coder.decide(context);
            };
            decoded = decoded << 1 | pixel;
            context = slide.moved(context, bits, pixel);
        }
        put_bits(rows.own, x, decoded, count);
        x += count;
    }
    assert(x == width);
    assert(skipped_count <= width);
    coder.counted(width - skipped_count);
}

/// The `count` pixels of `bits`, the first the highest, set in `row` from pixel `x` on,
/// where every pixel was 0.
fn put_bits(row: []u8, x: u32, bits: u32, count: u32) void {
    assert(count <= group_max);
    assert(bits < @as(u32, 1) << @intCast(count));
    assert(@as(u64, x) + count <= @as(u64, row.len) * 8);
    const placed: u16 = @intCast(bits << @intCast(16 - count - x % 8));
    row[x / 8] |= @truncate(placed >> 8);
    if (x % 8 + count > 8) row[x / 8 + 1] |= @truncate(placed);
}

/// `region` decoded by MMR coding (6.2.6, T.6) from `data`, black 1, as many rows as it
/// has: the bytes read, an end of block's after them among them.
pub fn decode_mmr(memory: *Memory, data: []const u8, region: *Bitmap, work: *Work) Error!u64 {
    if (region.width == 0 or region.height == 0) return 0;
    if (region.width > ccitt.columns_max) return error.Damaged;
    const params: ccitt.Params = .{
        .coding = .group_4,
        .columns = region.width,
        .end_of_block = true,
    };
    const alloc = try memory.lend(ccitt.Decoder.memory_bytes(region.width));
    var decoder: ccitt.Decoder = try .init(alloc, data, params);
    assert(decoder.codes == 0);
    for (0..region.height) |y| {
        const codes_before = decoder.codes;
        const changes = decoder.next();
        try work.spend((decoder.codes - codes_before) * bitmap.mmr_code_pieces);
        try work.made(region.width, 1);
        set_runs(region.row(@intCast(y)), changes orelse break, region.width);
    }
    decoder.end_rows();
    const read = decoder.bytes_read();
    assert(read <= data.len);
    return read;
}

/// A row's black runs set: each from a change at an even place to the next, or to
/// `width`.
fn set_runs(row: []u8, changes: []const u32, width: u32) void {
    assert(@as(u64, row.len) * 8 >= width);
    if (changes.len > 0) assert(changes[changes.len - 1] < width);
    const change_count: u32 = @intCast(changes.len);
    for (0..div_ceil(u32, change_count, 2)) |run| {
        const first = changes[2 * run];
        const end = if (2 * run + 1 < change_count) changes[2 * run + 1] else width;
        set_run(row, first, end);
    }
}

/// The pixels `first` to before `end` of `row` set, whole bytes at once.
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

/// The contexts typical prediction's bit is decoded in (6.3.5.6 3b), as figures 14 and
/// 15's pictures read: the reference's centre pixel alone 1.
const typical_refinement_contexts = [2]u32{ 0x0010, 0x0008 };

/// `region` decoded by refinement of `params.reference` (6.3.5.6) in `contexts`; its
/// work paid a row at a time.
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
        try work.arithmetic(decoder);
        const pixels_pieces = @as(u64, region.width) * bitmap.refined_pixel_pieces;
        try work.spend(pixels_pieces + bitmap.row_begun_pieces);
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
    try work.arithmetic(decoder);
    assert(decoder.decisions == 0);
}

/// The rows a refinement pixel's template reads: the region's, its own as it's decoded,
/// and the reference's above, at and below where the pixel lies there (`row_at`).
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
    var coder = decoder.*;
    defer decoder.* = coder;
    for (0..width) |column| {
        const x: i64 = @intCast(column);
        const reference_x = x - params.dx;
        var threes: [3]u32 = undefined;
        for (&threes, rows.reference) |*three, row| three.* = three_around(row, reference_x);
        const uniform = threes[0] == threes[1] and threes[1] == threes[2];
        const one_value = uniform and (threes[0] == 0b000 or threes[0] == 0b111);
        const pixel: u1 = if (typical and one_value)
            @intCast(threes[0] & 1)
        else
            coder.decode(refinement_context(template, rows, params, x, threes));
        rows.own[column / 8] |= @as(u8, pixel) << @intCast(7 - column % 8);
    }
}

/// The three pixels of `row` around `x`, the leftmost the highest bit.
inline fn three_around(row: []const u8, x: i64) u32 {
    return bitmap.bits_at(row, x - 1) >> 5;
}

/// The context of the pixel at `x` (figures 12 and 13): the region's pixels decoded
/// around it, then the reference's around where it lies there, `threes` its rows'.
inline fn refinement_context(
    comptime template: u1,
    rows: *const RefinementRows,
    params: *const Refinement,
    x: i64,
    threes: [3]u32,
) u32 {
    const above = three_around(rows.above, x);
    const left = bitmap.pixel_at(rows.own, x - 1);
    const context: u32 = switch (template) {
        0 => bitmap.pixel_at(rows.at_own, x + params.at[0].x) << 12 |
            (above & 3) << 10 | left << 9 |
            bitmap.pixel_at(rows.at_reference, x - params.dx + params.at[1].x) << 8 |
            (threes[0] & 3) << 6 | threes[1] << 3 | threes[2],
        1 => above << 7 | left << 6 | (threes[0] >> 1 & 1) << 5 | threes[1] << 2 |
            (threes[2] & 3),
    };
    assert(context < refinement_contexts(template));
    return context;
}

/// The context of the pixel at `x`, `y`, each of its pixels read where 6.2.5.3 places it.
fn test_context(slide: *const Slide, region: *const Bitmap, x: u32, y: u32) u32 {
    var context: u32 = 0;
    for (slide.places[0..slide.count], 0..) |place, bit| {
        const row = row_at(region, @as(i64, y) + place.y);
        context |= bitmap.pixel_at(row, @as(i64, x) + place.x) << @intCast(bit);
    }
    return context;
}

test "a context moved on a pixel at a time is the one its pixels make, wherever they lie" {
    var memory: Memory = .init(std.testing.allocator, 1 << 20);
    defer memory.deinit();
    var prng: std.Random.DefaultPrng = .init(0x7488);
    const random = prng.random();
    const width = 45;
    const height = 7;
    var pixels: Bitmap = try .init(&memory, width, height, 0);
    for (0..height) |y| for (0..width) |x| pixels.set(@intCast(x), @intCast(y), random.int(u1));
    for (0..400) |turn| {
        const template = random.int(u2);
        const nominal = turn % 4 == 0;
        var at = nominal_at[template];
        if (!nominal) for (&at) |*place| {
            place.x = random.intRangeAtMost(i32, -12, 12);
            place.y = random.intRangeAtMost(i32, -3, 1);
        };
        const slide: Slide = .of(template, &at);
        var region: Bitmap = try .init(&memory, width, height, 0);
        for (0..height) |row_index| {
            const y: u32 = @intCast(row_index);
            var fed: [slots_max][]const u8 = undefined;
            for (slide.feeds[0..slide.feed_count], fed[0..slide.feed_count]) |feed, *row| {
                row.* = row_at(&region, @as(i64, y) + feed.y);
            }
            var context = slide.context_at(&region, 0, y);
            var x: u32 = 0;
            const groups = div_ceil(u32, width, slide.group);
            for (0..groups) |_| {
                const entering = slide.entering_at(fed[0..slide.feed_count], x);
                if (slide.nothing_entering(fed[0..slide.feed_count], x)) {
                    for (entering) |bits| try std.testing.expectEqual(0, bits);
                }
                for (entering[0..@min(slide.group, width - x)]) |bits| {
                    const expected = test_context(&slide, &region, x, y);
                    try std.testing.expectEqual(expected, context);
                    try std.testing.expectEqual(expected, slide.context_at(&region, x, y));
                    const pixel: u1 = @intCast(bitmap.pixel_at(pixels.row(y), x));
                    region.set(x, y, pixel);
                    context = slide.moved(context, bits, pixel);
                    x += 1;
                }
            }
            try std.testing.expectEqual(@as(u32, width), x);
        }
        try std.testing.expectEqualSlices(u8, pixels.bytes, region.bytes);
    }
}

// T.88, 6.2.6, C.5
test "MMR data is read through its end of block, where a next bitplane's begins" {
    var memory: Memory = .init(std.testing.allocator, 1 << 16);
    defer memory.deinit();
    var work: Work = .{ .left = 1 << 16 };
    const white_row = 0b1;
    const end_of_line = 0b0000_0000_0001;
    const coded: u25 = white_row << 24 | end_of_line << 12 | end_of_line;
    var data: [6]u8 = @splat(0xff);
    std.mem.writeInt(u32, data[0..4], @as(u32, coded) << 7, .big);
    var region: Bitmap = try .init(&memory, 16, 1, 0);
    try std.testing.expectEqual(4, try decode_mmr(&memory, &data, &region, &work));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0 }, region.bytes);
}

// T.88, 6.2.6
test "MMR data with no end of block is read through its region's rows, not a row past them" {
    var memory: Memory = .init(std.testing.allocator, 1 << 16);
    defer memory.deinit();
    var work: Work = .{ .left = 1 << 16 };
    const eight_white_rows = 0xff;
    const data: [3]u8 = @splat(eight_white_rows);
    var region: Bitmap = try .init(&memory, 16, 8, 0);
    try std.testing.expectEqual(1, try decode_mmr(&memory, &data, &region, &work));
    const pieces_spent = (1 << 16) - work.left;
    var one_row_less: Bitmap = try .init(&memory, 16, 7, 0);
    try std.testing.expectEqual(1, try decode_mmr(&memory, &data, &one_row_less, &work));
    try std.testing.expect((1 << 16) - work.left < 2 * pieces_spent);
}

test "a region of more rows than its MMR data has keeps the rest white" {
    var memory: Memory = .init(std.testing.allocator, 1 << 16);
    defer memory.deinit();
    var work: Work = .{ .left = 1 << 16 };
    var region: Bitmap = try .init(&memory, 8, 3, 0);
    const horizontal_white_3_black_2_then_vertical = [_]u8{0b0011_0001};
    const last_vertical = [_]u8{0b1100_0000};
    const data = horizontal_white_3_black_2_then_vertical ++ last_vertical;
    _ = try decode_mmr(&memory, &data, &region, &work);
    try std.testing.expectEqual(0b0001_1000, region.bytes[0]);
    try std.testing.expectEqual(0, region.bytes[2]);
}
