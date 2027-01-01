//! A JPEG 2000 codestream's headers (ITU-T T.800, annex A): the main header's marker
//! segments, its tile-parts found (A.4.2), and each tile's own coding and quantization, a
//! tile-part's COC over its COD over the main header's (A.6). A segment that doesn't fit, or
//! says what Part 1 doesn't allow, refuses the picture.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const blocks = @import("jpx_blocks.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;

pub const Error = error{ BadJpx, OutOfMemory };

/// The markers (A.2, table A.2).
pub const marker = struct {
    pub const soc = 0xff4f;
    pub const sot = 0xff90;
    pub const sod = 0xff93;
    pub const eoc = 0xffd9;
    pub const siz = 0xff51;
    pub const cod = 0xff52;
    pub const coc = 0xff53;
    pub const rgn = 0xff5e;
    pub const qcd = 0xff5c;
    pub const qcc = 0xff5d;
    pub const poc = 0xff5f;
    pub const ppm = 0xff60;
    pub const ppt = 0xff61;
    pub const sop = 0xff91;
    pub const eph = 0xff92;
};

/// The most components a codestream has (A.5.1, Csiz).
const components_max = 16384;
/// The most decomposition levels (A.6.1, table A.15).
pub const levels_max = 32;
/// The subbands of a component of the most levels: its low-pass, and three a level.
pub const bands_max = 3 * levels_max + 1;
/// The most components a picture's gray is made of: CMYK's four (jpx.zig).
pub const kept_max = 4;
/// The deepest component decoded: a coefficient's bit-planes stay inside an i32 with
/// its guard bits and a region of interest's shift (jpx_blocks.zig `planes_max`).
pub const depth_max = 16;
/// The largest precinct exponent (A.6.1, table A.21: four bits).
const precinct_exponent_max = 15;
/// The largest code-block exponents, and their sum, past A.6.1's offset of 2 (table A.18).
const block_exponent_max = 10;
const block_exponents_max = 12;
/// A marker's bytes, SOT's length (A.4.2), and the bytes it and SOD take at least.
const marker_bytes = 2;
const sot_length = 10;
const tile_part_least = marker_bytes + sot_length + marker_bytes;
/// The most tiles a grid has: a tile-part names its own in 16 bits (A.4.2, Isot).
const tiles_max = 65535;

comptime {
    assert(bands_max == 97);
    assert(blocks.side_max == 1 << block_exponent_max);
    assert(blocks.samples_max == 1 << block_exponents_max);
}

/// A component (A.5.1, Ssiz, XRsiz and YRsiz).
pub const Component = struct { depth: u8, signed: bool, dx: u8, dy: u8 };

/// The image and tile grid (A.5.1, SIZ).
pub const Size = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    tile_width: u32,
    tile_height: u32,
    tile_x0: u32,
    tile_y0: u32,
    components: []Component,

    pub fn tiles_across(size: *const Size) u32 {
        return @intCast(div_ceil(u64, size.x1 - size.tile_x0, size.tile_width));
    }

    pub fn tiles_down(size: *const Size) u32 {
        return @intCast(div_ceil(u64, size.y1 - size.tile_y0, size.tile_height));
    }

    /// Tile `index`'s rectangle on the reference grid (B.3, B-7).
    pub fn tile(size: *const Size, index: u32) Rect {
        const across = size.tiles_across();
        assert(index < across * size.tiles_down());
        const p: u64 = index % across;
        const q: u64 = index / across;
        const rect: Rect = .{
            .x0 = @intCast(@max(size.tile_x0 + p * size.tile_width, size.x0)),
            .y0 = @intCast(@max(size.tile_y0 + q * size.tile_height, size.y0)),
            .x1 = @intCast(@min(size.tile_x0 + (p + 1) * size.tile_width, size.x1)),
            .y1 = @intCast(@min(size.tile_y0 + (q + 1) * size.tile_height, size.y1)),
        };
        assert(rect.x0 < rect.x1);
        assert(rect.y0 < rect.y1);
        return rect;
    }
};

