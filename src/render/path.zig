//! A path as a page builds it (ISO 32000-1, 8.5.2): moves, lines, Bézier curves and
//! rectangles on the device, curves cut into lines (gfx/flatten.zig) and none of no length
//! kept. Filling hands its edges to a raster's shape (gfx/raster.zig), stroking the edges of
//! a band for each segment, with its joins, caps and dashes.
const std = @import("std");
const assert = std.debug.assert;
const Budget = @import("../gfx/work_budget.zig").Budget;
const Box = @import("../pdf/matrix.zig").Box;
const flatten = @import("../gfx/flatten.zig");
const raster = @import("../gfx/raster.zig");
const memory = @import("../base/memory.zig");
const Point = raster.Point;
const Shape = raster.Shape;

/// The most dash lengths a pattern may give; a longer one is drawn solid.
pub const dash_max = 16;
/// The work a step along a dash pattern takes, a dash begun or ended at each: its edges
/// are work of their own.
const dash_step_work = 220;
/// The work cutting a curve takes for each line it gives (gfx/flatten.zig `Cut`): a
/// piece's halving and the tests of its flatness.
const cut_line_work = 100;
/// Points around a round join or cap.
const round_points = 16;
/// The least half of one plus the cosine between two segments' normals counts for: a corner
/// folded back on itself has a finite miter, past any limit.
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

/// A line's style, its lengths in the pen's space (`Pen`): `dashes` on and off in turn, as
/// `Pen.measure` has them.
pub const Stroke = struct {
    width: f32,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f32 = miter_limit_default,
    dashes: []const f32 = &.{},
    phase: f32 = 0,
    pen: Pen = .{},

    /// How far past a path's points its stroke may reach on the device: as far as a miter's
    /// point (8.4.3.5) or a square cap's corner (8.4.3.3) goes the way its pen is widest.
    pub fn reach(style: Stroke) f32 {
        assert(style.width > 0);
        const out = @max(style.miter_limit, std.math.sqrt2);
        const stretch = style.pen.shape.stretch_most();
        assert(stretch > 0);
        return style.width / 2 * out * stretch;
    }
};

/// A symmetric linear map, [[a b] [b d]].
const Symmetric = struct {
    a: f32 = 1,
    b: f32 = 0,
    d: f32 = 1,

    /// `vector` through it.
    fn apply(map: Symmetric, vector: Point) Point {
        return .{
            .x = map.a * vector.x + map.b * vector.y,
            .y = map.d * vector.y + map.b * vector.x,
        };
    }

    /// The most it stretches any way: the larger in size of its two eigenvalues, which lie
    /// as far either side of half its trace.
    fn stretch_most(map: Symmetric) f32 {
        const half_trace = (map.a + map.d) / 2;
        const det = map.a * map.d - map.b * map.b;
        const gap = @sqrt(@max(half_trace * half_trace - det, 0));
        const most = @abs(half_trace) + gap;
        assert(!(most < 0));
        return most;
    }

    /// The map with eigenvalue `v1` where `g` has its larger, `g1`, and `v2` where it has
    /// `g2`, along the same eigenvectors: α I + β G, as every function of a symmetric map is.
    fn of_eigen(g: Symmetric, g1: f32, g2: f32, v1: f32, v2: f32) Symmetric {
        assert(g1 >= g2);
        assert(g2 > 0);
        const beta = if (g1 > g2) (v1 - v2) / (g1 - g2) else 0;
        const alpha = v1 - beta * g1;
        return .{ .a = alpha + beta * g.a, .b = beta * g.b, .d = alpha + beta * g.d };
    }
};

/// The space a stroke's bands, joins and caps are worked out in, where its pen is round
/// (8.4.3.2). Its maps are symmetric, `shape` of determinant 1, so areas keep their size.
pub const Pen = struct {
    /// A way in the pen's space to the device.
    shape: Symmetric = .{},
    /// A way in the pen's space to the same way in user space scaled by the transform's
    /// scale (pdf/matrix.zig `scale`), where dashes are measured.
    measure: Symmetric = .{},

    /// A way on the device in the pen's space: through the inverse of `shape`,
    /// [[d -b] [-b a]].
    fn pen_way(pen: Pen, way: Point) Point {
        const shape = pen.shape;
        return .{ .x = shape.d * way.x - shape.b * way.y, .y = shape.a * way.y - shape.b * way.x };
    }

    /// A way in the pen's space on the device.
    fn device_way(pen: Pen, way: Point) Point {
        return pen.shape.apply(way);
    }

    /// How far the way `along` on the device goes, measured as dashes are.
    fn measured(pen: Pen, along: Point) f32 {
        const way = pen.measure.apply(pen.pen_way(along));
        return @sqrt(dot(way, way));
    }
};

/// A line's pen and its width in the pen's space, the root of the pen's axes' product.
pub const Through = struct { pen: Pen, width: f32 };

/// A line `line_width` wide through the transform taking user space's x axis to (`xx`, `xy`)
/// and y axis to (`yx`, `yy`), its scale √|det|: a pixel wide at least each way (8.4.3.2).
pub fn through(line_width: f32, scale: f32, xx: f32, xy: f32, yx: f32, yy: f32) Through {
    assert(!(scale < 0));
    const round: Through = .{ .pen = .{}, .width = pixel_least(line_width * scale) };
    const g: Symmetric = .{
        .a = xx * xx + yx * yx,
        .b = xx * xy + yx * yy,
        .d = xy * xy + yy * yy,
    };
    const half_trace = (g.a + g.d) / 2;
    const gap = @sqrt(@max(half_trace * half_trace - (g.a * g.d - g.b * g.b), 0));
    const g1 = half_trace + gap;
    const g2 = half_trace - gap;
    if (!(g2 > 0 and scale > 0 and std.math.isFinite(g1))) return round;
    const root_first = @sqrt(g1);
    const root_second = @sqrt(g2);
    const across_first = pixel_least(line_width * root_first);
    const across_second = pixel_least(line_width * root_second);
    const width: f32 = @floatCast(@sqrt(@as(f64, across_first) * across_second));
    const shape_first = across_first / width;
    const shape_second = across_second / width;
    const measure_first = shape_first * scale / root_first;
    const measure_second = shape_second * scale / root_second;
    const pen: Pen = .{
        .shape = g.of_eigen(g1, g2, shape_first, shape_second),
        .measure = g.of_eigen(g1, g2, measure_first, measure_second),
    };
    if (!std.math.isFinite(pen.shape.a + pen.shape.b + pen.shape.d)) return round;
    if (!std.math.isFinite(pen.measure.a + pen.measure.b + pen.measure.d)) return round;
    assert(width >= 1);
    return .{ .pen = pen, .width = width };
}

