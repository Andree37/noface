//! What a page is painted through: its pixels or a layer's (`Surface`), the raster that
//! fills shapes, the path being built, the page's budget of work, and the part of the
//! graphics state only painting reads (`Paint`). Shapes, glyphs, letters and pictures put
//! their coverage on it through a `Sink`, text's through a `TextSink`.
const std = @import("std");
const assert = std.debug.assert;
const Budget = @import("../gfx/work_budget.zig").Budget;
const Page = @import("../gfx/page.zig").Page;
const raster = @import("../gfx/raster.zig");
const memory = @import("../base/memory.zig");
const page_work = @import("page_work.zig");
const workspace = @import("../gfx/workspace.zig");
const path_mod = @import("path.zig");
const color = @import("color.zig");
const letters = @import("letters.zig");
const shading = @import("shading.zig");
const tile = @import("tile.zig");
const tiling = @import("tiling.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;
const device = @import("../model/device.zig");

/// Where drawing is allowed: a rectangle of pixels, and a shape's coverage over it, the
/// rectangle within the mask's pixels.
pub const Clip = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    mask: ?Mask = null,

    pub fn coverage(clip: Clip, x: u32, y: u32) f32 {
        if (x < clip.x0 or x >= clip.x1 or y < clip.y0 or y >= clip.y1) return 0;
        const mask = clip.mask orelse return 1;
        return @as(f32, @floatFromInt(mask.at(x, y))) / byte_full;
    }

    pub fn box(clip: Clip) raster.Box {
        assert(clip.x0 <= clip.x1);
        assert(clip.y0 <= clip.y1);
        return .{ .x0 = clip.x0, .y0 = clip.y0, .x1 = clip.x1, .y1 = clip.y1 };
    }
};

/// A clip's coverage, a byte a pixel over those its shape reached, or a soft mask's
/// (11.6.5) over those its group's box reaches, `outside` past them, its backdrop's.
pub const Mask = struct {
    bytes: []const u8,
    x0: u32,
    y0: u32,
    width: u32,
    outside: u8 = 0,

    fn at(mask: Mask, x: u32, y: u32) u8 {
        assert(x >= mask.x0);
        assert(y >= mask.y0);
        assert(x - mask.x0 < mask.width);
        return mask.bytes[(y - mask.y0) * mask.width + (x - mask.x0)];
    }

    /// The bytes of pixels `x0` to `x1` of row `y`, all of them the mask's.
    fn row(mask: Mask, x0: u32, x1: u32, y: u32) []const u8 {
        assert(x0 >= mask.x0);
        assert(x1 - mask.x0 <= mask.width);
        assert(y >= mask.y0);
        return mask.bytes[(y - mask.y0) * mask.width + (x0 - mask.x0) ..][0 .. x1 - x0];
    }

    /// A soft mask's share of pixel `x`, `y`: its own over its pixels, its outside's
    /// past them.
    pub fn coverage(mask: Mask, x: u32, y: u32) f32 {
        assert(mask.bytes.len % @max(mask.width, 1) == 0);
        const height: u32 = @intCast(mask.bytes.len / @max(mask.width, 1));
        const value = if (mask.holds(x, y, height)) mask.at(x, y) else mask.outside;
        return @as(f32, @floatFromInt(value)) / byte_full;
    }

    /// Whether pixel `x`, `y` is one of its `height` rows' pixels.
    fn holds(mask: Mask, x: u32, y: u32, height: u32) bool {
        if (x < mask.x0 or y < mask.y0) return false;
        return x - mask.x0 < mask.width and y - mask.y0 < height;
    }
};

/// A blend mode (11.3.5, tables 136 and 137): how a gray painted mixes with the backdrop
/// it's painted over, each a function of the two grays.
pub const Blend = enum {
    normal,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    color_dodge,
    color_burn,
    hard_light,
    soft_light,
    difference,
    exclusion,
    hue,
    saturation,
    color,
    luminosity,

    /// Each mode's name in `/BM` (table 136), in the enum's order.
    const names = [_][]const u8{
        "Normal",     "Multiply",   "Screen",    "Overlay",    "Darken",     "Lighten",
        "ColorDodge", "ColorBurn",  "HardLight", "SoftLight",  "Difference", "Exclusion",
        "Hue",        "Saturation", "Color",     "Luminosity",
    };

    comptime {
        assert(names.len == std.enums.values(Blend).len);
    }

    /// The mode a `/BM` name gives, `Compatible` as `Normal` (11.6.3); null for a name
    /// of none.
    pub fn named(name: []const u8) ?Blend {
        if (std.mem.eql(u8, name, "Compatible")) return .normal;
        for (names, 0..) |known, index| {
            if (std.mem.eql(u8, name, known)) return @fromBackingInt(@intCast(index));
        }
        return null;
    }

    /// Whether painting by it on bare paper, or on a backdrop partly there, differs from
    /// painting it with white laid below (11.4.7).
    pub fn tells_paper(blend: Blend) bool {
        return switch (blend) {
            .normal, .multiply, .hue, .saturation, .color, .luminosity => false,
            .screen, .overlay, .darken, .lighten, .color_dodge, .color_burn => true,
            .hard_light, .soft_light, .difference, .exclusion => true,
        };
    }

    /// B(backdrop, source) (11.3.5), each a gray from 0 black to 1 white.
    fn of(blend: Blend, backdrop: f32, source: f32) f32 {
        assert(!(backdrop < 0));
        assert(!(source < 0));
        const mixed = switch (blend) {
            .normal, .hue, .saturation, .color, .luminosity => source,
            .multiply => backdrop * source,
            .screen => screened(backdrop, source),
            .overlay => hard_lit(source, backdrop),
            .darken => @min(backdrop, source),
            .lighten => @max(backdrop, source),
            .color_dodge => dodged(backdrop, source),
            .color_burn => 1 - dodged(1 - backdrop, 1 - source),
            .hard_light => hard_lit(backdrop, source),
            .soft_light => soft_lit(backdrop, source),
            .difference => @abs(backdrop - source),
            .exclusion => backdrop + source - 2 * backdrop * source,
        };
        return raster.least(raster.most(mixed, 0), 1);
    }

    fn screened(backdrop: f32, source: f32) f32 {
        return backdrop + source - backdrop * source;
    }

    fn hard_lit(backdrop: f32, source: f32) f32 {
        if (source <= 0.5) return backdrop * 2 * source;
        return screened(backdrop, 2 * source - 1);
    }

    /// Colour dodge; colour burn is it on the two grays turned over (table 136).
    fn dodged(backdrop: f32, source: f32) f32 {
        if (!(backdrop > 0)) return 0;
        if (source >= 1) return 1;
        return @min(1, backdrop / (1 - source));
    }

    fn soft_lit(backdrop: f32, source: f32) f32 {
        if (source <= 0.5) return backdrop - (1 - 2 * source) * backdrop * (1 - backdrop);
        const lifted = if (backdrop <= 0.25)
            ((16 * backdrop - 12) * backdrop + 4) * backdrop
        else
            @sqrt(backdrop);
        return backdrop + (2 * source - 1) * (lifted - backdrop);
    }
};

/// What painting puts its grays on: the page's pixels, opaque, or the layer (11.4) of a
/// transparency group or a soft mask, over a box of the page that all painted in it is in.
pub const Surface = struct {
    grays: []u8,
    /// Each pixel's alpha, 0 none to 255 whole: null where every pixel's whole.
    alphas: ?[]u8,
    box: raster.Box,
    stride: u32,

    /// The pixels of `page`, opaque.
    pub fn of_page(page: Page) Surface {
        assert(page.holds_rows());
        const box: raster.Box = .{ .x0 = 0, .y0 = 0, .x1 = page.width, .y1 = page.height };
        const surface: Surface = .{
            .grays = page.buf,
            .alphas = null,
            .box = box,
            .stride = page.stride,
        };
        assert(surface.stride >= box.x1);
        return surface;
    }

    /// The pixels of `page`, already white, with nothing on them yet: each one's alpha kept
    /// in `alphas`, whose every row is as long as the page's stride.
    pub fn of_clear_page(page: Page, alphas: []u8) Surface {
        var surface: Surface = .of_page(page);
        assert(alphas.len == @as(u64, surface.stride) * surface.box.y1);
        @memset(alphas, 0);
        surface.alphas = alphas;
        return surface;
    }

    /// Where pixel `x`, `y` of the page lies in its memory.
    pub inline fn index(surface: *const Surface, x: u32, y: u32) u32 {
        const column = x - surface.box.x0;
        const row = y - surface.box.y0;
        assert(column < surface.box.x1 - surface.box.x0);
        assert(row < surface.box.y1 - surface.box.y0);
        return row * surface.stride + column;
    }

    /// Pixels `from` to `to` of row `y` set to `gray` at once, as a run covered whole
    /// by an opaque gray is, their alphas whole.
    pub inline fn set_run(surface: *Surface, from: u32, to: u32, y: u32, gray: u8) void {
        assert(from < to);
        assert(to <= surface.box.x1);
        const at = surface.index(from, y);
        @memset(surface.grays[at..][0 .. to - from], gray);
        if (surface.alphas) |alphas| @memset(alphas[at..][0 .. to - from], byte_full);
    }

    /// Pixels of row `y` from `from` set to `grays` at once, as opaque ones covering
    /// each whole are, their alphas whole.
    pub fn set_grays(surface: *Surface, from: u32, y: u32, grays: []const u8) void {
        assert(grays.len > 0);
        assert(from + grays.len <= surface.box.x1);
        const at = surface.index(from, y);
        @memcpy(surface.grays[at..][0..grays.len], grays);
        if (surface.alphas) |alphas| @memset(alphas[at..][0..grays.len], byte_full);
    }

    /// Pixel `x`, `y`, `share` of it painted in `gray` blended by `blend` (11.3.6), the
    /// colours as they show over white, as `grays` holds them.
    fn composite(surface: *Surface, x: u32, y: u32, share: f32, gray: u8, blend: Blend) void {
        assert(share > 0);
        assert(share <= 1);
        const at = surface.index(x, y);
        const below: f32 = @as(f32, @floatFromInt(surface.grays[at])) / byte_full;
        const source: f32 = @as(f32, @floatFromInt(gray)) / byte_full;
        const backdrop_alpha: f32 = if (surface.alphas) |alphas|
            @as(f32, @floatFromInt(alphas[at])) / byte_full
        else
            1;
        var laid = below + (source - below) * share;
        if (blend != .normal and backdrop_alpha > 0) {
            const own_colour = raster.most(1 - (1 - below) / backdrop_alpha, 0);
            laid += share * backdrop_alpha * (blend.of(own_colour, source) - source);
        }
        laid = raster.least(raster.most(laid, 0), 1);
        surface.grays[at] = @intCast(raster.round_whole(laid * byte_full));
        if (surface.alphas) |alphas| {
            const alpha = backdrop_alpha + (1 - backdrop_alpha) * share;
            alphas[at] = @intCast(raster.round_whole(alpha * byte_full));
        }
    }
};

