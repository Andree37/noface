//! An SVG picture drawn into grays (SVG 1.1 Second Edition), the static part of it books
//! use, its elements as svg_walk.zig goes through them, drawn by the painter a PDF's page
//! is drawn by (painter.zig: the one rasterizer, its strokes, clips, shadings,
//! transparency groups and pictures): `svg`,
//! `g`, `a`, `switch` (its first child noface draws, 5.8.2), `use` of an element or a
//! `symbol` (5.6, 5.5), `defs`, the shapes and paths (8, 9), `text` (svg_text.zig),
//! `image` of a picture noface decodes (5.7), each with its transform (7), its style
//! (svg_style.zig), its fill and stroke in a colour, a gradient or a pattern (11, 13,
//! svg_paint.zig, svg_pattern.zig), its
//! `clip-path` of shapes (14.3.5) and its `opacity` (14.5, a group of its own when it's
//! less than whole). The root's viewport is the picture's size, its view box placed in
//! it as `preserveAspectRatio` says (7.7, 7.8), as a nested `svg`'s and a `symbol`'s are
//! in theirs, each clipping to it (14.3.3). Nothing is drawn for scripting, animation,
//! filters, masks, markers or `foreignObject` (svg_tree.zig leaves them out);
//! an `image` of another SVG, an `objectBoundingBox` clip on a group, and `opacity` past
//! the groups drawn inside each other (transparency.zig's depth) are drawn without.
//!
//! Untrusted, it's bounded: the document's elements and depth (svg_tree.zig), a path's
//! commands (svg_path.zig), what's inside what (svg_walk.zig), patterns
//! painted in inside patterns (svg_pattern.zig `cells_max`), the memory
//! a page's drawing takes (`work_bytes`), and the work it does: a page's budget
//! (page_work.zig), each element's attributes and style rules read charged to it with
//! everything the painter does, past which the rest isn't drawn. A damaged file draws as
//! far as it reads; one that isn't an SVG, or whose memory runs out, is no picture.
const std = @import("std");
const assert = std.debug.assert;
const decoded = @import("../gfx/decoded.zig");
const rows = @import("../gfx/rows.zig");
const Budget = @import("../gfx/work_budget.zig").Budget;
const Box = @import("../pdf/matrix.zig").Box;
const book = @import("../model/book.zig");
const inflate = @import("../base/inflate.zig");
const memory = @import("../base/memory.zig");
const Page = @import("../gfx/page.zig").Page;
const png_write = @import("../gfx/png_write.zig");
const raster = @import("../gfx/raster.zig");
const image = @import("../gfx/image.zig");
const decoder_memory = @import("../gfx/decoder_memory.zig");
const workspace = @import("../gfx/workspace.zig");
const svg_header = @import("../gfx/svg_header.zig");
const page_work = @import("page_work.zig");
const painter_mod = @import("painter.zig");
const path_mod = @import("path.zig");
const picture = @import("picture.zig");
const transparency = @import("transparency.zig");
const color = @import("color.zig");
const svg_paint = @import("svg_paint.zig");
const svg_path = @import("svg_path.zig");
const svg_pattern = @import("svg_pattern.zig");
const svg_style = @import("svg_style.zig");
const svg_text = @import("svg_text.zig");
const svg_tree = @import("svg_tree.zig");
const svg_walk = @import("svg_walk.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;
const length_of = svg_walk.length_of;
const own_transform = svg_walk.own_transform;
const Painter = painter_mod.Painter;
const Paint = painter_mod.Paint;
const Clip = painter_mod.Clip;
const Style = svg_style.Style;
const Viewport = svg_style.Viewport;
const Node = svg_tree.Node;

/// The memory one SVG's drawing takes besides its raster and rooms: what a PDF page's
/// drawing is given (its content, fonts and pictures), here the document's tree, its
/// gradients, clips, layers and pictures. Made once a picture in the decoders' memory,
/// as a picture is decoded there, and let go of whole as it's drawn.
const work_bytes: u32 = page_work.page_work_bytes;

comptime {
    // A screen's raster and rooms are made apart from it, so it's all a page's
    assert(work_bytes >= page_work.device_pixels_most);
}

pub const Error = error{ OutOfMemory, Undecodable };

/// An SVG as a book keeps it: its bytes, deflated or not (`inflate_to`, as a picture's),
/// and the pictures its `<image>` elements name, read by the book (model/book.zig
/// `Part`); and, written into a chapter, the chapter's style sheets, the one document they
/// make sharing one cascade (6.4).
pub const Source = struct {
    bytes: []const u8,
    inflate_to: ?u32 = null,
    parts: []const book.Part = &.{},
    styles: []const []const u8 = &.{},

    /// An SVG among a book's pictures.
    pub fn of(kept: *const book.Image) Source {
        assert(kept.svg);
        assert(kept.width > 0); // As the book read its size
        return .{
            .bytes = kept.data,
            .inflate_to = kept.inflate_to,
            .parts = kept.parts,
            .styles = kept.styles,
        };
    }
};

/// The memory `draw` takes for itself drawing a picture `width` wide, besides the
/// pictures it draws: its work, and its raster's band as wide.
fn own_bytes_at(width: u32) u64 {
    assert(width > 0);
    const bytes = work_bytes + painter_mod.Raster.bytes(width, painter_mod.raster_rows);
    assert(bytes > work_bytes);
    return bytes;
}

/// The widest picture `draw` draws in memory of `limit`: its own memory, which grows
/// with its width, under the limit, so the pictures it draws are lent some. None when
/// not even a pixel's width fits.
pub fn width_most(limit: u64) u32 {
    assert(limit <= workspace.bytes_max); // No picture's drawing is lent more
    // Past this, the band's cells alone, four bytes each, are more than the limit
    const cells_past: u32 = @intCast(limit / (@sizeOf(f32) * painter_mod.raster_rows) + 1);
    var fits: u32 = 0;
    var past: u32 = cells_past;
    assert(own_bytes_at(past) >= limit);
    // The widths between halved each turn: `fits` fits, `past` doesn't
    for (0..@bitSizeOf(u32) + 1) |_| {
        if (past - fits <= 1) break;
        const middle = fits + (past - fits) / 2;
        if (own_bytes_at(middle) < limit) fits = middle else past = middle;
    } else unreachable; // Halving a u32's range ends within its bits
    assert(fits == 0 or own_bytes_at(fits) < limit);
    return fits;
}

/// The SVG in `source` drawn at `size` on white, its root's viewport that size, its
/// grays in `out`, which the caller owns. No wider than `width_most` of the memory
/// lent. `Undecodable` for one that isn't an SVG, or
/// won't inflate; `OutOfMemory` for one whose drawing can't be given its memory now,
/// which may come later. Its own memory running short as it's drawn leaves it drawn
/// as far as it got, as memory that's always the same size will be short again. Its
/// own memory, and the pictures' it draws decoded, come from `memory_in`.
pub fn draw(
    out: std.mem.Allocator,
    memory_in: workspace.Memory,
    source: *const Source,
    size: rows.Size,
) Error![]u8 {
    assert(size.width > 0);
    assert(size.height > 0);
    // A picture shown, of a screen's pixels or a viewer's at the most: they fit 32 bits
    assert(@as(u64, size.width) * size.height <= std.math.maxInt(u32));
    const parent = memory_in.parent;
    // Its own memory taken first, the pictures it draws decoded in what's left of the
    // limit lent: one too large for that is decoded smaller, never short of memory
    // that's taken by the drawing itself
    assert(size.width <= width_most(memory_in.limit));
    const own_bytes = own_bytes_at(size.width);
    assert(own_bytes < memory_in.limit);
    const for_pictures: workspace.Memory = .{
        .parent = parent,
        .limit = memory_in.limit - own_bytes,
    };
    const block = try parent.alloc(u8, work_bytes);
    defer parent.free(block);
    var fixed: std.heap.FixedBufferAllocator = .init(block);
    const work = fixed.allocator();
    var budget: Budget = .{ .left = page_work.page_work_max };
    const doc = try document(work, try markup(work, source), source.styles, &budget);
    const pixels = try out.alloc(u8, size.width * size.height);
    errdefer out.free(pixels);
    @memset(pixels, std.math.maxInt(u8));
    const page: Page = .{
        .buf = pixels,
        .width = size.width,
        .height = size.height,
        .stride = size.width,
    };
    var lent = painter_mod.Raster.init(parent, size.width, painter_mod.raster_rows) catch
        return error.OutOfMemory;
    defer lent.deinit(parent);
    lent.raster.resize(size.width, size.height); // Its band moves down the picture
    var masks: painter_mod.Masks = .{};
    var painter = Painter.init(.{
        .page = page,
        .raster = &lent.raster,
        .rooms = &lent.rooms,
        .masks = &masks,
        .work = work,
        .decoders = for_pictures,
        .budget = &budget,
    }) catch return pixels; // No room for its rows' counts: blank, as drawn so far
    // Its frames, a few hundred kilobytes, in its own memory rather than on the stack
    const walk = work.create(svg_walk.Walk) catch return pixels;
    walk.* = .{ .doc = &doc, .budget = &budget };
    const drawing = work.create(Drawing) catch return pixels;
    drawing.* = .{
        .walk = walk,
        .painter = &painter,
        .servers = .init(&doc),
        .parts = source.parts,
        .text_room = .init(work),
    };
    // Drawn as far as its memory went
    drawing.run(size) catch |err| switch (err) {
        error.OutOfMemory => {},
    };
    assert(lent.raster.between_shapes());
    return pixels;
}

/// The SVG in `data` read into `work`, its rules and its chapter's, `styles`, charged to
/// `budget`.
pub fn document(
    work: std.mem.Allocator,
    data: []const u8,
    styles: []const []const u8,
    budget: *Budget,
) Error!svg_tree.Document {
    // A tree past what its memory holds never fits
    const parsed = svg_tree.parse(work, data, styles, budget) catch
        return error.Undecodable;
    const doc = parsed orelse return error.Undecodable;
    assert(doc.nodes.len > 0);
    assert(doc.nodes[0].kind == .svg);
    return doc;
}

/// The SVG's own bytes: as they are, or inflated into `work`.
pub fn markup(work: std.mem.Allocator, source: *const Source) Error![]const u8 {
    assert(source.bytes.len <= std.math.maxInt(u32)); // A file of a book's, or a part of one
    const size = source.inflate_to orelse return source.bytes;
    if (size > work_bytes / 2) return error.Undecodable; // Past what a picture holds
    const inflated = work.alloc(u8, size) catch return error.Undecodable;
    inflate.exact(source.bytes, inflated) catch return error.Undecodable;
    assert(inflated.len == size);
    return inflated;
}

/// What an element drawn has set that's undone as it ends: the clip it narrowed, and
/// the group it's drawn in, with the paint that lays it; and whether it's a pattern whose
/// content is drawn into its tile, the innermost of `Patterns.drawn`.
const Opened = struct {
    clip: Clip,
    clipped: bool = false,
    group: ?Paint = null,
    is_cell: bool = false,
};

/// Where a shape, a text or an image is drawn, and the clip it's drawn in: its parent's.
const Placing = struct { placed: *const svg_walk.Placed, within: Clip };

const Drawing = struct {
    painter: *Painter,
    servers: svg_paint.Servers,
    layers: transparency.Layers = .{},
    parts: []const book.Part,
    /// Each part's grays, made the first time it's drawn: null for one that won't decode.
    decoded: std.AutoHashMapUnmanaged(u32, ?decoded.Gray) = .empty,
    /// What laying a text out takes, the same room for every text and each time one is
    /// laid out again: `Painter.work` takes back only the last of what it lent, and a text's
    /// patterns are kept in it past the text.
    text_room: std.heap.ArenaAllocator,
    /// The walk whose steps it draws, and what each element entered in it opened.
    walk: *svg_walk.Walk,
    kept: [svg_walk.frames_max]Opened = undefined,

    /// The document drawn from its root, filling `size`: each element entered, its clip
    /// and opacity opened, those entered in it, its shapes, texts and images drawn, and
    /// what it opened closed as it ends.
    fn run(drawing: *Drawing, size: rows.Size) error{OutOfMemory}!void {
        const walk = drawing.walk;
        const root = walk.start(size) orelse return;
        drawing.kept[0] = try drawing.enter(&root, drawing.page_clip());
        // Bounded: each step is an element, which spends some of the budget, or its end
        while (walk.next()) |step| switch (step) {
            .entered => |*entered| {
                const at = walk.count - 1;
                assert(at > 0); // In another, the root at least
                drawing.kept[at] = try drawing.enter(entered, drawing.kept[at - 1].clip);
            },
            .leaf => |*leaf| try drawing.draw_leaf(leaf, drawing.kept[walk.count - 1].clip),
            .ended => try drawing.ended(&drawing.kept[walk.count]),
        };
        assert(walk.count == 0);
    }

    /// What an element entered opens in the clip `within`: its own clip and opacity, and
    /// its viewport's bounds.
    fn enter(
        drawing: *Drawing,
        entered: *const svg_walk.Entered,
        within: Clip,
    ) error{OutOfMemory}!Opened {
        const placed = &entered.placed;
        assert(placed.style.displayed);
        const opened = try drawing.open(&placed.style, null, within, placed.ctm, placed.viewport);
        const bounds = entered.clipped orelse return opened;
        return drawing.clip_box(opened, bounds.box, bounds.ctm);
    }

    /// An element's children have ended: what it opened is closed, and a pattern's cell
    /// drawn again for its next run while the picture's time lasts.
    fn ended(drawing: *Drawing, opened: *const Opened) error{OutOfMemory}!void {
        assert(drawing.painter.raster.between_shapes());
        const is_cell = opened.is_cell;
        drawing.close(opened);
        if (!is_cell) return;
        const next = drawing.servers.patterns.ended(drawing.painter) orelse return;
        assert(next.run > 0);
        try drawing.cell_run(&next);
    }

    /// A shape, a text or an image drawn in the clip `within`.
    fn draw_leaf(
        drawing: *Drawing,
        leaf: *const svg_walk.Leaf,
        within: Clip,
    ) error{OutOfMemory}!void {
        const element = leaf.element;
        const node = &drawing.walk.doc.nodes[element];
        const placing: Placing = .{ .placed = &leaf.placed, .within = within };
        switch (node.kind) {
            .text => try drawing.text(element, &placing),
            .image => try drawing.placed_image(node, &placing),
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => {
                try drawing.shape(element, &placing);
            },
            // Entered, or never drawn alone: no leaf is one
            .svg, .g, .a, .@"switch", .symbol, .defs, .use, .tspan => unreachable,
            .clip_path, .linear_gradient, .radial_gradient, .stop => unreachable,
            .pattern, .chars => unreachable,
        }
        assert(drawing.painter.raster.between_shapes());
    }

    /// The clip of all of the page the painter paints into.
    fn page_clip(drawing: *const Drawing) Clip {
        const page = drawing.painter.page;
        assert(page.width > 0);
        assert(page.height > 0);
        return .{ .x0 = 0, .y0 = 0, .x1 = page.width, .y1 = page.height };
    }

    /// Element `child` of the frame on top is painted in a pattern whose `cell` isn't
    /// drawn yet: the cell drawn next, by a frame of its own, then the element, from its
    /// start.
    fn cell_first(
        drawing: *Drawing,
        child: u32,
        cell: *const svg_pattern.Cell,
    ) error{OutOfMemory}!void {
        const walk = drawing.walk;
        assert(walk.count > 0);
        assert(cell.run == 0);
        walk.repeat(child);
        try drawing.cell_run(cell);
    }

    /// A run of a pattern's cell (13.3): its content's children drawn into its tile's
    /// pixels, in the style of where the pattern is written, not where it's painted
    /// (13.3: "inherit from their ancestors"). Not begun, its tile left unmade and
    /// painting nothing, past the frames or the picture's time.
    fn cell_run(drawing: *Drawing, cell: *const svg_pattern.Cell) error{OutOfMemory}!void {
        const walk = drawing.walk;
        assert(walk.doc.nodes[cell.content].kind == .pattern);
        if (!walk.enter_apart(cell.content, cell.to_pixels, cell.viewport)) return;
        try drawing.servers.patterns.begun(drawing.painter, cell);
        drawing.kept[walk.count - 1] = .{ .clip = drawing.page_clip(), .is_cell = true };
        assert(drawing.painter.raster.between_shapes());
    }

    /// A shape (8, 9): its geometry's box read first, for what its paint and clip may
    /// be in units of; then filled, then stroked, each as its style says. One painted in
    /// a pattern waits for the pattern's cell to be drawn (`cell_first`).
    fn shape(drawing: *Drawing, element: u32, placing: *const Placing) error{OutOfMemory}!void {
        const node = &drawing.walk.doc.nodes[element];
        assert(is_shape(node.kind));
        const placed = placing.placed;
        const style = &placed.style;
        if (!style.visible) return;
        const viewport = placed.viewport;
        var bounds: svg_path.Bounds = .{};
        geometry(node, style, viewport, &bounds);
        const box = bounds.box();
        const painted: svg_paint.Placed = .{ .box = box, .ctm = placed.ctm, .viewport = viewport };
        const painter = drawing.painter;
        const servers = &drawing.servers;
        servers.patterns.element_begun();
        const fill = switch (try servers.ready(painter, style.fill, style.fill_opacity, &painted)) {
            .ink => |inked| inked,
            .nothing => null,
            .cell => |cell| return drawing.cell_first(element, &cell),
        };
        // A stroke of no width is none (11.4)
        const stroked: svg_style.Painting = if (style.stroke_width > 0) style.stroke else .none;
        const opacity = style.stroke_opacity;
        const stroke = switch (try servers.ready(painter, stroked, opacity, &painted)) {
            .ink => |inked| inked,
            .nothing => null,
            .cell => |cell| return drawing.cell_first(element, &cell),
        };
        if (fill == null and stroke == null) return;
        const within = placing.within;
        const opened = try drawing.open(style, box, within, placed.ctm, viewport);
        defer drawing.close(&opened);
        var pen: svg_path.Pen = .{
            .path = painter.path,
            .budget = painter.budget,
            .ctm = placed.ctm,
        };
        geometry(node, style, viewport, &pen);
        var paint: Paint = .{ .clip = opened.clip, .line_width = style.stroke_width };
        if (fill) |inked| {
            paint.fill = inked.ink;
            paint.fill_alpha = inked.alpha;
            painter.fill(style.fill_rule, &paint);
        }
        if (stroke) |inked| drawing.stroke_path(&paint, style, inked, placed.ctm);
        painter.path.clear();
        assert(painter.raster.between_shapes());
    }

    /// The path built stroked in `inked`, as `style` draws its lines.
    fn stroke_path(
        drawing: *Drawing,
        paint: *Paint,
        style: *const Style,
        inked: svg_paint.Inked,
        ctm: Matrix,
    ) void {
        assert(style.stroke_width > 0);
        assert(paint.line_width == style.stroke_width);
        paint.stroke = inked.ink;
        paint.stroke_alpha = inked.alpha;
        paint.cap = style.cap;
        paint.join = style.join;
        paint.miter_limit = style.miter_limit;
        paint.dashes = style.dashes;
        paint.dash_count = style.dash_count;
        paint.dash_phase = style.dash_offset;
        var dashes: [path_mod.dash_max]f32 = undefined;
        const stroke = painter_mod.stroke_of(paint, ctm, &dashes);
        drawing.painter.stroke(drawing.painter.path, stroke, paint);
    }

    /// `text` (10), once the patterns it's painted in have their cells drawn.
    fn text(drawing: *Drawing, node: u32, placing: *const Placing) error{OutOfMemory}!void {
        drawing.servers.patterns.element_begun();
        const cell = try drawing.text_drawn(node, placing) orelse return;
        try drawing.cell_first(node, &cell);
        assert(drawing.painter.raster.between_shapes());
    }

    /// `text` `node` drawn by svg_text.zig, laid out in the texts' room: nothing of it,
    /// but a pattern's cell handed back, where that's to be drawn first.
    fn text_drawn(
        drawing: *Drawing,
        node: u32,
        placing: *const Placing,
    ) error{OutOfMemory}!?svg_pattern.Cell {
        assert(drawing.walk.doc.nodes[node].kind == .text);
        const placed = placing.placed;
        const style = &placed.style;
        const within = placing.within;
        const opened = try drawing.open(style, null, within, placed.ctm, placed.viewport);
        defer drawing.close(&opened);
        // The text before is drawn, or waits for its pattern and is laid out again
        _ = drawing.text_room.reset(.retain_capacity);
        const painting: svg_text.Painting = .{
            .setting = .{
                .doc = drawing.walk.doc,
                .budget = drawing.painter.budget,
                .scratch = drawing.text_room.allocator(),
                .viewport = placed.viewport,
            },
            .painter = drawing.painter,
            .servers = &drawing.servers,
            .clip = opened.clip,
            .ctm = placed.ctm,
        };
        return svg_text.draw(&painting, node, style);
    }

    /// `image` (5.7): the part its `href` names, a decoded picture's grays, placed in its
    /// viewport as its `preserveAspectRatio` says, clipped to it when it covers it.
    fn placed_image(
        drawing: *Drawing,
        node: *const Node,
        placing: *const Placing,
    ) error{OutOfMemory}!void {
        assert(node.kind == .image);
        const style = &placing.placed.style;
        const ctm = placing.placed.ctm;
        const index = drawing.part_of(node) orelse return;
        const own = drawing.parts[index].image;
        assert(own.width > 0); // As the book read its size
        const whole = placing.placed.viewport;
        const own_width: f32 = @floatFromInt(own.width);
        const own_height: f32 = @floatFromInt(own.height);
        const x = length_of(node, "x", style, whole.width, 0);
        const y = length_of(node, "y", style, whole.height, 0);
        const width = length_of(node, "width", style, whole.width, own_width);
        const height = length_of(node, "height", style, whole.height, own_height);
        if (!(width > 0) or !(height > 0) or !style.visible) return;
        const scale = ctm.scale();
        const gray = try drawing.decoded_part(index, width * scale, height * scale) orelse return;
        const box: Box = .{ .x0 = x, .y0 = y, .x1 = x + width, .y1 = y + height };
        var opened = try drawing.open(style, box, placing.within, ctm, whole);
        defer drawing.close(&opened);
        const fit = svg_header.fit_of(node.attribute("preserveAspectRatio") orelse "");
        if (fit.slice) opened = try drawing.clip_box(opened, box, ctm);
        const view: svg_header.ViewBox = .{
            .x = 0,
            .y = 0,
            .width = own_width,
            .height = own_height,
        };
        const placed = svg_header.placement(view, fit, width, height);
        // The picture's unit square, its first row at its top, onto its place
        const unit: Matrix = .{
            .a = own_width * placed.scale_x,
            .d = -own_height * placed.scale_y,
            .e = x + placed.move_x,
            .f = y + placed.move_y + own_height * placed.scale_y,
        };
        const paint: Paint = .{ .clip = opened.clip };
        const at = unit.then(ctm);
        try picture.draw_grays(drawing.painter, at, &paint, gray.pixels, gray.width, gray.height);
    }

    /// The part an `image`'s `href` names, as the book read it.
    fn part_of(drawing: *const Drawing, node: *const Node) ?u32 {
        const href = node.attribute("href") orelse return null;
        for (drawing.parts, 0..) |part, index| {
            if (std.mem.eql(u8, part.href, href)) return @intCast(index);
        }
        return null;
    }

    /// Part `index`'s grays, decoded the first time to fit `width` by `height` pixels,
    /// at least one each way: null for one that won't decode, another SVG among them.
    fn decoded_part(
        drawing: *Drawing,
        index: u32,
        width: f32,
        height: f32,
    ) error{OutOfMemory}!?decoded.Gray {
        assert(index < drawing.parts.len);
        const found = try drawing.decoded.getOrPut(drawing.painter.work, index);
        if (found.found_existing) return found.value_ptr.*;
        found.value_ptr.* = null;
        const own = drawing.parts[index].image;
        const box: rows.Size = .{ .width = whole_pixels(width), .height = whole_pixels(height) };
        const encoded: image.Encoded = .{ .bytes = own.data, .inflate_to = own.inflate_to };
        const painter = drawing.painter;
        const decoding = image.decode_fitted(painter.work, painter.decoders, encoded, box);
        const gray = decoding catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Undecodable => return null,
        };
        found.value_ptr.* = gray;
        assert(gray.width <= box.width);
        return gray;
    }

    /// What an element opens before it's drawn: its clip path (14.3.5) narrowing the
    /// clip `within`, its lengths of `viewport`, the one the element is in; then, its
    /// opacity less than whole, a group it's drawn in (14.5).
    fn open(
        drawing: *Drawing,
        style: *const Style,
        box: ?Box,
        within: Clip,
        ctm: Matrix,
        viewport: Viewport,
    ) error{OutOfMemory}!Opened {
        assert(drawing.painter.raster.between_shapes());
        var opened: Opened = .{ .clip = within };
        if (style.clip_path) |id| opened = try drawing.clip_path(opened, id, box, ctm, viewport);
        const layers = &drawing.layers;
        // Past the groups the layers hold, drawn straight, its opacity left out
        if (style.opacity < 1 and layers.holds_another()) {
            const under: Paint = .{ .clip = opened.clip, .fill_alpha = style.opacity };
            var inner = under;
            try layers.group_begun(drawing.painter, &inner, false);
            opened.group = under;
        }
        assert(opened.clip.x1 <= drawing.painter.page.width);
        return opened;
    }

    /// What `open` opened, ended: the group put back, the clip's masks let go of.
    fn close(drawing: *Drawing, opened: *const Opened) void {
        assert(drawing.painter.raster.between_shapes());
        if (opened.group) |*under| drawing.layers.group_ended(drawing.painter, under);
        if (opened.clipped) drawing.painter.masks.restore();
        assert(drawing.painter.path.contours.items.len == 0);
    }

    /// The clip narrowed by the `clipPath` `id` names (14.3.5): its shapes' union, each
    /// through its own transform and the clip path's, in user space or the element's
    /// box (`clipPathUnits`), their lengths of `viewport`; left as it is for one that
    /// names none, or of a box the element hasn't.
    fn clip_path(
        drawing: *Drawing,
        opened: Opened,
        id: []const u8,
        box: ?Box,
        ctm: Matrix,
        viewport: Viewport,
    ) error{OutOfMemory}!Opened {
        assert(id.len > 0);
        const doc = drawing.walk.doc;
        const clip_node = doc.by_id(id) orelse return opened;
        const node = &doc.nodes[clip_node];
        if (node.kind != .clip_path) return opened;
        var units: Matrix = .{};
        const said = node.attribute("clipPathUnits") orelse "";
        if (std.mem.eql(u8, said, "objectBoundingBox")) {
            const reach = box orelse return opened;
            units = .{
                .a = reach.x1 - reach.x0,
                .d = reach.y1 - reach.y0,
                .e = reach.x0,
                .f = reach.y0,
            };
        }
        const placed = own_transform(node).then(units).then(ctm);
        const rule = drawing.clip_shapes(clip_node, placed, viewport);
        const made = try drawing.narrowed(opened, rule);
        assert(made.clipped);
        return made;
    }

    /// The clip path's shapes made one path, each through its own transform and
    /// `placed`, their lengths of `viewport`: the clip rule of its first, or nonzero.
    fn clip_shapes(
        drawing: *Drawing,
        clip_node: u32,
        placed: Matrix,
        viewport: Viewport,
    ) raster.Rule {
        const doc = drawing.walk.doc;
        assert(doc.nodes[clip_node].kind == .clip_path);
        var rule: ?raster.Rule = null;
        var child = doc.nodes[clip_node].first_child;
        for (0..svg_tree.elements_max) |_| {
            if (child == svg_tree.none) break;
            const element = child;
            const node = &doc.nodes[element];
            child = node.next_sibling;
            if (!is_shape(node.kind)) continue;
            const style = doc.style_of(element, &.{}, viewport, drawing.painter.budget);
            if (!style.displayed) continue;
            var pen: svg_path.Pen = .{
                .path = drawing.painter.path,
                .budget = drawing.painter.budget,
                .ctm = own_transform(node).then(placed),
            };
            geometry(node, &style, viewport, &pen);
            if (rule == null) rule = style.clip_rule;
        }
        assert(drawing.painter.raster.between_shapes());
        return rule orelse .nonzero;
    }

    /// The clip narrowed to the box `bounds` through `ctm`: a viewport's, or a picture's
    /// that covers it.
    fn clip_box(
        drawing: *Drawing,
        opened: Opened,
        bounds: Box,
        ctm: Matrix,
    ) error{OutOfMemory}!Opened {
        assert(bounds.x0 <= bounds.x1);
        var pen: svg_path.Pen = .{
            .path = drawing.painter.path,
            .budget = drawing.painter.budget,
            .ctm = ctm,
        };
        const size = [2]f32{ bounds.x1 - bounds.x0, bounds.y1 - bounds.y0 };
        svg_path.rectangle(&pen, .{ bounds.x0, bounds.y0 }, size, .{ 0, 0 });
        const made = try drawing.narrowed(opened, .nonzero);
        assert(made.clipped);
        return made;
    }

    /// The clip narrowed by the path built, by `rule`, its masks saved to be let go of as
    /// the element ends.
    fn narrowed(drawing: *Drawing, opened: Opened, rule: raster.Rule) error{OutOfMemory}!Opened {
        const painter = drawing.painter;
        var made = opened;
        if (!made.clipped) painter.masks.save();
        made.clipped = true;
        made.clip = try painter.clip_to(opened.clip, rule);
        painter.path.clear();
        // Narrowed, to nothing as far as past it: never wider
        assert(made.clip.x0 >= opened.clip.x0);
        assert(made.clip.x0 <= made.clip.x1);
        return made;
    }
};

