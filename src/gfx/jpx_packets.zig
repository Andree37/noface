//! A JPEG 2000 tile's packets read (ITU-T T.800 | ISO/IEC 15444-1, Annex B): the tile's
//! components divided into resolutions, subbands, precincts and code-blocks (B.2 to
//! B.7), its packets visited in their progression order (B.12) with its changes
//! (A.6.6), and each packet's header read (B.10): code-block inclusion and zero
//! bit-planes from tag trees (B.10.2), coding passes, and the lengths of their codeword
//! segments, the data after it found and kept with its code-block (B.9).
//!
//! Every packet is read, so the bytes of the next are found, but only the code-blocks
//! the gray is made from keep their data: the kept components' resolutions up to the
//! one decoded. Data that runs out ends the tile's packets where it does: what came is
//! decoded, as a truncated codestream is meant to be (B.10.8's quality layers).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const blocks = @import("jpx_blocks.zig");
const codestream = @import("jpx_codestream.zig");
const Rect = codestream.Rect;

/// The most a block's Lblock grows to (B.10.7.1): a segment's length past it would be
/// longer than any codestream.
const lblock_max = 32;
/// Lblock's first value (B.10.7.1).
const lblock_first = 3;
/// How many visits a tile's progression may make for each byte of its headers and each
/// precinct: a packet takes at least a byte, so only changes that repeat packets
/// already read visit more; past it the tile's packets end.
pub const visits_per_unit = 16;
/// No piece: the end of a block's list.
pub const none = std.math.maxInt(u32);

/// A component of a tile (B.2's tile-component): its samples' rectangle, its coding, its
/// resolutions, and how many of them are decoded (none for one the gray isn't made of).
pub const TileComponent = struct {
    rect: Rect,
    /// The component's sampling on the reference grid (A.5.1, XRsiz and YRsiz).
    dx: u8,
    dy: u8,
    coding: *const codestream.Coding,
    resolutions: []Resolution,
    kept: u32,
};

/// A resolution level (B.5): its rectangle, its precincts (B.6), and its subbands.
pub const Resolution = struct {
    rect: Rect,
    precinct_x: u5,
    precinct_y: u5,
    precinct_first_x: u32,
    precinct_first_y: u32,
    precincts_across: u32,
    precincts_down: u32,
    /// Its first precinct's slot.
    slots_first: u32,
    bands: [3]Band,
    band_count: u32,
};

/// A subband (B.5): its rectangle, its code-blocks' size (B.7) and grid, where its
/// blocks' states start, and where its coefficients go in the component's plane.
pub const Band = struct {
    orientation: blocks.Orientation,
    /// Its index in the quantization's steps (A.6.4): LL, then each level's HL, LH, HH.
    step_index: u32,
    rect: Rect,
    block_x: u5,
    block_y: u5,
    blocks_first_x: u32,
    blocks_first_y: u32,
    blocks_across: u32,
    blocks_down: u32,
    blocks_first: u32,
    plane_x: u32,
    plane_y: u32,

    /// Block `x`, `y` of the grid's rectangle, inside the band.
    pub fn block_rect(band: *const Band, x: u32, y: u32) Rect {
        assert(x < band.blocks_across);
        assert(y < band.blocks_down);
        const gx = band.blocks_first_x + x;
        const gy = band.blocks_first_y + y;
        const rect: Rect = .{
            .x0 = @max(band.rect.x0, @as(u32, @intCast(@as(u64, gx) << band.block_x))),
            .y0 = @max(band.rect.y0, @as(u32, @intCast(@as(u64, gy) << band.block_y))),
            .x1 = @intCast(@min(band.rect.x1, @as(u64, gx + 1) << band.block_x)),
            .y1 = @intCast(@min(band.rect.y1, @as(u64, gy + 1) << band.block_y)),
        };
        assert(rect.x0 < rect.x1);
        assert(rect.y0 < rect.y1);
        return rect;
    }
};

/// A precinct: where it is, the next layer of its packets to read, and its tag trees'
/// first node.
pub const Slot = struct {
    component: u16,
    resolution: u8,
    next_layer: u16,
    across: u32,
    down: u32,
    nodes_first: u32,
};

/// A code-block's state across its packets (B.10): included yet, its zero bit-planes,
/// Lblock, its passes so far, and its data's pieces.
pub const BlockState = struct {
    included: bool,
    zero_planes: u8,
    lblock: u8,
    passes: u8,
    first_piece: u32,
    last_piece: u32,
};

/// A piece of a code-block's data: where it is in the tile's data, how long, the next
/// piece of the same block, its block, and its codeword segment.
pub const Piece = struct { offset: u32, length: u32, next: u32, block: u32, segment: u8 };

/// A tag tree's node (B.10.2): the least its value can be, and whether that's its value.
pub const Node = struct { low: u16, known: bool };

/// How much of each a tile has: counted before its room is made.
pub const Counts = struct {
    resolutions: u64 = 0,
    slots: u64 = 0,
    blocks: u64 = 0,
    nodes: u64 = 0,
    /// The blocks whose data is kept.
    kept_blocks: u64 = 0,
};

/// A tile's components divided down to their code-blocks.
pub const Geometry = struct {
    rect: Rect,
    components: []TileComponent,
    slots: []Slot,
    states: []BlockState,
    nodes: []Node,
};

