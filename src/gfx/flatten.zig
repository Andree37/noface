//! A Bézier curve cut into lines: the one way every curve drawn is cut, a PDF's or an
//! SVG's path (render/path.zig), a glyph traced on a page (render/text_draw.zig) and a
//! font's letter (truetype.zig, through outline.zig), each cut in device pixels, so
//! every line stays within `tolerance_px` of its curve wherever it's drawn: ISO 32000-1's
//! flatness tolerance (10.6.2), "the maximum permitted distance in device pixels
//! between the mathematically correct path and an approximation constructed from
//! straight line segments".
//!
//! A curve is cut in halves (de Casteljau's construction) until each piece is flat: its
//! line within the tolerance of it. Where both control points lie beside the line, a
//! distance `a` and `b` from it, the piece strays from the line by
//! 3t(1-t)((1-t)a + tb) at its parameter t, at most three quarters of the larger
//! (`beside_most`), and its points' shadows on the line fill it from end to end, so
//! every point of either is within that of the other. Where a control point lies past
//! an end, it must lie within the tolerance of that end, as the piece, within the hull
//! of its four points, then does. The test is of distances on the page, not of the
//! curve's parameter, so a straight curve however unevenly its parameter runs along it
//! is one line, and a curve folding back on itself is cut where it folds.
//!
//! Halving a cubic makes each half's second differences (P0 - 2P1 + P2 and
//! P1 - 2P2 + P3) at most a quarter as long as its own, and a control point lies within
//! the longer of them of its line (P1 is (2(P0 - 2P1 + P2) + (P1 - 2P2 + P3))/3 from the
//! point a third of the way along it). So a curve whose points lie within the raster's
//! square, which every point the raster draws does (`raster.coordinate_most`: it brings
//! any past it there along its edge), is flat by `depth_max` halvings, its bound kept,
//! and is cut into at most 2^depth_max lines; one reaching past the square, which the
//! raster can't draw as it is either, is cut that deep and no deeper.
//!
//! The tolerance is the panel's: what a line `e` from its curve at its farthest moves
//! the coverage of the pixels it crosses, on average, is held within half of one of the
//! panel's gray steps (decoded.zig), the error its own rounding of every gray adds. The
//! sliver between a piece and its line is a parabola's, its mean width two thirds of
//! `e`, and a line crosses a pixel for π/4 of a pixel on average (Cauchy's formula: a
//! convex shape's mean chord is π times its area over its perimeter), so it moves a
//! pixel's coverage by (2/3)(π/4)e on average. (Bounding each pixel by the farthest a
//! line strays, over the longest crossing, √2, asked a tolerance nearly three times
//! finer, and cut a page's letters into twice the lines, the device's time for nothing
//! the panel shows.) That is the device's best tolerance, which a flatness of 0 asks
//! for (10.6.2). A page's own flatness (`i`, or an ExtGState's `FL`: a device-dependent
//! parameter, 8.4.1, table 52) is never used: one larger only permits a coarser cut,
//! which is never closer, and one smaller asks finer than the panel shows.
const std = @import("std");
const assert = std.debug.assert;
const decoded = @import("decoded.zig");
const memory = @import("../base/memory.zig");
const raster = @import("raster.zig");
const Point = raster.Point;

/// How far, in device pixels, a line may stray from the curve it stands for: half a
/// panel gray step of a pixel's coverage, over what a line that far off at its middle
/// moves a pixel's coverage on average, (2/3)(π/4) of it.
pub const tolerance_px: f32 = half_step_coverage / (std.math.pi / 6.0);
/// How far a control point may lie beside a piece's line: a piece strays from its line
/// by three quarters of its control points' distance from it at most.
const beside_most: f32 = tolerance_px * 4 / 3;
/// Half of one of the panel's gray steps, as a share of a pixel's whole coverage.
const half_step_coverage: f32 = @as(f32, decoded.panel_gray_step) / 2 /
    @as(f32, std.math.maxInt(u8));

/// The longest second difference of a cubic whose points lie within the raster's
/// square: each coordinate of P0 - 2P1 + P2 is at most 4 times `coordinate_most` either
/// way, its two together √2 times that.
const difference_most: f64 = 4 * @as(f64, raster.coordinate_most) * std.math.sqrt2;

/// The most times a curve is cut in half over: as many as bring a second difference of
/// `difference_most` within the tolerance, a quarter of it each time.
pub const depth_max: u32 = @intFromFloat(@ceil(@log2(difference_most / tolerance_px) / 2));

/// The most lines a curve is cut into.
pub const pieces_max: u32 = 1 << depth_max;

