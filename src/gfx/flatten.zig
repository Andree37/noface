//! A Bézier curve cut into lines, each within `tolerance_px` of it (ISO 32000-1, 10.6.2):
//! the one way every curve drawn is cut, a path's, a glyph's traced on a page and a font's
//! letter's, in device pixels. How its bounds are reached: docs/ARCHITECTURE.md, "Curves".
const std = @import("std");
const assert = std.debug.assert;
const decoded = @import("decoded.zig");
const memory = @import("../base/memory.zig");
const raster = @import("raster.zig");
const Point = raster.Point;

/// How far, in device pixels, a line may stray from the curve it stands for: what moves the
/// coverage of the pixels it crosses, on average, by half a panel gray step.
pub const tolerance_px: f32 = half_step_coverage / (sliver_mean_width * chord_mean_px);
/// The mean width of the sliver between a piece and its line, a parabola's, as a share of
/// its widest.
const sliver_mean_width = 2.0 / 3.0;
/// How far a line runs through a pixel it crosses, on average (Cauchy's formula).
const chord_mean_px = std.math.pi / 4.0;
/// How far a control point may lie beside a piece's line.
const beside_most: f32 = tolerance_px / beside_strays;
/// The most a piece strays from its line, as a share of its control points' distance.
const beside_strays = 3.0 / 4.0;
/// Half of one of the panel's gray steps, as a share of a pixel's whole coverage.
const half_step_coverage: f32 = @as(f32, decoded.panel_gray_step) / 2 /
    @as(f32, std.math.maxInt(u8));

/// The longest second difference, P0 - 2P1 + P2, of a cubic whose points lie within the
/// raster's square: its four points' farthest along each coordinate, the two together.
const difference_most: f64 = 4 * @as(f64, raster.coordinate_most) * std.math.sqrt2;
/// What cutting a curve in half leaves of its second difference, at most.
const difference_halved = 1.0 / 4.0;
/// The steps across a pixel that letters are placed to.
const letter_step_px = 0.25;

/// The most times a curve is cut in half over: as many as bring a second difference of
/// `difference_most` within the tolerance, a quarter of it each time.
pub const depth_max: u32 = @intFromFloat(@ceil(@log2(difference_most / tolerance_px) / 2));

/// The most lines a curve is cut into.
pub const pieces_max: u32 = 1 << depth_max;

comptime {
    assert(tolerance_px > 0);
    assert(tolerance_px < letter_step_px);
    assert(beside_most > tolerance_px);
    assert(difference_most * std.math.pow(f64, difference_halved, depth_max) <= tolerance_px);
    assert(difference_most * std.math.pow(f64, difference_halved, depth_max - 1) > tolerance_px);
    assert(depth_max < 32);
}

/// The two control points of the cubic Bézier that is the quadratic one from `from` through
/// `control` to `to`, its degree raised.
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
        for (piece.depth..depth_max + 1) |_| {
            if (piece.depth == depth_max or flat(&piece.points)) break;
            const halves = halved(&piece.points);
            assert(cut.count < cut.stack.len);
            cut.stack[cut.count] = .{ .points = halves[1], .depth = piece.depth + 1 };
            cut.count += 1;
            piece = .{ .points = halves[0], .depth = piece.depth + 1 };
        } else unreachable;
        assert(cut.count <= piece.depth);
        return piece.points[3];
    }
};

/// Whether both control points let the piece be the line between its ends, which stands
/// for one of no number too.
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

    fn of(from: Point, to: Point) Line {
        const along: Point = .{ .x = to.x - from.x, .y = to.y - from.y };
        return .{
            .from = from,
            .to = to,
            .along = along,
            .length_squared = along.x * along.x + along.y * along.y,
        };
    }

    /// Whether control point `point` lets the piece be its line: within `beside_most` of the
    /// line beside it, within the tolerance of the end it lies past, or no number.
    fn near(line: *const Line, point: Point) bool {
        const tolerance_squared = tolerance_px * tolerance_px;
        const beside_squared = beside_most * beside_most;
        const along = line.along;
        const away: Point = .{ .x = point.x - line.from.x, .y = point.y - line.from.y };
        const toward = away.x * along.x + away.y * along.y;
        const past_from = toward <= 0;
        if (past_from) return !(away.x * away.x + away.y * away.y > tolerance_squared);
        const past_to = toward >= line.length_squared;
        if (past_to) {
            const past: Point = .{ .x = point.x - line.to.x, .y = point.y - line.to.y };
            return !(past.x * past.x + past.y * past.y > tolerance_squared);
        }
        const cross = away.x * along.y - away.y * along.x;
        return !(cross * cross > beside_squared * line.length_squared);
    }
};