/// The tile-component of component `component` of a tile `rect` (B.3, B-12).
pub fn component_rect(rect: Rect, component: codestream.Component) Rect {
    assert(component.dx > 0);
    assert(component.dy > 0);
    return .{
        .x0 = ceil_div(rect.x0, component.dx),
        .y0 = ceil_div(rect.y0, component.dy),
        .x1 = ceil_div(rect.x1, component.dx),
        .y1 = ceil_div(rect.y1, component.dy),
    };
}

fn ceil_div(value: u32, divisor: u32) u32 {
    assert(divisor > 0);
    return @intCast((@as(u64, value) + divisor - 1) / divisor);
}

fn ceil_shift(value: u32, shift: u32) u32 {
    assert(shift < 64);
    const one: u64 = 1;
    return @intCast((@as(u64, value) + (one << @intCast(shift)) - 1) >> @intCast(shift));
}

/// Resolution `r` of a tile-component `rect` coded as `coding` (B.5, B-14), its precincts
/// (B.6) and subbands (B.5, B-15, as halves of the resolution's samples) with their
/// code-blocks (B.7); its slots and blocks counted from `slots_first` and
/// `blocks_first`.
pub fn resolution_of(
    rect: Rect,
    coding: *const codestream.Coding,
    r: u32,
    slots_first: u32,
    blocks_first: u32,
) Resolution {
    assert(r <= coding.levels);
    const down = coding.levels - r;
    const area: Rect = .{
        .x0 = ceil_shift(rect.x0, down),
        .y0 = ceil_shift(rect.y0, down),
        .x1 = ceil_shift(rect.x1, down),
        .y1 = ceil_shift(rect.y1, down),
    };
    const precinct = coding.precincts[r];
    var resolution: Resolution = .{
        .rect = area,
        .precinct_x = precinct.x,
        .precinct_y = precinct.y,
        .precinct_first_x = area.x0 >> precinct.x,
        .precinct_first_y = area.y0 >> precinct.y,
        .precincts_across = grid_count(area.x0, area.x1, precinct.x),
        .precincts_down = grid_count(area.y0, area.y1, precinct.y),
        .slots_first = slots_first,
        .bands = undefined,
        .band_count = if (r == 0) 1 else 3,
    };
    if (resolution.precincts_across == 0 or resolution.precincts_down == 0) {
        resolution.precincts_across = 0;
        resolution.precincts_down = 0;
    }
    var first = blocks_first;
    for (resolution.bands[0..resolution.band_count], 0..) |*band, index| {
        band.* = band_of(&resolution, coding, r, @intCast(index), first);
        first += band.blocks_across * band.blocks_down;
    }
    assert(resolution.band_count >= 1);
    return resolution;
}

/// How many cells of 2^`exponent` from 0 the span `first` to `end` touches.
fn grid_count(first: u32, end: u32, exponent: u32) u32 {
    if (end <= first) return 0;
    const count = ceil_shift(end, exponent) - (first >> @intCast(exponent));
    assert(count > 0);
    return count;
}

/// Subband `index` of resolution `r`: LL alone at the lowest, else HL, LH and HH, each
/// half of the resolution's samples across or down, low-pass rounded up and high-pass
/// down (B.5), placed in the plane right of and below the level below.
fn band_of(
    resolution: *const Resolution,
    coding: *const codestream.Coding,
    r: u32,
    index: u32,
    blocks_first: u32,
) Band {
    assert(index < resolution.band_count);
    const area = resolution.rect;
    const orientation: blocks.Orientation = if (r == 0) .ll else switch (index) {
        0 => .hl,
        1 => .lh,
        else => .hh,
    };
    const high_x = orientation == .hl or orientation == .hh;
    const high_y = orientation == .lh or orientation == .hh;
    const rect: Rect = if (r == 0) area else .{
        .x0 = half(area.x0, high_x),
        .y0 = half(area.y0, high_y),
        .x1 = half(area.x1, high_x),
        .y1 = half(area.y1, high_y),
    };
    // A precinct halves into each subband past the lowest resolution (B.7)
    const inside: u32 = if (r == 0) 0 else 1;
    const block_x: u5 = @intCast(@min(coding.block_x, resolution.precinct_x - inside));
    const block_y: u5 = @intCast(@min(coding.block_y, resolution.precinct_y - inside));
    var band: Band = .{
        .orientation = orientation,
        .step_index = if (r == 0) 0 else 3 * (r - 1) + 1 + index,
        .rect = rect,
        .block_x = block_x,
        .block_y = block_y,
        .blocks_first_x = rect.x0 >> block_x,
        .blocks_first_y = rect.y0 >> block_y,
        .blocks_across = grid_count(rect.x0, rect.x1, block_x),
        .blocks_down = grid_count(rect.y0, rect.y1, block_y),
        .blocks_first = blocks_first,
        .plane_x = if (high_x) half(area.x1, false) - half(area.x0, false) else 0,
        .plane_y = if (high_y) half(area.y1, false) - half(area.y0, false) else 0,
    };
    if (band.blocks_across == 0 or band.blocks_down == 0) {
        band.blocks_across = 0;
        band.blocks_down = 0;
    }
    assert(band.step_index < codestream.bands_max);
    return band;
}

