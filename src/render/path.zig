//! A path as a page builds it (ISO 32000-1, 8.5.2): moves, lines, Bézier curves and
//! rectangles, each point put through the current transformation as it's added (the
//! transform can't change while a path is built), curves cut into lines short enough
//! to look round, and a point where the path already is left out, so no line drawn has
//! no length. Each contour counts whether the page gave it a segment all the same, as a
//! subpath of segments of no length is stroked (8.5.3.2: a dot with round caps, nothing
//! with others) where one of a move alone never is, and a move straight after a move
//! takes its place (8.5.2.1). A rectangle (`re`) is kept as one, and four corners drawn
//! by lines are one only when their sides run across and down by turns, so a clip by
//! either is a rectangle of pixels and a bowtie never is. Filling hands its edges to a
//! raster's shape (gfx/raster.zig); stroking turns each segment into a band of the line's
//! width, with caps, joins and dashes, each dash a polyline of its own turning corners
//! as the path does, and hands those.
//!
//! A path's points and contours are held in room made once, at its full size, by
//! whoever draws pages, and lent to each (painter.zig `Rooms`): a path giving more than
//! its room holds is over, drawn as nothing, and it never takes more memory than that.
const std = @import("std");
const assert = std.debug.assert;
const Budget = @import("../gfx/work_budget.zig").Budget;
const Box = @import("../pdf/matrix.zig").Box;
const raster = @import("../gfx/raster.zig");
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

/// The control points of the cubic Bézier that draws the quadratic one from `from`
/// through `control` to `to`: two thirds of the way from each end to `control`.
// Assertions: arithmetic on the file's own numbers, which may be anything finite.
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

/// How much a path holds: its points, and its contours, each a point or more.
pub const Room = struct {
    points: u32,
    contours: u32,

    /// The memory it takes.
    pub fn bytes(room: Room) u64 {
        assert(room.contours <= room.points); // Each contour holds its first point
        return @as(u64, room.points) * @sizeOf(Point) + @as(u64, room.contours) * contour_bytes;
    }
};

/// The memory one contour takes.
pub const contour_bytes = @sizeOf(Path.Contour);

