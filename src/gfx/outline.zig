//! A glyph's outline, as the font readers hand it to the rasterizer: moves, lines,
//! and quadratic (TrueType) or cubic (CFF) curves, in font units; and the outline cut
//! into polygons, as stb_truetype cut it: curves cut into lines until each is within
//! 0.35 of a pixel of the curve.
const std = @import("std");
const assert = std.debug.assert;

pub const Error = error{OutOfMemory};

/// How far, in pixels, a line may stray from the curve it stands for.
pub const flatness_px = 0.35;
/// A curve is cut in half at most this many times over: 65536 lines is plenty.
const split_depth_max = 16;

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
    assert(flatness_px > 0);
    assert(split_depth_max < 32);
}

/// A point of a flattened outline, in font units, y up.
pub const Point = struct { x: f32, y: f32 };

/// The outline as polygons: points, and how many each contour has.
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

/// Cuts curves into lines, as stb_truetype's two passes did: one to count the points,
/// one to keep them.
pub fn flatten(
    alloc: std.mem.Allocator,
    vertices: []const Vertex,
    flatness_squared: f32,
) Error!Flat {
    assert(flatness_squared > 0);
    var contours: u32 = 0;
    for (vertices) |v| {
        if (v.kind == .move) contours += 1;
    }
    if (contours == 0) return .{ .points = &.{}, .contour_lengths = &.{} };
    const contour_lengths = try alloc.alloc(u32, contours);
    errdefer alloc.free(contour_lengths);
    @memset(contour_lengths, 0);
    const count = flatten_pass(vertices, flatness_squared, null, contour_lengths);
    const points = try alloc.alloc(Point, count);
    const kept = flatten_pass(vertices, flatness_squared, points, contour_lengths);
    assert(kept == count);
    return .{ .points = points, .contour_lengths = contour_lengths };
}

/// One pass over the outline: counts its points, and keeps them when given room.
/// Returns how many there are.
fn flatten_pass(
    vertices: []const Vertex,
    flatness_squared: f32,
    points: ?[]Point,
    contour_lengths: []u32,
) u32 {
    assert(contour_lengths.len > 0);
    var count: u32 = 0;
    var contour: ?u32 = null;
    var start: u32 = 0;
    var x: f32 = 0;
    var y: f32 = 0;
    for (vertices) |v| {
        const end = Point{ .x = @floatFromInt(v.x), .y = @floatFromInt(v.y) };
        switch (v.kind) {
            .move => {
                if (contour) |c| contour_lengths[c] = count - start;
                contour = if (contour) |c| c + 1 else 0;
                start = count;
                add_point(points, &count, end);
            },
            .line => add_point(points, &count, end),
            .curve => {
                const control = Point{ .x = @floatFromInt(v.cx), .y = @floatFromInt(v.cy) };
                split_curve(points, &count, .{ .x = x, .y = y }, control, end, flatness_squared);
            },
            .cubic => {
                const c0 = Point{ .x = @floatFromInt(v.cx), .y = @floatFromInt(v.cy) };
                const c1 = Point{ .x = @floatFromInt(v.cx1), .y = @floatFromInt(v.cy1) };
                const p = [4]Point{ .{ .x = x, .y = y }, c0, c1, end };
                split_cubic(points, &count, &p, flatness_squared);
            },
        }
        x = end.x;
        y = end.y;
    }
    // Counted above: there is at least one move, so a contour
    contour_lengths[contour.?] = count - start;
    assert(count >= start);
    return count;
}

fn add_point(points: ?[]Point, count: *u32, point: Point) void {
    if (points) |kept| kept[count.*] = point;
    count.* += 1;
    assert(count.* > 0);
}

/// A quadratic curve still to cut, and how many times it was cut already.
const CurvePiece = struct { p0: Point, p1: Point, p2: Point, depth: u32 };