/// Half a coordinate: rounded up for the low-pass samples, down for the high-pass.
fn half(value: u32, high: bool) u32 {
    return if (high) value / 2 else value / 2 + value % 2;
}

/// The blocks of band `band` in precinct `across`, `down` of `resolution`: their
/// rectangle in the band's grid of blocks, from its first.
pub fn precinct_blocks(
    resolution: *const Resolution,
    band: *const Band,
    r: u32,
    across: u32,
    down: u32,
) Rect {
    assert(across < resolution.precincts_across);
    assert(down < resolution.precincts_down);
    const inside: u5 = if (r == 0) 0 else 1;
    const exponent_x = resolution.precinct_x - inside;
    const exponent_y = resolution.precinct_y - inside;
    const px: u64 = resolution.precinct_first_x + across;
    const py: u64 = resolution.precinct_first_y + down;
    const x0 = @max(band.rect.x0, px << exponent_x);
    const y0 = @max(band.rect.y0, py << exponent_y);
    const x1 = @min(band.rect.x1, (px + 1) << exponent_x);
    const y1 = @min(band.rect.y1, (py + 1) << exponent_y);
    if (x0 >= x1 or y0 >= y1 or band.blocks_across == 0) {
        return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
    }
    const rect: Rect = .{
        .x0 = @as(u32, @intCast(x0 >> band.block_x)) - band.blocks_first_x,
        .y0 = @as(u32, @intCast(y0 >> band.block_y)) - band.blocks_first_y,
        .x1 = ceil_shift(@intCast(x1), band.block_x) - band.blocks_first_x,
        .y1 = ceil_shift(@intCast(y1), band.block_y) - band.blocks_first_y,
    };
    assert(rect.x1 <= band.blocks_across);
    assert(rect.y1 <= band.blocks_down);
    return rect;
}

/// The nodes of a tag tree over `across` by `down` leaves (B.10.2): each level's, a
/// node for each two by two below, up to the root.
pub fn tree_nodes(across: u32, down: u32) u32 {
    if (across == 0 or down == 0) return 0;
    var nodes: u64 = 0;
    var w: u64 = across;
    var h: u64 = down;
    // Each level halves both sides: 64 of them reach one node from any size
    for (0..64) |_| {
        nodes += w * h;
        if (w == 1 and h == 1) break;
        w = (w + 1) / 2;
        h = (h + 1) / 2;
    } else unreachable;
    assert(nodes >= @as(u64, across) * down);
    // Each level above the leaves a quarter of the one below, and a row and a column
    assert(nodes <= 2 * @as(u64, across) * down + 2 * (@as(u64, across) + down) + 64);
    return @intCast(nodes);
}

/// The tag tree nodes a precinct's bands take: an inclusion tree and a zero bit-plane
/// tree for each band (B.10.2).
fn precinct_nodes(resolution: *const Resolution, r: u32, across: u32, down: u32) u64 {
    assert(resolution.band_count <= 3);
    var nodes: u64 = 0;
    for (resolution.bands[0..resolution.band_count]) |*band| {
        const rect = precinct_blocks(resolution, band, r, across, down);
        nodes += 2 * @as(u64, tree_nodes(rect.x1 - rect.x0, rect.y1 - rect.y0));
    }
    assert(nodes % 2 == 0);
    return nodes;
}

/// Which of a tile's code-blocks keep their data: the components `wanted`, to `reduce`
/// levels short of whole (fewer for a component of fewer levels).
pub const Shape = struct {
    wanted: []const u16,
    reduce: u32,

    fn wants(shape: Shape, component: u32) bool {
        assert(shape.wanted.len <= codestream.kept_max);
        return std.mem.indexOfScalar(u16, shape.wanted, @intCast(component)) != null;
    }
};

/// How much of each a tile of `rect` takes, kept as `shape` says. The counts grow with
/// the tile's precincts and blocks: past `units_max` of them in all, it's refused before
/// any's counted further.
pub fn measure(
    rect: Rect,
    size: *const codestream.Size,
    params: *const codestream.Params,
    shape: Shape,
) error{BadJpx}!Counts {
    assert(size.components.len == params.codings.len);
    assert(shape.wanted.len <= codestream.kept_max);
    var counts: Counts = .{};
    for (size.components, params.codings, 0..) |component, *coding, c| {
        const tile_component = component_rect(rect, component);
        const kept_resolutions = kept_of(coding, shape.wants(@intCast(c)), shape.reduce);
        counts.resolutions += @as(u64, coding.levels) + 1;
        for (0..@as(u32, coding.levels) + 1) |r| {
            const resolution = resolution_of(tile_component, coding, @intCast(r), 0, 0);
            measure_resolution(&resolution, @intCast(r), r < kept_resolutions, &counts);
            if (counts.slots + counts.blocks > units_max) return error.BadJpx;
        }
    }
    assert(counts.kept_blocks <= counts.blocks);
    return counts;
}

