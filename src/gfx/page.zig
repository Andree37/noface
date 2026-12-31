//! A grayscale pixel buffer and the shapes drawn onto it: the interface's discs, pills,
//! rounded rectangles, strokes, arcs, polygons and the icons made of them, each a closed
//! outline traced in the page's pixels (`Trace`) and filled by the one rasterizer.
const std = @import("std");
const assert = std.debug.assert;
const check = @import("../base/check.zig");
const raster = @import("raster.zig");
const flatten = @import("flatten.zig");
const Budget = @import("work_budget.zig").Budget;

pub const Point = raster.Point;

/// The gray at and above which a pixel is white in black and white.
const threshold_gray = 0x80;
/// The gray strokes, arcs and polygons are drawn in: black, as an icon's lines are.
const ink = 0x00;

/// The widest a shape's box on a page may be, which ui/draw.zig checks against the screen
/// laid out for.
pub const shape_width_max = 2048;
/// The rows of a shape's box as wide as it may be that the raster fills at once: more of
/// a narrower one.
const shape_band_rows = 32;
/// The most edges a shape is cut into, many times over what the interface's take: its
/// round parts are a few dozen lines each.
const shape_edges_max = 4096;
/// How much larger than a shape its box is every way, in pixels, so that it holds every
/// line of its round parts too.
const box_spare = 1;
const quarter_turn = std.math.pi / 2.0;
/// The cubic Béziers standing for a circle: each strays from it by a few ten-thousandths of
/// its radius.
const arcs_per_turn = 4;
const curve_strays = 3e-4;
/// The control points of the cubic Bézier standing for an arc of sweep `s` lie along the
/// circle's tangents at its ends, 4/3 tan(s/4) of the radius out.
const control_reach_per_tan = 4.0 / 3.0;
const control_sweep_parts = 4;

comptime {
    assert(arcs_per_turn * quarter_turn == 2 * std.math.pi);
    assert(shape_width_max * curve_strays + flatten.tolerance_px < box_spare);
}

/// What a page's shapes are filled with: the raster, and the room for one shape's edges.
/// Made once by whoever makes the pages drawn on and lent with each, never grown.
pub const Shapes = struct {
    raster: raster.Raster,
    edges: []raster.Edge,

    /// The memory it takes: the raster's cells and their marks, and the edges' room.
    pub const bytes: u32 = cells * @sizeOf(f32) +
        raster.Raster.marks_count(cells) * @sizeOf(u64) +
        shape_edges_max * @sizeOf(raster.Edge);
    const cells = raster.Raster.cells_count(shape_width_max, shape_band_rows);

    /// Shapes made in `alloc`, which keeps them as long as pages are drawn with them:
    /// let go of by `deinit`.
    pub fn init(alloc: std.mem.Allocator) error{OutOfMemory}!Shapes {
        var made: raster.Raster = try .init(alloc, shape_width_max, shape_band_rows);
        errdefer made.deinit(alloc);
        const edges = try alloc.alloc(raster.Edge, shape_edges_max);
        assert(made.cells.len == cells);
        assert(made.between_shapes());
        return .{ .raster = made, .edges = edges };
    }

    /// Lets go of the raster and the room, made in `alloc` by `init`.
    pub fn deinit(shapes: *Shapes, alloc: std.mem.Allocator) void {
        assert(shapes.raster.between_shapes());
        assert(shapes.edges.len == shape_edges_max);
        alloc.free(shapes.edges);
        shapes.raster.deinit(alloc);
        shapes.* = undefined;
    }
};

/// A box in a page's pixels, from its left and top to its right and bottom: every point
/// of a shape lies in its box.
pub const Bounds = struct {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,

    /// The box `spare` pixels larger every way.
    fn grown(box: Bounds, spare: f32) Bounds {
        assert(box.left <= box.right);
        assert(box.top <= box.bottom);
        return .{
            .left = box.left - spare,
            .top = box.top - spare,
            .right = box.right + spare,
            .bottom = box.bottom + spare,
        };
    }

    fn holds(box: Bounds, point: Point) bool {
        assert(!std.math.isNan(point.x));
        assert(!std.math.isNan(point.y));
        const across = point.x >= box.left and point.x <= box.right;
        return across and point.y >= box.top and point.y <= box.bottom;
    }

    /// The box round the points within `radius` of `centre`.
    fn round(centre: Point, radius: f32) Bounds {
        assert(radius >= 0);
        return .{
            .left = centre.x - radius,
            .top = centre.y - radius,
            .right = centre.x + radius,
            .bottom = centre.y + radius,
        };
    }
};