/// The work compositing a pixel takes past blending it: under a soft mask, by a blend mode,
/// or onto a layer's alphas (`Laying.put_composited`).
const composited_work = 80;

/// How a paint's grays are laid on a surface: `alpha` of each, inside the clip, under
/// the soft mask, blended by the mode, as the paint's graphics state gives (11.3, 11.6).
pub const Laying = struct {
    surface: Surface,
    alpha: f32,
    clip: Clip,
    soft_mask: ?Mask,
    blend: Blend,
    /// Laid as a page's pixels always were: normal blending, no soft mask, onto an
    /// opaque surface, each pixel moved toward the gray by its share and no more.
    plain: bool,

    /// `paint`'s laying of grays onto `surface`, `alpha` of each: its fill's or its
    /// stroke's.
    pub fn of(surface: Surface, alpha: f32, paint: *const Paint) Laying {
        assert(!(alpha < 0));
        const unmasked = paint.soft_mask == null and surface.alphas == null;
        const laying: Laying = .{
            .surface = surface,
            .alpha = alpha,
            .clip = paint.clip,
            .soft_mask = paint.soft_mask,
            .blend = paint.blend,
            .plain = paint.blend == .normal and unmasked,
        };
        if (laying.plain) assert(laying.soft_mask == null);
        return laying;
    }

    /// The work putting a pixel by itself, `blending` where it's laid plainly, takes:
    /// more when it's composited.
    pub fn put_work(laying: *const Laying, blending: u32) u32 {
        assert(blending > 0);
        return if (laying.plain) blending else blending + composited_work;
    }

    /// Whether a pixel covered whole takes the gray as it is, whatever's below it.
    pub fn laid_opaque(laying: *const Laying) bool {
        assert(!(laying.alpha < 0));
        if (laying.blend != .normal or laying.soft_mask != null) return false;
        return laying.alpha >= 1 and laying.clip.mask == null;
    }

    /// Pixel `x`, `y`, `covered` of it, moved toward `gray` by its share: none outside
    /// the clip.
    pub inline fn put(laying: *Laying, x: u32, y: u32, covered: f32, gray: u8) void {
        const share = covered * laying.alpha * laying.clip.coverage(x, y);
        if (!(share > 0)) return;
        assert(share <= 1);
        if (!laying.plain) return laying.put_composited(x, y, share, gray);
        const at = laying.surface.index(x, y);
        laying.surface.grays[at] = moved(laying.surface.grays[at], gray, share);
    }

    /// Pixels `x0` to `x1` of row `y`, inside the clip's rectangle, `covered` of each, all
    /// moved toward `gray` by their shares, as `put` moves each.
    fn put_run(laying: *Laying, x0: u32, x1: u32, y: u32, covered: f32, gray: u8) void {
        assert(x0 >= laying.clip.x0);
        assert(x1 <= laying.clip.x1);
        if (!laying.plain) {
            for (x0..x1) |x| laying.put(@intCast(x), y, covered, gray);
            return;
        }
        const share = covered * laying.alpha;
        const grays = laying.surface.grays[laying.surface.index(x0, y)..][0 .. x1 - x0];
        const mask = laying.clip.mask orelse {
            for (grays) |*pixel| pixel.* = moved(pixel.*, gray, share);
            return;
        };
        for (grays, mask.row(x0, x1, y)) |*pixel, kept| {
            if (kept == 0) continue;
            pixel.* = if (kept == byte_full and share >= 1)
                gray
            else
                moved(pixel.*, gray, share * (@as(f32, @floatFromInt(kept)) / byte_full));
        }
    }

    /// `put`'s pixel under a soft mask, blended, or onto a layer's alphas: a call of its
    /// own, so that `put`, which every plain pixel goes through, stays small.
    noinline fn put_composited(laying: *Laying, x: u32, y: u32, share: f32, gray: u8) void {
        assert(!laying.plain);
        assert(share > 0);
        const masked = if (laying.soft_mask) |mask| share * mask.coverage(x, y) else share;
        if (!(masked > 0)) return;
        laying.surface.composite(x, y, masked, gray, laying.blend);
    }
};

/// A box of no pixels.
const box_empty: raster.Box = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
const byte_full = raster.byte_full;
const moved = raster.moved;

/// What a shape, a glyph or a stencil is painted in: a gray (0 black, 255 white), a shading
/// (8.7.4), a pattern's tile (8.7.3), the pattern a tile is made of later, or nothing.
pub const Ink = union(enum) {
    gray: u8,
    shaded: shading.Shaded,
    tiled: tile.Tiled,
    pattern: tiling.Set,
    nothing,

    /// What it paints now: a tiling pattern set what it's made ready as for the
    /// operator painting in it (`tiling.Set`), any other ink itself.
    pub fn ready(ink: *const Ink) Ink {
        const now: Ink = switch (ink.*) {
            .pattern => |*set| switch (set.ready) {
                .tiled => |tiled| .{ .tiled = tiled },
                .gray => |gray| .{ .gray = gray },
                .nothing => .nothing,
            },
            .gray, .shaded, .tiled, .nothing => ink.*,
        };
        assert(now != .pattern);
        return now;
    }

    /// The gray at pixel `x`, `y` and how much of the pixel it paints: null where a
    /// shading or a pattern's cells paint nothing there.
    pub fn dab(ink: *const Ink, x: u32, y: u32) ?tile.Dab {
        return switch (ink.*) {
            .gray => |gray| .{ .gray = gray, .share = 1 },
            .shaded => |*shaded| .{ .gray = shaded.gray_at(x, y) orelse return null, .share = 1 },
            .tiled => |*tiled| tiled.dab(x, y),
            .pattern => ink.ready().dab(x, y),
            .nothing => null,
        };
    }

    /// The gray at pixel `x`, `y`, as a stencil paints it (picture.zig), whole however
    /// little of it a pattern's cells cover: null where nothing's painted there.
    pub fn at(ink: *const Ink, x: u32, y: u32) ?u8 {
        const painted = ink.dab(x, y) orelse return null;
        assert(painted.share > 0);
        return painted.gray;
    }

    /// The pixels it may paint of those `whole` holds: all of them for a gray or a
    /// pattern's tiles, those a shading reaches, none for nothing.
    fn reach(ink: *const Ink, whole: raster.Box) raster.Box {
        const box: raster.Box = switch (ink.*) {
            .gray, .tiled => whole,
            .shaded => |*shaded| shaded.reach,
            .pattern => ink.ready().reach(whole),
            .nothing => box_empty,
        };
        assert(box.x0 <= box.x1);
        assert(box.y0 <= box.y1);
        return box;
    }
};

/// The part of the graphics state only painting reads: colours, lines and the clip.
pub const Paint = struct {
    fill: Ink = .{ .gray = 0 },
    stroke: Ink = .{ .gray = 0 },
    fill_alpha: f32 = 1,
    stroke_alpha: f32 = 1,
    fill_space: color.Space = .gray,
    stroke_space: color.Space = .gray,
    line_width: f32 = line_width_default,
    cap: path_mod.Cap = .butt,
    join: path_mod.Join = .miter,
    miter_limit: f32 = path_mod.miter_limit_default,
    dashes: [path_mod.dash_max]f32 = undefined,
    dash_count: u32 = 0,
    dash_phase: f32 = 0,
    clip: Clip,
    /// The soft mask (11.6.5.2): null for none.
    soft_mask: ?Mask = null,
    blend: Blend = .normal,
};

/// The line width a page starts with (ISO 32000-1, 8.4.1, table 52).
pub const line_width_default = 1;