/// Resolution `r`'s precincts, blocks and tag trees' nodes added to `counts`, its
/// blocks to the kept ones' when it's `kept`.
fn measure_resolution(resolution: *const Resolution, r: u32, kept: bool, counts: *Counts) void {
    assert(resolution.band_count >= 1);
    const blocks_before = counts.blocks;
    counts.slots += @as(u64, resolution.precincts_across) * resolution.precincts_down;
    for (resolution.bands[0..resolution.band_count]) |band| {
        counts.blocks += @as(u64, band.blocks_across) * band.blocks_down;
    }
    if (kept) counts.kept_blocks += counts.blocks - blocks_before;
    for (0..resolution.precincts_down) |down| {
        for (0..resolution.precincts_across) |across| {
            counts.nodes += precinct_nodes(resolution, r, @intCast(across), @intCast(down));
        }
    }
    assert(counts.kept_blocks <= counts.blocks);
}

/// The most precincts and code-blocks a tile has: more than a workspace could hold the
/// state of, so counting further is never worth it.
const units_max = 1 << 26;

/// The resolutions of a component decoded: none for one the gray isn't made of, else
/// all but `reduce`, at least its lowest.
pub fn kept_of(coding: *const codestream.Coding, kept: bool, reduce: u32) u32 {
    if (!kept) return 0;
    const all = @as(u32, coding.levels) + 1;
    const resolutions = all - @min(reduce, coding.levels);
    assert(resolutions >= 1);
    assert(resolutions <= all);
    return resolutions;
}

/// The bytes a tile's geometry takes in its room, as `build` makes it.
pub fn room_bytes(counts: *const Counts, components: u32) u64 {
    return @as(u64, components) * @sizeOf(TileComponent) +
        counts.resolutions * @sizeOf(Resolution) + counts.slots * @sizeOf(Slot) +
        counts.blocks * @sizeOf(BlockState) + counts.nodes * @sizeOf(Node);
}

/// The tile's geometry built in `room`, kept as `shape` says, as `counts` measured it.
pub fn build(
    room: Allocator,
    rect: Rect,
    size: *const codestream.Size,
    params: *const codestream.Params,
    shape: Shape,
    counts: *const Counts,
) error{OutOfMemory}!Geometry {
    const geometry: Geometry = .{
        .rect = rect,
        .components = try room.alloc(TileComponent, size.components.len),
        .slots = try room.alloc(Slot, @intCast(counts.slots)),
        .states = try room.alloc(BlockState, @intCast(counts.blocks)),
        .nodes = try room.alloc(Node, @intCast(counts.nodes)),
    };
    const resolutions = try room.alloc(Resolution, @intCast(counts.resolutions));
    var made: Counts = .{};
    const codings = params.codings;
    for (geometry.components, size.components, codings, 0..) |*tc, component, *coding, c| {
        const all = @as(u32, coding.levels) + 1;
        tc.* = .{
            .rect = component_rect(rect, component),
            .dx = component.dx,
            .dy = component.dy,
            .coding = coding,
            .resolutions = resolutions[@intCast(made.resolutions)..][0..all],
            .kept = kept_of(coding, shape.wants(@intCast(c)), shape.reduce),
        };
        made.resolutions += all;
        for (tc.resolutions, 0..) |*resolution, r| {
            const slots_first: u32 = @intCast(made.slots);
            const blocks_first: u32 = @intCast(made.blocks);
            resolution.* = resolution_of(tc.rect, coding, @intCast(r), slots_first, blocks_first);
            for (resolution.bands[0..resolution.band_count]) |band| {
                made.blocks += @as(u64, band.blocks_across) * band.blocks_down;
            }
            make_slots(&geometry, resolution, .{ .c = @intCast(c), .r = @intCast(r) }, &made);
        }
    }
    @memset(geometry.states, .{
        .included = false,
        .zero_planes = 0,
        .lblock = lblock_first,
        .passes = 0,
        .first_piece = none,
        .last_piece = none,
    });
    @memset(geometry.nodes, .{ .low = 0, .known = false });
    assert(made.slots == counts.slots);
    assert(made.nodes == counts.nodes);
    return geometry;
}

/// A resolution of a component: their indices.
const Place = struct { c: u16, r: u8 };

/// The slots of a resolution's precincts, in their order (B.6), each with its trees'
/// first node.
fn make_slots(
    geometry: *const Geometry,
    resolution: *const Resolution,
    place: Place,
    made: *Counts,
) void {
    assert(resolution.slots_first == made.slots);
    const r = place.r;
    for (0..resolution.precincts_down) |down| {
        for (0..resolution.precincts_across) |across| {
            geometry.slots[@intCast(made.slots)] = .{
                .component = place.c,
                .resolution = r,
                .next_layer = 0,
                .across = @intCast(across),
                .down = @intCast(down),
                .nodes_first = @intCast(made.nodes),
            };
            made.slots += 1;
            made.nodes += precinct_nodes(resolution, r, @intCast(across), @intCast(down));
        }
    }
    assert(made.slots <= geometry.slots.len);
}

// Packet headers (B.10).