fn is_shape(kind: svg_tree.Kind) bool {
    return switch (kind) {
        .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => true,
        .svg, .g, .a, .@"switch", .symbol, .defs, .use, .text, .tspan, .image => false,
        .clip_path, .linear_gradient, .radial_gradient, .stop, .pattern, .chars => false,
    };
}

/// A shape's geometry (8.3, 9) drawn with `pen`, its lengths' percentages of
/// `viewport`.
fn geometry(node: *const Node, style: *const Style, viewport: Viewport, pen: anytype) void {
    assert(is_shape(node.kind));
    assert(style.font_size >= 0); // Its ems' size
    const w = viewport.width;
    const h = viewport.height;
    switch (node.kind) {
        .path => svg_path.path_data(pen, node.attribute("d") orelse ""),
        .rect => rect_geometry(node, style, viewport, pen),
        .circle, .ellipse => {
            const x = length_of(node, "cx", style, w, 0);
            const y = length_of(node, "cy", style, h, 0);
            const r = length_of(node, "r", style, viewport.diagonal(), 0);
            const radii = if (node.kind == .circle)
                [2]f32{ r, r }
            else
                [2]f32{ length_of(node, "rx", style, w, 0), length_of(node, "ry", style, h, 0) };
            svg_path.ellipse_shape(pen, .{ x, y }, radii);
        },
        .line => {
            pen.move_to(length_of(node, "x1", style, w, 0), length_of(node, "y1", style, h, 0));
            pen.line_to(length_of(node, "x2", style, w, 0), length_of(node, "y2", style, h, 0));
        },
        .polyline => _ = svg_path.polyline(pen, node.attribute("points") orelse ""),
        .polygon => svg_path.polygon(pen, node.attribute("points") orelse ""),
        // Only shapes have geometry, as asserted above
        .svg, .g, .a, .@"switch", .symbol, .defs, .use, .text, .tspan, .image => unreachable,
        .clip_path, .linear_gradient, .radial_gradient, .stop, .pattern, .chars => unreachable,
    }
}