/// A width on the page, a pixel at least: a hairline's (8.4.3.2).
fn pixel_least(width: f32) f32 {
    return if (width >= 1) width else 1;
}

/// How much a path holds: its points, and its contours, each of a point or more.
pub const Room = struct {
    points: u32,
    contours: u32,

    /// The memory it takes.
    pub fn bytes(room: Room) u64 {
        assert(room.contours <= room.points);
        return @as(u64, room.points) * @sizeOf(Point) + @as(u64, room.contours) * contour_bytes;
    }
};

/// The memory one contour takes.
pub const contour_bytes = @sizeOf(Path.Contour);

pub const Path = struct {
    /// Its points, in room made once (`init`).
    points: std.ArrayList(Point),
    /// Where each contour starts and how it was given, in room made once.
    contours: std.ArrayList(Contour),
    /// Where the path is: its last point. None before the first.
    current: ?Point = null,
    /// The rectangle its first contour is, when `re` made it one lying square to the page.
    rectangle_first: ?Box = null,
    /// It gave more points or contours than its room holds, or spent its page's time: it's
    /// drawn as nothing.
    over: bool = false,

    const Contour = struct {
        start: u32,
        /// Whether the page gave it a segment, of any length: a contour of a move alone is
        /// never stroked (8.5.3.2).
        segmented: bool = false,
        closed: bool = false,
    };

    /// A path of `room`, made in `alloc`: freed with it, or by `deinit`.
    pub fn init(alloc: std.mem.Allocator, room: Room) error{OutOfMemory}!Path {
        assert(room.points > 0);
        assert(room.contours <= room.points);
        const points = try memory.untouched_in(alloc, Point, room.points);
        errdefer alloc.free(points);
        const contours = try memory.untouched_in(alloc, Contour, room.contours);
        return .{ .points = .initBuffer(points), .contours = .initBuffer(contours) };
    }

    /// Lets go of its room, made in `alloc` by `init`.
    pub fn deinit(path: *Path, alloc: std.mem.Allocator) void {
        assert(path.points.capacity > 0);
        alloc.free(path.points.allocatedSlice());
        alloc.free(path.contours.allocatedSlice());
        path.* = undefined;
    }

    /// The room its points and contours leave, as an empty path: where a pattern's cell drawn
    /// while this one is being built (painter.zig `Painter.for_cell`) builds its own.
    pub fn rest(path: *Path) Path {
        const points = path.points.unusedCapacitySlice();
        const contours = path.contours.unusedCapacitySlice();
        assert(points.len == path.points.capacity - path.points.items.len);
        assert(contours.len == path.contours.capacity - path.contours.items.len);
        return .{ .points = .initBuffer(points), .contours = .initBuffer(contours) };
    }

    pub fn clear(path: *Path) void {
        path.points.clearRetainingCapacity();
        path.contours.clearRetainingCapacity();
        path.current = null;
        path.rectangle_first = null;
        path.over = false;
    }

    /// A move begins a contour, or moves the one a move just before began (8.5.2.1).
    pub fn move_to(path: *Path, at: Point) void {
        path.current = at;
        const contours = path.contours.items;
        if (contours.len > 0) {
            const last = &contours[contours.len - 1];
            if (!last.segmented and !last.closed) {
                assert(last.start + 1 == path.points.items.len);
                assert(contours.len > 1 or path.rectangle_first == null);
                path.points.items[last.start] = at;
                return;
            }
        }
        if (path.contours.items.len == path.contours.capacity) return path.overflowed();
        if (path.points.items.len == path.points.capacity) return path.overflowed();
        path.contours.appendAssumeCapacity(.{ .start = @intCast(path.points.items.len) });
        path.points.appendAssumeCapacity(at);
        assert(path.contours.items.len > 0);
    }

    pub fn line_to(path: *Path, to: Point) void {
        const from = path.start_of(to) orelse return;
        assert(path.contours.items.len > 0);
        path.segment_counted();
        assert(path.current != null);
        if (same(from, to)) return;
        path.add(to);
        path.current = to;
    }

    /// `at` added to the open contour, when there's room; else the path is over.
    fn add(path: *Path, at: Point) void {
        assert(path.contours.items.len > 0);
        if (path.points.items.len == path.points.capacity) return path.overflowed();
        path.points.appendAssumeCapacity(at);
    }

    /// Its room, or the page's time, ran out: whatever more it's given is left out.
    fn overflowed(path: *Path) void {
        assert(path.points.items.len <= path.points.capacity);
        assert(path.contours.items.len <= path.contours.capacity);
        path.over = true;
    }

    /// The open contour has a segment, which `start_of` made sure of.
    fn segment_counted(path: *Path) void {
        const contours = path.contours.items;
        assert(contours.len > 0);
        const last = &contours[contours.len - 1];
        assert(!last.closed);
        last.segmented = true;
    }

    /// A cubic Bézier from the current point through `control_first` and `control_second` to
    /// `to`, cut into lines (gfx/flatten.zig `Cut`), each charged to `budget`.
    pub fn curve_to(
        path: *Path,
        budget: *Budget,
        control_first: Point,
        control_second: Point,
        to: Point,
    ) void {
        const from = path.start_of(to) orelse return;
        path.segment_counted();
        var cut: flatten.Cut = .of(.{ from, control_first, control_second, to });
        const before = path.points.items.len;
        var last = from;
        while (cut.next()) |on_curve| {
            if (path.over) break;
            if (!budget.spend(cut_line_work)) {
                path.overflowed();
                break;
            }
            if (same(on_curve, last)) continue;
            path.add(on_curve);
            last = on_curve;
        }
        path.current = last;
        assert(path.contours.items.len > 0);
        assert(path.points.items.len - before <= flatten.pieces_max);
    }

    /// A quadratic Bézier from the current point through `control` to `to`, as the
    /// cubic that draws it (gfx/flatten.zig `cubic_controls`), charged to `budget`.
    pub fn quad_to(path: *Path, budget: *Budget, control: Point, to: Point) void {
        const from = path.current orelse to;
        const controls = flatten.cubic_controls(from, control, to);
        path.curve_to(budget, controls[0], controls[1], to);
    }

    /// Where a segment to `to` starts: the current point, in a new contour after a closed one
    /// (8.5.2.1). Null where `to` begins the path, or the path is over.
    fn start_of(path: *Path, to: Point) ?Point {
        const at = path.current orelse {
            path.move_to(to);
            return null;
        };
        if (path.contours.items.len == 0) {
            assert(path.over);
            return null;
        }
        if (path.contours.items[path.contours.items.len - 1].closed) path.move_to(at);
        if (path.contours.items[path.contours.items.len - 1].closed) {
            assert(path.over);
            return null;
        }
        return at;
    }

    /// Closes the last contour back to its start, by a segment of its own: a last point there
    /// already is left out.
    pub fn close(path: *Path) void {
        if (path.contours.items.len == 0) return;
        const last = &path.contours.items[path.contours.items.len - 1];
        assert(last.start < path.points.items.len);
        const start = path.points.items[last.start];
        if (path.points.items.len - last.start > 1) {
            if (same(path.points.items[path.points.items.len - 1], start)) _ = path.points.pop();
        }
        last.segmented = true;
        last.closed = true;
        path.current = start;
        assert(path.points.items.len > last.start);
    }

    /// `re`'s rectangle, its corners `corners` in turn through the transform, a closed contour
    /// of its own.
    pub fn rectangle(path: *Path, corners: [4]Point) void {
        path.move_to(corners[0]);
        for (corners[1..]) |corner| path.line_to(corner);
        path.close();
        if (path.over) return;
        const index = path.contours.items.len - 1;
        if (index == 0) path.rectangle_first = square_to_page(corners);
        assert(path.contours.items[index].closed);
        assert(path.points.items.len - path.contours.items[index].start <= corners.len);
    }

    /// The rectangle lying square to the page that's all the path is: one `re` made, or four
    /// corners given in turn, as producers draw a page's frame by lines.
    pub fn rectangle_only(path: *const Path) ?Box {
        if (path.over) return null;
        if (path.contours.items.len != 1) return null;
        if (path.rectangle_first) |kept| {
            assert(kept.x0 <= kept.x1);
            assert(kept.y0 <= kept.y1);
            return kept;
        }
        const points = path.contour_points(0);
        const back = points.len == 5 and same(points[0], points[4]);
        const corners = if (back) points[0..4] else points;
        if (corners.len != 4) return null;
        return turning_rectangle(corners[0..4].*);
    }

    fn contour_points(path: *const Path, index: u32) []const Point {
        assert(index < path.contours.items.len);
        const start = path.contours.items[index].start;
        const contours = path.contours.items;
        const end = if (index + 1 < contours.len)
            contours[index + 1].start
        else
            path.points.items.len;
        assert(start < end);
        return path.points.items[start..end];
    }
};