/// The stroke `paint` asks for through `ctm` (8.4.3.2), in the space of its pen (path.zig
/// `through`), a pixel wide at least. Its dashes are put in `dashes`, which it borrows.
pub fn stroke_of(
    paint: *const Paint,
    ctm: Matrix,
    dashes: *[path_mod.dash_max]f32,
) path_mod.Stroke {
    const scale = ctm.scale();
    for (dashes[0..paint.dash_count], paint.dashes[0..paint.dash_count]) |*dash, user_length| {
        dash.* = user_length * scale;
    }
    const drawn = path_mod.through(paint.line_width, scale, ctm.a, ctm.b, ctm.c, ctm.d);
    assert(paint.dash_count <= path_mod.dash_max);
    const stroke: path_mod.Stroke = .{
        .width = drawn.width,
        .cap = paint.cap,
        .join = paint.join,
        .miter_limit = paint.miter_limit,
        .dashes = dashes[0..paint.dash_count],
        .phase = paint.dash_phase * scale,
        .pen = drawn.pen,
    };
    assert(stroke.width >= 1);
    return stroke;
}

/// Text's contrast: ink below `text_ink_from` goes to the paper, and from `text_ink_full`
/// up is solid, as fewer grays blink less on e-ink when a page turns.
const text_ink_from: f32 = 1.0 / 8.0;
const text_ink_full: f32 = 5.0 / 8.0;

comptime {
    assert(0 < text_ink_from);
    assert(text_ink_from < text_ink_full);
    assert(text_ink_full < 1);
}

/// How much of a pixel text inks, from how much of it a glyph covers.
fn text_ink(coverage: f32) f32 {
    assert(coverage >= 0);
    assert(coverage <= 1);
    const stretched = (coverage - text_ink_from) / (text_ink_full - text_ink_from);
    return raster.least(raster.most(stretched, 0), 1);
}

/// Text's gray with text's contrast: its darkness stretched as its ink is, a light gray
/// kept as light as it's set.
fn text_gray(gray: u8) u8 {
    const darkness = 1 - @as(f32, @floatFromInt(gray)) / byte_full;
    const inked = raster.most(text_ink(darkness), darkness);
    const shown: u8 = @intCast(raster.round_whole((1 - inked) * byte_full));
    assert(shown <= gray);
    return shown;
}

/// The branches the compiler counts working out one entry of `letter_ink`: measured, the
/// least it builds with.
const branches_per_entry = 8;

/// The ink of each byte of a kept letter's coverage (letters.zig), worked out once: what
/// `text_ink` gives the coverage that byte stands for, the very same number.
const letter_ink: [raster.coverage_full + 1]f32 = ink: {
    @setEvalBranchQuota((raster.coverage_full + 1) * branches_per_entry);
    var table: [raster.coverage_full + 1]f32 = undefined;
    for (&table, 0..) |*ink, byte| {
        ink.* = text_ink(@as(f32, @floatFromInt(byte)) / raster.coverage_full);
    }
    break :ink table;
};

/// Puts coverage onto a surface: each pixel moved toward the ink's gray there by how
/// much is covered, as its laying lays it.
pub const Sink = struct {
    laying: Laying,
    ink: Ink,
    /// The pixels it may put: the clip's rectangle, within those the ink reaches.
    box: raster.Box,
    /// A gray ink's gray, every pixel's the same; null for a shading's or a pattern's,
    /// each its own.
    flat: ?u8,
    /// The gray a run covered whole is set to at once: a gray ink's, laid opaque;
    /// null when each pixel is put alone. Chosen once, by the ink.
    solid: ?u8,

    /// A sink putting `given`, `alpha` of it, onto `surface` as `paint` lays it: what
    /// it paints now (`Ink.ready`).
    pub fn of(surface: Surface, given: Ink, alpha: f32, paint: *const Paint) Sink {
        assert(!(alpha < 0));
        const laying: Laying = .of(surface, alpha, paint);
        const ink = given.ready();
        const flat: ?u8 = switch (ink) {
            .gray => |gray| gray,
            .shaded, .tiled, .nothing => null,
            .pattern => unreachable,
        };
        const sink: Sink = .{
            .laying = laying,
            .ink = ink,
            .box = narrowed(paint.clip, ink.reach(surface.box)).box(),
            .flat = flat,
            .solid = if (laying.laid_opaque()) flat else null,
        };
        assert(sink.box.x0 <= sink.box.x1);
        return sink;
    }

    /// The pixels its runs lie in (gfx/raster.zig `Counted`): its box.
    pub fn bounds(sink: *const Sink) raster.Box {
        return sink.box;
    }

    /// Pixels `x0` to `x1` of row `y`, in its box, `coverage` of each painted in the ink's
    /// gray there.
    pub fn run(sink: *Sink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(x1 <= sink.box.x1);
        if (!(coverage > 0)) return;
        if (coverage >= 1) {
            if (sink.solid) |gray| return sink.laying.surface.set_run(x0, x1, y, gray);
        }
        if (sink.flat) |gray| return sink.laying.put_run(x0, x1, y, coverage, gray);
        sink.shaded_run(x0, x1, y, coverage);
    }

    /// `run` in a shading's or a pattern's grays: a call of its own, so that `run` is inlined
    /// where runs are made. With this in it, a page of text drew a tenth slower.
    noinline fn shaded_run(sink: *Sink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(sink.flat == null);
        assert(x0 >= sink.box.x0);
        switch (sink.ink) {
            .shaded => |*shaded| for (x0..x1) |x| {
                sink.shaded_pixel(shaded, @intCast(x), y, coverage);
            },
            .tiled => |*tiled| {
                const whole = coverage >= 1 and sink.laying.laid_opaque();
                const surface = &sink.laying.surface;
                var cursor = tiled.row(x0, y);
                for (x0..x1) |x| {
                    const painted = cursor.next() orelse continue;
                    if (whole and painted.share >= 1) {
                        surface.set_grays(@intCast(x), y, &.{painted.gray});
                    } else {
                        sink.laying.put(@intCast(x), y, coverage * painted.share, painted.gray);
                    }
                }
            },
            .gray, .pattern, .nothing => unreachable,
        }
    }

    /// How a shape's pixels are charged: what laying them takes, and finding each in a
    /// pattern's tile. A shading charges its own (shading.zig `Shaded.gray_at`).
    pub fn area_work(sink: *const Sink) raster.AreaWork {
        assert(!(sink.laying.alpha < 0));
        const area = sink.laid_work();
        return switch (sink.ink) {
            .tiled => |*tiled| area.with(tiled.tile.pixel_work()),
            .gray, .shaded, .pattern, .nothing => area,
        };
    }

    /// What laying each of a shape's pixels takes, its gray found.
    fn laid_work(sink: *const Sink) raster.AreaWork {
        const laying = &sink.laying;
        const composited = raster.AreaWork.blended.with(composited_work);
        if (laying.laid_opaque()) {
            if (laying.plain) return .stored;
            if (sink.flat == null) return composited;
            return .{ .part = composited.part, .whole = 2 * raster.AreaWork.stored.whole };
        }
        if (!laying.plain) return composited;
        if (sink.flat == null) return .blended;
        if (laying.alpha < 1) return .faded;
        assert(laying.clip.mask != null);
        return .masked;
    }

    /// Pixel `x`, `y`, `coverage` of it, in the shading's gray there, worked out only where
    /// it would show.
    fn shaded_pixel(
        sink: *Sink,
        shaded: *const shading.Shaded,
        x: u32,
        y: u32,
        coverage: f32,
    ) void {
        assert(sink.flat == null);
        if (!(coverage * sink.laying.alpha * sink.laying.clip.coverage(x, y) > 0)) return;
        const gray = shaded.gray_at(x, y) orelse return;
        sink.laying.put(x, y, coverage, gray);
    }
};

/// Puts a glyph's coverage onto a surface as text: its ink (`text_ink`) through `sink`,
/// which paints it in the text's gray (`text_gray`), or a shading's grays as they are.
const TextSink = struct {
    sink: Sink,

    /// Text in `paint`'s fill, as it paints now (`Ink.ready`), on `surface`.
    pub fn of(surface: Surface, paint: *const Paint) TextSink {
        const fill = paint.fill.ready();
        const ink: Ink = switch (fill) {
            .gray => |gray| .{ .gray = text_gray(gray) },
            .shaded, .tiled, .nothing => fill,
            .pattern => unreachable,
        };
        if (ink == .gray) assert(ink.gray <= fill.gray);
        const sink: Sink = .of(surface, ink, paint.fill_alpha, paint);
        return .{ .sink = sink };
    }

    /// The pixels its runs lie in: its sink's.
    pub fn bounds(text: *const TextSink) raster.Box {
        return text.sink.box;
    }

    pub fn run(text: *TextSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        text.sink.run(x0, x1, y, text_ink(coverage));
    }

    /// Draws a kept letter's coverage (letters.zig), its top left corner at `x`, `y`, a run
    /// of one byte at a time: what falls outside the sink's box is left off.
    pub fn letter(text: *TextSink, coverage: letters.Coverage, x: i32, y: i32) void {
        assert(coverage.bytes.len == coverage.width * coverage.height);
        const width = coverage.width;
        const box = text.sink.box;
        const columns = span_in(x, width, box.x0, box.x1);
        const column_from = columns[0];
        const column_to = columns[1];
        const rows = span_in(y, coverage.height, box.y0, box.y1);
        for (rows[0]..rows[1]) |row| {
            const line = coverage.bytes[row * width ..][0..width];
            const on_y: u32 = @intCast(y + @as(i32, @intCast(row)));
            var column = column_from;
            while (column < column_to) {
                var to = column + 1;
                while (to < column_to and line[to] == line[column]) to += 1;
                if (line[column] > 0) {
                    const on_x: u32 = @intCast(x + @as(i32, @intCast(column)));
                    text.sink.run(on_x, on_x + (to - column), on_y, letter_ink[line[column]]);
                }
                column = to;
            }
        }
        assert(column_from <= column_to);
    }

    /// `letter` for a sink of a solid gray (`Sink.solid`) laid plainly: the same pixels, a
    /// row at a time with nothing to look up for each.
    pub fn letter_solid(text: *TextSink, coverage: letters.Coverage, x: i32, y: i32) void {
        assert(coverage.bytes.len == coverage.width * coverage.height);
        const gray = text.sink.solid.?;
        assert(text.sink.laying.plain);
        const alpha = text.sink.laying.alpha;
        assert(alpha >= 1);
        assert(text.sink.laying.clip.mask == null);
        const width = coverage.width;
        const box = text.sink.box;
        const columns = span_in(x, width, box.x0, box.x1);
        const rows = span_in(y, coverage.height, box.y0, box.y1);
        if (columns[0] == columns[1]) return;
        const surface = &text.sink.laying.surface;
        const on_x: u32 = @intCast(x + @as(i32, @intCast(columns[0])));
        for (rows[0]..rows[1]) |row| {
            const line = coverage.bytes[row * width ..][columns[0]..columns[1]];
            const on_y: u32 = @intCast(y + @as(i32, @intCast(row)));
            const pixels = surface.grays[surface.index(on_x, on_y)..][0..line.len];
            for (line, pixels) |byte, *pixel| {
                const ink = letter_ink[byte];
                if (ink >= 1) {
                    pixel.* = gray;
                } else if (ink > 0) {
                    pixel.* = moved(pixel.*, gray, ink * alpha);
                }
            }
        }
    }
};

