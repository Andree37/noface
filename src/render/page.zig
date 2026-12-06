//! A PDF page drawn in grays (ISO 32000-1, 8): its content walked with the graphics
//! state (pdf/walk.zig, as its text is read), paths filled and stroked through the
//! raster, clipped by rectangles or masks, colours of any space taken as the gray an
//! e-ink panel shows, and pictures sampled through their transform. Text is drawn by
//! text_draw.zig; what this can't draw yet is passed over, never a crash.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_content = @import("../pdf/content.zig");
const pdf_object = @import("../pdf/object.zig");
const text_state = @import("../pdf/text_state.zig");
const walk = @import("../pdf/walk.zig");
const text_draw = @import("text_draw.zig");
const letters = @import("letters.zig");
const Page = @import("../gfx/page.zig").Page;
const raster = @import("raster.zig");
const path_mod = @import("path.zig");
const color = @import("color.zig");
const picture = @import("picture.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;
pub const Matrix = @import("../pdf/matrix.zig").Matrix;
pub const Raster = raster.Raster;
pub const Fonts = text_draw.Fonts;
const Point = raster.Point;

pub const Error = pdf_document.Error;

/// The rows of the band a raster made to draw a reader's pages holds (raster.zig): as
/// tall as the largest letter kept (letters.zig), drawn at the raster's top, so each
/// is filled in one band. A page's taller shapes are filled in more bands, each pixel
/// the same as in one band of the whole screen, which took several times the memory.
pub const raster_rows: u32 = letters.letter_side_max;

/// Where drawing is allowed: a rectangle of pixels, and a mask over it when the clip
/// isn't one.
pub const Clip = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    mask: ?Mask = null, // When the clip is a shape: its coverage, the rectangle within it

    pub fn coverage(c: Clip, x: u32, y: u32) f32 {
        if (x < c.x0 or x >= c.x1 or y < c.y0 or y >= c.y1) return 0;
        const m = c.mask orelse return 1;
        return @as(f32, @floatFromInt(m.at(x, y))) / 255;
    }
};

/// A clip's coverage over the pixels its shape reached, a byte a pixel: none past them.
pub const Mask = struct {
    bytes: []const u8,
    x0: u32,
    y0: u32,
    width: u32,

    fn at(m: Mask, x: u32, y: u32) u8 {
        assert(x >= m.x0);
        assert(y >= m.y0);
        assert(x - m.x0 < m.width);
        return m.bytes[(y - m.y0) * m.width + (x - m.x0)];
    }
};

/// The graphics state as a page is drawn: the walk's (pdf/walk.zig), in fonts that keep
/// their glyphs' outlines as they're first drawn, and how it paints.
pub const State = walk.Graphics(text_draw.Font, Paint);

/// The part of the graphics state only the drawing reads: colours, lines and the clip.
pub const Paint = struct {
    fill: u8 = 0, // Gray: 0 black, 255 white
    stroke: u8 = 0,
    fill_alpha: f32 = 1,
    stroke_alpha: f32 = 1,
    fill_space: color.Space = .gray,
    stroke_space: color.Space = .gray,
    line_width: f32 = 1,
    cap: path_mod.Cap = .butt,
    join: path_mod.Join = .miter,
    miter_limit: f32 = 10,
    dashes: [path_mod.dash_max]f32 = undefined,
    dash_count: u32 = 0,
    dash_phase: f32 = 0,
    clip: Clip,
};

