//! An SVG element's geometry as a path (SVG 1.1 Second Edition, 8 and 9): its path data, as
//! far as it reads (F.2), or a basic shape, made the moves, lines and cubic curves of the
//! renderer's path (path.zig) through the element's transform (7.4, 7.6); and the box its
//! points reach (7.11).
const std = @import("std");
const assert = std.debug.assert;
const Box = @import("../pdf/matrix.zig").Box;
const raster = @import("../gfx/raster.zig");
const Budget = @import("../gfx/work_budget.zig").Budget;
const flatten = @import("../gfx/flatten.zig");
const svg_header = @import("../gfx/svg_header.zig");
const numbers = @import("../gfx/svg_numbers.zig");
const path_mod = @import("path.zig");
const painter_mod = @import("painter.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;

/// The most commands one path data's commands may give: as many as its path holds
/// points, each command a point at least, so past it nothing more could be drawn.
const commands_max: u32 = painter_mod.path_room.points;
/// The longest a curve's quarter turns: an arc is cut into cubics of no more.
const quarter_turn = std.math.pi / 2.0;
/// A cubic's control points along the tangent at its ends, for the arc of a quarter of a
/// circle it draws, of the radius: 4/3 tan(θ/4) for θ a quarter turn.
const quarter_control = 4.0 / 3.0 * @tan(quarter_turn / 4.0);

/// Draws an element's geometry into a path, each point through `ctm`. The geometry's
/// functions here take it, or `Bounds`, alike.
pub const Pen = struct {
    path: *path_mod.Path,
    /// What its curves' cutting is charged to: the page's.
    budget: *Budget,
    ctm: Matrix,
    at: [2]f32 = .{ 0, 0 },
    start: [2]f32 = .{ 0, 0 },

    pub fn move_to(pen: *Pen, x: f32, y: f32) void {
        pen.path.move_to(pen.placed(x, y));
        pen.at = .{ x, y };
        pen.start = .{ x, y };
    }

    pub fn line_to(pen: *Pen, x: f32, y: f32) void {
        pen.path.line_to(pen.placed(x, y));
        pen.at = .{ x, y };
    }

    pub fn cubic_to(pen: *Pen, c1: [2]f32, c2: [2]f32, to: [2]f32) void {
        const first = pen.placed(c1[0], c1[1]);
        const second = pen.placed(c2[0], c2[1]);
        pen.path.curve_to(pen.budget, first, second, pen.placed(to[0], to[1]));
        pen.at = to;
    }

    /// The subpath closed (8.3.3): the current point back at its start.
    pub fn close(pen: *Pen) void {
        pen.path.close();
        pen.at = pen.start;
    }

    fn placed(pen: *const Pen, x: f32, y: f32) raster.Point {
        const at = pen.ctm.apply(x, y);
        return .{ .x = at[0], .y = at[1] };
    }
};

/// Takes an element's geometry as `Pen` does, keeping the box its lines and curves reach
/// through `ctm`: in its own user space, its bounding box (7.11).
pub const Bounds = struct {
    ctm: Matrix = .{},
    at: [2]f32 = .{ 0, 0 },
    start: [2]f32 = .{ 0, 0 },
    low: [2]f32 = .{ std.math.inf(f32), std.math.inf(f32) },
    high: [2]f32 = .{ -std.math.inf(f32), -std.math.inf(f32) },

    pub fn move_to(bounds: *Bounds, x: f32, y: f32) void {
        bounds.reach(.{ x, y });
        bounds.at = .{ x, y };
        bounds.start = .{ x, y };
    }

    pub fn line_to(bounds: *Bounds, x: f32, y: f32) void {
        bounds.reach(.{ x, y });
        bounds.at = .{ x, y };
    }

    pub fn cubic_to(bounds: *Bounds, c1: [2]f32, c2: [2]f32, to: [2]f32) void {
        const ctm = &bounds.ctm;
        const from = bounds.at;
        assert(!(bounds.low[0] > bounds.high[0]) or bounds.low[0] == std.math.inf(f32));
        assert(!(bounds.low[1] > bounds.high[1]) or bounds.low[1] == std.math.inf(f32));
        const ends = [2][2]f32{ ctm.apply(from[0], from[1]), ctm.apply(to[0], to[1]) };
        const controls = [2][2]f32{ ctm.apply(c1[0], c1[1]), ctm.apply(c2[0], c2[1]) };
        bounds.reach(to);
        for (&bounds.low, &bounds.high, 0..) |*low, *high, axis| {
            const curve = [4]f64{
                ends[0][axis], controls[0][axis], controls[1][axis], ends[1][axis],
            };
            for (turns_of(curve)) |t| {
                if (!(t > 0) or !(t < 1)) continue;
                const turned: f32 = @floatCast(cubic_at(curve, t));
                low.* = @min(low.*, turned);
                high.* = @max(high.*, turned);
            }
        }
        bounds.at = to;
    }

    pub fn close(bounds: *Bounds) void {
        bounds.at = bounds.start;
    }

    /// The box the points reach, null for none.
    pub fn box(bounds: *const Bounds) ?Box {
        if (!(bounds.low[0] <= bounds.high[0])) return null;
        if (!(bounds.low[1] <= bounds.high[1])) return null;
        const reached: Box = .{
            .x0 = bounds.low[0],
            .y0 = bounds.low[1],
            .x1 = bounds.high[0],
            .y1 = bounds.high[1],
        };
        assert(reached.x0 <= reached.x1);
        assert(reached.y0 <= reached.y1);
        return reached;
    }

    /// A rectangle taken in by its corners.
    pub fn take_in(bounds: *Bounds, rect: Box) void {
        assert(!(rect.x0 > rect.x1));
        assert(!(rect.y0 > rect.y1));
        bounds.reach(.{ rect.x0, rect.y0 });
        bounds.reach(.{ rect.x1, rect.y0 });
        bounds.reach(.{ rect.x0, rect.y1 });
        bounds.reach(.{ rect.x1, rect.y1 });
    }

    fn reach(bounds: *Bounds, given: [2]f32) void {
        const point = bounds.ctm.apply(given[0], given[1]);
        bounds.low = .{ @min(bounds.low[0], point[0]), @min(bounds.low[1], point[1]) };
        bounds.high = .{ @max(bounds.high[0], point[0]), @max(bounds.high[1], point[1]) };
    }
};

/// Where along a cubic of one coordinate it may turn back, its derivative 0: numbers past its
/// ends, or none at all, where it doesn't.
fn turns_of(curve: [4]f64) [2]f64 {
    const squared = curve[3] - 3 * curve[2] + 3 * curve[1] - curve[0];
    const linear = 2 * (curve[2] - 2 * curve[1] + curve[0]);
    const constant = curve[1] - curve[0];
    const root = @sqrt(linear * linear - 4 * squared * constant);
    const sum = -(linear + std.math.copysign(root, linear)) / 2;
    return .{ sum / squared, constant / sum };
}

/// A cubic of one coordinate at `t` of its way.
fn cubic_at(curve: [4]f64, t: f64) f64 {
    assert(t > 0);
    assert(t < 1);
    const left = 1 - t;
    return left * left * left * curve[0] + 3 * left * left * t * curve[1] +
        3 * left * t * t * curve[2] + t * t * t * curve[3];
}

/// The transform from `objectBoundingBox` units, fractions of `box`'s sides, to user space
/// (7.11): null for no box, or one of no width or height, as far as its numbers tell.
pub fn box_units(box: ?Box) ?Matrix {
    const reached = box orelse return null;
    const width = reached.x1 - reached.x0;
    const height = reached.y1 - reached.y0;
    const across = @max(@abs(reached.x0), @abs(reached.x1));
    const down = @max(@abs(reached.y0), @abs(reached.y1));
    const least_told = std.math.floatEps(f32) * @max(across, down);
    if (!(width > least_told) or !(height > least_told)) return null;
    const units: Matrix = .{ .a = width, .d = height, .e = reached.x0, .f = reached.y0 };
    assert(units.a > 0);
    assert(units.d > 0);
    return units;
}

/// What path data reads as it goes: the command, and the control point a smooth curve
/// reflects (8.3.6, 8.3.7), with the kind of curve that left it.
const Reading = struct {
    command: u8 = 0,
    control: [2]f32 = .{ 0, 0 },
    control_of: enum { none, cubic, quadratic } = .none,
};

/// Path data `d` (8.3) drawn with `pen`, as far as it reads, no more than
/// `commands_max` commands.
pub fn path_data(pen: anytype, d: []const u8) void {
    assert(d.len <= std.math.maxInt(u32));
    var s: numbers.Scanner = .{ .text = d };
    var reading: Reading = .{};
    for (0..commands_max) |_| {
        const before = s.at;
        const next = s.peek() orelse return;
        if (std.ascii.isAlphabetic(next)) {
            s.at += 1;
            reading.command = next;
        } else if (reading.command == 0 or std.ascii.toLower(reading.command) == 'z') {
            return;
        } else if (reading.command == 'M') {
            // SVG 1.1, 8.3.2
            reading.command = 'L';
        } else if (reading.command == 'm') {
            reading.command = 'l';
        }
        if (!command(pen, &s, &reading)) return;
        assert(s.at > before);
        s.skip_separator();
    }
}

/// One command's segment, its numbers read from `s`: false where they don't read, or
/// it's no command.
fn command(pen: anytype, s: *numbers.Scanner, reading: *Reading) bool {
    const letter = reading.command;
    assert(std.ascii.isAlphabetic(letter));
    assert(s.at <= s.text.len);
    const relative = std.ascii.isLower(letter);
    const origin: [2]f32 = if (relative) pen.at else .{ 0, 0 };
    var curve: @TypeOf(reading.control_of) = .none;
    switch (std.ascii.toLower(letter)) {
        'm' => {
            const to = pair(s, origin) orelse return false;
            pen.move_to(to[0], to[1]);
        },
        'l' => {
            const to = pair(s, origin) orelse return false;
            pen.line_to(to[0], to[1]);
        },
        'h' => {
            const x = s.number() orelse return false;
            pen.line_to(origin[0] + x, pen.at[1]);
        },
        'v' => {
            const y = s.number() orelse return false;
            pen.line_to(pen.at[0], origin[1] + y);
        },
        'c', 's' => {
            if (!cubic(pen, s, reading, origin)) return false;
            curve = .cubic;
        },
        'q', 't' => {
            if (!quadratic(pen, s, reading, origin)) return false;
            curve = .quadratic;
        },
        'a' => if (!arc_command(pen, s, origin)) return false,
        'z' => pen.close(),
        else => return false,
    }
    reading.control_of = curve;
    return true;
}

/// `C` or `S` (8.3.6): a cubic curve, a smooth one's first control point the last
/// curve's second reflected through the current point, or the current point.
fn cubic(pen: anytype, s: *numbers.Scanner, reading: *Reading, origin: [2]f32) bool {
    const letter = std.ascii.toLower(reading.command);
    assert(letter == 'c' or letter == 's');
    const smooth = letter == 's';
    const first = if (smooth)
        reflected(pen.at, reading, .cubic)
    else
        pair(s, origin) orelse return false;
    if (!smooth) s.skip_separator();
    const second = pair(s, origin) orelse return false;
    s.skip_separator();
    const to = pair(s, origin) orelse return false;
    pen.cubic_to(first, second, to);
    reading.control = second;
    assert(pen.at[0] == to[0]);
    return true;
}

/// `Q` or `T` (8.3.7): a quadratic curve, a smooth one's control point the last
/// quadratic's reflected, drawn as the cubic that's the same curve.
fn quadratic(pen: anytype, s: *numbers.Scanner, reading: *Reading, origin: [2]f32) bool {
    const letter = std.ascii.toLower(reading.command);
    assert(letter == 'q' or letter == 't');
    const smooth = letter == 't';
    const from = pen.at;
    const control = if (smooth)
        reflected(from, reading, .quadratic)
    else
        pair(s, origin) orelse return false;
    if (!smooth) s.skip_separator();
    const to = pair(s, origin) orelse return false;
    const controls = flatten.cubic_controls(
        .{ .x = from[0], .y = from[1] },
        .{ .x = control[0], .y = control[1] },
        .{ .x = to[0], .y = to[1] },
    );
    const first = controls[0];
    const second = controls[1];
    pen.cubic_to(.{ first.x, first.y }, .{ second.x, second.y }, to);
    reading.control = control;
    assert(pen.at[1] == to[1]);
    return true;
}

/// The control point a smooth curve starts with: the last one's of the same `kind`
/// reflected through the current point, else the current point itself.
fn reflected(at: [2]f32, reading: *const Reading, kind: @TypeOf(reading.control_of)) [2]f32 {
    if (reading.control_of != kind) return at;
    return .{ 2 * at[0] - reading.control[0], 2 * at[1] - reading.control[1] };
}

/// A pair of numbers past `origin`: null where they don't read.
fn pair(s: *numbers.Scanner, origin: [2]f32) ?[2]f32 {
    const x = s.number() orelse return null;
    s.skip_separator();
    const y = s.number() orelse return null;
    return .{ origin[0] + x, origin[1] + y };
}

/// An arc as written (8.3.8): radii, the x axis's turn in degrees, the two flags, the
/// end.
const Arc = struct {
    radii: [2]f32,
    turn: f32,
    large: bool,
    sweep: bool,
    to: [2]f32,
};

fn arc_command(pen: anytype, s: *numbers.Scanner, origin: [2]f32) bool {
    const radii = pair(s, .{ 0, 0 }) orelse return false;
    s.skip_separator();
    const turn = s.number() orelse return false;
    s.skip_separator();
    const large = s.flag() orelse return false;
    s.skip_separator();
    const sweep = s.flag() orelse return false;
    s.skip_separator();
    const to = pair(s, origin) orelse return false;
    arc(pen, .{ .radii = radii, .turn = turn, .large = large, .sweep = sweep, .to = to });
    assert(pen.at[0] == to[0]);
    assert(pen.at[1] == to[1]);
    return true;
}

/// An elliptical arc from the current point (F.6): a line where a radius is none, nothing
/// where its ends are one point (F.6.2).
fn arc(pen: anytype, given: Arc) void {
    const from = pen.at;
    assert(!std.math.isNan(from[0]));
    assert(!std.math.isNan(from[1]));
    if (from[0] == given.to[0] and from[1] == given.to[1]) return;
    var rx: f64 = @abs(given.radii[0]);
    var ry: f64 = @abs(given.radii[1]);
    if (!(rx > 0) or !(ry > 0)) return pen.line_to(given.to[0], given.to[1]);
    const turn = @as(f64, given.turn) * std.math.pi / 180;
    const cos = @cos(turn);
    const sin = @sin(turn);
    // SVG 1.1, F.6.5.1
    const hx = (@as(f64, from[0]) - given.to[0]) / 2;
    const hy = (@as(f64, from[1]) - given.to[1]) / 2;
    const x1 = cos * hx + sin * hy;
    const y1 = -sin * hx + cos * hy;
    // SVG 1.1, F.6.6.2
    const reach = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry);
    if (reach > 1) {
        rx *= @sqrt(reach);
        ry *= @sqrt(reach);
    }
    // SVG 1.1, F.6.5.2
    const numerator = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1;
    const denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1;
    const sign: f64 = if (given.large != given.sweep) 1 else -1;
    const root = sign * @sqrt(@max(0, numerator / denominator));
    const cx1 = root * rx * y1 / ry;
    const cy1 = -root * ry * x1 / rx;
    // SVG 1.1, F.6.5.3 and F.6.5.4
    const centre: [2]f64 = .{
        cos * cx1 - sin * cy1 + (@as(f64, from[0]) + given.to[0]) / 2,
        sin * cx1 + cos * cy1 + (@as(f64, from[1]) + given.to[1]) / 2,
    };
    const start = std.math.atan2((y1 - cy1) / ry, (x1 - cx1) / rx);
    const end = std.math.atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx);
    var sweep = end - start;
    if (!given.sweep and sweep > 0) sweep -= 2 * std.math.pi;
    if (given.sweep and sweep < 0) sweep += 2 * std.math.pi;
    const ellipse: Ellipse = .{ .centre = centre, .radii = .{ rx, ry }, .cos = cos, .sin = sin };
    arc_cubics(pen, &ellipse, start, sweep);
    pen.at = given.to;
}

