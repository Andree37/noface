//! A path as a page builds it (ISO 32000-1, 8.5.2): moves, lines, Bézier curves and
//! rectangles, each point put through the current transformation as it's added (the
//! transform can't change while a path is built), curves cut into lines short enough
//! to look round, and a point where the path already is left out, so no segment has
//! no length. A rectangle (`re`) is kept as one, and four corners drawn by lines are
//! one only when their sides run across and down by turns, so a clip by either is a
//! rectangle of pixels and a bowtie never is. Filling hands its edges to a raster's shape
//! (raster.zig); stroking turns each segment into a band of the line's width, with
//! caps, joins and dashes, and hands those.
const std = @import("std");
const assert = std.debug.assert;
const raster = @import("raster.zig");
const Point = raster.Point;
const Shape = raster.Shape;

/// The most lines a curve is cut into: a page-wide circle stays round at this many.
pub const curve_segments_max = 64;
/// A curve is cut so each line spans about this many pixels.
const curve_step_px = 3;
/// The most dash lengths a pattern may give; a longer one is drawn solid.
pub const dash_max = 16;
/// Points around a round join or cap.
const round_points = 16;
/// Below this, half of one plus the cosine between two segments' normals, the corner
/// folds back on itself: the miter's length held finite there, past any limit, so the
/// corner is beveled instead.
const miter_fold_least = 1e-6;

/// The unit circle at `round_points` points, worked out once: a round join or cap is
/// drawn at every vertex, and the device's sine and cosine are calls into its C library.
const circle: [round_points]Point = points: {
    var points: [round_points]Point = undefined;
    for (&points, 0..) |*p, i| {
        const angle = @as(f32, @floatFromInt(i)) / round_points * 2 * std.math.pi;
        p.* = .{ .x = @cos(angle), .y = @sin(angle) };
    }
    break :points points;
};

pub const Cap = enum { butt, round, square };
pub const Join = enum { miter, round, bevel };

pub const Stroke = struct {
    width: f32, // In pixels: a hairline's is 1
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f32 = 10,
    dashes: []const f32 = &.{}, // In pixels, on and off in turn
    phase: f32 = 0,
};

/// A rectangle lying square to the page, in device pixels: its least and most x and y.
pub const Rectangle = struct { x0: f32, y0: f32, x1: f32, y1: f32 };