/// The rectangle `corners` bound when each side runs straight across or down: null for any
/// other, or a corner no number gives.
fn square_to_page(corners: [4]Point) ?Box {
    for (corners, 0..) |corner, i| {
        const next_corner = corners[(i + 1) % corners.len];
        if (!std.math.isFinite(corner.x) or !std.math.isFinite(corner.y)) return null;
        const aslant = corner.x != next_corner.x and corner.y != next_corner.y;
        if (aslant) return null;
    }
    const bounds: Box = .{
        .x0 = @min(@min(corners[0].x, corners[1].x), @min(corners[2].x, corners[3].x)),
        .y0 = @min(@min(corners[0].y, corners[1].y), @min(corners[2].y, corners[3].y)),
        .x1 = @max(@max(corners[0].x, corners[1].x), @max(corners[2].x, corners[3].x)),
        .y1 = @max(@max(corners[0].y, corners[1].y), @max(corners[2].y, corners[3].y)),
    };
    assert(bounds.x0 <= bounds.x1);
    assert(bounds.y0 <= bounds.y1);
    return bounds;
}

/// The rectangle four corners in turn make when their sides run across and down by turns,
/// each of some length: null for a bowtie, or a line folded back on itself.
fn turning_rectangle(corners: [4]Point) ?Box {
    var across: [4]bool = undefined;
    for (corners, &across, 0..) |corner, *side, i| {
        const next_corner = corners[(i + 1) % corners.len];
        if (corner.y == next_corner.y and corner.x != next_corner.x) {
            side.* = true;
        } else if (corner.x == next_corner.x and corner.y != next_corner.y) {
            side.* = false;
        } else return null;
    }
    if (across[0] == across[1] or across[1] == across[2]) return null;
    if (across[2] == across[3]) return null;
    assert(across[3] != across[0]);
    assert(across[0] == across[2]);
    return square_to_page(corners);
}

/// The path's inside, every contour closed as filling closes them, added to `shape`:
/// nothing for a path that's over.
pub fn fill(path: *const Path, shape: *Shape) void {
    assert(path.contours.items.len <= path.points.items.len);
    if (path.over) return;
    for (path.contours.items, 0..) |contour, i| {
        const points = path.contour_points(@intCast(i));
        assert(contour.start < path.points.items.len);
        for (points, 0..) |point, k| shape.line(point, points[(k + 1) % points.len]);
    }
}

/// The path's stroke in `style`, added to `shape` to be filled by the nonzero rule. A
/// contour whose segments have no length is a dot, with round caps alone (8.5.3.2).
pub fn stroke(path: *const Path, style: Stroke, shape: *Shape) void {
    assert(style.width > 0);
    assert(style.dashes.len <= dash_max);
    if (path.over) return;
    const outlined: Outlined = .{ .shape = shape, .pen = style.pen };
    for (path.contours.items, 0..) |contour, index| {
        const points = path.contour_points(@intCast(index));
        assert(points.len > 0);
        const move_alone = !contour.segmented;
        if (move_alone) continue;
        if (points.len == 1) {
            if (style.cap == .round) disc(&outlined, points[0], style.width / 2);
        } else if (style.dashes.len == 0) {
            const whole: Whole = .{ .points = points };
            stroke_polyline(&outlined, whole, contour.closed, style);
        } else stroke_dashed(&outlined, points, contour.closed, style);
    }
}

