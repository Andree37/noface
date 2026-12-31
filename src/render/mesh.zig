//! A shading's mesh (ISO 32000-1, 8.7.4.5.5 to 8.7.4.5.8): free-form and lattice triangles,
//! and Coons and tensor-product patches cut into triangles, read from the shading's stream.
//! The value at a point is interpolated between the corners of the last triangle drawn that
//! holds it (Gouraud shading), found through a grid of cells over the mesh.
const std = @import("std");
const assert = std.debug.assert;
const Box = @import("../pdf/matrix.zig").Box;
const color = @import("color.zig");
const Bits = @import("../pdf/bits.zig").Bits;

/// The most triangles a mesh is read into: a patch mesh is cut coarser to keep to it, and a
/// triangle mesh past it is drawn as far as it reaches.
const triangles_max = 1 << 16;
/// The most cells along a side of the grid the triangles are found through.
const grid_side_max = 1 << 8;
/// The most entries the grid's cells list, a triangle counted once for each cell it
/// reaches: past it the grid is made coarser.
const entries_max = 4 * triangles_max;
/// A patch is cut into at most this many steps each way (8.7.4.5.7: a reader chooses).
const patch_steps_max = 32;
/// A patch is cut into cells about this many device pixels across, its curved edges
/// followed closely enough that no corner shows on an e-ink page.
const patch_step_px = 8;
/// How far outside a triangle, as a share of it, a point is still in it: so a point on
/// the edge two triangles share falls in one of them, leaving no gap between.
const edge_tolerance = 1e-4;
/// The most bits a coordinate, a component and a flag take (8.7.4.5.5, table 84).
const coordinate_bits = [_]u32{ 1, 2, 4, 8, 12, 16, 24, 32 };
const component_bits = [_]u32{ 1, 2, 4, 8, 12, 16 };
const flag_bits = [_]u32{ 2, 4, 8 };

/// The kinds of mesh (8.7.4.5.5 to 8.7.4.5.8): shading types 4 to 7.
pub const Kind = enum { free_form, lattice, coons, tensor };

/// How a mesh's stream is laid out: what each vertex holds and how many bits each
/// part takes, and how its numbers are decoded.
pub const Format = struct {
    kind: Kind,
    bits_coordinate: u32,
    bits_component: u32,
    bits_flag: u32,
    /// The ranges x, y and each component (or `t`) are decoded into, in turn.
    decode: [2 + color.components_max][2]f64,
    /// Components a vertex holds: its space's, or `t` alone for a function.
    components: u32,
    /// A lattice's vertices in each row.
    vertices_per_row: u32,

    /// Whether `bits` is a depth the format allows for its part (table 84).
    pub fn allows(bits: u32, part: enum { coordinate, component, flag }) bool {
        assert(bits >= 1);
        assert(bits <= @bitSizeOf(u32));
        const allowed: []const u32 = switch (part) {
            .coordinate => &coordinate_bits,
            .component => &component_bits,
            .flag => &flag_bits,
        };
        return std.mem.indexOfScalar(u32, allowed, bits) != null;
    }
};

/// What a vertex's components are kept as: `t` as it is, for the shading's function
/// to make a gray, or the gray they make in a space.
pub const Colouring = union(enum) { t, gray: color.Space };

/// A triangle of the mesh: its corners in shading space and the value at each.
const Triangle = struct { points: [3][2]f32, values: [3]f32 };

pub const Mesh = struct {
    triangles: []const Triangle,
    box: Box,
    grid: Grid,

    /// The triangles finding the value at `x`, `y` may test: those its own cell lists, however
    /// many a mesh crowds into it, none outside the mesh.
    pub fn listed_at(mesh: *const Mesh, x: f32, y: f32) u32 {
        const cell = mesh.grid.cell_of(mesh.box, x, y) orelse return 0;
        const listed = mesh.grid.starts[cell + 1] - mesh.grid.starts[cell];
        assert(listed <= mesh.grid.entries.len);
        return listed;
    }

    /// The value at `x`, `y` in shading space, of the last drawn of the triangles there: null
    /// outside every one.
    pub fn value_at(mesh: *const Mesh, x: f32, y: f32) ?f32 {
        assert(mesh.triangles.len > 0);
        assert(mesh.grid.starts.len == mesh.grid.side * mesh.grid.side + 1);
        const cell = mesh.grid.cell_of(mesh.box, x, y) orelse return null;
        const listed = mesh.grid.entries[mesh.grid.starts[cell]..mesh.grid.starts[cell + 1]];
        var untested = listed.len;
        while (untested > 0) {
            untested -= 1;
            const triangle = &mesh.triangles[listed[untested]];
            if (inside(triangle, x, y)) |value| return value;
        }
        return null;
    }
};