/// The closed outline of a shape being traced, in a page's pixels, into the raster's
/// shape (`Page.fill`): contours of lines and arcs, each closed as it ends.
pub const Trace = struct {
    shape: *raster.Shape,
    /// The page's pixel at the shape's top left, where its own coordinates start.
    origin: Point,
    /// Where every point lies: the shape's box, with room for its round parts' lines.
    box: Bounds,
    /// The contour being traced: where it started and where it is.
    first: Point,
    last: Point,
    open: bool,

    /// A line from where the contour is to `point`.
    fn line(t: *Trace, point: Point) void {
        assert(t.open);
        assert(t.box.holds(point));
        t.shape.line(t.local(t.last), t.local(point));
        t.last = point;
    }

    fn local(t: *const Trace, point: Point) Point {
        return .{ .x = point.x - t.origin.x, .y = point.y - t.origin.y };
    }

    fn start(t: *Trace, point: Point) void {
        assert(!t.open);
        assert(t.box.holds(point));
        t.first = point;
        t.last = point;
        t.open = true;
    }

    /// The contour closed, back to where it started.
    pub fn close(t: *Trace) void {
        assert(t.open);
        t.line(t.first);
        t.open = false;
    }

    /// A ring round `centre` from radius `inner` out to `outer`: its outer circle
    /// clockwise, its inner one back, a hole.
    pub fn ring(t: *Trace, centre: Point, outer: f32, inner: f32) void {
        assert(inner > 0);
        assert(inner < outer);
        const turn = arcs_per_turn * quarter_turn;
        t.arc(centre, outer, 0, turn);
        t.close();
        t.arc(centre, inner, turn, 0);
        t.close();
    }

    /// A closed contour through `points`.
    pub fn polygon(t: *Trace, points: []const [2]f32) void {
        assert(points.len >= 3);
        t.start(.{ .x = points[0][0], .y = points[0][1] });
        for (points[1..]) |point| t.line(.{ .x = point[0], .y = point[1] });
        t.close();
    }

    /// The arc of the circle `radius` round `centre` from angle `from` to `to`, in radians
    /// clockwise on the screen, either way round: joined to the contour by a line, or its start.
    pub fn arc(t: *Trace, centre: Point, radius: f32, from: f32, to: f32) void {
        assert(radius >= 0);
        const two_turns = 2 * arcs_per_turn * quarter_turn;
        assert(@abs(to - from) <= two_turns);
        const begin = on_circle(centre, radius, from);
        if (t.open) t.line(begin) else t.start(begin);
        const count: u32 = @intFromFloat(@max(@ceil(@abs(to - from) / quarter_turn), 1));
        const step = (to - from) / @as(f32, @floatFromInt(count));
        for (0..count) |index| {
            const a0 = from + step * @as(f32, @floatFromInt(index));
            var cut: flatten.Cut = .of(arc_curve(centre, radius, a0, a0 + step));
            for (0..flatten.pieces_max) |_| {
                const point = cut.next() orelse break;
                t.line(point);
            }
        }
    }
};

/// The point at angle `angle` on the circle `radius` round `centre`.
fn on_circle(centre: Point, radius: f32, angle: f32) Point {
    assert(radius >= 0);
    assert(std.math.isFinite(angle));
    return .{ .x = centre.x + radius * @cos(angle), .y = centre.y + radius * @sin(angle) };
}

/// The cubic Bézier standing for the arc of the circle `radius` round `centre` from
/// angle `from` to `to`, a quarter turn at most.
fn arc_curve(centre: Point, radius: f32, from: f32, to: f32) [4]Point {
    assert(@abs(to - from) <= quarter_turn * (1 + std.math.floatEps(f32) * 8));
    const reach = radius * control_reach_per_tan * @tan((to - from) / control_sweep_parts);
    const start = on_circle(centre, radius, from);
    const end = on_circle(centre, radius, to);
    return .{
        start,
        .{ .x = start.x - reach * @sin(from), .y = start.y + reach * @cos(from) },
        .{ .x = end.x + reach * @sin(to), .y = end.y - reach * @cos(to) },
        end,
    };
}

