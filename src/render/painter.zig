//! What a page is painted through: the target's pixels, the raster that fills shapes
//! (raster.zig), the path being built (path.zig), and the part of the graphics state
//! only painting reads (`Paint`): colours, the line's style and the clip. Shapes,
//! glyphs, letters and pictures each put their coverage on the page through a `Sink`,
//! text's through a `TextSink` that gives it text's contrast first. The page's walk
//! (page.zig), its text (text_draw.zig) and its pictures (picture.zig) all paint
//! through this, which knows none of them.
const std = @import("std");
const assert = std.debug.assert;
const Page = @import("../gfx/page.zig").Page;
const raster = @import("raster.zig");
const path_mod = @import("path.zig");
const color = @import("color.zig");
const letters = @import("letters.zig");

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
        return @as(f32, @floatFromInt(m.at(x, y))) / byte_full;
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

/// A byte's most: a pixel covered whole, or white.
const byte_full = std.math.maxInt(u8);

/// The part of the graphics state only painting reads: colours, lines and the clip.
pub const Paint = struct {
    fill: u8 = 0, // Gray: 0 black, 255 white
    stroke: u8 = 0,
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
};

/// The line width a page starts with (ISO 32000-1, 8.4.1, table 52).
pub const line_width_default = 1;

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
pub fn text_gray(gray: u8) u8 {
    const darkness = 1 - @as(f32, @floatFromInt(gray)) / byte_full;
    const inked = raster.most(text_ink(darkness), darkness);
    const shown: u8 = @intCast(raster.round_whole((1 - inked) * byte_full));
    assert(shown <= gray);
    return shown;
}

/// The ink of each byte of a kept letter's coverage (letters.zig), worked out once: what
/// `text_ink` gives the coverage that byte stands for, the very same number.
const letter_ink: [letters.coverage_full + 1]f32 = ink: {
    // The compiler's steps one entry's `text_ink` takes, with room
    const branches_per_entry = 100;
    @setEvalBranchQuota((letters.coverage_full + 1) * branches_per_entry);
    var table: [letters.coverage_full + 1]f32 = undefined;
    for (&table, 0..) |*ink, byte| {
        ink.* = text_ink(@as(f32, @floatFromInt(byte)) / letters.coverage_full);
    }
    break :ink table;
};