pub const Path = struct {
    points: std.ArrayList(Point) = .empty,
    /// Each contour's first point, whether it was closed, and the rectangle it is when
    /// `re` made it one lying square to the page.
    contours: std.ArrayList(Contour) = .empty,
    /// Where the path is: its last point. None before the first.
    current: ?Point = null,

    const Contour = struct { start: u32, closed: bool = false, rectangle: ?Rectangle = null };

    pub fn clear(p: *Path) void {
        p.points.clearRetainingCapacity();
        p.contours.clearRetainingCapacity();
        p.current = null;
    }

    pub fn move_to(p: *Path, alloc: std.mem.Allocator, at: Point) error{OutOfMemory}!void {
        try p.contours.append(alloc, .{ .start = @intCast(p.points.items.len) });
        try p.points.append(alloc, at);
        p.current = at;
        assert(p.contours.items.len > 0);
    }

    pub fn line_to(p: *Path, alloc: std.mem.Allocator, to: Point) error{OutOfMemory}!void {
        const from = try p.start_of(alloc, to) orelse return;
        if (same(from, to)) return; // There already: no segment
        try p.points.append(alloc, to);
        p.current = to;
        assert(p.points.items.len > 0);
    }

    /// A cubic Bézier from the current point through `c1` and `c2` to `to`, as lines.
    pub fn curve_to(
        p: *Path,
        alloc: std.mem.Allocator,
        c1: Point,
        c2: Point,
        to: Point,
    ) error{OutOfMemory}!void {
        const from = try p.start_of(alloc, to) orelse return;
        const length = dist(from, c1) + dist(c1, c2) + dist(c2, to);
        const wanted = @ceil(length / curve_step_px);
        const n: u32 = if (wanted >= 1 and wanted <= curve_segments_max)
            @intFromFloat(wanted)
        else if (wanted > curve_segments_max) curve_segments_max else 1;
        assert(n <= curve_segments_max);
        var last = from;
        for (1..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const q = bezier(from, c1, c2, to, t);
            if (same(q, last)) continue; // There already: no segment
            try p.points.append(alloc, q);
            last = q;
        }
        p.current = last;
        assert(n >= 1);
    }

    /// Where a segment to `to` starts: the current point, in a new contour when the
    /// last was closed (8.5.2.1); null for none, where `to` begins a contour instead.
    fn start_of(p: *Path, alloc: std.mem.Allocator, to: Point) error{OutOfMemory}!?Point {
        const at = p.current orelse {
            try p.move_to(alloc, to); // A segment with no start begins one at its end
            return null;
        };
        const contours = p.contours.items;
        assert(contours.len > 0); // A current point began one
        if (contours[contours.len - 1].closed) try p.move_to(alloc, at);
        assert(!p.contours.items[p.contours.items.len - 1].closed);
        return at;
    }

    /// Closes the last contour back to its start, which it joins: a last point at the
    /// start already is left out, as the closing segment reaches it.
    pub fn close(p: *Path) void {
        if (p.contours.items.len == 0) return; // Nothing drawn yet: nothing to close
        const last = &p.contours.items[p.contours.items.len - 1];
        assert(last.start < p.points.items.len); // It began with its point
        const start = p.points.items[last.start];
        if (p.points.items.len - last.start > 1) {
            if (same(p.points.items[p.points.items.len - 1], start)) _ = p.points.pop();
        }
        last.closed = true;
        p.current = start;
        assert(p.points.items.len > last.start);
    }

    /// `re`'s rectangle, its corners `corners` in turn through the transform, a closed
    /// contour of its own, kept as a rectangle when it lies square to the page: each
    /// side running across or down.
    pub fn rectangle(
        p: *Path,
        alloc: std.mem.Allocator,
        corners: [4]Point,
    ) error{OutOfMemory}!void {
        try p.move_to(alloc, corners[0]);
        for (corners[1..]) |corner| try p.line_to(alloc, corner);
        p.close();
        const contour = &p.contours.items[p.contours.items.len - 1];
        contour.rectangle = square_to_page(corners);
        assert(contour.closed);
        assert(p.points.items.len - contour.start <= corners.len); // Its corners at most
    }

    /// The rectangle the path is, lying square to the page, when it's that and nothing
    /// else: one `re` made, or four corners given in turn, each side running across
    /// and down by turns, as producers draw a page's frame by lines.
    pub fn rectangle_only(p: *const Path) ?Rectangle {
        if (p.contours.items.len != 1) return null;
        if (p.contours.items[0].rectangle) |r| {
            assert(r.x0 <= r.x1);
            assert(r.y0 <= r.y1);
            return r;
        }
        const pts = p.contour_points(0);
        // Back at its start without closing: that point is the start again
        const back = pts.len == 5 and same(pts[0], pts[4]);
        const corners = if (back) pts[0..4] else pts;
        if (corners.len != 4) return null;
        return turning_rectangle(corners[0..4].*);
    }

    fn contour_points(p: *const Path, i: usize) []const Point { // usize: an index into a list
        const start = p.contours.items[i].start;
        const contours = p.contours.items;
        const end = if (i + 1 < contours.len) contours[i + 1].start else p.points.items.len;
        return p.points.items[start..end];
    }
};