/// Where a shape's coverage goes: each run blended toward `value` by its coverage, from
/// the shape's top left at (`left`, `top`).
const Blend = struct {
    page: Page,
    left: u32,
    top: u32,
    value: u8,

    pub fn run(blend: *Blend, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(coverage <= 1);
        const at = (blend.top + y) * blend.page.stride + blend.left;
        const pixels = blend.page.buf[at + x0 .. at + x1];
        const covered_whole = coverage >= 1;
        if (covered_whole) {
            @memset(pixels, blend.value);
            return;
        }
        for (pixels) |*pixel| pixel.* = raster.moved(pixel.*, blend.value, coverage);
    }

    /// The page's pixels from the shape's first on.
    pub fn bounds(blend: *const Blend) raster.Box {
        assert(blend.left <= blend.page.width);
        assert(blend.top <= blend.page.height);
        const width = blend.page.width - blend.left;
        return .{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = blend.page.height - blend.top };
    }
};

/// A bar with round ends: the points within `radius` of the line from `from` to `to`.
/// With both ends one point, a disc.
const Capsule = struct {
    from: Point,
    to: Point,
    radius: f32,

    fn box(c: Capsule) Bounds {
        assert(c.radius > 0);
        return .{
            .left = @min(c.from.x, c.to.x) - c.radius,
            .top = @min(c.from.y, c.to.y) - c.radius,
            .right = @max(c.from.x, c.to.x) + c.radius,
            .bottom = @max(c.from.y, c.to.y) + c.radius,
        };
    }

    /// Half a circle round each end, facing away from the other, joined by the bar's
    /// sides: one point's two halves make its whole circle.
    pub fn trace(c: Capsule, t: *Trace) void {
        assert(c.radius > 0);
        const way = std.math.atan2(c.to.y - c.from.y, c.to.x - c.from.x);
        assert(std.math.isFinite(way));
        t.arc(c.to, c.radius, way - quarter_turn, way + quarter_turn);
        t.arc(c.from, c.radius, way + quarter_turn, way + 3 * quarter_turn);
        t.close();
    }
};

/// A stroke along the arc of the circle `radius` round `centre` from angle `from` to `to`,
/// `half` either side of it, with round ends that stay apart.
const Band = struct {
    centre: Point,
    radius: f32,
    from: f32,
    to: f32,
    half: f32,

    fn box(b: Band) Bounds {
        assert(b.half > 0);
        return .round(b.centre, b.radius + b.half);
    }

    /// Along its outer side, round its end, back along its inner side and round its
    /// start.
    pub fn trace(b: Band, t: *Trace) void {
        const clockwise = b.from < b.to;
        assert(clockwise);
        assert(b.half < b.radius);
        const turn = arcs_per_turn * quarter_turn;
        const between_ends = (turn - (b.to - b.from)) * b.radius;
        assert(between_ends >= 2 * b.half);
        const start = on_circle(b.centre, b.radius, b.from);
        const end = on_circle(b.centre, b.radius, b.to);
        const half_turn = 2 * quarter_turn;
        t.arc(b.centre, b.radius + b.half, b.from, b.to);
        t.arc(end, b.half, b.to, b.to + half_turn);
        t.arc(b.centre, b.radius - b.half, b.to, b.from);
        t.arc(start, b.half, b.from + half_turn, b.from + 2 * half_turn);
        t.close();
    }
};

/// A ring round `centre` from radius `inner` out to `outer`.
const Ring = struct {
    centre: Point,
    outer: f32,
    inner: f32,

    pub fn trace(round: Ring, t: *Trace) void {
        t.ring(round.centre, round.outer, round.inner);
    }
};

/// A rectangle from (`x`, `y`), `w` by `h`, its corners arcs of `radius`.
const RoundRect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    radius: f32,

    fn box(r: RoundRect) Bounds {
        assert(r.w > 0);
        assert(r.h > 0);
        return .{ .left = r.x, .top = r.y, .right = r.x + r.w, .bottom = r.y + r.h };
    }

    /// Clockwise from its top right corner.
    pub fn trace(r: RoundRect, t: *Trace) void {
        assert(r.radius >= 0);
        assert(r.radius <= @min(r.w, r.h) / 2);
        const near_x = r.x + r.radius;
        const far_x = r.x + r.w - r.radius;
        const near_y = r.y + r.radius;
        const far_y = r.y + r.h - r.radius;
        const q = quarter_turn;
        t.arc(.{ .x = far_x, .y = near_y }, r.radius, -q, 0);
        t.arc(.{ .x = far_x, .y = far_y }, r.radius, 0, q);
        t.arc(.{ .x = near_x, .y = far_y }, r.radius, q, 2 * q);
        t.arc(.{ .x = near_x, .y = near_y }, r.radius, 2 * q, 3 * q);
        t.close();
    }
};