/// Everything one page's drawing shares: the target, the raster, the path being built.
/// The walk's sink (pdf/walk.zig): it draws what the page's content does but place text.
pub const Painter = struct {
    doc: *Document,
    page: Page,
    /// The page's own drawing memory, emptied when the page is drawn.
    alloc: std.mem.Allocator,
    /// The raster lent by whoever draws: every cell nothing between shapes.
    r: *raster.Raster,
    path: path_mod.Path = .{},
    /// A clip asked for (`W`, `W*`) by the path being built, applied when it's painted.
    pending_clip: ?raster.Rule = null,
    /// The fonts lent by whoever draws, kept from page to page, and the path a glyph is
    /// traced into, apart from the page's.
    fonts: *text_draw.Fonts,
    glyph_path: path_mod.Path = .{},

    /// The font `named` gives, read the first time it's asked for and kept.
    pub fn font(pt: *Painter, named: Object) Error!?*text_draw.Font {
        return pt.fonts.get(pt.doc, pt.alloc, named);
    }

    /// A glyph placed, drawn in its font.
    pub fn glyph(pt: *Painter, gs: *const State, placed: text_state.Placed) Error!void {
        return text_draw.glyph(pt, gs, placed);
    }

    /// `Do`: true for a picture, drawn; false for anything else, a form the walk reads.
    pub fn xobject(pt: *Painter, gs: *State, resources: Dict, op: pdf_content.Op) Error!bool {
        return picture.draw_named(pt, gs, resources, op);
    }

    /// An operator the walk leaves to the drawing: an inline picture, path building and
    /// painting, colour and the line's state.
    pub fn operate(pt: *Painter, gs: *State, resources: Dict, op: pdf_content.Op) Error!void {
        // Matched by name until the drawing's dispatch switches on the operator
        const n = @tagName(op.operator);
        const o = op.operands;
        assert(n.len > 0);
        assert(pt.r.top == pt.r.height); // The raster is left empty after each shape
        if (op.inline_image) |img| {
            try picture.draw_inline(pt, gs, resources, img);
        } else if (try build(pt, gs, n, o)) {
            // A path built
        } else if (try painted(pt, gs, n)) {
            // A path painted
        } else if (try set_color(pt, gs, resources, n, o)) {
            // A colour set
        } else try line_state(pt, gs, resources, n, o);
    }

    /// Paints the glyph traced into `glyph_path` in the fill colour, with text's
    /// contrast, and leaves the path empty.
    pub fn paint_glyph(pt: *Painter, gs: *const State) void {
        const gray = text_gray(gs.paint.fill);
        var sink: Sink = .{
            .page = pt.page,
            .gray = gray,
            .alpha = gs.paint.fill_alpha,
            .clip = gs.paint.clip,
            .text = true,
        };
        pt.r.draw(pt.glyph_path.filled(), .nonzero, &sink);
        pt.glyph_path.clear();
        assert(pt.r.top == pt.r.height);
        assert(gray <= gs.paint.fill);
    }

    /// Paints a letter's coverage, drawn once and kept (letters.zig), as `paint_glyph`
    /// paints one just traced: through the same sink, its top left corner at `x`, `y`.
    /// What falls off the page is left off, as the raster leaves it.
    pub fn paint_letter(pt: *Painter, gs: *const State, c: letters.Coverage, x: i32, y: i32) void {
        assert(c.bytes.len == c.width * c.height);
        const gray = text_gray(gs.paint.fill);
        var sink: Sink = .{
            .page = pt.page,
            .gray = gray,
            .alpha = gs.paint.fill_alpha,
            .clip = gs.paint.clip,
            .text = true,
        };
        const page_w: i64 = pt.page.width;
        const page_h: i64 = pt.page.height;
        // The letter's columns and rows on the page, as offsets into it
        const col_from: u32 = @intCast(std.math.clamp(-@as(i64, x), 0, c.width));
        const col_to: u32 = @intCast(std.math.clamp(page_w - x, col_from, c.width));
        const row_from: u32 = @intCast(std.math.clamp(-@as(i64, y), 0, c.height));
        const row_to: u32 = @intCast(std.math.clamp(page_h - y, row_from, c.height));
        for (row_from..row_to) |row| {
            const line = c.bytes[row * c.width ..][0..c.width];
            const on_y: u32 = @intCast(y + @as(i32, @intCast(row)));
            var col = col_from;
            while (col < col_to) {
                var to = col + 1;
                while (to < col_to and line[to] == line[col]) to += 1;
                if (line[col] > 0) {
                    const covered = @as(f32, @floatFromInt(line[col])) / letters.coverage_full;
                    const on_x: u32 = @intCast(x + @as(i32, @intCast(col)));
                    sink.run(on_x, on_x + (to - col), on_y, covered);
                }
                col = to;
            }
        }
        assert(gray <= gs.paint.fill);
    }

    /// Paints `shape`'s coverage by `rule` in `gray`, `alpha` of it, inside `clip`.
    fn paint(
        pt: *Painter,
        shape: anytype,
        rule: raster.Rule,
        gray: u8,
        alpha: f32,
        clip: Clip,
    ) void {
        assert(pt.r.top == pt.r.height);
        var sink: Sink = .{ .page = pt.page, .gray = gray, .alpha = alpha, .clip = clip };
        pt.r.draw(shape, rule, &sink);
        assert(pt.r.top == pt.r.height);
    }
};