/// An ellipse: its centre, radii, and its x axis's turn as a cosine and a sine.
const Ellipse = struct {
    centre: [2]f64,
    radii: [2]f64,
    cos: f64,
    sin: f64,

    /// A point of the unit circle's plane, `unit`, on the ellipse's: scaled by its
    /// radii, turned, and moved to its centre.
    fn point(ellipse: *const Ellipse, unit: [2]f64) [2]f32 {
        const x = ellipse.radii[0] * unit[0];
        const y = ellipse.radii[1] * unit[1];
        return .{
            @floatCast(ellipse.centre[0] + ellipse.cos * x - ellipse.sin * y),
            @floatCast(ellipse.centre[1] + ellipse.sin * x + ellipse.cos * y),
        };
    }
};

/// The part of `ellipse` from angle `start` through `sweep` (radians, either way) drawn
/// as cubics, one for each quarter turn or less.
fn arc_cubics(pen: anytype, ellipse: *const Ellipse, start: f64, sweep: f64) void {
    if (!std.math.isFinite(start) or !std.math.isFinite(sweep)) return;
    const pieces: u32 = @intFromFloat(@min(4, @max(1, @ceil(@abs(sweep) / quarter_turn - 1e-9))));
    assert(pieces >= 1);
    assert(pieces <= 4);
    const step = sweep / @as(f64, @floatFromInt(pieces));
    const control = 4.0 / 3.0 * @tan(step / 4);
    for (0..pieces) |index| {
        const a = start + step * @as(f64, @floatFromInt(index));
        const b = a + step;
        const from: [2]f64 = .{ @cos(a), @sin(a) };
        const to: [2]f64 = .{ @cos(b), @sin(b) };
        const c1: [2]f64 = .{ from[0] - control * from[1], from[1] + control * from[0] };
        const c2: [2]f64 = .{ to[0] + control * to[1], to[1] - control * to[0] };
        pen.cubic_to(ellipse.point(c1), ellipse.point(c2), ellipse.point(to));
    }
}

