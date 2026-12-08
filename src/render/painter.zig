//! What a page is painted through: the target's pixels, the raster that fills shapes
//! (gfx/raster.zig), the path being built (path.zig), the page's budget of work, and the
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
const raster = @import("../gfx/raster.zig");
const page_work = @import("page_work.zig");
const path_mod = @import("path.zig");
const color = @import("color.zig");
const letters = @import("letters.zig");
const shading = @import("shading.zig");
const tile = @import("tile.zig");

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

/// What a shape, a glyph or a stencil is painted in: a gray (0 black, 255 white), a
/// shading's grays, each pixel its own (8.7.3.3, a shading pattern), a tiling
/// pattern's tile (8.7.3.2, tile.zig), each pixel its gray and the share of it its
/// cells cover, or nothing, a pattern's that can't be read.
pub const Ink = union(enum) {
    gray: u8,
    shaded: shading.Shaded,
    tiled: tile.Tiled,
    nothing,

    /// The gray at pixel `x`, `y` and how much of the pixel it paints: null where a
    /// shading or a pattern's cells paint nothing there.
    pub fn dab(ink: *const Ink, x: u32, y: u32) ?tile.Dab {
        return switch (ink.*) {
            .gray => |gray| .{ .gray = gray, .share = 1 },
            .shaded => |*shaded| .{ .gray = shaded.gray_at(x, y) orelse return null, .share = 1 },
            .tiled => |*tiled| tiled.dab(x, y),
            .nothing => null,
        };
    }

    /// The gray at pixel `x`, `y`, as a stencil paints it (picture.zig), whole: null
    /// where nothing's painted there. A pattern's cells covering part of the pixel
    /// paint it whole, until a stencil's sample takes a share.
    pub fn at(ink: *const Ink, x: u32, y: u32) ?u8 {
        const painted = ink.dab(x, y) orelse return null;
        assert(painted.share > 0);
        return painted.gray;
    }

    /// The pixels of `page` it may paint: all of them for a gray or a pattern's tiles,
    /// those a shading reaches, none for nothing.
    fn reach(ink: *const Ink, page: Page) raster.Box {
        const box: raster.Box = switch (ink.*) {
            .gray, .tiled => .{ .x0 = 0, .y0 = 0, .x1 = page.width, .y1 = page.height },
            .shaded => |*shaded| shaded.reach,
            .nothing => .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 },
        };
        assert(box.x1 <= page.width);
        assert(box.y1 <= page.height);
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

/// The steps the compiler counts working out one entry of `letter_ink`: the loop's turn,
/// the call to `text_ink`, and its calls to `least` and `most` and the branches in them.
/// Measured, the least it accepts: a change to `text_ink` taking more fails the build,
/// which says so, and never makes a wrong table.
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

/// Puts coverage onto the page: each pixel moved toward the ink's gray there by how
/// much is covered.
pub const Sink = struct {
    page: Page,
    ink: Ink,
    alpha: f32,
    clip: Clip,
    /// The pixels it may put: the clip's rectangle, within those the ink reaches.
    box: raster.Box,
    /// A gray ink's gray, every pixel's the same; null for a shading's or a pattern's,
    /// each its own.
    flat: ?u8,
    /// The gray a run covered whole is set to at once: a gray ink's, opaque and clipped
    /// by a rectangle alone; null when each pixel is put alone. Chosen once, by the ink.
    solid: ?u8,

    /// A sink putting `ink`, `alpha` of it, onto `page` inside `clip`.
    pub fn of(page: Page, ink: Ink, alpha: f32, clip: Clip) Sink {
        assert(!(alpha < 0));
        const opaque_rectangle = alpha >= 1 and clip.mask == null;
        const flat: ?u8 = switch (ink) {
            .gray => |gray| gray,
            .shaded, .tiled, .nothing => null,
        };
        const sink: Sink = .{
            .page = page,
            .ink = ink,
            .alpha = alpha,
            .clip = clip,
            .box = narrowed(clip, ink.reach(page)).box(),
            .flat = flat,
            .solid = if (opaque_rectangle) flat else null,
        };
        assert(sink.box.x1 <= page.width);
        return sink;
    }

    /// Pixels `x0` to `x1` of row `y`, all `coverage`: wholly covered by a solid gray,
    /// set at once within its box; each in a flat gray blended as the clip covers it;
    /// each in a shading's or a pattern's gray there, those in its box alone.
    pub fn run(sink: *Sink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(x1 <= sink.page.width);
        if (!(coverage > 0)) return;
        if (coverage >= 1) {
            if (sink.solid) |gray| {
                const clip = sink.clip; // A gray's box, all the page within the clip
                if (y < clip.y0 or y >= clip.y1) return;
                const from = @max(x0, clip.x0);
                const to = @min(x1, clip.x1);
                if (from < to) @memset(sink.page.buf[y * sink.page.stride ..][from..to], gray);
                return;
            }
        }
        if (sink.flat) |gray| {
            for (x0..x1) |x| sink.blend(@intCast(x), y, coverage, gray);
            return;
        }
        sink.shaded_run(x0, x1, y, coverage);
    }

    /// Pixels `x0` to `x1` of row `y`, those in its box, each in the shading's or the
    /// pattern's gray there. Kept out of `run`, which a gray's runs pass through many
    /// times a glyph, so it stays small enough to be inlined where they're made:
    /// measured, a page of text drew a tenth slower with this in it.
    noinline fn shaded_run(sink: *Sink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(sink.flat == null);
        const box = sink.box;
        if (y < box.y0 or y >= box.y1) return;
        const from = @max(x0, box.x0);
        const to = @min(x1, box.x1);
        if (from >= to) return;
        switch (sink.ink) {
            .shaded => for (from..to) |x| sink.shaded_pixel(@intCast(x), y, coverage),
            // A pattern's pixels found along the row, each from the one before
            .tiled => |*tiled| {
                // Covered whole, opaque, inside a rectangle: where the cells cover a
                // pixel whole, their gray is what blending gives, set at once
                const whole = coverage >= 1 and sink.alpha >= 1 and sink.clip.mask == null;
                const line = sink.page.buf[y * sink.page.stride ..];
                var cursor = tiled.row(from, y);
                for (from..to) |x| {
                    const painted = cursor.next() orelse continue;
                    if (whole and painted.share >= 1) {
                        line[x] = painted.gray;
                    } else {
                        sink.blend(@intCast(x), y, coverage * painted.share, painted.gray);
                    }
                }
            },
            .gray, .nothing => unreachable, // A gray's runs are its own; nothing's reach none
        }
    }

    /// How a shape's pixels are charged: those covered whole as a run stored at once
    /// when it's opaque and clipped by a rectangle alone, as `run` sets a gray's, or
    /// as it passes a shading's on, each charged its own gray's work by the shading
    /// (shading.zig `Shaded.gray_at`); else each blended.
    pub fn area_work(sink: *const Sink) raster.AreaWork {
        assert(!(sink.alpha < 0));
        return if (sink.alpha >= 1 and sink.clip.mask == null) .stored else .blended;
    }

    /// Pixel `x`, `y`, `coverage` of it, moved toward `gray` by its share.
    fn blend(sink: *Sink, x: u32, y: u32, coverage: f32, gray: u8) void {
        assert(x < sink.page.width);
        assert(y < sink.page.height);
        // Each share at most 1, as is their product
        const share = coverage * sink.alpha * sink.clip.coverage(x, y);
        if (!(share > 0)) return;
        assert(share <= 1);
        const at = y * sink.page.stride + x;
        const below: f32 = @floatFromInt(sink.page.buf[at]);
        const toward: f32 = @floatFromInt(gray);
        // Between the two grays, so not below 0
        sink.page.buf[at] = @intCast(raster.round_whole(below + (toward - below) * share));
    }

    /// Pixel `x`, `y`, `coverage` of it, in the shading's gray there, as much of it as
    /// it paints: none where it paints nothing, or where nothing of it would show, its
    /// gray not worked out.
    fn shaded_pixel(sink: *Sink, x: u32, y: u32, coverage: f32) void {
        assert(sink.flat == null);
        if (!(coverage * sink.alpha * sink.clip.coverage(x, y) > 0)) return;
        const painted = sink.ink.dab(x, y) orelse return;
        assert(painted.share <= 1);
        sink.blend(x, y, coverage * painted.share, painted.gray);
    }
};

/// Puts a glyph's coverage onto the page as text: its ink (`text_ink`) through `sink`,
/// which paints it in the text's gray (`text_gray`), or a shading's grays as they are.
pub const TextSink = struct {
    sink: Sink,

    /// Text in `paint`'s fill on `page`.
    pub fn of(page: Page, paint: *const Paint) TextSink {
        const ink: Ink = switch (paint.fill) {
            .gray => |gray| .{ .gray = text_gray(gray) },
            .shaded, .tiled, .nothing => paint.fill,
        };
        if (ink == .gray) assert(ink.gray <= paint.fill.gray);
        const alpha = paint.fill_alpha;
        const sink: Sink = .of(page, ink, alpha, paint.clip);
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
        // The letter's columns and rows on the page, as offsets into it
        const width = coverage.width;
        const columns = on_page(x, width, text.sink.page.width);
        const column_from = columns[0];
        const column_to = columns[1];
        const rows = on_page(y, coverage.height, text.sink.page.height);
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

/// The room a page's shapes and paths are made in, sized against a page's memory
/// (`page_work.page_work_bytes`) though apart from it: a shape's edges (gfx/raster.zig
/// `shape_edges_bytes`, a sixteenth of it), the path a page builds (three sixteenths)
/// and the path a glyph is traced into (a sixteenth). Made once at its full size by
/// whoever draws pages, with the raster (page.zig `Raster`), and lent to each page:
/// never grown, never more, however large what's drawn, as a path past its room is
/// drawn as nothing and a shape past its room in windows. A page's own memory is left
/// whole for its content, fonts and pictures.
const path_bytes = page_work.page_work_bytes / 16 * 3;
const glyph_path_bytes = page_work.page_work_bytes / 16;

/// The page's path: as many points as its room holds with a contour for every two, as
/// a path of lines drawn apart (`m` `l` over and over, a table's rules, a map's
/// hatching) gives; one of more contours than that is a page's dots by the hundred
/// thousand, drawn as nothing. Half a million points: a map's coastline, or thousands
/// of curves, each cut into its lines.
pub const path_room: path_mod.Room = room: {
    const point_bytes = @sizeOf(raster.Point) + path_mod.contour_bytes / 2;
    const points = path_bytes / point_bytes;
    break :room .{ .points = points, .contours = points / 2 };
};

/// The most points a glyph's outline may have: each a curve at most, cut into at most
/// `path_mod.curve_segments_max` lines, so the glyph's path holds all a glyph makes, with
/// a contour for each point. Past it, a damaged font's: drawn as none.
pub const outline_points_max: u32 = glyph_path_bytes /
    (path_mod.curve_segments_max * @sizeOf(raster.Point) + path_mod.contour_bytes);

/// The glyph's path: room for `outline_points_max` points' lines and contours.
const glyph_path_room: path_mod.Room = .{
    .points = outline_points_max * path_mod.curve_segments_max,
    .contours = outline_points_max,
};

comptime {
    assert(path_room.bytes() <= path_bytes);
    assert(glyph_path_room.bytes() <= glyph_path_bytes);
    assert(Rooms.bytes <= page_work.page_work_bytes / 16 * 5); // Ten megabytes
    // A path holds more than a shape: one of more edges is drawn in windows
    assert(path_room.points > page_work.shape_edges_max);
    // Thousands of points: a CJK glyph has hundreds at most
    assert(outline_points_max >= 1 << 11);
}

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
        const edges = try alloc.alloc(raster.Edge, page_work.shape_edges_max);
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

/// Everything one page's painting shares: the target, the raster and the rooms lent,
/// the page's memory and budget, the shape paths and letters are made into, the path
/// being built and the clip it asks for, the clips' masks, and the glyphs gathered for
/// text's clip.
pub const Painter = struct {
    page: Page,
    /// The raster lent by whoever draws: every cell nothing between shapes.
    raster: *raster.Raster,
    /// The page's own memory, emptied when the page is drawn: one allocator for all
    /// that lives as long as the page.
    work: std.mem.Allocator,
    /// The page's budget of work (gfx/raster.zig), lent by whoever draws the page.
    budget: *raster.Budget,
    /// The shape every path, glyph and letter is made into, one at a time, its edges in
    /// the rooms lent.
    shape: raster.Shape,
    /// Each row's edges, counted for a shape of more than its room holds, in the page's
    /// memory: a few kilobytes.
    counts: raster.RowCounts,
    /// The page's path, in the rooms lent.
    path: *path_mod.Path,
    /// A clip asked for (`W`, `W*`) by the path being built, applied when it's painted.
    pending_clip: ?raster.Rule = null,
    /// The path a glyph is traced into, in the rooms lent.
    glyph_path: *path_mod.Path,
    masks: Masks = .{},
    /// Text set in a clipping mode (`Tr` 4 to 7) since `BT`: the pixels its glyphs
    /// cover, applied to the clip at `ET` (`text_clip_end`). Null while none is set.
    text_clip: ?raster.Box = null,
    /// The coverage of the glyphs gathered for text's clip, a byte a pixel of the page,
    /// made the first time text clips and kept for the page: nothing between text
    /// objects.
    text_clip_bytes: []u8 = &.{},

    /// Painting onto `page`, its shapes filled in `raster_lent`, set to the page's size,
    /// and made in `rooms`, both lent by whoever draws the page, what the page makes kept
    /// in `work`, its work charged to `budget`. The rooms' paths are emptied, as a page
    /// before may have left one built.
    pub fn init(
        page: Page,
        raster_lent: *raster.Raster,
        rooms: *Rooms,
        work: std.mem.Allocator,
        budget: *raster.Budget,
    ) error{OutOfMemory}!Painter {
        assert(page.width > 0);
        assert(page.height > 0);
        rooms.path.clear();
        rooms.glyph_path.clear();
        return .{
            .page = page,
            .raster = raster_lent,
            .work = work,
            .budget = budget,
            .shape = .init(rooms.edges, page.width, page.height, budget),
            .counts = try .init(work, page.height),
            .path = &rooms.path,
            .glyph_path = &rooms.glyph_path,
        };
    }

    /// A painter onto `page`, a tiling pattern's cell's (tile.zig), set while `painter`
    /// paints: through the same raster, set to the cell's size, edges' room, glyph
    /// path, memory and budget, building its paths in `path`, the room the painter's
    /// own leaves (`Path.rest`), so a path being built as its pattern is set is kept;
    /// its clips' masks taken from the painter's pieces, so every cell of a page clips
    /// in the memory of its deepest. Whoever made it hands the masks back as it's done
    /// (`masks`, every piece the cell's state held let go of by its `Q`s), and sets the
    /// raster back.
    pub fn for_cell(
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
            .raster = painter.raster,
            .work = painter.work,
            .budget = painter.budget,
            .shape = .init(edges, page.width, page.height, painter.budget),
            .counts = try .init(painter.work, page.height),
            .path = path,
            .glyph_path = painter.glyph_path,
            // Its clips' masks in the same pieces, saved deeper than the painter's
            .masks = painter.masks,
        };
    }

    /// Fills the path by `rule` in `ink`, `alpha` of it, inside `clip`.
    pub fn fill(
        painter: *Painter,
        rule: raster.Rule,
        ink: *const Ink,
        alpha: f32,
        clip: Clip,
    ) void {
        assert(!(alpha < 0));
        var sink: Sink = .of(painter.page, ink.*, alpha, clip);
        const area = sink.area_work();
        _ = painter.draw_path(painter.path, .fill, rule, area, &sink);
        assert(painter.raster.between_shapes());
    }

    /// Strokes the path in `style`, in `ink`, `alpha` of it, inside `clip`.
    pub fn stroke(
        painter: *Painter,
        style: path_mod.Stroke,
        ink: *const Ink,
        alpha: f32,
        clip: Clip,
    ) void {
        assert(style.width > 0);
        var sink: Sink = .of(painter.page, ink.*, alpha, clip);
        const outline: Outline = .{ .stroke = style };
        const area = sink.area_work();
        _ = painter.draw_path(painter.path, outline, .nonzero, area, &sink);
        assert(painter.raster.between_shapes());
    }

    /// `sh` (8.7.4.2): the shading painted, `alpha` of it, over each pixel of `clip`
    /// it reaches, where it paints.
    pub fn paint_shading(
        painter: *Painter,
        shaded: *const shading.Shaded,
        alpha: f32,
        clip: Clip,
    ) void {
        assert(!(alpha < 0));
        var sink: Sink = .of(painter.page, .{ .shaded = shaded.* }, alpha, clip);
        const box = sink.box;
        if (box.x0 == box.x1) return; // Nothing of it in the clip
        for (box.y0..box.y1) |y| sink.run(box.x0, box.x1, @intCast(y), 1);
        assert(box.x1 <= painter.page.width);
    }

    /// `path` made a shape as `outline` and drawn by `rule` into `sink`: at once, as
    /// nearly every shape is, or, its edges more than a shape holds, counted row by row
    /// and drawn in the windows of rows the counts choose (`draw_windows`). A path over
    /// its room is drawn as nothing. False when the page's budget ran out, nothing more
    /// drawn.
    fn draw_path(
        painter: *Painter,
        path: *const path_mod.Path,
        outline: Outline,
        rule: raster.Rule,
        area: raster.AreaWork,
        sink: anytype,
    ) bool {
        assert(painter.raster.between_shapes());
        if (path.over) return true; // Another shape than it gave: drawn as nothing
        const shape = &painter.shape;
        shape.begin(shape.whole(), .each_edge);
        shaped(path, outline, shape);
        const over = shape.over orelse {
            painter.raster.draw(shape, rule, area, sink);
            return shape.over == null;
        };
        return switch (over) {
            .work_spent => false,
            .edges_full => painter.draw_windows(path, outline, rule, area, sink),
        };
    }

    /// `path`, more edges than a shape holds, drawn as `draw_path` draws it: its edges'
    /// rows counted in one pass, then each window of rows the counts choose made and
    /// drawn, each holding no more than a shape does, a row alone reached by more drawn
    /// in batches of edges (`draw_batched`). Its pixels are those it gives drawn at once,
    /// but for each window's edges starting from where they cross its top.
    fn draw_windows(
        painter: *Painter,
        path: *const path_mod.Path,
        outline: Outline,
        rule: raster.Rule,
        area: raster.AreaWork,
        sink: anytype,
    ) bool {
        const shape = &painter.shape;
        // Its room holds the most a window does, as the windows are chosen for
        assert(shape.edges.capacity == page_work.shape_edges_max);
        shape.begin_count(&painter.counts);
        shaped(path, outline, shape);
        if (shape.over) |over| {
            assert(over == .work_spent); // Counting keeps no edge
            return false;
        }
        painter.counts.sum();
        var top: u32 = 0;
        // Each window a row at least further down
        for (0..painter.page.height + 1) |_| {
            const band_rows = painter.raster.band_rows;
            const window =
                page_work.window_from(&painter.counts, top, band_rows) orelse return true;
            if (window.edges <= page_work.shape_edges_max) {
                shape.begin(window.rows, .each_edge);
                shaped(path, outline, shape);
                // As counted, held, so over only for the page's budget
                if (shape.over) |over| assert(over == .work_spent);
                painter.raster.draw(shape, rule, area, sink);
                if (shape.over != null) return false;
            } else {
                if (!painter.draw_batched(path, outline, window, rule, area, sink)) return false;
            }
            top = window.rows.bottom;
        } else unreachable; // A window a row at least: no more than the rows
    }

    /// Rows of `path`, a band's, the first reached by more edges than a shape holds:
    /// their edges made batch by batch, each as many as a shape holds, all added to the
    /// raster's band before it's read, so the rows are drawn as one shape. False when
    /// the page's budget ran out.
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
        // Counted in 32 bits, as no page counts more edges than its budget's pieces
        const batches: u32 = @intCast(window.edges / page_work.shape_edges_max + 1);
        painter.raster.batch_begin(window.rows);
        var skip: u64 = 0;
        for (0..batches) |_| {
            shape.begin_batch(window.rows, skip);
            shaped(path, outline, shape);
            if (shape.over == .work_spent) {
                painter.raster.batch_drop(); // The page's time spent
                return false;
            }
            if (!painter.raster.batch_add(shape)) return false;
            if (shape.over == null) {
                painter.raster.batch_read(shape, rule, area, sink);
                return true;
            }
            skip += shape.edges.items.len;
        } else unreachable; // As counted: each batch holds a shape's, the last the rest
    }

    /// The glyph traced into `glyph_path` as the shape to draw a letter from, made
    /// before a letter is kept, its edges' making charged to the page's budget as a
    /// whole. The path is left as it is.
    pub fn letter_made(painter: *Painter) Letter {
        assert(!painter.glyph_path.over); // Its outline's points are few enough
        const shape = &painter.shape;
        shape.begin(shape.whole(), .as_whole);
        path_mod.fill(painter.glyph_path, shape);
        if (shape.over) |over| {
            assert(over == .edges_full); // Charged as a whole: never out of time here
            return .too_many;
        }
        const edges = shape.edges.items.len;
        if (!painter.budget.spend(raster.edges_work(edges))) return .spent;
        return .{ .made = shape };
    }

    /// What making a letter gave: its shape; nothing, as the page's budget can't pay
    /// for it and nothing more is drawn; or too many edges for a shape, a damaged or
    /// huge glyph's, traced and filled where it's set instead.
    pub const Letter = union(enum) { made: *raster.Shape, spent, too_many };

    /// Paints the glyph traced into `glyph_path` as text in `paint`'s fill.
    pub fn paint_glyph(painter: *Painter, paint: *const Paint) void {
        assert(painter.raster.between_shapes());
        var sink: TextSink = .of(painter.page, paint);
        const area = sink.sink.area_work();
        _ = painter.draw_path(painter.glyph_path, .fill, .nonzero, area, &sink);
        assert(painter.raster.between_shapes());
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
        // None reached yet: from past the page's far corner to its first
        const width = painter.page.width;
        painter.text_clip = .{ .x0 = width, .y0 = painter.page.height, .x1 = 0, .y1 = 0 };
    }

    /// The glyph traced into `glyph_path` added to text's clip.
    pub fn clip_glyph(painter: *Painter) void {
        assert(painter.text_clip != null);
        var sink: TextClipSink = .{ .painter = painter };
        _ = painter.draw_path(painter.glyph_path, .fill, .nonzero, .blended, &sink);
        assert(painter.raster.between_shapes());
    }

    /// A kept letter's coverage, its top left corner at `x`, `y`, added to text's clip:
    /// what falls off the page is left off.
    pub fn clip_letter(painter: *Painter, coverage: letters.Coverage, x: i32, y: i32) void {
        assert(painter.text_clip != null);
        assert(coverage.bytes.len == coverage.width * coverage.height);
        var sink: TextClipSink = .{ .painter = painter };
        const rows = on_page(y, coverage.height, painter.page.height);
        const columns = on_page(x, coverage.width, painter.page.width);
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

    /// The text object ended (`ET`): the clip `within` narrowed to the glyphs set in a
    /// clipping mode since it began, their union, a mask over the pixels they cover;
    /// `within` as it was when none was set, or when the page's budget can't pay for it,
    /// as nothing after it is drawn. The gathered coverage is left nothing again.
    pub fn text_clip_end(painter: *Painter, within: Clip) error{OutOfMemory}!Clip {
        const reach = painter.text_clip orelse return within;
        painter.text_clip = null;
        const width = painter.page.width;
        const gathered = painter.text_clip_bytes;
        // Left nothing for the next text object, whatever becomes of this one
        defer for (reach.y0..@max(reach.y0, reach.y1)) |y| {
            @memset(gathered[y * width ..][reach.x0..@max(reach.x0, reach.x1)], 0);
        };
        const none: raster.Box = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
        var clip = narrowed(within, if (reach.x0 < reach.x1) reach else none);
        const box = clip.box();
        const size = (box.x1 - box.x0) * (box.y1 - box.y0);
        if (size == 0) return clip; // Narrowed to nothing: no mask to keep
        if (!painter.budget.spend(size)) return within;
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
        painter.masks.keep(bytes, within);
        clip.mask = .{ .bytes = bytes, .x0 = box.x0, .y0 = box.y0, .width = mask_width };
        return clip;
    }

    /// The clip `within` narrowed by the path: to a rectangle of whole pixels when the
    /// path is a rectangle `re` made lying square to the page, else to a mask of its
    /// coverage by `rule` over the pixels its edges reach, drawn once. One the page's
    /// budget can't pay for, or a path over its room, leaves the clip as it was, as
    /// nothing after it is drawn or its shape is another's.
    pub fn clip_to(painter: *Painter, within: Clip, rule: raster.Rule) error{OutOfMemory}!Clip {
        assert(within.x0 <= within.x1);
        assert(within.y0 <= within.y1);
        if (painter.path.over) return within;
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
        shape.begin(shape.whole(), .each_edge);
        path_mod.fill(painter.path, shape);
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
        } else painter.draw_windows(painter.path, .fill, rule, .blended, &sink);
        assert(painter.raster.between_shapes());
        if (!drawn) return within; // Its memory left free for the next
        painter.masks.keep(bytes, within);
        clip.mask = .{ .bytes = bytes, .x0 = box.x0, .y0 = box.y0, .width = box.x1 - box.x0 };
        return clip;
    }
};

/// `path` made into `shape` as `outline` says.
fn shaped(path: *const path_mod.Path, outline: Outline, shape: *raster.Shape) void {
    assert(shape.over == null); // Begun afresh
    switch (outline) {
        .fill => path_mod.fill(path, shape),
        .stroke => |style| path_mod.stroke(path, style, shape),
    }
    assert(shape.edges.items.len <= page_work.shape_edges_max);
}

/// Where something `size` long placed at `at` lies on a page `page_size` long, as
/// offsets into it: from the first on the page to one past the last.
fn on_page(at: i32, size: u32, page_size: u32) [2]u32 {
    const from: u32 = @intCast(std.math.clamp(-@as(i64, at), 0, size));
    const to: u32 = @intCast(std.math.clamp(@as(i64, page_size) - at, from, size));
    assert(from <= to);
    assert(to <= size);
    return .{ from, to };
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

/// Gathers glyphs' coverage for text's clip (`Painter.text_clip`): each pixel the most
/// any glyph covers it, their union, and the pixels they reach.
const TextClipSink = struct {
    painter: *Painter,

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
    const rooms = try work.create(Rooms);
    rooms.* = try .init(work);
    for (damaged_clips) |points| {
        @memset(pixels, byte_full);
        var budget: raster.Budget = .{ .left = page_work.page_work_max };
        var painter: Painter = try .init(page, &shape_raster, rooms, work, &budget);
        painter.path.move_to(points[0]);
        for (points[1..]) |point| painter.path.line_to(point);
        painter.path.close();
        const whole: Clip = .{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = height };
        const clip = try painter.clip_to(whole, .nonzero);
        // The clip is its rectangle and the mask over it: filling the page through it
        // leaves what's left of the rectangle as it was
        painter.path.clear();
        painter.path.rectangle(.{
            .{ .x = 0, .y = 0 },          .{ .x = width, .y = 0 },
            .{ .x = width, .y = height }, .{ .x = 0, .y = height },
        });
        painter.fill(.nonzero, &.{ .gray = 0 }, 1, clip);
        for (0..height) |y| {
            for (0..clip.x0) |x| try std.testing.expectEqual(byte_full, pixels[y * width + x]);
        }
    }
}