/// How a path is made a shape: its inside filled, or its line stroked in a style.
const Outline = union(enum) {
    fill,
    stroke: path_mod.Stroke,
};

/// The clip masks a page's graphics states hold, kept by how deeply each state was saved
/// when its mask was made. Their memory is used again once no state holds them.
pub const Masks = struct {
    /// Every piece of memory made for a mask, each held by a state or free.
    pieces: std.ArrayList(Piece) = .empty,
    /// The graphics states saved now (`q` and forms, less `Q`s).
    depth: u32 = 0,

    /// A piece of mask memory: who holds it, the state at `depth` (`held`), or no one.
    const Piece = struct { bytes: []u8, held: ?u32 };

    /// A mask's memory is made at least this large, then at sizes doubling, so masks of
    /// many sizes share few pieces.
    const piece_bytes_least = 1 << 12;

    /// `q`: one more state saved.
    pub fn save(masks: *Masks) void {
        masks.depth += 1;
        assert(masks.depth > 0);
    }

    /// `Q`: the state saved last put back, and the masks of the states left behind let
    /// go of.
    pub fn restore(masks: *Masks) void {
        assert(masks.depth > 0);
        masks.depth -= 1;
        for (masks.pieces.items) |*piece| {
            const held = piece.held orelse continue;
            if (held > masks.depth) piece.held = null;
            if (piece.held) |kept| assert(kept <= masks.depth);
        }
    }

    /// Memory for a mask of `size` bytes, made in `work` when no free piece holds it;
    /// free until `keep` hands it to the current state.
    pub fn take(masks: *Masks, work: std.mem.Allocator, size: u32) error{OutOfMemory}![]u8 {
        assert(size > 0);
        var best: ?*Piece = null;
        for (masks.pieces.items) |*piece| {
            if (piece.held != null or piece.bytes.len < size) continue;
            if (best == null or piece.bytes.len < best.?.bytes.len) best = piece;
        }
        if (best) |piece| {
            assert(piece.held == null);
            return piece.bytes[0..size];
        }
        try masks.pieces.ensureUnusedCapacity(work, 1);
        const made_size = @max(piece_bytes_least, std.math.ceilPowerOfTwoAssert(u32, size));
        const bytes = try work.alloc(u8, made_size);
        masks.pieces.appendAssumeCapacity(.{ .bytes = bytes, .held = null });
        assert(bytes.len >= size);
        return bytes[0..size];
    }

    /// `bytes`, from `take`, now a mask of the current state's, which takes the place
    /// of `replaced` (`let_go`).
    pub fn keep(masks: *Masks, bytes: []const u8, replaced: ?Mask) void {
        const made = masks.piece_of(bytes.ptr).?;
        assert(made.held == null);
        made.held = masks.depth;
        masks.let_go(replaced);
        assert(masks.piece_of(bytes.ptr).?.held == masks.depth);
    }

    /// The current state's mask `old` no longer its own: let go of when it was made
    /// since the last `q`, as no saved state holds it.
    pub fn let_go(masks: *Masks, old: ?Mask) void {
        const mask = old orelse return;
        if (mask.bytes.len == 0) return;
        const replaced = masks.piece_of(mask.bytes.ptr).?;
        assert(replaced.held.? <= masks.depth);
        if (replaced.held.? == masks.depth) replaced.held = null;
    }

    fn piece_of(masks: *Masks, at: [*]const u8) ?*Piece {
        assert(masks.pieces.items.len > 0);
        for (masks.pieces.items) |*piece| {
            if (piece.bytes.ptr == at) return piece;
        }
        return null;
    }
};

/// The room the paths of a page are made in (`Rooms`), sized against a page's memory
/// though apart from it, as its shapes' edges are (page_work.zig `shape_edges_bytes`).
const path_bytes = page_work.page_work_bytes / 16 * 3;
const glyph_path_bytes = page_work.page_work_bytes / 16;

/// The page's path: as many points as its room holds, half a million, and a contour for
/// every two, as lines drawn apart give.
pub const path_room: path_mod.Room = room: {
    const point_bytes = @sizeOf(raster.Point) + path_mod.contour_bytes / 2;
    const points = path_bytes / point_bytes;
    break :room .{ .points = points, .contours = points / 2 };
};

/// The most points a glyph's outline may have: thousands, where a CJK glyph has
/// hundreds at most. Past it, a damaged font's: drawn as none.
pub const outline_points_max: u32 = 1 << 12;

/// The glyph's path: a contour for each point of its outline, and the rest of its room for
/// the lines its curves are cut into (gfx/flatten.zig).
const glyph_path_room: path_mod.Room = room: {
    const contours_bytes = outline_points_max * path_mod.contour_bytes;
    const points = (glyph_path_bytes - contours_bytes) / @sizeOf(raster.Point);
    break :room .{ .points = points, .contours = outline_points_max };
};

comptime {
    assert(path_room.bytes() <= path_bytes);
    assert(glyph_path_room.bytes() <= glyph_path_bytes);
    assert(Rooms.bytes <= page_work.page_work_bytes / 16 * 5);
    assert(path_room.points > page_work.shape_edges_max);
    assert(glyph_path_room.points >= outline_points_max * glyph_lines_per_point_least);
}
/// How many lines each point of the largest outline may be cut into, at least.
const glyph_lines_per_point_least = 32;

/// The rows of the band a reader's pages are filled in (gfx/raster.zig): the tallest letter
/// kept (letters.zig), so each is filled in one band.
pub const raster_rows: u32 = letters.letter_side_max;

/// What a reader's pages' shapes are drawn with, lent by whoever draws them and kept from
/// page to page: the raster that fills them, and the room they're made in.
pub const Raster = struct {
    raster: raster.Raster,
    rooms: Rooms,

    /// A raster for pages up to `width` wide, its band `rows` rows of it, and its rooms,
    /// in `alloc`: whoever keeps them lets go of them with it, or by `deinit`.
    pub fn init(alloc: std.mem.Allocator, width: u32, rows: u32) error{OutOfMemory}!Raster {
        assert(width > 0);
        assert(rows > 0);
        var made: raster.Raster = try .init(alloc, width, rows);
        errdefer made.deinit(alloc);
        return .{ .raster = made, .rooms = try .init(alloc) };
    }

    /// The memory `init` takes for pages up to `width` wide, a band of `rows` rows: the
    /// raster's cells and their marks, and the rooms.
    pub fn bytes(width: u32, rows: u32) u64 {
        const cells = raster.Raster.cells_count(width, rows);
        const marks = raster.Raster.marks_count(cells);
        return @as(u64, cells) * @sizeOf(f32) + @as(u64, marks) * @sizeOf(u64) + Rooms.bytes;
    }

    /// Lets go of the raster and its rooms, made in `alloc` by `init`.
    pub fn deinit(lent: *Raster, alloc: std.mem.Allocator) void {
        assert(lent.raster.between_shapes());
        lent.rooms.deinit(alloc);
        lent.raster.deinit(alloc);
        lent.* = undefined;
    }
};