pub const Path = struct {
    /// Its points, in room made once (`init`): when it's full the path is over.
    points: std.ArrayList(Point),
    /// Each contour's first point, whether the page gave it a segment, and whether it
    /// was closed, in room made once.
    contours: std.ArrayList(Contour),
    /// Where the path is: its last point. None before the first.
    current: ?Point = null,
    /// The rectangle its first contour is when `re` made it one lying square to the page.
    rectangle_first: ?Box = null,
    /// It gave more points or contours than its room holds: drawn as nothing, as the
    /// shape it gave would be another.
    over: bool = false,

    const Contour = struct {
        start: u32,
        /// Whether the page gave it a segment, one of no length or its closing one too:
        /// a contour of a move alone has none, and is never stroked.
        segmented: bool = false,
        closed: bool = false,
    };

    /// A path of `room`, made in `alloc`, which keeps it as long as it's used: freed
    /// with it, or by `deinit`.
    pub fn init(alloc: std.mem.Allocator, room: Room) error{OutOfMemory}!Path {
        assert(room.points > 0);
        assert(room.contours <= room.points);
        const points = try alloc.alloc(Point, room.points);
        errdefer alloc.free(points);
        const contours = try alloc.alloc(Contour, room.contours);
        return .{ .points = .initBuffer(points), .contours = .initBuffer(contours) };
    }

    /// Lets go of its room, made in `alloc` by `init`.
    pub fn deinit(path: *Path, alloc: std.mem.Allocator) void {
        assert(path.points.capacity > 0);
        alloc.free(path.points.allocatedSlice());
        alloc.free(path.contours.allocatedSlice());
        path.* = undefined;
    }

    /// The room its points and contours leave, as an empty path of its own: where a
    /// pattern's cell, drawn while this path is being built (painter.zig
    /// `Painter.for_cell`), builds its paths, leaving this one whole.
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

    /// A move begins a contour; one straight after a move, nothing between, takes the
    /// place of the contour that move began, which holds its point alone (8.5.2.1).
    pub fn move_to(path: *Path, at: Point) void {
        path.current = at;
        const contours = path.contours.items;
        if (contours.len > 0) {
            const last = &contours[contours.len - 1];
            if (!last.segmented and !last.closed) {
                assert(last.start + 1 == path.points.items.len); // Its point alone
                assert(contours.len > 1 or path.rectangle_first == null); // One is closed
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
        assert(path.contours.items.len > 0); // It starts in the open contour
        path.segment_counted();
        assert(path.current != null);
        if (same(from, to)) return; // There already: a segment, but no line
        path.add(to);
        path.current = to;
    }

    /// `at` added to the open contour, when there's room; else the path is over.
    fn add(path: *Path, at: Point) void {
        assert(path.contours.items.len > 0); // Into the contour it's in
        if (path.points.items.len == path.points.capacity) return path.overflowed();
        path.points.appendAssumeCapacity(at);
    }

    /// Its room ran out: whatever more it's given is left out, and it's drawn as
    /// nothing.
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

    /// A cubic Bézier from the current point through `control_first` and `control_second`
    /// to `to`, as lines.
    pub fn curve_to(path: *Path, control_first: Point, control_second: Point, to: Point) void {
        const from = path.start_of(to) orelse return;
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
            path.add(on_curve);
            last = on_curve;
        }
        path.current = last;
        assert(pieces >= 1);
    }

    /// A quadratic Bézier from the current point through `control` to `to`, as the
    /// cubic that draws it (`cubic_controls`).
    pub fn quad_to(path: *Path, control: Point, to: Point) void {
        const from = path.current orelse to;
        const controls = cubic_controls(from, control, to);
        path.curve_to(controls[0], controls[1], to);
    }

    /// Where a segment to `to` starts: the current point, in a new contour when the
    /// last was closed (8.5.2.1); null for none, where `to` begins a contour instead,
    /// or for a path out of room, where the contour it's in may never have begun.
    fn start_of(path: *Path, to: Point) ?Point {
        const at = path.current orelse {
            path.move_to(to); // A segment with no start begins one at its end
            return null;
        };
        if (path.contours.items.len == 0) {
            assert(path.over); // A current point began one, but for a path out of room
            return null;
        }
        if (path.contours.items[path.contours.items.len - 1].closed) path.move_to(at);
        if (path.contours.items[path.contours.items.len - 1].closed) {
            assert(path.over); // The contour it began found no room
            return null;
        }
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
        last.segmented = true;
        last.closed = true;
        path.current = start;
        assert(path.points.items.len > last.start);
    }

    /// `re`'s rectangle, its corners `corners` in turn through the transform, a closed
    /// contour of its own, kept as a rectangle when it's the path's first and lies
    /// square to the page: each side running across or down.
    pub fn rectangle(path: *Path, corners: [4]Point) void {
        path.move_to(corners[0]);
        for (corners[1..]) |corner| path.line_to(corner);
        path.close();
        if (path.over) return; // Its contour may be another's: drawn as nothing anyway
        const index = path.contours.items.len - 1;
        if (index == 0) path.rectangle_first = square_to_page(corners);
        assert(path.contours.items[index].closed);
        // Its corners at most
        assert(path.points.items.len - path.contours.items[index].start <= corners.len);
    }

    /// The rectangle the path is, lying square to the page, when it's that and nothing
    /// else: one `re` made, or four corners given in turn, each side running across
    /// and down by turns, as producers draw a page's frame by lines.
    pub fn rectangle_only(path: *const Path) ?Box {
        if (path.over) return null;
        if (path.contours.items.len != 1) return null;
        if (path.rectangle_first) |kept| {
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
        assert(index < path.contours.items.len);
        const start = path.contours.items[index].start;
        const contours = path.contours.items;
        const end = if (index + 1 < contours.len)
            contours[index + 1].start
        else
            path.points.items.len;
        assert(start < end); // Each began with its point
        return path.points.items[start..end];
    }
};

/// The rectangle `corners` bound when each side runs straight across or down, as
/// a rectangle's do through a transform that neither turns it nor slants it but by
/// quarter turns; null for any other, or a corner no number gives.
fn square_to_page(corners: [4]Point) ?Box {
    for (corners, 0..) |corner, i| {
        const next_corner = corners[(i + 1) % corners.len];
        if (!std.math.isFinite(corner.x) or !std.math.isFinite(corner.y)) return null;
        // A side running aslant
        if (corner.x != next_corner.x and corner.y != next_corner.y) return null;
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

/// The rectangle four corners in turn make when their sides run across and down by
/// turns, none of no length: so each corner is one, and the four close a rectangle.
/// Null for any other four points: a bowtie's sit on a box's corners but run aslant,
/// and a line folded back on itself runs across twice.
fn turning_rectangle(corners: [4]Point) ?Box {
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

/// The path's inside, every contour closed as filling closes them, added to `shape`. A
/// path over its room adds nothing.
pub fn fill(path: *const Path, shape: *Shape) void {
    assert(path.contours.items.len <= path.points.items.len); // Each began with its point
    if (path.over) return;
    for (path.contours.items, 0..) |contour, i| {
        const points = path.contour_points(i);
        assert(contour.start < path.points.items.len);
        for (points, 0..) |point, k| shape.line(point, points[(k + 1) % points.len]);
    }
}

/// The path's stroke in `style`: each contour's segments, dashed when asked, as bands
/// with their joins and caps, added to `shape` to be filled by the nonzero rule. A
/// contour of a move alone draws nothing, and one whose segments have no length a dot
/// with round caps alone (8.5.3.2), as the way a cap faces would be anyone's guess. A
/// path over its room adds nothing.
pub fn stroke(path: *const Path, style: Stroke, shape: *Shape) void {
    assert(style.width > 0);
    assert(style.dashes.len <= dash_max); // A longer pattern is drawn solid, as it's set
    if (path.over) return;
    for (path.contours.items, 0..) |contour, index| {
        const points = path.contour_points(index);
        assert(points.len > 0); // Each began with its point
        if (!contour.segmented) continue; // A move alone
        if (points.len == 1) {
            // Its segments all of no length
            if (style.cap == .round) disc(shape, points[0], style.width / 2);
        } else if (style.dashes.len == 0) {
            const whole: Whole = .{ .points = points };
            stroke_polyline(shape, whole, contour.closed, style);
        } else stroke_dashed(shape, points, contour.closed, style);
    }
}

/// A contour's points, whole, as a polyline stroked (`stroke_polyline`) reads them.
const Whole = struct {
    points: []const Point,

    // usize: a count of a slice's items
    fn count(line: *const Whole) usize {
        return line.points.len;
    }

    // usize: an index into a slice
    fn at(line: *const Whole, index: usize) Point {
        return line.points[index];
    }
};

/// A dash's polyline as the path's points give it, none where the one before it is:
/// from where it starts on a segment (`head`), through the path's corners it turns
/// (`corners`), to where it ends (`tail`), its points read in place rather than copied.
const Polyline = struct {
    head: ?Point,
    corners: []const Point,
    tail: ?Point,

    /// A dash from `head` through `corners` to `tail`, each end left out where it's the
    /// corner beside it, so no segment has no length.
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

    // usize: a count of a slice's items
    fn count(line: *const Polyline) usize {
        return @intFromBool(line.head != null) + line.corners.len + @intFromBool(line.tail != null);
    }

    // usize: an index into a slice
    fn at(line: *const Polyline, index: usize) Point {
        const from_head = @intFromBool(line.head != null);
        if (index < from_head) return line.head.?;
        if (index - from_head < line.corners.len) return line.corners[index - from_head];
        assert(index - from_head == line.corners.len); // The tail, the last
        return line.tail.?;
    }
};

/// One polyline's bands, joins and caps, its points two at least, none where the one
/// before it is: a whole contour's (`Whole`) or a dash's (`Polyline`), each read as it
/// is held.
fn stroke_polyline(shape: *Shape, line: anytype, closed: bool, style: Stroke) void {
    const half = style.width / 2;
    const count = line.count();
    assert(count >= 2);
    assert(half > 0);
    const segments = if (closed) count else count - 1;
    for (0..segments) |k| {
        const start = line.at(k);
        const end = line.at((k + 1) % count);
        band(shape, start, end, half);
        // The join at `end` with the next segment, but at an open path's last point
        if (closed or k + 1 < segments) {
            join(shape, start, end, line.at((k + 2) % count), half, style);
        }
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

    /// Its stroke in `style`, ending at `tail` on segment `last` of the polyline
    /// `points`: a polyline turning the corners between, or a dot where it has no
    /// length, its caps facing the way the path ran.
    fn stroke(
        dash: Dash,
        shape: *Shape,
        points: []const Point,
        last: u32,
        tail: Point,
        style: Stroke,
    ) void {
        assert(dash.segment <= last);
        assert(last < points.len);
        // The ends of the segments it ran through, each but its last
        const line: Polyline = .dash(dash.head, points[dash.segment + 1 .. last + 1], tail);
        if (line.count() == 1) {
            caps_alone(shape, dash.head, dash.along, style.width / 2, style.cap);
        } else stroke_polyline(shape, line, false, style);
    }
};

/// The dashes of one polyline: its length walked, the pattern's on lengths stroked,
/// each a polyline turning the corners it reaches. Each step along it is work for the
/// page's budget, as a pattern of tiny dashes steps nearly without end: past it the
/// rest is passed over.
fn stroke_dashed(shape: *Shape, points: []const Point, closed: bool, style: Stroke) void {
    var total: f32 = 0;
    for (style.dashes) |length| total += @max(length, 0);
    const whole: Whole = .{ .points = points };
    if (!(total > 0)) return stroke_polyline(shape, whole, closed, style); // All zero: solid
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
        // The segment's way, worked out from its ends: where a dash on it is, near its
        // end, may be the end's very point
        const along = sub(end, start);
        var length = dist(start, end);
        // A segment cut into dashes; bounded by the page's budget, spent each turn
        while (length > 0) {
            if (!shape.spend(dash_step_work)) return;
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

/// The rectangle a segment's stroke covers, always wound the same way so the bands of
/// a path add up under nonzero instead of cancelling where they cross.
fn band(shape: *Shape, from: Point, to: Point, half: f32) void {
    const side = normal(from, to, half);
    polygon(shape, &.{
        .{ .x = from.x + side.x, .y = from.y + side.y },
        .{ .x = to.x + side.x, .y = to.y + side.y },
        .{ .x = to.x - side.x, .y = to.y - side.y },
        .{ .x = from.x - side.x, .y = from.y - side.y },
    });
}

/// The join at `corner` between the segments `from`–`corner` and `corner`–`to`: a
/// disc for round, the
/// triangle across the outer corner for bevel, and the miter's point when its length
/// stays within the limit (a bevel past it).
fn join(shape: *Shape, from: Point, corner: Point, to: Point, half: f32, style: Stroke) void {
    switch (style.join) {
        .round => return disc(shape, corner, half),
        .miter, .bevel => {},
    }
    assert(half > 0);
    const normal_in = normal(from, corner, half);
    const normal_out = normal(corner, to, half);
    const turn = cross(sub(corner, from), sub(to, corner));
    const sign: f32 = if (turn > 0) -1 else 1; // The outer side of the corner
    const corner_in: Point = .{
        .x = corner.x + normal_in.x * sign,
        .y = corner.y + normal_in.y * sign,
    };
    const corner_out: Point = .{
        .x = corner.x + normal_out.x * sign,
        .y = corner.y + normal_out.y * sign,
    };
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
    const tip: Point = .{ .x = corner.x + middle.x * sign, .y = corner.y + middle.y * sign };
    polygon(shape, &.{ corner_in, tip, corner_out });
}

/// The cap at `end`, the end of a segment coming from `from`.
fn cap(shape: *Shape, from: Point, end: Point, half: f32, kind: Cap) void {
    assert(half > 0);
    assert(!same(from, end)); // A segment, its way known
    switch (kind) {
        .butt => {},
        .round => disc(shape, end, half),
        .square => square(shape, end, sub(end, from), half, .ahead),
    }
}

/// A dash of no length at `at`, on a path running `along`: both its caps, a disc for
/// round, a square facing the path's way for square (its two halves, each a cap
/// standing out from the point), nothing for butt.
fn caps_alone(shape: *Shape, at: Point, along: Point, half: f32, kind: Cap) void {
    assert(half > 0);
    assert(!same(along, .{ .x = 0, .y = 0 })); // A segment's, of some length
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
fn square(shape: *Shape, at: Point, along: Point, half: f32, reach: Reach) void {
    assert(half > 0);
    assert(!same(along, .{ .x = 0, .y = 0 })); // A segment's way: it has a length
    const ahead = norm(along, half);
    const side = norm(.{ .x = -along.y, .y = along.x }, half);
    const back: Point = switch (reach) {
        .ahead => .{ .x = 0, .y = 0 },
        .both_ways => .{ .x = -ahead.x, .y = -ahead.y },
    };
    polygon(shape, &.{
        .{ .x = at.x + side.x + back.x, .y = at.y + side.y + back.y },
        .{ .x = at.x + side.x + ahead.x, .y = at.y + side.y + ahead.y },
        .{ .x = at.x - side.x + ahead.x, .y = at.y - side.y + ahead.y },
        .{ .x = at.x - side.x + back.x, .y = at.y - side.y + back.y },
    });
}

/// A disc `half` across each way at `at`: a round join or cap, or a round dot.
fn disc(shape: *Shape, at: Point, half: f32) void {
    assert(half > 0);
    var points: [round_points]Point = undefined;
    for (&points, circle) |*point, unit| {
        point.* = .{ .x = at.x + half * unit.x, .y = at.y + half * unit.y };
    }
    polygon(shape, &points);
    assert(points.len == round_points);
}

/// A polygon's edges, wound positively: reversed when its area is negative.
fn polygon(shape: *Shape, points: []const Point) void {
    assert(points.len >= 3);
    assert(points.len <= round_points);
    var area: f32 = 0;
    for (points, 0..) |point, i| area += cross(point, points[(i + 1) % points.len]);
    for (0..points.len) |i| {
        const start = points[i];
        const end = points[(i + 1) % points.len];
        if (area >= 0) shape.line(start, end) else shape.line(end, start);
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

/// The room a test's path holds.
const test_room: Room = .{ .points = 1 << 10, .contours = 1 << 8 };
/// The edges a test's shape holds.
const test_edges_max = 1 << 12;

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
    const room = try std.testing.allocator.alloc(raster.Edge, test_edges_max);
    defer std.testing.allocator.free(room);
    var budget: Budget = .unlimited;
    var shape: Shape = .init(room, shape_raster.width, shape_raster.height, &budget);
    stroke(path, style, &shape);
    @memset(pixels, 0);
    var sink: TestSink = .{ .pixels = pixels, .width = shape_raster.width };
    shape_raster.draw(&shape, .nonzero, .blended, &sink);
}

test "dashes of any pattern along any path, far from the page or near, stroke safely" {
    const alloc = std.testing.allocator;
    var shape_raster = try raster.Raster.init(alloc, 40, 40);
    defer shape_raster.deinit(alloc);
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    var pixels: [1600]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0x64617368);
    const rand = prng.random();
    // Lines as long as some dashes and gaps, whose lengths no float holds: once, the
    // length left of a segment came to a hair above none with the dash's place at its
    // very end, a dash begun there took its way from there, which was no way at all,
    // and its square caps were drawn facing nowhere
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
    // Lines where a float steps coarsely, and on the page, cut by dashes of any pattern
    for (0..2000) |_| {
        path.clear();
        // On the page, or millions of pixels past it, where a float's step is a pixel
        const far: f32 = if (rand.boolean()) 0 else 1 << 22;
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
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    path.close(); // Nothing to close yet
    path.line_to(.{ .x = 2, .y = 2 }); // Begins a contour
    path.line_to(.{ .x = 18, .y = 2 });
    path.curve_to(.{ .x = 18, .y = 18 }, .{ .x = 2, .y = 18 }, .{ .x = 2, .y = 2 });
    path.close();
    const room = try alloc.alloc(raster.Edge, test_edges_max);
    defer alloc.free(room);
    var budget: Budget = .unlimited;
    var shape: Shape = .init(room, 20, 20, &budget);
    fill(&path, &shape);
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
    var path: Path = try .init(alloc, test_room);
    defer path.deinit(alloc);
    // A triangle with a corner given twice, then closed at its start given again: once,
    // each repeat left a corner without its join, a notch in a thick line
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
    // The miter's tip above the apex, which a corner left unjoined lost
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
    // A second contour: no longer only a rectangle
    path.line_to(.{ .x = 9, .y = 9 });
    try std.testing.expect(path.rectangle_only() == null);
    // Points that happen to sit on a box's corners, as a bowtie's do, are no rectangle
    path.clear();
    path.move_to(.{ .x = 0, .y = 0 });
    path.line_to(.{ .x = 10, .y = 10 });
    path.line_to(.{ .x = 10, .y = 0 });
    path.line_to(.{ .x = 0, .y = 10 });
    path.close();
    try std.testing.expect(path.rectangle_only() == null);
    // Nor a line folded back on itself, which runs across twice
    path.clear();
    path.move_to(.{ .x = 0, .y = 0 });
    path.line_to(.{ .x = 2, .y = 0 });
    path.line_to(.{ .x = 2, .y = 2 });
    path.line_to(.{ .x = 2, .y = 1 });
    try std.testing.expect(path.rectangle_only() == null);
    // Four corners drawn by lines, back to the start, are one
    path.clear();
    path.move_to(.{ .x = 1, .y = 1 });
    path.line_to(.{ .x = 1, .y = 4 });
    path.line_to(.{ .x = 5, .y = 4 });
    path.line_to(.{ .x = 5, .y = 1 });
    path.line_to(.{ .x = 1, .y = 1 });
    const lined = path.rectangle_only().?;
    try std.testing.expectEqual(Box{ .x0 = 1, .y0 = 1, .x1 = 5, .y1 = 4 }, lined);
    // A rectangle turned a little is a polygon
    path.clear();
    path.rectangle(.{
        .{ .x = 0, .y = 0 }, .{ .x = 4, .y = 1 }, .{ .x = 3, .y = 5 }, .{ .x = -1, .y = 4 },
    });
    try std.testing.expect(path.rectangle_only() == null);
}
