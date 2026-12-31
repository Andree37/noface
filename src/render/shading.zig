//! Shadings (ISO 32000-1, 8.7.4.5): colours that vary smoothly over an area, drawn in
//! grays. Each is read once a page (`Shading`) into a form whose gray at any point is
//! worked out directly, a mesh's by mesh.zig, and painted (`Shaded`) by `sh`, or by what's
//! filled with a shading pattern, each gray work the page's budget pays.
const std = @import("std");
const assert = std.debug.assert;
const Budget = @import("../gfx/work_budget.zig").Budget;
const Box = @import("../pdf/matrix.zig").Box;
const pdf_document = @import("../pdf/document.zig");
const pdf_object = @import("../pdf/object.zig");
const function = @import("../pdf/function.zig");
const raster = @import("../gfx/raster.zig");
const color = @import("color.zig");
const page_work = @import("page_work.zig");
const Page = @import("../gfx/page.zig").Page;
const mesh = @import("mesh.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;

/// The grays a function gives along `t`, worked out once: as many as a gray can tell
/// apart several times over, so a ramp across a page steps by less than a gray.
pub const ramp_size = 1 << 10;
/// The work an axial's or a radial's gray takes, its place along its ramp found.
const axial_gray_work = 220;
const radial_gray_work = 245;
/// The work a function-based one's gray takes besides what its functions do.
const based_gray_work = 680;
/// The work a mesh's gray takes, its cell found, and each triangle listed there tested.
const mesh_gray_work = 285;
const tested_triangle_work = 13;
/// The work reading a mesh's triangle takes, put in the cells it reaches.
const triangle_work = 4_400;
/// The work each gray of a ramp given whole takes, blended between its stops.
const given_gray_work = 100;
/// The work making a ramp given whole takes.
pub const given_ramp_work = ramp_size * given_gray_work;
/// The most bytes a mesh's stream unpacks to.
const mesh_bytes_max = 1 << 22;
/// A shading's type (8.7.4.5.1, table 78).
const Type = union(enum) {
    function_based,
    axial,
    radial,
    mesh: mesh.Kind,

    /// The types in the order they're numbered, from 1.
    const numbered = [_]Type{
        .function_based,
        .axial,
        .radial,
        .{ .mesh = .free_form },
        .{ .mesh = .lattice },
        .{ .mesh = .coons },
        .{ .mesh = .tensor },
    };

    /// The type numbered `given`, as an integer or a real: null for none.
    fn of(given: f64) ?Type {
        for (numbered, 1..) |shading_type, number| {
            if (given == @as(f64, @floatFromInt(number))) return shading_type;
        }
        return null;
    }
};

/// A shading as read: its colour space, its background (the gray it paints where it
/// doesn't, as a pattern), its bounding box in shading space, and how it's worked out.
pub const Shading = struct {
    background: ?u8,
    bbox: ?Box,
    kind: Kind,
    /// The work one gray takes, besides a mesh's triangles tested (`work_at`).
    work: u32,
    /// The work reading it took: its ramp, its mesh.
    made_work: u64,

    /// The gray at `x`, `y` in shading space: null where it paints nothing.
    pub fn at(shading: *const Shading, x: f32, y: f32) ?u8 {
        assert(shading.work >= 1);
        assert(shading.bbox == null or shading.bbox.?.x0 <= shading.bbox.?.x1);
        return switch (shading.kind) {
            .function_based => |*based| based.at(x, y),
            .axial => |*axial| axial.ramp.at(axial.t_at(x, y) orelse return null),
            .radial => |*radial| radial.ramp.at(radial.t_at(x, y) orelse return null),
            .mesh => |*meshed| meshed.at(x, y),
        };
    }

    /// The work the gray at `x`, `y` in shading space takes: its own, and a
    /// mesh's triangles its point's cell lists, each of which finding it may test.
    fn work_at(shading: *const Shading, x: f32, y: f32) u64 {
        assert(shading.work >= 1);
        const tested: u32 = switch (shading.kind) {
            .mesh => |*meshed| meshed.mesh.listed_at(x, y),
            .function_based, .axial, .radial => 0,
        };
        return shading.work + @as(u64, tested) * tested_triangle_work;
    }

    /// The box it may paint in shading space, as `painted` lays it: null where it reaches
    /// without end, as with a background or an extended axial one.
    fn reach(shading: *const Shading, painted: Painted) ?Box {
        assert(shading.work >= 1);
        if (painted.background != null) return null;
        const own: ?Box = switch (shading.kind) {
            .mesh => |meshed| meshed.mesh.box,
            .function_based, .axial, .radial => null,
        };
        const box = painted.clip_box orelse return own;
        const other = own orelse return box;
        const both = box.intersection(other);
        assert(both.x0 >= box.x0);
        return both;
    }
};

const Kind = union(enum) {
    function_based: FunctionBased,
    axial: Axial,
    radial: Radial,
    mesh: Meshed,
};

/// How a shading is laid on the page: the gray painted where the shading paints nothing, and
/// the box in shading space it's clipped to.
pub const Painted = struct {
    background: ?u8,
    clip_box: ?Box,

    /// A pattern's: over its background (8.7.4.3), clipped to no box.
    pub fn of_pattern(shading: *const Shading) Painted {
        return .{ .background = shading.background, .clip_box = null };
    }

    /// The operator `sh`'s: over no background, clipped to its `/BBox` (8.7.4.5.1).
    pub fn of_sh(shading: *const Shading) Painted {
        return .{ .background = null, .clip_box = shading.bbox };
    }
};

/// A shading as it's painted on the device, as `painted` lays it: `to_shading` goes from the
/// device's pixels to the shading's space.
pub const Shaded = struct {
    shading: *const Shading,
    to_shading: Matrix,
    painted: Painted,
    budget: *Budget,
    /// The pixels of the page it may paint: those the corners of its reach bound
    /// through the transform, or every one for a shading that reaches without end.
    reach: raster.Box,

    /// `shading` painted through `to_device`, which has an inverse, onto `page`, as
    /// `painted` lays it, its grays charged to `budget`.
    pub fn of(
        shading: *const Shading,
        to_device: Matrix,
        painted: Painted,
        budget: *Budget,
        page: Page,
    ) Shaded {
        const shaded: Shaded = .{
            .shading = shading,
            .to_shading = to_device.inverted().?,
            .painted = painted,
            .budget = budget,
            .reach = device_box(shading.reach(painted), to_device, page),
        };
        assert(shaded.reach.x1 <= page.width);
        assert(shaded.reach.y1 <= page.height);
        return shaded;
    }

    /// The gray at pixel `x`, `y`, at its centre: null where nothing's painted, and
    /// once the page's time is spent.
    pub fn gray_at(shaded: *const Shaded, x: u32, y: u32) ?u8 {
        assert(x < page_work.device_pixels_most);
        assert(y < page_work.device_pixels_most);
        const shading = shaded.shading;
        const centre_x = @as(f32, @floatFromInt(x)) + 0.5;
        const centre_y = @as(f32, @floatFromInt(y)) + 0.5;
        const at = shaded.to_shading.apply(centre_x, centre_y);
        if (!shaded.budget.spend(shading.work_at(at[0], at[1]))) return null;
        const background = shaded.painted.background;
        if (shaded.painted.clip_box) |box| {
            if (!box.holds(at[0], at[1])) return background;
        }
        return shading.at(at[0], at[1]) orelse background;
    }
};

/// The pixels of `page` the corners of `box` in shading space bound through
/// `to_device`: every one for none.
fn device_box(box_given: ?Box, to_device: Matrix, page: Page) raster.Box {
    const whole: raster.Box = .{ .x0 = 0, .y0 = 0, .x1 = page.width, .y1 = page.height };
    const box = box_given orelse return whole;
    const bounds = to_device.bounds(box);
    const low: [2]f32 = .{ bounds.x0, bounds.y0 };
    const reach = raster.covering_box(low, .{ bounds.x1, bounds.y1 }, page.width, page.height);
    assert(reach.x1 <= page.width);
    assert(reach.y1 <= page.height);
    return reach;
}

/// The shadings a page has read, each once however often it's painted, by the object that
/// gives it: null for one being read, or that can't be.
pub const Shadings = std.AutoHashMapUnmanaged(Key, ?*const Shading);

/// A shading as the file gives it: an object by number, or a dictionary in place by where
/// the document holds its entries.
pub const Key = union(enum) {
    ref: u32,
    dict: [*]const pdf_object.Entry,
};

/// The shading `given` is, read once a page into `work`, kept in `shadings`, and charged to
/// `budget`, a mesh cut for `scale` device pixels to a unit: null for one that can't be.
pub fn kept(
    doc: *Document,
    work: std.mem.Allocator,
    spaces: *color.Spaces,
    shadings: *Shadings,
    given: Object,
    scale: f32,
    budget: *Budget,
) pdf_document.Error!?*const Shading {
    assert(scale >= 0 or std.math.isNan(scale));
    const key: Key = switch (given) {
        .ref => |ref| .{ .ref = ref.num },
        .dict => |dict| .{ .dict = dict.entries.ptr },
        .null, .boolean, .integer, .real, .name, .string, .array => return null,
    };
    if (shadings.get(key)) |found| return found;
    const unread: ?*const Shading = null;
    try shadings.put(work, key, unread);
    const shading = try read(doc, work, spaces, given, scale) orelse return null;
    if (!budget.spend(shading.made_work)) return null;
    const made = try work.create(Shading);
    made.* = shading;
    try shadings.put(work, key, made);
    assert(shadings.count() > 0);
    return made;
}

/// The shading dictionary or stream `given` is, read into `work`: null for one that
/// can't be read.
fn read(
    doc: *Document,
    work: std.mem.Allocator,
    spaces: *color.Spaces,
    given: Object,
    scale: f32,
) pdf_document.Error!?Shading {
    const dict = try doc.dict_of(given) orelse return null;
    const number = (try doc.deref(dict.get("ShadingType") orelse .null)).number();
    const shading_type = Type.of(number orelse return null) orelse return null;
    const space = try color.space_of(doc, work, spaces, dict.get("ColorSpace") orelse return null);
    // ISO 32000-1, 8.7.4.5.1
    if (space == .pattern) return null;
    const common: Common = .{
        .doc = doc,
        .work = work,
        .dict = dict,
        .space = space,
    };
    var shading: Shading = .{
        .background = try background_of(doc, dict, space),
        .bbox = try bbox_of(doc, work, dict),
        .kind = undefined,
        .work = undefined,
        .made_work = 0,
    };
    switch (shading_type) {
        .function_based => {
            const based = try read_function_based(&common) orelse return null;
            shading.kind = .{ .function_based = based };
            shading.work = based_gray_work + based.functions.work;
        },
        .axial => {
            const axial = try read_axial(&common) orelse return null;
            shading.kind = .{ .axial = axial };
            shading.work = axial_gray_work;
            shading.made_work = axial.ramp.work();
        },
        .radial => {
            const radial = try read_radial(&common) orelse return null;
            shading.kind = .{ .radial = radial };
            shading.work = radial_gray_work;
            shading.made_work = radial.ramp.work();
        },
        .mesh => |kind| {
            // ISO 32000-1, 7.3.8.1
            if (given != .ref) return null;
            const meshed = try read_mesh(&common, given.ref, kind, scale) orelse return null;
            shading.kind = .{ .mesh = meshed };
            shading.work = mesh_gray_work;
            shading.made_work = meshed.mesh.triangles.len * triangle_work;
            if (meshed.ramp) |ramp| shading.made_work += ramp.work();
        },
    }
    assert(shading.work >= 1);
    assert(space != .pattern);
    return shading;
}

/// What reading any shading's own entries takes: the document, the page's memory, its
/// dictionary and its colour space.
const Common = struct {
    doc: *Document,
    work: std.mem.Allocator,
    dict: Dict,
    space: color.Space,
};

/// `/Background` (8.7.4.5.1): a colour in the shading's space, as a gray; null for none,
/// or for one of the wrong count.
fn background_of(doc: *Document, dict: Dict, space: color.Space) error{OutOfMemory}!?u8 {
    const given = try doc.deref(dict.get("Background") orelse return null);
    if (given != .array) return null;
    if (given.array.len != space.components()) return null;
    const gray = color.of(space, given.array);
    assert(space != .pattern);
    return gray;
}

/// `/BBox` (8.7.4.5.1): a rectangle in shading space, its corners in order; null for
/// none, or one that isn't four numbers.
fn bbox_of(doc: *Document, work: std.mem.Allocator, dict: Dict) error{OutOfMemory}!?Box {
    const given = dict.get("BBox") orelse return null;
    const corners = try function.numbers(doc, work, given) orelse return null;
    if (corners.len != 4) return null;
    const box: Box = .{
        .x0 = @floatCast(@min(corners[0], corners[2])),
        .y0 = @floatCast(@min(corners[1], corners[3])),
        .x1 = @floatCast(@max(corners[0], corners[2])),
        .y1 = @floatCast(@max(corners[1], corners[3])),
    };
    assert(box.x0 <= box.x1);
    assert(box.y0 <= box.y1);
    return box;
}

/// The grays a function of one input gives along its domain, each worked out the first time
/// a point looks it up (an axial's, a radial's or a mesh's `t`), then kept.
pub const Ramp = struct {
    domain: [2]f64,
    grays: [ramp_size]u8,
    /// Which of `grays` are worked out: every one of a ramp given whole.
    made: [ramp_size]bool,
    /// What works out the rest: none for a ramp given whole.
    source: ?Source,

    /// A ramp's function, and the colour space its outputs are in.
    const Source = struct { functions: function.Functions, space: color.Space };

    /// The grays along a domain from 0 to 1, each `grays`' as `t` goes, evenly: a
    /// gradient's stops worked out by whoever has them (render/svg_paint.zig).
    pub fn of_grays(grays: *const [ramp_size]u8) Ramp {
        const ramp: Ramp = .{
            .domain = .{ 0, 1 },
            .grays = grays.*,
            .made = @splat(true),
            .source = null,
        };
        assert(ramp.domain[0] < ramp.domain[1]);
        assert(ramp.grays[0] == grays[0]);
        return ramp;
    }

    /// The work making its grays takes at the most, each looked up once: none for a ramp
    /// given whole, its maker's.
    fn work(ramp: *const Ramp) u64 {
        const source = &(ramp.source orelse return 0);
        const gray_work = source.functions.work + @as(u64, color.work_of(source.space));
        assert(gray_work >= 1);
        return ramp_size * gray_work;
    }

    /// The gray at `t`, within the domain: worked out by the ramp's function the first
    /// time it's looked up.
    fn at(ramp: *Ramp, t: f64) u8 {
        assert(ramp.grays.len == ramp_size);
        const span = ramp.domain[1] - ramp.domain[0];
        const index: u32 = if (span == 0) 0 else index: {
            const share = std.math.clamp((t - ramp.domain[0]) / span, 0, 1);
            break :index @intFromFloat(@round(share * (ramp_size - 1)));
        };
        assert(index < ramp_size);
        if (!ramp.made[index]) {
            ramp.make(index);
        }
        return ramp.grays[index];
    }

    /// The gray at `index` worked out, once: out of line, so `at` makes no room for a
    /// function's outputs at every pixel.
    noinline fn make(ramp: *Ramp, index: u32) void {
        assert(!ramp.made[index]);
        ramp.grays[index] = gray_at(&ramp.source.?, ramp.domain, index);
        ramp.made[index] = true;
    }
};

/// The gray of a ramp along `domain` at its `index`: `source`'s function at the point
/// as far along the domain as the index is along the ramp.
fn gray_at(source: *const Ramp.Source, domain: [2]f64, index: u32) u8 {
    assert(index < ramp_size);
    assert(source.functions.inputs == 1);
    const last: f64 = ramp_size - 1;
    const t = domain[0] + (domain[1] - domain[0]) * @as(f64, @floatFromInt(index)) / last;
    var out: [function.values_max]f64 = undefined;
    source.functions.eval(&.{t}, out[0..source.functions.outputs]);
    return color.of_numbers(source.space, out[0..source.space.components()]);
}

/// A ramp of the grays `functions` gives in `space` along `domain`, made in `work`,
/// none worked out until it's looked up.
fn ramp_of(
    work: std.mem.Allocator,
    functions: *const function.Functions,
    space: color.Space,
    domain: [2]f64,
) error{OutOfMemory}!*Ramp {
    assert(functions.inputs == 1);
    assert(functions.outputs >= space.components());
    const ramp = try work.create(Ramp);
    ramp.* = .{
        .domain = domain,
        .grays = undefined,
        .made = @splat(false),
        .source = .{ .functions = functions.*, .space = space },
    };
    assert(!ramp.made[0]);
    return ramp;
}

/// `/Function` read for a shading of `inputs` inputs in `space`: null for none, or for
/// one giving fewer outputs than the space has components.
fn functions_of(common: *const Common, inputs: u32) error{OutOfMemory}!?function.Functions {
    assert(inputs >= 1);
    assert(inputs <= 2);
    const given = common.dict.get("Function") orelse return null;
    const functions = try function.Functions.read(common.doc, common.work, given, inputs) orelse
        return null;
    if (functions.outputs < common.space.components()) return null;
    return functions;
}

/// `/Domain` of `count` numbers, read as pairs as a function's is (pdf/function.zig
/// `pairs`), `default` when none is given; null for one of another count.
fn domain_of(
    common: *const Common,
    comptime count: u32,
    default: [count]f64,
) error{OutOfMemory}!?[count]f64 {
    comptime assert(count % 2 == 0);
    const given = common.dict.get("Domain") orelse return default;
    const ends = try function.pairs(common.doc, common.work, given) orelse return null;
    if (ends.len * 2 != count) return null;
    return @bitCast(ends[0 .. count / 2].*);
}

/// `/Extend` (8.7.4.5.3): whether the shading goes on past its start and its end.
fn extend_of(common: *const Common) error{OutOfMemory}![2]bool {
    const given = try common.doc.deref(common.dict.get("Extend") orelse return .{ false, false });
    if (given != .array or given.array.len != 2) return .{ false, false };
    var extend: [2]bool = undefined;
    for (given.array, &extend) |item, *out| {
        const value = try common.doc.deref(item);
        out.* = value == .boolean and value.boolean;
    }
    return extend;
}

/// A function-based shading (8.7.4.5.2): the colour at each point of its domain, its
/// function's, the domain placed in shading space by its matrix.
const FunctionBased = struct {
    functions: function.Functions,
    space: color.Space,
    domain: [4]f64,
    /// Shading space to the domain's.
    from_shading: Matrix,

    /// The gray at `x`, `y`: out of line, so `Shading.at` makes no room for a function's
    /// outputs at a gradient's pixels.
    noinline fn at(based: *const FunctionBased, x: f32, y: f32) ?u8 {
        assert(based.functions.inputs == 2);
        assert(based.functions.outputs >= based.space.components());
        const point = based.from_shading.apply(x, y);
        const d = based.domain;
        const u: f64 = point[0];
        const v: f64 = point[1];
        if (!(u >= @min(d[0], d[1]) and u <= @max(d[0], d[1]))) return null;
        if (!(v >= @min(d[2], d[3]) and v <= @max(d[2], d[3]))) return null;
        var out: [function.values_max]f64 = undefined;
        based.functions.eval(&.{ u, v }, out[0..based.functions.outputs]);
        return color.of_numbers(based.space, out[0..based.space.components()]);
    }
};

fn read_function_based(common: *const Common) error{OutOfMemory}!?FunctionBased {
    const functions = try functions_of(common, 2) orelse return null;
    const domain = try domain_of(common, 4, .{ 0, 1, 0, 1 }) orelse return null;
    var matrix: Matrix = .{};
    if (common.dict.get("Matrix")) |given| {
        const value = try common.doc.deref(given);
        if (value == .array) matrix = Matrix.of(value.array) orelse return null;
    }
    const from_shading = matrix.inverted() orelse return null;
    return .{
        .functions = functions,
        .space = common.space,
        .domain = domain,
        .from_shading = from_shading,
    };
}

/// An axial shading (8.7.4.5.3): the colour along the line from its start to its end,
/// the same across it, going on past either end when it's extended.
const Axial = struct {
    start: [2]f64,
    along: [2]f64,
    /// The line's length, squared: more than none.
    length_squared: f64,
    extend: [2]bool,
    domain: [2]f64,
    ramp: *Ramp,

    /// The axial shading along the line `coords` gives (`/Coords`: its start, then its
    /// end); null where its ends are one point, which paints nothing.
    fn of(coords: [4]f64, extend: [2]bool, domain: [2]f64, ramp: *Ramp) ?Axial {
        const along: [2]f64 = .{ coords[2] - coords[0], coords[3] - coords[1] };
        const length_squared = along[0] * along[0] + along[1] * along[1];
        if (!(length_squared > 0)) return null;
        const axial: Axial = .{
            .start = .{ coords[0], coords[1] },
            .along = along,
            .length_squared = length_squared,
            .extend = extend,
            .domain = domain,
            .ramp = ramp,
        };
        assert(axial.length_squared > 0);
        assert(axial.length_squared == along[0] * along[0] + along[1] * along[1]);
        return axial;
    }

    /// The `t` at `x`, `y`: where it lies along the line, through the domain.
    fn t_at(axial: *const Axial, x: f32, y: f32) ?f64 {
        assert(axial.length_squared > 0);
        const along = axial.along;
        assert(axial.length_squared == along[0] * along[0] + along[1] * along[1]);
        const dx = @as(f64, x) - axial.start[0];
        const dy = @as(f64, y) - axial.start[1];
        const s = (dx * axial.along[0] + dy * axial.along[1]) / axial.length_squared;
        const kept_s = extended(s, axial.extend) orelse return null;
        return t_along(axial.domain, kept_s);
    }
};

/// The `t` a share `s` of the way from a shading's start to its end has, across
/// `domain`.
fn t_along(domain: [2]f64, s: f64) f64 {
    assert(s >= 0);
    assert(s <= 1);
    const t = domain[0] + s * (domain[1] - domain[0]);
    if (domain[0] <= domain[1]) assert(t >= domain[0]) else assert(t <= domain[0]);
    return t;
}

/// `s`, a share of the way from a shading's start to its end, held to them when it's
/// extended past one: null past an end not extended.
fn extended(s: f64, extend: [2]bool) ?f64 {
    if (!std.math.isFinite(s)) return null;
    if (s < 0) return if (extend[0]) 0 else null;
    if (s > 1) return if (extend[1]) 1 else null;
    return s;
}

fn read_axial(common: *const Common) error{OutOfMemory}!?Axial {
    const functions = try functions_of(common, 1) orelse return null;
    const coords = try coords_of(common, 4) orelse return null;
    const domain = try domain_of(common, 2, .{ 0, 1 }) orelse return null;
    const extend = try extend_of(common);
    const ramp = try ramp_of(common.work, &functions, common.space, domain);
    return Axial.of(coords, extend, domain, ramp);
}

/// An SVG linear gradient of `ramp`'s grays from `start` to `end`, spread by padding (SVG
/// 1.1, 13.2.2, 13.2.4): an axial shading extended both ways, null for ends at one point.
pub fn padded_axial(start: [2]f64, end: [2]f64, ramp: *Ramp) ?Shading {
    const coords = [4]f64{ start[0], start[1], end[0], end[1] };
    const axial = Axial.of(coords, .{ true, true }, ramp.domain, ramp) orelse return null;
    return of_ramp(.{ .axial = axial }, axial_gray_work);
}

/// An SVG radial gradient of `ramp`'s grays from `focus` to the circle at `centre`, spread by
/// padding (SVG 1.1, 13.2.3, 13.2.4): a radial shading, null for a radius of none or less.
pub fn padded_radial(focus: [2]f64, centre: [2]f64, radius: f64, ramp: *Ramp) ?Shading {
    if (!(radius > 0)) return null;
    const coords = [6]f64{ focus[0], focus[1], 0, centre[0], centre[1], radius };
    const radial = Radial.of(coords, .{ true, true }, ramp.domain, ramp) orelse return null;
    return of_ramp(.{ .radial = radial }, radial_gray_work);
}

/// A shading of `kind` worked out from a ramp: no background nor box of its own, each
/// gray a lookup, the ramp's grays the work of making it.
fn of_ramp(kind: Kind, work: u32) Shading {
    const shading: Shading = .{
        .background = null,
        .bbox = null,
        .kind = kind,
        .work = work,
        .made_work = given_ramp_work,
    };
    assert(shading.kind == .axial or shading.kind == .radial);
    assert(shading.work >= 1);
    return shading;
}

/// `/Coords`: `count` numbers.
fn coords_of(common: *const Common, comptime count: u32) error{OutOfMemory}!?[count]f64 {
    const given = common.dict.get("Coords") orelse return null;
    const numbers = try function.numbers(common.doc, common.work, given) orelse return null;
    if (numbers.len != count) return null;
    return numbers[0..count].*;
}

/// A radial shading (8.7.4.5.4): the colour of each circle between its start circle and its
/// end one, a later circle painted over an earlier.
const Radial = struct {
    centre: [2]f64,
    radius: f64,
    /// How far the centre moves, and the radius grows, from the start to the end.
    moves: [2]f64,
    grows: f64,
    extend: [2]bool,
    domain: [2]f64,
    ramp: *Ramp,

    /// The radial shading between the circles `coords` gives (`/Coords`: the start's
    /// centre and radius, then the end's); null where a radius is less than none.
    fn of(coords: [6]f64, extend: [2]bool, domain: [2]f64, ramp: *Ramp) ?Radial {
        if (coords[2] < 0 or coords[5] < 0) return null;
        const radial: Radial = .{
            .centre = .{ coords[0], coords[1] },
            .radius = coords[2],
            .moves = .{ coords[3] - coords[0], coords[4] - coords[1] },
            .grows = coords[5] - coords[2],
            .extend = extend,
            .domain = domain,
            .ramp = ramp,
        };
        assert(!(radial.radius < 0));
        assert(!(radial.radius + radial.grows < 0));
        return radial;
    }

    /// The `t` of the last circle painted through `x`, `y`: the circle `s` of the way along
    /// goes through it where a s^2 - 2 b s + c = 0.
    fn t_at(radial: *const Radial, x: f32, y: f32) ?f64 {
        assert(radial.radius >= 0);
        assert(std.math.isFinite(radial.grows));
        const dx = @as(f64, x) - radial.centre[0];
        const dy = @as(f64, y) - radial.centre[1];
        const a = radial.moves[0] * radial.moves[0] + radial.moves[1] * radial.moves[1] -
            radial.grows * radial.grows;
        const b = dx * radial.moves[0] + dy * radial.moves[1] + radial.radius * radial.grows;
        const c = dx * dx + dy * dy - radial.radius * radial.radius;
        var furthest_first: [2]f64 = undefined;
        if (a == 0) {
            if (b == 0) return null;
            furthest_first = @splat(c / (2 * b));
        } else {
            const discriminant = b * b - a * c;
            if (discriminant < 0) return null;
            const root = @sqrt(discriminant);
            const further = if (a > 0) root else -root;
            furthest_first = .{ (b + further) / a, (b - further) / a };
        }
        for (furthest_first) |s| {
            const radius = radial.radius + s * radial.grows;
            if (radius < 0) continue;
            const kept_s = extended(s, radial.extend) orelse continue;
            return t_along(radial.domain, kept_s);
        }
        return null;
    }
};

fn read_radial(common: *const Common) error{OutOfMemory}!?Radial {
    const functions = try functions_of(common, 1) orelse return null;
    const coords = try coords_of(common, 6) orelse return null;
    const domain = try domain_of(common, 2, .{ 0, 1 }) orelse return null;
    const extend = try extend_of(common);
    const ramp = try ramp_of(common.work, &functions, common.space, domain);
    return Radial.of(coords, extend, domain, ramp);
}

/// A mesh shading (8.7.4.5.5 to 8.7.4.5.8): its triangles, and the ramp its values go
/// through when they're a function's `t`, or none when they're grays.
const Meshed = struct {
    mesh: mesh.Mesh,
    ramp: ?*Ramp,

    fn at(meshed: *const Meshed, x: f32, y: f32) ?u8 {
        const value = meshed.mesh.value_at(x, y) orelse return null;
        if (meshed.ramp) |ramp| return ramp.at(value);
        const most: f32 = std.math.maxInt(u8);
        return @intFromFloat(@round(std.math.clamp(value, 0, most)));
    }
};

/// A mesh shading's stream, object `ref`, read: null for one that can't be.
fn read_mesh(
    common: *const Common,
    ref: pdf_object.Ref,
    kind: mesh.Kind,
    scale: f32,
) pdf_document.Error!?Meshed {
    const doc = common.doc;
    const dict = common.dict;
    const functions = try functions_of(common, 1);
    if (dict.get("Function") != null and functions == null) return null;
    var format: mesh.Format = .{
        .kind = kind,
        .bits_coordinate = try bits_of(doc, dict, "BitsPerCoordinate") orelse return null,
        .bits_component = try bits_of(doc, dict, "BitsPerComponent") orelse return null,
        .bits_flag = 0,
        .decode = undefined,
        .components = if (functions != null) 1 else common.space.components(),
        .vertices_per_row = 0,
    };
    if (!mesh.Format.allows(format.bits_coordinate, .coordinate)) return null;
    if (!mesh.Format.allows(format.bits_component, .component)) return null;
    if (format.kind != .lattice) {
        format.bits_flag = try bits_of(doc, dict, "BitsPerFlag") orelse return null;
        if (!mesh.Format.allows(format.bits_flag, .flag)) return null;
    } else {
        const given = try doc.deref(dict.get("VerticesPerRow") orelse return null);
        // ISO 32000-1, 8.7.4.5.6
        const per_row = given.int_in(u32, .{ .min = 2, .max = mesh.lattice_row_max });
        format.vertices_per_row = per_row orelse return null;
    }
    const decode = try function.pairs(doc, common.work, dict.get("Decode")) orelse return null;
    if (decode.len != 2 + format.components) return null;
    @memcpy(format.decode[0..decode.len], decode);
    const unpacked = try doc.stream_bytes(common.work, ref, mesh_bytes_max) orelse return null;
    const colouring: mesh.Colouring = if (functions != null) .t else .{ .gray = common.space };
    const work = common.work;
    const made = try mesh.read(work, unpacked.bytes, &format, colouring, scale) orelse return null;
    const space = common.space;
    const ramp = if (functions) |*given| try ramp_of(work, given, space, decode[2]) else null;
    return .{ .mesh = made, .ramp = ramp };
}

/// A depth in bits the dictionary gives under `key`, from 1 to the 32 a value is read in at
/// most: null for none, or for one past those.
fn bits_of(doc: *Document, dict: Dict, key: []const u8) error{OutOfMemory}!?u32 {
    const given = try doc.deref(dict.get(key) orelse return null);
    const number = given.int_in(u32, .{ .min = 1, .max = @bitSizeOf(u32) }) orelse return null;
    assert(number >= 1);
    assert(number <= @bitSizeOf(u32));
    return number;
}

test "a type is numbered from 1 to 7, by an integer or a real, and no other number is one" {
    try std.testing.expectEqual(Type.function_based, Type.of(1).?);
    try std.testing.expectEqual(Type{ .mesh = .tensor }, Type.of(7).?);
    for ([_]f64{ 0, 1.5, 8, -1, std.math.nan(f64), std.math.inf(f64) }) |none| {
        try std.testing.expect(Type.of(none) == null);
    }
}

test "of a radial's circles through a point the furthest along paints it, none below no radius" {
    const grays: [ramp_size]u8 = @splat(0);
    var ramp: Ramp = .of_grays(&grays);
    const both_ways: [2]bool = @splat(true);
    const alike = Radial.of(.{ 0, 0, 5, 10, 0, 5 }, both_ways, .{ 0, 1 }, &ramp).?;
    try std.testing.expectApproxEqAbs(@as(f64, 1), alike.t_at(5, 0).?, 1e-9);
    const to_a_point = Radial.of(.{ 0, 0, 5, 1, 0, 0 }, both_ways, .{ 0, 1 }, &ramp).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), to_a_point.t_at(3, 0).?, 1e-9);
}