/// The room a page's shapes and paths are made in (`path_room` and those beside it),
/// made once by whoever draws pages and lent to each page's painting.
pub const Rooms = struct {
    /// A shape's edges, one shape at a time (`Painter.shape`).
    edges: []raster.Edge,
    /// The path a page builds.
    path: path_mod.Path,
    /// The path a glyph is traced into, apart from the page's.
    glyph_path: path_mod.Path,

    /// The memory it takes.
    pub const bytes: u64 = @as(u64, page_work.shape_edges_max) * @sizeOf(raster.Edge) +
        path_room.bytes() + glyph_path_room.bytes();

    /// Rooms made in `alloc`, which keeps them as long as pages are drawn with them:
    /// freed with it, or by `deinit`.
    pub fn init(alloc: std.mem.Allocator) error{OutOfMemory}!Rooms {
        const edges = try memory.untouched_in(alloc, raster.Edge, page_work.shape_edges_max);
        errdefer alloc.free(edges);
        var path: path_mod.Path = try .init(alloc, path_room);
        errdefer path.deinit(alloc);
        const glyph_path: path_mod.Path = try .init(alloc, glyph_path_room);
        assert(path.points.capacity == path_room.points);
        assert(glyph_path.points.capacity == glyph_path_room.points);
        return .{ .edges = edges, .path = path, .glyph_path = glyph_path };
    }

    /// Lets go of the rooms, made in `alloc` by `init`.
    pub fn deinit(rooms: *Rooms, alloc: std.mem.Allocator) void {
        assert(rooms.edges.len == page_work.shape_edges_max);
        alloc.free(rooms.edges);
        rooms.path.deinit(alloc);
        rooms.glyph_path.deinit(alloc);
        rooms.* = undefined;
    }
};