/// Puts coverage onto the page: each pixel moved toward the gray by how much is covered.
pub const Sink = struct {
    page: Page,
    gray: u8,
    alpha: f32,
    clip: Clip,

    /// Pixels `x0` to `x1` of row `y`, all `coverage`: wholly covered, opaque and
    /// clipped by a rectangle alone, each takes the gray as it is, set at once.
    pub fn run(s: *Sink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(x1 <= s.page.width);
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

/// Puts a glyph's coverage onto the page as text: its ink (`text_ink`) through `sink`,
/// which paints it in the text's gray (`text_gray`).
pub const TextSink = struct {
    sink: Sink,

    /// Text in `paint`'s fill on `page`.
    pub fn of(page: Page, paint: *const Paint) TextSink {
        const gray = text_gray(paint.fill);
        assert(gray <= paint.fill);
        const alpha = paint.fill_alpha;
        const sink: Sink = .{ .page = page, .gray = gray, .alpha = alpha, .clip = paint.clip };
        return .{ .sink = sink };
    }

    pub fn run(t: *TextSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        t.sink.run(x0, x1, y, text_ink(coverage));
    }

    /// A letter's coverage, drawn once and kept (letters.zig), its top left corner at
    /// `x`, `y`: each run of one byte inked through the table worked out once. What
    /// falls off the page is left off, as the raster leaves it.
    pub fn letter(t: *TextSink, c: letters.Coverage, x: i32, y: i32) void {
        assert(c.bytes.len == c.width * c.height);
        const page_w: i64 = t.sink.page.width;
        const page_h: i64 = t.sink.page.height;
        // The letter's columns and rows on the page, as offsets into it
        const col_from: u32 = @intCast(std.math.clamp(-@as(i64, x), 0, c.width));
        const col_to: u32 = @intCast(std.math.clamp(page_w - x, col_from, c.width));
        const row_from: u32 = @intCast(std.math.clamp(-@as(i64, y), 0, c.height));
        const row_to: u32 = @intCast(std.math.clamp(page_h - y, row_from, c.height));
        for (row_from..row_to) |row| {
            const line = c.bytes[row * c.width ..][0..c.width];
            const on_y: u32 = @intCast(y + @as(i32, @intCast(row)));
            var column = col_from;
            while (column < col_to) {
                var to = column + 1;
                while (to < col_to and line[to] == line[column]) to += 1;
                if (line[column] > 0) {
                    const on_x: u32 = @intCast(x + @as(i32, @intCast(column)));
                    t.sink.run(on_x, on_x + (to - column), on_y, letter_ink[line[column]]);
                }
                column = to;
            }
        }
        assert(col_from <= col_to);
    }
};

/// Everything one page's painting shares: the target, the raster, the page's memory,
/// the shape each fill and stroke is flattened into, the path being built and the clip
/// it asks for.
pub const Painter = struct {
    page: Page,
    /// The raster lent by whoever draws: every cell nothing between shapes.
    raster: *raster.Raster,
    /// The page's own memory, emptied when the page is drawn: one allocator for all
    /// that lives as long as the page.
    work: std.mem.Allocator,
    /// The edges of the shape being drawn, and the page's budget of them.
    shape: raster.Shape,
    path: path_mod.Path = .{},
    /// A clip asked for (`W`, `W*`) by the path being built, applied when it's painted.
    pending_clip: ?raster.Rule = null,
    /// The path a glyph is traced into, apart from the page's.
    glyph_path: path_mod.Path = .{},

    /// Painting onto `page`, its shapes filled in `r`, set to the page's size, what
    /// the page makes kept in `work`.
    pub fn init(page: Page, r: *raster.Raster, work: std.mem.Allocator) Painter {
        assert(page.width > 0);
        assert(page.height > 0);
        const shape: raster.Shape = .init(work, page.width, page.height);
        return .{ .page = page, .raster = r, .work = work, .shape = shape };
    }

    /// Fills the path by `rule` in `gray`, `alpha` of it, inside `clip`.
    pub fn fill(
        p: *Painter,
        rule: raster.Rule,
        gray: u8,
        alpha: f32,
        clip: Clip,
    ) error{OutOfMemory}!void {
        p.shape.begin();
        try path_mod.fill(&p.path, &p.shape);
        var sink: Sink = .{ .page = p.page, .gray = gray, .alpha = alpha, .clip = clip };
        p.raster.draw(&p.shape, rule, &sink);
        assert(p.raster.between_shapes());
    }

    /// Strokes the path in `style`, in `gray`, `alpha` of it, inside `clip`.
    pub fn stroke(
        p: *Painter,
        style: path_mod.Stroke,
        gray: u8,
        alpha: f32,
        clip: Clip,
    ) error{OutOfMemory}!void {
        p.shape.begin();
        try path_mod.stroke(&p.path, style, &p.shape);
        var sink: Sink = .{ .page = p.page, .gray = gray, .alpha = alpha, .clip = clip };
        p.raster.draw(&p.shape, .nonzero, &sink);
        assert(p.raster.between_shapes());
    }

    /// The glyph traced into `glyph_path` as the shape to draw next, the path left
    /// empty: made before a letter is kept, as making it may run out of memory.
    pub fn glyph_shape(p: *Painter) error{OutOfMemory}!*raster.Shape {
        p.shape.begin();
        try path_mod.fill(&p.glyph_path, &p.shape);
        p.glyph_path.clear();
        assert(p.glyph_path.points.items.len == 0);
        return &p.shape;
    }

    /// Paints the glyph traced into `glyph_path` as text in `paint`'s fill, and leaves
    /// the path empty.
    pub fn paint_glyph(p: *Painter, paint: *const Paint) error{OutOfMemory}!void {
        const shape = try p.glyph_shape();
        var sink: TextSink = .of(p.page, paint);
        p.raster.draw(shape, .nonzero, &sink);
        assert(p.raster.between_shapes());
    }

    /// Paints a kept letter's coverage as text in `paint`'s fill, its top left corner
    /// at `x`, `y`.
    pub fn paint_letter(
        p: *Painter,
        paint: *const Paint,
        c: letters.Coverage,
        x: i32,
        y: i32,
    ) void {
        assert(c.bytes.len == c.width * c.height);
        var sink: TextSink = .of(p.page, paint);
        sink.letter(c, x, y);
    }

    /// The clip `within` narrowed by the path: to a rectangle of whole pixels when the
    /// path is a rectangle `re` made lying square to the page, else to a mask of its
    /// coverage by `rule` over the pixels its edges reach, drawn once. Without memory
    /// for a mask, the clip stays as it was: more is drawn, nothing is lost, as a page
    /// clipping many times over keeps a mask for each.
    pub fn clip_to(p: *Painter, within: Clip, rule: raster.Rule) error{OutOfMemory}!Clip {
        if (p.path.rectangle_only()) |r| {
            const box: raster.Box = .{
                .x0 = raster.whole_pixel(r.x0, p.page.width, .nearest),
                .y0 = raster.whole_pixel(r.y0, p.page.height, .nearest),
                .x1 = raster.whole_pixel(r.x1, p.page.width, .nearest),
                .y1 = raster.whole_pixel(r.y1, p.page.height, .nearest),
            };
            return narrowed(within, box);
        }
        p.shape.begin();
        try path_mod.fill(&p.path, &p.shape);
        // Past the pixels its edges reach its coverage is none: the clip narrowed to
        // them, to nothing when there are none, or when the page's budget ran out
        const none: raster.Box = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
        const reach = if (p.shape.over) none else p.shape.reach() orelse none;
        var c = narrowed(within, reach);
        const box: raster.Box = .{ .x0 = c.x0, .y0 = c.y0, .x1 = c.x1, .y1 = c.y1 };
        const mask = p.work.alloc(u8, (box.x1 - box.x0) * (box.y1 - box.y0)) catch return within;
        @memset(mask, 0);
        var sink: MaskSink = .{ .mask = mask, .box = box, .within = within };
        p.raster.draw(&p.shape, rule, &sink);
        c.mask = .{ .bytes = mask, .x0 = box.x0, .y0 = box.y0, .width = box.x1 - box.x0 };
        assert(p.raster.between_shapes());
        return c;
    }
};

/// Clip `within` narrowed to `box`, to nothing where they don't meet.
fn narrowed(within: Clip, box: raster.Box) Clip {
    assert(box.x0 <= box.x1);
    assert(box.y0 <= box.y1);
    var c = within;
    c.x0 = @max(c.x0, box.x0);
    c.y0 = @max(c.y0, box.y0);
    c.x1 = @max(c.x0, @min(c.x1, box.x1));
    c.y1 = @max(c.y0, @min(c.y1, box.y1));
    assert(c.x0 <= c.x1);
    assert(c.y0 <= c.y1);
    return c;
}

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
            const column = @as(u32, @intCast(x)) - s.box.x0;
            const at = (y - s.box.y0) * (s.box.x1 - s.box.x0) + column;
            s.mask[at] = @intCast(raster.round_whole(kept * byte_full));
        }
    }
};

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
    // A kept letter's bytes inked as a traced glyph's coverage is, to the bit
    for (letter_ink, 0..) |ink, byte| {
        const coverage = @as(f32, @floatFromInt(byte)) / letters.coverage_full;
        const want: u32 = @bitCast(text_ink(coverage));
        try std.testing.expectEqual(want, @as(u32, @bitCast(ink)));
    }
}