/// A rectangle (9.2), its corners rounded by `rx` and `ry` where they're more than
/// none, each held to half its side; nothing for a side of none or less.
pub fn rectangle(pen: anytype, corner: [2]f32, size: [2]f32, radii: [2]f32) void {
    if (!(size[0] > 0) or !(size[1] > 0)) return;
    const rx = @min(@max(radii[0], 0), size[0] / 2);
    const ry = @min(@max(radii[1], 0), size[1] / 2);
    assert(!(rx > size[0] / 2));
    const x0 = corner[0];
    const y0 = corner[1];
    const x1 = x0 + size[0];
    const y1 = y0 + size[1];
    if (!(rx > 0) or !(ry > 0)) {
        pen.move_to(x0, y0);
        pen.line_to(x1, y0);
        pen.line_to(x1, y1);
        pen.line_to(x0, y1);
        pen.close();
        return;
    }
    // SVG 1.1, 9.2
    const k_x = rx * quarter_control;
    const k_y = ry * quarter_control;
    pen.move_to(x0 + rx, y0);
    pen.line_to(x1 - rx, y0);
    pen.cubic_to(.{ x1 - rx + k_x, y0 }, .{ x1, y0 + ry - k_y }, .{ x1, y0 + ry });
    pen.line_to(x1, y1 - ry);
    pen.cubic_to(.{ x1, y1 - ry + k_y }, .{ x1 - rx + k_x, y1 }, .{ x1 - rx, y1 });
    pen.line_to(x0 + rx, y1);
    pen.cubic_to(.{ x0 + rx - k_x, y1 }, .{ x0, y1 - ry + k_y }, .{ x0, y1 - ry });
    pen.line_to(x0, y0 + ry);
    pen.cubic_to(.{ x0, y0 + ry - k_y }, .{ x0 + rx - k_x, y0 }, .{ x0 + rx, y0 });
    pen.close();
    assert(pen.at[0] == x0 + rx);
}