comptime {
    assert(tolerance_px > 0);
    // Finer than the quarter pixel letters are placed to
    assert(tolerance_px < 0.25);
    assert(beside_most > tolerance_px);
    assert(difference_most / std.math.pow(f64, 4, depth_max) <= tolerance_px);
    assert(difference_most / std.math.pow(f64, 4, depth_max - 1) > tolerance_px);
    assert(depth_max < 32);
}

/// The cubic Bézier that draws the quadratic one from `from` through `control` to `to`
/// (the same curve, its degree raised): its two control points, two thirds of the way
/// from each end to `control`.
// Assertions: arithmetic on outside numbers, which may be anything finite.
pub fn cubic_controls(from: Point, control: Point, to: Point) [2]Point {
    const two_thirds = 2.0 / 3.0;
    return .{ .{
        .x = from.x + two_thirds * (control.x - from.x),
        .y = from.y + two_thirds * (control.y - from.y),
    }, .{
        .x = to.x + two_thirds * (control.x - to.x),
        .y = to.y + two_thirds * (control.y - to.y),
    } };
}

/// A cubic Bézier being cut into lines, each within `tolerance_px` of it: `next` gives
/// each line's end in turn, from its start's, the last the curve's own end.
pub const Cut = struct {
    /// The pieces still to cut, the next on top: one waiting second half for each
    /// depth, and the piece in hand.
    stack: [depth_max + 1]Piece,
    count: u32,

    const Piece = struct { points: [4]Point, depth: u32 };

    /// The cut of the cubic from `curve[0]` through `curve[1]` and `curve[2]` to
    /// `curve[3]`, in device pixels.
    pub fn of(curve: [4]Point) Cut {
        // Its pieces each written before they're read, as `next` pushes and pops them
        var cut: Cut = .{ .stack = memory.unfilled([depth_max + 1]Piece), .count = 1 };
        cut.stack[0] = .{ .points = curve, .depth = 0 };
        assert(cut.count <= cut.stack.len);
        return cut;
    }

    /// The end of the next line: the end of the first piece left once it's cut in
    /// halves until it's flat. Null when the curve's end was given.
    pub fn next(cut: *Cut) ?Point {
        if (cut.count == 0) return null;
        cut.count -= 1;
        var piece = cut.stack[cut.count];
        // Each pass cuts the piece in hand one deeper
        for (0..depth_max + 1) |_| {
            if (piece.depth == depth_max or flat(&piece.points)) break;
            const halves = halved(&piece.points);
            assert(cut.count < cut.stack.len); // One waiting half for each depth
            cut.stack[cut.count] = .{ .points = halves[1], .depth = piece.depth + 1 };
            cut.count += 1;
            piece = .{ .points = halves[0], .depth = piece.depth + 1 };
        } else unreachable; // Flat by `depth_max`, at the latest
        assert(cut.count <= piece.depth); // A waiting half for each depth above it
        return piece.points[3];
    }
};

/// Whether both control points are within the tolerance of the line between the
/// piece's ends; true for one of no number, which no cutting makes a number.
fn flat(points: *const [4]Point) bool {
    const line: Line = .of(points[0], points[3]);
    return line.near(points[1]) and line.near(points[2]);
}

/// A piece's line from `from` to `to`: its direction and its length squared, worked out
/// once for both of the piece's control points.
const Line = struct {
    from: Point,
    to: Point,
    along: Point,
    length_squared: f32,

    // Assertions: arithmetic on outside numbers, which may be anything, none of them wrong.
    fn of(from: Point, to: Point) Line {
        const along: Point = .{ .x = to.x - from.x, .y = to.y - from.y };
        return .{
            .from = from,
            .to = to,
            .along = along,
            .length_squared = along.x * along.x + along.y * along.y,
        };
    }

    /// Whether control point `point` lets the piece be its line: within `beside_most`
    /// of the line where it lies beside it, within the tolerance of the end it lies
    /// past. Squared, and from beside the line as its cross product with the line, so
    /// no root or division is taken, each a call into the device's C library or many
    /// steps; true for no number.
    // Assertions: arithmetic on outside numbers, which may be anything, none of them wrong.
    fn near(line: *const Line, point: Point) bool {
        const tolerance_squared = tolerance_px * tolerance_px;
        const beside_squared = beside_most * beside_most;
        const along = line.along;
        const away: Point = .{ .x = point.x - line.from.x, .y = point.y - line.from.y };
        const toward = away.x * along.x + away.y * along.y;
        if (toward <= 0) return !(away.x * away.x + away.y * away.y > tolerance_squared);
        if (toward >= line.length_squared) {
            const past: Point = .{ .x = point.x - line.to.x, .y = point.y - line.to.y };
            return !(past.x * past.x + past.y * past.y > tolerance_squared);
        }
        // Beside the line, which then has a length
        const cross = away.x * along.y - away.y * along.x;
        return !(cross * cross > beside_squared * line.length_squared);
    }
};