/// A rectangle, its first coordinates in and its last out.
pub const Rect = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// `value` divided by 2^`exponent`, rounded up: a coordinate on the reference grid, or
/// a size, `exponent` halvings down (B.5, B-14), or the cell of 2^`exponent` it ends in.
pub fn shrunk(value: u32, exponent: u32) u32 {
    assert(exponent < 64);
    const one: u64 = 1;
    return @intCast(div_ceil(u64, value, one << @intCast(exponent)));
}

/// The progression orders (A.6.1, table A.16).
pub const Order = enum(u8) { lrcp, rlcp, rpcl, pcrl, cprl };

/// A precinct's size at a resolution: exponents across and down (A.6.1, table A.21).
const Precinct = struct { x: u4, y: u4 };

/// A component's coding style (A.6.1 and A.6.2, SPcod and SPcoc).
pub const Coding = struct {
    levels: u8,
    /// Code-block size exponents, the offset of 2 added (table A.18).
    block_x: u8,
    block_y: u8,
    style: blocks.Style,
    /// The 5-3 filter; else the 9-7 (table A.20).
    reversible: bool,
    precincts: [levels_max + 1]Precinct,
};

/// How a component's subbands are quantized (A.6.4, table A.28).
const QuantizationStyle = enum(u8) { none, derived, expounded };

/// A subband's step size: its exponent, and its mantissa out of 2^11 (A.6.4, table A.30).
pub const Step = struct { exponent: u8, mantissa: u16 };

pub const Quantization = struct {
    style: QuantizationStyle,
    guard: u8,
    /// The steps given: LL's, then each level's HL, LH and HH (A.6.4), one alone when
    /// derived.
    steps: [bands_max]Step,
    count: u32,
};

/// A progression order change (A.6.6, POC): packets of resolutions, components and
/// layers up to the ends, in an order.
pub const Change = struct {
    resolution_first: u8,
    component_first: u16,
    layer_end: u16,
    resolution_end: u8,
    component_end: u16,
    order: Order,
};

/// A POC segment's progression order changes (A.6.6, table A.32), read from its body as
/// they're taken, each checked when the segment is read (`read_changes`).
pub const Changes = struct {
    body: []const u8 = &.{},
    /// Whether a component's number takes two bytes, as more than 256 components need.
    wide: bool = false,

    pub fn count(changes: Changes) u32 {
        return @intCast(changes.body.len / changes.size());
    }

    /// Change `index`, which `read_changes` read once already: none is refused now.
    pub fn at(changes: Changes, index: u32) Change {
        assert(index < changes.count());
        return changes.read(index).?;
    }

    /// The bytes a component's number takes, CSpoc's and CEpoc's.
    fn component_bytes(changes: Changes) u32 {
        return if (changes.wide) 2 else 1;
    }

    /// The bytes each change takes (table A.32).
    fn size(changes: Changes) u32 {
        return 5 + 2 * changes.component_bytes();
    }

    /// Change `index` from the body (table A.32): null for an order Part 1 doesn't have.
    fn read(changes: Changes, index: u32) ?Change {
        assert(index < changes.count());
        const each = changes.size();
        const bytes = changes.body[index * each ..][0..each];
        const wide = changes.component_bytes();
        const order = bytes[each - 1];
        if (order > @backingInt(Order.cprl)) return null;
        const end = std.mem.readVarInt(u32, bytes[4 + wide ..][0..wide], .big);
        const change: Change = .{
            .resolution_first = bytes[0],
            .component_first = std.mem.readVarInt(u16, bytes[1..][0..wide], .big),
            .layer_end = std.mem.readInt(u16, bytes[1 + wide ..][0..2], .big),
            .resolution_end = bytes[3 + wide],
            .component_end = @intCast(if (end == 0) 256 else end),
            .order = @fromBackingInt(order),
        };
        assert(change.component_end > 0);
        return change;
    }
};

/// What the main header or a tile's says: coding, quantization and region of interest
/// for each component, the tile-wide style, and progression changes.
pub const Params = struct {
    order: Order,
    layers: u16,
    transform: bool,
    sop: bool,
    eph: bool,
    codings: []Coding,
    /// Whether a COC set the component's coding at this header's level: a COD after it
    /// leaves it.
    coc_set: []bool,
    quantizations: [kept_max]Quantization,
    qcc_set: [kept_max]bool,
    /// Each kept component's region of interest shift (A.6.3).
    shifts: [kept_max]u8,
    changes: Changes,
};