/// An ellipse (9.4, a circle 9.3 alike) about `centre`: nothing for a radius of none or
/// less. Drawn from its right as its four quarters, as 9.3 and 9.4 lay them out.
pub fn ellipse_shape(pen: anytype, centre: [2]f32, radii: [2]f32) void {
    if (!(radii[0] > 0) or !(radii[1] > 0)) return;
    const ellipse: Ellipse = .{
        .centre = .{ centre[0], centre[1] },
        .radii = .{ radii[0], radii[1] },
        .cos = 1,
        .sin = 0,
    };
    assert(radii[0] > 0);
    pen.move_to(centre[0] + radii[0], centre[1]);
    arc_cubics(pen, &ellipse, 0, 2 * std.math.pi);
    pen.close();
    assert(pen.at[0] == pen.start[0]);
}

/// A polygon (9.7): its points joined by lines, as a polyline's, and closed.
pub fn polygon(pen: anytype, points: []const u8) void {
    if (polyline(pen, points) > 0) pen.close();
}

/// A polyline (9.6): its points joined by lines, pairs of numbers, a last odd one
/// passed over (F.2's error drawn up to). How many points there were.
pub fn polyline(pen: anytype, points: []const u8) u32 {
    var s: numbers.Scanner = .{ .text = points };
    var count: u32 = 0;
    for (0..commands_max) |_| {
        const point = pair(&s, .{ 0, 0 }) orelse break;
        if (count == 0) pen.move_to(point[0], point[1]) else pen.line_to(point[0], point[1]);
        count += 1;
        s.skip_separator();
    }
    assert(count <= commands_max);
    assert(s.at <= s.text.len);
    return count;
}