/// A polygon through its corners.
const Polygon = struct {
    points: []const [2]f32,

    fn box(polygon: Polygon) Bounds {
        assert(polygon.points.len >= 3);
        const first = polygon.points[0];
        var bounds: Bounds = .{
            .left = first[0],
            .top = first[1],
            .right = first[0],
            .bottom = first[1],
        };
        for (polygon.points[1..]) |point| {
            bounds.left = @min(bounds.left, point[0]);
            bounds.top = @min(bounds.top, point[1]);
            bounds.right = @max(bounds.right, point[0]);
            bounds.bottom = @max(bounds.bottom, point[1]);
        }
        assert(bounds.left <= bounds.right);
        return bounds;
    }

    pub fn trace(polygon: Polygon, t: *Trace) void {
        t.polygon(polygon.points);
    }
};

pub const Page = struct {
    buf: []u8,
    width: u32,
    height: u32,
    stride: u32,
    /// What its shapes are filled with (`fill`), lent by whoever made the page: none for a
    /// page no shape is filled on.
    shapes: ?*Shapes = null,

    /// Whether the buffer holds every row, each `stride` apart and the last at least
    /// `width` long, with every pixel's index in 32 bits.
    pub fn holds_rows(p: Page) bool {
        if (p.stride < p.width) return false;
        if (p.height == 0) return true;
        const needed = @as(u64, p.height - 1) * p.stride + p.width;
        return needed <= p.buf.len and needed <= std.math.maxInt(u32);
    }

    /// Fills a rectangle, clipped to the page.
    pub fn fill_rect(p: Page, x: u32, y: u32, w: u32, h: u32, value: u8) void {
        check.that(p.holds_rows(), "fill stays inside the page buffer");
        if (x >= p.width or y >= p.height) return;
        const width = @min(w, p.width - x);
        const row_end = @min(y +| h, p.height);
        assert(x + width <= p.width);
        var row = y;
        while (row < row_end) : (row += 1) {
            const start = row * p.stride + x;
            @memset(p.buf[start .. start + width], value);
        }
    }

    /// Fills the closed outline `outline` traces, every point of it within `box`, in gray
    /// `value` by the nonzero rule, clipped to the page. Its contours never overlap.
    pub fn fill(p: Page, box: Bounds, value: u8, outline: anytype) void {
        assert(p.holds_rows());
        const spared = box.grown(box_spare);
        const clipped = p.clip(spared) orelse return;
        const width = clipped.x1 - clipped.x0;
        const height = clipped.y1 - clipped.y0;
        check.that(p.shapes != null, "a page drawn on with shapes has their raster lent");
        const lent = p.shapes.?;
        const shapes = &lent.raster;
        assert(shapes.between_shapes());
        assert(shapes.holds(width));
        shapes.resize(width, height);
        var budget: Budget = .unlimited;
        var shape: raster.Shape = .init(lent.edges, width, height, &budget);
        var t: Trace = .{
            .shape = &shape,
            .origin = .{ .x = @floatFromInt(clipped.x0), .y = @floatFromInt(clipped.y0) },
            .box = spared,
            .first = undefined,
            .last = undefined,
            .open = false,
        };
        outline.trace(&t);
        assert(!t.open);
        assert(shape.over == null);
        var blend: Blend = .{ .page = p, .left = clipped.x0, .top = clipped.y0, .value = value };
        shapes.draw(&shape, .nonzero, .stored, &blend);
        assert(shapes.between_shapes());
    }

    /// The pixels of the page `box` reaches: from the pixel its left and top fall in to
    /// the one its right and bottom do. Null when none.
    fn clip(p: Page, box: Bounds) ?raster.Box {
        assert(std.math.isFinite(box.left));
        assert(std.math.isFinite(box.top));
        assert(std.math.isFinite(box.right));
        assert(std.math.isFinite(box.bottom));
        const width: f32 = @floatFromInt(p.width);
        const height: f32 = @floatFromInt(p.height);
        const x0 = @max(@floor(box.left), 0);
        const y0 = @max(@floor(box.top), 0);
        const x1 = @min(@ceil(box.right), width);
        const y1 = @min(@ceil(box.bottom), height);
        if (!(x0 < x1) or !(y0 < y1)) return null;
        return .{
            .x0 = @intFromFloat(x0),
            .y0 = @intFromFloat(y0),
            .x1 = @intFromFloat(x1),
            .y1 = @intFromFloat(y1),
        };
    }

    /// Fills a rounded bar from `x0` to `x1` at height `cy`, `radius` tall each side, in any
    /// gray, with smooth edges: a disc when `x0 == x1`.
    pub fn pill(p: Page, x0: f32, x1: f32, cy: f32, radius: f32, value: u8) void {
        assert(x0 <= x1);
        assert(radius > 0);
        const bar: Capsule = .{
            .from = .{ .x = x0, .y = cy },
            .to = .{ .x = x1, .y = cy },
            .radius = radius,
        };
        p.fill(bar.box(), value, bar);
    }

    /// Fills a rectangle with rounded corners, in any gray, with smooth edges. Its
    /// corners fit it: the radius is at most half its shorter side.
    pub fn round_rect(p: Page, x: u32, y: u32, w: u32, h: u32, radius: f32, value: u8) void {
        assert(w > 0);
        assert(h > 0);
        const shape: RoundRect = .{
            .x = @floatFromInt(x),
            .y = @floatFromInt(y),
            .w = @floatFromInt(w),
            .h = @floatFromInt(h),
            .radius = radius,
        };
        p.fill(shape.box(), value, shape);
    }

    /// Smooth black line with round ends.
    pub fn stroke(p: Page, x0: f32, y0: f32, x1: f32, y1: f32, width: f32) void {
        assert(width > 0);
        const line: Capsule = .{
            .from = .{ .x = x0, .y = y0 },
            .to = .{ .x = x1, .y = y1 },
            .radius = width / 2,
        };
        p.fill(line.box(), ink, line);
    }

    /// A smooth black arc around (`cx`, `cy`) from angle `from` to `to`, in radians,
    /// clockwise, `width` wide with round ends.
    pub fn arc(p: Page, cx: f32, cy: f32, radius: f32, from: f32, to: f32, width: f32) void {
        assert(radius > 0);
        assert(width > 0);
        const band: Band = .{
            .centre = .{ .x = cx, .y = cy },
            .radius = radius,
            .from = from,
            .to = to,
            .half = width / 2,
        };
        p.fill(band.box(), ink, band);
    }

    /// A smooth black ring round (`cx`, `cy`), `width` wide about `radius`.
    pub fn stroke_ring(p: Page, cx: f32, cy: f32, radius: f32, width: f32) void {
        assert(width > 0);
        assert(radius > width / 2);
        const round: Ring = .{
            .centre = .{ .x = cx, .y = cy },
            .outer = radius + width / 2,
            .inner = radius - width / 2,
        };
        p.fill(.round(round.centre, round.outer), ink, round);
    }

    /// Fills a black polygon through `points`, with smooth edges.
    pub fn fill_poly(p: Page, points: []const [2]f32) void {
        assert(points.len >= 3);
        const polygon: Polygon = .{ .points = points };
        p.fill(polygon.box(), ink, polygon);
    }

    /// A disc of whole radius `radius` centred on pixel (`cx`, `cy`), in any gray, with
    /// smooth edges: round about that pixel's middle.
    pub fn disc(p: Page, cx: i32, cy: i32, radius: i32, value: u8) void {
        assert(radius > 0);
        const centre: Point = .{
            .x = @as(f32, @floatFromInt(cx)) + 0.5,
            .y = @as(f32, @floatFromInt(cy)) + 0.5,
        };
        const round: Capsule = .{ .from = centre, .to = centre, .radius = @floatFromInt(radius) };
        p.fill(round.box(), value, round);
    }

    /// Lifts each gray toward white in step, black to `floor` and white kept white: for
    /// secondary text and lines, and what a sheet rises over.
    pub fn tint(p: Page, x: u32, y: u32, w: u32, h: u32, floor: u8) void {
        assert(p.holds_rows());
        if (x >= p.width) return;
        const width = @min(w, p.width - x);
        const row_end = @min(y +| h, p.height);
        assert(x + width <= p.width);
        var row = y;
        while (row < row_end) : (row += 1) {
            const start = row * p.stride + x;
            for (p.buf[start .. start + width]) |*px| {
                const span: u32 = 255 - @as(u32, floor);
                px.* = @intCast(@as(u32, floor) + @as(u32, px.*) * span / 255);
            }
        }
    }

    /// Forces a band to pure black and white, for waveforms that can't show gray.
    pub fn threshold(p: Page, top: u32, height: u32) void {
        assert(p.holds_rows());
        assert((@as(u64, top) + height) * p.stride <= p.buf.len);
        const start = top * p.stride;
        for (p.buf[start .. start + height * p.stride]) |*px| {
            px.* = if (px.* < threshold_gray) 0x00 else 0xff;
        }
    }

    /// Lays an icon drawn in black on the white `tile` onto this page in white, centred on
    /// (`cx`, `cy`), each pixel lightened as far as the icon covers it. Clipped to the page.
    pub fn stamp_white(p: Page, tile: Page, cx: i32, cy: i32) void {
        assert(p.holds_rows());
        assert(tile.holds_rows());
        const left = cx - @as(i32, @intCast(tile.width / 2));
        const top = cy - @as(i32, @intCast(tile.height / 2));
        for (0..tile.height) |row| {
            const y = top + @as(i32, @intCast(row));
            if (y < 0 or y >= p.height) continue;
            for (0..tile.width) |col| {
                const x = left + @as(i32, @intCast(col));
                if (x < 0 or x >= p.width) continue;
                const at = @as(u32, @intCast(y)) * p.stride + @as(u32, @intCast(x));
                const cover: u32 = 0xff - @as(u32, tile.buf[row * tile.stride + col]);
                const bg: u32 = p.buf[at];
                p.buf[at] = @intCast(bg + (0xff - bg) * cover / 0xff);
            }
        }
    }

    /// Copies a `w` by `h` gray picture, exactly that many pixels, to (`x`, `y`): none of it
    /// when the box leaves the page.
    pub fn copy_image(p: Page, x: u32, y: u32, src: []const u8, w: u32, h: u32) void {
        assert(p.holds_rows());
        assert(src.len == @as(u64, w) * h);
        if (@as(u64, x) + w > p.width or @as(u64, y) + h > p.height) return;
        for (0..h) |row| {
            @memcpy(p.buf[(y + row) * p.stride + x ..][0..w], src[row * w ..][0..w]);
        }
    }
};