/// A tile-part as its SOT gives it (A.4.2): the tile it names, which the grid may not have,
/// its bytes past SOT, to Psot's end, and its run of PPM's packet headers (A.7.4).
const TilePart = struct {
    tile: u16,
    rest: Span,
    packed_headers: Span = .{ .first = 0, .end = 0 },

    fn tile_order(tile: u16, part: TilePart) std.math.Order {
        return std.math.order(tile, part.tile);
    }

    fn is_of_earlier_tile(_: void, a: TilePart, b: TilePart) bool {
        return a.tile < b.tile;
    }
};
/// A tile-part of a tile's opened: its header's marker segments, and its data past SOD.
const Opened = struct { header: Span, data: Span };
pub const Span = struct { first: u32, end: u32 };

/// The main header read: the grid, what every tile starts from, the packed packet
/// headers of PPM, and every tile-part.
pub const Main = struct {
    size: Size,
    params: Params,
    /// PPM's packed packet headers, one run after another (A.7.4), empty without.
    packed_headers: []const u8,
    /// Every tile-part, a tile's together and in their order.
    tile_parts: []const TilePart,

    /// Tile `tile`'s tile-parts, in their order.
    pub fn parts_of(main: *const Main, tile: u16) []const TilePart {
        const first, const end = std.sort.equalRange(
            TilePart,
            main.tile_parts,
            tile,
            TilePart.tile_order,
        );
        assert(first <= end);
        const parts = main.tile_parts[first..end];
        if (parts.len > 0) assert(parts[0].tile == tile);
        if (parts.len > 0) assert(parts[parts.len - 1].tile == tile);
        return parts;
    }
};

/// A big-endian reader over a segment's bytes: past their end is the picture's damage.
pub const Reader = struct {
    bytes: []const u8,
    at: u32 = 0,

    pub fn byte(reader: *Reader) Error!u8 {
        if (reader.at >= reader.bytes.len) return error.BadJpx;
        reader.at += 1;
        return reader.bytes[reader.at - 1];
    }

    pub fn int(reader: *Reader, comptime T: type) Error!T {
        const size = @sizeOf(T);
        if (reader.bytes.len - @min(reader.bytes.len, reader.at) < size) return error.BadJpx;
        const value = std.mem.readInt(T, reader.bytes[reader.at..][0..size], .big);
        reader.at += size;
        return value;
    }

    /// Passes `count` bytes no decoder needs.
    fn pass(reader: *Reader, count: u32) Error!void {
        if (reader.left() < count) return error.BadJpx;
        reader.at += count;
    }

    pub fn left(reader: *const Reader) u32 {
        return @intCast(reader.bytes.len - @min(reader.bytes.len, reader.at));
    }
};

/// A marker segment: its marker, and its body past its length.
const Segment = struct { code: u16, body: []const u8, end: u32 };

/// The marker segment at `at` (A.1.4): its length counts itself.
fn segment_at(bytes: []const u8, at: u32) Error!Segment {
    assert(at < bytes.len);
    var reader: Reader = .{ .bytes = bytes, .at = at };
    const code = try reader.int(u16);
    if (code == marker.sot or code == marker.sod) {
        return .{ .code = code, .body = &.{}, .end = reader.at };
    }
    const length = try reader.int(u16);
    if (length < 2) return error.BadJpx;
    const end = @as(u64, at) + 2 + length;
    if (end > bytes.len) return error.BadJpx;
    assert(end >= reader.at);
    return .{ .code = code, .body = bytes[reader.at..@intCast(end)], .end = @intCast(end) };
}

/// The image's size from SIZ alone, for choosing what to decode it at.
pub fn image_size(codestream: []const u8) ?struct { width: u32, height: u32 } {
    if (codestream.len < 4) return null;
    if (std.mem.readInt(u16, codestream[0..2], .big) != marker.soc) return null;
    const segment = segment_at(codestream, 2) catch return null;
    if (segment.code != marker.siz) return null;
    var reader: Reader = .{ .bytes = segment.body };
    const grid = read_grid(&reader) catch return null;
    return .{ .width = grid.x1 - grid.x0, .height = grid.y1 - grid.y0 };
}