/// The shape a stroke is added to, and its pen. The path's points stay the device's own:
/// only the ways out from them go through the pen's space (`Pen.device_way`).
const Outlined = struct {
    shape: *Shape,
    pen: Pen,
};

/// A contour's points, whole, as a polyline stroked (`stroke_polyline`) reads them.
const Whole = struct {
    points: []const Point,

    fn count(line: *const Whole) u32 {
        return @intCast(line.points.len);
    }

    fn at(line: *const Whole, index: u32) Point {
        return line.points[index];
    }
};

/// A dash's polyline, from where it starts on a segment (`head`) through the path's corners
/// it turns to where it ends (`tail`), its corners read in place.
const Polyline = struct {
    head: ?Point,
    corners: []const Point,
    tail: ?Point,

    /// A dash from `head` through `corners` to `tail`, an end null where it's the corner
    /// beside it, so no segment has no length.
    fn dash(head: Point, corners: []const Point, tail: Point) Polyline {
        const line: Polyline = if (corners.len == 0) .{
            .head = head,
            .corners = &.{},
            .tail = if (same(head, tail)) null else tail,
        } else .{
            .head = if (same(head, corners[0])) null else head,
            .corners = corners,
            .tail = if (same(tail, corners[corners.len - 1])) null else tail,
        };
        assert(line.count() >= 1);
        assert(line.count() <= corners.len + 2);
        return line;
    }

    fn count(line: *const Polyline) u32 {
        const corners: u32 = @intCast(line.corners.len);
        return @intFromBool(line.head != null) + corners + @intFromBool(line.tail != null);
    }

    fn at(line: *const Polyline, index: u32) Point {
        const from_head = @intFromBool(line.head != null);
        if (index < from_head) return line.head.?;
        if (index - from_head < line.corners.len) return line.corners[index - from_head];
        assert(index - from_head == line.corners.len);
        return line.tail.?;
    }
};

/// The bands, joins and caps of `line`, a contour (`Whole`) or a dash (`Polyline`) of two
/// points at least, none where the one before it is.
fn stroke_polyline(shape: *const Outlined, line: anytype, closed: bool, style: Stroke) void {
    const half = style.width / 2;
    const count = line.count();
    assert(count >= 2);
    assert(half > 0);
    const segments = if (closed) count else count - 1;
    for (0..segments) |segment| {
        const k: u32 = @intCast(segment);
        const start = line.at(k);
        const end = line.at((k + 1) % count);
        band(shape, start, end, half);
        const joins_next = closed or k + 1 < segments;
        if (joins_next) join(shape, start, end, line.at((k + 2) % count), half, style);
    }
    if (!closed) {
        cap(shape, line.at(1), line.at(0), half, style.cap);
        cap(shape, line.at(count - 2), line.at(count - 1), half, style.cap);
    }
}

/// A dash being drawn: where it began, on which of the path's segments, and which way
/// that segment runs, the way its caps face when it has no length.
const Dash = struct {
    head: Point,
    segment: u32,
    along: Point,

    /// Its stroke in `style`, ending at `tail` on segment `last` of the polyline `points`: one
    /// of no length has its caps alone, facing the way the path ran.
    fn stroke(
        dash: Dash,
        shape: *const Outlined,
        points: []const Point,
        last: u32,
        tail: Point,
        style: Stroke,
    ) void {
        assert(dash.segment <= last);
        assert(last < points.len);
        const corners = points[dash.segment + 1 .. last + 1];
        const line: Polyline = .dash(dash.head, corners, tail);
        if (line.count() == 1) {
            caps_alone(shape, dash.head, dash.along, style.width / 2, style.cap);
        } else stroke_polyline(shape, line, false, style);
    }
};

/// The dashes of one polyline, each step along the pattern charged to the page's budget,
/// which ends them: a pattern of no length at all is drawn solid.
fn stroke_dashed(shape: *const Outlined, points: []const Point, closed: bool, style: Stroke) void {
    var total: f32 = 0;
    for (style.dashes) |length| total += @max(length, 0);
    const whole: Whole = .{ .points = points };
    if (!(total > 0)) return stroke_polyline(shape, whole, closed, style);
    assert(points.len >= 2);
    assert(style.dashes.len > 0);
    var pattern: Pattern = .start(style.dashes, style.phase, total);
    var dash: ?Dash = null;
    const count = points.len;
    const segments: u32 = @intCast(if (closed) count else count - 1);
    var reached = points[0];
    for (0..segments) |k| {
        var start = points[k];
        const end = points[(k + 1) % count];
        const along = sub(end, start);
        var length = shape.pen.measured(along);
        while (length > 0) {
            if (!shape.shape.spend(dash_step_work)) return;
            const step = @min(length, pattern.remaining);
            const fraction = step / length;
            const next: Point = .{
                .x = start.x + (end.x - start.x) * fraction,
                .y = start.y + (end.y - start.y) * fraction,
            };
            if (pattern.on and dash == null) {
                dash = .{ .head = start, .segment = @intCast(k), .along = along };
            }
            length -= step;
            pattern.remaining -= step;
            start = next;
            reached = next;
            if (pattern.remaining <= 0) {
                if (dash) |drawn| drawn.stroke(shape, points, @intCast(k), next, style);
                dash = null;
                pattern.next_entry(style.dashes);
            }
        }
    }
    if (dash) |drawn| drawn.stroke(shape, points, segments - 1, reached, style);
}