/// Twice the area of the triangle `a`, `b`, `c`, signed by which way round it goes.
fn twice_area(a: [2]f32, b: [2]f32, c: [2]f32) f32 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (c[0] - a[0]) * (b[1] - a[1]);
}

/// `x`, `y`'s value in `triangle`, interpolated between its corners: null outside it.
fn inside(triangle: *const Triangle, x: f32, y: f32) ?f32 {
    const p = triangle.points;
    const area = twice_area(p[0], p[1], p[2]);
    assert(area != 0);
    assert(std.math.isFinite(area));
    const at: [2]f32 = .{ x, y };
    const first = twice_area(at, p[1], p[2]) / area;
    const second = twice_area(p[0], at, p[2]) / area;
    const third = 1 - first - second;
    if (first < -edge_tolerance or second < -edge_tolerance or third < -edge_tolerance) {
        return null;
    }
    const v = triangle.values;
    return first * v[0] + second * v[1] + third * v[2];
}

/// The mesh `data` holds, laid out as `format` says, made in `work`, its patches cut for
/// `scale` device pixels to a unit of shading space. Null for one of no triangles.
pub fn read(
    work: std.mem.Allocator,
    data: []const u8,
    format: *const Format,
    colouring: Colouring,
    scale: f32,
) error{OutOfMemory}!?Mesh {
    assert(format.components >= 1);
    assert(format.components <= color.components_max);
    const reading: Reading = .{ .format = format, .colouring = colouring, .scale = scale };
    var counting: Collector = .{ .triangles = &.{} };
    const uncut = 1;
    reading.decode(data, uncut, &counting);
    if (counting.count == 0) return null;
    const across = counting.across();
    const wanted = counting.count * across * across;
    const made = try work.alloc(Triangle, @intCast(@min(wanted, triangles_max)));
    var collector: Collector = .{ .triangles = made };
    reading.decode(data, across, &collector);
    const triangles = made[0..@intCast(@min(collector.count, made.len))];
    if (triangles.len == 0) return null;
    const box = box_of(triangles);
    if (!(box.x1 > box.x0) or !(box.y1 > box.y0)) return null;
    const grid = try Grid.of(work, triangles, box);
    const cells = grid.side * grid.side;
    const mesh: Mesh = .{
        .triangles = triangles,
        .box = box,
        .grid = grid,
    };
    assert(cells > 0);
    return mesh;
}

/// The triangles a mesh's decoding gives, kept as far as there's room, and all counted.
const Collector = struct {
    triangles: []Triangle,
    count: u64 = 0,
    patches: u64 = 0,
    /// The most cells across any patch asks to be cut into at the size it's drawn.
    across_asked: u32 = 1,

    /// A patch asking to be cut into `asked` cells each way.
    fn patch(collector: *Collector, asked: u32) void {
        assert(asked >= 1);
        assert(asked <= patch_steps_max);
        collector.patches += 1;
        collector.across_asked = @max(collector.across_asked, asked);
    }

    /// The cells each way every patch is cut into, alike so the edges they share leave no
    /// gap: as many as any asks and the triangles' room holds, one for no patches.
    fn across(collector: *const Collector) u32 {
        assert(collector.across_asked >= 1);
        if (collector.patches == 0) return 1;
        const per_patch = triangles_max / (2 * collector.patches);
        const fits: u32 = @intFromFloat(@sqrt(@as(f64, @floatFromInt(per_patch))));
        const chosen = @max(1, @min(collector.across_asked, fits));
        assert(chosen <= patch_steps_max);
        return chosen;
    }

    /// A triangle of corners `a`, `b`, `c`; one of no area is none.
    fn add(collector: *Collector, a: Vertex, b: Vertex, c: Vertex) void {
        assert(collector.triangles.len <= triangles_max);
        const area = twice_area(.{ a.x, a.y }, .{ b.x, b.y }, .{ c.x, c.y });
        if (!(area != 0) or !std.math.isFinite(area)) return;
        if (collector.count < collector.triangles.len) {
            collector.triangles[@intCast(collector.count)] = .{
                .points = .{ .{ a.x, a.y }, .{ b.x, b.y }, .{ c.x, c.y } },
                .values = .{ a.value, b.value, c.value },
            };
        }
        collector.count += 1;
        assert(collector.count > 0);
    }
};