/// A packet header's bits (B.10.1): from each byte's most significant, seven of the byte
/// after 0xff, whose first is a stuffed 0.
const Bits = struct {
    bytes: []const u8,
    at: u32,
    current: u8 = 0,
    left: u4 = 0,

    fn bit(bits: *Bits) error{Truncated}!u1 {
        assert(bits.left <= 8);
        if (bits.left == 0) {
            if (bits.at >= bits.bytes.len) return error.Truncated;
            const stuffed = bits.current == 0xff;
            bits.current = bits.bytes[bits.at];
            bits.at += 1;
            bits.left = if (stuffed) 7 else 8;
        }
        bits.left -= 1;
        assert(bits.left < 8);
        return @intCast((bits.current >> @intCast(bits.left)) & 1);
    }

    fn int(bits: *Bits, count_bits: u32) error{Truncated}!u32 {
        assert(count_bits <= 32);
        var value: u64 = 0;
        for (0..count_bits) |_| value = value << 1 | try bits.bit();
        return @intCast(value);
    }

    /// The header's end: the rest of its byte, and the byte after a 0xff, whose bits
    /// are the stuffing's (B.10.1).
    fn finish(bits: *Bits) u32 {
        bits.left = 0;
        if (bits.current == 0xff and bits.at < bits.bytes.len) bits.at += 1;
        bits.current = 0;
        assert(bits.at <= bits.bytes.len);
        return bits.at;
    }
};

/// A tag tree's leaf: the tree's leaves across and down, and the leaf's place.
const Leaf = struct { across: u32, down: u32, x: u32, y: u32 };

/// Decodes a tag tree's leaf, its nodes from `nodes`, as far as `threshold` (B.10.2):
/// whether its value is below it, each node's least value raised from its parent's
/// down the path.
fn tag_tree(bits: *Bits, nodes: []Node, leaf: *const Leaf, threshold: u32) error{Truncated}!bool {
    const across = leaf.across;
    const down = leaf.down;
    const x = leaf.x;
    const y = leaf.y;
    assert(x < across);
    assert(y < down);
    // Each level's first node and width, leaves first
    var firsts: [33]u32 = undefined;
    var widths: [33]u32 = undefined;
    var levels: u32 = 0;
    var w = across;
    var h = down;
    var first: u32 = 0;
    for (0..firsts.len) |_| {
        firsts[levels] = first;
        widths[levels] = w;
        levels += 1;
        first += w * h;
        if (w == 1 and h == 1) break;
        w = (w + 1) / 2;
        h = (h + 1) / 2;
    } else unreachable; // A side of 2^32 halves to one in 32 levels
    var low: u16 = 0;
    var level = levels;
    while (level > 0) {
        level -= 1;
        const shift: u5 = @intCast(level);
        const node = &nodes[firsts[level] + (y >> shift) * widths[level] + (x >> shift)];
        node.low = @max(node.low, low);
        while (!node.known and node.low < threshold) {
            if (try bits.bit() == 1) node.known = true else node.low += 1;
        }
        low = node.low;
    }
    const found = nodes[y * across + x];
    return found.known and found.low < threshold;
}

/// The number of coding passes (B.10.6, table B.4).
// Assertions: it only reads the file's own bits
fn read_passes(bits: *Bits) error{Truncated}!u32 {
    if (try bits.bit() == 0) return 1;
    if (try bits.bit() == 0) return 2;
    const two = try bits.int(2);
    if (two != 3) return 3 + two;
    const five = try bits.int(5);
    if (five != 31) return 6 + five;
    return 37 + try bits.int(7);
}