/// The rectangle `corners` bound when each side runs straight across or down, as
/// a rectangle's do through a transform that neither turns it nor slants it but by
/// quarter turns; null for any other, or a corner no number gives.
fn square_to_page(corners: [4]Point) ?Rectangle {
    for (corners, 0..) |a, i| {
        const b = corners[(i + 1) % corners.len];
        if (!std.math.isFinite(a.x) or !std.math.isFinite(a.y)) return null;
        if (a.x != b.x and a.y != b.y) return null; // A side running aslant
    }
    const r: Rectangle = .{
        .x0 = @min(@min(corners[0].x, corners[1].x), @min(corners[2].x, corners[3].x)),
        .y0 = @min(@min(corners[0].y, corners[1].y), @min(corners[2].y, corners[3].y)),
        .x1 = @max(@max(corners[0].x, corners[1].x), @max(corners[2].x, corners[3].x)),
        .y1 = @max(@max(corners[0].y, corners[1].y), @max(corners[2].y, corners[3].y)),
    };
    assert(r.x0 <= r.x1);
    assert(r.y0 <= r.y1);
    return r;
}

/// The rectangle four corners in turn make when their sides run across and down by
/// turns, none of no length: so each corner is one, and the four close a rectangle.
/// Null for any other four points: a bowtie's sit on a box's corners but run aslant,
/// and a line folded back on itself runs across twice.
fn turning_rectangle(corners: [4]Point) ?Rectangle {
    var across: [4]bool = undefined;
    for (corners, &across, 0..) |a, *side, i| {
        const b = corners[(i + 1) % corners.len];
        if (a.y == b.y and a.x != b.x) {
            side.* = true;
        } else if (a.x == b.x and a.y != b.y) {
            side.* = false;
        } else return null; // Aslant, or of no length
    }
    if (across[0] == across[1] or across[1] == across[2]) return null;
    if (across[2] == across[3]) return null;
    assert(across[3] != across[0]); // Turning by turns, all the way round
    assert(across[0] == across[2]);
    return square_to_page(corners);
}

/// The path's inside, every contour closed as filling closes them, added to `shape`.
pub fn fill(p: *const Path, shape: *Shape) error{OutOfMemory}!void {
    assert(p.contours.items.len <= p.points.items.len); // Each began with its point
    for (p.contours.items, 0..) |c, i| {
        const pts = p.contour_points(i);
        assert(c.start < p.points.items.len);
        for (pts, 0..) |a, k| try shape.line(a, pts[(k + 1) % pts.len]);
    }
}

/// The path's stroke in style `s`: each contour's segments, dashed when asked, as bands
/// with their joins and caps, added to `shape` to be filled by the nonzero rule.
pub fn stroke(p: *const Path, s: Stroke, shape: *Shape) error{OutOfMemory}!void {
    assert(s.width > 0);
    assert(s.dashes.len <= dash_max); // A longer pattern is drawn solid, as it's set
    for (p.contours.items, 0..) |c, i| {
        const pts = p.contour_points(i);
        assert(pts.len > 0); // Each began with its point
        if (s.dashes.len == 0) {
            try stroke_polyline(shape, pts, c.closed, s);
        } else try stroke_dashed(shape, pts, c.closed, s);
    }
}

/// One polyline's bands, joins and caps; a single point is a dot when its cap is round
/// or square, as a zero-length stroke draws.
fn stroke_polyline(
    shape: *Shape,
    pts: []const Point,
    closed: bool,
    s: Stroke,
) error{OutOfMemory}!void {
    const half = s.width / 2;
    const n = pts.len;
    assert(n > 0);
    assert(half > 0);
    if (n == 1) {
        if (s.cap != .butt) try disc_or_square(shape, pts[0], half, s.cap);
        return;
    }
    const segments = if (closed) n else n - 1;
    for (0..segments) |k| {
        const a = pts[k];
        const b = pts[(k + 1) % n];
        try band(shape, a, b, half);
        // The join at b with the next segment, but at an open path's last point
        if (closed or k + 1 < segments) try join(shape, a, b, pts[(k + 2) % n], half, s);
    }
    if (!closed) {
        try cap(shape, pts[1], pts[0], half, s.cap);
        try cap(shape, pts[n - 2], pts[n - 1], half, s.cap);
    }
}