/// Text is drawn with more contrast than shapes and pictures: its ink stretched so ink
/// below `text_ink_from` goes to the paper and ink from `text_ink_full` up is solid.
/// On e-ink every gray that comes or goes blinks black as a page turns, and a book's
/// thin face drawn small is mostly gray edges, so fewer grays turn more quietly; the
/// letters come out darker and sharper too. Pictures and shapes keep their grays.
pub const text_ink_from: f32 = 1.0 / 8.0;
pub const text_ink_full: f32 = 5.0 / 8.0;

comptime {
    assert(0 < text_ink_from);
    assert(text_ink_from < text_ink_full);
    assert(text_ink_full < 1);
}

/// How much of a pixel text inks, from how much of it a glyph covers.
pub fn text_ink(coverage: f32) f32 {
    assert(coverage >= 0);
    assert(coverage <= 1);
    const stretched = (coverage - text_ink_from) / (text_ink_full - text_ink_from);
    return raster.least(raster.most(stretched, 0), 1);
}

/// Text's gray with text's contrast: its darkness stretched as its ink is. The stretch
/// is to make text darker: a light gray, which it would take lighter (to white, faint
/// enough), keeps its own darkness instead, so light text stays as light as it's set.
fn text_gray(gray: u8) u8 {
    const darkness = 1 - @as(f32, @floatFromInt(gray)) / 255;
    const inked = raster.most(text_ink(darkness), darkness);
    const shown: u8 = @intCast(raster.round_whole((1 - inked) * 255));
    assert(shown <= gray);
    return shown;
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
    try std.testing.expect(text_gray(128) < 128); // A gray text darker, not lighter
    // Light text, a pattern's stand-in gray among it, never lighter than it's set
    for (0..256) |g| try std.testing.expect(text_gray(@intCast(g)) <= g);
}

/// Puts coverage onto the page: each pixel moved toward the gray by how much is covered.
const Sink = struct {
    page: Page,
    gray: u8,
    alpha: f32,
    clip: Clip,
    text: bool = false, // A glyph's: its coverage given text's contrast (`text_ink`)

    /// Pixels `x0` to `x1` of row `y`, all `covered`: wholly covered, opaque and
    /// clipped by a rectangle alone, each takes the gray as it is, set at once.
    pub fn run(s: *Sink, x0: u32, x1: u32, y: u32, covered: f32) void {
        assert(x0 < x1);
        assert(x1 <= s.page.width);
        const coverage = if (s.text) text_ink(covered) else covered;
        if (!(coverage > 0)) return;
        const c = s.clip;
        if (coverage >= 1 and s.alpha >= 1 and c.mask == null) {
            if (y < c.y0 or y >= c.y1) return;
            const from = @max(x0, c.x0);
            const to = @min(x1, c.x1);
            if (from < to) @memset(s.page.buf[y * s.page.stride ..][from..to], s.gray);
            return;
        }
        for (x0..x1) |x| s.pixel(@intCast(x), y, coverage);
    }

    fn pixel(s: *Sink, x: u32, y: u32, coverage: f32) void {
        assert(x < s.page.width);
        assert(y < s.page.height);
        // Each share at most 1, as is their product
        const a = coverage * s.alpha * s.clip.coverage(x, y);
        if (!(a > 0)) return;
        assert(a <= 1);
        const at = y * s.page.stride + x;
        const dst: f32 = @floatFromInt(s.page.buf[at]);
        const src: f32 = @floatFromInt(s.gray);
        // Between the two grays, so not below 0
        s.page.buf[at] = @intCast(raster.round_whole(dst + (src - dst) * a));
    }
};

