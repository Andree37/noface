//! A path as a page builds it (ISO 32000-1, 8.5.2): moves, lines, Bézier curves and
//! rectangles, each point put through the current transformation as it's added (the
//! transform can't change while a path is built), curves cut into lines short enough
//! to look round. Filling hands its edges to the raster; stroking turns each segment
//! into a band of the line's width, with caps, joins and dashes, and fills those.
const std = @import("std");
const assert = std.debug.assert;
const raster = @import("raster.zig");
const Point = raster.Point;
const Raster = raster.Raster;

/// The most lines a curve is cut into: a page-wide circle stays round at this many.
pub const curve_segments_max = 64;
/// A curve is cut so each line spans about this many pixels.
const curve_step_px = 3;
/// The most dash lengths a pattern may give; a longer one is drawn solid.
pub const dash_max = 16;
/// Points around a round join or cap, at most.
const round_points = 16;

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

pub const Path = struct {
    points: std.ArrayList(Point) = .empty,
    /// Each contour's first point and whether it was closed.
    contours: std.ArrayList(Contour) = .empty,
    current: ?Point = null,

    const Contour = struct { start: u32, closed: bool = false };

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
        if (p.current == null) return p.move_to(alloc, to); // A line with no start begins one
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
        const from = p.current orelse return p.move_to(alloc, to);
        const length = dist(from, c1) + dist(c1, c2) + dist(c2, to);
        const wanted = @ceil(length / curve_step_px);
        const n: u32 = if (wanted >= 1 and wanted <= curve_segments_max)
            @intFromFloat(wanted)
        else if (wanted > curve_segments_max) curve_segments_max else 1;
        assert(n <= curve_segments_max);
        for (1..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            try p.points.append(alloc, bezier(from, c1, c2, to, t));
        }
        p.current = to;
        assert(n >= 1);
    }

    pub fn close(p: *Path) void {
        if (p.contours.items.len == 0) return; // Nothing drawn yet: nothing to close
        const last = &p.contours.items[p.contours.items.len - 1];
        last.closed = true;
        p.current = p.points.items[last.start];
    }

    /// The path's inside as a shape the raster draws (raster.zig `Raster.draw`).
    pub fn filled(p: *const Path) Filled {
        return .{ .path = p };
    }

    /// The path's stroke in style `s` as a shape the raster draws.
    pub fn stroked(p: *const Path, s: Stroke) Stroked {
        assert(s.width > 0);
        return .{ .path = p, .stroke = s };
    }

    fn contour_points(p: *const Path, i: usize) []const Point { // usize: an index into a list
        const start = p.contours.items[i].start;
        const contours = p.contours.items;
        const end = if (i + 1 < contours.len) contours[i + 1].start else p.points.items.len;
        return p.points.items[start..end];
    }
};

/// A path's inside: every contour closed, as filling closes them. Borrows the path,
/// which stays as it is while it's drawn.
pub const Filled = struct {
    path: *const Path,

    pub fn edges(f: Filled, r: *Raster) void {
        const p = f.path;
        assert(p.contours.items.len <= p.points.items.len); // Each began with its point
        for (p.contours.items, 0..) |c, i| {
            const pts = p.contour_points(i);
            assert(c.start < p.points.items.len or pts.len == 0);
            for (pts, 0..) |a, k| r.line(a, pts[(k + 1) % pts.len]);
        }
    }
};

/// A path's stroke: each contour's segments, dashed when asked, as bands with their
/// joins and caps, to be filled by the nonzero rule. Borrows the path and the dashes,
/// which stay as they are while it's drawn.
pub const Stroked = struct {
    path: *const Path,
    stroke: Stroke,

    pub fn edges(t: Stroked, r: *Raster) void {
        const p = t.path;
        const s = t.stroke;
        assert(s.width > 0);
        for (p.contours.items, 0..) |c, i| {
            const pts = p.contour_points(i);
            assert(pts.len <= p.points.items.len);
            if (pts.len == 0) continue;
            if (s.dashes.len == 0 or s.dashes.len > dash_max) {
                stroke_polyline(r, pts, c.closed, s);
            } else stroke_dashed(r, pts, c.closed, s);
        }
    }
};