/// A vertex: its point in shading space and its value.
const Vertex = struct { x: f32, y: f32, value: f32 };

/// A mesh's stream read: its layout, how its components are kept, and how finely its
/// patches are cut.
const Reading = struct {
    format: *const Format,
    colouring: Colouring,
    scale: f32,

    /// The triangles of `data` handed to `collector`, each patch cut into `across` cells
    /// each way.
    fn decode(reading: *const Reading, data: []const u8, across: u32, collector: *Collector) void {
        assert(across >= 1);
        assert(across <= patch_steps_max);
        var bits: Bits = .{ .data = data };
        switch (reading.format.kind) {
            .free_form => reading.free_form(&bits, collector),
            .lattice => reading.lattice(&bits, collector),
            .coons, .tensor => reading.patches(&bits, across, collector),
        }
    }

    /// The vertex next in `bits`, its point then its colour: null past the end.
    fn vertex(reading: *const Reading, bits: *Bits) ?Vertex {
        const at = reading.point(bits) orelse return null;
        const value = reading.vertex_value(bits) orelse return null;
        return .{ .x = at[0], .y = at[1], .value = value };
    }

    /// Type 4 (8.7.4.5.5): each vertex with a flag, a 0 starting a triangle, a 1 or a 2 making
    /// one with two of the last's. A mesh is read as far as the first flag it may not have.
    fn free_form(reading: *const Reading, bits: *Bits, collector: *Collector) void {
        assert(reading.format.kind == .free_form);
        var corners: [3]Vertex = undefined;
        var held: u32 = 0;
        for (0..bits.data.len) |_| {
            const flag = bits.read_within(@intCast(reading.format.bits_flag)) orelse return;
            const next = reading.vertex(bits) orelse return;
            bits.align_byte();
            if (held < 3) {
                const starts_a_triangle = flag == 0;
                if (held == 0 and !starts_a_triangle) return;
                corners[held] = next;
                held += 1;
                if (held == 3) collector.add(corners[0], corners[1], corners[2]);
                continue;
            }
            switch (flag) {
                0 => {
                    corners[0] = next;
                    held = 1;
                    continue;
                },
                1 => corners = .{ corners[1], corners[2], next },
                2 => corners = .{ corners[0], corners[2], next },
                else => return,
            }
            collector.add(corners[0], corners[1], corners[2]);
        }
        assert(held <= 3);
    }

    /// Type 5 (8.7.4.5.6): rows of vertices, each pair of rows a strip of triangles.
    fn lattice(reading: *const Reading, bits: *Bits, collector: *Collector) void {
        assert(reading.format.kind == .lattice);
        const per_row = reading.format.vertices_per_row;
        assert(per_row >= 2);
        var rows: [2][]Vertex = undefined;
        var room: [2 * lattice_row_max]Vertex = undefined;
        rows[0] = room[0..per_row];
        rows[1] = room[lattice_row_max..][0..per_row];
        var row_count: u32 = 0;
        for (0..bits.data.len + 1) |_| {
            const row = rows[row_count % 2];
            for (row) |*slot| slot.* = reading.vertex(bits) orelse return;
            if (row_count > 0) {
                const above = rows[(row_count + 1) % 2];
                for (0..per_row - 1) |i| {
                    collector.add(above[i], above[i + 1], row[i]);
                    collector.add(above[i + 1], row[i + 1], row[i]);
                }
            }
            row_count += 1;
        }
    }

    /// Types 6 and 7 (8.7.4.5.7, 8.7.4.5.8): patches, each with a flag, cut into `across` by
    /// `across` cells of two triangles.
    fn patches(reading: *const Reading, bits: *Bits, across: u32, collector: *Collector) void {
        assert(across >= 1);
        assert(reading.format.kind == .coons or reading.format.kind == .tensor);
        var last: ?Patch = null;
        for (0..bits.data.len) |_| {
            const flag = bits.read_within(@intCast(reading.format.bits_flag)) orelse return;
            const made = reading.patch(bits, flag, last) orelse return;
            bits.align_byte();
            collector.patch(made.cells_across(reading.scale));
            made.cut(across, collector);
            last = made;
        }
    }

    /// A patch from `bits`, its own whole for a flag of 0, sharing side `flag` of `last` for 1
    /// to 3: null past the end, for another flag, or for one sharing with none.
    fn patch(reading: *const Reading, bits: *Bits, flag: u32, last: ?Patch) ?Patch {
        assert(reading.format.kind != .free_form);
        assert(reading.format.kind != .lattice);
        var made: Patch = undefined;
        var first_new: u32 = 0;
        var first_new_colour: u32 = 0;
        if (flag != 0) {
            if (flag > 3) return null;
            const shared = last orelse return null;
            for (0..4) |k| {
                const from = boundary[(3 * flag + k) % boundary.len];
                made.points[boundary[k][0]][boundary[k][1]] = shared.points[from[0]][from[1]];
            }
            made.values[0] = shared.values[flag];
            made.values[1] = shared.values[(flag + 1) % 4];
            first_new = 4;
            first_new_colour = 2;
        }
        for (boundary[first_new..]) |at| {
            made.points[at[0]][at[1]] = reading.point(bits) orelse return null;
        }
        if (reading.format.kind == .tensor) {
            for (interior) |at| made.points[at[0]][at[1]] = reading.point(bits) orelse return null;
        }
        for (made.values[first_new_colour..]) |*value| {
            value.* = (reading.vertex_value(bits) orelse return null);
        }
        if (reading.format.kind == .coons) made.coons_interior();
        return made;
    }

    /// A point next in `bits`, decoded: null past the end.
    fn point(reading: *const Reading, bits: *Bits) ?[2]f32 {
        const format = reading.format;
        const width: u6 = @intCast(format.bits_coordinate);
        const x = decoded(bits.read_within(width) orelse return null, format, 0);
        const y = decoded(bits.read_within(width) orelse return null, format, 1);
        return .{ @floatCast(x), @floatCast(y) };
    }

    /// A colour next in `bits`, kept as the mesh keeps them: null past the end.
    fn vertex_value(reading: *const Reading, bits: *Bits) ?f32 {
        const format = reading.format;
        assert(format.components >= 1);
        assert(format.components <= color.components_max);
        var components: [color.components_max]f64 = undefined;
        for (components[0..format.components], 0..) |*component, k| {
            const raw = bits.read_within(@intCast(format.bits_component)) orelse return null;
            component.* = decoded(raw, format, @intCast(2 + k));
        }
        const value: f64 = switch (reading.colouring) {
            .t => components[0],
            .gray => |space| gray: {
                const gray = color.of_numbers(space, components[0..format.components]);
                break :gray @floatFromInt(gray);
            },
        };
        return @floatCast(value);
    }
};

