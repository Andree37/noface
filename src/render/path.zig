//! A path as a page builds it (ISO 32000-1, 8.5.2): moves, lines, Bézier curves and
//! rectangles, each point put through the current transformation as it's added (the
//! transform can't change while a path is built), curves cut into lines short enough
//! to look round, and a point where the path already is left out, so no line drawn has
//! no length. Each contour counts the segments the page gave it all the same, as a
//! subpath of segments of no length is stroked (8.5.3.2: a dot with round caps, nothing
//! with others) where one of a move alone never is, and a move straight after a move
//! takes its place (8.5.2.1). A rectangle (`re`) is kept as one, and four corners drawn
//! by lines are one only when their sides run across and down by turns, so a clip by
//! either is a rectangle of pixels and a bowtie never is. Filling hands its edges to a
//! raster's shape (raster.zig); stroking turns each segment into a band of the line's
//! width, with caps, joins and dashes, each dash a polyline of its own turning corners
//! as the path does, and hands those.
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
/// The work a step along a dash pattern takes, a dash begun or ended at each, as much
/// as blending a dozen or so pixels, measured: its edges are work of their own.
const dash_step_work = 16;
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
    for (&points, 0..) |*point, i| {
        const angle = @as(f32, @floatFromInt(i)) / round_points * 2 * std.math.pi;
        point.* = .{ .x = @cos(angle), .y = @sin(angle) };
    }
    break :points points;
};

/// The miter limit a page starts with (ISO 32000-1, 8.4.1, table 52).
pub const miter_limit_default = 10;

pub const Cap = enum { butt, round, square };
pub const Join = enum { miter, round, bevel };

pub const Stroke = struct {
    width: f32, // In pixels: a hairline's is 1
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f32 = miter_limit_default,
    dashes: []const f32 = &.{}, // In pixels, on and off in turn
    phase: f32 = 0,
};

/// A rectangle lying square to the page, in device pixels: its least and most x and y.
pub const Rectangle = struct { x0: f32, y0: f32, x1: f32, y1: f32 };