/// A dash being drawn: where it starts and where it's reached, as one segment.
const Dash = struct {
    start: ?Point = null,
    end: Point = undefined,

    fn reach(d: *Dash, at: Point) void {
        if (d.start == null) d.start = at;
        d.end = at;
    }

    /// Its points, put in `out`: one where it has no length, a dot.
    fn points(d: *const Dash, out: *[2]Point) []const Point {
        const start = d.start.?;
        out.* = .{ start, d.end };
        return if (same(start, d.end)) out[0..1] else out[0..2];
    }
};

/// The dashes of one polyline: its length walked, the pattern's on lengths stroked.
/// Each step along it is a piece of the page's budget, as a pattern of tiny dashes
/// steps nearly without end: past it the rest is passed over.
fn stroke_dashed(
    shape: *Shape,
    pts: []const Point,
    closed: bool,
    s: Stroke,
) error{OutOfMemory}!void {
    var total: f32 = 0;
    for (s.dashes) |d| total += @max(d, 0);
    if (!(total > 0)) return stroke_polyline(shape, pts, closed, s); // All zero: solid
    assert(pts.len > 0);
    assert(s.dashes.len > 0);
    var index: u32 = 0;
    var left = @mod(s.phase, total);
    // Where the phase starts in the pattern
    for (0..dash_max * 2) |_| {
        const d = @max(s.dashes[index], 0);
        if (left < d) break;
        left -= d;
        index = (index + 1) % @as(u32, @intCast(s.dashes.len));
    }
    var remaining = @max(s.dashes[index], 0) - left;
    var on = index % 2 == 0;
    var dash: Dash = .{};
    var dash_points: [2]Point = undefined;
    const n = pts.len;
    const segments = if (closed) n else n - 1;
    for (0..segments) |k| {
        var a = pts[k];
        const b = pts[(k + 1) % n];
        var length = dist(a, b);
        // A segment cut into dashes; bounded by the page's budget, spent each turn
        while (length > 0) {
            if (!shape.spend(1)) return;
            const step = @min(length, remaining);
            const t = step / length;
            const next: Point = .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t };
            if (on) {
                dash.reach(a);
                dash.reach(next);
            }
            length -= step;
            remaining -= step;
            a = next;
            if (remaining <= 0) {
                if (on and dash.start != null) {
                    try stroke_polyline(shape, dash.points(&dash_points), false, s);
                }
                dash = .{};
                on = !on;
                index = (index + 1) % @as(u32, @intCast(s.dashes.len));
                remaining = @max(s.dashes[index], 0);
            }
        }
    }
    if (on and dash.start != null) try stroke_polyline(shape, dash.points(&dash_points), false, s);
}

/// The rectangle a segment's stroke covers, always wound the same way so the bands of
/// a path add up under nonzero instead of cancelling where they cross.
fn band(shape: *Shape, a: Point, b: Point, half: f32) error{OutOfMemory}!void {
    const n = normal(a, b, half);
    try polygon(shape, &.{
        .{ .x = a.x + n.x, .y = a.y + n.y }, .{ .x = b.x + n.x, .y = b.y + n.y },
        .{ .x = b.x - n.x, .y = b.y - n.y }, .{ .x = a.x - n.x, .y = a.y - n.y },
    });
}