/// The main header and every tile-part, the components' and changes' room in `work`.
pub fn read_main(work: Allocator, codestream: []const u8) Error!Main {
    if (codestream.len > std.math.maxInt(u32)) return error.BadJpx;
    if (codestream.len < 4) return error.BadJpx;
    if (std.mem.readInt(u16, codestream[0..2], .big) != marker.soc) return error.BadJpx;
    const siz = try segment_at(codestream, 2);
    if (siz.code != marker.siz) return error.BadJpx;
    const size = try read_size(work, siz.body);
    const count: u32 = @intCast(size.components.len);
    var params: Params = .{
        .order = .lrcp,
        .layers = 1,
        .transform = false,
        .sop = false,
        .eph = false,
        .codings = try work.alloc(Coding, count),
        .coc_set = try work.alloc(bool, count),
        .quantizations = undefined,
        .qcc_set = @splat(false),
        .shifts = @splat(0),
        .changes = .{},
    };
    @memset(params.codings, default_coding);
    @memset(params.coc_set, false);
    for (&params.quantizations) |*quantization| quantization.* = default_quantization;
    var at = siz.end;
    var ppm_bytes: u64 = 0;
    const segments_most = codestream.len / marker_bytes;
    for (0..segments_most + 1) |_| {
        if (at >= codestream.len) break;
        const segment = try segment_at(codestream, at);
        if (segment.code == marker.sot) break;
        try apply(&params, segment, @intCast(size.components.len));
        if (segment.code == marker.ppm) ppm_bytes += segment.body.len -| 1;
        at = segment.end;
    }
    assert(at <= codestream.len);
    if (!(try coded(&params))) return error.BadJpx;
    const packed_headers = try packed_main(work, codestream, siz.end, at, ppm_bytes);
    const main: Main = .{
        .size = size,
        .params = params,
        .packed_headers = packed_headers,
        .tile_parts = try find_tile_parts(work, codestream, at, packed_headers),
    };
    assert(main.size.components.len == count);
    return main;
}

/// Whether a header's COD and QCD came: every component has a coding and its kept ones a
/// quantization, as A.5 requires of the main header.
fn coded(params: *const Params) Error!bool {
    assert(params.coc_set.len == params.codings.len);
    assert(params.codings.len > 0);
    for (params.codings) |coding| {
        if (coding.levels == levels_unset) return false;
    }
    const kept = @min(kept_max, params.codings.len);
    for (params.quantizations[0..kept]) |quantization| {
        if (quantization.count == 0) return false;
    }
    return true;
}

/// A coding not yet set: no codestream has as many levels.
const levels_unset = std.math.maxInt(u8);

const default_coding: Coding = .{
    .levels = levels_unset,
    .block_x = 6,
    .block_y = 6,
    .style = @bitCast(@as(u8, 0)),
    .reversible = true,
    .precincts = @splat(.{ .x = precinct_exponent_max, .y = precinct_exponent_max }),
};

const default_quantization: Quantization = .{
    .style = .none,
    .guard = 0,
    .steps = undefined,
    .count = 0,
};

/// The image and tile grid (A.5.1, table A.9), and B.3's conditions on it.
fn read_grid(reader: *Reader) Error!Size {
    const profile_bytes = 2;
    try reader.pass(profile_bytes);
    const size: Size = .{
        .x1 = try reader.int(u32),
        .y1 = try reader.int(u32),
        .x0 = try reader.int(u32),
        .y0 = try reader.int(u32),
        .tile_width = try reader.int(u32),
        .tile_height = try reader.int(u32),
        .tile_x0 = try reader.int(u32),
        .tile_y0 = try reader.int(u32),
        .components = &.{},
    };
    if (size.x0 >= size.x1 or size.y0 >= size.y1) return error.BadJpx;
    if (size.tile_width == 0 or size.tile_height == 0) return error.BadJpx;
    if (size.tile_x0 > size.x0 or size.tile_y0 > size.y0) return error.BadJpx;
    if (@as(u64, size.tile_x0) + size.tile_width <= size.x0) return error.BadJpx;
    if (@as(u64, size.tile_y0) + size.tile_height <= size.y0) return error.BadJpx;
    if (@as(u64, size.tiles_across()) * size.tiles_down() > tiles_max) return error.BadJpx;
    assert(size.x1 > size.x0);
    return size;
}