/// The ink on `page`, in whole pixels' worth: how much of it is covered, all told.
fn covered(page: Page) f32 {
    var total: u64 = 0;
    for (0..page.height) |row| {
        for (page.buf[row * page.stride ..][0..page.width]) |pixel| total += 0xff - pixel;
    }
    return @as(f32, @floatFromInt(total)) / 0xff;
}

test "rounded rectangles at the page's left edge with corners of half their width draw" {
    var buf: [12 * 12]u8 = undefined;
    var shapes: Shapes = try .init(std.testing.allocator);
    defer shapes.deinit(std.testing.allocator);
    const p = Page{ .buf = &buf, .width = 12, .height = 12, .stride = 12, .shapes = &shapes };
    for (1..12) |w| for (1..12) |h| {
        @memset(&buf, 0xff);
        const width: u32 = @intCast(w);
        const height: u32 = @intCast(h);
        const radius = @as(f32, @floatFromInt(@min(width, height))) / 2;
        p.round_rect(0, 0, width, height, radius, 0x00);
        const middle = buf[(height / 2) * 12 + width / 2];
        try std.testing.expect(middle < 0xff);
    };
}

test "rounded rectangles fill square in the middle and along their sides, not the corners" {
    var buf: [20 * 20]u8 = @splat(0xff);
    var shapes: Shapes = try .init(std.testing.allocator);
    defer shapes.deinit(std.testing.allocator);
    const p = Page{ .buf = &buf, .width = 20, .height = 20, .stride = 20, .shapes = &shapes };
    p.round_rect(0, 0, 20, 20, 6, 0x00);
    try std.testing.expectEqual(@as(u8, 0x00), buf[10 * 20 + 10]);
    try std.testing.expectEqual(@as(u8, 0x00), buf[0 * 20 + 10]);
    try std.testing.expectEqual(@as(u8, 0xff), buf[0]);
}