/// A `rect`'s geometry (9.2), one radius given the other's too.
fn rect_geometry(node: *const Node, style: *const Style, viewport: Viewport, pen: anytype) void {
    assert(node.kind == .rect);
    const w = viewport.width;
    const h = viewport.height;
    const corner = [2]f32{ length_of(node, "x", style, w, 0), length_of(node, "y", style, h, 0) };
    const size = [2]f32{
        length_of(node, "width", style, w, 0),
        length_of(node, "height", style, h, 0),
    };
    // Less than none, as none given is: the other's, or none
    const rx = length_of(node, "rx", style, w, -1);
    const ry = length_of(node, "ry", style, h, -1);
    const radii = [2]f32{ if (rx < 0) @max(ry, 0) else rx, if (ry < 0) @max(rx, 0) else ry };
    assert(radii[0] >= 0 or std.math.isNan(radii[0]));
    svg_path.rectangle(pen, corner, size, radii);
}

/// A side in whole pixels, one at least and a screen's pixels at the most: what a
/// part's grays are decoded to fit.
fn whole_pixels(side: f32) u32 {
    if (!(side >= 1)) return 1;
    const most: f32 = @floatFromInt(page_work.device_pixels_most);
    const whole: u32 = @intFromFloat(@round(@min(side, most)));
    assert(whole >= 1);
    assert(whole <= page_work.device_pixels_most);
    return whole;
}