/// Everything one page's painting shares: what it's put on, the raster, rooms, memory and
/// budget lent, the path being built, the clips' masks, and text's clip.
pub const Painter = struct {
    /// The page painted, whose pixels every place painted is one of.
    page: Page,
    /// What its grays are put on: the page's own, or the layer of the transparency
    /// group or soft mask being drawn (transparency.zig), lent while it's drawn.
    surface: Surface,
    /// The raster lent by whoever draws: every cell nothing between shapes.
    raster: *raster.Raster,
    /// The page's own memory, emptied when the page is drawn: one allocator for all
    /// that lives as long as the page.
    work: std.mem.Allocator,
    /// Where the page's pictures are decoded (picture.zig), lent by whoever draws the
    /// page: the screen's decoders, or a cover's own on the worker.
    decoders: workspace.Memory,
    /// The page's budget of work (gfx/work_budget.zig), lent by whoever draws the page.
    budget: *Budget,
    /// The shape every path, glyph and letter is made into, one at a time, its edges in
    /// the rooms lent.
    shape: raster.Shape,
    /// Each row's edges, counted for a shape of more than its room holds, in the page's
    /// memory: a few kilobytes.
    counts: raster.RowCounts,
    /// The page's path, in the rooms lent.
    path: *path_mod.Path,
    /// The path a glyph is traced into, in the rooms lent.
    glyph_path: *path_mod.Path,
    /// The clips' masks, lent by whoever draws the page: one for the page and every
    /// pattern cell drawn in it, so every cell clips in the memory of the deepest.
    masks: *Masks,
    /// Text set in a clipping mode (`Tr` 4 to 7) since `BT`: the pixels its glyphs
    /// cover, applied to the clip at `ET` (`text_clip_end`). Null while none is set.
    text_clip: ?raster.Box = null,
    /// The coverage of the glyphs gathered for text's clip, a byte a pixel of the page, made
    /// the first time text clips: all nothing between text objects.
    text_clip_bytes: []u8 = &.{},

    /// What a painter is made with, all lent by whoever draws the page (`init`).
    pub const Lent = struct {
        page: Page,
        raster: *raster.Raster,
        rooms: *Rooms,
        masks: *Masks,
        work: std.mem.Allocator,
        decoders: workspace.Memory,
        budget: *Budget,
    };

    /// Painting onto `lent.page`, with no state saved and the rooms' paths emptied of what a
    /// page before left built.
    pub fn init(lent: Lent) error{OutOfMemory}!Painter {
        const page = lent.page;
        assert(page.width > 0);
        assert(page.height > 0);
        assert(lent.masks.depth == 0);
        assert(lent.decoders.limit > 0);
        lent.rooms.path.clear();
        lent.rooms.glyph_path.clear();
        return .{
            .page = page,
            .surface = .of_page(page),
            .raster = lent.raster,
            .work = lent.work,
            .decoders = lent.decoders,
            .budget = lent.budget,
            .shape = .init(lent.rooms.edges, page.width, page.height, lent.budget),
            .counts = try .init(lent.work, page.height),
            .path = &lent.rooms.path,
            .glyph_path = &lent.rooms.glyph_path,
            .masks = lent.masks,
        };
    }

    /// A painter onto `page`, a pattern's cell's, in all `painter` was lent, its raster set to
    /// the cell's size, and building in `path`. `CellRun.end` sets the raster back.
    fn for_cell(
        painter: *const Painter,
        page: Page,
        path: *path_mod.Path,
    ) error{OutOfMemory}!Painter {
        assert(page.holds_rows());
        assert(painter.raster.between_shapes());
        painter.raster.resize(page.width, page.height);
        const edges = painter.shape.edges.allocatedSlice();
        return .{
            .page = page,
            .surface = .of_page(page),
            .raster = painter.raster,
            .work = painter.work,
            .decoders = painter.decoders,
            .budget = painter.budget,
            .shape = .init(edges, page.width, page.height, painter.budget),
            .counts = try .init(painter.work, page.height),
            .path = path,
            .glyph_path = painter.glyph_path,
            .masks = painter.masks,
        };
    }

    /// A run of a tiling pattern's cell (tile.zig `Tile.run_page`) being drawn, and the painter
    /// put back as it ends. Its own paints in `path`, so it's never moved till then.
    pub const CellRun = struct {
        tile: *tile.Tile,
        run: u32,
        under: Painter,
        path: path_mod.Path,
        saved_depth: u32,

        /// Run `run` of `of_tile`'s cell begun: `painter` paints into its page until `end`.
        pub fn begin(
            cell: *CellRun,
            painter: *Painter,
            of_tile: *tile.Tile,
            run: u32,
        ) error{OutOfMemory}!void {
            assert(!of_tile.made);
            assert(run < of_tile.plan.run_count());
            cell.* = .{
                .tile = of_tile,
                .run = run,
                .under = painter.*,
                .path = painter.path.rest(),
                .saved_depth = painter.masks.depth,
            };
            painter.* = try cell.under.for_cell(of_tile.run_page(run), &cell.path);
        }

        /// The run has ended: the painter it was begun from put back, and the cell's next run,
        /// or null with all of them drawn, its tile finished (tile.zig `Tile.finish`).
        pub fn end(cell: *const CellRun, painter: *Painter) ?u32 {
            assert(painter.raster.between_shapes());
            assert(painter.masks == cell.under.masks);
            assert(painter.masks.depth == cell.saved_depth);
            painter.counts.deinit(painter.work);
            painter.* = cell.under;
            painter.raster.resize(painter.page.width, painter.page.height);
            const next = cell.run + 1;
            if (next < cell.tile.plan.run_count()) return next;
            cell.tile.finish(painter.budget);
            return null;
        }
    };

    /// Fills the path by `rule` in `paint`'s fill, as `paint` lays it.
    pub fn fill(painter: *Painter, rule: raster.Rule, paint: *const Paint) void {
        assert(!(paint.fill_alpha < 0));
        var sink: Sink = .of(painter.surface, paint.fill, paint.fill_alpha, paint);
        const area = sink.area_work();
        painter.draw_path(painter.path, .fill, rule, area, &sink);
        assert(painter.raster.between_shapes());
    }

    /// Strokes `path`, the page's path or a glyph's (text_draw.zig), in `style`, in
    /// `paint`'s stroke, as `paint` lays it.
    pub fn stroke(
        painter: *Painter,
        path: *const path_mod.Path,
        style: path_mod.Stroke,
        paint: *const Paint,
    ) void {
        assert(style.width > 0);
        assert(path == painter.path or path == painter.glyph_path);
        var sink: Sink = .of(painter.surface, paint.stroke, paint.stroke_alpha, paint);
        const outline: Outline = .{ .stroke = style };
        const area = sink.area_work();
        painter.draw_path(path, outline, .nonzero, area, &sink);
        assert(painter.raster.between_shapes());
    }

    /// `sh` (8.7.4.2): the shading painted over each pixel of `paint`'s clip it reaches,
    /// where it paints, as `paint` lays its fill.
    pub fn paint_shading(
        painter: *Painter,
        shaded: *const shading.Shaded,
        paint: *const Paint,
    ) void {
        assert(!(paint.fill_alpha < 0));
        const ink: Ink = .{ .shaded = shaded.* };
        var sink: Sink = .of(painter.surface, ink, paint.fill_alpha, paint);
        const box = sink.box;
        if (box.x0 == box.x1) return;
        for (box.y0..box.y1) |y| sink.run(box.x0, box.x1, @intCast(y), 1);
        assert(box.x1 <= painter.page.width);
    }

    /// `path` made a shape as `outline` and drawn by `rule` into `sink`, as far as the page's
    /// budget goes, in windows with more edges than a shape holds: nothing for one over its room.
    fn draw_path(
        painter: *Painter,
        path: *const path_mod.Path,
        outline: Outline,
        rule: raster.Rule,
        area: raster.AreaWork,
        sink: anytype,
    ) void {
        assert(painter.raster.between_shapes());
        if (path.over) return;
        const shape = &painter.shape;
        shape.begin(shape.whole(), .each_edge);
        shaped(path, outline, shape);
        const over = shape.over orelse return painter.raster.draw(shape, rule, area, sink);
        switch (over) {
            .work_spent => {},
            .edges_full => _ = painter.draw_windows(path, outline, rule, area, sink),
        }
    }

    /// `path`, more edges than a shape holds, drawn in windows of rows chosen by a count of
    /// the edges on each: whether the page's budget let all of it be drawn.
    fn draw_windows(
        painter: *Painter,
        path: *const path_mod.Path,
        outline: Outline,
        rule: raster.Rule,
        area: raster.AreaWork,
        sink: anytype,
    ) bool {
        const shape = &painter.shape;
        assert(shape.edges.capacity == page_work.shape_edges_max);
        shape.begin_count(&painter.counts);
        shaped(path, outline, shape);
        if (shape.over) |over| {
            assert(over == .work_spent);
            return false;
        }
        painter.counts.sum();
        var top: u32 = 0;
        for (0..painter.page.height + 1) |_| {
            const band_rows = painter.raster.band_rows;
            const window =
                page_work.window_from(&painter.counts, top, band_rows) orelse return true;
            if (window.edges <= page_work.shape_edges_max) {
                shape.begin(window.rows, .each_edge);
                shaped(path, outline, shape);
                if (shape.over) |over| assert(over == .work_spent);
                painter.raster.draw(shape, rule, area, sink);
                if (shape.over != null) return false;
            } else {
                if (!painter.draw_batched(path, outline, window, rule, area, sink)) return false;
            }
            top = window.rows.bottom;
        } else unreachable;
    }

    /// Rows of `path`, a band's, the first reached by more edges than a shape holds, drawn as
    /// one shape made batch by batch: whether the page's budget let them be.
    fn draw_batched(
        painter: *Painter,
        path: *const path_mod.Path,
        outline: Outline,
        window: page_work.Window,
        rule: raster.Rule,
        area: raster.AreaWork,
        sink: anytype,
    ) bool {
        assert(window.edges > page_work.shape_edges_max);
        assert(window.rows.bottom - window.rows.top <= painter.raster.band_rows);
        const shape = &painter.shape;
        const batches: u32 = @intCast(window.edges / page_work.shape_edges_max + 1);
        painter.raster.batch_begin(window.rows);
        var skip: u64 = 0;
        for (0..batches) |_| {
            shape.begin_batch(window.rows, skip);
            shaped(path, outline, shape);
            if (shape.over == .work_spent) {
                painter.raster.batch_drop();
                return false;
            }
            if (!painter.raster.batch_add(shape)) return false;
            if (shape.over == null) {
                painter.raster.batch_read(shape, rule, area, sink);
                return true;
            }
            skip += shape.edges.items.len;
        } else unreachable;
    }

    /// Whether whole pixels `box` (the least x and y, and one past the most) reach what's
    /// drawn, the page or a pattern's cell: a shape off it has no pixel there.
    pub fn reaches(painter: *const Painter, box: [4]i32) bool {
        assert(box[0] <= box[2]);
        assert(box[1] <= box[3]);
        const shape = &painter.shape;
        if (box[2] <= 0 or box[3] <= 0) return false;
        if (box[0] >= shape.width or box[1] >= shape.height) return false;
        return true;
    }

    /// The glyph traced into `glyph_path` as the shape to draw a letter from, all of it made
    /// whatever the page's budget has left.
    pub fn letter_made(painter: *Painter) Letter {
        if (painter.glyph_path.over) return .too_many;
        if (painter.budget.left == 0) return .spent;
        const shape = &painter.shape;
        shape.begin(shape.whole(), .as_whole);
        path_mod.fill(painter.glyph_path, shape);
        if (shape.over) |over| {
            assert(over == .edges_full);
            return .too_many;
        }
        return .{ .made = shape };
    }

    /// What making a letter gave: its shape; nothing, the page's budget spent; or more lines
    /// or edges than there's room for, a damaged or huge glyph's, to be filled where it's set.
    pub const Letter = union(enum) { made: *raster.Shape, spent, too_many };

    /// Paints the glyph traced into `glyph_path` as text in `paint`'s fill.
    pub fn paint_glyph(painter: *Painter, paint: *const Paint) void {
        assert(painter.raster.between_shapes());
        var sink: TextSink = .of(painter.surface, paint);
        const area = sink.sink.area_work();
        painter.draw_path(painter.glyph_path, .fill, .nonzero, area, &sink);
        assert(painter.raster.between_shapes());
    }

    /// The work each pixel of a kept letter takes as text in `paint`'s fill: laid plainly, one
    /// covered whole; composited, one covered in part, as most are.
    pub fn letter_work(painter: *const Painter, paint: *const Paint) u32 {
        const sink: TextSink = .of(painter.surface, paint);
        const area = sink.sink.area_work();
        return if (sink.sink.laying.plain) area.whole else area.part;
    }

    /// Paints a kept letter's coverage as text in `paint`'s fill, its top left corner
    /// at `x`, `y`.
    pub fn paint_letter(
        painter: *Painter,
        paint: *const Paint,
        coverage: letters.Coverage,
        x: i32,
        y: i32,
    ) void {
        assert(coverage.bytes.len == coverage.width * coverage.height);
        assert(coverage.bytes.len <= letters.letter_bytes_max);
        var sink: TextSink = .of(painter.surface, paint);
        const plain = sink.sink.solid != null and sink.sink.laying.plain;
        if (!plain) return sink.letter(coverage, x, y);
        sink.letter_solid(coverage, x, y);
    }

    /// Text set in a clipping mode begins gathering its glyphs for the clip, when it
    /// hasn't since `BT`: the gathered coverage's memory made the first time on a page.
    pub fn text_clip_begin(painter: *Painter) error{OutOfMemory}!void {
        if (painter.text_clip != null) return;
        const size = painter.page.width * painter.page.height;
        if (painter.text_clip_bytes.len == 0) {
            painter.text_clip_bytes = try painter.work.alloc(u8, size);
            @memset(painter.text_clip_bytes, 0);
        }
        assert(painter.text_clip_bytes.len == size);
        const box_unreached: raster.Box = .{
            .x0 = painter.page.width,
            .y0 = painter.page.height,
            .x1 = 0,
            .y1 = 0,
        };
        painter.text_clip = box_unreached;
    }

    /// The glyph traced into `glyph_path` added to text's clip.
    pub fn clip_glyph(painter: *Painter) void {
        assert(painter.text_clip != null);
        var sink: TextClipSink = .{ .painter = painter };
        painter.draw_path(painter.glyph_path, .fill, .nonzero, .blended, &sink);
        assert(painter.raster.between_shapes());
    }

    /// A kept letter's coverage, its top left corner at `x`, `y`, added to text's clip:
    /// what falls off the page is left off.
    pub fn clip_letter(painter: *Painter, coverage: letters.Coverage, x: i32, y: i32) void {
        assert(painter.text_clip != null);
        assert(coverage.bytes.len == coverage.width * coverage.height);
        var sink: TextClipSink = .{ .painter = painter };
        const rows = span_in(y, coverage.height, 0, painter.page.height);
        const columns = span_in(x, coverage.width, 0, painter.page.width);
        for (rows[0]..rows[1]) |row| {
            const line = coverage.bytes[row * coverage.width ..][0..coverage.width];
            const on_y: u32 = @intCast(y + @as(i32, @intCast(row)));
            for (columns[0]..columns[1]) |column| {
                if (line[column] == 0) continue;
                const on_x: u32 = @intCast(x + @as(i32, @intCast(column)));
                sink.byte(on_x, on_y, line[column]);
            }
        }
    }

    /// The text object ended (`ET`): the clip `within` narrowed to the union of the glyphs set
    /// in a clipping mode since it began, or as it was with none, or no budget left for it.
    pub fn text_clip_end(painter: *Painter, within: Clip) error{OutOfMemory}!Clip {
        const reach = painter.text_clip orelse return within;
        painter.text_clip = null;
        const width = painter.page.width;
        const gathered = painter.text_clip_bytes;
        defer for (reach.y0..@max(reach.y0, reach.y1)) |y| {
            @memset(gathered[y * width ..][reach.x0..@max(reach.x0, reach.x1)], 0);
        };
        var clip = narrowed(within, if (reach.x0 < reach.x1) reach else box_empty);
        const box = clip.box();
        const size = (box.x1 - box.x0) * (box.y1 - box.y0);
        if (size == 0) return clip;
        if (!painter.budget.spend(size * raster.blended_work)) return within;
        const bytes = try painter.masks.take(painter.work, size);
        const mask_width = box.x1 - box.x0;
        for (box.y0..box.y1) |y| {
            for (box.x0..box.x1) |x| {
                const at = (y - box.y0) * mask_width + (x - box.x0);
                const covered = @as(f32, @floatFromInt(gathered[y * width + x])) / byte_full;
                const kept = covered * within.coverage(@intCast(x), @intCast(y));
                bytes[at] = @intCast(raster.round_whole(kept * byte_full));
            }
        }
        painter.masks.keep(bytes, within.mask);
        clip.mask = .{ .bytes = bytes, .x0 = box.x0, .y0 = box.y0, .width = mask_width };
        return clip;
    }

    /// The clip `within` narrowed by the path: to a rectangle of whole pixels, or a mask of its
    /// coverage; as it was for a path over its room, or no budget left for it.
    pub fn clip_to(painter: *Painter, within: Clip, rule: raster.Rule) error{OutOfMemory}!Clip {
        assert(within.x0 <= within.x1);
        assert(within.y0 <= within.y1);
        if (painter.path.over) return within;
        if (painter.path.rectangle_only()) |rectangle| {
            const low: [2]f32 = .{ rectangle.x0, rectangle.y0 };
            const high: [2]f32 = .{ rectangle.x1, rectangle.y1 };
            const page = painter.page;
            return narrowed(within, raster.nearest_box(low, high, page.width, page.height));
        }
        const shape = &painter.shape;
        shape.begin(shape.whole(), .each_edge);
        path_mod.fill(painter.path, shape);
        const reach: raster.Box = if (shape.over) |over| switch (over) {
            .work_spent => return within,
            .edges_full => within.box(),
        } else shape.reach() orelse box_empty;
        var clip = narrowed(within, reach);
        const box = clip.box();
        const size = (box.x1 - box.x0) * (box.y1 - box.y0);
        if (size == 0) return clip;
        const bytes = try painter.masks.take(painter.work, size);
        @memset(bytes, 0);
        var sink: MaskSink = .{ .mask = bytes, .box = box, .within = within };
        const area: raster.AreaWork = if (within.mask == null) .stored else .blended;
        const drawn = if (shape.over == null) drawn: {
            painter.raster.draw(shape, rule, area, &sink);
            break :drawn shape.over == null;
        } else painter.draw_windows(painter.path, .fill, rule, area, &sink);
        assert(painter.raster.between_shapes());
        if (!drawn) return within;
        painter.masks.keep(bytes, within.mask);
        clip.mask = .{ .bytes = bytes, .x0 = box.x0, .y0 = box.y0, .width = box.x1 - box.x0 };
        return clip;
    }
};