/// The join at `b` between the segments `a`–`b` and `b`–`c`: a disc for round, the
/// triangle across the outer corner for bevel, and the miter's point when its length
/// stays within the limit (a bevel past it).
fn join(
    shape: *Shape,
    a: Point,
    b: Point,
    c: Point,
    half: f32,
    s: Stroke,
) error{OutOfMemory}!void {
    if (s.join == .round) return disc_or_square(shape, b, half, .round);
    assert(half > 0);
    assert(s.join != .round);
    const n1 = normal(a, b, half);
    const n2 = normal(b, c, half);
    const turn = cross(sub(b, a), sub(c, b));
    const sign: f32 = if (turn > 0) -1 else 1; // The outer side of the corner
    const p1: Point = .{ .x = b.x + n1.x * sign, .y = b.y + n1.y * sign };
    const p2: Point = .{ .x = b.x + n2.x * sign, .y = b.y + n2.y * sign };
    try polygon(shape, &.{ b, p1, p2 });
    if (s.join != .miter) return;
    const cos = dot(n1, n2) / (half * half);
    const miter_ratio = 1 / @sqrt(@max((1 + cos) / 2, miter_fold_least));
    if (miter_ratio > s.miter_limit) return;
    const mid = norm(.{ .x = n1.x + n2.x, .y = n1.y + n2.y }, half * miter_ratio);
    const tip: Point = .{ .x = b.x + mid.x * sign, .y = b.y + mid.y * sign };
    try polygon(shape, &.{ p1, tip, p2 });
}

/// The cap at `b`, the end of a segment coming from `a`.
fn cap(shape: *Shape, a: Point, b: Point, half: f32, kind: Cap) error{OutOfMemory}!void {
    if (kind == .butt) return;
    if (kind == .round) return disc_or_square(shape, b, half, .round);
    assert(kind == .square);
    assert(half > 0);
    const d = norm(sub(b, a), half);
    const n = normal(a, b, half);
    try polygon(shape, &.{
        .{ .x = b.x + n.x, .y = b.y + n.y },
        .{ .x = b.x + n.x + d.x, .y = b.y + n.y + d.y },
        .{ .x = b.x - n.x + d.x, .y = b.y - n.y + d.y },
        .{ .x = b.x - n.x, .y = b.y - n.y },
    });
}

fn disc_or_square(shape: *Shape, at: Point, half: f32, kind: Cap) error{OutOfMemory}!void {
    assert(kind != .butt);
    assert(half > 0);
    if (kind == .square) {
        return polygon(shape, &.{
            .{ .x = at.x - half, .y = at.y - half }, .{ .x = at.x + half, .y = at.y - half },
            .{ .x = at.x + half, .y = at.y + half }, .{ .x = at.x - half, .y = at.y + half },
        });
    }
    var pts: [round_points]Point = undefined;
    for (&pts, circle) |*p, unit| p.* = .{ .x = at.x + half * unit.x, .y = at.y + half * unit.y };
    try polygon(shape, &pts);
}

/// A polygon's edges, wound positively: reversed when its area is negative.
fn polygon(shape: *Shape, pts: []const Point) error{OutOfMemory}!void {
    assert(pts.len >= 3);
    assert(pts.len <= round_points);
    var area: f32 = 0;
    for (pts, 0..) |a, i| area += cross(a, pts[(i + 1) % pts.len]);
    for (0..pts.len) |i| {
        const a = pts[i];
        const b = pts[(i + 1) % pts.len];
        if (area >= 0) try shape.line(a, b) else try shape.line(b, a);
    }
}

fn bezier(a: Point, b: Point, c: Point, d: Point, t: f32) Point {
    assert(t >= 0);
    assert(t <= 1);
    const u = 1 - t;
    const w0 = u * u * u;
    const w1 = 3 * u * u * t;
    const w2 = 3 * u * t * t;
    const w3 = t * t * t;
    return .{
        .x = w0 * a.x + w1 * b.x + w2 * c.x + w3 * d.x,
        .y = w0 * a.y + w1 * b.y + w2 * c.y + w3 * d.y,
    };
}

/// Whether two points are the one point.
fn same(a: Point, b: Point) bool {
    return a.x == b.x and a.y == b.y;
}

fn sub(a: Point, b: Point) Point {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}

fn dot(a: Point, b: Point) f32 {
    return a.x * b.x + a.y * b.y;
}

fn cross(a: Point, b: Point) f32 {
    return a.x * b.y - a.y * b.x;
}