/// Draws `svg` at `width` by `height` with decoders' memory of a test's own; the caller
/// frees the grays.
fn test_drawn(svg: []const u8, width: u32, height: u32, parts: []const book.Part) ![]u8 {
    return test_source(&.{ .bytes = svg, .parts = parts }, width, height);
}

/// `source` drawn as `test_drawn` draws.
fn test_source(source: *const Source, width: u32, height: u32) ![]u8 {
    assert(width > 0);
    assert(height > 0);
    const alloc = std.testing.allocator;
    var decoders: memory.Budget = .{ .name = "decoders", .child = alloc, .limit = 256 << 20 };
    decoder_memory.use(&decoders);
    defer decoder_memory.stop_using(&decoders);
    return draw(alloc, decoder_memory.lent(), source, .{ .width = width, .height = height });
}

fn test_gray(pixels: []const u8, width: u32, x: u32, y: u32) u8 {
    return pixels[y * width + x];
}

test "a clip past the picture clips all away, and what's drawn in it is nothing" {
    // Once taken for a clip narrowed within the one around it, which one past it isn't
    const svg = "<svg width='10' height='10'><clipPath id='c'><rect x='50' width='5' " ++
        "height='5'/></clipPath><g clip-path='url(#c)'><rect width='10' height='10'/>" ++
        "<rect width='5' height='5' clip-path='url(#c)'/></g></svg>";
    const pixels = try test_drawn(svg, 10, 10, &.{});
    defer std.testing.allocator.free(pixels);
    for (pixels) |pixel| try std.testing.expectEqual(@as(u8, 255), pixel);
}