/// SIZ (A.5.1): the grid and each component.
fn read_size(work: Allocator, body: []const u8) Error!Size {
    var reader: Reader = .{ .bytes = body };
    var size = try read_grid(&reader);
    const count = try reader.int(u16);
    if (count == 0 or count > components_max) return error.BadJpx;
    if (reader.left() < @as(u32, count) * 3) return error.BadJpx;
    const components = try work.alloc(Component, count);
    for (components) |*component| {
        const ssiz = try reader.byte();
        component.* = .{
            .depth = (ssiz & 0x7f) + 1,
            .signed = ssiz & 0x80 != 0,
            .dx = try reader.byte(),
            .dy = try reader.byte(),
        };
        if (component.dx == 0 or component.dy == 0) return error.BadJpx;
    }
    size.components = components;
    assert(size.components.len == count);
    return size;
}

/// A marker segment of the main header or a tile-part's applied to `params`: COD, COC, QCD,
/// QCC, RGN and POC; any other is read elsewhere or passed over (A.3).
fn apply(params: *Params, segment: Segment, count: u32) Error!void {
    assert(count == params.codings.len);
    assert(count > 0);
    var reader: Reader = .{ .bytes = segment.body };
    switch (segment.code) {
        marker.cod => try read_cod(params, &reader),
        marker.coc => {
            const index = try component_index(&reader, count);
            const scoc = try reader.byte();
            const coding = try read_coding(&reader, scoc & 1 != 0);
            params.codings[index] = coding;
            params.coc_set[index] = true;
        },
        marker.qcd => {
            const quantization = try read_quantization(&reader);
            for (params.quantizations[0..@min(kept_max, count)], 0..) |*kept, index| {
                if (!params.qcc_set[index]) kept.* = quantization;
            }
        },
        marker.qcc => {
            const index = try component_index(&reader, count);
            const quantization = try read_quantization(&reader);
            if (index < kept_max) {
                params.quantizations[index] = quantization;
                params.qcc_set[index] = true;
            }
        },
        marker.rgn => {
            const index = try component_index(&reader, count);
            const maximum_shift = try reader.byte() == 0;
            if (!maximum_shift) return error.BadJpx;
            const shift = try reader.byte();
            if (index < kept_max) params.shifts[index] = shift;
        },
        marker.poc => params.changes = try read_changes(segment.body, count),
        else => {},
    }
}

/// COD (A.6.1): the tile-wide style, and the coding of each component no COC set at
/// this header's level.
fn read_cod(params: *Params, reader: *Reader) Error!void {
    assert(params.codings.len == params.coc_set.len);
    const scod = try reader.byte();
    const order = try reader.byte();
    if (order > @backingInt(Order.cprl)) return error.BadJpx;
    params.order = @fromBackingInt(order);
    params.layers = try reader.int(u16);
    if (params.layers == 0) return error.BadJpx;
    const transform = try reader.byte();
    const transform_of_part_2 = transform > 1;
    if (transform_of_part_2) return error.BadJpx;
    params.transform = transform == 1;
    params.sop = scod & 2 != 0;
    params.eph = scod & 4 != 0;
    const coding = try read_coding(reader, scod & 1 != 0);
    for (params.codings, params.coc_set) |*each, set| {
        if (!set) each.* = coding;
    }
    assert(params.layers > 0);
}

/// A component's index in COC, QCC or RGN: a byte, or two past 256 components (A.6.2).
fn component_index(reader: *Reader, count: u32) Error!u32 {
    assert(count > 0);
    const index: u32 = if (count < 257) try reader.byte() else try reader.int(u16);
    if (index >= count) return error.BadJpx;
    return index;
}