fn dist(a: Point, b: Point) f32 {
    return @sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y));
}

/// `v` made `length` long; nothing for a vector of no length.
fn norm(v: Point, length: f32) Point {
    const l = @sqrt(dot(v, v));
    if (!(l > 0)) return .{ .x = 0, .y = 0 };
    return .{ .x = v.x / l * length, .y = v.y / l * length };
}

/// The segment's normal, `half` long.
fn normal(a: Point, b: Point, half: f32) Point {
    return norm(.{ .x = a.y - b.y, .y = b.x - a.x }, half);
}

const TestSink = struct {
    pixels: []u8,
    width: u32,

    pub fn run(t: *TestSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        for (x0..x1) |x| t.pixels[y * t.width + x] = @intFromFloat(@round(coverage * 255));
    }
};

/// A test's path, stroked in style `s` into `pixels` through raster `r`.
fn test_stroke(r: *raster.Raster, p: *const Path, s: Stroke, pixels: []u8) !void {
    assert(pixels.len == r.width * r.height);
    assert(p.points.items.len > 0);
    var shape: Shape = .init(std.testing.allocator, r.width, r.height);
    defer shape.edges.deinit(std.testing.allocator);
    try stroke(p, s, &shape);
    @memset(pixels, 0);
    var sink: TestSink = .{ .pixels = pixels, .width = r.width };
    r.draw(&shape, .nonzero, &sink);
}

test "a stroke covers its width, its caps and its dashes" {
    const alloc = std.testing.allocator;
    var r = try raster.Raster.init(alloc, 40, 10);
    defer r.deinit(alloc);
    var path: Path = .{};
    defer path.points.deinit(alloc);
    defer path.contours.deinit(alloc);
    try path.move_to(alloc, .{ .x = 5, .y = 5 });
    try path.line_to(alloc, .{ .x = 35, .y = 5 });
    var pixels: [400]u8 = undefined;
    try test_stroke(&r, &path, .{ .width = 2 }, &pixels);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 20]);
    try std.testing.expectEqual(@as(u8, 0), pixels[2 * 40 + 20]);
    try std.testing.expectEqual(@as(u8, 0), pixels[4 * 40 + 3]); // Butt: nothing before
    try test_stroke(&r, &path, .{ .width = 2, .cap = .square }, &pixels);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 4]); // Square: a half-width on
    try test_stroke(&r, &path, .{ .width = 2, .dashes = &.{ 5, 5 } }, &pixels);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 7]); // On: 5 to 10
    try std.testing.expectEqual(@as(u8, 0), pixels[4 * 40 + 12]); // Off: 10 to 15
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 17]); // On again
}

test "a filled curve and rectangle, and a path with no start, draw safely" {
    const alloc = std.testing.allocator;
    var r = try raster.Raster.init(alloc, 20, 20);
    defer r.deinit(alloc);
    var path: Path = .{};
    defer path.points.deinit(alloc);
    defer path.contours.deinit(alloc);
    path.close(); // Nothing to close yet
    try path.line_to(alloc, .{ .x = 2, .y = 2 }); // Begins a contour
    try path.line_to(alloc, .{ .x = 18, .y = 2 });
    try path.curve_to(alloc, .{ .x = 18, .y = 18 }, .{ .x = 2, .y = 18 }, .{ .x = 2, .y = 2 });
    path.close();
    var shape: Shape = .init(alloc, 20, 20);
    defer shape.edges.deinit(alloc);
    try fill(&path, &shape);
    var pixels: [400]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 20 };
    r.draw(&shape, .nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[8 * 20 + 10]);
    try std.testing.expectEqual(@as(u8, 0), pixels[19 * 20 + 10]);
}