/// The packets of one tile read: its geometry, where its headers and data are, and
/// where its kept blocks' pieces go.
pub const Packets = struct {
    geometry: *Geometry,
    params: *const codestream.Params,
    /// The tile's data, its tile-parts' joined.
    data: []const u8,
    body_at: u32 = 0,
    /// Its packed packet headers (A.7.4, A.7.5), or null for headers in its data.
    packed_headers: ?[]const u8,
    header_at: u32 = 0,
    pieces: []Piece,
    pieces_count: u32 = 0,
    /// Visits left to the tile's progression (`visits_per_unit`).
    visits_left: u64,
    /// The data or headers ran out, or were damaged: no packet after is read.
    ended: bool = false,

    /// The packet of `slot`'s precinct at its next layer: read, its kept blocks' data
    /// kept; the end marked when it can't be.
    fn read(packets: *Packets, slot: *Slot) void {
        assert(!packets.ended);
        packets.read_packet(slot) catch {
            packets.ended = true;
            return;
        };
        slot.next_layer += 1;
        assert(slot.next_layer > 0);
    }

    /// A visit of the progression to `slot`'s precinct at `layer`: its packet read when
    /// that's its next, each visit taken from the tile's.
    fn visit(packets: *Packets, slot: *Slot, layer: u32) void {
        assert(slot.next_layer <= packets.params.layers);
        if (packets.ended) return;
        if (packets.visits_left == 0) {
            packets.ended = true;
            return;
        }
        packets.visits_left -= 1;
        if (layer == slot.next_layer) packets.read(slot);
    }

    /// The packets of one layer of a volume, layer by layer (LRCP), or of its one
    /// resolution `only` (RLCP): resolution, component, precinct.
    fn layer_volume(packets: *Packets, volume: *const Volume, layer: u32, only: ?u32) void {
        assert(volume.component_end <= packets.geometry.components.len);
        assert(layer < volume.layer_end);
        const geometry = packets.geometry;
        const first = only orelse volume.resolution_first;
        const end = if (only) |r| r + 1 else volume.resolution_end;
        for (first..end) |r| {
            for (volume.component_first..volume.component_end) |c| {
                if (packets.ended) return;
                const tc = &geometry.components[c];
                if (r >= tc.resolutions.len) continue;
                const resolution = &tc.resolutions[r];
                const count = resolution.precincts_across * resolution.precincts_down;
                for (geometry.slots[resolution.slots_first..][0..count]) |*slot| {
                    packets.visit(slot, layer);
                }
            }
        }
    }

    /// The packets of a volume in a position order (RPCL, PCRL or CPRL): its precincts
    /// sorted by where they are on the reference grid (B.12.1.3), each one's layers in
    /// turn.
    fn position_volume(
        packets: *Packets,
        volume: *const Volume,
        order: codestream.Order,
        indices: []u32,
    ) void {
        assert(order != .lrcp);
        assert(order != .rlcp);
        assert(indices.len == packets.geometry.slots.len);
        for (indices, 0..) |*index, slot| index.* = @intCast(slot);
        const sorting: Sorting = .{ .geometry = packets.geometry, .order = order };
        std.sort.pdq(u32, indices, &sorting, Sorting.less);
        for (indices) |index| {
            const slot = &packets.geometry.slots[index];
            if (!volume.holds(slot)) continue;
            for (slot.next_layer..@max(slot.next_layer, volume.layer_end)) |layer| {
                packets.visit(slot, @intCast(layer));
            }
            if (packets.ended) return;
        }
    }

    /// A packet (B.9): SOP passed, its header read, EPH passed, and its body's pieces
    /// placed.
    fn read_packet(packets: *Packets, slot: *Slot) error{ Truncated, Damaged }!void {
        assert(!packets.ended);
        assert(slot.next_layer < packets.params.layers);
        const params = packets.params;
        if (params.sop) packets.pass_marker(codestream.marker.sop, 6, .body);
        const headers = packets.packed_headers orelse packets.data;
        const start = if (packets.packed_headers == null) packets.body_at else packets.header_at;
        var bits: Bits = .{ .bytes = headers, .at = start };
        const first_piece = packets.pieces_count;
        var body_bytes: u64 = 0;
        packets.read_header(slot, &bits, &body_bytes) catch |err| {
            packets.pieces_count = first_piece; // A header cut short adds no piece
            return err;
        };
        const end = bits.finish();
        if (packets.packed_headers == null) packets.body_at = end else packets.header_at = end;
        if (params.eph) {
            const stream: Stream = if (packets.packed_headers == null) .body else .header;
            packets.pass_marker(codestream.marker.eph, 2, stream);
        }
        try packets.place_pieces(first_piece, body_bytes);
        assert(packets.body_at <= packets.data.len);
    }

    /// A packet header's code-blocks (B.10), band by band: the bytes their data takes
    /// in the body added to `body_bytes`.
    fn read_header(
        packets: *Packets,
        slot: *const Slot,
        bits: *Bits,
        body_bytes: *u64,
    ) error{ Truncated, Damaged }!void {
        assert(slot.component < packets.geometry.components.len);
        // A packet of no code-blocks is its first bit's 0 alone (B.10.3)
        if (try bits.bit() == 0) return;
        const tc = &packets.geometry.components[slot.component];
        const resolution = &tc.resolutions[slot.resolution];
        var nodes = slot.nodes_first;
        const block: Block = .{ .style = tc.coding.style, .kept = slot.resolution < tc.kept };
        for (resolution.bands[0..resolution.band_count]) |*band| {
            const rect = precinct_blocks(resolution, band, slot.resolution, slot.across, slot.down);
            const leaves = tree_nodes(rect.x1 - rect.x0, rect.y1 - rect.y0);
            const trees: Trees = .{
                .inclusion = packets.geometry.nodes[nodes..][0..leaves],
                .zero = packets.geometry.nodes[nodes + leaves ..][0..leaves],
                .rect = rect,
            };
            nodes += 2 * leaves;
            try packets.read_band(bits, band, &trees, slot.next_layer, block, body_bytes);
        }
        assert(nodes <= packets.geometry.nodes.len);
    }

    /// The pieces this packet added put at their place in its body, after its header,
    /// held to the data there is, and each put at the end of its block's list; and the
    /// body passed. Only a packet whose header was read whole gets here: one cut short
    /// leaves its pieces out of every list, as the count of them goes back.
    fn place_pieces(packets: *Packets, first_piece: u32, body_bytes: u64) error{Truncated}!void {
        assert(first_piece <= packets.pieces_count);
        const body = packets.body_at;
        for (packets.pieces[first_piece..packets.pieces_count], first_piece..) |*piece, at| {
            const offset = @as(u64, body) + piece.offset;
            const end = @min(offset + piece.length, packets.data.len);
            piece.offset = @intCast(@min(offset, packets.data.len));
            piece.length = @intCast(end - piece.offset);
            const state = &packets.geometry.states[piece.block];
            if (state.last_piece == none) {
                state.first_piece = @intCast(at);
            } else {
                packets.pieces[state.last_piece].next = @intCast(at);
            }
            state.last_piece = @intCast(at);
        }
        const after = @as(u64, body) + body_bytes;
        if (after > packets.data.len) {
            packets.body_at = @intCast(packets.data.len);
            return error.Truncated;
        }
        packets.body_at = @intCast(after);
    }

    /// Passes a marker of `length` bytes at the stream's place when it's there (SOP's
    /// before a packet, B.10.8 and A.8.1; EPH's after its header, A.8.2).
    fn pass_marker(packets: *Packets, code: u16, length: u32, stream: Stream) void {
        assert(length >= 2); // A marker's own two bytes at least
        const bytes = if (stream == .body) packets.data else packets.packed_headers.?;
        const at = if (stream == .body) &packets.body_at else &packets.header_at;
        if (@as(u64, at.*) + length > bytes.len) return;
        if (std.mem.readInt(u16, bytes[at.*..][0..2], .big) != code) return;
        at.* += length;
        assert(at.* <= bytes.len);
    }

    /// A band's code-blocks in the precinct, in raster order (B.10): each one's
    /// inclusion, zero bit-planes when first included, passes, Lblock and segment
    /// lengths; the bytes its data takes in the body.
    fn read_band(
        packets: *Packets,
        bits: *Bits,
        band: *const Band,
        trees: *const Trees,
        layer: u16,
        block: Block,
        body_bytes: *u64,
    ) error{ Truncated, Damaged }!void {
        assert(trees.rect.x1 <= band.blocks_across);
        assert(trees.rect.y1 <= band.blocks_down);
        const rect = trees.rect;
        for (rect.y0..rect.y1) |y_index| {
            for (rect.x0..rect.x1) |x_index| {
                const x: u32 = @intCast(x_index);
                const y: u32 = @intCast(y_index);
                const index = band.blocks_first + y * band.blocks_across + x;
                const state = &packets.geometry.states[index];
                const leaf_x = x - rect.x0;
                const leaf_y = y - rect.y0;
                const across = rect.x1 - rect.x0;
                const down = rect.y1 - rect.y0;
                const leaf: Leaf = .{ .across = across, .down = down, .x = leaf_x, .y = leaf_y };
                const included = if (state.included)
                    try bits.bit() == 1
                else
                    try tag_tree(bits, trees.inclusion, &leaf, @as(u32, layer) + 1);
                if (!included) continue;
                if (!state.included) {
                    // Its zero bit-planes, known in full: never more than a block has
                    const zero_known = try tag_tree(bits, trees.zero, &leaf, blocks.planes_max + 1);
                    if (!zero_known) return error.Damaged;
                    state.zero_planes = @intCast(trees.zero[leaf_y * across + leaf_x].low);
                    state.included = true;
                }
                try packets.read_block(bits, index, block, body_bytes);
            }
        }
    }

    /// One included block's passes, Lblock and segment lengths (B.10.6, B.10.7): a
    /// piece for each segment it adds to when it's kept. The bytes they take.
    fn read_block(
        packets: *Packets,
        bits: *Bits,
        index: u32,
        block: Block,
        body_bytes: *u64,
    ) error{ Truncated, Damaged }!void {
        assert(index < packets.geometry.states.len);
        const state = &packets.geometry.states[index];
        const passes = try read_passes(bits);
        for (0..lblock_max) |_| {
            if (try bits.bit() == 0) break;
            state.lblock += 1;
        } else return error.Damaged;
        if (state.lblock > lblock_max) return error.Damaged;
        if (@as(u32, state.passes) + passes > blocks.passes_max) return error.Damaged;
        const style = block.style;
        var pass: u32 = state.passes;
        const end = pass + passes;
        // Each segment takes at least one of the passes
        for (0..passes) |_| {
            if (pass >= end) break;
            const segment_end = @min(blocks.segment_end(style, pass), end);
            const in_segment = segment_end - pass;
            const length_bits = state.lblock + std.math.log2_int(u32, in_segment);
            if (length_bits > lblock_max) return error.Damaged;
            const length = try bits.int(length_bits);
            if (block.kept and length > 0) {
                try packets.add_piece(index, segment_of(style, pass), body_bytes.*, length);
            }
            body_bytes.* += length;
            pass = segment_end;
        }
        state.passes = @intCast(end);
        assert(state.included);
    }

    /// Block `block`'s piece: `length` bytes of segment `segment` at `offset` in the
    /// packet's body, put in its list once the packet's header is read whole
    /// (`place_pieces`).
    fn add_piece(
        packets: *Packets,
        block: u32,
        segment: u32,
        offset: u64,
        length: u32,
    ) error{Damaged}!void {
        assert(length > 0);
        assert(block < packets.geometry.states.len);
        if (packets.pieces_count >= packets.pieces.len) return error.Damaged;
        if (offset > std.math.maxInt(u32)) return error.Damaged;
        packets.pieces[packets.pieces_count] = .{
            .offset = @intCast(offset),
            .length = length,
            .next = none,
            .block = block,
            .segment = @intCast(segment),
        };
        packets.pieces_count += 1;
        assert(packets.pieces_count <= packets.pieces.len);
    }
};