/// A view box's placement (7.7, 7.8) as a matrix: scaled, then moved.
pub fn placement_matrix(placed: svg_header.Placement) Matrix {
    return .{ .a = placed.scale_x, .d = placed.scale_y, .e = placed.move_x, .f = placed.move_y };
}

/// A transform list (7.6) as one matrix, which takes a point through its last function
/// first: null for one that doesn't read.
pub fn transform_of(text: []const u8) ?Matrix {
    var s: numbers.Scanner = .{ .text = text };
    var matrix: Matrix = .{};
    const functions_most = text.len;
    for (0..functions_most + 1) |_| {
        s.skip_separator();
        if (s.done()) return matrix;
        const name_start = s.at;
        while (s.at < s.text.len and std.ascii.isAlphabetic(s.text[s.at])) s.at += 1;
        const name = s.text[name_start..s.at];
        if (s.peek() != '(') return null;
        s.at += 1;
        var values: [6]f32 = undefined;
        var count: u32 = 0;
        for (&values) |*value| {
            if (count > 0) s.skip_separator();
            value.* = s.number() orelse break;
            count += 1;
        }
        if (s.peek() != ')') return null;
        s.at += 1;
        const one = function_matrix(name, values[0..count]) orelse return null;
        matrix = one.then(matrix);
        assert(s.at > name_start);
    }
    unreachable;
}