/// SPcod or SPcoc (A.6.1, table A.15): levels, code-block size and style, the filter,
/// and each resolution's precinct size when given.
fn read_coding(reader: *Reader, precincts_given: bool) Error!Coding {
    var coding = default_coding;
    coding.levels = try reader.byte();
    if (coding.levels > levels_max) return error.BadJpx;
    const block_x = @as(u32, try reader.byte()) + 2;
    const block_y = @as(u32, try reader.byte()) + 2;
    if (block_x > block_exponent_max or block_y > block_exponent_max) return error.BadJpx;
    if (block_x + block_y > block_exponents_max) return error.BadJpx;
    coding.block_x = @intCast(block_x);
    coding.block_y = @intCast(block_y);
    coding.style = @bitCast(try reader.byte());
    const blocks_of_part_15 = coding.style.above != 0;
    if (blocks_of_part_15) return error.BadJpx;
    const filter = try reader.byte();
    if (filter > 1) return error.BadJpx;
    coding.reversible = filter == 1;
    if (precincts_given) {
        for (coding.precincts[0 .. @as(u32, coding.levels) + 1], 0..) |*precinct, r| {
            const sizes = try reader.byte();
            precinct.* = .{ .x = @intCast(sizes & 0xf), .y = @intCast(sizes >> 4) };
            const halves_into_subbands = r > 0;
            const no_half = precinct.x == 0 or precinct.y == 0;
            if (halves_into_subbands and no_half) return error.BadJpx;
        }
    }
    assert(coding.levels <= levels_max);
    return coding;
}

/// SQcd or SQcc and its steps (A.6.4, tables A.28 to A.30).
fn read_quantization(reader: *Reader) Error!Quantization {
    const sqcd = try reader.byte();
    const style = sqcd & 0x1f;
    if (style > @backingInt(QuantizationStyle.expounded)) return error.BadJpx;
    var quantization: Quantization = .{
        .style = @fromBackingInt(style),
        .guard = sqcd >> 5,
        .steps = undefined,
        .count = 0,
    };
    const each_bytes: u32 = if (quantization.style == .none) 1 else 2;
    const count = @min(bands_max, reader.left() / each_bytes);
    if (count == 0) return error.BadJpx;
    for (quantization.steps[0..count]) |*step| {
        step.* = if (quantization.style == .none)
            .{ .exponent = (try reader.byte()) >> 3, .mantissa = 0 }
        else from: {
            const value = try reader.int(u16);
            break :from .{ .exponent = @intCast(value >> 11), .mantissa = value & 0x7ff };
        };
    }
    quantization.count = count;
    assert(quantization.count <= bands_max);
    return quantization;
}

/// POC (A.6.6, table A.32): the changes it lists, in `body`, each checked.
fn read_changes(body: []const u8, count: u32) Error!Changes {
    assert(count > 0);
    var changes: Changes = .{ .body = body, .wide = count >= 257 };
    const whole_changes = body.len / changes.size();
    changes.body = body[0 .. whole_changes * changes.size()];
    for (0..changes.count()) |index| {
        _ = changes.read(@intCast(index)) orelse return error.BadJpx;
    }
    assert(changes.body.len % changes.size() == 0);
    return changes;
}

/// PPM's packed packet headers (A.7.4), every segment's after its index byte, joined.
fn packed_main(
    work: Allocator,
    codestream: []const u8,
    first: u32,
    end: u32,
    bytes: u64,
) Error![]const u8 {
    assert(first <= end);
    assert(bytes <= codestream.len);
    if (bytes == 0) return &.{};
    const joined = try work.alloc(u8, @intCast(bytes));
    var filled: u32 = 0;
    var at = first;
    for (0..codestream.len) |_| {
        if (at >= end) break;
        const segment = try segment_at(codestream, at);
        if (segment.code == marker.ppm and segment.body.len > 0) {
            @memcpy(joined[filled..][0 .. segment.body.len - 1], segment.body[1..]);
            filled += @intCast(segment.body.len - 1);
        }
        at = segment.end;
    }
    assert(filled == joined.len);
    return joined;
}

