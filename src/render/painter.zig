//! What a page is painted through: the target's pixels, the raster that fills shapes
//! (raster.zig), the path being built (path.zig), the page's budget of work, and the
//! part of the graphics state only painting reads (`Paint`): colours, the line's style
//! and the clip. Shapes, glyphs, letters and pictures each put their coverage on the
//! page through a `Sink`, text's through a `TextSink` that gives it text's contrast
//! first. A clip that isn't a rectangle is a mask, kept on a stack by how deeply the
//! graphics state is saved (`Masks`) and let go of as `Q` puts an older one back. The
//! page's walk (page.zig), its text (text_draw.zig) and its pictures (picture.zig) all
//! paint through this, which knows none of them.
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

    pub fn coverage(clip: Clip, x: u32, y: u32) f32 {
        if (x < clip.x0 or x >= clip.x1 or y < clip.y0 or y >= clip.y1) return 0;
        const mask = clip.mask orelse return 1;
        return @as(f32, @floatFromInt(mask.at(x, y))) / byte_full;
    }

    fn box(clip: Clip) raster.Box {
        assert(clip.x0 <= clip.x1);
        assert(clip.y0 <= clip.y1);
        return .{ .x0 = clip.x0, .y0 = clip.y0, .x1 = clip.x1, .y1 = clip.y1 };
    }
};