pub const Path = struct {
    points: std.ArrayList(Point) = .empty,
    /// Each contour's first point, its segments, whether it was closed, and the
    /// rectangle it is when `re` made it one lying square to the page.
    contours: std.ArrayList(Contour) = .empty,
    /// Where the path is: its last point. None before the first.
    current: ?Point = null,

    const Contour = struct {
        start: u32,
        /// The segments the page gave it, those of no length too, its closing one
        /// counted: none for a move alone, which is never stroked.
        segments: u32 = 0,
        closed: bool = false,
        rectangle: ?Rectangle = null,
    };

    pub fn clear(path: *Path) void {
        path.points.clearRetainingCapacity();
        path.contours.clearRetainingCapacity();
        path.current = null;
    }

    /// A move begins a contour; one straight after a move, nothing between, takes the
    /// place of the contour that move began, which holds its point alone (8.5.2.1).
    pub fn move_to(path: *Path, alloc: std.mem.Allocator, at: Point) error{OutOfMemory}!void {
        path.current = at;
        const contours = path.contours.items;
        if (contours.len > 0) {
            const last = &contours[contours.len - 1];
            if (last.segments == 0 and !last.closed) {
                assert(last.start + 1 == path.points.items.len); // Its point alone
                assert(last.rectangle == null); // A rectangle is closed
                path.points.items[last.start] = at;
                return;
            }
        }
        try path.contours.append(alloc, .{ .start = @intCast(path.points.items.len) });
        try path.points.append(alloc, at);
        assert(path.contours.items.len > 0);
    }

    pub fn line_to(path: *Path, alloc: std.mem.Allocator, to: Point) error{OutOfMemory}!void {
        const from = try path.start_of(alloc, to) orelse return;
        path.segment_counted();
        assert(path.current != null);
        if (same(from, to)) return; // There already: a segment, but no line
        try path.points.append(alloc, to);
        path.current = to;
        assert(path.points.items.len > 0);
    }

    /// One more segment for the open contour, which `start_of` made sure of.
    fn segment_counted(path: *Path) void {
        const contours = path.contours.items;
        assert(contours.len > 0);
        const last = &contours[contours.len - 1];
        assert(!last.closed);
        last.segments += 1;
    }

    /// A cubic Bézier from the current point through `control_first` and `control_second`
    /// to `to`, as lines.
    pub fn curve_to(
        path: *Path,
        alloc: std.mem.Allocator,
        control_first: Point,
        control_second: Point,
        to: Point,
    ) error{OutOfMemory}!void {
        const from = try path.start_of(alloc, to) orelse return;
        path.segment_counted();
        const length = dist(from, control_first) + dist(control_first, control_second) +
            dist(control_second, to);
        const wanted = @ceil(length / curve_step_px);
        const pieces: u32 = if (wanted >= 1 and wanted <= curve_segments_max)
            @intFromFloat(wanted)
        else if (wanted > curve_segments_max) curve_segments_max else 1;
        assert(pieces <= curve_segments_max);
        var last = from;
        for (1..pieces + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(pieces));
            const on_curve = bezier(from, control_first, control_second, to, t);
            if (same(on_curve, last)) continue; // There already: no segment
            try path.points.append(alloc, on_curve);
            last = on_curve;
        }
        path.current = last;
        assert(pieces >= 1);
    }

    /// Where a segment to `to` starts: the current point, in a new contour when the
    /// last was closed (8.5.2.1); null for none, where `to` begins a contour instead.
    fn start_of(path: *Path, alloc: std.mem.Allocator, to: Point) error{OutOfMemory}!?Point {
        const at = path.current orelse {
            try path.move_to(alloc, to); // A segment with no start begins one at its end
            return null;
        };
        const contours = path.contours.items;
        assert(contours.len > 0); // A current point began one
        if (contours[contours.len - 1].closed) try path.move_to(alloc, at);
        assert(!path.contours.items[path.contours.items.len - 1].closed);
        return at;
    }

    /// Closes the last contour back to its start, which it joins: a last point at the
    /// start already is left out, as the closing segment reaches it. The closing
    /// segment is one of its segments, so a point closed alone is stroked as a dot.
    pub fn close(path: *Path) void {
        if (path.contours.items.len == 0) return; // Nothing drawn yet: nothing to close
        const last = &path.contours.items[path.contours.items.len - 1];
        assert(last.start < path.points.items.len); // It began with its point
        const start = path.points.items[last.start];
        if (path.points.items.len - last.start > 1) {
            if (same(path.points.items[path.points.items.len - 1], start)) _ = path.points.pop();
        }
        if (!last.closed) last.segments += 1;
        last.closed = true;
        path.current = start;
        assert(path.points.items.len > last.start);
    }

    /// `re`'s rectangle, its corners `corners` in turn through the transform, a closed
    /// contour of its own, kept as a rectangle when it lies square to the page: each
    /// side running across or down.
    pub fn rectangle(
        path: *Path,
        alloc: std.mem.Allocator,
        corners: [4]Point,
    ) error{OutOfMemory}!void {
        try path.move_to(alloc, corners[0]);
        for (corners[1..]) |corner| try path.line_to(alloc, corner);
        path.close();
        const contour = &path.contours.items[path.contours.items.len - 1];
        contour.rectangle = square_to_page(corners);
        assert(contour.closed);
        assert(path.points.items.len - contour.start <= corners.len); // Its corners at most
    }

    /// The rectangle the path is, lying square to the page, when it's that and nothing
    /// else: one `re` made, or four corners given in turn, each side running across
    /// and down by turns, as producers draw a page's frame by lines.
    pub fn rectangle_only(path: *const Path) ?Rectangle {
        if (path.contours.items.len != 1) return null;
        if (path.contours.items[0].rectangle) |kept| {
            assert(kept.x0 <= kept.x1);
            assert(kept.y0 <= kept.y1);
            return kept;
        }
        const points = path.contour_points(0);
        // Back at its start without closing: that point is the start again
        const back = points.len == 5 and same(points[0], points[4]);
        const corners = if (back) points[0..4] else points;
        if (corners.len != 4) return null;
        return turning_rectangle(corners[0..4].*);
    }

    // usize: an index into a list
    fn contour_points(path: *const Path, index: usize) []const Point {
        const start = path.contours.items[index].start;
        const contours = path.contours.items;
        const end = if (index + 1 < contours.len)
            contours[index + 1].start
        else
            path.points.items.len;
        return path.points.items[start..end];
    }
};