/// Where a dash pattern is: the entry, what's left of it, and whether it's on.
const Pattern = struct {
    index: u32,
    remaining: f32,
    on: bool,

    /// Where `phase` starts in the pattern of `dashes`, `total` long: within an entry, or
    /// at its start, a dash of no length there a dot.
    fn start(dashes: []const f32, phase: f32, total: f32) Pattern {
        assert(total > 0);
        assert(dashes.len <= dash_max);
        const lengths: u32 = @intCast(dashes.len);
        var index: u32 = 0;
        var left = @mod(phase, total);
        for (0..dash_max * 2) |_| {
            const length = @max(dashes[index], 0);
            if (left < length or left == 0) break;
            left -= length;
            index = (index + 1) % lengths;
        }
        const remaining = @max(dashes[index], 0) - left;
        return .{ .index = index, .remaining = remaining, .on = index % 2 == 0 };
    }

    /// On to the next entry of `dashes`, on and off in turn.
    fn next_entry(pattern: *Pattern, dashes: []const f32) void {
        assert(pattern.index < dashes.len);
        const lengths: u32 = @intCast(dashes.len);
        pattern.on = !pattern.on;
        pattern.index = (pattern.index + 1) % lengths;
        pattern.remaining = @max(dashes[pattern.index], 0);
    }
};

/// The rectangle a segment's stroke covers, wound as every other is (`polygon`), so where
/// a path's bands cross they add up.
fn band(shape: *const Outlined, from: Point, to: Point, half: f32) void {
    assert(half > 0);
    const way = shape.pen.pen_way(sub(to, from));
    const side = shape.pen.device_way(norm(quarter_turned(way), half));
    polygon(shape, &.{
        .{ .x = from.x + side.x, .y = from.y + side.y },
        .{ .x = to.x + side.x, .y = to.y + side.y },
        .{ .x = to.x - side.x, .y = to.y - side.y },
        .{ .x = from.x - side.x, .y = from.y - side.y },
    });
}

/// The join at `corner` between the segments `from`–`corner` and `corner`–`to`: a disc, a
/// triangle across the outer corner, or that and the miter's point, within the limit.
fn join(
    shape: *const Outlined,
    from: Point,
    corner: Point,
    to: Point,
    half: f32,
    style: Stroke,
) void {
    switch (style.join) {
        .round => return disc(shape, corner, half),
        .miter, .bevel => {},
    }
    assert(half > 0);
    const pen = shape.pen;
    const way_in = pen.pen_way(sub(corner, from));
    const way_out = pen.pen_way(sub(to, corner));
    const normal_in = norm(quarter_turned(way_in), half);
    const normal_out = norm(quarter_turned(way_out), half);
    const turn = cross(way_in, way_out);
    const outer: f32 = if (turn > 0) -1 else 1;
    const side_in = pen.device_way(.{ .x = normal_in.x * outer, .y = normal_in.y * outer });
    const side_out = pen.device_way(.{ .x = normal_out.x * outer, .y = normal_out.y * outer });
    const corner_in: Point = .{ .x = corner.x + side_in.x, .y = corner.y + side_in.y };
    const corner_out: Point = .{ .x = corner.x + side_out.x, .y = corner.y + side_out.y };
    polygon(shape, &.{ corner, corner_in, corner_out });
    if (style.join == .bevel) return;
    assert(style.join == .miter);
    const cosine = dot(normal_in, normal_out) / (half * half);
    const miter_ratio = 1 / @sqrt(@max((1 + cosine) / 2, miter_fold_least));
    if (miter_ratio > style.miter_limit) return;
    const middle = norm(.{
        .x = normal_in.x + normal_out.x,
        .y = normal_in.y + normal_out.y,
    }, half * miter_ratio);
    const out = pen.device_way(.{ .x = middle.x * outer, .y = middle.y * outer });
    const tip: Point = .{ .x = corner.x + out.x, .y = corner.y + out.y };
    polygon(shape, &.{ corner_in, tip, corner_out });
}

/// The cap at `end`, the end of a segment coming from `from`.
fn cap(shape: *const Outlined, from: Point, end: Point, half: f32, kind: Cap) void {
    assert(half > 0);
    assert(!same(from, end));
    switch (kind) {
        .butt => {},
        .round => disc(shape, end, half),
        .square => square(shape, end, sub(end, from), half, .ahead),
    }
}

/// A dash of no length at `at`, on a path running `along`: both its caps, a disc for round,
/// a square facing the path's way for square, nothing for butt.
fn caps_alone(shape: *const Outlined, at: Point, along: Point, half: f32, kind: Cap) void {
    assert(half > 0);
    assert(!same(along, .{ .x = 0, .y = 0 }));
    switch (kind) {
        .butt => {},
        .round => disc(shape, at, half),
        .square => square(shape, at, along, half, .both_ways),
    }
}

/// How far a square cap reaches along the path from its point: ahead alone, the cap
/// at a line's end, or both ways, a dash of no length's two caps as one square.
const Reach = enum { ahead, both_ways };

/// A square cap at `at` facing `along`: `half` to each side, and `half` ahead of the
/// point, or behind it too.
fn square(shape: *const Outlined, at: Point, along: Point, half: f32, reach: Reach) void {
    assert(half > 0);
    assert(!same(along, .{ .x = 0, .y = 0 }));
    const pen = shape.pen;
    const way = pen.pen_way(along);
    const ahead_pen = norm(way, half);
    const ahead = pen.device_way(ahead_pen);
    const side = pen.device_way(norm(quarter_turned(way), half));
    const back = pen.device_way(switch (reach) {
        .ahead => .{ .x = 0, .y = 0 },
        .both_ways => .{ .x = -ahead_pen.x, .y = -ahead_pen.y },
    });
    polygon(shape, &.{
        .{ .x = at.x + side.x + back.x, .y = at.y + side.y + back.y },
        .{ .x = at.x + side.x + ahead.x, .y = at.y + side.y + ahead.y },
        .{ .x = at.x - side.x + ahead.x, .y = at.y - side.y + ahead.y },
        .{ .x = at.x - side.x + back.x, .y = at.y - side.y + back.y },
    });
}

/// A disc `half` across each way at `at`: a round join or cap, or a round dot.
fn disc(shape: *const Outlined, at: Point, half: f32) void {
    assert(half > 0);
    var points: [round_points]Point = undefined;
    for (&points, circle) |*point, unit| {
        const out = shape.pen.device_way(.{ .x = half * unit.x, .y = half * unit.y });
        point.* = .{ .x = at.x + out.x, .y = at.y + out.y };
    }
    polygon(shape, &points);
    assert(points.len == round_points);
}