/// One polyline's bands, joins and caps; a single point is a dot when its cap is round
/// or square, as a zero-length stroke draws.
fn stroke_polyline(r: *Raster, pts: []const Point, closed: bool, s: Stroke) void {
    const half = s.width / 2;
    const n = pts.len;
    assert(n > 0);
    assert(half > 0);
    if (n == 1 or (n == 2 and dist(pts[0], pts[1]) == 0)) {
        if (s.cap != .butt) disc_or_square(r, pts[0], half, s.cap);
        return;
    }
    const segments = if (closed) n else n - 1;
    for (0..segments) |k| {
        const a = pts[k];
        const b = pts[(k + 1) % n];
        if (dist(a, b) == 0) continue;
        band(r, a, b, half);
        // The join at b with the next segment, but at an open path's last point
        if (closed or k + 1 < segments) join(r, a, b, pts[(k + 2) % n], half, s);
    }
    if (!closed) {
        cap(r, pts[1], pts[0], half, s.cap);
        cap(r, pts[n - 2], pts[n - 1], half, s.cap);
    }
}

/// The dashes of one polyline: its length walked, the pattern's on lengths stroked.
fn stroke_dashed(r: *Raster, pts: []const Point, closed: bool, s: Stroke) void {
    var total: f32 = 0;
    for (s.dashes) |d| total += @max(d, 0);
    if (!(total > 0)) return stroke_polyline(r, pts, closed, s); // All zero: solid
    assert(s.dashes.len <= dash_max);
    assert(pts.len > 0);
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
    var dash: [2]Point = undefined;
    var dash_started = false;
    const n = pts.len;
    const segments = if (closed) n else n - 1;
    for (0..segments) |k| {
        var a = pts[k];
        const b = pts[(k + 1) % n];
        var seg = dist(a, b);
        // A segment cut into dashes; bounded by the pattern's turns along it
        for (0..4096) |_| {
            if (seg <= 0) break;
            const step = @min(seg, remaining);
            const t = step / seg;
            const next: Point = .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t };
            if (on) {
                if (!dash_started) dash[0] = a;
                dash_started = true;
                dash[1] = next;
            }
            seg -= step;
            remaining -= step;
            a = next;
            if (remaining <= 0) {
                if (on and dash_started) stroke_polyline(r, &dash, false, s);
                dash_started = false;
                on = !on;
                index = (index + 1) % @as(u32, @intCast(s.dashes.len));
                remaining = @max(s.dashes[index], 0);
            }
        }
    }
    if (on and dash_started) stroke_polyline(r, &dash, false, s);
}

/// The rectangle a segment's stroke covers, always wound the same way so the bands of
/// a path add up under nonzero instead of cancelling where they cross.
fn band(r: *Raster, a: Point, b: Point, half: f32) void {
    const n = normal(a, b, half);
    polygon(r, &.{
        .{ .x = a.x + n.x, .y = a.y + n.y }, .{ .x = b.x + n.x, .y = b.y + n.y },
        .{ .x = b.x - n.x, .y = b.y - n.y }, .{ .x = a.x - n.x, .y = a.y - n.y },
    });
}

/// The join at `b` between the segments `a`–`b` and `b`–`c`: a disc for round, the
/// triangle across the outer corner for bevel, and the miter's point when its length
/// stays within the limit (a bevel past it).
fn join(r: *Raster, a: Point, b: Point, c: Point, half: f32, s: Stroke) void {
    if (dist(b, c) == 0) return;
    if (s.join == .round) return disc_or_square(r, b, half, .round);
    assert(half > 0);
    assert(s.join != .round);
    const n1 = normal(a, b, half);
    const n2 = normal(b, c, half);
    const turn = cross(sub(b, a), sub(c, b));
    const sign: f32 = if (turn > 0) -1 else 1; // The outer side of the corner
    const p1: Point = .{ .x = b.x + n1.x * sign, .y = b.y + n1.y * sign };
    const p2: Point = .{ .x = b.x + n2.x * sign, .y = b.y + n2.y * sign };
    polygon(r, &.{ b, p1, p2 });
    if (s.join != .miter) return;
    const cos = dot(n1, n2) / (half * half);
    const miter_ratio = 1 / @sqrt(@max((1 + cos) / 2, 1e-6));
    if (miter_ratio > s.miter_limit) return;
    const mid = norm(.{ .x = n1.x + n2.x, .y = n1.y + n2.y }, half * miter_ratio);
    const tip: Point = .{ .x = b.x + mid.x * sign, .y = b.y + mid.y * sign };
    polygon(r, &.{ p1, tip, p2 });
}