/// Where packet headers are read from: the tile's data, or its packed headers.
const Stream = enum { body, header };

/// A precinct band's two tag trees, and its blocks' rectangle in the band's grid.
const Trees = struct { inclusion: []Node, zero: []Node, rect: Rect };

/// What a packet's blocks share: their component's code-block style, and whether their
/// data is kept.
const Block = struct { style: blocks.Style, kept: bool };

// The progression (B.12).

/// Every packet of the tile, in its progression order or its changes' (A.6.6), until
/// its data ends; `order` room for the precincts' order, as many as its slots.
pub fn read_all(packets: *Packets, order: []u32) void {
    const geometry = packets.geometry;
    const params = packets.params;
    assert(order.len == geometry.slots.len);
    const whole = [1]codestream.Change{.{
        .resolution_first = 0,
        .component_first = 0,
        .layer_end = params.layers,
        .resolution_end = codestream.levels_max + 1,
        .component_end = @intCast(geometry.components.len),
        .order = params.order,
    }};
    const changes = if (params.changes.len > 0) params.changes else &whole;
    for (changes) |*change| {
        if (packets.ended) break;
        const volume: Volume = .of(change, params.layers, @intCast(geometry.components.len));
        switch (change.order) {
            .lrcp => for (0..volume.layer_end) |layer| {
                packets.layer_volume(&volume, @intCast(layer), null);
            },
            .rlcp => for (volume.resolution_first..volume.resolution_end) |r| {
                for (0..volume.layer_end) |layer| {
                    packets.layer_volume(&volume, @intCast(layer), @intCast(r));
                }
            },
            .rpcl, .pcrl, .cprl => packets.position_volume(&volume, change.order, order),
        }
    }
    assert(packets.pieces_count <= packets.pieces.len);
}

