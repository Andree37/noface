//! JBIG2's text region decoding procedure (ITU-T T.88 | ISO/IEC 14492, 6.4): a bitmap
//! drawn from symbol instances, each a symbol's bitmap or a refinement of it; and its
//! symbol dictionary decoding procedure (6.5): symbols in height classes, then those
//! exported. Every value is read through the segment's coder (jbig2_coder.zig).
const std = @import("std");
const assert = std.debug.assert;
const bitmap = @import("jbig2_bitmap.zig");
const coder_mod = @import("jbig2_coder.zig");
const generic = @import("jbig2_generic.zig");
const huffman = @import("jbig2_huffman.zig");
const Bitmap = bitmap.Bitmap;
const Memory = bitmap.Memory;
const Work = bitmap.Work;
const Error = bitmap.Error;
const Operator = bitmap.Operator;
const Coder = coder_mod.Coder;

/// A symbol instance's reference corner (7.4.3.1.1 bits 4 and 5).
pub const Corner = enum(u2) { bottom_left = 0, top_left = 1, bottom_right = 2, top_right = 3 };

/// A text region's parameters (table 9); its values' tables and codes are its coder's.
pub const Text = struct {
    width: u32,
    height: u32,
    instances: u32,
    /// SBSTRIPS's base-2 logarithm.
    log_strips: u2,
    symbols: []const *const Bitmap,
    refine: bool,
    default_pixel: u1,
    operator: Operator,
    transposed: bool,
    corner: Corner,
    ds_offset: i32,
    refinement_template: u1,
    refinement_at: [2]generic.At,
};

/// The text region `params` gives (6.4.5), decoded through `coder` into `memory`.
pub fn decode_text(memory: *Memory, coder: Coder, params: *const Text, work: *Work) Error!Bitmap {
    try work.made(params.width, params.height);
    var region: Bitmap = try .init(memory, params.width, params.height, params.default_pixel);
    const strips = @as(i64, 1) << params.log_strips;
    var strip: Strip = .{ .t = -@as(i64, try coder.number(.delta_t)) * strips };
    var drawn: u32 = 0;
    const drawing: Drawing = .{ .memory = memory, .coder = coder, .params = params, .work = work };
    while (drawn < params.instances) {
        strip.t += @as(i64, try coder.number(.delta_t)) * strips;
        const in_strip = try decode_strip(&drawing, &region, &strip, params.instances - drawn);
        assert(in_strip > 0);
        drawn += in_strip;
    }
    assert(drawn == params.instances);
    assert(region.width == params.width);
    return region;
}

/// What a text region's instances are decoded with: the decoding's memory, the segment's
/// coder, the region's parameters, and the work it pays.
const Drawing = struct { memory: *Memory, coder: Coder, params: *const Text, work: *Work };

/// Where the strip being decoded is: its T, and its first instance's S and the S
/// reached (STRIPT, FIRSTS and CURS, table 11).
const Strip = struct { t: i64, first_s: i64 = 0, s: i64 = 0 };

/// One strip's instances (6.4.5 3c), each drawn into `region`: how many there were.
/// `Damaged` for more than the `left` the region has still.
fn decode_strip(drawing: *const Drawing, region: *Bitmap, strip: *Strip, left: u32) Error!u32 {
    assert(left > 0);
    const coder = drawing.coder;
    const params = drawing.params;
    strip.first_s += try coder.number(.first_s);
    strip.s = strip.first_s;
    for (0..left) |index| {
        if (index > 0) {
            const delta = try coder.value(.delta_s) orelse return @intCast(index);
            strip.s += @as(i64, delta) + params.ds_offset;
        }
        const t = strip.t + try coder.instance_t(params.log_strips);
        const id = try coder.symbol_id();
        if (id >= params.symbols.len) return error.Damaged;
        const symbol = try instance_bitmap(drawing, params.symbols[id]);
        try drawing.work.drawn(symbol.width, symbol.height);
        place(region, symbol, params, strip, t);
    }
    const strip_ends = try coder.value(.delta_s) == null;
    if (!strip_ends) return error.Damaged;
    assert(left <= params.instances);
    return left;
}