/// One transform function's matrix (7.6), null for a name or a count of numbers it
/// doesn't take.
fn function_matrix(name: []const u8, values: []const f32) ?Matrix {
    assert(values.len <= 6);
    const count = values.len;
    if (std.mem.eql(u8, name, "matrix")) {
        if (count != 6) return null;
        const v = values;
        return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
    }
    if (std.mem.eql(u8, name, "translate")) {
        if (count < 1 or count > 2) return null;
        return .{ .e = values[0], .f = if (count == 2) values[1] else 0 };
    }
    if (std.mem.eql(u8, name, "scale")) {
        if (count < 1 or count > 2) return null;
        return .{ .a = values[0], .d = if (count == 2) values[1] else values[0] };
    }
    if (std.mem.eql(u8, name, "rotate")) {
        if (count != 1 and count != 3) return null;
        return rotation(values[0], if (count == 3) values[1..3].* else .{ 0, 0 });
    }
    const radians = if (count == 1) values[0] * std.math.pi / 180 else return null;
    if (std.mem.eql(u8, name, "skewX")) return .{ .c = @tan(radians) };
    if (std.mem.eql(u8, name, "skewY")) return .{ .b = @tan(radians) };
    return null;
}

/// A turn of `degrees` about `about` (7.6, `rotate(a cx cy)`: moved there, turned, moved
/// back).
fn rotation(degrees: f32, about: [2]f32) Matrix {
    const radians = degrees * std.math.pi / 180;
    const cos = @cos(radians);
    const sin = @sin(radians);
    const turn: Matrix = .{ .a = cos, .b = sin, .c = -sin, .d = cos };
    const there: Matrix = .{ .e = -about[0], .f = -about[1] };
    const back: Matrix = .{ .e = about[0], .f = about[1] };
    return there.then(turn).then(back);
}

