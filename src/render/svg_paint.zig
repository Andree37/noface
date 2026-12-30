//! What an SVG element is filled and stroked with (SVG 1.1 Second Edition, 11.2): a
//! colour's gray, a pattern (13.3, svg_pattern.zig), or a gradient (13.2) drawn as the
//! shading it is (shading.zig): a
//! linear gradient an axial shading, a radial one a radial shading from its focal point
//! to its circle, both padded past their ends (13.2.4's `pad`; `reflect` and `repeat`
//! are drawn padded too), their stops a ramp of grays. A gradient takes what it doesn't
//! say from the gradient its `href` names, a few deep (13.2.2, 13.2.3: its attributes,
//! and its stops when it has none). A stop's opacity (13.2.4) is drawn as the stop's
//! colour over white, the page's, since a shading paints each pixel whole. A gradient
//! that can't be drawn paints nothing, or the paint's fallback colour (11.2); one of no
//! length, or of no radius, the colour of its last stop (13.2.2, 13.2.3). Each gradient's
//! shading is made once a picture, however many elements it paints.
const std = @import("std");
const assert = std.debug.assert;
const Box = @import("../pdf/matrix.zig").Box;
const raster = @import("../gfx/raster.zig");
const Budget = @import("../gfx/work_budget.zig").Budget;
const numbers = @import("../gfx/svg_numbers.zig");
const painter_mod = @import("painter.zig");
const shading = @import("shading.zig");
const svg_pattern = @import("svg_pattern.zig");
const svg_style = @import("svg_style.zig");
const svg_tree = @import("svg_tree.zig");
const svg_path = @import("svg_path.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;
const Painter = painter_mod.Painter;

/// The most stops a gradient's ramp is made of: past them, the rest are passed over.
const stops_max = 64;
const byte_full = raster.byte_full;

/// An ink, and how much of each pixel it paints.
pub const Inked = struct {
    ink: painter_mod.Ink,
    alpha: f32,
};

/// What a paint comes to for an element about to be painted: an ink, nothing, or a
/// pattern's cell to be drawn first, after which the element is painted from its start.
pub const Ready = union(enum) { ink: Inked, nothing, cell: svg_pattern.Cell };

/// Where an element is painted: its bounding box in user space (null for one of no
/// geometry), the transform to the page, and the viewport its lengths are of.
pub const Placed = struct {
    box: ?Box,
    ctm: Matrix,
    viewport: svg_style.Viewport,

    /// The transform from its box's units, fractions of its sides, to user space (7.11):
    /// null for a box of no width or height, in whose units nothing is painted, or no
    /// box.
    fn box_units(placed: *const Placed) ?Matrix {
        const box = placed.box orelse return null;
        const width = box.x1 - box.x0;
        const height = box.y1 - box.y0;
        if (!(width > 0) or !(height > 0)) return null;
        const units: Matrix = .{ .a = width, .d = height, .e = box.x0, .f = box.y0 };
        assert(units.a > 0);
        assert(units.d > 0);
        return units;
    }
};

/// A gradient's shading, in its own units: its element's box's, or user space's; and
/// its transform from them.
const Gradient = struct { shading: *const shading.Shading, in_box: bool, transform: Matrix };

/// What a gradient comes to, made once.
const Made = union(enum) {
    shaded: Gradient,
    /// One colour throughout: a gradient of one stop, of no length or of no radius.
    gray: u8,
    /// Nothing: no stops, or not a gradient that can be drawn.
    none,
};

/// The document's gradients as they're made, by the element each is, and its patterns.
pub const Servers = struct {
    doc: *const svg_tree.Document,
    made: std.AutoHashMapUnmanaged(u32, Made) = .empty,
    patterns: svg_pattern.Patterns,

    pub fn init(doc: *const svg_tree.Document) Servers {
        assert(doc.nodes.len > 0);
        return .{ .doc = doc, .patterns = .{ .doc = doc } };
    }

    /// What `painting` paints with, `opacity` of it, an element placed as `placed` says.
    pub fn ready(
        servers: *Servers,
        painter: *Painter,
        painting: svg_style.Painting,
        opacity: f32,
        placed: *const Placed,
    ) error{OutOfMemory}!Ready {
        assert(!(opacity < 0));
        assert(!(opacity > 1));
        const inked = switch (painting) {
            .none => null,
            .color => |colour| colour_ink(colour, opacity),
            .server => |server| found: {
                const node = servers.doc.by_id(server.id) orelse {
                    const fallback = server.fallback orelse return .nothing;
                    break :found colour_ink(fallback, opacity);
                };
                if (servers.doc.nodes[node].kind == .pattern) {
                    return servers.pattern_ready(painter, node, opacity, placed);
                }
                break :found try servers.gradient_ink(painter, node, opacity, placed);
            },
        };
        return if (inked) |ink| .{ .ink = ink } else .nothing;
    }

    /// The pattern `node` as an ink for an element placed as `placed` says, or its cell
    /// to be drawn first.
    fn pattern_ready(
        servers: *Servers,
        painter: *Painter,
        node: u32,
        opacity: f32,
        placed: *const Placed,
    ) error{OutOfMemory}!Ready {
        assert(servers.doc.nodes[node].kind == .pattern);
        assert(!(opacity > 1));
        if (!(opacity > 0)) return .nothing;
        const patterns = &servers.patterns;
        const box = placed.box_units();
        const ready_in = try patterns.ready(painter, node, box, placed.ctm, placed.viewport);
        const ink: painter_mod.Ink = switch (ready_in) {
            .tiled => |tiled| .{ .tiled = tiled },
            .gray => |gray| .{ .gray = gray },
            .nothing => return .nothing,
            .cell => |cell| return .{ .cell = cell },
        };
        return .{ .ink = .{ .ink = ink, .alpha = opacity } };
    }

    /// The gradient `node` as an ink for an element placed as `placed` says.
    fn gradient_ink(
        servers: *Servers,
        painter: *Painter,
        node: u32,
        opacity: f32,
        placed: *const Placed,
    ) error{OutOfMemory}!?Inked {
        const doc = servers.doc;
        assert(node < doc.nodes.len);
        const kind = doc.nodes[node].kind;
        if (kind != .linear_gradient and kind != .radial_gradient) return null;
        const found = try servers.made.getOrPut(painter.work, node);
        if (!found.found_existing) {
            found.value_ptr.* = .none; // Until it's made, so memory running out leaves none
            found.value_ptr.* = try made_of(doc, painter, node, placed.viewport);
        }
        assert(servers.made.count() > 0);
        switch (found.value_ptr.*) {
            .none => return null,
            .gray => |gray| return .{ .ink = .{ .gray = gray }, .alpha = opacity },
            .shaded => |gradient| {
                // Units of a box there isn't: no gradient painted (13.2.2)
                const units = if (gradient.in_box)
                    placed.box_units() orelse return null
                else
                    Matrix{};
                const to_device = gradient.transform.then(units).then(placed.ctm);
                if (to_device.inverted() == null) return null; // Squashed flat: nothing
                const made = gradient.shading;
                const shaded: shading.Shaded =
                    .of(made, to_device, .of_pattern(made), painter.budget, painter.page);
                return .{ .ink = .{ .shaded = shaded }, .alpha = opacity };
            },
        }
    }
};

fn colour_ink(colour: svg_style.Color, opacity: f32) ?Inked {
    const alpha = colour.alpha * opacity;
    if (!(alpha > 0)) return null;
    assert(alpha <= 1);
    return .{ .ink = .{ .gray = colour.gray }, .alpha = alpha };
}

/// The gradient `node` made: its stops a ramp, its geometry the shading's, in its own
/// units (13.2.2: a box's fractions, or user units).
fn made_of(
    doc: *const svg_tree.Document,
    painter: *Painter,
    node: u32,
    viewport: svg_style.Viewport,
) error{OutOfMemory}!Made {
    var stops: Stops = .{};
    stops.read(doc, node, viewport, painter.budget);
    assert(stops.count <= stops_max);
    if (stops.count == 0) return .none;
    if (stops.count == 1) return .{ .gray = stops.grays[0] };
    const last = stops.grays[stops.count - 1];
    if (!painter.budget.spend(shading.given_ramp_work)) return .none; // The picture's time spent
    const ramp = try painter.work.create(shading.Ramp);
    ramp.* = .of_grays(&stops.ramp());
    const bounded = units_are_box(doc, node);
    const kind = doc.nodes[node].kind;
    assert(kind == .linear_gradient or kind == .radial_gradient); // As `gradient_ink` checks
    const made = if (kind == .linear_gradient)
        linear(doc, node, bounded, viewport, ramp)
    else
        radial(doc, node, bounded, viewport, ramp);
    const shaded = made orelse return .{ .gray = last };
    const kept = try painter.work.create(shading.Shading);
    kept.* = shaded;
    return .{ .shaded = .{
        .shading = kept,
        .in_box = bounded,
        .transform = gradient_transform(doc, node),
    } };
}

/// A linear gradient (13.2.2) from `x1`, `y1` to `x2`, `y2`, by default across its box:
/// null where its ends are one point.
fn linear(
    doc: *const svg_tree.Document,
    node: u32,
    bounded: bool,
    viewport: svg_style.Viewport,
    ramp: *shading.Ramp,
) ?shading.Shading {
    assert(node < doc.nodes.len);
    assert(doc.nodes[node].kind == .linear_gradient);
    const start: [2]f64 = .{
        coordinate(doc, node, "x1", 0, bounded, viewport.width),
        coordinate(doc, node, "y1", 0, bounded, viewport.height),
    };
    const end: [2]f64 = .{
        coordinate(doc, node, "x2", 1, bounded, viewport.width),
        coordinate(doc, node, "y2", 0, bounded, viewport.height),
    };
    return shading.padded_axial(start, end, ramp);
}

/// A radial gradient (13.2.3) about `cx`, `cy` of radius `r`, by default its box's
/// middle and half, from its focal point `fx`, `fy` (its centre unless said), moved
/// onto the circle when it's outside it, as SVG 1.1 asks: null for a radius of none.
fn radial(
    doc: *const svg_tree.Document,
    node: u32,
    bounded: bool,
    viewport: svg_style.Viewport,
    ramp: *shading.Ramp,
) ?shading.Shading {
    assert(node < doc.nodes.len);
    assert(doc.nodes[node].kind == .radial_gradient);
    const half = 0.5;
    const centre: [2]f64 = .{
        coordinate(doc, node, "cx", half, bounded, viewport.width),
        coordinate(doc, node, "cy", half, bounded, viewport.height),
    };
    const radius = coordinate(doc, node, "r", half, bounded, viewport.diagonal());
    var focus: [2]f64 = .{
        coordinate(doc, node, "fx", centre[0], bounded, viewport.width),
        coordinate(doc, node, "fy", centre[1], bounded, viewport.height),
    };
    const away: [2]f64 = .{ focus[0] - centre[0], focus[1] - centre[1] };
    const distance = @sqrt(away[0] * away[0] + away[1] * away[1]);
    if (distance > radius and radius > 0) {
        // Just inside the circle, so the focus's circle of none lies within it
        const inside = 1 - std.math.floatEps(f32);
        const onto = radius / distance * inside;
        focus = .{ centre[0] + away[0] * onto, centre[1] + away[1] * onto };
    }
    return shading.padded_radial(focus, centre, radius, ramp);
}

/// A gradient's coordinate `name`, `default` where its chain says none: in a box's
/// units a fraction (a percentage of one), in user units a length (a percentage of
/// `whole`).
// Assertions: it reads the file's own attribute, which may hold anything.
fn coordinate(
    doc: *const svg_tree.Document,
    node: u32,
    name: []const u8,
    default: f64,
    bounded: bool,
    whole: f32,
) f64 {
    const text = doc.chain_attribute(node, name) orelse return default;
    const length = numbers.length_of(text) orelse return default;
    if (bounded) return length.share();
    const px = length.px(numbers.font_size_default, whole) orelse return default;
    return px;
}

/// Whether the gradient's coordinates are in its element's box (13.2.2,
/// `gradientUnits`: `objectBoundingBox`, the default) rather than user space.
fn units_are_box(doc: *const svg_tree.Document, node: u32) bool {
    const units = doc.chain_attribute(node, "gradientUnits") orelse return true;
    return !std.mem.eql(u8, units, "userSpaceOnUse");
}

fn gradient_transform(doc: *const svg_tree.Document, node: u32) Matrix {
    const text = doc.chain_attribute(node, "gradientTransform") orelse return .{};
    return svg_path.transform_of(text) orelse .{};
}

/// A gradient's stops, as grays from their offsets (13.2.4), each offset held to
/// between the one before and 1.
const Stops = struct {
    offsets: [stops_max]f32 = undefined,
    grays: [stops_max]u8 = undefined,
    count: u32 = 0,

    /// The stops of the first gradient along the chain that has any.
    fn read(
        stops: *Stops,
        doc: *const svg_tree.Document,
        node: u32,
        viewport: svg_style.Viewport,
        budget: *Budget,
    ) void {
        assert(stops.count == 0);
        assert(node < doc.nodes.len);
        var gradient = node;
        for (0..svg_tree.chain_max) |_| {
            var child = doc.nodes[gradient].first_child;
            for (0..svg_tree.elements_max) |_| {
                if (child == svg_tree.none or stops.count == stops_max) break;
                const element = &doc.nodes[child];
                if (element.kind == .stop) stops.add(doc, child, viewport, budget);
                child = doc.nodes[child].next_sibling;
            }
            if (stops.count > 0) return;
            gradient = doc.by_href(&doc.nodes[gradient]) orelse return;
        }
    }

    fn add(
        stops: *Stops,
        doc: *const svg_tree.Document,
        index: u32,
        viewport: svg_style.Viewport,
        budget: *Budget,
    ) void {
        assert(stops.count < stops_max);
        const stop = &doc.nodes[index];
        assert(stop.kind == .stop);
        const style = doc.style_of(index, &.{}, viewport, budget);
        const given = numbers.length_of(stop.attribute("offset") orelse "0");
        var offset = std.math.clamp(if (given) |length| length.share() else 0, 0, 1);
        if (stops.count > 0) offset = @max(offset, stops.offsets[stops.count - 1]);
        const opacity = style.stop_opacity * style.stop_color.alpha;
        const ink: f32 = @floatFromInt(byte_full - style.stop_color.gray);
        stops.offsets[stops.count] = offset;
        stops.grays[stops.count] = @intCast(byte_full - raster.round_whole(ink * opacity));
        stops.count += 1;
        assert(stops.count <= stops_max);
    }

    /// The grays along `t` from 0 to 1: each stop's at its offset, those between
    /// blended linearly, the first's before it and the last's after.
    fn ramp(stops: *const Stops) [shading.ramp_size]u8 {
        assert(stops.count >= 2);
        var grays: [shading.ramp_size]u8 = undefined;
        var next: u32 = 0;
        for (&grays, 0..) |*gray, index| {
            const t: f32 = @as(f32, @floatFromInt(index)) / (shading.ramp_size - 1);
            while (next < stops.count and stops.offsets[next] < t) next += 1;
            gray.* = stops.at(next, t);
        }
        // Offsets are none at least: the first stop's gray starts it
        assert(grays[0] == stops.grays[0]);
        return grays;
    }

    /// The gray at `t`, `next` the first stop at or past it.
    fn at(stops: *const Stops, next: u32, t: f32) u8 {
        assert(next <= stops.count);
        assert(t >= 0);
        if (next == 0) return stops.grays[0];
        if (next == stops.count) return stops.grays[stops.count - 1];
        const from = stops.offsets[next - 1];
        const to = stops.offsets[next];
        const share = if (to > from) (t - from) / (to - from) else 1;
        const low: f32 = @floatFromInt(stops.grays[next - 1]);
        const high: f32 = @floatFromInt(stops.grays[next]);
        const blended = low + (high - low) * std.math.clamp(share, 0, 1);
        return @intCast(raster.round_whole(blended));
    }
};

test "a gradient's stops make a ramp, its offsets held in order" {
    var stops: Stops = .{};
    stops.offsets[0] = 0.25;
    stops.grays[0] = 0;
    stops.offsets[1] = 0.75;
    stops.grays[1] = 200;
    stops.count = 2;
    const grays = stops.ramp();
    try std.testing.expectEqual(@as(u8, 0), grays[0]); // The first's before it
    try std.testing.expectEqual(@as(u8, 200), grays[shading.ramp_size - 1]);
    const middle = grays[shading.ramp_size / 2];
    try std.testing.expect(middle > 90);
    try std.testing.expect(middle < 110);
}