/// A symbol instance's bitmap (6.4.11): its symbol's, or, refined, the refinement of it
/// (table 12).
fn instance_bitmap(drawing: *const Drawing, symbol: *const Bitmap) Error!*const Bitmap {
    const coder = drawing.coder;
    const params = drawing.params;
    if (!params.refine) return symbol;
    if (!try coder.refined()) return symbol;
    const delta_width = try coder.number(.refinement_width);
    const delta_height = try coder.number(.refinement_height);
    const delta_x = try coder.number(.refinement_x);
    const delta_y = try coder.number(.refinement_y);
    const width = @as(i64, symbol.width) + delta_width;
    const height = @as(i64, symbol.height) + delta_height;
    const refinement: generic.Refinement = .{
        .template = params.refinement_template,
        .reference = symbol,
        .dx = @divFloor(@as(i64, delta_width), 2) + delta_x,
        .dy = @divFloor(@as(i64, delta_height), 2) + delta_y,
        .typical = false,
        .at = params.refinement_at,
    };
    const memory = drawing.memory;
    const refined = try memory.alloc(Bitmap, 1);
    refined[0] = try refined_bitmap(memory, coder, drawing.work, width, height, &refinement);
    assert(refined[0].width == width);
    assert(refined[0].height == height);
    return &refined[0];
}

/// A bitmap of `width` by `height` decoded as a refinement (6.3): `Damaged` for a size
/// no bitmap has.
fn refined_bitmap(
    memory: *Memory,
    coder: Coder,
    work: *Work,
    width: i64,
    height: i64,
    refinement: *const generic.Refinement,
) Error!Bitmap {
    const fits_width = width >= 0 and width <= std.math.maxInt(u32);
    const fits_height = height >= 0 and height <= std.math.maxInt(u32);
    if (!fits_width or !fits_height) return error.Damaged;
    try work.made(@intCast(width), @intCast(height));
    var region: Bitmap = try .init(memory, @intCast(width), @intCast(height), 0);
    try coder.refine(&region, refinement);
    assert(region.width == width);
    assert(region.height == height);
    return region;
}

/// An instance's bitmap placed by its reference corner at S and T (6.4.5 3c vi to x):
/// the S reached moved past it, as its corner says, before and after.
fn place(region: *Bitmap, symbol: *const Bitmap, params: *const Text, strip: *Strip, t: i64) void {
    assert(symbol.bytes.len == @as(u64, symbol.stride) * symbol.height);
    const width: i64 = symbol.width;
    const height: i64 = symbol.height;
    const right = params.corner == .top_right or params.corner == .bottom_right;
    const bottom = params.corner == .bottom_left or params.corner == .bottom_right;
    const extent_along_s: i64 = if (params.transposed) height else width;
    const corner_at_its_end = if (params.transposed) bottom else right;
    if (corner_at_its_end) strip.s += extent_along_s - 1;
    const s = strip.s;
    const corner_x = if (params.transposed) t else s;
    const corner_y = if (params.transposed) s else t;
    const x = if (right) corner_x - width + 1 else corner_x;
    const y = if (bottom) corner_y - height + 1 else corner_y;
    region.draw(symbol, x, y, params.operator);
    if (!corner_at_its_end) strip.s += extent_along_s - 1;
    assert(extent_along_s >= 0);
}

/// A symbol dictionary's parameters (table 13); its values' tables are its coder's.
pub const Dictionary = struct {
    huffman: bool,
    refine_aggregate: bool,
    inputs: []const *const Bitmap,
    new_count: u32,
    template: u2,
    at: [4]generic.At,
    refinement_template: u1,
    refinement_at: [2]generic.At,
};

/// The symbols a dictionary defines as it decodes them (SDNEWSYMS), after those it
/// takes in: each may be built from any before it (6.5.8.2.4).
const Defined = struct {
    symbols: []*const Bitmap,
    inputs: u32,
    count: u32 = 0,
    /// Whether its height classes are collective bitmaps (6.5.9), cut into symbols of
    /// `widths` (SDNEWSYMWIDTHS).
    collective: bool,
    widths: []u32,
};