/// A clip's coverage over the pixels its shape reached, a byte a pixel: none past them.
pub const Mask = struct {
    bytes: []const u8,
    x0: u32,
    y0: u32,
    width: u32,

    fn at(mask: Mask, x: u32, y: u32) u8 {
        assert(x >= mask.x0);
        assert(y >= mask.y0);
        assert(x - mask.x0 < mask.width);
        return mask.bytes[(y - mask.y0) * mask.width + (x - mask.x0)];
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

/// The compiler's steps one entry of `letter_ink` takes to work out, with room: its
/// `text_ink` is a handful of comparisons and a division, a few dozen steps.
const branches_per_entry = 100;

/// The ink of each byte of a kept letter's coverage (letters.zig), worked out once: what
/// `text_ink` gives the coverage that byte stands for, the very same number.
const letter_ink: [letters.coverage_full + 1]f32 = ink: {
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
    pub fn run(sink: *Sink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(x1 <= sink.page.width);
        if (!(coverage > 0)) return;
        const clip = sink.clip;
        if (coverage >= 1 and sink.alpha >= 1 and clip.mask == null) {
            if (y < clip.y0 or y >= clip.y1) return;
            const from = @max(x0, clip.x0);
            const to = @min(x1, clip.x1);
            if (from < to) @memset(sink.page.buf[y * sink.page.stride ..][from..to], sink.gray);
            return;
        }
        for (x0..x1) |x| sink.pixel(@intCast(x), y, coverage);
    }

    /// How it puts a shape's pixels: those covered whole stored a run at once when it's
    /// opaque and clipped by a rectangle alone, as `run` does, else each blended.
    pub fn area_work(sink: *const Sink) raster.AreaWork {
        assert(!(sink.alpha < 0));
        return if (sink.alpha >= 1 and sink.clip.mask == null) .stored else .blended;
    }

    fn pixel(sink: *Sink, x: u32, y: u32, coverage: f32) void {
        assert(x < sink.page.width);
        assert(y < sink.page.height);
        // Each share at most 1, as is their product
        const share = coverage * sink.alpha * sink.clip.coverage(x, y);
        if (!(share > 0)) return;
        assert(share <= 1);
        const at = y * sink.page.stride + x;
        const below: f32 = @floatFromInt(sink.page.buf[at]);
        const gray: f32 = @floatFromInt(sink.gray);
        // Between the two grays, so not below 0
        sink.page.buf[at] = @intCast(raster.round_whole(below + (gray - below) * share));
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

    pub fn run(text: *TextSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        text.sink.run(x0, x1, y, text_ink(coverage));
    }

    /// A letter's coverage, drawn once and kept (letters.zig), its top left corner at
    /// `x`, `y`: each run of one byte inked through the table worked out once. What
    /// falls off the page is left off, as the raster leaves it.
    pub fn letter(text: *TextSink, coverage: letters.Coverage, x: i32, y: i32) void {
        assert(coverage.bytes.len == coverage.width * coverage.height);
        const page_width: i64 = text.sink.page.width;
        const page_height: i64 = text.sink.page.height;
        // The letter's columns and rows on the page, as offsets into it
        const width = coverage.width;
        const height = coverage.height;
        const column_from: u32 = @intCast(std.math.clamp(-@as(i64, x), 0, width));
        const column_to: u32 = @intCast(std.math.clamp(page_width - x, column_from, width));
        const row_from: u32 = @intCast(std.math.clamp(-@as(i64, y), 0, height));
        const row_to: u32 = @intCast(std.math.clamp(page_height - y, row_from, height));
        for (row_from..row_to) |row| {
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
};

/// How a path is made a shape: its inside filled, or its line stroked in a style.
pub const Outline = union(enum) {
    fill,
    stroke: path_mod.Stroke,
};

/// The clip masks a page's graphics states hold, kept by how deeply each state was
/// saved when its mask was made: one made since the last `q` is the current state's
/// alone, let go of as the clip narrows again or a `Q` puts an older state back, while
/// those the saved states hold stay. Their memory is used again for later masks, so a
/// page clipping inside thousands of `q`/`Q`s takes no more than its deepest nesting.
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
        assert(masks.depth > 0); // The walk puts back only what it saved
        masks.depth -= 1;
        for (masks.pieces.items) |*piece| {
            const held = piece.held orelse continue;
            if (held > masks.depth) piece.held = null;
            if (piece.held) |kept| assert(kept <= masks.depth); // None deeper than saved
        }
    }

    /// Memory for a mask of `size` bytes, made in `work` when no free piece holds it;
    /// free until `keep` hands it to the current state.
    fn take(masks: *Masks, work: std.mem.Allocator, size: u32) error{OutOfMemory}![]u8 {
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

    /// `bytes`, from `take`, now the current state's mask, which takes the place of
    /// `within`'s: let go of when it was made since the last `q`, as no saved state
    /// holds it.
    fn keep(masks: *Masks, bytes: []const u8, within: Clip) void {
        const made = masks.piece_of(bytes.ptr).?;
        assert(made.held == null);
        made.held = masks.depth;
        const old = within.mask orelse return;
        const replaced = masks.piece_of(old.bytes.ptr).?;
        assert(replaced.held.? <= masks.depth);
        if (replaced.held.? == masks.depth) replaced.held = null;
    }

    fn piece_of(masks: *Masks, at: [*]const u8) ?*Piece {
        assert(masks.pieces.items.len > 0); // Asked of a mask made here
        for (masks.pieces.items) |*piece| {
            if (piece.bytes.ptr == at) return piece;
        }
        return null;
    }
};

/// Everything one page's painting shares: the target, the raster, the page's memory and
/// budget, the shapes paths and letters are made into, the path being built and the
/// clip it asks for, and the clips' masks.
pub const Painter = struct {
    page: Page,
    /// The raster lent by whoever draws: every cell nothing between shapes.
    raster: *raster.Raster,
    /// The page's own memory, emptied when the page is drawn: one allocator for all
    /// that lives as long as the page.
    work: std.mem.Allocator,
    /// The page's budget of work (raster.zig), lent by whoever draws the page.
    budget: *raster.Budget,
    /// The edges of the page's shape being drawn, its work charged to the budget.
    shape: raster.Shape,
    /// The edges of a letter being drawn to be kept, its work charged as a whole.
    letter_shape: raster.Shape,
    path: path_mod.Path = .{},
    /// A clip asked for (`W`, `W*`) by the path being built, applied when it's painted.
    pending_clip: ?raster.Rule = null,
    /// The path a glyph is traced into, apart from the page's.
    glyph_path: path_mod.Path = .{},
    masks: Masks = .{},

    /// Painting onto `page`, its shapes filled in `raster_lent`, set to the page's size,
    /// what the page makes kept in `work`, its work charged to `budget`.
    pub fn init(
        page: Page,
        raster_lent: *raster.Raster,
        work: std.mem.Allocator,
        budget: *raster.Budget,
    ) Painter {
        assert(page.width > 0);
        assert(page.height > 0);
        return .{
            .page = page,
            .raster = raster_lent,
            .work = work,
            .budget = budget,
            .shape = .init(work, page.width, page.height, budget),
            .letter_shape = .init(work, page.width, page.height, null),
        };
    }

    /// Fills the path by `rule` in `gray`, `alpha` of it, inside `clip`.
    pub fn fill(
        painter: *Painter,
        rule: raster.Rule,
        gray: u8,
        alpha: f32,
        clip: Clip,
    ) error{OutOfMemory}!void {
        assert(!(alpha < 0));
        var sink: Sink = .{ .page = painter.page, .gray = gray, .alpha = alpha, .clip = clip };
        const area = sink.area_work();
        _ = try painter.draw_path(&painter.path, .fill, rule, area, &sink, painter.shape.whole());
        assert(painter.raster.between_shapes());
    }

    /// Strokes the path in `style`, in `gray`, `alpha` of it, inside `clip`.
    pub fn stroke(
        painter: *Painter,
        style: path_mod.Stroke,
        gray: u8,
        alpha: f32,
        clip: Clip,
    ) error{OutOfMemory}!void {
        assert(style.width > 0);
        var sink: Sink = .{ .page = painter.page, .gray = gray, .alpha = alpha, .clip = clip };
        const outline: Outline = .{ .stroke = style };
        const area = sink.area_work();
        const whole = painter.shape.whole();
        _ = try painter.draw_path(&painter.path, outline, .nonzero, area, &sink, whole);
        assert(painter.raster.between_shapes());
    }

    /// `path` made a shape as `outline` and drawn by `rule` into `sink`, from the rows
    /// `first` down: at once, or, when its edges are more than a shape holds, in windows
    /// of fewer rows, each made again of the edges crossing it alone; a row crossed by
    /// more is passed over. False when the page's budget ran out, nothing more drawn.
    fn draw_path(
        painter: *Painter,
        path: *const path_mod.Path,
        outline: Outline,
        rule: raster.Rule,
        area: raster.AreaWork,
        sink: anytype,
        first: raster.Rows,
    ) error{OutOfMemory}!bool {
        const shape = &painter.shape;
        const height = painter.page.height;
        assert(first.top == 0); // From the page's top
        var window = first;
        // Each turn moves the window down a row at least, or halves it, which it does
        // fewer times than a height's bits
        for (0..height + @bitSizeOf(u32)) |_| {
            assert(window.top < window.bottom);
            shape.begin(window);
            try shaped(path, outline, shape);
            painter.raster.draw(shape, rule, area, sink);
            assert(painter.raster.between_shapes());
            const over = shape.over orelse {
                if (window.bottom == height) return true;
                window = following(window, window.bottom - window.top, height);
                continue;
            };
            switch (over) {
                .work_spent => return false,
                .edges_full => {
                    const rows = window.bottom - window.top;
                    if (rows > 1) {
                        window.bottom = window.top + rows / 2;
                    } else {
                        if (window.bottom == height) return true;
                        window = following(window, 1, height); // The row passed over
                    }
                },
            }
        } else unreachable; // Every row drawn within the turns
    }

    /// The glyph traced into `glyph_path` as the shape to draw a letter from, the path
    /// left empty, made before a letter is kept, its edges' making charged to the
    /// page's budget as a whole: null when the budget can't pay for it, as nothing more
    /// is drawn. Its outline's points are few enough for a shape to hold every edge they
    /// make (text_draw.zig `outline_points_max`).
    pub fn letter_made(painter: *Painter) error{OutOfMemory}!?*raster.Shape {
        const shape = &painter.letter_shape;
        shape.begin(shape.whole());
        try path_mod.fill(&painter.glyph_path, shape);
        painter.glyph_path.clear();
        assert(painter.glyph_path.points.items.len == 0);
        assert(shape.over == null); // Held, as its points are few enough
        const edges = shape.edges.items.len;
        if (!painter.budget.spend(raster.edges_work(edges))) return null;
        return shape;
    }

    /// Paints the glyph traced into `glyph_path` as text in `paint`'s fill, and leaves
    /// the path empty.
    pub fn paint_glyph(painter: *Painter, paint: *const Paint) error{OutOfMemory}!void {
        assert(painter.raster.between_shapes());
        var sink: TextSink = .of(painter.page, paint);
        const whole = painter.shape.whole();
        const area = sink.sink.area_work();
        _ = try painter.draw_path(&painter.glyph_path, .fill, .nonzero, area, &sink, whole);
        painter.glyph_path.clear();
        assert(painter.glyph_path.points.items.len == 0);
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
        var sink: TextSink = .of(painter.page, paint);
        sink.letter(coverage, x, y);
    }

    /// The clip `within` narrowed by the path: to a rectangle of whole pixels when the
    /// path is a rectangle `re` made lying square to the page, else to a mask of its
    /// coverage by `rule` over the pixels its edges reach, drawn once. One the page's
    /// budget can't pay for leaves the clip as it was, as nothing after it is drawn.
    pub fn clip_to(painter: *Painter, within: Clip, rule: raster.Rule) error{OutOfMemory}!Clip {
        assert(within.x0 <= within.x1);
        assert(within.y0 <= within.y1);
        if (painter.path.rectangle_only()) |rectangle| {
            const box: raster.Box = .{
                .x0 = raster.whole_pixel(rectangle.x0, painter.page.width, .nearest),
                .y0 = raster.whole_pixel(rectangle.y0, painter.page.height, .nearest),
                .x1 = raster.whole_pixel(rectangle.x1, painter.page.width, .nearest),
                .y1 = raster.whole_pixel(rectangle.y1, painter.page.height, .nearest),
            };
            return narrowed(within, box);
        }
        const shape = &painter.shape;
        shape.begin(shape.whole());
        try path_mod.fill(&painter.path, shape);
        // Past the pixels its edges reach its coverage is none: the clip narrowed to
        // them, or, its edges too many to make at once, to what it narrows
        const none: raster.Box = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
        const reach: raster.Box = if (shape.over) |over| switch (over) {
            .work_spent => return within,
            .edges_full => within.box(),
        } else shape.reach() orelse none;
        var clip = narrowed(within, reach);
        const box = clip.box();
        const size = (box.x1 - box.x0) * (box.y1 - box.y0);
        if (size == 0) return clip; // Narrowed to nothing: no mask to keep
        const bytes = try painter.masks.take(painter.work, size);
        @memset(bytes, 0);
        var sink: MaskSink = .{ .mask = bytes, .box = box, .within = within };
        const drawn = if (shape.over == null) drawn: {
            painter.raster.draw(shape, rule, .blended, &sink);
            break :drawn shape.over == null;
        } else drawn: {
            // Too many edges for all the rows, as just made: half of them first
            const half: raster.Rows = .{ .top = 0, .bottom = @max(1, painter.page.height / 2) };
            const mask_path = &painter.path;
            break :drawn try painter.draw_path(mask_path, .fill, rule, .blended, &sink, half);
        };
        assert(painter.raster.between_shapes());
        if (!drawn) return within; // Its memory left free for the next
        painter.masks.keep(bytes, within);
        clip.mask = .{ .bytes = bytes, .x0 = box.x0, .y0 = box.y0, .width = box.x1 - box.x0 };
        return clip;
    }
};

/// `path` made into `shape` as `outline` says.
fn shaped(
    path: *const path_mod.Path,
    outline: Outline,
    shape: *raster.Shape,
) error{OutOfMemory}!void {
    assert(shape.over == null); // Begun afresh
    switch (outline) {
        .fill => try path_mod.fill(path, shape),
        .stroke => |style| try path_mod.stroke(path, style, shape),
    }
    assert(shape.edges.items.len <= raster.shape_edges_max);
}

/// The window of `rows` rows after `window`, within `height`.
fn following(window: raster.Rows, rows: u32, height: u32) raster.Rows {
    assert(window.bottom < height);
    assert(rows > 0);
    return .{ .top = window.bottom, .bottom = @min(height, window.bottom + rows) };
}

/// Clip `within` narrowed to `box`, to nothing where they don't meet.
fn narrowed(within: Clip, box: raster.Box) Clip {
    assert(box.x0 <= box.x1);
    assert(box.y0 <= box.y1);
    var clip = within;
    clip.x0 = @max(clip.x0, box.x0);
    clip.y0 = @max(clip.y0, box.y0);
    clip.x1 = @max(clip.x0, @min(clip.x1, box.x1));
    clip.y1 = @max(clip.y0, @min(clip.y1, box.y1));
    assert(clip.x0 <= clip.x1);
    assert(clip.y0 <= clip.y1);
    return clip;
}

/// Writes a mask's coverage: the clip being made, over the pixels of its rectangle,
/// `box`, inside the clip it narrows. The clip is that rectangle and the mask within
/// it, so coverage the raster gives past the rectangle (as a damaged path's edges, past
/// any number, may leave past the reach worked out from their ends) clips nothing in:
/// each run is read within the rectangle alone.
const MaskSink = struct {
    mask: []u8,
    box: raster.Box,
    within: Clip,

    pub fn run(sink: *MaskSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(coverage <= 1);
        const box = sink.box;
        if (y < box.y0 or y >= box.y1) return; // Outside the clip's rectangle
        const from = @max(x0, box.x0);
        const to = @min(x1, box.x1);
        for (from..@max(from, to)) |x| {
            const kept = coverage * sink.within.coverage(@intCast(x), y);
            if (!(kept > 0)) continue; // Outside the clip it narrows: left as none
            const column = @as(u32, @intCast(x)) - box.x0;
            const at = (y - box.y0) * (box.x1 - box.x0) + column;
            assert(at < sink.mask.len); // Within the rectangle the mask was made for
            sink.mask[at] = @intCast(raster.round_whole(kept * byte_full));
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
    for (0..256) |gray| try std.testing.expect(text_gray(@intCast(gray)) <= gray);
    // A kept letter's bytes inked as a traced glyph's coverage is, to the bit
    for (letter_ink, 0..) |ink, byte| {
        const coverage = @as(f32, @floatFromInt(byte)) / letters.coverage_full;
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
    // A clip at the page's level, then one inside a save
    const first = try masks.take(work, 100);
    masks.keep(first, whole);
    const page_clip: Clip = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10, .mask = .{
        .bytes = first,
        .x0 = 0,
        .y0 = 0,
        .width = 10,
    } };
    masks.save();
    const second = try masks.take(work, 100);
    try std.testing.expect(second.ptr != first.ptr); // The page's state holds the first
    masks.keep(second, page_clip);
    try std.testing.expect(masks.piece_of(first.ptr).?.held != null);
    // Put back: the second let go of, its memory taken again by the next
    masks.restore();
    try std.testing.expect(masks.piece_of(second.ptr).?.held == null);
    const third = try masks.take(work, 50);
    try std.testing.expectEqual(second.ptr, third.ptr);
    // Narrowing the page's clip again lets the first go, as no saved state holds it
    masks.keep(third, page_clip);
    try std.testing.expect(masks.piece_of(first.ptr).?.held == null);
    try std.testing.expectEqual(@as(usize, 2), masks.pieces.items.len);
}

/// Paths damaged files clip by, in device pixels, as fuzzing found them: each an edge
/// reaching far past any page.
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
    // Damaged files' clips: edges from the page to millions of pixels away and more,
    // whose coverage the raster steps in floats too coarse to hold it, so a sum's
    // rounding was left hundreds of pixels left of the reach worked out from the ends;
    // once, writing it tripped an assertion and stopped the reader
    const width = 1272;
    const height = 1596;
    const pixels = try work.alloc(u8, width * height);
    const page: Page = .{ .buf = pixels, .width = width, .height = height, .stride = width };
    var shape_raster = try raster.Raster.init(work, width, letters.letter_side_max);
    shape_raster.resize(width, height);
    for (damaged_clips) |points| {
        @memset(pixels, byte_full);
        var budget: raster.Budget = .{};
        var painter: Painter = .init(page, &shape_raster, work, &budget);
        try painter.path.move_to(work, points[0]);
        for (points[1..]) |point| try painter.path.line_to(work, point);
        painter.path.close();
        const whole: Clip = .{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = height };
        const clip = try painter.clip_to(whole, .nonzero);
        // The clip is its rectangle and the mask over it: filling the page through it
        // leaves what's left of the rectangle as it was
        painter.path.clear();
        try painter.path.rectangle(work, .{
            .{ .x = 0, .y = 0 },          .{ .x = width, .y = 0 },
            .{ .x = width, .y = height }, .{ .x = 0, .y = height },
        });
        try painter.fill(.nonzero, 0, 1, clip);
        for (0..height) |y| {
            for (0..clip.x0) |x| try std.testing.expectEqual(byte_full, pixels[y * width + x]);
        }
    }
}