/// The pixels a shape covers, as the raster gives them: the box round its runs, null
/// for none.
const Covered = struct {
    box: ?raster.Box = null,

    pub fn run(s: *Covered, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(coverage > 0);
        const b = s.box orelse raster.Box{ .x0 = x0, .y0 = y, .x1 = x1, .y1 = y + 1 };
        s.box = .{
            .x0 = @min(b.x0, x0),
            .y0 = @min(b.y0, y),
            .x1 = @max(b.x1, x1),
            .y1 = @max(b.y1, y + 1),
        };
    }
};

/// Writes a mask's coverage: the clip being made, over the pixels its shape covers
/// inside the clip it narrows.
const MaskSink = struct {
    mask: []u8,
    box: raster.Box,
    within: Clip,

    pub fn run(s: *MaskSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(coverage <= 1);
        for (x0..x1) |x| {
            const kept = coverage * s.within.coverage(@intCast(x), y);
            if (!(kept > 0)) continue; // Outside the clip it narrows: left as none
            // Covered by the shape and inside that clip: inside the box
            assert(x >= s.box.x0);
            assert(x < s.box.x1);
            const at = (y - s.box.y0) * (s.box.x1 - s.box.x0) + (@as(u32, @intCast(x)) - s.box.x0);
            s.mask[at] = @intCast(raster.round_whole(kept * 255));
        }
    }
};

/// Draws page `page_index` of `doc` into `target`, the page's units turned into the
/// target's pixels by `device` (the reader's fit, zoom and rotation), on white. Text
/// is drawn in `fonts`, those not yet kept read into the page's memory, `alloc`.
/// Shapes are filled in `r`, which must hold a row of the target's width, and is left
/// empty again for the next draw. The page's characters are put in `collector`, when
/// given, by the walk `pdf_text.chars` reads them by: all of them once it returns,
/// some of them when it fails.
pub fn draw(
    doc: *Document,
    alloc: std.mem.Allocator,
    page_index: u32,
    target: Page,
    device: Matrix,
    fonts: *text_draw.Fonts,
    r: *raster.Raster,
    collector: ?*walk.Collector,
) Error!void {
    assert(page_index < doc.pages.len);
    assert(target.holds_rows());
    // What fonts this page reads but can't keep live in its memory, alone
    fonts.start_page();
    for (0..target.height) |y| @memset(target.buf[y * target.stride ..][0..target.width], 255);
    r.resize(target.width, target.height);
    // Every shape drawn whole, as `Raster.draw` draws them: empty for the next draw
    defer assert(r.top == r.height);
    var pt: Painter = .{
        .doc = doc,
        .page = target,
        .alloc = alloc,
        .r = r,
        .fonts = fonts,
    };
    const page = doc.pages[page_index];
    const whole: Clip = .{ .x0 = 0, .y0 = 0, .x1 = target.width, .y1 = target.height };
    const stream = try walk.page_contents(doc, alloc, page);
    const gs: State = .{ .ctm = device, .paint = .{ .clip = whole } };
    try walk.walk(doc, alloc, &pt, collector, stream, page.resources, gs);
}