/// The most vertices a lattice's row holds.
pub const lattice_row_max = 1 << 10;

/// `raw`, a number of the stream, decoded into range `index` of the format's.
fn decoded(raw: u32, format: *const Format, index: u32) f64 {
    assert(index < 2 + format.components);
    const bits: u32 = if (index < 2) format.bits_coordinate else format.bits_component;
    const most: f64 = @floatFromInt((@as(u64, 1) << @intCast(bits)) - 1);
    const range = format.decode[index];
    const value = range[0] + @as(f64, @floatFromInt(raw)) / most * (range[1] - range[0]);
    assert(!std.math.isNan(value) or std.math.isNan(range[0]) or std.math.isNan(range[1]));
    return value;
}

/// A patch's twelve boundary points, in the order a stream gives them (8.7.4.5.7,
/// figure 47): up its first side, across its top, down and back along its bottom.
const boundary = [12][2]u2{
    .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, .{ 1, 3 }, .{ 2, 3 },
    .{ 3, 3 }, .{ 3, 2 }, .{ 3, 1 }, .{ 3, 0 }, .{ 2, 0 }, .{ 1, 0 },
};
/// A tensor patch's four inner points, in the order a stream gives them (8.7.4.5.8).
const interior = [4][2]u2{ .{ 1, 1 }, .{ 1, 2 }, .{ 2, 2 }, .{ 2, 1 } };