/// How far `point` is from the line from `from` to `to`, squared, worked out plainly:
/// for the tests to check `Line.near` and the cut by.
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
    assert(count >= 1);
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
    const quarter_circle = curve_of(.{ 10, 0, 10, 5.52, 5.52, 10, 0, 10 });
    const folding_back = curve_of(.{ 0, 0, 300, 200, -200, 200, 100, 0 });
    const s_shape = curve_of(.{ 0, 0, 50, -40, 50, 80, 100, 40 });
    const page_wide = curve_of(.{ 0, 1000, 0, 0, 1400, 0, 1400, 1000 });
    const loop = curve_of(.{ 0, 0, 90, 90, -90, 90, 0, 0 });
    const curves = [_][4]Point{ quarter_circle, folding_back, s_shape, page_wide, loop };
    var ends: [pieces_max_tested]Point = undefined;
    const dense_enough = 2000;
    for (curves) |curve| {
        const count = cut_into(curve, &ends);
        try std.testing.expectEqual(curve[3], ends[count - 1]);
        var polyline: [pieces_max_tested + 1]Point = undefined;
        polyline[0] = curve[0];
        @memcpy(polyline[1..][0..count], ends[0..count]);
        const lines = polyline[0 .. count + 1];
        var dense: [dense_enough + 1]Point = undefined;
        for (&dense, 0..) |*on, k| {
            on.* = bezier_at(curve, @as(f32, @floatFromInt(k)) / dense_enough);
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
        const past_an_end_too = random.float(f32) * 1.2 - 0.1;
        const share = past_an_end_too;
        const aside = (random.float(f32) * 2 - 1) * 3 * tolerance_px;
        const point: Point = .{
            .x = from.x + (to.x - from.x) * share - (to.y - from.y) / 44.72 * aside,
            .y = from.y + (to.y - from.y) * share + (to.x - from.x) / 44.72 * aside,
        };
        const apart = distance_squared(point, from, to);
        const beside = share > 0 and share < 1;
        const most = if (beside) beside_most else tolerance_px;
        const near_the_edge = @abs(apart - most * most) < most * most / 100;
        const near_an_end = @abs(share) < 0.001 or @abs(share - 1) < 0.001;
        const told_apart_by_rounding = near_the_edge or near_an_end;
        if (told_apart_by_rounding) continue;
        try std.testing.expectEqual(apart <= most * most, Line.of(from, to).near(point));
    }
}

test "a line of no length is near its one point alone" {
    const from: Point = .{ .x = 10, .y = 10 };
    const to: Point = .{ .x = 50, .y = 30 };
    try std.testing.expect(Line.of(from, from).near(from));
    try std.testing.expect(!Line.of(from, from).near(to));
}

test "a straight curve is one line however its parameter runs, a bent one more as it grows" {
    var ends: [pieces_max_tested]Point = undefined;
    const slowing_to_a_stop_halfway = curve_of(.{ 0, 0, 600, 1, 0, 0, 600, 1 });
    const uneven = slowing_to_a_stop_halfway;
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
    var ends: [pieces_max_tested]Point = undefined;
    const past_its_end_and_back = curve_of(.{ 0, 0, 300, 0, 300, 0, 100, 0 });
    const folded = past_its_end_and_back;
    const count = cut_into(folded, &ends);
    try std.testing.expect(count > 1);
    var reach: f32 = 0;
    for (ends[0..count]) |end| reach = @max(reach, end.x);
    const farthest = 200;
    try std.testing.expect(reach >= farthest - tolerance_px);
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
fn bezier_at(curve: [4]Point, t: f32) Point {
    const u = 1 - t;
    return .{
        .x = u * u * u * curve[0].x + 3 * u * u * t * curve[1].x + 3 * u * t * t * curve[2].x +
            t * t * t * curve[3].x,
        .y = u * u * u * curve[0].y + 3 * u * u * t * curve[1].y + 3 * u * t * t * curve[2].y +
            t * t * t * curve[3].y,
    };
}