fn set_color(
    pt: *Painter,
    gs: *State,
    resources: Dict,
    n: []const u8,
    o: []const Object,
) Error!bool {
    const p = &gs.paint;
    return color.set(
        pt.doc,
        pt.alloc,
        &p.fill,
        &p.stroke,
        &p.fill_space,
        &p.stroke_space,
        resources,
        n,
        o,
    );
}

/// The path operators (8.5.2): its points through the current transform.
fn build(pt: *Painter, gs: *const State, n: []const u8, o: []const Object) Error!bool {
    assert(n.len > 0);
    const m = gs.ctm;
    const a = pt.alloc;
    if (eq(n, "m") and o.len == 2) {
        try pt.path.move_to(a, point(m, o[0], o[1]));
    } else if (eq(n, "l") and o.len == 2) {
        try pt.path.line_to(a, point(m, o[0], o[1]));
    } else if (eq(n, "c") and o.len == 6) {
        try pt.path.curve_to(a, point(m, o[0], o[1]), point(m, o[2], o[3]), point(m, o[4], o[5]));
    } else if (eq(n, "v") and o.len == 4) {
        const from = pt.path.current orelse point(m, o[0], o[1]);
        try pt.path.curve_to(a, from, point(m, o[0], o[1]), point(m, o[2], o[3]));
    } else if (eq(n, "y") and o.len == 4) {
        const to = point(m, o[2], o[3]);
        try pt.path.curve_to(a, point(m, o[0], o[1]), to, to);
    } else if (eq(n, "h")) {
        pt.path.close();
    } else if (eq(n, "re") and o.len == 4) {
        try rectangle(pt, m, o);
    } else if (eq(n, "W")) {
        pt.pending_clip = .nonzero;
    } else if (eq(n, "W*")) {
        pt.pending_clip = .even_odd;
    } else return false;
    return true;
}

fn rectangle(pt: *Painter, m: Matrix, o: []const Object) Error!void {
    assert(o.len == 4);
    const x: f32 = @floatCast(o[0].number() orelse 0);
    const y: f32 = @floatCast(o[1].number() orelse 0);
    const w: f32 = @floatCast(o[2].number() orelse 0);
    const h: f32 = @floatCast(o[3].number() orelse 0);
    try pt.path.move_to(pt.alloc, tp(m, x, y));
    try pt.path.line_to(pt.alloc, tp(m, x + w, y));
    try pt.path.line_to(pt.alloc, tp(m, x + w, y + h));
    try pt.path.line_to(pt.alloc, tp(m, x, y + h));
    pt.path.close();
    assert(pt.path.current != null); // Closed back to its corner
}

/// The painting operators (8.5.3): fill, stroke, both, or neither; then any clip the
/// path asked for, and the path is done.
fn painted(pt: *Painter, gs: *State, n: []const u8) Error!bool {
    assert(n.len > 0);
    const p = &gs.paint;
    const fill_rule: ?raster.Rule = if (eq(n, "f") or eq(n, "F") or eq(n, "B") or eq(n, "b"))
        .nonzero
    else if (eq(n, "f*") or eq(n, "B*") or eq(n, "b*")) .even_odd else null;
    const strokes = eq(n, "S") or eq(n, "s") or eq(n, "B") or eq(n, "B*") or
        eq(n, "b") or eq(n, "b*");
    if (fill_rule == null and !strokes and !eq(n, "n")) return false;
    if (eq(n, "s") or eq(n, "b") or eq(n, "b*")) pt.path.close();
    if (fill_rule) |rule| pt.paint(pt.path.filled(), rule, p.fill, p.fill_alpha, p.clip);
    if (strokes) {
        var dashes: [path_mod.dash_max]f32 = undefined;
        const stroked = pt.path.stroked(stroke_of(gs, &dashes));
        pt.paint(stroked, .nonzero, p.stroke, p.stroke_alpha, p.clip);
    }
    if (pt.pending_clip) |rule| p.clip = try clip_to(pt, p.clip, rule);
    pt.pending_clip = null;
    pt.path.clear();
    assert(pt.r.top == pt.r.height);
    return true;
}