const TestPath = struct {
    path: path_mod.Path,
    budget: Budget = .unlimited,

    fn init() !TestPath {
        const room: path_mod.Room = .{ .points = 4096, .contours = 64 };
        return .{ .path = try .init(std.testing.allocator, room) };
    }

    fn deinit(t: *TestPath) void {
        t.path.deinit(std.testing.allocator);
    }
};

test "path data reads every command, relative and repeated, as far as it's right" {
    var t = try TestPath.init();
    defer t.deinit();
    const d = "M10,10 20 10 h10 v10 H10 V20 z m5,5 l1-1 c1,1 2,2 3,3 s1,1 2,2 " ++
        "q1,1 2,2 t2,2 a5,5 0 0,1 10,0 Z";
    var pen: Pen = .{ .path = &t.path, .budget = &t.budget, .ctm = .{} };
    path_data(&pen, d);
    try std.testing.expectEqual(@as(usize, 2), t.path.contours.items.len);
    var bounds: Bounds = .{};
    path_data(&bounds, d);
    const box = bounds.box().?;
    try std.testing.expectEqual(@as(f32, 10), box.x0);
    const arc_end = 35;
    try std.testing.expectApproxEqAbs(@as(f32, arc_end), box.x1, 1e-4);
    const closed_at = pen.start[0];
    try std.testing.expectEqual(@as(f32, 15), closed_at);
    try std.testing.expectEqual(closed_at, pen.at[0]);
}

test "a curve's box is what it reaches, not what its control points do" {
    var arch: Bounds = .{};
    path_data(&arch, "M0,0 C0,40 100,40 100,0");
    const control_height = 40.0;
    const arch_height = control_height * 3.0 / 4.0;
    const box = arch.box().?;
    try std.testing.expectApproxEqAbs(@as(f32, arch_height), box.y1, 1e-4);
    try std.testing.expectEqual(@as(f32, 0), box.y0);
    try std.testing.expectEqual(@as(f32, 100), box.x1);
    var swung: Bounds = .{ .ctm = transform_of("rotate(90)").? };
    path_data(&swung, "M0,0 C40,0 -40,10 0,10");
    const side_to_side = 40.0 * @sqrt(3.0) / 6.0;
    try std.testing.expectApproxEqAbs(@as(f32, side_to_side), swung.box().?.y1, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, -side_to_side), swung.box().?.y0, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, -10), swung.box().?.x0, 1e-3);
    var straight: Bounds = .{};
    path_data(&straight, "M0,0 C0,0 30,30 30,30 Q15,45 0,30");
    const top_of_the_quadratic = 37.5;
    try std.testing.expectApproxEqAbs(@as(f32, top_of_the_quadratic), straight.box().?.y1, 1e-3);
}