test "stamped icons lighten by how much they cover, over any gray" {
    const columns = 8;
    const stride = 10;
    const black = 0x00;
    const mid_gray = 0x40;
    var under: [stride * 8]u8 = @splat(black);
    for (0..8) |row| @memset(under[row * stride + 4 .. row * stride + columns], mid_gray);
    const page = Page{ .buf = &under, .width = columns, .height = 8, .stride = stride };
    const full = 0x00;
    const half = 0x80;
    const none = 0xff;
    var tile_buf = [6 * 2]u8{
        full, half, full, half, none, none,
        none, none, none, none, none, none,
    };
    const tile = Page{ .buf = &tile_buf, .width = 4, .height = 2, .stride = 6 };
    page.stamp_white(tile, 4, 4);
    const first_row = under[3 * stride ..][0..stride].*;
    const stamped = [_]u8{ 0xff, 0x7f, 0xff, 0x9f };
    try std.testing.expectEqualSlices(u8, &stamped, first_row[2..6]);
    const beside = [_]u8{ mid_gray, mid_gray };
    try std.testing.expectEqualSlices(u8, &beside, first_row[6..columns]);
    const past_the_width = [_]u8{ black, black };
    try std.testing.expectEqualSlices(u8, &past_the_width, first_row[columns..]);
    try std.testing.expectEqual(@as(u8, black), under[4 * stride + 2]);
}