/// Cuts a quadratic curve in halves until each is flat enough, first half first.
fn split_curve(
    points: ?[]Point,
    count: *u32,
    p0: Point,
    p1: Point,
    p2: Point,
    flatness_squared: f32,
) void {
    assert(flatness_squared > 0);
    // A piece is replaced by two at most once per depth: the stack holds one waiting
    // second half per depth, and the piece in hand
    var stack: [split_depth_max + 2]CurvePiece = undefined;
    stack[0] = .{ .p0 = p0, .p1 = p1, .p2 = p2, .depth = 0 };
    var stack_count: u32 = 1;
    while (stack_count > 0) {
        stack_count -= 1;
        const piece = stack[stack_count];
        const mx = (piece.p0.x + 2 * piece.p1.x + piece.p2.x) / 4;
        const my = (piece.p0.y + 2 * piece.p1.y + piece.p2.y) / 4;
        const dx = (piece.p0.x + piece.p2.x) / 2 - mx;
        const dy = (piece.p0.y + piece.p2.y) / 2 - my;
        if (piece.depth > split_depth_max) continue;
        if (dx * dx + dy * dy > flatness_squared) {
            const middle = Point{ .x = mx, .y = my };
            const depth = piece.depth + 1;
            assert(stack_count + 2 <= stack.len);
            const second_control = half(piece.p1, piece.p2);
            const first_control = half(piece.p0, piece.p1);
            stack[stack_count] = .{
                .p0 = middle,
                .p1 = second_control,
                .p2 = piece.p2,
                .depth = depth,
            };
            stack[stack_count + 1] = .{
                .p0 = piece.p0,
                .p1 = first_control,
                .p2 = middle,
                .depth = depth,
            };
            stack_count += 2;
        } else {
            add_point(points, count, piece.p2);
        }
    }
    assert(stack_count == 0);
}

fn half(a: Point, b: Point) Point {
    return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
}

const CubicPiece = struct { p: [4]Point, depth: u32 };

/// Cuts a cubic curve in halves until stb_truetype's measure of flatness is met.
fn split_cubic(points: ?[]Point, count: *u32, p: *const [4]Point, flatness_squared: f32) void {
    var stack: [split_depth_max + 2]CubicPiece = undefined;
    stack[0] = .{ .p = p.*, .depth = 0 };
    var stack_count: u32 = 1;
    while (stack_count > 0) {
        stack_count -= 1;
        const piece = stack[stack_count];
        const q = piece.p;
        if (cubic_flatness_squared(&q) > flatness_squared and piece.depth <= split_depth_max) {
            const p01 = half(q[0], q[1]);
            const p12 = half(q[1], q[2]);
            const p23 = half(q[2], q[3]);
            const a = half(p01, p12);
            const b = half(p12, p23);
            const m = half(a, b);
            const depth = piece.depth + 1;
            assert(stack_count + 2 <= stack.len);
            stack[stack_count] = .{ .p = .{ m, b, p23, q[3] }, .depth = depth };
            stack[stack_count + 1] = .{ .p = .{ q[0], p01, a, m }, .depth = depth };
            stack_count += 2;
        } else if (piece.depth <= split_depth_max) {
            add_point(points, count, q[3]);
        }
    }
    assert(stack_count == 0);
}

/// The length of the control polygon squared, less that of the chord squared: made
/// up by stb_truetype, and kept, so curves are cut where they were.
fn cubic_flatness_squared(q: *const [4]Point) f32 {
    // Points come from 16-bit outlines and halves between them, so the sum is a number
    for (q) |point| {
        assert(std.math.isFinite(point.x));
        assert(std.math.isFinite(point.y));
    }
    const dx0 = q[1].x - q[0].x;
    const dy0 = q[1].y - q[0].y;
    const dx1 = q[2].x - q[1].x;
    const dy1 = q[2].y - q[1].y;
    const dx2 = q[3].x - q[2].x;
    const dy2 = q[3].y - q[2].y;
    const dx = q[3].x - q[0].x;
    const dy = q[3].y - q[0].y;
    // The square roots in double precision, as C's sqrt took them
    const long_length: f32 = @floatCast(@sqrt(@as(f64, dx0 * dx0 + dy0 * dy0)) +
        @sqrt(@as(f64, dx1 * dx1 + dy1 * dy1)) + @sqrt(@as(f64, dx2 * dx2 + dy2 * dy2)));
    const short_length: f32 = @floatCast(@sqrt(@as(f64, dx * dx + dy * dy)));
    assert(!(long_length < 0));
    return long_length * long_length - short_length * short_length;
}