test "a point where the path already is adds nothing, so every corner is joined" {
    const alloc = std.testing.allocator;
    var r = try raster.Raster.init(alloc, 40, 40);
    defer r.deinit(alloc);
    var path: Path = .{};
    defer path.points.deinit(alloc);
    defer path.contours.deinit(alloc);
    // A triangle with a corner given twice, then closed at its start given again: once,
    // each repeat left a corner without its join, a notch in a thick line
    const a: Point = .{ .x = 5, .y = 35 };
    const b: Point = .{ .x = 20, .y = 5 };
    const c: Point = .{ .x = 35, .y = 35 };
    try path.move_to(alloc, a);
    try path.line_to(alloc, b);
    try path.line_to(alloc, b);
    try path.line_to(alloc, c);
    try path.line_to(alloc, a);
    path.close();
    try std.testing.expectEqual(@as(usize, 3), path.points.items.len);
    var repeated: [1600]u8 = undefined;
    try test_stroke(&r, &path, .{ .width = 6 }, &repeated);
    path.clear();
    try path.move_to(alloc, a);
    try path.line_to(alloc, b);
    try path.line_to(alloc, c);
    path.close();
    var plain: [1600]u8 = undefined;
    try test_stroke(&r, &path, .{ .width = 6 }, &plain);
    try std.testing.expectEqualSlices(u8, &plain, &repeated);
    // The miter's tip above the apex, which a corner left unjoined lost
    try std.testing.expect(plain[1 * 40 + 20] > 0);
}

test "a rectangle re made is kept as one, a bowtie or a slanted one never" {
    const alloc = std.testing.allocator;
    var path: Path = .{};
    defer path.points.deinit(alloc);
    defer path.contours.deinit(alloc);
    try path.rectangle(alloc, .{
        .{ .x = 2, .y = 8 }, .{ .x = 6, .y = 8 }, .{ .x = 6, .y = 3 }, .{ .x = 2, .y = 3 },
    });
    const r = path.rectangle_only().?;
    try std.testing.expectEqual(Rectangle{ .x0 = 2, .y0 = 3, .x1 = 6, .y1 = 8 }, r);
    // A second contour: no longer only a rectangle
    try path.line_to(alloc, .{ .x = 9, .y = 9 });
    try std.testing.expect(path.rectangle_only() == null);
    // Points that happen to sit on a box's corners, as a bowtie's do, are no rectangle
    path.clear();
    try path.move_to(alloc, .{ .x = 0, .y = 0 });
    try path.line_to(alloc, .{ .x = 10, .y = 10 });
    try path.line_to(alloc, .{ .x = 10, .y = 0 });
    try path.line_to(alloc, .{ .x = 0, .y = 10 });
    path.close();
    try std.testing.expect(path.rectangle_only() == null);
    // Nor a line folded back on itself, which runs across twice
    path.clear();
    try path.move_to(alloc, .{ .x = 0, .y = 0 });
    try path.line_to(alloc, .{ .x = 2, .y = 0 });
    try path.line_to(alloc, .{ .x = 2, .y = 2 });
    try path.line_to(alloc, .{ .x = 2, .y = 1 });
    try std.testing.expect(path.rectangle_only() == null);
    // Four corners drawn by lines, back to the start, are one
    path.clear();
    try path.move_to(alloc, .{ .x = 1, .y = 1 });
    try path.line_to(alloc, .{ .x = 1, .y = 4 });
    try path.line_to(alloc, .{ .x = 5, .y = 4 });
    try path.line_to(alloc, .{ .x = 5, .y = 1 });
    try path.line_to(alloc, .{ .x = 1, .y = 1 });
    const lined = path.rectangle_only().?;
    try std.testing.expectEqual(Rectangle{ .x0 = 1, .y0 = 1, .x1 = 5, .y1 = 4 }, lined);
    // A rectangle turned a little is a polygon
    path.clear();
    try path.rectangle(alloc, .{
        .{ .x = 0, .y = 0 }, .{ .x = 4, .y = 1 }, .{ .x = 3, .y = 5 }, .{ .x = -1, .y = 4 },
    });
    try std.testing.expect(path.rectangle_only() == null);
}