/// The packets a change covers: resolutions, components and layers, each up to its end.
const Volume = struct {
    resolution_first: u32,
    resolution_end: u32,
    component_first: u32,
    component_end: u32,
    layer_end: u32,

    fn of(change: *const codestream.Change, layers: u32, components: u32) Volume {
        assert(components > 0);
        return .{
            .resolution_first = change.resolution_first,
            .resolution_end = @max(change.resolution_first, change.resolution_end),
            .component_first = @min(change.component_first, components),
            .component_end = @min(@max(change.component_first, change.component_end), components),
            .layer_end = @min(change.layer_end, layers),
        };
    }

    fn holds(volume: *const Volume, slot: *const Slot) bool {
        if (slot.component < volume.component_first or slot.component >= volume.component_end) {
            return false;
        }
        if (slot.resolution < volume.resolution_first) return false;
        return slot.resolution < volume.resolution_end;
    }
};

/// The codeword segment pass `pass` is in, counted from the block's first.
pub fn segment_of(style: blocks.Style, pass: u32) u32 {
    assert(pass < blocks.passes_max);
    var segment: u32 = 0;
    var end = blocks.segment_end(style, 0);
    for (0..blocks.passes_max) |_| {
        if (pass < end) break;
        segment += 1;
        end = blocks.segment_end(style, end);
    } else unreachable; // Each segment ends after its first pass
    assert(segment <= pass);
    return segment;
}

/// How precincts are put in a position order: by component, resolution and where each
/// is first met on the reference grid, its rows before its columns (B.12.1.3).
const Sorting = struct {
    geometry: *const Geometry,
    order: codestream.Order,

    fn less(sorting: *const Sorting, a: u32, b: u32) bool {
        assert(a < sorting.geometry.slots.len);
        assert(b < sorting.geometry.slots.len);
        const first = sorting.key(a);
        const second = sorting.key(b);
        for (first, second) |one, other| {
            if (one != other) return one < other;
        }
        return false;
    }

    /// The precinct's place in the order: RPCL's resolution, row, column, component;
    /// PCRL's row, column, component, resolution; CPRL's component, row, column,
    /// resolution.
    fn key(sorting: *const Sorting, index: u32) [4]u64 {
        assert(index < sorting.geometry.slots.len);
        const slot = &sorting.geometry.slots[index];
        const at = met_at(sorting.geometry, slot);
        return switch (sorting.order) {
            .rpcl => .{ slot.resolution, at[1], at[0], slot.component },
            .pcrl => .{ at[1], at[0], slot.component, slot.resolution },
            .cprl => .{ slot.component, at[1], at[0], slot.resolution },
            .lrcp, .rlcp => unreachable, // Layer orders read precincts in place
        };
    }
};

/// Where a precinct is first met by B.12.1.3's walk of the reference grid: its corner,
/// its resolution's samples scaled up by the levels above it and the component's
/// sampling, or the tile's corner for one starting before it.
fn met_at(geometry: *const Geometry, slot: *const Slot) [2]u64 {
    assert(slot.component < geometry.components.len);
    const tc = &geometry.components[slot.component];
    const resolution = &tc.resolutions[slot.resolution];
    assert(slot.across < resolution.precincts_across);
    const levels_above: u6 = @intCast(tc.coding.levels - slot.resolution);
    const px = @as(u64, resolution.precinct_first_x + slot.across) << resolution.precinct_x;
    const py = @as(u64, resolution.precinct_first_y + slot.down) << resolution.precinct_y;
    return .{
        @max(geometry.rect.x0, (px << levels_above) * tc.dx),
        @max(geometry.rect.y0, (py << levels_above) * tc.dy),
    };
}