/// The rectangle `corners` bound when each side runs straight across or down, as
/// a rectangle's do through a transform that neither turns it nor slants it but by
/// quarter turns; null for any other, or a corner no number gives.
fn square_to_page(corners: [4]Point) ?Rectangle {
    for (corners, 0..) |corner, i| {
        const next_corner = corners[(i + 1) % corners.len];
        if (!std.math.isFinite(corner.x) or !std.math.isFinite(corner.y)) return null;
        // A side running aslant
        if (corner.x != next_corner.x and corner.y != next_corner.y) return null;
    }
    const bounds: Rectangle = .{
        .x0 = @min(@min(corners[0].x, corners[1].x), @min(corners[2].x, corners[3].x)),
        .y0 = @min(@min(corners[0].y, corners[1].y), @min(corners[2].y, corners[3].y)),
        .x1 = @max(@max(corners[0].x, corners[1].x), @max(corners[2].x, corners[3].x)),
        .y1 = @max(@max(corners[0].y, corners[1].y), @max(corners[2].y, corners[3].y)),
    };
    assert(bounds.x0 <= bounds.x1);
    assert(bounds.y0 <= bounds.y1);
    return bounds;
}

/// The rectangle four corners in turn make when their sides run across and down by
/// turns, none of no length: so each corner is one, and the four close a rectangle.
/// Null for any other four points: a bowtie's sit on a box's corners but run aslant,
/// and a line folded back on itself runs across twice.
fn turning_rectangle(corners: [4]Point) ?Rectangle {
    var across: [4]bool = undefined;
    for (corners, &across, 0..) |corner, *side, i| {
        const next_corner = corners[(i + 1) % corners.len];
        if (corner.y == next_corner.y and corner.x != next_corner.x) {
            side.* = true;
        } else if (corner.x == next_corner.x and corner.y != next_corner.y) {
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
pub fn fill(path: *const Path, shape: *Shape) error{OutOfMemory}!void {
    assert(path.contours.items.len <= path.points.items.len); // Each began with its point
    for (path.contours.items, 0..) |contour, i| {
        const points = path.contour_points(i);
        assert(contour.start < path.points.items.len);
        for (points, 0..) |point, k| try shape.line(point, points[(k + 1) % points.len]);
    }
}

/// The path's stroke in `style`: each contour's segments, dashed when asked, as bands
/// with their joins and caps, added to `shape` to be filled by the nonzero rule. A
/// contour of a move alone draws nothing, and one whose segments have no length a dot
/// with round caps alone (8.5.3.2), as the way a cap faces would be anyone's guess.
pub fn stroke(path: *const Path, style: Stroke, shape: *Shape) error{OutOfMemory}!void {
    assert(style.width > 0);
    assert(style.dashes.len <= dash_max); // A longer pattern is drawn solid, as it's set
    for (path.contours.items, 0..) |contour, index| {
        const points = path.contour_points(index);
        assert(points.len > 0); // Each began with its point
        if (contour.segments == 0) continue; // A move alone
        if (points.len == 1) {
            // Its segments all of no length
            if (style.cap == .round) try disc(shape, points[0], style.width / 2);
        } else if (style.dashes.len == 0) {
            try stroke_polyline(shape, points, contour.closed, style);
        } else try stroke_dashed(shape, points, contour.closed, style);
    }
}

/// One polyline's bands, joins and caps, its points two at least, none where the one
/// before it is.
fn stroke_polyline(
    shape: *Shape,
    points: []const Point,
    closed: bool,
    style: Stroke,
) error{OutOfMemory}!void {
    const half = style.width / 2;
    const count = points.len;
    assert(count >= 2);
    assert(half > 0);
    const segments = if (closed) count else count - 1;
    for (0..segments) |k| {
        const start = points[k];
        const end = points[(k + 1) % count];
        try band(shape, start, end, half);
        // The join at `end` with the next segment, but at an open path's last point
        if (closed or k + 1 < segments) {
            try join(shape, start, end, points[(k + 2) % count], half, style);
        }
    }
    if (!closed) {
        try cap(shape, points[1], points[0], half, style.cap);
        try cap(shape, points[count - 2], points[count - 1], half, style.cap);
    }
}

/// A dash being drawn: the points it has passed, from where it starts, each corner of
/// the path it turns, to where it's reached; and which way the path ran where it
/// started, the way its caps face when it has no length.
const Dash = struct {
    points: std.ArrayList(Point) = .empty,
    along: Point = undefined,

    /// The dash carried on to `at`, on a segment running `along`.
    fn reach(
        dash: *Dash,
        alloc: std.mem.Allocator,
        at: Point,
        along: Point,
    ) error{OutOfMemory}!void {
        const count = dash.points.items.len;
        assert(!same(along, .{ .x = 0, .y = 0 })); // A segment's way: it has a length
        if (count == 0) dash.along = along;
        if (count > 0 and same(dash.points.items[count - 1], at)) return; // There already
        try dash.points.append(alloc, at);
        assert(dash.points.items.len > count);
    }

    /// Its stroke in `style`, then emptied for the next: a polyline, or a dot where it
    /// has no length, its caps facing the way the path ran.
    fn stroke(dash: *Dash, shape: *Shape, style: Stroke) error{OutOfMemory}!void {
        const points = dash.points.items;
        assert(points.len > 0);
        if (points.len == 1) {
            try caps_alone(shape, points[0], dash.along, style.width / 2, style.cap);
        } else try stroke_polyline(shape, points, false, style);
        dash.points.clearRetainingCapacity();
        assert(dash.points.items.len == 0);
    }
};

/// The dashes of one polyline: its length walked, the pattern's on lengths stroked,
/// each a polyline turning the corners it reaches. Each step along it is work for the
/// page's budget, as a pattern of tiny dashes steps nearly without end: past it the
/// rest is passed over.
fn stroke_dashed(
    shape: *Shape,
    points: []const Point,
    closed: bool,
    style: Stroke,
) error{OutOfMemory}!void {
    var total: f32 = 0;
    for (style.dashes) |length| total += @max(length, 0);
    if (!(total > 0)) return stroke_polyline(shape, points, closed, style); // All zero: solid
    assert(points.len >= 2);
    assert(style.dashes.len > 0);
    const lengths: u32 = @intCast(style.dashes.len);
    var index: u32 = 0;
    var left = @mod(style.phase, total);
    // Where the phase starts in the pattern: within an entry, or at its start, a dash
    // of no length there a dot
    for (0..dash_max * 2) |_| {
        const length = @max(style.dashes[index], 0);
        if (left < length or left == 0) break;
        left -= length;
        index = (index + 1) % lengths;
    }
    var remaining = @max(style.dashes[index], 0) - left;
    var on = index % 2 == 0;
    var dash: Dash = .{};
    defer dash.points.deinit(shape.work);
    const count = points.len;
    const segments = if (closed) count else count - 1;
    for (0..segments) |k| {
        var start = points[k];
        const end = points[(k + 1) % count];
        const along = sub(end, start);
        var length = dist(start, end);
        // A segment cut into dashes; bounded by the page's budget, spent each turn
        while (length > 0) {
            if (!shape.spend(dash_step_work)) return;
            const step = @min(length, remaining);
            const fraction = step / length;
            const next: Point = .{
                .x = start.x + (end.x - start.x) * fraction,
                .y = start.y + (end.y - start.y) * fraction,
            };
            if (on) {
                try dash.reach(shape.work, start, along);
                try dash.reach(shape.work, next, along);
            }
            length -= step;
            remaining -= step;
            start = next;
            if (remaining <= 0) {
                if (on and dash.points.items.len > 0) try dash.stroke(shape, style);
                on = !on;
                index = (index + 1) % lengths;
                remaining = @max(style.dashes[index], 0);
            }
        }
    }
    if (on and dash.points.items.len > 0) try dash.stroke(shape, style);
}

/// The rectangle a segment's stroke covers, always wound the same way so the bands of
/// a path add up under nonzero instead of cancelling where they cross.
fn band(shape: *Shape, a: Point, b: Point, half: f32) error{OutOfMemory}!void {
    const side = normal(a, b, half);
    try polygon(shape, &.{
        .{ .x = a.x + side.x, .y = a.y + side.y }, .{ .x = b.x + side.x, .y = b.y + side.y },
        .{ .x = b.x - side.x, .y = b.y - side.y }, .{ .x = a.x - side.x, .y = a.y - side.y },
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
    style: Stroke,
) error{OutOfMemory}!void {
    switch (style.join) {
        .round => return disc(shape, b, half),
        .miter, .bevel => {},
    }
    assert(half > 0);
    const normal_in = normal(a, b, half);
    const normal_out = normal(b, c, half);
    const turn = cross(sub(b, a), sub(c, b));
    const sign: f32 = if (turn > 0) -1 else 1; // The outer side of the corner
    const corner_in: Point = .{ .x = b.x + normal_in.x * sign, .y = b.y + normal_in.y * sign };
    const corner_out: Point = .{ .x = b.x + normal_out.x * sign, .y = b.y + normal_out.y * sign };
    try polygon(shape, &.{ b, corner_in, corner_out });
    if (style.join == .bevel) return;
    assert(style.join == .miter);
    const cosine = dot(normal_in, normal_out) / (half * half);
    const miter_ratio = 1 / @sqrt(@max((1 + cosine) / 2, miter_fold_least));
    if (miter_ratio > style.miter_limit) return;
    const middle = norm(.{
        .x = normal_in.x + normal_out.x,
        .y = normal_in.y + normal_out.y,
    }, half * miter_ratio);
    const tip: Point = .{ .x = b.x + middle.x * sign, .y = b.y + middle.y * sign };
    try polygon(shape, &.{ corner_in, tip, corner_out });
}

/// The cap at `b`, the end of a segment coming from `a`.
fn cap(shape: *Shape, a: Point, b: Point, half: f32, kind: Cap) error{OutOfMemory}!void {
    assert(half > 0);
    assert(!same(a, b)); // A segment, its way known
    switch (kind) {
        .butt => {},
        .round => try disc(shape, b, half),
        .square => try square(shape, b, sub(b, a), half, .ahead),
    }
}

/// A dash of no length at `at`, on a path running `along`: both its caps, a disc for
/// round, a square facing the path's way for square (its two halves, each a cap
/// standing out from the point), nothing for butt.
fn caps_alone(
    shape: *Shape,
    at: Point,
    along: Point,
    half: f32,
    kind: Cap,
) error{OutOfMemory}!void {
    assert(half > 0);
    assert(!same(along, .{ .x = 0, .y = 0 })); // A segment's, of some length
    switch (kind) {
        .butt => {},
        .round => try disc(shape, at, half),
        .square => try square(shape, at, along, half, .both_ways),
    }
}

/// How far a square cap reaches along the path from its point: ahead alone, the cap
/// at a line's end, or both ways, a dash of no length's two caps as one square.
const Reach = enum { ahead, both_ways };

/// A square cap at `at` facing `along`: `half` to each side, and `half` ahead of the
/// point, or behind it too.
fn square(
    shape: *Shape,
    at: Point,
    along: Point,
    half: f32,
    reach: Reach,
) error{OutOfMemory}!void {
    assert(half > 0);
    assert(!same(along, .{ .x = 0, .y = 0 })); // A segment's way: it has a length
    const ahead = norm(along, half);
    const side = norm(.{ .x = -along.y, .y = along.x }, half);
    const back: Point = switch (reach) {
        .ahead => .{ .x = 0, .y = 0 },
        .both_ways => .{ .x = -ahead.x, .y = -ahead.y },
    };
    try polygon(shape, &.{
        .{ .x = at.x + side.x + back.x, .y = at.y + side.y + back.y },
        .{ .x = at.x + side.x + ahead.x, .y = at.y + side.y + ahead.y },
        .{ .x = at.x - side.x + ahead.x, .y = at.y - side.y + ahead.y },
        .{ .x = at.x - side.x + back.x, .y = at.y - side.y + back.y },
    });
}

/// A disc `half` across each way at `at`: a round join or cap, or a round dot.
fn disc(shape: *Shape, at: Point, half: f32) error{OutOfMemory}!void {
    assert(half > 0);
    var points: [round_points]Point = undefined;
    for (&points, circle) |*point, unit| {
        point.* = .{ .x = at.x + half * unit.x, .y = at.y + half * unit.y };
    }
    try polygon(shape, &points);
    assert(points.len == round_points);
}

/// A polygon's edges, wound positively: reversed when its area is negative.
fn polygon(shape: *Shape, points: []const Point) error{OutOfMemory}!void {
    assert(points.len >= 3);
    assert(points.len <= round_points);
    var area: f32 = 0;
    for (points, 0..) |point, i| area += cross(point, points[(i + 1) % points.len]);
    for (0..points.len) |i| {
        const start = points[i];
        const end = points[(i + 1) % points.len];
        if (area >= 0) try shape.line(start, end) else try shape.line(end, start);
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

/// `vector` made `length` long; nothing for a vector of no length.
fn norm(vector: Point, length: f32) Point {
    const length_now = @sqrt(dot(vector, vector));
    if (!(length_now > 0)) return .{ .x = 0, .y = 0 };
    return .{ .x = vector.x / length_now * length, .y = vector.y / length_now * length };
}

/// The segment's normal, `half` long.
fn normal(a: Point, b: Point, half: f32) Point {
    return norm(.{ .x = a.y - b.y, .y = b.x - a.x }, half);
}

const TestSink = struct {
    pixels: []u8,
    width: u32,

    pub fn run(sink: *TestSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        for (x0..x1) |x| sink.pixels[y * sink.width + x] = @intFromFloat(@round(coverage * 255));
    }
};

/// A test's path, stroked in `style` into `pixels` through `shape_raster`.
fn test_stroke(shape_raster: *raster.Raster, path: *const Path, style: Stroke, pixels: []u8) !void {
    assert(pixels.len == shape_raster.width * shape_raster.height);
    assert(path.points.items.len > 0);
    var shape: Shape = .init(std.testing.allocator, shape_raster.width, shape_raster.height, null);
    defer shape.edges.deinit(std.testing.allocator);
    try stroke(path, style, &shape);
    @memset(pixels, 0);
    var sink: TestSink = .{ .pixels = pixels, .width = shape_raster.width };
    shape_raster.draw(&shape, .nonzero, .blended, &sink);
}

test "a stroke covers its width, its caps and its dashes" {
    const alloc = std.testing.allocator;
    var shape_raster = try raster.Raster.init(alloc, 40, 10);
    defer shape_raster.deinit(alloc);
    var path: Path = .{};
    defer path.points.deinit(alloc);
    defer path.contours.deinit(alloc);
    try path.move_to(alloc, .{ .x = 5, .y = 5 });
    try path.line_to(alloc, .{ .x = 35, .y = 5 });
    var pixels: [400]u8 = undefined;
    try test_stroke(&shape_raster, &path, .{ .width = 2 }, &pixels);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 20]);
    try std.testing.expectEqual(@as(u8, 0), pixels[2 * 40 + 20]);
    try std.testing.expectEqual(@as(u8, 0), pixels[4 * 40 + 3]); // Butt: nothing before
    try test_stroke(&shape_raster, &path, .{ .width = 2, .cap = .square }, &pixels);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 4]); // Square: a half-width on
    try test_stroke(&shape_raster, &path, .{ .width = 2, .dashes = &.{ 5, 5 } }, &pixels);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 7]); // On: 5 to 10
    try std.testing.expectEqual(@as(u8, 0), pixels[4 * 40 + 12]); // Off: 10 to 15
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 17]); // On again
}

