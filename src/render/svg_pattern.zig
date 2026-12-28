//! What an SVG element painted with a `pattern` is painted in (SVG 1.1 Second Edition,
//! 13.3): the pattern's content drawn once into a tile, the tile laid over and over, as
//! a PDF's tiling pattern is (tile.zig). The cell planned is the unit square, placed by
//! a matrix holding the pattern's `x`, `y`, `width` and `height`, its `patternTransform`
//! and the element's transform. So one pattern sized by each element's box (`patternUnits`)
//! is a cell placed many ways, and each way it's placed, with how its content lies in the
//! cell, is a pattern of its own to the tiles (`Look`), found again by it. A pattern
//! takes what it doesn't say, and its content when it has none, from the pattern its
//! `href` names. Its content is clipped to its tile, `overflow`'s default (14.3.3); one
//! that says otherwise is clipped too.
//!
//! Untrusted, it's bounded: a pattern painted in inside itself, however it comes to be,
//! paints nothing there; patterns in patterns are drawn `cells_max` deep; a tile takes
//! what a page's tiles may (page_work.zig `tile_bytes_max`), one that doesn't fit
//! painted in the pattern gray, as a PDF's; each look is drawn once, its content charged
//! to the picture's budget as any element is.
const std = @import("std");
const assert = std.debug.assert;
const raster = @import("../gfx/raster.zig");
const numbers = @import("../gfx/svg_numbers.zig");
const svg_header = @import("../gfx/svg_header.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;
const color = @import("color.zig");
const painter_mod = @import("painter.zig");
const path_mod = @import("path.zig");
const svg_path = @import("svg_path.zig");
const svg_style = @import("svg_style.zig");
const svg_tree = @import("svg_tree.zig");
const tile = @import("tile.zig");
const Painter = painter_mod.Painter;

/// The most patterns drawn inside each other: more than a drawing nests them. One past
/// them is painted in the pattern gray.
pub const cells_max = 4;
/// The work looking at one of the picture's tiles takes when a new one is made, for one
/// whose memory it may have (tile.zig `Tiles.make`): a read past the cache.
const tile_look_work = 100;

/// The cell every pattern's tile is planned from: the unit square, laid edge to edge.
const unit_cell: tile.Cell = .{
    .low = .{ 0, 0 },
    .extent = .{ 1, 1 },
    .step = .{ 1, 1 },
    .coloured = true,
};

/// A pattern as its attributes, and those it takes along its `href`s, say.
const Pattern = struct {
    x: numbers.Length,
    y: numbers.Length,
    width: numbers.Length,
    height: numbers.Length,
    /// `patternUnits`: whether those are shares of the element's box, or user units.
    in_box: bool,
    /// `patternContentUnits`: whether its content's units are the element's box's. Never
    /// so with a view box, which overrides it (13.3).
    content_in_box: bool,
    /// Its content's units from its view box instead, when it has one.
    view_box: ?svg_header.ViewBox,
    fit: svg_header.Fit,
    transform: Matrix,
    /// The pattern whose children are its content: itself, or one along its `href`s.
    content: u32,

    /// Pattern `node`: null for one of no content, which paints nothing.
    // Assertions: it reads the file's own attributes, which may hold anything.
    fn read(doc: *const svg_tree.Document, node: u32) ?Pattern {
        assert(doc.nodes[node].kind == .pattern);
        const none: numbers.Length = .{ .value = 0, .unit = .none };
        const viewed = doc.chain_attribute(node, "viewBox") orelse "";
        const view_box = svg_header.view_box_of(viewed);
        const fit = doc.chain_attribute(node, "preserveAspectRatio") orelse "";
        const units = doc.chain_attribute(node, "patternUnits") orelse "";
        const content_units = doc.chain_attribute(node, "patternContentUnits") orelse "";
        const transform = doc.chain_attribute(node, "patternTransform") orelse "";
        const in_content_box = std.mem.eql(u8, content_units, "objectBoundingBox");
        return .{
            .x = length(doc, node, "x") orelse none,
            .y = length(doc, node, "y") orelse none,
            .width = length(doc, node, "width") orelse none,
            .height = length(doc, node, "height") orelse none,
            .in_box = !std.mem.eql(u8, units, "userSpaceOnUse"),
            .content_in_box = in_content_box and view_box == null,
            .view_box = view_box,
            .fit = svg_header.fit_of(fit),
            .transform = svg_path.transform_of(transform) orelse .{},
            .content = content_of(doc, node) orelse return null,
        };
    }

    /// The pattern as an element places it: `box` its bounding box's units, null for
    /// one of no width or height, `ctm` its transform to the page, `viewport` its
    /// lengths'. Null for one that paints nothing: a tile of no width or height (13.3:
    /// "a value of zero disables rendering of the element"), one of units of a box the
    /// element hasn't, or one placed past any number.
    fn look(
        pattern: *const Pattern,
        box: ?Matrix,
        ctm: Matrix,
        viewport: svg_style.Viewport,
    ) ?Look {
        if (box) |units| assert(units.a > 0); // As `svg_paint.Placed.box_units` gives it
        if (box) |units| assert(units.d > 0);
        // Units of a box there isn't: nothing to be of (7.11)
        if (box == null and (pattern.in_box or pattern.content_in_box)) return null;
        const units = box orelse Matrix{};
        const x = pattern.side(pattern.x, units.a, viewport.width) orelse return null;
        const y = pattern.side(pattern.y, units.d, viewport.height) orelse return null;
        const width = pattern.side(pattern.width, units.a, viewport.width) orelse return null;
        const height = pattern.side(pattern.height, units.d, viewport.height) orelse return null;
        if (!(width > 0) or !(height > 0)) return null;
        const corner: [2]f32 = if (pattern.in_box) .{ units.e, units.f } else .{ 0, 0 };
        const cell: Matrix = .{ .a = width, .d = height, .e = corner[0] + x, .f = corner[1] + y };
        // Its content lies from its tile's corner, whatever its units, as every browser
        // lays it
        var content: Matrix = .{};
        var inner = viewport;
        if (pattern.view_box) |view| {
            assert(!pattern.content_in_box);
            const placed = svg_header.placement(view, pattern.fit, width, height);
            content = svg_path.placement_matrix(placed);
            inner = .{ .width = view.width, .height = view.height };
        } else if (pattern.content_in_box) content = .{ .a = units.a, .d = units.d };
        const found: Look = .{
            .to_device = cell.then(pattern.transform).then(ctm),
            .content = content.then(.{ .a = 1 / width, .d = 1 / height }),
            .viewport = inner,
        };
        return if (finite(&found.to_device) and finite(&found.content)) found else null;
    }

    /// One of its lengths in user units: a share of the box's side `box_side`, or a
    /// length, a percentage of `whole`. Null past what a float holds.
    fn side(pattern: *const Pattern, given: numbers.Length, box_side: f32, whole: f32) ?f32 {
        if (!pattern.in_box) return given.px(numbers.font_size_default, whole);
        const sized = given.share() * box_side;
        return if (std.math.isFinite(sized)) sized else null;
    }
};

/// A pattern as it's placed: its cell, the unit square, to the device's pixels, its
/// content to its cell, and the viewport its content's lengths are of.
const Look = struct {
    to_device: Matrix,
    content: Matrix,
    viewport: svg_style.Viewport,

    /// What tells it from every other look, of pattern `node`'s or another's: its
    /// numbers' bits, as two are alike only where every one is the same.
    fn key(look: *const Look, node: u32) Key {
        assert(finite(&look.to_device));
        assert(finite(&look.content));
        return .{
            .node = node,
            .to_device = @bitCast(numbers_of(&look.to_device)),
            .content = @bitCast(numbers_of(&look.content)),
            .viewport = @bitCast([2]f32{ look.viewport.width, look.viewport.height }),
        };
    }
};

const Key = struct { node: u32, to_device: [6]u32, content: [6]u32, viewport: [2]u32 };

/// A pattern's cell to be drawn before what's painted in it: the pattern, the one whose
/// children are its content, how they lie in the tile's pixels, their viewport, and
/// which of its tile's runs is next (tile.zig `Tile.run_page`).
pub const Cell = struct {
    tile: *tile.Tile,
    pattern: u32,
    content: u32,
    to_pixels: Matrix,
    viewport: svg_style.Viewport,
    run: u32 = 0,
};

/// What painting in a pattern comes to: its tile, a gray in its place, nothing, or its
/// cell to be drawn first, after which it's asked for again.
pub const Ready = union(enum) { tiled: tile.Tiled, gray: u8, nothing, cell: Cell };

/// A cell being drawn: the painter it was begun from, put back as it ends, and the path
/// its own builds, in the room that painter's leaves, and how deeply the clips' masks
/// were saved as it began.
const Drawn = struct { cell: Cell, under: Painter, path: path_mod.Path, saved_depth: u32 };

/// The document's patterns as they're painted in: each read once, each look of one
/// numbered, its tile made once, and the cells being drawn, innermost last.
pub const Patterns = struct {
    doc: *const svg_tree.Document,
    read: std.AutoHashMapUnmanaged(u32, ?Pattern) = .empty,
    looks: std.AutoHashMapUnmanaged(Key, u32) = .empty,
    tiles: tile.Tiles = .{},
    drawn: [cells_max]Drawn = undefined,
    drawn_count: u32 = 0,

    /// An element is about to be painted: one of the picture's own, not of a cell drawn
    /// for one, is done with the tiles of those before it (tile.zig `Tiles.operator`).
    pub fn element_begun(patterns: *Patterns) void {
        assert(patterns.drawn_count <= cells_max);
        if (patterns.drawn_count == 0) patterns.tiles.operator += 1;
    }

    /// What pattern `node` paints in, for an element whose box's units are `box` (null
    /// for one of no width or height), placed by `ctm` in `viewport`.
    pub fn ready(
        patterns: *Patterns,
        painter: *Painter,
        node: u32,
        box: ?Matrix,
        ctm: Matrix,
        viewport: svg_style.Viewport,
    ) error{OutOfMemory}!Ready {
        assert(patterns.drawn_count <= cells_max);
        const pattern = try patterns.pattern_at(painter, node) orelse return .nothing;
        // Inside itself: an error (13.3's references go round), nothing painted
        for (patterns.drawn[0..patterns.drawn_count]) |*drawn| {
            if (drawn.cell.pattern == node) return .nothing;
        }
        const look = pattern.look(box, ctm, viewport) orelse return .nothing;
        const looks = &patterns.looks;
        const found = try looks.getOrPutValue(painter.work, look.key(node), looks.count());
        const page = painter.page;
        // Planned for all of the page, so one tile serves every element it's painted on
        const seen: raster.Box = .{ .x0 = 0, .y0 = 0, .x1 = page.width, .y1 = page.height };
        const planned = tile.Plan.of(found.value_ptr.*, &unit_cell, look.to_device, seen);
        const plan = switch (planned) {
            .planned => |plan| plan,
            .nothing => return .nothing,
            .too_large => return .{ .gray = color.pattern_gray },
        };
        // One not made is one the picture's time ran out on: it paints nothing
        const tiles = &patterns.tiles;
        if (tiles.find(plan)) |made| return .{ .tiled = .{ .tile = made, .gray = null } };
        const flat: Ready = .{ .gray = color.pattern_gray };
        if (patterns.drawn_count == cells_max) return flat;
        if (!painter.raster.holds(plan.x.cell_pixels)) return flat;
        if (!painter.budget.spend(@as(u64, tiles.count) * tile_look_work)) return .nothing;
        const fresh = try tiles.make(painter.work, plan) orelse return flat;
        assert(!fresh.made);
        return .{ .cell = .{
            .tile = fresh,
            .pattern = node,
            .content = pattern.content,
            .to_pixels = look.content.then(plan.cell_matrix()),
            .viewport = look.viewport,
        } };
    }

    /// Pattern `node`, read the first time it's asked for, its attributes and those
    /// along its `href`s charged as they're read: null for one that paints nothing.
    fn pattern_at(patterns: *Patterns, painter: *Painter, node: u32) error{OutOfMemory}!?Pattern {
        const doc = patterns.doc;
        assert(doc.nodes[node].kind == .pattern);
        const found = try patterns.read.getOrPut(painter.work, node);
        if (found.found_existing) return found.value_ptr.*;
        found.value_ptr.* = null;
        var at = node;
        for (0..svg_tree.chain_max) |_| {
            if (!painter.budget.spend(doc.element_work(at))) return null;
            at = doc.by_href(&doc.nodes[at]) orelse break;
        }
        found.value_ptr.* = Pattern.read(doc, node);
        assert(patterns.read.count() > 0);
        return found.value_ptr.*;
    }

    /// `cell`'s run begun: `painter` paints into its page from now on, until `ended`.
    pub fn begun(
        patterns: *Patterns,
        painter: *Painter,
        cell: *const Cell,
    ) error{OutOfMemory}!void {
        assert(patterns.drawn_count < cells_max); // As `ready` checks
        assert(!cell.tile.made);
        const drawn = &patterns.drawn[patterns.drawn_count];
        drawn.* = .{
            .cell = cell.*,
            .under = painter.*,
            .path = painter.path.rest(),
            .saved_depth = painter.masks.depth,
        };
        painter.* = try drawn.under.for_cell(cell.tile.run_page(cell.run), &drawn.path);
        patterns.drawn_count += 1;
    }

    /// The innermost cell's run has ended: the painter it was begun from put back, and
    /// the cell handed back for its next run, or, all of them drawn, its tile made.
    pub fn ended(patterns: *Patterns, painter: *Painter) ?Cell {
        assert(patterns.drawn_count > 0);
        assert(painter.raster.between_shapes());
        patterns.drawn_count -= 1;
        const drawn = &patterns.drawn[patterns.drawn_count];
        assert(painter.masks.depth == drawn.saved_depth); // Its content's clips put back
        painter.counts.deinit(painter.work); // Its own, made with it
        painter.* = drawn.under;
        painter.raster.resize(painter.page.width, painter.page.height);
        var cell = drawn.cell;
        cell.run += 1;
        if (cell.run < cell.tile.plan.run_count()) return cell;
        cell.tile.finish(painter.budget);
        return null;
    }
};

/// The pattern whose children are `node`'s content: the first along its chain that has
/// any (13.3, `xlink:href`); null for none.
fn content_of(doc: *const svg_tree.Document, node: u32) ?u32 {
    assert(node < doc.nodes.len);
    assert(doc.nodes[node].kind == .pattern);
    var at = node;
    for (0..svg_tree.chain_max) |_| {
        const element = &doc.nodes[at];
        if (element.kind != .pattern) return null;
        if (element.first_child != svg_tree.none) return at;
        at = doc.by_href(element) orelse return null;
    }
    return null;
}

/// The length pattern `node` says for `name`, or takes along its chain.
fn length(doc: *const svg_tree.Document, node: u32, name: []const u8) ?numbers.Length {
    return numbers.length_of(doc.chain_attribute(node, name) orelse return null);
}

fn numbers_of(matrix: *const Matrix) [6]f32 {
    return .{ matrix.a, matrix.b, matrix.c, matrix.d, matrix.e, matrix.f };
}

fn finite(matrix: *const Matrix) bool {
    for (numbers_of(matrix)) |number| if (!std.math.isFinite(number)) return false;
    return true;
}