/// Every tile-part from the first SOT at `first` (A.4.2), a tile's together and in their order,
/// each with its run of PPM's `packed_headers` (A.7.4): one after each's length, as far as they go.
fn find_tile_parts(
    work: Allocator,
    codestream: []const u8,
    first: u32,
    packed_headers: []const u8,
) Error![]const TilePart {
    assert(first <= codestream.len);
    const parts_most = codestream.len / tile_part_least + 1;
    var counting: TileParts = .{ .codestream = codestream, .at = first };
    var count: u32 = 0;
    for (0..parts_most) |_| {
        _ = counting.next() orelse break;
        count += 1;
    }
    const parts = try work.alloc(TilePart, count);
    var finding: TileParts = .{ .codestream = codestream, .at = first };
    var runs: Reader = .{ .bytes = packed_headers };
    for (parts) |*part| {
        part.* = finding.next().?;
        const length = @min(runs.int(u32) catch 0, runs.left());
        part.packed_headers = .{ .first = runs.at, .end = runs.at + length };
        assert(part.packed_headers.end <= packed_headers.len);
        runs.at += length;
    }
    assert(counting.at == finding.at);
    assert(runs.at <= packed_headers.len);
    std.sort.block(TilePart, parts, {}, TilePart.is_of_earlier_tile);
    return parts;
}

/// A codestream's tile-parts (A.4.2), each starting at the end of the one before: to EOC, the
/// codestream's end, or an SOT that doesn't say where its own ends.
const TileParts = struct {
    codestream: []const u8,
    at: u32,

    fn next(parts: *TileParts) ?TilePart {
        assert(parts.at <= parts.codestream.len);
        const part = tile_part_at(parts.codestream, parts.at) catch return null;
        assert(part.rest.end > parts.at);
        parts.at = part.rest.end;
        return part;
    }
};

/// The tile-part whose SOT is at `at`.
fn tile_part_at(codestream: []const u8, at: u32) Error!TilePart {
    var reader: Reader = .{ .bytes = codestream, .at = at };
    if (try reader.int(u16) != marker.sot) return error.BadJpx;
    if (try reader.int(u16) != sot_length) return error.BadJpx;
    const tile = try reader.int(u16);
    const length = try reader.int(u32);
    const place_among_parts_bytes = 2;
    try reader.pass(place_among_parts_bytes);
    const to_the_end = length == 0;
    if (!to_the_end and length < tile_part_least) return error.BadJpx;
    const end: u32 = if (to_the_end)
        @intCast(codestream.len)
    else
        @intCast(@min(@as(u64, at) + length, codestream.len));
    assert(reader.at <= end);
    return .{ .tile = tile, .rest = .{ .first = reader.at, .end = end } };
}

/// Tile-part `part` opened: refused for one whose marker segments don't run to its SOD.
fn opened(codestream: []const u8, part: *const TilePart) Error!Opened {
    const end = part.rest.end;
    assert(part.rest.first <= end);
    assert(end <= codestream.len);
    var segment_first = part.rest.first;
    for (0..codestream.len) |_| {
        if (segment_first >= end) return error.BadJpx;
        const segment = try segment_at(codestream, segment_first);
        if (segment.code == marker.sod) break;
        segment_first = segment.end;
    } else unreachable;
    const data_first = segment_first + 2;
    if (data_first > end) return error.BadJpx;
    assert(segment_first >= part.rest.first);
    return .{
        .header = .{ .first = part.rest.first, .end = segment_first },
        .data = .{ .first = data_first, .end = end },
    };
}

/// Tile `tile`'s tile-parts opened in `work`, in their order, up to one that can't be.
fn opened_of(
    work: Allocator,
    codestream: []const u8,
    main: *const Main,
    tile: u16,
) Error![]const Opened {
    assert(tile < main.size.tiles_across() * main.size.tiles_down());
    const found = main.parts_of(tile);
    const parts = try work.alloc(Opened, found.len);
    for (parts, found, 0..) |*part, *from, count| {
        part.* = opened(codestream, from) catch return parts[0..count];
    }
    return parts;
}

/// A tile as its tile-parts give it: what it's coded with, its data, and its packed
/// packet headers.
pub const Tile = struct {
    /// The main header's, then its tile-parts' headers' COD, COC, QCD, QCC, RGN and
    /// POC over it.
    params: Params,
    /// Its tile-parts' data, joined.
    data: []const u8,
    /// Its packed packet headers (A.7.4, A.7.5): its tile-parts' runs of the main
    /// header's PPM, or its own PPT's, joined; null for headers in its data.
    packed_headers: ?[]const u8,
};