/// `path` made into `shape` as `outline` says.
fn shaped(path: *const path_mod.Path, outline: Outline, shape: *raster.Shape) void {
    assert(shape.over == null);
    switch (outline) {
        .fill => path_mod.fill(path, shape),
        .stroke => |style| path_mod.stroke(path, style, shape),
    }
    assert(shape.edges.items.len <= page_work.shape_edges_max);
}

/// Where something `size` long placed at `at` lies between `low` and `high`, as offsets
/// into it: from the first between them to one past the last.
fn span_in(at: i32, size: u32, low: u32, high: u32) [2]u32 {
    assert(low <= high);
    const from: u32 = @intCast(std.math.clamp(@as(i64, low) - at, 0, size));
    const to: u32 = @intCast(std.math.clamp(@as(i64, high) - at, from, size));
    assert(from <= to);
    assert(to <= size);
    return .{ from, to };
}

/// Clip `within` narrowed to `box`, to nothing where they don't meet.
fn narrowed(within: Clip, box: raster.Box) Clip {
    const both = within.box().intersection(box);
    var clip = within;
    clip.x0 = both.x0;
    clip.y0 = both.y0;
    clip.x1 = both.x1;
    clip.y1 = both.y1;
    assert(clip.x0 >= within.x0);
    assert(clip.y0 >= within.y0);
    return clip;
}

/// Gathers glyphs' coverage for text's clip (`Painter.text_clip`): each pixel the most
/// any glyph covers it, their union, and the pixels they reach.
const TextClipSink = struct {
    painter: *Painter,

    /// The page's pixels.
    pub fn bounds(sink: *const TextClipSink) raster.Box {
        const page = sink.painter.page;
        return .{ .x0 = 0, .y0 = 0, .x1 = page.width, .y1 = page.height };
    }

    pub fn run(sink: *TextClipSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(coverage <= 1);
        const covered: u8 = @intCast(raster.round_whole(coverage * byte_full));
        if (covered == 0) return;
        for (x0..x1) |x| sink.byte(@intCast(x), y, covered);
    }

    /// Pixel `x`, `y` covered `covered` of 255 by a glyph.
    fn byte(sink: *TextClipSink, x: u32, y: u32, covered: u8) void {
        const painter = sink.painter;
        assert(x < painter.page.width);
        assert(y < painter.page.height);
        const at = &painter.text_clip_bytes[y * painter.page.width + x];
        at.* = @max(at.*, covered);
        const reach = &painter.text_clip.?;
        reach.* = .{
            .x0 = @min(reach.x0, x),
            .y0 = @min(reach.y0, y),
            .x1 = @max(reach.x1, x + 1),
            .y1 = @max(reach.y1, y + 1),
        };
    }
};

/// Writes a clip's mask over the pixels of its rectangle, `box`, inside the clip it narrows:
/// coverage a damaged path leaves past the rectangle is never asked for (`bounds`).
const MaskSink = struct {
    mask: []u8,
    box: raster.Box,
    within: Clip,

    /// The pixels its runs lie in: the clip's rectangle.
    pub fn bounds(sink: *const MaskSink) raster.Box {
        return sink.box;
    }

    pub fn run(sink: *MaskSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(coverage <= 1);
        const box = sink.box;
        const at = (y - box.y0) * (box.x1 - box.x0) + (x0 - box.x0);
        const line = sink.mask[at..][0 .. x1 - x0];
        const whole: u8 = @intCast(raster.round_whole(coverage * byte_full));
        const within = sink.within.mask orelse return @memset(line, whole);
        for (line, within.row(x0, x1, y)) |*byte, outer| {
            const share = @as(f32, @floatFromInt(outer)) / byte_full;
            byte.* = @intCast(raster.round_whole(coverage * share * byte_full));
        }
    }
};

test "a run laid at once is each of its pixels laid alone, to the bit" {
    var prng = std.Random.DefaultPrng.init(0x72756e);
    const random = prng.random();
    const width = 64;
    var bytes: [width]u8 = undefined;
    for (&bytes) |*byte| byte.* = switch (random.uintLessThan(u8, 3)) {
        0 => 0,
        1 => byte_full,
        else => random.int(u8),
    };
    const mask: Mask = .{ .bytes = &bytes, .x0 = 0, .y0 = 0, .width = width };
    for ([_]?Mask{ null, mask }) |clip_mask| {
        const clip: Clip = .{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = 1, .mask = clip_mask };
        for ([_]f32{ 1, 0.4 }) |alpha| for ([_]f32{ 1, 0.3 }) |covered| {
            var drawn: [2][width]u8 = undefined;
            for (&drawn[0], 0..) |*pixel, x| pixel.* = @intCast(x * 4);
            drawn[1] = drawn[0];
            var layings: [2]Laying = undefined;
            for (&layings, &drawn) |*laying, *pixels| {
                const page: Page = .{ .buf = pixels, .width = width, .height = 1, .stride = width };
                laying.* = .of(.of_page(page), alpha, &.{ .clip = clip });
            }
            layings[0].put_run(3, width - 5, 0, covered, 0x20);
            for (3..width - 5) |x| layings[1].put(@intCast(x), 0, covered, 0x20);
            try std.testing.expectEqualSlices(u8, &drawn[1], &drawn[0]);
        };
        var narrowed_mask: [width]u8 = @splat(0);
        var sink: MaskSink = .{ .mask = &narrowed_mask, .box = clip.box(), .within = clip };
        sink.run(3, width - 5, 0, 0.7);
        for (narrowed_mask, 0..) |byte, x| {
            const inside = x >= 3 and x < width - 5;
            const kept = if (inside) 0.7 * clip.coverage(@intCast(x), 0) else 0;
            try std.testing.expectEqual(raster.round_whole(kept * byte_full), byte);
        }
    }
}

test "text's contrast leaves paper and ink alone, drops faint edges and fills near-solid ones" {
    try std.testing.expectEqual(@as(f32, 0), text_ink(0));
    try std.testing.expectEqual(@as(f32, 1), text_ink(1));
    try std.testing.expectEqual(@as(f32, 0), text_ink(text_ink_from));
    try std.testing.expectEqual(@as(f32, 1), text_ink(text_ink_full));
    const middle = (text_ink_from + text_ink_full) / 2;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), text_ink(middle), 1e-6);
    try std.testing.expectEqual(@as(u8, 0), text_gray(0));
    try std.testing.expectEqual(@as(u8, 255), text_gray(255));
    try std.testing.expect(text_gray(128) < 128);
    for (0..256) |gray| try std.testing.expect(text_gray(@intCast(gray)) <= gray);
    for (letter_ink, 0..) |ink, byte| {
        const coverage = @as(f32, @floatFromInt(byte)) / raster.coverage_full;
        const want: u32 = @bitCast(text_ink(coverage));
        try std.testing.expectEqual(want, @as(u32, @bitCast(ink)));
    }
}

test "a mask made since the last save is let go of as the clip narrows or a save is put back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const work = arena.allocator();
    var masks: Masks = .{};
    const whole: Clip = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 100 };
    const first = try masks.take(work, 100);
    masks.keep(first, whole.mask);
    const page_clip: Clip = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10, .mask = .{
        .bytes = first,
        .x0 = 0,
        .y0 = 0,
        .width = 10,
    } };
    masks.save();
    const second = try masks.take(work, 100);
    try std.testing.expect(second.ptr != first.ptr);
    masks.keep(second, page_clip.mask);
    try std.testing.expect(masks.piece_of(first.ptr).?.held != null);
    masks.restore();
    try std.testing.expect(masks.piece_of(second.ptr).?.held == null);
    const third = try masks.take(work, 50);
    try std.testing.expectEqual(second.ptr, third.ptr);
    masks.keep(third, page_clip.mask);
    try std.testing.expect(masks.piece_of(first.ptr).?.held == null);
    try std.testing.expectEqual(@as(usize, 2), masks.pieces.items.len);
}