/// A polygon's edges, wound positively: reversed when its area is negative.
fn polygon(shape: *const Outlined, points: []const Point) void {
    assert(points.len >= 3);
    assert(points.len <= round_points);
    var area: f32 = 0;
    for (points, 0..) |point, i| area += cross(point, points[(i + 1) % points.len]);
    for (0..points.len) |i| {
        const start = points[i];
        const end = points[(i + 1) % points.len];
        if (area >= 0) shape.shape.line(start, end) else shape.shape.line(end, start);
    }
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

/// `vector` made `length` long; nothing for a vector of no length.
fn norm(vector: Point, length: f32) Point {
    const length_now = @sqrt(dot(vector, vector));
    if (!(length_now > 0)) return .{ .x = 0, .y = 0 };
    return .{ .x = vector.x / length_now * length, .y = vector.y / length_now * length };
}

/// `way` turned a quarter, its length kept: a segment's normal.
fn quarter_turned(way: Point) Point {
    return .{ .x = -way.y, .y = way.x };
}

/// The room a test's path holds.
const test_room: Room = .{ .points = 1 << 10, .contours = 1 << 8 };
/// The edges a test's shape holds.
const test_edges_max = 1 << 12;

/// A test's path, stroked in `style` into `pixels` through `shape_raster`.
fn test_stroke(shape_raster: *raster.Raster, path: *const Path, style: Stroke, pixels: []u8) !void {
    assert(pixels.len == shape_raster.width * shape_raster.height);
    assert(path.points.items.len > 0);
    const room = try std.testing.allocator.alloc(raster.Edge, test_edges_max);
    defer std.testing.allocator.free(room);
    var budget: Budget = .unlimited;
    var shape: Shape = .init(room, shape_raster.width, shape_raster.height, &budget);
    stroke(path, style, &shape);
    @memset(pixels, 0);
    var sink: raster.Capture = .{ .bytes = pixels, .width = shape_raster.width };
    shape_raster.draw(&shape, .nonzero, .blended, &sink);
}

test "lines as long as their dashes, but for a float's rounding, stroke safely to their ends" {
    const alloc = std.testing.allocator;
    var shape_raster = try raster.Raster.init(alloc, 40, 40);
    defer shape_raster.deinit(alloc);
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    var pixels: [1600]u8 = undefined;
    for ([_]f32{ 0.1, 0.2, 0.3, 0.7 }) |length| {
        for (1..60) |count| {
            path.clear();
            path.move_to(.{ .x = 5, .y = 5 });
            const along = @as(f32, @floatFromInt(count)) * length;
            path.line_to(.{ .x = 5 + along * 0.6, .y = 5 + along * 0.8 });
            const style: Stroke = .{ .width = 2, .cap = .square, .dashes = &.{ length, length } };
            try test_stroke(&shape_raster, &path, style, &pixels);
        }
    }
}

test "dashes of any pattern along any path, near the page or far off it, stroke safely" {
    const alloc = std.testing.allocator;
    var shape_raster = try raster.Raster.init(alloc, 40, 40);
    defer shape_raster.deinit(alloc);
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    var pixels: [1600]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0x64617368);
    const rand = prng.random();
    const float_steps_half_a_pixel = 1 << 22;
    for (0..2000) |_| {
        path.clear();
        const far: f32 = if (rand.boolean()) 0 else float_steps_half_a_pixel;
        for (0..rand.intRangeAtMost(u32, 2, 8)) |_| {
            const point: Point = .{
                .x = far + (rand.float(f32) - 0.25) * 40,
                .y = far + (rand.float(f32) - 0.25) * 40,
            };
            if (path.current == null) path.move_to(point) else path.line_to(point);
        }
        if (rand.boolean()) path.close();
        var dashes: [4]f32 = undefined;
        for (&dashes) |*dash| dash.* = if (rand.boolean()) 0.1 + rand.float(f32) * 3 else 0;
        const style: Stroke = .{
            .width = 1 + rand.float(f32) * 4,
            .cap = rand.enumValue(Cap),
            .join = rand.enumValue(Join),
            .dashes = dashes[0..rand.intRangeAtMost(u32, 1, dashes.len)],
            .phase = rand.float(f32) * 10,
        };
        try test_stroke(&shape_raster, &path, style, &pixels);
    }
}

test "a stroke covers its width, its caps and its dashes" {
    const alloc = std.testing.allocator;
    var shape_raster = try raster.Raster.init(alloc, 40, 10);
    defer shape_raster.deinit(alloc);
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    path.move_to(.{ .x = 5, .y = 5 });
    path.line_to(.{ .x = 35, .y = 5 });
    var pixels: [400]u8 = undefined;
    try test_stroke(&shape_raster, &path, .{ .width = 2 }, &pixels);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 20]);
    try std.testing.expectEqual(@as(u8, 0), pixels[2 * 40 + 20]);
    try std.testing.expectEqual(@as(u8, 0), pixels[4 * 40 + 3]);
    try test_stroke(&shape_raster, &path, .{ .width = 2, .cap = .square }, &pixels);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + 4]);
    try test_stroke(&shape_raster, &path, .{ .width = 2, .dashes = &.{ 5, 5 } }, &pixels);
    const dash_first = 5 + 2;
    const gap = dash_first + 5;
    const dash_second = gap + 5;
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + dash_first]);
    try std.testing.expectEqual(@as(u8, 0), pixels[4 * 40 + gap]);
    try std.testing.expectEqual(@as(u8, 255), pixels[4 * 40 + dash_second]);
}

test "a subpath of no length is a dot with round caps alone, and a move by itself nothing" {
    const alloc = std.testing.allocator;
    const side = 10;
    var shape_raster = try raster.Raster.init(alloc, side, side);
    defer shape_raster.deinit(alloc);
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    var pixels: [side * side]u8 = undefined;
    const middle: Point = .{ .x = 5, .y = 5 };
    const at_middle = 5 * side + 5;
    path.move_to(.{ .x = 1, .y = 1 });
    path.move_to(middle);
    try std.testing.expectEqual(@as(usize, 1), path.contours.items.len);
    try test_stroke(&shape_raster, &path, .{ .width = 6, .cap = .round }, &pixels);
    try std.testing.expectEqual(@as(u8, 0), pixels[at_middle]);
    path.line_to(middle);
    for ([_]Cap{ .butt, .square, .round }) |kind| {
        try test_stroke(&shape_raster, &path, .{ .width = 6, .cap = kind }, &pixels);
        try std.testing.expectEqual(kind == .round, pixels[at_middle] > 0);
    }
}