test "a filled curve and rectangle, and a path with no start, draw safely" {
    const alloc = std.testing.allocator;
    var shape_raster = try raster.Raster.init(alloc, 20, 20);
    defer shape_raster.deinit(alloc);
    var path: Path = .{};
    defer path.points.deinit(alloc);
    defer path.contours.deinit(alloc);
    path.close(); // Nothing to close yet
    try path.line_to(alloc, .{ .x = 2, .y = 2 }); // Begins a contour
    try path.line_to(alloc, .{ .x = 18, .y = 2 });
    try path.curve_to(alloc, .{ .x = 18, .y = 18 }, .{ .x = 2, .y = 18 }, .{ .x = 2, .y = 2 });
    path.close();
    var shape: Shape = .init(alloc, 20, 20, null);
    defer shape.edges.deinit(alloc);
    try fill(&path, &shape);
    var pixels: [400]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 20 };
    shape_raster.draw(&shape, .nonzero, .blended, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[8 * 20 + 10]);
    try std.testing.expectEqual(@as(u8, 0), pixels[19 * 20 + 10]);
}

test "a point where the path already is adds nothing, so every corner is joined" {
    const alloc = std.testing.allocator;
    var shape_raster = try raster.Raster.init(alloc, 40, 40);
    defer shape_raster.deinit(alloc);
    var path: Path = .{};
    defer path.points.deinit(alloc);
    defer path.contours.deinit(alloc);
    // A triangle with a corner given twice, then closed at its start given again: once,
    // each repeat left a corner without its join, a notch in a thick line
    const left_corner: Point = .{ .x = 5, .y = 35 };
    const apex: Point = .{ .x = 20, .y = 5 };
    const right_corner: Point = .{ .x = 35, .y = 35 };
    try path.move_to(alloc, left_corner);
    try path.line_to(alloc, apex);
    try path.line_to(alloc, apex);
    try path.line_to(alloc, right_corner);
    try path.line_to(alloc, left_corner);
    path.close();
    try std.testing.expectEqual(@as(usize, 3), path.points.items.len);
    var repeated: [1600]u8 = undefined;
    try test_stroke(&shape_raster, &path, .{ .width = 6 }, &repeated);
    path.clear();
    try path.move_to(alloc, left_corner);
    try path.line_to(alloc, apex);
    try path.line_to(alloc, right_corner);
    path.close();
    var plain: [1600]u8 = undefined;
    try test_stroke(&shape_raster, &path, .{ .width = 6 }, &plain);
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
    const rectangle = path.rectangle_only().?;
    try std.testing.expectEqual(Rectangle{ .x0 = 2, .y0 = 3, .x1 = 6, .y1 = 8 }, rectangle);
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