/// Paths damaged files clip by, in device pixels, as fuzzing found them: edges so far past
/// any page that floats are too coarse to sum the coverage they give.
const damaged_clips = [_][]const raster.Point{
    &.{
        .{ .x = 945.80743, .y = 951.96344 },  .{ .x = 579.99713, .y = 1055.44 },
        .{ .x = 895.13556, .y = 989.77856 },  .{ .x = 77495840.0, .y = -153.65112 },
        .{ .x = 580.82153, .y = -154.35474 },
    },
    &.{
        .{ .x = 77633765000.0, .y = -11484.349 },
        .{ .x = 688.34296, .y = 848.8106 },
        .{ .x = 620320750000000000.0, .y = -17324722000000.0 },
        .{ .x = 726501760.0, .y = -8686.08 },
        .{ .x = 670.25757, .y = -215542980.0 },
        .{ .x = 773.03033, .y = -5912.4546 },
        .{ .x = 19454652.0, .y = -665127100000000000000000000.0 },
        .{ .x = 16698812.0, .y = -8077426.5 },
        .{ .x = 25.409101, .y = -346523.44 },
        .{ .x = 47601927000000000000000.0, .y = -67964420.0 },
        .{ .x = 525.1667, .y = -929210900000000000000000000000000.0 },
        .{ .x = 4483160600.0, .y = -7998.885 },
        .{ .x = 1042038700.0, .y = -90.68176 },
        .{ .x = 74628920000000000000000.0, .y = -1407030700000000000.0 },
        .{ .x = 1051218560.0, .y = -57330664.0 },
        .{ .x = 167827.06, .y = -8191054700000.0 },
        .{ .x = 610346.3, .y = 1593.9849 },
        .{ .x = 676343750000000000000000000.0, .y = -1335268400000000.0 },
        .{ .x = 683.3321, .y = -1072977900000000000.0 },
        .{ .x = 16878644000000000000000000000000000.0, .y = -6936251.0 },
    },
};

test "a clip's mask holds what its rectangle holds, however far a damaged path reaches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const work = arena.allocator();
    const width: comptime_int = comptime device.screen(device.target).width_px;
    const height: comptime_int = comptime device.screen(device.target).height_px;
    const pixels = try work.alloc(u8, width * height);
    const page: Page = .{ .buf = pixels, .width = width, .height = height, .stride = width };
    var shape_raster = try raster.Raster.init(work, width, letters.letter_side_max);
    shape_raster.resize(width, height);
    const rooms = try work.create(Rooms);
    rooms.* = try .init(work);
    for (damaged_clips) |points| {
        @memset(pixels, byte_full);
        var budget: Budget = .{ .left = page_work.page_work_max };
        var masks: Masks = .{};
        var painter: Painter = try .init(.{
            .page = page,
            .raster = &shape_raster,
            .rooms = rooms,
            .masks = &masks,
            .work = work,
            .decoders = .{ .parent = work, .limit = workspace.bytes_max },
            .budget = &budget,
        });
        painter.path.move_to(points[0]);
        for (points[1..]) |point| painter.path.line_to(point);
        painter.path.close();
        const whole: Clip = .{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = height };
        const clip = try painter.clip_to(whole, .nonzero);
        painter.path.clear();
        painter.path.rectangle(.{
            .{ .x = 0, .y = 0 },          .{ .x = width, .y = 0 },
            .{ .x = width, .y = height }, .{ .x = 0, .y = height },
        });
        painter.fill(.nonzero, &.{ .clip = clip });
        for (0..height) |y| {
            for (0..clip.x0) |x| try std.testing.expectEqual(byte_full, pixels[y * width + x]);
        }
    }
}

test "each blend mode mixes two grays as its formula does, hue and the like giving the source" {
    const Case = struct { blend: Blend, backdrop: f32, source: f32, mixed: f32 };
    const cases = [_]Case{
        .{ .blend = .normal, .backdrop = 0.2, .source = 0.6, .mixed = 0.6 },
        .{ .blend = .multiply, .backdrop = 0.5, .source = 0.5, .mixed = 0.25 },
        .{ .blend = .screen, .backdrop = 0.5, .source = 0.5, .mixed = 0.75 },
        .{ .blend = .overlay, .backdrop = 0.25, .source = 0.8, .mixed = 0.4 },
        .{ .blend = .darken, .backdrop = 0.3, .source = 0.7, .mixed = 0.3 },
        .{ .blend = .lighten, .backdrop = 0.3, .source = 0.7, .mixed = 0.7 },
        .{ .blend = .color_dodge, .backdrop = 0.25, .source = 0.5, .mixed = 0.5 },
        .{ .blend = .color_dodge, .backdrop = 0, .source = 1, .mixed = 0 },
        .{ .blend = .color_burn, .backdrop = 0.75, .source = 0.5, .mixed = 0.5 },
        .{ .blend = .color_burn, .backdrop = 1, .source = 0, .mixed = 1 },
        .{ .blend = .hard_light, .backdrop = 0.8, .source = 0.25, .mixed = 0.4 },
        .{ .blend = .soft_light, .backdrop = 0.25, .source = 1, .mixed = 0.5 },
        .{ .blend = .soft_light, .backdrop = 0.5, .source = 0, .mixed = 0.25 },
        .{ .blend = .difference, .backdrop = 0.2, .source = 0.7, .mixed = 0.5 },
        .{ .blend = .exclusion, .backdrop = 0.5, .source = 0.5, .mixed = 0.5 },
        .{ .blend = .hue, .backdrop = 0.2, .source = 0.6, .mixed = 0.6 },
        .{ .blend = .saturation, .backdrop = 0.2, .source = 0.6, .mixed = 0.6 },
        .{ .blend = .color, .backdrop = 0.2, .source = 0.6, .mixed = 0.6 },
        .{ .blend = .luminosity, .backdrop = 0.2, .source = 0.6, .mixed = 0.6 },
    };
    for (cases) |case| {
        const mixed = case.blend.of(case.backdrop, case.source);
        try std.testing.expectApproxEqAbs(case.mixed, mixed, 1e-6);
    }
    try std.testing.expectEqual(@as(?Blend, .multiply), Blend.named("Multiply"));
    try std.testing.expectEqual(@as(?Blend, .normal), Blend.named("Compatible"));
    try std.testing.expectEqual(@as(?Blend, null), Blend.named("multiply"));
}

test "a page cut from a wider one is painted clear to its last pixel" {
    const width = 3;
    const height = 2;
    const stride = 5;
    var grays: [stride * (height - 1) + width]u8 = @splat(byte_full);
    var alphas: [stride * height]u8 = undefined;
    const page: Page = .{ .buf = &grays, .width = width, .height = height, .stride = stride };
    var surface: Surface = .of_clear_page(page, &alphas);
    surface.composite(width - 1, height - 1, 1, 0, .difference);
    try std.testing.expectEqual(@as(u8, 0), grays[grays.len - 1]);
    try std.testing.expectEqual(byte_full, alphas[grays.len - 1]);
    try std.testing.expectEqual(@as(u8, 0), alphas[0]);
}

test "opaque pixels set at once are what each laid by itself is, their alphas too" {
    const width = 4;
    const given = [width]u8{ 0, 90, 200, byte_full };
    var once_grays: [width]u8 = @splat(120);
    var once_alphas: [width]u8 = undefined;
    var each_grays = once_grays;
    var each_alphas: [width]u8 = undefined;
    const once_page: Page = .{ .buf = &once_grays, .width = width, .height = 1, .stride = width };
    const each_page: Page = .{ .buf = &each_grays, .width = width, .height = 1, .stride = width };
    var once: Surface = .of_clear_page(once_page, &once_alphas);
    var each: Surface = .of_clear_page(each_page, &each_alphas);
    once.set_grays(0, 0, given[0..2]);
    once.set_run(2, 3, 0, given[2]);
    for (given[0..3], 0..) |gray, x| each.composite(@intCast(x), 0, 1, gray, .normal);
    try std.testing.expectEqual(each_grays, once_grays);
    try std.testing.expectEqual(each_alphas, once_alphas);
    try std.testing.expectEqual([width]u8{ byte_full, byte_full, byte_full, 0 }, once_alphas);
}

test "a blend mode tells bare paper from white where its formula does" {
    const steps = 16;
    for (std.enums.values(Blend)) |blend| {
        var most: f32 = 0;
        for (0..steps + 1) |alpha_step| {
            const alpha = @as(f32, @floatFromInt(alpha_step)) / steps;
            for (0..steps + 1) |backdrop_step| {
                const backdrop = @as(f32, @floatFromInt(backdrop_step)) / steps;
                for (0..steps + 1) |source_step| {
                    const source = @as(f32, @floatFromInt(source_step)) / steps;
                    const clear = (1 - alpha) * source + alpha * blend.of(backdrop, source);
                    const over_white = 1 - alpha + alpha * backdrop;
                    most = @max(most, @abs(clear - blend.of(over_white, source)));
                }
            }
        }
        try std.testing.expectEqual(blend.tells_paper(), most > 1e-5);
    }
}

test "a layer's pixel laid by a blend mode blends with the layer's own colour, by its alpha" {
    var grays = [_]u8{ 255, 64 };
    var alphas = [_]u8{ 0, 255 };
    var surface: Surface = .{
        .grays = &grays,
        .alphas = &alphas,
        .box = .{ .x0 = 10, .y0 = 20, .x1 = 12, .y1 = 21 },
        .stride = 2,
    };
    surface.composite(10, 20, 1, 128, .multiply);
    surface.composite(11, 20, 1, 128, .multiply);
    try std.testing.expectEqual(@as(u8, 128), grays[0]);
    try std.testing.expectEqual(@as(u8, 32), grays[1]);
    try std.testing.expectEqual([_]u8{ 255, 255 }, alphas);
}