/// Where an inner point of a Coons patch, `at`, comes from (8.7.4.5.8).
const CoonsInner = struct {
    at: [2]u2,
    /// The corner nearest it.
    corner: [2]u2,
    /// The two boundary points beside that corner.
    beside: [2][2]u2,
    /// The two corners along the sides from that one.
    far: [2][2]u2,
    /// The two boundary points across the patch from those beside.
    across: [2][2]u2,
    /// The corner opposite the nearest.
    opposite: [2]u2,
};

/// Each of a Coons patch's inner points, by 8.7.4.5.8's formulas: p11, p12, p21, p22.
const coons_inner = [4]CoonsInner{
    .{
        .at = .{ 1, 1 },
        .corner = .{ 0, 0 },
        .beside = .{ .{ 0, 1 }, .{ 1, 0 } },
        .far = .{ .{ 0, 3 }, .{ 3, 0 } },
        .across = .{ .{ 3, 1 }, .{ 1, 3 } },
        .opposite = .{ 3, 3 },
    },
    .{
        .at = .{ 1, 2 },
        .corner = .{ 0, 3 },
        .beside = .{ .{ 0, 2 }, .{ 1, 3 } },
        .far = .{ .{ 0, 0 }, .{ 3, 3 } },
        .across = .{ .{ 3, 2 }, .{ 1, 0 } },
        .opposite = .{ 3, 0 },
    },
    .{
        .at = .{ 2, 1 },
        .corner = .{ 3, 0 },
        .beside = .{ .{ 3, 1 }, .{ 2, 0 } },
        .far = .{ .{ 3, 3 }, .{ 0, 0 } },
        .across = .{ .{ 0, 1 }, .{ 2, 3 } },
        .opposite = .{ 0, 3 },
    },
    .{
        .at = .{ 2, 2 },
        .corner = .{ 3, 3 },
        .beside = .{ .{ 3, 2 }, .{ 2, 3 } },
        .far = .{ .{ 3, 0 }, .{ 0, 3 } },
        .across = .{ .{ 0, 2 }, .{ 2, 0 } },
        .opposite = .{ 0, 0 },
    },
};

/// The weights of 8.7.4.5.8's formulas for those, over `coons_whole`: the corner's, each
/// beside's, each far corner's, each across's and the opposite corner's.
const coons_weights = [5]f32{ -4, 6, -2, 3, -1 };
const coons_whole = 9;

comptime {
    const weights = coons_weights;
    const weights_sum = weights[0] + 2 * weights[1] + 2 * weights[2] + 2 * weights[3] + weights[4];
    assert(weights_sum == coons_whole);
}

/// The sum of two points' coordinate `axis`.
fn sum_at(points: *const [4][4][2]f32, two: [2][2]u2, axis: u32) f32 {
    return points[two[0][0]][two[0][1]][axis] + points[two[1][0]][two[1][1]][axis];
}