test "a line's width is in user space: through a stretch, as wide as the stretch makes it" {
    const xx: f32 = 0.3;
    const yy: f32 = 0.1;
    const width_user: f32 = 50;
    const drawn = through(width_user, @sqrt(xx * yy), xx, 0, 0, yy);
    const style: Stroke = .{ .width = drawn.width, .pen = drawn.pen };
    const alloc = std.testing.allocator;
    const side = 40;
    var shape_raster = try raster.Raster.init(alloc, side, side);
    defer shape_raster.deinit(alloc);
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    var pixels: [side * side]u8 = undefined;
    const middle = side / 2;
    path.move_to(.{ .x = 5, .y = middle });
    path.line_to(.{ .x = side - 5, .y = middle });
    try test_stroke(&shape_raster, &path, style, &pixels);
    const across_rows = width_user * yy / 2;
    const inside_row: u32 = middle - @as(u32, @intFromFloat(@floor(across_rows))) + 1;
    try std.testing.expectEqual(@as(u8, 255), pixels[inside_row * side + middle]);
    const outside_row: u32 = middle - @as(u32, @intFromFloat(@ceil(across_rows))) - 1;
    try std.testing.expectEqual(@as(u8, 0), pixels[outside_row * side + middle]);
    path.clear();
    path.move_to(.{ .x = middle, .y = 5 });
    path.line_to(.{ .x = middle, .y = side - 5 });
    try test_stroke(&shape_raster, &path, style, &pixels);
    const across_columns = width_user * xx / 2;
    const inside: u32 = middle - @as(u32, @intFromFloat(@floor(across_columns))) + 1;
    try std.testing.expectEqual(@as(u8, 255), pixels[middle * side + inside]);
    const outside: u32 = middle - @as(u32, @intFromFloat(@ceil(across_columns))) - 1;
    try std.testing.expectEqual(@as(u8, 0), pixels[middle * side + outside]);
}

test "a stroke's reach holds all it draws on the device, through a stretched pen too" {
    const xx: f32 = 0.3;
    const yy: f32 = 0.1;
    const width_user: f32 = 50;
    const drawn = through(width_user, @sqrt(xx * yy), xx, 0, 0, yy);
    const style: Stroke = .{ .width = drawn.width, .pen = drawn.pen, .miter_limit = 1 };
    const reach = style.reach();
    const half_across = width_user * xx / 2;
    try std.testing.expect(reach >= half_across);
    const alloc = std.testing.allocator;
    const side = 40;
    var shape_raster = try raster.Raster.init(alloc, side, side);
    defer shape_raster.deinit(alloc);
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    var pixels: [side * side]u8 = undefined;
    const middle = side / 2;
    path.move_to(.{ .x = middle, .y = middle - 5 });
    path.line_to(.{ .x = middle, .y = middle + 5 });
    path.line_to(.{ .x = middle + 5, .y = middle + 5 });
    try test_stroke(&shape_raster, &path, style, &pixels);
    const partly_covered = 1;
    const low: [2]f32 = .{ middle, middle - 5 };
    const high: [2]f32 = .{ middle + 5, middle + 5 };
    for (0..side) |y| for (0..side) |x| {
        if (pixels[y * side + x] == 0) continue;
        const centre: [2]f32 = .{
            @as(f32, @floatFromInt(x)) + 0.5,
            @as(f32, @floatFromInt(y)) + 0.5,
        };
        for (centre, low, high) |at, least, most| {
            const past = @abs(at - std.math.clamp(at, least, most));
            try std.testing.expect(past <= reach + partly_covered);
        }
    };
}

test "a transform that stretches every way alike strokes with the round pen, to the bit" {
    const scale: f32 = 2.5;
    const width_user: f32 = 3;
    for ([_]f32{ 0, 0.3, 1.2, std.math.pi / 2.0, 4 }) |angle| {
        const across = scale * @cos(angle);
        const up = scale * @sin(angle);
        const area = @abs(across * across - up * -up);
        const drawn = through(width_user, @sqrt(area), across, up, -up, across);
        try std.testing.expectEqual(Pen{}, drawn.pen);
        try std.testing.expectEqual(width_user * @sqrt(area), drawn.width);
    }
    const flipped = through(width_user, scale, scale, 0, 0, -scale);
    try std.testing.expectEqual(@as(f32, 1), flipped.pen.shape.a);
    try std.testing.expectEqual(@as(f32, 1), flipped.pen.shape.d);
    try std.testing.expectEqual(width_user * scale, flipped.width);
    const flat = through(width_user, 0, 1, 2, 2, 4);
    try std.testing.expectEqual(Pen{}, flat.pen);
    try std.testing.expectEqual(@as(f32, 1), flat.width);
}

test "a stretched pen strokes points a hair apart, its caps facing the device's way" {
    const alloc = std.testing.allocator;
    const side = 8;
    var shape_raster = try raster.Raster.init(alloc, side, side);
    defer shape_raster.deinit(alloc);
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    const at: f32 = side / 2;
    path.move_to(.{ .x = at, .y = at });
    path.line_to(.{ .x = std.math.nextAfter(f32, at, side), .y = at });
    path.line_to(.{ .x = std.math.nextAfter(f32, at, side), .y = std.math.nextAfter(f32, at, 0) });
    const scale = @sqrt(@abs(0.3 * 0.01 - 0.2 * -0.1));
    const drawn = through(2, scale, 0.3, 0.2, -0.1, 0.01);
    var pixels: [side * side]u8 = undefined;
    for ([_]Cap{ .butt, .round, .square }) |kind| {
        const style: Stroke = .{ .width = drawn.width, .pen = drawn.pen, .cap = kind };
        try test_stroke(&shape_raster, &path, style, &pixels);
    }
}