test "a megabyte of attributes is read in a picture's time, what's after it drawn" {
    // Once each byte was charged as an attribute is: past a few hundred kilobytes the
    // rest was left out, and past one its price left a 32-bit device's range
    const alloc = std.testing.allocator;
    const data = try alloc.alloc(u8, 1 << 20);
    defer alloc.free(data);
    @memset(data, '1');
    const svg = try std.fmt.allocPrint(alloc, "<svg width='10' height='10'><g id='{s}'/>" ++
        "<rect width='10' height='10'/></svg>", .{data});
    defer alloc.free(svg);
    const pixels = try test_drawn(svg, 10, 10, &.{});
    defer alloc.free(pixels);
    for (pixels) |pixel| try std.testing.expectEqual(@as(u8, 0), pixel);
}

test "the root's clip path clips the picture, its lengths in the root's viewport" {
    // Once its shapes' viewport was looked for in the frames, before the root's was one
    const svg = "<svg width='10' height='10' clip-path='url(#c)'><clipPath id='c'>" ++
        "<rect width='50%' height='10'/></clipPath><rect width='10' height='10'/></svg>";
    const pixels = try test_drawn(svg, 10, 10, &.{});
    defer std.testing.allocator.free(pixels);
    try std.testing.expectEqual(@as(u8, 0), test_gray(pixels, 10, 2, 5));
    try std.testing.expectEqual(@as(u8, 255), test_gray(pixels, 10, 7, 5));
}

test "shapes are filled and stroked where their geometry and transforms put them" {
    const svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="100" height="50">
        \\<style>.dark { fill: black }</style>
        \\<rect class="dark" x="10" y="10" width="30" height="30"/>
        \\<g transform="translate(50 0)"><circle cx="25" cy="25" r="10" fill="#808080"
        \\ stroke="black" stroke-width="4"/></g>
        \\<path d="M0,49 h100" stroke="black" fill="none"/>
        \\</svg>
    ;
    const pixels = try test_drawn(svg, 100, 50, &.{});
    defer std.testing.allocator.free(pixels);
    try std.testing.expectEqual(@as(u8, 0), test_gray(pixels, 100, 25, 25)); // The rectangle
    try std.testing.expectEqual(@as(u8, 255), test_gray(pixels, 100, 5, 5)); // Paper
    const middle = test_gray(pixels, 100, 75, 25); // The circle's gray fill
    try std.testing.expect(middle > 100);
    try std.testing.expect(middle < 160);
    try std.testing.expect(test_gray(pixels, 100, 75, 15) < 64); // Its stroke, at its top
    try std.testing.expect(test_gray(pixels, 100, 50, 49) < 160); // A hairline, a pixel wide
}