/// A patch: its sixteen points of a tensor-product surface, and its corners' values,
/// in the order the stream gives them, at points 00, 03, 33 and 30.
const Patch = struct {
    points: [4][4][2]f32,
    values: [4]f32,

    /// A Coons patch's inner points, from its boundary (8.7.4.5.8: a Coons patch as a
    /// tensor-product one).
    fn coons_interior(patch: *Patch) void {
        for (coons_inner) |inner| {
            const p = &patch.points;
            for (0..2) |axis_index| {
                const axis: u32 = @intCast(axis_index);
                const corner = p[inner.corner[0]][inner.corner[1]][axis];
                const beside = sum_at(p, inner.beside, axis);
                const far = sum_at(p, inner.far, axis);
                const across = sum_at(p, inner.across, axis);
                const opposite = p[inner.opposite[0]][inner.opposite[1]][axis];
                p[inner.at[0]][inner.at[1]][axis] = (coons_weights[0] * corner +
                    coons_weights[1] * beside + coons_weights[2] * far +
                    coons_weights[3] * across + coons_weights[4] * opposite) / coons_whole;
            }
        }
    }

    /// The cells each way a patch is cut into: about one every `patch_step_px` pixels of its
    /// extent, `scale` pixels to a unit, and one for an extent that's no number.
    fn cells_across(patch: *const Patch, scale: f32) u32 {
        var low: [2]f32 = patch.points[0][0];
        var high: [2]f32 = patch.points[0][0];
        for (patch.points) |row| {
            for (row) |at_point| {
                low = .{ @min(low[0], at_point[0]), @min(low[1], at_point[1]) };
                high = .{ @max(high[0], at_point[0]), @max(high[1], at_point[1]) };
            }
        }
        const extent = @max(high[0] - low[0], high[1] - low[1]) * scale;
        const wanted = std.math.clamp(@ceil(extent / patch_step_px), 1, patch_steps_max);
        const count: u32 = if (std.math.isNan(wanted)) 1 else @intFromFloat(wanted);
        assert(count >= 1);
        assert(count <= patch_steps_max);
        return count;
    }

    /// The patch cut into `across` by `across` cells, each two triangles, its values
    /// between its corners'.
    fn cut(patch: *const Patch, across: u32, collector: *Collector) void {
        assert(across >= 1);
        assert(across <= patch_steps_max);
        var previous: [patch_steps_max + 1]Vertex = undefined;
        var current: [patch_steps_max + 1]Vertex = undefined;
        const count: f32 = @floatFromInt(across);
        for (0..across + 1) |i| {
            const u = @as(f32, @floatFromInt(i)) / count;
            for (0..across + 1) |j| {
                const v = @as(f32, @floatFromInt(j)) / count;
                current[j] = patch.at(u, v);
            }
            if (i > 0) {
                for (0..across) |j| {
                    collector.add(previous[j], previous[j + 1], current[j]);
                    collector.add(previous[j + 1], current[j + 1], current[j]);
                }
            }
            previous = current;
        }
    }

    /// The patch's point and value at `u`, `v`: the surface's sum of its points by
    /// Bernstein's cubics (8.7.4.5.8), the value between the corners'.
    fn at(patch: *const Patch, u: f32, v: f32) Vertex {
        assert(u >= 0);
        assert(v <= 1);
        const bu = bernstein(u);
        const bv = bernstein(v);
        var x: f32 = 0;
        var y: f32 = 0;
        for (0..4) |i| {
            for (0..4) |j| {
                const weight = bu[i] * bv[j];
                x += weight * patch.points[i][j][0];
                y += weight * patch.points[i][j][1];
            }
        }
        const at_00, const at_03, const at_33, const at_30 = patch.values;
        const value = (1 - u) * ((1 - v) * at_00 + v * at_03) + u * (v * at_33 + (1 - v) * at_30);
        return .{ .x = x, .y = y, .value = value };
    }
};

/// The four cubic Bernstein polynomials at `t`.
fn bernstein(t: f32) [4]f32 {
    const s = 1 - t;
    return .{ s * s * s, 3 * t * s * s, 3 * t * t * s, t * t * t };
}

/// The rectangle every triangle's corners lie in.
fn box_of(triangles: []const Triangle) Box {
    assert(triangles.len > 0);
    var box: Box = .{
        .x0 = triangles[0].points[0][0],
        .y0 = triangles[0].points[0][1],
        .x1 = triangles[0].points[0][0],
        .y1 = triangles[0].points[0][1],
    };
    for (triangles) |triangle| {
        for (triangle.points) |at| {
            box = .{
                .x0 = @min(box.x0, at[0]),
                .y0 = @min(box.y0, at[1]),
                .x1 = @max(box.x1, at[0]),
                .y1 = @max(box.y1, at[1]),
            };
        }
    }
    assert(box.x0 <= box.x1);
    return box;
}