test "an icon stamped past the page's edges changes nothing outside it" {
    var under: [10 * 8]u8 = @splat(0x00);
    const page = Page{ .buf = &under, .width = 8, .height = 8, .stride = 10 };
    var tile_buf: [6 * 2]u8 = @splat(0x00);
    const tile = Page{ .buf = &tile_buf, .width = 4, .height = 2, .stride = 6 };
    page.stamp_white(tile, -1, 7);
    page.stamp_white(tile, 100, 100);
    try std.testing.expectEqual(@as(u8, 0xff), under[6 * 10]);
    for (0..8) |row| try std.testing.expectEqual(@as(u8, 0), under[row * 10 + 8]);
}

test "discs have smooth edges" {
    var buf: [21 * 21]u8 = @splat(0xff);
    var shapes: Shapes = try .init(std.testing.allocator);
    defer shapes.deinit(std.testing.allocator);
    const page = Page{ .buf = &buf, .width = 21, .height = 21, .stride = 21, .shapes = &shapes };
    page.disc(10, 10, 6, 0x00);
    try std.testing.expectEqual(@as(u8, 0x00), buf[10 * 21 + 10]);
    try std.testing.expectEqual(@as(u8, 0xff), buf[0]);
    var grays: u32 = 0;
    for (buf) |v| {
        if (v != 0x00 and v != 0xff) grays += 1;
    }
    try std.testing.expect(grays > 8);
}

test "a disc or a pill off the page draws nothing" {
    var buf: [21 * 21]u8 = @splat(0xff);
    var shapes: Shapes = try .init(std.testing.allocator);
    defer shapes.deinit(std.testing.allocator);
    const page = Page{ .buf = &buf, .width = 21, .height = 21, .stride = 21, .shapes = &shapes };
    page.disc(-30, 0, 4, 0x00);
    page.pill(-50, 50, -50, 2, 0x00);
    try std.testing.expect(std.mem.allEqual(u8, &buf, 0xff));
}

test "tints clip to the page, lift black to their floor and leave white white" {
    var buf: [4 * 4]u8 = @splat(0x00);
    buf[15] = 0xff;
    const page = Page{ .buf = &buf, .width = 4, .height = 4, .stride = 4 };
    const past_the_right_edge = 5;
    page.tint(past_the_right_edge, 0, 2, 2, 0xc8);
    try std.testing.expectEqual(@as(u8, 0x00), buf[0]);
    page.tint(0, 1, 2, std.math.maxInt(u32), 0x50);
    try std.testing.expectEqual(@as(u8, 0x50), buf[4]);
    page.tint(0, 0, 10, 10, 0xc8);
    try std.testing.expectEqual(@as(u8, 0xc8), buf[0]);
    try std.testing.expectEqual(@as(u8, 0xff), buf[15]);
}