test "a view box fills the picture's size, and use, clips, groups and gradients draw" {
    const svg =
        \\<svg viewBox="0 0 10 10"><defs>
        \\<linearGradient id="ramp"><stop offset="0" stop-color="black"/>
        \\<stop offset="1" stop-color="white"/></linearGradient>
        \\<clipPath id="left"><rect width="5" height="10"/></clipPath>
        \\<rect id="square" width="10" height="10"/></defs>
        \\<use href="#square" fill="url(#ramp)" clip-path="url(#left)"/>
        \\<use href="#square" y="5" opacity="0.5"/>
        \\</svg>
    ;
    const pixels = try test_drawn(svg, 40, 40, &.{});
    defer std.testing.allocator.free(pixels);
    // The ramp on the left half, dark at its left; the right half clipped away above
    try std.testing.expect(test_gray(pixels, 40, 1, 2) < 40);
    try std.testing.expect(test_gray(pixels, 40, 18, 2) > test_gray(pixels, 40, 4, 2));
    try std.testing.expectEqual(@as(u8, 255), test_gray(pixels, 40, 30, 2));
    // Half of black over the paper below
    const half = test_gray(pixels, 40, 30, 30);
    try std.testing.expect(half > 110);
    try std.testing.expect(half < 145);
}

test "text is drawn in the stand-in faces where it's placed and anchored" {
    const svg =
        \\<svg width="200" height="40"><text x="100" y="30" font-size="24"
        \\ text-anchor="middle">Hi <tspan font-weight="bold">there</tspan></text></svg>
    ;
    const pixels = try test_drawn(svg, 200, 40, &.{});
    defer std.testing.allocator.free(pixels);
    var left: u32 = 200;
    var right: u32 = 0;
    for (0..40) |y| {
        for (0..200) |x| {
            if (pixels[y * 200 + x] < 128) {
                left = @min(left, @as(u32, @intCast(x)));
                right = @max(right, @as(u32, @intCast(x)));
            }
        }
    }
    try std.testing.expect(left < right); // Ink drawn
    // Centred on 100, a few pixels either way
    try std.testing.expect(@abs(@as(i32, @intCast(left + right)) - 200) < 12);
}

test "an image draws the picture its part holds, placed as it asks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // A 2 by 1 picture, black then white, stretched over the left half
    var grays = [_]u8{ 0, 255 };
    const two: Page = .{ .buf = &grays, .width = 2, .height = 1, .stride = 2 };
    const png = try png_write.gray(arena.allocator(), two, &.{});
    const parts = [_]book.Part{.{
        .href = "p.png",
        .image = .{ .data = png, .width = 2, .height = 1 },
    }};
    const svg = "<svg width='40' height='20'><image href='p.png' width='20' height='20' " ++
        "preserveAspectRatio='none'/><image href='missing.png' x='20' width='20' " ++
        "height='20'/></svg>";
    const pixels = try test_drawn(svg, 40, 20, &parts);
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(test_gray(pixels, 40, 3, 10) < 32); // Its black half
    try std.testing.expect(test_gray(pixels, 40, 16, 10) > 224); // Its white half
    try std.testing.expectEqual(@as(u8, 255), test_gray(pixels, 40, 30, 10)); // None there
}

test "the root's own clip path is of its viewport, as it opens before anything's in it" {
    // Once its clip path's shapes read the viewport of a frame not yet there (found by
    // the SVG fuzzer, seed 7)
    const clipped = "<svg viewBox='0 0 10 10' clip-path='url(#left)'><clipPath id='left'>" ++
        "<rect width='50%' height='100%'/></clipPath><rect width='10' height='10'/></svg>";
    const pixels = try test_drawn(clipped, 10, 10, &.{});
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(test_gray(pixels, 10, 2, 5) < 64); // Inside the clip
    try std.testing.expectEqual(@as(u8, 255), test_gray(pixels, 10, 8, 5)); // Past it
}

test "a length past a float is as good as not given, never a box of no number" {
    // Once, 1e38in was made pixels past a float, and a nested viewport's box from it
    // and its place had no number, failing an assertion
    const svg = "<svg width='10' height='10'><svg x='-1e38in' width='1e38in' " ++
        "height='1e38in'><rect width='1e38in' height='5' stroke-width='1e38in' " ++
        "font-size='1e38in' stroke-dasharray='1e38in 1'/></svg>" ++
        "<rect y='5' width='10' height='1e38in'/></svg>";
    const pixels = try test_drawn(svg, 10, 10, &.{});
    defer std.testing.allocator.free(pixels);
    // A rectangle's side past a float is its default, none: nothing drawn
    for (pixels) |pixel| try std.testing.expectEqual(@as(u8, 255), pixel);
}

test "what isn't an SVG isn't drawn, and a damaged one is drawn as far as it reads" {
    try std.testing.expectError(error.Undecodable, test_drawn("<html/>", 10, 10, &.{}));
    try std.testing.expectError(error.Undecodable, test_drawn("not markup", 10, 10, &.{}));
    const damaged = "<svg viewBox='0 0 10 10'><path d='M0 0 L10 0 L10 10 Z L5' fill='black'/>" ++
        "<g><g><rect width='3' height='3' transform='rotate(oops'/><use href='#self' id='self'/>";
    const pixels = try test_drawn(damaged, 10, 10, &.{});
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(test_gray(pixels, 10, 8, 2) < 64); // The path, up to its error
    try std.testing.expect(test_gray(pixels, 10, 1, 1) < 64); // The rectangle, untransformed
}

/// Expects the gray at `x`, `y` to be `expected`, rounding either way.
fn expect_gray(expected: u8, pixels: []const u8, width: u32, x: u32, y: u32) !void {
    const found = test_gray(pixels, width, x, y);
    if (@abs(@as(i32, found) - expected) <= 1) return;
    std.debug.print("pixel {d}, {d}: {d}, not {d}\n", .{ x, y, found, expected });
    return error.TestExpectedEqual;
}

test "a shape is filled and stroked with a pattern, laid from its box (13.3)" {
    // Its tile a quarter of the box each way, its left half black, its right bare
    const svg = "<svg width='60' height='60'><rect width='60' height='60' fill='#808080'/>" ++
        "<defs><pattern id='p' width='25%' height='0.25' viewBox='0 0 2 2'>" ++
        "<rect width='1' height='2'/></pattern></defs>" ++
        "<rect x='10' y='10' width='40' height='40' fill='url(#p)' fill-opacity='1'/></svg>";
    const pixels = try test_drawn(svg, 60, 60, &.{});
    defer std.testing.allocator.free(pixels);
    const under = test_gray(pixels, 60, 2, 2);
    for (0..4) |column| {
        const left: u32 = @intCast(10 + column * 10);
        try expect_gray(0, pixels, 60, left + 1, 30);
        try expect_gray(0, pixels, 60, left + 4, 11);
        try expect_gray(under, pixels, 60, left + 6, 30); // Bare: what's under shows
        try expect_gray(under, pixels, 60, left + 9, 48);
    }
    try expect_gray(under, pixels, 60, 51, 30); // Past the shape
    const stroked = "<svg width='40' height='40'><pattern id='p' width='4' height='4' " ++
        "patternUnits='userSpaceOnUse'><rect width='4' height='2'/></pattern>" ++
        "<path d='M0 20 H40' stroke-width='16' stroke='url(#p)' stroke-opacity='0.5'/></svg>";
    const lines = try test_drawn(stroked, 40, 40, &.{});
    defer std.testing.allocator.free(lines);
    try expect_gray(128, lines, 40, 20, 13); // Half of black over paper
    try expect_gray(255, lines, 40, 20, 14);
    try expect_gray(128, lines, 40, 20, 16);
    try expect_gray(255, lines, 40, 20, 8); // Past the stroke
}