/// The stroke's style in pixels: the line width through the transform's scale, a
/// hairline (width 0, or thinner than a pixel) drawn a pixel wide. Its dashes are put
/// in the caller's `dashes`, which it borrows.
fn stroke_of(gs: *const State, dashes: *[path_mod.dash_max]f32) path_mod.Stroke {
    const scale = @sqrt(@abs(gs.ctm.a * gs.ctm.d - gs.ctm.b * gs.ctm.c));
    const p = &gs.paint;
    for (dashes[0..p.dash_count], p.dashes[0..p.dash_count]) |*d, src| d.* = src * scale;
    const width = p.line_width * scale;
    assert(p.dash_count <= path_mod.dash_max);
    const stroke: path_mod.Stroke = .{
        .width = if (width >= 1) width else 1,
        .cap = p.cap,
        .join = p.join,
        .miter_limit = p.miter_limit,
        .dashes = dashes[0..p.dash_count],
        .phase = p.dash_phase * scale,
    };
    assert(stroke.width >= 1); // A hairline is a pixel wide
    return stroke;
}

/// The clip `within` narrowed by the path: to a rectangle when the path is one lying
/// square to the page, else to a mask of its coverage over the pixels it covers, found
/// by drawing it once to see where. Without memory for a mask, the clip stays as it
/// was: more is drawn, nothing is lost.
fn clip_to(pt: *Painter, within: Clip, rule: raster.Rule) Error!Clip {
    if (axis_rect(&pt.path)) |rect| {
        var c = within;
        c.x0 = @max(c.x0, rect[0]);
        c.y0 = @max(c.y0, rect[1]);
        c.x1 = @max(c.x0, @min(c.x1, rect[2]));
        c.y1 = @max(c.y0, @min(c.y1, rect[3]));
        assert(c.x0 <= c.x1);
        assert(c.y0 <= c.y1);
        return c;
    }
    var covered: Covered = .{};
    pt.r.draw(pt.path.filled(), rule, &covered);
    // Past what the shape covers its coverage is none: the clip narrowed to it, to
    // nothing when it covers nothing
    const reached = covered.box orelse raster.Box{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
    var c = within;
    c.x0 = @max(c.x0, reached.x0);
    c.y0 = @max(c.y0, reached.y0);
    c.x1 = @max(c.x0, @min(c.x1, reached.x1));
    c.y1 = @max(c.y0, @min(c.y1, reached.y1));
    const box: raster.Box = .{ .x0 = c.x0, .y0 = c.y0, .x1 = c.x1, .y1 = c.y1 };
    const mask = pt.alloc.alloc(u8, (box.x1 - box.x0) * (box.y1 - box.y0)) catch return within;
    @memset(mask, 0);
    var sink: MaskSink = .{ .mask = mask, .box = box, .within = within };
    pt.r.draw(pt.path.filled(), rule, &sink);
    c.mask = .{ .bytes = mask, .x0 = box.x0, .y0 = box.y0, .width = box.x1 - box.x0 };
    assert(c.x0 <= c.x1);
    assert(c.y0 <= c.y1);
    return c;
}

/// The path as whole pixels when it's one rectangle lying square to the page: the
/// common page and column clip, kept as a rectangle instead of a mask.
fn axis_rect(p: *const path_mod.Path) ?[4]u32 {
    if (p.contours.items.len != 1) return null;
    const pts = p.points.items;
    if (pts.len != 4 and pts.len != 5) return null;
    var x0: f32 = pts[0].x;
    var x1: f32 = pts[0].x;
    var y0: f32 = pts[0].y;
    var y1: f32 = pts[0].y;
    for (pts) |q| {
        x0 = @min(x0, q.x);
        x1 = @max(x1, q.x);
        y0 = @min(y0, q.y);
        y1 = @max(y1, q.y);
    }
    for (pts) |q| {
        const on_side_x = @abs(q.x - x0) < 0.01 or @abs(q.x - x1) < 0.01;
        const on_side_y = @abs(q.y - y0) < 0.01 or @abs(q.y - y1) < 0.01;
        if (!on_side_x or !on_side_y) return null; // A corner off the box: not square
    }
    // Every point within 0.01 of the box's sides: all finite, so the box keeps its order
    const rect = [4]u32{ pixel(x0), pixel(y0), pixel(x1), pixel(y1) };
    assert(rect[0] <= rect[2]);
    assert(rect[1] <= rect[3]);
    return rect;
}

/// A coordinate as the whole pixel it rounds to, kept on the page.
fn pixel(v: f32) u32 {
    if (!(v > 0)) return 0;
    if (v > 1 << 20) return 1 << 20;
    return @intFromFloat(@round(v));
}

/// Line width, caps, joins, dashes and graphics state dictionaries (8.4).
fn line_state(
    pt: *Painter,
    gs: *State,
    resources: Dict,
    n: []const u8,
    o: []const Object,
) Error!void {
    assert(n.len > 0);
    const p = &gs.paint;
    if (eq(n, "w") and o.len == 1) {
        p.line_width = @floatCast(@max(o[0].number() orelse 1, 0));
    } else if (eq(n, "J") and o.len == 1) {
        p.cap = cap_of(o[0]);
    } else if (eq(n, "j") and o.len == 1) {
        p.join = join_of(o[0]);
    } else if (eq(n, "M") and o.len == 1) {
        p.miter_limit = @floatCast(o[0].number() orelse 10);
    } else if (eq(n, "d") and o.len == 2) {
        set_dash(p, o[0], o[1]);
    } else if (eq(n, "gs") and o.len == 1) {
        try ext_state(pt.doc, p, resources, o[0]);
    }
    assert(p.dash_count <= path_mod.dash_max);
}

fn set_dash(gs: *Paint, array: Object, phase: Object) void {
    gs.dash_count = 0;
    gs.dash_phase = @floatCast(phase.number() orelse 0);
    if (array != .array or array.array.len > path_mod.dash_max) return;
    for (array.array) |d| {
        assert(gs.dash_count < path_mod.dash_max);
        gs.dashes[gs.dash_count] = @floatCast(d.number() orelse 0);
        gs.dash_count += 1;
    }
    assert(gs.dash_count <= path_mod.dash_max);
}

/// An `ExtGState` (8.4.5): its line style and its constant opacities.
// Assertions: it only reads the file's own dictionary; set_dash checks the dashes.
fn ext_state(doc: *Document, gs: *Paint, resources: Dict, name: Object) Error!void {
    const states = try doc.dict_of(resources.get("ExtGState")) orelse return;
    const d = try doc.dict_of(states.get(name.as_name() orelse return)) orelse return;
    if (d.get("LW")) |v| {
        gs.line_width = @floatCast(@max((try doc.deref(v)).number() orelse 1, 0));
    }
    if (d.get("LC")) |v| gs.cap = cap_of(try doc.deref(v));
    if (d.get("LJ")) |v| gs.join = join_of(try doc.deref(v));
    if (d.get("CA")) |v| gs.stroke_alpha = opacity(try doc.deref(v));
    if (d.get("ca")) |v| gs.fill_alpha = opacity(try doc.deref(v));
    if (d.get("D")) |v| {
        const dash = try doc.deref(v);
        if (dash == .array and dash.array.len == 2) set_dash(gs, dash.array[0], dash.array[1]);
    }
}

fn opacity(o: Object) f32 {
    const v = o.number() orelse return 1;
    return @floatCast(std.math.clamp(v, 0, 1));
}

fn cap_of(o: Object) path_mod.Cap {
    const v = o.number() orelse 0;
    if (v == 1) return .round;
    if (v == 2) return .square;
    return .butt;
}

fn join_of(o: Object) path_mod.Join {
    const v = o.number() orelse 0;
    if (v == 1) return .round;
    if (v == 2) return .bevel;
    return .miter;
}

fn point(m: Matrix, x: Object, y: Object) Point {
    return tp(m, @floatCast(x.number() orelse 0), @floatCast(y.number() orelse 0));
}

fn tp(m: Matrix, x: f32, y: f32) Point {
    const p = m.apply(x, y);
    return .{ .x = p[0], .y = p[1] };
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// A page of the test PDFs drawn into pixels, `size` square at one pixel a unit.
fn test_draw(alloc: std.mem.Allocator, page_content: []const u8, size: u32) ![]u8 {
    assert(size > 0);
    const stream = try std.fmt.allocPrint(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{
        page_content.len, page_content,
    });
    const pdf = try pdf_document.test_pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 40 40] /Contents 4 0 R " ++
            "/Resources << /XObject << /Im 5 0 R >> >> >>",
        stream,
        "<< /Type /XObject /Subtype /Image /Width 2 /Height 1 /BitsPerComponent 8 " ++
            "/ColorSpace /DeviceGray /Length 2 >>\nstream\n\x00\xff\nendstream",
    });
    var doc = try Document.open(alloc, pdf, "");
    const pixels = try alloc.alloc(u8, size * size);
    const target: Page = .{ .buf = pixels, .width = size, .height = size, .stride = size };
    // The page's units to pixels: y flipped, as a page's y runs up and the screen's down
    const scale: f32 = @as(f32, @floatFromInt(size)) / 40;
    const device: Matrix = .{ .a = scale, .d = -scale, .f = @floatFromInt(size) };
    var r = try Raster.init(alloc, size, size);
    var fonts = try Fonts.init(alloc, null);
    try draw(&doc, alloc, 0, target, device, &fonts, &r, null);
    assert(pixels.len == @as(u64, size) * size);
    return pixels;
}