/// The cap at `b`, the end of a segment coming from `a`.
fn cap(r: *Raster, a: Point, b: Point, half: f32, kind: Cap) void {
    if (kind == .butt or dist(a, b) == 0) return;
    if (kind == .round) return disc_or_square(r, b, half, .round);
    assert(kind == .square);
    assert(half > 0);
    const d = norm(sub(b, a), half);
    const n = normal(a, b, half);
    polygon(r, &.{
        .{ .x = b.x + n.x, .y = b.y + n.y },
        .{ .x = b.x + n.x + d.x, .y = b.y + n.y + d.y },
        .{ .x = b.x - n.x + d.x, .y = b.y - n.y + d.y },
        .{ .x = b.x - n.x, .y = b.y - n.y },
    });
}

fn disc_or_square(r: *Raster, at: Point, half: f32, kind: Cap) void {
    assert(kind != .butt);
    assert(half > 0);
    var pts: [round_points]Point = undefined;
    if (kind == .square) {
        polygon(r, &.{
            .{ .x = at.x - half, .y = at.y - half }, .{ .x = at.x + half, .y = at.y - half },
            .{ .x = at.x + half, .y = at.y + half }, .{ .x = at.x - half, .y = at.y + half },
        });
        return;
    }
    for (&pts, 0..) |*p, i| {
        const angle = @as(f32, @floatFromInt(i)) / round_points * 2 * std.math.pi;
        p.* = .{ .x = at.x + half * @cos(angle), .y = at.y + half * @sin(angle) };
    }
    polygon(r, &pts);
}

/// A polygon's edges, wound positively: reversed when its area is negative.
fn polygon(r: *Raster, pts: []const Point) void {
    assert(pts.len >= 3);
    assert(pts.len <= round_points);
    var area: f32 = 0;
    for (pts, 0..) |a, i| area += cross(a, pts[(i + 1) % pts.len]);
    for (0..pts.len) |i| {
        const a = pts[i];
        const b = pts[(i + 1) % pts.len];
        if (area >= 0) r.line(a, b) else r.line(b, a);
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

test "a stroke covers its width, its caps and its dashes" {
    const alloc = std.testing.allocator;
    var r = try Raster.init(alloc, 40, 10);
    defer r.deinit(alloc);
    var path: Path = .{};
    defer path.points.deinit(alloc);
    defer path.contours.deinit(alloc);
    try path.move_to(alloc, .{ .x = 5, .y = 5 });
    try path.line_to(alloc, .{ .x = 35, .y = 5 });
    var pixels: [400]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 40 };
    r.draw(path.stroked(.{ .width = 2 }), .nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 20]);
    try std.testing.expectEqual(@as(u8, 0), pixels[2 * 40 + 20]);
    try std.testing.expectEqual(@as(u8, 0), pixels[4 * 40 + 3]); // Butt: nothing before
    @memset(&pixels, 0);
    r.draw(path.stroked(.{ .width = 2, .cap = .square }), .nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 4]); // Square: a half-width on
    @memset(&pixels, 0);
    r.draw(path.stroked(.{ .width = 2, .dashes = &.{ 5, 5 } }), .nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 7]); // On: 5 to 10
    try std.testing.expectEqual(@as(u8, 0), pixels[4 * 40 + 12]); // Off: 10 to 15
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 17]); // On again
}

test "a filled curve and rectangle, and a path with no start, draw safely" {
    const alloc = std.testing.allocator;
    var r = try Raster.init(alloc, 20, 20);
    defer r.deinit(alloc);
    var path: Path = .{};
    defer path.points.deinit(alloc);
    defer path.contours.deinit(alloc);
    path.close(); // Nothing to close yet
    try path.line_to(alloc, .{ .x = 2, .y = 2 }); // Begins a contour
    try path.line_to(alloc, .{ .x = 18, .y = 2 });
    try path.curve_to(alloc, .{ .x = 18, .y = 18 }, .{ .x = 2, .y = 18 }, .{ .x = 2, .y = 2 });
    path.close();
    var pixels: [400]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 20 };
    r.draw(path.filled(), .nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[8 * 20 + 10]);
    try std.testing.expectEqual(@as(u8, 0), pixels[19 * 20 + 10]);
}