test "a pattern's place, units, transform and view box put its content (13.3)" {
    // In user units, moved: its content from its tile's corner, 5 across and 3 down
    const placed = "<svg width='20' height='20'><pattern id='p' x='5' y='3' width='10' " ++
        "height='10' patternUnits='userSpaceOnUse'><rect width='2' height='2'/></pattern>" ++
        "<rect width='20' height='20' fill='url(#p)'/></svg>";
    const moved = try test_drawn(placed, 20, 20, &.{});
    defer std.testing.allocator.free(moved);
    for (0..20) |y| for (0..20) |x| {
        const inside = (x + 5) % 10 < 2 and (y + 7) % 10 < 2;
        const want: u8 = if (inside) 0 else 255;
        try expect_gray(want, moved, 20, @intCast(x), @intCast(y));
    };
    // Its content in the box's units, its transform doubling it, taken along two hrefs
    const taken = "<svg width='40' height='40'><pattern id='a' href='#b' " ++
        "patternTransform='scale(2)'/><pattern id='b' xlink:href='#c' width='.25' " ++
        "height='.25'/><pattern id='c' width='1' height='1' " ++
        "patternContentUnits='objectBoundingBox'><rect width='.125' height='1'/></pattern>" ++
        "<rect width='40' height='40' fill='url(#a)'/></svg>";
    const doubled = try test_drawn(taken, 40, 40, &.{});
    defer std.testing.allocator.free(doubled);
    try expect_gray(0, doubled, 40, 1, 20); // Tiles 20 wide, black for 10
    try expect_gray(0, doubled, 40, 8, 20);
    try expect_gray(255, doubled, 40, 12, 20);
    try expect_gray(0, doubled, 40, 28, 39);
    try expect_gray(255, doubled, 40, 38, 1);
}

test "a pattern's content is styled where it's written, not where it's painted (13.3)" {
    const svg = "<svg width='20' height='10'><g fill='white'><pattern id='p' width='1' " ++
        "height='1'><rect width='5' height='10'/><rect x='5' width='5' height='10' " ++
        "fill='black'/></pattern></g><rect width='20' height='10'/><g fill='#808080'>" ++
        "<rect width='20' height='10' fill='url(#p)'/></g></svg>";
    const pixels = try test_drawn(svg, 20, 10, &.{});
    defer std.testing.allocator.free(pixels);
    try expect_gray(255, pixels, 20, 2, 5); // White, its own group's, over the black
    try expect_gray(0, pixels, 20, 7, 5);
}

test "text is filled with a pattern, and a pattern's content with another" {
    const svg = "<svg width='80' height='40'><pattern id='in' width='4' height='4' " ++
        "patternUnits='userSpaceOnUse'><rect width='4' height='2'/></pattern>" ++
        "<pattern id='out' width='80' height='40' patternUnits='userSpaceOnUse'>" ++
        "<rect width='80' height='40' fill='url(#in)'/></pattern>" ++
        "<text y='38' font-size='48' font-weight='bold' fill='url(#out)'>HH</text></svg>";
    const pixels = try test_drawn(svg, 80, 40, &.{});
    defer std.testing.allocator.free(pixels);
    var black: u32 = 0;
    for (0..80) |x| {
        if (test_gray(pixels, 80, @intCast(x), 20) == 0) black += 1; // A row of the pattern's
        try expect_gray(255, pixels, 80, @intCast(x), 22); // A row between
    }
    try std.testing.expect(black > 20); // The letters' stems and bar
    try std.testing.expect(black < 80);
}

test "a pattern in a group half clear is laid with it, and what a pattern can't paint isn't" {
    const svg = "<svg width='20' height='20'><pattern id='p' width='1' height='1'>" ++
        "<rect width='20' height='20'/></pattern><pattern id='none'/>" ++
        "<pattern id='flat' width='0' height='1'><rect width='9' height='9'/></pattern>" ++
        "<defs><rect id='r' width='20' height='10'/></defs>" ++
        "<g opacity='.5'><use href='#r' fill='url(#p)'/></g>" ++
        "<rect y='10' width='20' height='5' fill='url(#none) black'/>" ++
        "<rect y='15' width='20' height='5' fill='url(#flat) black'/></svg>";
    const pixels = try test_drawn(svg, 20, 20, &.{});
    defer std.testing.allocator.free(pixels);
    try expect_gray(128, pixels, 20, 10, 5);
    try expect_gray(255, pixels, 20, 10, 12); // No content, no colour in its place (13.3)
    try expect_gray(255, pixels, 20, 10, 17);
}

test "a chapter's rules style an SVG written into it, before its own" {
    const svg = "<svg width='30' height='10'><style>.b { fill: black }</style>" ++
        "<pattern id='p' width='1' height='.4'><rect width='30' height='2'/></pattern>" ++
        "<rect class='a' width='10' height='10'/><rect class='b' x='10' width='10' " ++
        "height='10'/><rect id='c' x='20' width='10' height='10'/></svg>";
    const styles = "p { margin: 0 } .a { fill: url(#p) } .b, #c { fill: white }";
    const pixels = try test_source(&.{ .bytes = svg, .styles = &.{styles} }, 30, 10);
    defer std.testing.allocator.free(pixels);
    try expect_gray(0, pixels, 30, 5, 1); // The chapter's, in the SVG's own pattern
    try expect_gray(255, pixels, 30, 5, 3);
    try expect_gray(0, pixels, 30, 15, 5); // Of two alike, the SVG's own, the later
    try expect_gray(255, pixels, 30, 25, 5);
    const alone = try test_source(&.{ .bytes = svg }, 30, 10);
    defer std.testing.allocator.free(alone);
    try expect_gray(0, alone, 30, 5, 3); // A file of its own: black, unstyled
    try expect_gray(0, alone, 30, 25, 5);
}

test "patterns going round, in themselves or each other, end, the rest drawn" {
    const svg = "<svg width='20' height='20'>" ++
        "<pattern id='a' href='#b' width='.5' height='.5'/><pattern id='b' href='#a'/>" ++
        "<rect width='5' height='5' fill='url(#a)'/>" ++
        "<pattern id='self' width='1' height='1'><rect width='5' height='5' " ++
        "fill='url(#self) black'/><rect y='5' width='20' height='5'/></pattern>" ++
        "<rect width='20' height='10' fill='url(#self)'/>" ++
        "<pattern id='x' width='1' height='1'><rect width='20' height='10' fill='url(#y)'/>" ++
        "</pattern><pattern id='y' width='1' height='1'><rect width='20' height='10' " ++
        "fill='url(#x)' stroke='url(#y)'/><rect width='5' height='10'/></pattern>" ++
        "<rect y='10' width='20' height='10' fill='url(#x)'/></svg>";
    const pixels = try test_drawn(svg, 20, 20, &.{});
    defer std.testing.allocator.free(pixels);
    try expect_gray(255, pixels, 20, 2, 2); // Itself inside itself: nothing
    try expect_gray(0, pixels, 20, 10, 7); // Beside it, drawn
    try expect_gray(0, pixels, 20, 2, 15); // `y` in `x`, `x` in it nothing
    try expect_gray(255, pixels, 20, 12, 15);
}

test "a pattern written after the root's end is painted in, styled by what it's in" {
    // Once every element was taken to be in the root (found by the SVG fuzzer, seed 11)
    const svg = "<svg width='10' height='10'><rect width='10' height='10' fill='url(#p)'/>" ++
        "</svg><g fill='#808080'><pattern id='p' width='1' height='1'>" ++
        "<rect width='10' height='10'/></pattern></g>";
    const pixels = try test_drawn(svg, 10, 10, &.{});
    defer std.testing.allocator.free(pixels);
    // Its group's gray, neither black nor bare
    try std.testing.expect(test_gray(pixels, 10, 5, 5) > 100);
    try std.testing.expect(test_gray(pixels, 10, 5, 5) < 160);
}