test "a line has no box units, turned or not: a side of it is none, as far as a float tells" {
    for ([_][]const u8{ "scale(1)", "rotate(90)", "rotate(-270)" }) |turned| {
        var line: Bounds = .{ .ctm = transform_of(turned).? };
        path_data(&line, "M5,0 L95,0");
        try std.testing.expect(line.box() != null);
        try std.testing.expectEqual(@as(?Matrix, null), box_units(line.box()));
    }
    const units = box_units(.{ .x0 = 10, .y0 = 20, .x1 = 12, .y1 = 60 }).?;
    try std.testing.expectEqual([2]f32{ 11, 40 }, units.apply(0.5, 0.5));
    try std.testing.expectEqual(@as(?Matrix, null), box_units(null));
}

test "path data is drawn up to its error, and not at all when that comes first" {
    var t = try TestPath.init();
    defer t.deinit();
    var stopped: Pen = .{ .path = &t.path, .budget = &t.budget, .ctm = .{} };
    path_data(&stopped, "M0 0 L10 10 L20 M30 30 L40 40");
    try std.testing.expectEqual(@as(usize, 1), t.path.contours.items.len);
    try std.testing.expectEqual(@as(f32, 10), stopped.at[0]);
    var none: Bounds = .{};
    path_data(&none, "10 10 L5 5");
    try std.testing.expect(none.box() == null);
}

test "an arc's centre is found from its ends, its radii grown to reach" {
    var above: Bounds = .{};
    path_data(&above, "M0,0 A1,1 0 0,1 10,0");
    const box = above.box().?;
    try std.testing.expectApproxEqAbs(@as(f32, 10), box.x1, 1e-4);
    try std.testing.expectEqual(@as(f32, 10), above.at[0]);
    try std.testing.expect(box.y0 < -4);
    try std.testing.expect(!(box.y1 > 1e-3));
    var below: Bounds = .{};
    path_data(&below, "M0,0 A5,5 0 1,0 10,0");
    try std.testing.expect(below.box().?.y1 > 4);
}

test "shapes and transforms are drawn where SVG puts them" {
    var t = try TestPath.init();
    defer t.deinit();
    const moved = transform_of("translate(10) scale(2, 3)").?;
    var pen: Pen = .{ .path = &t.path, .budget = &t.budget, .ctm = moved };
    rectangle(&pen, .{ 1, 1 }, .{ 2, 2 }, .{ 0, 0 });
    const scaled_then_moved = 1 * 2 + 10;
    try std.testing.expectEqual(@as(f32, scaled_then_moved), t.path.points.items[0].x);
    try std.testing.expectEqual(@as(f32, 3), t.path.points.items[0].y);
    const turned = transform_of("rotate(90 5 5)").?;
    const at = turned.apply(10, 5);
    try std.testing.expectApproxEqAbs(@as(f32, 5), at[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 10), at[1], 1e-4);
    try std.testing.expect(transform_of("scale(1,2,3)") == null);
    try std.testing.expect(transform_of("translate(1") == null);
    try std.testing.expectEqual(Matrix{}, transform_of(" ").?);
    const moves: [1000]["translate(1)".len]u8 = @splat("translate(1)".*);
    const moved_by_each = transform_of(std.mem.sliceAsBytes(&moves)).?;
    try std.testing.expectEqual(@as(f32, moves.len), moved_by_each.e);
    t.path.clear();
    var round: Pen = .{ .path = &t.path, .budget = &t.budget, .ctm = .{} };
    const width = 10;
    rectangle(&round, .{ 0, 0 }, .{ width, 4 }, .{ 9, 1 });
    const widest_radius = width / 2;
    try std.testing.expectEqual(@as(f32, widest_radius), t.path.points.items[0].x);
    var circle: Bounds = .{};
    ellipse_shape(&circle, .{ 0, 0 }, .{ 5, 5 });
    try std.testing.expectApproxEqAbs(@as(f32, -5), circle.box().?.x0, 1e-4);
    var points: Bounds = .{};
    polygon(&points, "0,0 10,0 10,10 5");
    try std.testing.expectEqual(@as(f32, 10), points.box().?.y1);
}