/// Tile `tile` read from its tile-parts, what it needs joined in `work`: null for one
/// without any that can be opened.
pub fn read_tile(
    work: Allocator,
    codestream: []const u8,
    main: *const Main,
    tile: u16,
) Error!?Tile {
    const count: u32 = @intCast(main.size.components.len);
    const parts = try opened_of(work, codestream, main, tile);
    if (parts.len == 0) return null;
    var params = main.params;
    params.codings = try work.dupe(Coding, main.params.codings);
    params.coc_set = try work.alloc(bool, count);
    @memset(params.coc_set, false);
    params.qcc_set = @splat(false);
    var ppt_bytes: u64 = 0;
    for (parts) |part| {
        var at = part.header.first;
        for (0..codestream.len) |_| {
            if (at >= part.header.end) break;
            const segment = try segment_at(codestream, at);
            try apply(&params, segment, count);
            if (segment.code == marker.ppt) ppt_bytes += segment.body.len -| 1;
            at = segment.end;
        }
    }
    const read: Tile = .{
        .params = params,
        .data = try tile_data(work, codestream, parts),
        .packed_headers = if (main.packed_headers.len > 0)
            try packed_main_tile(work, main, tile)
        else
            try packed_tile(work, codestream, parts, ppt_bytes),
    };
    assert(read.params.codings.len == count);
    return read;
}

/// The tile's data: its only tile-part's as it lies, or those of `parts` joined in `work`.
fn tile_data(work: Allocator, codestream: []const u8, parts: []const Opened) Error![]const u8 {
    assert(parts.len > 0);
    for (parts) |part| assert(part.data.end <= codestream.len);
    if (parts.len == 1) return codestream[parts[0].data.first..parts[0].data.end];
    var total: u64 = 0;
    for (parts) |part| total += part.data.end - part.data.first;
    assert(total <= codestream.len);
    const joined = try work.alloc(u8, @intCast(total));
    var filled: u32 = 0;
    for (parts) |part| {
        const piece = codestream[part.data.first..part.data.end];
        @memcpy(joined[filled..][0..piece.len], piece);
        filled += @intCast(piece.len);
    }
    assert(filled == total);
    return joined;
}

/// The tile's runs of PPM's packed packet headers (A.7.4), in its tile-parts' order, joined in
/// `work`.
fn packed_main_tile(work: Allocator, main: *const Main, tile: u16) Error![]const u8 {
    assert(main.packed_headers.len > 0);
    const parts = main.parts_of(tile);
    var total: u64 = 0;
    for (parts) |part| total += part.packed_headers.end - part.packed_headers.first;
    const joined = try work.alloc(u8, @intCast(total));
    var filled: u32 = 0;
    for (parts) |part| {
        const run = main.packed_headers[part.packed_headers.first..part.packed_headers.end];
        @memcpy(joined[filled..][0..run.len], run);
        filled += @intCast(run.len);
    }
    assert(filled == total);
    return joined;
}

/// PPT's packed packet headers of a tile (A.7.5), those of its tile-parts `parts` joined in
/// their order: null for a tile without them.
fn packed_tile(
    work: Allocator,
    codestream: []const u8,
    parts: []const Opened,
    bytes: u64,
) Error!?[]const u8 {
    assert(bytes <= codestream.len);
    if (bytes == 0) return null;
    const joined = try work.alloc(u8, @intCast(bytes));
    var filled: u32 = 0;
    for (parts) |part| {
        var at = part.header.first;
        for (0..codestream.len) |_| {
            if (at >= part.header.end) break;
            const segment = try segment_at(codestream, at);
            if (segment.code == marker.ppt and segment.body.len > 0) {
                @memcpy(joined[filled..][0 .. segment.body.len - 1], segment.body[1..]);
                filled += @intCast(segment.body.len - 1);
            }
            at = segment.end;
        }
    }
    assert(filled == joined.len);
    return joined;
}