fn pixel_at(pixels: []const u8, size: u32, x: u32, y: u32) u8 {
    return pixels[y * size + x];
}

test "a page's fills, strokes, clip and picture land where its content puts them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A gray square, a black line across, then a picture clipped to its left half
    const content = "0.5 g 0 0 20 20 re f 0 G 2 w 0 30 m 40 30 l S " ++
        "q 20 20 10 10 re W n 20 0 0 10 20 20 cm /Im Do Q";
    const pixels = try test_draw(alloc, content, 40);
    try std.testing.expectEqual(@as(u8, 128), pixel_at(pixels, 40, 5, 35)); // The square, y flipped
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 25, 35)); // Beside it, white
    try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 40, 10, 10)); // On the line
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 10, 5)); // Above it
    // The picture's black half, then its white half clipped away
    try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 40, 25, 15));
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 35, 15));
}

test "random content draws safely" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x706167);
    const inline_picture = "BI /W 1 /H 1 /BPC 8 /CS /G ID \x80 EI";
    const words = [_][]const u8{
        "q", "Q",  "1",   "0",  "-5",           "100", "0.5", "re",
        "m", "l",  "c",   "h",  "f",            "S",   "B*",  "W",
        "n", "cm", "g",   "rg", "k",            "w",   "d",   "[2 1]",
        "J", "j",  "/Im", "Do", inline_picture,
    };
    for (0..200) |_| {
        var content: std.ArrayList(u8) = .empty;
        for (0..40) |_| {
            try content.appendSlice(alloc, words[prng.random().uintLessThan(usize, words.len)]);
            try content.append(alloc, ' ');
        }
        _ = try test_draw(alloc, content.items, 16);
    }
}