/// The cells a mesh's box is cut into, `side` each way, and the triangles each lists:
/// cell `c`'s from `entries[starts[c]]` to `entries[starts[c + 1]]`, in the mesh's order.
const Grid = struct {
    side: u32,
    starts: []const u32,
    entries: []const u32,

    /// A grid for `triangles` over `box`, as fine as its entries allow.
    fn of(work: std.mem.Allocator, triangles: []const Triangle, box: Box) error{OutOfMemory}!Grid {
        assert(triangles.len <= triangles_max);
        assert(box.x1 > box.x0);
        const root: u32 = @intFromFloat(@ceil(@sqrt(@as(f32, @floatFromInt(triangles.len)))));
        var side: u32 = std.math.clamp(root, 1, grid_side_max);
        comptime assert(triangles_max <= entries_max);
        const total = for (0..@bitSizeOf(u32)) |_| {
            const count = entries_count(triangles, box, side);
            if (count <= entries_max) break count;
            assert(side > 1);
            side /= 2;
        } else unreachable;
        const cells = side * side;
        const starts = try work.alloc(u32, cells + 1);
        const entries = try work.alloc(u32, @intCast(total));
        @memset(starts, 0);
        const grid: Grid = .{ .side = side, .starts = starts, .entries = entries };
        for (triangles) |*triangle| {
            const reach = grid.reach_of(box, triangle);
            for (reach.y0..reach.y1 + 1) |cy| {
                for (reach.x0..reach.x1 + 1) |cx| starts[cy * side + cx + 1] += 1;
            }
        }
        for (1..cells + 1) |c| starts[c] += starts[c - 1];
        var filled = try work.alloc(u32, cells);
        @memcpy(filled, starts[0..cells]);
        for (triangles, 0..) |*triangle, index| {
            const reach = grid.reach_of(box, triangle);
            for (reach.y0..reach.y1 + 1) |cy| {
                for (reach.x0..reach.x1 + 1) |cx| {
                    entries[filled[cy * side + cx]] = @intCast(index);
                    filled[cy * side + cx] += 1;
                }
            }
        }
        assert(starts[cells] == total);
        return grid;
    }

    /// The cell holding `x`, `y`: null outside `box`.
    fn cell_of(grid: *const Grid, box: Box, x: f32, y: f32) ?u32 {
        if (!box.holds(x, y)) return null;
        const cx = column(box.x0, box.x1, x, grid.side);
        const cy = column(box.y0, box.y1, y, grid.side);
        assert(cx < grid.side);
        assert(cy < grid.side);
        return cy * grid.side + cx;
    }

    /// The cells a triangle's corners reach, each way from the first to the last.
    fn reach_of(grid: *const Grid, box: Box, triangle: *const Triangle) CellBox {
        return cells_reached(box, triangle, grid.side);
    }
};

/// Cells of a grid, each way from the first to the last.
const CellBox = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// The cells of a grid `side` each way over `box` the corners of `triangle` reach.
fn cells_reached(box: Box, triangle: *const Triangle, side: u32) CellBox {
    const p = triangle.points;
    const reached: CellBox = .{
        .x0 = column(box.x0, box.x1, @min(p[0][0], @min(p[1][0], p[2][0])), side),
        .y0 = column(box.y0, box.y1, @min(p[0][1], @min(p[1][1], p[2][1])), side),
        .x1 = column(box.x0, box.x1, @max(p[0][0], @max(p[1][0], p[2][0])), side),
        .y1 = column(box.y0, box.y1, @max(p[0][1], @max(p[1][1], p[2][1])), side),
    };
    assert(reached.x0 <= reached.x1);
    assert(reached.y0 <= reached.y1);
    return reached;
}

/// The column of `side` across `low` to `high` that `at` falls in, held within them.
fn column(low: f32, high: f32, at: f32, side: u32) u32 {
    assert(high > low);
    const share = (at - low) / (high - low);
    const most: f32 = @floatFromInt(side - 1);
    const index = std.math.clamp(@floor(share * @as(f32, @floatFromInt(side))), 0, most);
    return @intFromFloat(index);
}