test "every shape covers its own area, to within the cut of its round parts" {
    var buf: [96 * 80]u8 = undefined;
    var shapes: Shapes = try .init(std.testing.allocator);
    defer shapes.deinit(std.testing.allocator);
    const page = Page{ .buf = &buf, .width = 90, .height = 80, .stride = 96, .shapes = &shapes };
    const pi = std.math.pi;
    const Drawn = enum { pill, box, stroke, triangle, disc, half_ring, ring };
    const Case = struct { area: f32, round_length: f32, shape: Drawn };
    const cases = [_]Case{
        .{ .shape = .pill, .area = 2 * 9.5 * 41 + pi * 9.5 * 9.5, .round_length = 2 * pi * 9.5 },
        .{ .shape = .box, .area = 60 * 50 - (4 - pi) * 12 * 12, .round_length = 2 * pi * 12 },
        .{ .shape = .stroke, .area = 4 * 50 + pi * 2 * 2, .round_length = 2 * pi * 2 },
        .{ .shape = .triangle, .area = 0.5 * 40 * 30, .round_length = 0 },
        .{ .shape = .disc, .area = pi * 6 * 6, .round_length = 2 * pi * 6 },
        .{ .shape = .half_ring, .area = pi * 20 * 6 + pi * 3 * 3, .round_length = 2 * pi * 23 },
        .{ .shape = .ring, .area = pi * (23 * 23 - 17 * 17), .round_length = 2 * pi * 40 },
    };
    for (cases) |case| {
        @memset(&buf, 0xff);
        switch (case.shape) {
            .pill => page.pill(20.3, 61.3, 30.6, 9.5, 0x00),
            .box => page.round_rect(10, 12, 60, 50, 12, 0x00),
            .stroke => page.stroke(10, 10, 40, 50, 4),
            .triangle => page.fill_poly(&.{ .{ 10, 10 }, .{ 50, 10 }, .{ 10, 40 } }),
            .disc => page.disc(40, 40, 6, 0x00),
            .half_ring => page.arc(45, 40, 20, 0, pi, 6),
            .ring => page.stroke_ring(45, 40, 20, 6),
        }
        const cut_off = case.round_length * flatten.tolerance_px;
        const rounded_to_grays = case.area / 255;
        try std.testing.expectApproxEqAbs(case.area, covered(page), cut_off + rounded_to_grays);
    }
}

test "pills fill their middle and blend their edge" {
    var buf: [20 * 10]u8 = @splat(0xff);
    var shapes: Shapes = try .init(std.testing.allocator);
    defer shapes.deinit(std.testing.allocator);
    const p = Page{ .buf = &buf, .width = 20, .height = 10, .stride = 20, .shapes = &shapes };
    p.pill(5, 14, 5, 4, 0x00);
    const middle = buf[5 * 20 + 10];
    const outside = buf[0];
    const round_end = buf[5 * 20 + 1];
    try std.testing.expectEqual(@as(u8, 0x00), middle);
    try std.testing.expectEqual(@as(u8, 0xff), outside);
    try std.testing.expect(round_end > 0x00);
    try std.testing.expect(round_end < 0xff);
}

test "shapes blend toward their gray over what's drawn, and leave the rest" {
    var buf: [40 * 40]u8 = @splat(0x40);
    var shapes: Shapes = try .init(std.testing.allocator);
    defer shapes.deinit(std.testing.allocator);
    const page = Page{ .buf = &buf, .width = 40, .height = 40, .stride = 40, .shapes = &shapes };
    page.pill(10, 30, 20, 6, 0xc0);
    const covered_whole = buf[20 * 40 + 20];
    const outside = buf[2 * 40 + 2];
    try std.testing.expectEqual(@as(u8, 0xc0), covered_whole);
    try std.testing.expectEqual(@as(u8, 0x40), outside);
    for (buf) |pixel| {
        try std.testing.expect(pixel >= 0x40);
        try std.testing.expect(pixel <= 0xc0);
    }
    const over_the_bottom_edge = 39.5;
    page.pill(-10, 60, over_the_bottom_edge, 3, 0x00);
    try std.testing.expectEqual(@as(u8, 0x00), buf[39 * 40]);
}

test "fills clip to the page, even when they start off it" {
    var buf: [16]u8 = @splat(0xff);
    const p = Page{ .buf = &buf, .width = 4, .height = 4, .stride = 4 };
    p.fill_rect(3, 3, 10, 10, 0);
    try std.testing.expectEqual(@as(u8, 0), buf[15]);
    try std.testing.expectEqual(@as(u8, 0xff), buf[14]);
    p.fill_rect(9, 0, 2, 2, 0);
    p.fill_rect(0, 9, 2, 2, 0);
    try std.testing.expectEqual(@as(u8, 0xff), buf[0]);
}