/// The symbols the dictionary `params` gives exports (6.5.5, 6.5.10), decoded through
/// `coder` into `memory`.
pub fn decode_dictionary(
    memory: *Memory,
    coder: Coder,
    params: *const Dictionary,
    work: *Work,
) Error![]const *const Bitmap {
    assert(params.huffman == (coder == .huffman));
    const total = @as(u64, params.inputs.len) + params.new_count;
    const all = try memory.alloc(*const Bitmap, total);
    @memcpy(all[0..params.inputs.len], params.inputs);
    const collective = params.huffman and !params.refine_aggregate;
    var defined: Defined = .{
        .symbols = all,
        .inputs = @intCast(params.inputs.len),
        .collective = collective,
        .widths = try memory.alloc(u32, if (collective) params.new_count else 0),
    };
    var height: i64 = 0;
    while (defined.count < params.new_count) {
        height += try coder.number(.delta_height);
        if (height < 0 or height > std.math.maxInt(u32)) return error.Damaged;
        try decode_height_class(memory, coder, params, work, &defined, @intCast(height));
    }
    assert(defined.count == params.new_count);
    assert(all.len == defined.inputs + defined.count);
    return exported(memory, coder, all);
}

/// One height class's symbols (6.5.5 4c and 4d), each defined in turn.
fn decode_height_class(
    memory: *Memory,
    coder: Coder,
    params: *const Dictionary,
    work: *Work,
    defined: *Defined,
    height: u32,
) Error!void {
    const first = defined.count;
    var width: i64 = 0;
    var total_width: u64 = 0;
    while (try coder.value(.delta_width)) |delta| {
        const past_those_given = defined.count == params.new_count;
        if (past_those_given) return error.Damaged;
        width += delta;
        if (width < 0 or width > std.math.maxInt(u32)) return error.Damaged;
        total_width += @intCast(width);
        if (defined.collective) {
            defined.widths[defined.count] = @intCast(width);
        } else {
            const symbol = try memory.alloc(Bitmap, 1);
            const symbol_width: u32 = @intCast(width);
            const made =
                try symbol_bitmap(memory, coder, params, work, defined, symbol_width, height);
            symbol[0] = made;
            defined.symbols[defined.inputs + defined.count] = &symbol[0];
        }
        defined.count += 1;
    }
    const empty_class = defined.count == first;
    if (empty_class) return error.Damaged;
    assert(defined.count <= params.new_count);
    if (defined.collective) {
        try collective_bitmap(memory, coder, work, defined, first, total_width, height);
    }
    assert(defined.count > first);
}

/// A symbol's bitmap of its own (6.5.8), no part of a collective one: coded directly, as
/// a generic region (6.5.8.1, table 16), or by refinement and aggregation (6.5.8.2).
fn symbol_bitmap(
    memory: *Memory,
    coder: Coder,
    params: *const Dictionary,
    work: *Work,
    defined: *const Defined,
    width: u32,
    height: u32,
) Error!Bitmap {
    assert(!defined.collective);
    if (params.refine_aggregate) {
        return aggregate(memory, coder, params, work, defined, width, height);
    }
    const arithmetic = switch (coder) {
        .arithmetic => |arithmetic| arithmetic,
        .huffman => unreachable,
    };
    try work.made(width, height);
    var symbol: Bitmap = try .init(memory, width, height, 0);
    const direct: generic.Generic = .{
        .template = params.template,
        .typical = false,
        .at = params.at,
    };
    try generic.decode_generic(&arithmetic.decoder, arithmetic.generic, &symbol, &direct, work);
    assert(symbol.width == width);
    assert(symbol.height == height);
    return symbol;
}

/// A symbol coded by refinement and aggregation (6.5.8.2): several instances of those
/// before it, a text region (table 17); or one refined (6.5.8.2.2, table 18).
fn aggregate(
    memory: *Memory,
    coder: Coder,
    params: *const Dictionary,
    work: *Work,
    defined: *const Defined,
    width: u32,
    height: u32,
) Error!Bitmap {
    const instances = try coder.number(.aggregated);
    if (instances < 1) return error.Damaged;
    const before = defined.symbols[0 .. defined.inputs + defined.count];
    if (instances > 1) {
        const text: Text = .{
            .width = width,
            .height = height,
            .instances = @intCast(instances),
            .log_strips = 0,
            .symbols = before,
            .refine = true,
            .default_pixel = 0,
            .operator = .@"or",
            .transposed = false,
            .corner = .top_left,
            .ds_offset = 0,
            .refinement_template = params.refinement_template,
            .refinement_at = params.refinement_at,
        };
        const made = try decode_text(memory, coder, &text, work);
        assert(made.width == width);
        assert(made.height == height);
        return made;
    }
    const id = try coder.symbol_id();
    if (id >= before.len) return error.Damaged;
    const delta_x = try coder.number(.refinement_x);
    const delta_y = try coder.number(.refinement_y);
    const refinement: generic.Refinement = .{
        .template = params.refinement_template,
        .reference = before[id],
        .dx = delta_x,
        .dy = delta_y,
        .typical = false,
        .at = params.refinement_at,
    };
    return refined_bitmap(memory, coder, work, width, height, &refinement);
}