/// How far `point` is from the line from `from` to `to`, squared, worked out plainly:
/// for the tests to check `Line.near` and the cut by.
// Assertions: a test's own measure, of whatever points a test gives.
fn distance_squared(point: Point, from: Point, to: Point) f32 {
    const along: Point = .{ .x = to.x - from.x, .y = to.y - from.y };
    const away: Point = .{ .x = point.x - from.x, .y = point.y - from.y };
    const length_squared = along.x * along.x + along.y * along.y;
    const share = if (length_squared > 0)
        std.math.clamp((away.x * along.x + away.y * along.y) / length_squared, 0, 1)
    else
        0;
    const x = away.x - along.x * share;
    const y = away.y - along.y * share;
    return x * x + y * y;
}

/// The cubic's two halves, at the middle of its parameter (de Casteljau).
// Assertions: arithmetic on outside numbers, which may be anything, none of them wrong.
fn halved(q: *const [4]Point) [2][4]Point {
    const p01 = middle(q[0], q[1]);
    const p12 = middle(q[1], q[2]);
    const p23 = middle(q[2], q[3]);
    const a = middle(p01, p12);
    const b = middle(p12, p23);
    const m = middle(a, b);
    return .{ .{ q[0], p01, a, m }, .{ m, b, p23, q[3] } };
}

fn middle(a: Point, b: Point) Point {
    return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
}

/// The lines a cut gives, in `ends`, and how many: for the tests.
fn cut_into(curve: [4]Point, ends: []Point) u32 {
    var cut: Cut = .of(curve);
    var count: u32 = 0;
    while (cut.next()) |end| {
        ends[count] = end;
        count += 1;
    }
    assert(count >= 1); // Its end, at least
    assert(count <= pieces_max);
    return count;
}

/// A curve from its points' coordinates, x then y, in turn: for the tests.
fn curve_of(coordinates: [8]f32) [4]Point {
    var curve: [4]Point = undefined;
    for (&curve, 0..) |*point, i| {
        point.* = .{ .x = coordinates[2 * i], .y = coordinates[2 * i + 1] };
    }
    return curve;
}

test "every point of a cut's lines is near its curve, and every point of its curve near a line" {
    // A quarter circle, a curve folding back, an S, a page-wide arc and a loop
    const curves = [_][4]Point{
        curve_of(.{ 10, 0, 10, 5.52, 5.52, 10, 0, 10 }),
        curve_of(.{ 0, 0, 300, 200, -200, 200, 100, 0 }),
        curve_of(.{ 0, 0, 50, -40, 50, 80, 100, 40 }),
        curve_of(.{ 0, 1000, 0, 0, 1400, 0, 1400, 1000 }),
        curve_of(.{ 0, 0, 90, 90, -90, 90, 0, 0 }),
    };
    var ends: [pieces_max_tested]Point = undefined;
    const samples = 2000;
    for (curves) |curve| {
        const count = cut_into(curve, &ends);
        try std.testing.expectEqual(curve[3], ends[count - 1]);
        var polyline: [pieces_max_tested + 1]Point = undefined;
        polyline[0] = curve[0];
        @memcpy(polyline[1..][0..count], ends[0..count]);
        const lines = polyline[0 .. count + 1];
        // The curve's points near the lines, and the curve, as so many points close
        // together that their own lines stray from it by far less, near the lines'
        var dense: [samples + 1]Point = undefined;
        for (&dense, 0..) |*on, k| {
            on.* = bezier_at(curve, @as(f32, @floatFromInt(k)) / samples);
            try std.testing.expect(nearest_squared(on.*, lines) <= slack_squared);
        }
        for (lines[0 .. lines.len - 1], lines[1..]) |from, to| {
            for (0..9) |k| {
                const share = @as(f32, @floatFromInt(k)) / 8;
                const along: Point = .{
                    .x = from.x + (to.x - from.x) * share,
                    .y = from.y + (to.y - from.y) * share,
                };
                try std.testing.expect(nearest_squared(along, &dense) <= slack_squared);
            }
        }
    }
}

/// The most lines the tests' curves are cut into, and how far a sampled point may be
/// from the lines: the tolerance and the floats' own error.
const pieces_max_tested = 1 << 12;
const slack_squared = (tolerance_px * 1.05) * (tolerance_px * 1.05);

fn nearest_squared(point: Point, lines: []const Point) f32 {
    var least: f32 = std.math.inf(f32);
    for (lines[0 .. lines.len - 1], lines[1..]) |from, to| {
        least = @min(least, distance_squared(point, from, to));
    }
    return least;
}