test "a pattern in itself, smaller each time, paints nothing there, never a gray" {
    // Each time in it another look, so none is found drawn: the pattern itself is told
    const svg = "<svg width='40' height='40'><pattern id='p' width='1' height='1' " ++
        "patternContentUnits='objectBoundingBox'><rect width='.9' height='.9' " ++
        "fill='url(#p)'/><rect y='.95' width='1' height='.05'/></pattern>" ++
        "<rect width='40' height='40' fill='url(#p)'/></svg>";
    const pixels = try test_drawn(svg, 40, 40, &.{});
    defer std.testing.allocator.free(pixels);
    try expect_gray(255, pixels, 40, 10, 10);
    try expect_gray(255, pixels, 40, 10, 35);
    try expect_gray(0, pixels, 40, 10, 39);
}

test "patterns past the depth drawn stand in as the pattern gray, and end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var svg: std.ArrayList(u8) = .empty;
    try svg.appendSlice(alloc, "<svg width='20' height='20'>");
    const deep = svg_pattern.cells_max + 3;
    for (0..deep) |at| {
        const one = "<pattern id='p{d}' width='1' height='1'><rect width='20' height='20' " ++
            "fill='url(#p{d})'/></pattern>";
        try svg.print(alloc, one, .{ at, at + 1 });
    }
    try svg.appendSlice(alloc, "<rect width='20' height='20' fill='url(#p0)'/></svg>");
    const pixels = try test_drawn(svg.items, 20, 20, &.{});
    defer std.testing.allocator.free(pixels);
    try expect_gray(color.pattern_gray, pixels, 20, 10, 10);
}

test "patterns of sizes past any, or none, are bounded, what's after them drawn" {
    const sizes = [_][]const u8{
        "width='1e38' height='1e38'",
        "width='1e-38' height='1e-38'",
        "width='NaN' height='1'",
        "width='-1' height='1'",
        "width='1e38in' height='1'",
        "width='1e-9' height='1e9'",
        "x='1e38' width='1' height='1'",
        "x='-3e38' y='3e38' width='3' height='3'",
        "width='.001%' height='100000%'",
        "width='1' height='1' viewBox='0 0 1e-38 1e-38'",
        "width='1' height='1' viewBox='1e38 1e38 1e38 1e38'",
        "width='1' height='1' patternTransform='scale(1e38) scale(1e38)'",
        "width='1' height='1' patternTransform='matrix(1 1 1 1 0 0)'",
        "width='1' height='1' patternTransform='rotate(45) scale(1e-20 1e20)'",
    };
    const units = [_][]const u8{ "userSpaceOnUse", "objectBoundingBox" };
    var buffer: [1024]u8 = undefined;
    for (sizes) |size| for (units) |unit| for (units) |content_unit| {
        const svg = try std.fmt.bufPrint(&buffer, "<svg width='20' height='20'><pattern " ++
            "id='p' {s} patternUnits='{s}' patternContentUnits='{s}'><rect width='20' " ++
            "height='20' stroke='red'/><text>a</text></pattern><path d='M0 0H20V10H0z' " ++
            "fill='url(#p)' stroke='url(#p)'/><path d='M0 5h9' stroke='url(#p)'/>" ++
            "<rect y='15' width='20' height='5'/></svg>", .{ size, unit, content_unit });
        const pixels = try test_drawn(svg, 20, 20, &.{});
        defer std.testing.allocator.free(pixels);
        try expect_gray(0, pixels, 20, 10, 18);
        try expect_gray(255, pixels, 20, 10, 13); // Never past its shape
    };
}

test "a text of hundreds of patterns' looks is drawn in the room of one, and what's after it" {
    // Each `tspan` a box of its own, so a tile of its own, the text laid out again for each
    const alloc = std.testing.allocator;
    var svg: std.ArrayList(u8) = .empty;
    defer svg.deinit(alloc);
    try svg.appendSlice(alloc, "<svg width='600' height='100'><pattern id='p' width='1' " ++
        "height='1'><rect width='600' height='100'/></pattern><text y='40'>");
    for (0..300) |at| {
        try svg.print(alloc, "<tspan x='{d}' fill='url(#p)'>ab</tspan>", .{at});
    }
    try svg.appendSlice(alloc, "</text><rect y='90' width='600' height='10'/></svg>");
    const pixels = try test_drawn(svg.items, 600, 100, &.{});
    defer alloc.free(pixels);
    try expect_gray(0, pixels, 600, 300, 95);
}

test "a pattern first painted deep in uses is the same tile painted again outside them" {
    const svg = "<svg width='20' height='20'><rect id='r' width='20' height='20'/>" ++
        "<rect width='20' height='20' fill='white'/><pattern id='p' width='20' " ++
        "height='20' patternUnits='userSpaceOnUse'><use href='#r'/></pattern><defs>" ++
        "<rect id='a' width='20' height='5' fill='url(#p)'/><use id='b' href='#a'/>" ++
        "<use id='c' href='#b'/><use id='d' href='#c'/></defs><use href='#d'/>" ++
        "<rect y='10' width='20' height='5' fill='url(#p)'/></svg>";
    const pixels = try test_drawn(svg, 20, 20, &.{});
    defer std.testing.allocator.free(pixels);
    try expect_gray(0, pixels, 20, 10, 2);
    try expect_gray(255, pixels, 20, 10, 7);
    try expect_gray(0, pixels, 20, 10, 12);
}

test "a pattern's view box overrides its content's units, on a line of no box too (13.3)" {
    const svg = "<svg width='20' height='20'><pattern id='p' width='4' height='4' " ++
        "patternUnits='userSpaceOnUse' patternContentUnits='objectBoundingBox' " ++
        "viewBox='0 0 4 4'><rect width='4' height='4'/></pattern>" ++
        "<path d='M0 10H20' stroke='url(#p)' stroke-width='4'/></svg>";
    const pixels = try test_drawn(svg, 20, 20, &.{});
    defer std.testing.allocator.free(pixels);
    try expect_gray(0, pixels, 20, 10, 10);
}

test "a chapter's sheets for its text leave room for those for its SVGs, each read alone" {
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..1000) |i| try text.print(alloc, ".t{d}{{font-size:9px}} p.a{{fill:red}}", .{i});
    const own = "\u{feff}.a{fill:white}";
    // What a sheet leaves open, or closes too often, is no other's
    for ([_][]const u8{ "", ".x{fill:red", "}", "/* open" }) |ending| {
        const sheet = try std.mem.concat(alloc, u8, &.{ text.items, ending });
        defer alloc.free(sheet);
        const svg = "<svg width='9' height='9'><rect class='a' width='9' height='9'/></svg>";
        const pixels = try test_source(&.{ .bytes = svg, .styles = &.{ sheet, own } }, 9, 9);
        defer alloc.free(pixels);
        try expect_gray(255, pixels, 9, 4, 4);
    }
}

test "a style sheet's text, however long, is charged to the picture's time" {
    // Each of thousands of elements matched by a rule of a megabyte: once uncounted
    const alloc = std.testing.allocator;
    var styles: std.ArrayList(u8) = .empty;
    defer styles.deinit(alloc);
    try styles.appendSlice(alloc, "rect,rect,rect { fill: white;");
    try styles.appendNTimes(alloc, 'x', 1 << 20);
    var svg: std.ArrayList(u8) = .empty;
    defer svg.deinit(alloc);
    try svg.appendSlice(alloc, "<svg width='20' height='20'><path d='M0 0h20v20h-20z'/>");
    for (0..5000) |_| try svg.appendSlice(alloc, "<rect width='20' height='20'/>");
    try svg.appendSlice(alloc, "</svg>");
    const pixels = try test_source(&.{ .bytes = svg.items, .styles = &.{styles.items} }, 20, 20);
    defer alloc.free(pixels);
    // The first rectangles white over the path, the rest never reached, nor in seconds
    try expect_gray(255, pixels, 20, 10, 10);
}