/// A Huffman height class's collective bitmap (6.5.9): MMR coded in its size's bytes, or,
/// of size 0, its rows plain; then cut into the class's symbols (6.5.5 4d).
fn collective_bitmap(
    memory: *Memory,
    coder: Coder,
    work: *Work,
    defined: *Defined,
    first: u32,
    total_width: u64,
    height: u32,
) Error!void {
    assert(defined.collective);
    const coded = switch (coder) {
        .huffman => |coded| coded,
        .arithmetic => unreachable,
    };
    if (total_width > std.math.maxInt(u32)) return error.Damaged;
    try work.drawn(total_width, height);
    const size = try coder.number(.bitmap_size);
    if (size < 0) return error.Damaged;
    var whole: Bitmap = try .init(memory, @intCast(total_width), height, 0);
    if (size == 0) {
        const data = coded.bits.bytes(whole.bytes.len);
        if (data.len < whole.bytes.len) return error.Damaged;
        @memcpy(whole.bytes, data);
        whole.clear_past_width();
    } else {
        _ = try generic.decode_mmr(memory, coded.bits.bytes(@intCast(size)), &whole, work);
    }
    assert(whole.width == total_width);
    var left: u32 = 0;
    for (first..defined.count) |index| {
        const symbol = try memory.alloc(Bitmap, 1);
        symbol[0] = try whole.columns(memory, left, defined.widths[index]);
        defined.symbols[defined.inputs + index] = &symbol[0];
        left += defined.widths[index];
    }
    assert(left == total_width);
}

/// The symbols exported (6.5.10), in order: those runs of export flags, alternately off
/// and on, mark among the symbols taken in and those defined.
fn exported(
    memory: *Memory,
    coder: Coder,
    all: []const *const Bitmap,
) Error![]const *const Bitmap {
    const flags = try memory.alloc(bool, all.len);
    var index: u64 = 0;
    var flag = false;
    var count: u64 = 0;
    const first_run_of_none = 1;
    const runs_max = all.len + first_run_of_none;
    for (0..runs_max) |_| {
        if (index == all.len) break;
        const run = try coder.number(.export_run);
        if (run < 0 or run > all.len - index) return error.Damaged;
        @memset(flags[@intCast(index)..][0..@intCast(run)], flag);
        if (flag) count += @intCast(run);
        index += @intCast(run);
        flag = !flag;
    }
    if (index < all.len) return error.Damaged;
    assert(count <= all.len);
    const out = try memory.alloc(*const Bitmap, count);
    var filled: u64 = 0;
    for (all, flags) |symbol, marked| {
        if (!marked) continue;
        out[@intCast(filled)] = symbol;
        filled += 1;
    }
    assert(filled == count);
    return out;
}

test "export runs of no symbols are damaged, not read for ever" {
    var memory: Memory = .init(std.testing.allocator, 1 << 12);
    defer memory.deinit();
    var work: Work = .{ .left = 1 << 12 };
    const runs_of_0: [8]u8 = @splat(0);
    var coding: coder_mod.Huffman = .{
        .bits = .{ .data = &runs_of_0 },
        .work = &work,
        .tables = .initFill(huffman.standard(1)),
        .ids = .{ .fixed = 0 },
        .refinement = &.{},
    };
    const symbol: Bitmap = try .init(&memory, 1, 1, 0);
    const all = [_]*const Bitmap{ &symbol, &symbol };
    try std.testing.expectError(error.Damaged, exported(&memory, .{ .huffman = &coding }, &all));
}