test "a control point lets a piece be its line as its distance from the line says" {
    const from: Point = .{ .x = 10, .y = 10 };
    const to: Point = .{ .x = 50, .y = 30 };
    var prng = std.Random.DefaultPrng.init(0x6e656172);
    const random = prng.random();
    for (0..10_000) |_| {
        // Within a few tolerances of the line, past its ends too
        const share = random.float(f32) * 1.2 - 0.1;
        const aside = (random.float(f32) * 2 - 1) * 3 * tolerance_px;
        const point: Point = .{
            .x = from.x + (to.x - from.x) * share - (to.y - from.y) / 44.72 * aside,
            .y = from.y + (to.y - from.y) * share + (to.x - from.x) / 44.72 * aside,
        };
        const apart = distance_squared(point, from, to);
        const beside = share > 0 and share < 1;
        const most = if (beside) beside_most else tolerance_px;
        // Clear of the boundaries, where the two ways' rounding may differ
        if (@abs(apart - most * most) < most * most / 100) continue;
        if (@abs(share) < 0.001 or @abs(share - 1) < 0.001) continue;
        try std.testing.expectEqual(apart <= most * most, Line.of(from, to).near(point));
    }
    // A line of no length: near its one point alone
    try std.testing.expect(Line.of(from, from).near(from));
    try std.testing.expect(!Line.of(from, from).near(to));
}

test "a straight curve is one line however its parameter runs, a bent one more as it grows" {
    // Its control points on the line between its ends, its parameter slowing to a stop
    // halfway: a line, though a cut by equal spans of the parameter would take hundreds
    var ends: [pieces_max_tested]Point = undefined;
    const uneven = curve_of(.{ 0, 0, 600, 1, 0, 0, 600, 1 });
    try std.testing.expectEqual(@as(u32, 1), cut_into(uneven, &ends));
    var last: u32 = 1;
    for ([_]f32{ 1, 10, 100, 1000 }) |radius| {
        const k = 0.5523 * radius;
        const quarter = [4]Point{
            .{ .x = radius, .y = 0 }, .{ .x = radius, .y = k },
            .{ .x = k, .y = radius }, .{ .x = 0, .y = radius },
        };
        const count = cut_into(quarter, &ends);
        try std.testing.expect(count >= last);
        last = count;
    }
    try std.testing.expect(last > 1);
}

test "a curve folding back on its line is cut where it folds" {
    // Its control points on its line, past its end: it runs past the end and back
    var ends: [pieces_max_tested]Point = undefined;
    const folded = curve_of(.{ 0, 0, 300, 0, 300, 0, 100, 0 });
    const count = cut_into(folded, &ends);
    try std.testing.expect(count > 1);
    var reach: f32 = 0;
    for (ends[0..count]) |end| reach = @max(reach, end.x);
    // The farthest it runs, 3/4 of the way to the control points at its turn
    try std.testing.expect(reach >= 200 - tolerance_px);
}

test "a curve past the raster's square, or of no number, is cut into a bounded count" {
    const far = std.math.floatMax(f32);
    var cut: Cut = .of(curve_of(.{ -far, 0, far, far, -far, -far, far, 0 }));
    var count: u32 = 0;
    while (cut.next()) |_| count += 1;
    try std.testing.expect(count <= pieces_max);
    const nan = std.math.nan(f32);
    var ends: [pieces_max_tested]Point = undefined;
    const none = curve_of(.{ nan, nan, nan, nan, nan, nan, nan, nan });
    try std.testing.expectEqual(@as(u32, 1), cut_into(none, &ends));
}

test "a quadratic made cubic is the same curve" {
    const from: Point = .{ .x = 0, .y = 0 };
    const control: Point = .{ .x = 30, .y = 60 };
    const to: Point = .{ .x = 90, .y = 0 };
    const controls = cubic_controls(from, control, to);
    const curve = [4]Point{ from, controls[0], controls[1], to };
    for (0..11) |k| {
        const t = @as(f32, @floatFromInt(k)) / 10;
        const u = 1 - t;
        const quadratic: Point = .{
            .x = u * u * from.x + 2 * u * t * control.x + t * t * to.x,
            .y = u * u * from.y + 2 * u * t * control.y + t * t * to.y,
        };
        const cubic = bezier_at(curve, t);
        try std.testing.expectApproxEqAbs(quadratic.x, cubic.x, 1e-3);
        try std.testing.expectApproxEqAbs(quadratic.y, cubic.y, 1e-3);
    }
}

/// The curve at `t`, for the tests to check the cut by.
// Assertions: a test's own measure, of whatever curve a test gives.
fn bezier_at(curve: [4]Point, t: f32) Point {
    const u = 1 - t;
    return .{
        .x = u * u * u * curve[0].x + 3 * u * u * t * curve[1].x + 3 * u * t * t * curve[2].x +
            t * t * t * curve[3].x,
        .y = u * u * u * curve[0].y + 3 * u * u * t * curve[1].y + 3 * u * t * t * curve[2].y +
            t * t * t * curve[3].y,
    };
}