/// The entries a grid `side` each way over `box` lists for `triangles`.
fn entries_count(triangles: []const Triangle, box: Box, side: u32) u64 {
    assert(side >= 1);
    var count: u64 = 0;
    for (triangles) |*triangle| {
        const reach = cells_reached(box, triangle, side);
        count += @as(u64, reach.x1 - reach.x0 + 1) * (reach.y1 - reach.y0 + 1);
    }
    assert(count >= triangles.len);
    return count;
}

/// The layout of a mesh of gray in whole bytes, its points from 0 to 255 each way.
fn test_format(kind: Kind) Format {
    var format: Format = .{
        .kind = kind,
        .bits_coordinate = 8,
        .bits_component = 8,
        .bits_flag = 8,
        .decode = undefined,
        .components = 1,
        .vertices_per_row = 0,
    };
    format.decode[0] = .{ 0, 255 };
    format.decode[1] = .{ 0, 255 };
    format.decode[2] = .{ 0, 1 };
    return format;
}

/// A free-form mesh's vertex as `test_format` lays it out.
fn test_vertex(flag: u8, x: u8, y: u8, gray: u8) [4]u8 {
    return .{ flag, x, y, gray };
}

test "a free-form triangle's value is its corners' between, and none outside it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const triangle = test_vertex(0, 0, 0, 0) ++ test_vertex(0, 255, 0, 255) ++
        test_vertex(0, 0, 255, 0);
    const format = test_format(.free_form);
    const mesh = (try read(arena.allocator(), &triangle, &format, .{ .gray = .gray }, 1)).?;
    try std.testing.expectApproxEqAbs(@as(f32, 100), mesh.value_at(100, 10).?, 0.5);
    try std.testing.expect(mesh.value_at(200, 200) == null);
}

test "where a mesh's triangles overlap the last drawn shows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const black = test_vertex(0, 0, 0, 0) ++ test_vertex(0, 200, 0, 0) ++
        test_vertex(0, 0, 200, 0);
    const white_over_it = test_vertex(0, 0, 0, 255) ++ test_vertex(0, 100, 0, 255) ++
        test_vertex(0, 0, 100, 255);
    const both = black ++ white_over_it;
    const format = test_format(.free_form);
    const mesh = (try read(arena.allocator(), &both, &format, .{ .gray = .gray }, 1)).?;
    try std.testing.expectApproxEqAbs(@as(f32, 255), mesh.value_at(20, 20).?, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), mesh.value_at(120, 20).?, 0.5);
}

test "a free-form mesh is read to the first flag it may not have, none if that's the first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const work = arena.allocator();
    const triangle = test_vertex(0, 0, 0, 0) ++ test_vertex(0, 100, 0, 0) ++
        test_vertex(0, 0, 100, 0);
    const damaged = triangle ++ test_vertex(3, 255, 255, 0) ++ test_vertex(1, 255, 0, 0);
    const format = test_format(.free_form);
    const mesh = (try read(work, &damaged, &format, .{ .gray = .gray }, 1)).?;
    try std.testing.expectEqual(@as(usize, 1), mesh.triangles.len);
    const joined_to_none = test_vertex(1, 0, 0, 0) ++ triangle;
    try std.testing.expect(try read(work, &joined_to_none, &format, .{ .gray = .gray }, 1) == null);
}

test "a square Coons patch black on one side and white on the other is mid gray half way" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const third = 255 / 3;
    var patch: [1 + 2 * boundary.len + 4]u8 = undefined;
    patch[0] = 0;
    for (boundary, 0..) |at, k| {
        patch[1 + 2 * k] = @as(u8, at[0]) * third;
        patch[2 + 2 * k] = @as(u8, at[1]) * third;
    }
    patch[1 + 2 * boundary.len ..][0..4].* = .{ 0, 255, 255, 0 };
    const format = test_format(.coons);
    const coons = (try read(arena.allocator(), &patch, &format, .{ .gray = .gray }, 1)).?;
    try std.testing.expectApproxEqAbs(@as(f32, 127.5), coons.value_at(127.5, 127.5).?, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 0), coons.value_at(127.5, 1).?, 1);
}