test "a hairline through a stretch is a pixel wide every way, its dashes in user space" {
    const xx: f32 = 0.266;
    const yy: f32 = 0.0106;
    const drawn = through(1, @sqrt(xx * yy), xx, 0, 0, yy);
    try std.testing.expectEqual(Pen{ .measure = drawn.pen.measure }, drawn.pen);
    try std.testing.expectEqual(@as(f32, 1), drawn.width);
    const along_x = drawn.pen.measured(.{ .x = 1, .y = 0 });
    try std.testing.expectApproxEqRel(@sqrt(xx * yy) / xx, along_x, 1e-5);
}

test "a curve's cut is charged to the page's time, and a path past it is over" {
    const alloc = std.testing.allocator;
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    var budget: Budget = .{ .left = page_work_test };
    path.move_to(.{ .x = 10, .y = 0 });
    path.curve_to(&budget, .{ .x = 10, .y = 5.5 }, .{ .x = 5.5, .y = 10 }, .{ .x = 0, .y = 10 });
    try std.testing.expect(!path.over);
    const lines = path.points.items.len - 1;
    try std.testing.expect(lines > 1);
    try std.testing.expectEqual(page_work_test - lines * cut_line_work, budget.left);
    path.clear();
    path.move_to(.{ .x = 0, .y = 0 });
    const far = 1e8;
    path.curve_to(&budget, .{ .x = 0, .y = far }, .{ .x = far, .y = 0 }, .{ .x = 0, .y = 0 });
    try std.testing.expect(path.over);
    try std.testing.expectEqual(@as(u64, 0), budget.left);
    try std.testing.expect(path.points.items.len <= page_work_test / cut_line_work + 1);
}

/// The work a test's page may do: a few curves' lines.
const page_work_test = 100 * cut_line_work;

test "a filled curve and rectangle, and a path with no start, draw safely" {
    const alloc = std.testing.allocator;
    var shape_raster = try raster.Raster.init(alloc, 20, 20);
    defer shape_raster.deinit(alloc);
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    path.close();
    path.line_to(.{ .x = 2, .y = 2 });
    path.line_to(.{ .x = 18, .y = 2 });
    var cutting: Budget = .unlimited;
    path.curve_to(&cutting, .{ .x = 18, .y = 18 }, .{ .x = 2, .y = 18 }, .{ .x = 2, .y = 2 });
    path.close();
    const room = try alloc.alloc(raster.Edge, test_edges_max);
    defer alloc.free(room);
    var budget: Budget = .unlimited;
    var shape: Shape = .init(room, 20, 20, &budget);
    fill(&path, &shape);
    var pixels: [400]u8 = @splat(0);
    var sink: raster.Capture = .{ .bytes = &pixels, .width = 20 };
    shape_raster.draw(&shape, .nonzero, .blended, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[8 * 20 + 10]);
    try std.testing.expectEqual(@as(u8, 0), pixels[19 * 20 + 10]);
}

test "a point where the path already is adds nothing, so every corner is joined" {
    const alloc = std.testing.allocator;
    var shape_raster = try raster.Raster.init(alloc, 40, 40);
    defer shape_raster.deinit(alloc);
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    const left_corner: Point = .{ .x = 5, .y = 35 };
    const apex: Point = .{ .x = 20, .y = 5 };
    const right_corner: Point = .{ .x = 35, .y = 35 };
    path.move_to(left_corner);
    path.line_to(apex);
    path.line_to(apex);
    path.line_to(right_corner);
    path.line_to(left_corner);
    path.close();
    try std.testing.expectEqual(@as(usize, 3), path.points.items.len);
    var repeated: [1600]u8 = undefined;
    try test_stroke(&shape_raster, &path, .{ .width = 6 }, &repeated);
    path.clear();
    path.move_to(left_corner);
    path.line_to(apex);
    path.line_to(right_corner);
    path.close();
    var plain: [1600]u8 = undefined;
    try test_stroke(&shape_raster, &path, .{ .width = 6 }, &plain);
    try std.testing.expectEqualSlices(u8, &plain, &repeated);
    try std.testing.expect(plain[1 * 40 + 20] > 0);
}

test "a rectangle re made is kept as one, a bowtie or a slanted one never" {
    const alloc = std.testing.allocator;
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    path.rectangle(.{
        .{ .x = 2, .y = 8 }, .{ .x = 6, .y = 8 }, .{ .x = 6, .y = 3 }, .{ .x = 2, .y = 3 },
    });
    const rectangle = path.rectangle_only().?;
    try std.testing.expectEqual(Box{ .x0 = 2, .y0 = 3, .x1 = 6, .y1 = 8 }, rectangle);
    path.line_to(.{ .x = 9, .y = 9 });
    try std.testing.expect(path.rectangle_only() == null);
    path.clear();
    path.move_to(.{ .x = 0, .y = 0 });
    path.line_to(.{ .x = 10, .y = 10 });
    path.line_to(.{ .x = 10, .y = 0 });
    path.line_to(.{ .x = 0, .y = 10 });
    path.close();
    try std.testing.expect(path.rectangle_only() == null);
    path.clear();
    path.move_to(.{ .x = 0, .y = 0 });
    path.line_to(.{ .x = 2, .y = 0 });
    path.line_to(.{ .x = 2, .y = 2 });
    path.line_to(.{ .x = 2, .y = 1 });
    try std.testing.expect(path.rectangle_only() == null);
    path.clear();
    path.move_to(.{ .x = 1, .y = 1 });
    path.line_to(.{ .x = 1, .y = 4 });
    path.line_to(.{ .x = 5, .y = 4 });
    path.line_to(.{ .x = 5, .y = 1 });
    path.line_to(.{ .x = 1, .y = 1 });
    const lined = path.rectangle_only().?;
    try std.testing.expectEqual(Box{ .x0 = 1, .y0 = 1, .x1 = 5, .y1 = 4 }, lined);
    path.clear();
    path.rectangle(.{
        .{ .x = 0, .y = 0 }, .{ .x = 4, .y = 1 }, .{ .x = 3, .y = 5 }, .{ .x = -1, .y = 4 },
    });
    try std.testing.expect(path.rectangle_only() == null);
}
