//! A glyph's outline, as the font readers hand it to the rasterizer: moves, lines,
//! and quadratic (TrueType) or cubic (CFF) curves, in font units; and the outline at a
//! scale cut into polygons, in pixels, each curve cut as every curve drawn is
//! (flatten.zig), within the device's flatness tolerance.
const std = @import("std");
const assert = std.debug.assert;
const flatten_mod = @import("flatten.zig");
const Point = @import("raster.zig").Point;

pub const Error = error{OutOfMemory};

pub const Vertex = struct {
    kind: Kind,
    /// Where the segment ends.
    x: i16,
    y: i16,
    /// A curve's control point, the first of a cubic's two.
    cx: i16 = 0,
    cy: i16 = 0,
    /// A cubic's second control point.
    cx1: i16 = 0,
    cy1: i16 = 0,

    pub const Kind = enum(u8) { move = 1, line = 2, curve = 3, cubic = 4 };
};

comptime {
    // Small enough to keep thousands of a glyph's in a few kilobytes
    assert(@sizeOf(Vertex) <= 14);
    assert(@sizeOf(Vertex.Kind) == 1);
}

/// The outline as polygons: points in pixels from the pen, y down, and how many each
/// contour has.
pub const Flat = struct {
    points: []Point,
    contour_lengths: []u32,

    pub fn free(flat: *const Flat, alloc: std.mem.Allocator) void {
        assert(flat.points.len <= std.math.maxInt(u32));
        assert(flat.contour_lengths.len <= flat.points.len + 1);
        alloc.free(flat.points);
        alloc.free(flat.contour_lengths);
    }
};

/// The outline at `scale` (pixels per font unit) cut into polygons, in two passes: one
/// to count the points, one to keep them. Each point is placed in pixels before its
/// curve is cut, so the cut's bound holds in pixels.
pub fn flatten(alloc: std.mem.Allocator, vertices: []const Vertex, scale: f32) Error!Flat {
    assert(scale > 0);
    assert(std.math.isFinite(scale));
    var contours: u32 = 0;
    for (vertices) |v| {
        if (v.kind == .move) contours += 1;
    }
    if (contours == 0) return .{ .points = &.{}, .contour_lengths = &.{} };
    const contour_lengths = try alloc.alloc(u32, contours);
    errdefer alloc.free(contour_lengths);
    @memset(contour_lengths, 0);
    const count = flatten_pass(vertices, scale, null, contour_lengths);
    const points = try alloc.alloc(Point, count);
    const kept = flatten_pass(vertices, scale, points, contour_lengths);
    assert(kept == count);
    return .{ .points = points, .contour_lengths = contour_lengths };
}

/// One pass over the outline: counts its points, and keeps them when given room.
/// Returns how many there are.
fn flatten_pass(
    vertices: []const Vertex,
    scale: f32,
    points: ?[]Point,
    contour_lengths: []u32,
) u32 {
    assert(contour_lengths.len > 0);
    var count: u32 = 0;
    var contour: ?u32 = null;
    var start: u32 = 0;
    var at: Point = .{ .x = 0, .y = 0 };
    for (vertices) |v| {
        const end = placed(v.x, v.y, scale);
        switch (v.kind) {
            .move => {
                if (contour) |c| contour_lengths[c] = count - start;
                contour = if (contour) |c| c + 1 else 0;
                start = count;
                add_point(points, &count, end);
            },
            .line => add_point(points, &count, end),
            .curve => {
                const controls = flatten_mod.cubic_controls(at, placed(v.cx, v.cy, scale), end);
                add_cut(points, &count, .{ at, controls[0], controls[1], end });
            },
            .cubic => {
                const first = placed(v.cx, v.cy, scale);
                const second = placed(v.cx1, v.cy1, scale);
                add_cut(points, &count, .{ at, first, second, end });
            },
        }
        at = end;
    }
    // Counted above: there is at least one move, so a contour
    contour_lengths[contour.?] = count - start;
    assert(count >= start);
    return count;
}

/// A point of the outline in pixels from the pen at `scale`, y flipped, so up the font
/// is down the bitmap.
fn placed(x: i16, y: i16, scale: f32) Point {
    return .{ .x = @as(f32, @floatFromInt(x)) * scale, .y = @as(f32, @floatFromInt(y)) * -scale };
}

fn add_point(points: ?[]Point, count: *u32, point: Point) void {
    if (points) |kept| kept[count.*] = point;
    count.* += 1;
    assert(count.* > 0);
}

/// Each line's end of a curve's cut, counted, and kept when there's room.
fn add_cut(points: ?[]Point, count: *u32, curve: [4]Point) void {
    var cut: flatten_mod.Cut = .of(curve);
    const before = count.*;
    // Bounded: a cut gives `flatten_mod.pieces_max` lines at most
    while (cut.next()) |end| add_point(points, count, end);
    assert(count.* > before);
    assert(count.* - before <= flatten_mod.pieces_max);
}
