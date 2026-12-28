//! An SVG picture drawn into grays (SVG 1.1 Second Edition), the static part of it books
//! use, through the painter a PDF's page is drawn through (painter.zig: the one
//! rasterizer, its strokes, clips, shadings, transparency groups and pictures): `svg`,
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
//! commands (svg_path.zig), `use` inside `use` no more than `uses_max` deep, patterns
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
const numbers = @import("../gfx/svg_numbers.zig");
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
const Matrix = @import("../pdf/matrix.zig").Matrix;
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
/// The most `use`s drawn inside each other (5.6): past them, one draws nothing, so a
/// `use` naming itself or an element around it ends.
const uses_max = 4;
/// The most elements drawn inside each other: the tree's depth, again for each `use`, and
/// all of that again for each pattern's cell, whose `use`s are counted from its own first.
const frames_max = svg_tree.depth_max * (uses_max + 1) * (svg_pattern.cells_max + 1);

comptime {
    assert(frames_max >= svg_tree.depth_max);
    // A screen's raster and rooms are made apart from it, so it's all a page's
    assert(work_bytes >= page_work.device_pixels_most);
}

pub const Error = error{ OutOfMemory, Undecodable };

/// An SVG as a book keeps it: its bytes, deflated or not (`inflate_to`, as a picture's),
/// and the pictures its `<image>` elements name, read by the book (model/book.zig
/// `Part`); and, written into a chapter, the chapter's own style sheet, the one document
/// they make sharing one cascade (6.4).
pub const Source = struct {
    bytes: []const u8,
    inflate_to: ?u32 = null,
    parts: []const book.Part = &.{},
    styles: []const u8 = "",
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
    const doc = try document(work, source, &budget);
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
    const walk = work.create(Walk) catch return pixels;
    walk.* = .{
        .doc = &doc,
        .painter = &painter,
        .servers = .init(&doc),
        .parts = source.parts,
        .work = work,
        .text_room = .init(work),
    };
    // Drawn as far as its memory went
    walk.run(size) catch |err| switch (err) {
        error.OutOfMemory => {},
    };
    assert(lent.raster.between_shapes());
    return pixels;
}

/// The SVG read into `work`, its rules and its chapter's charged to `budget`.
fn document(
    work: std.mem.Allocator,
    source: *const Source,
    budget: *Budget,
) Error!svg_tree.Document {
    const data = try svg_bytes(work, source);
    // A tree past what its memory holds never fits
    const parsed = svg_tree.parse(work, data, source.styles, budget) catch
        return error.Undecodable;
    const doc = parsed orelse return error.Undecodable;
    assert(doc.nodes.len > 0);
    assert(doc.nodes[0].kind == .svg);
    return doc;
}

/// The SVG's own bytes: as they are, or inflated into `work`.
fn svg_bytes(work: std.mem.Allocator, source: *const Source) Error![]const u8 {
    assert(source.bytes.len <= std.math.maxInt(u32)); // A file of a book's, or a part of one
    const size = source.inflate_to orelse return source.bytes;
    if (size > work_bytes / 2) return error.Undecodable; // Past what a picture holds
    const inflated = work.alloc(u8, size) catch return error.Undecodable;
    inflate.exact(source.bytes, inflated) catch return error.Undecodable;
    assert(inflated.len == size);
    return inflated;
}

/// What an element drawn has set that's undone as it ends: the clip it narrowed, and
/// the group it's drawn in, with the paint that lays it.
const Opened = struct {
    clip: Clip,
    clipped: bool = false,
    group: ?Paint = null,
};

/// An element whose children are being drawn: the element; the next to draw, or a
/// `use`'s one element or a `switch`'s first, drawn once; its style, transform and
/// viewport, which its children's are made from; how many `use`s it's inside; what it
/// opened; and, for a pattern whose content is drawn into its tile, its cell.
const Frame = struct {
    element: u32,
    next: u32,
    only: bool = false,
    style: Style,
    ctm: Matrix,
    viewport: Viewport,
    uses: u32,
    opened: Opened,
    cell: ?svg_pattern.Cell = null,

    /// The clip its children are drawn in: what its own opening left.
    fn opened_clip(frame: *const Frame) Clip {
        assert(frame.opened.clip.x0 <= frame.opened.clip.x1);
        assert(frame.opened.clip.y0 <= frame.opened.clip.y1);
        return frame.opened.clip;
    }
};

/// Where an element is drawn: its style, its transform to the page, and the frame it's
/// drawn in, its parent's.
const Placing = struct {
    style: *const Style,
    ctm: Matrix,
    parent: *const Frame,
};

const Walk = struct {
    doc: *const svg_tree.Document,
    painter: *Painter,
    servers: svg_paint.Servers,
    layers: transparency.Layers = .{},
    parts: []const book.Part,
    /// Each part's grays, made the first time it's drawn: null for one that won't decode.
    decoded: std.AutoHashMapUnmanaged(u32, ?decoded.Gray) = .empty,
    work: std.mem.Allocator,
    /// What laying a text out takes, the same room for every text and each time one is
    /// laid out again: `work` takes back only the last of what it lent, and a text's
    /// patterns are kept in it past the text.
    text_room: std.heap.ArenaAllocator,
    frames: [frames_max]Frame = undefined,
    count: u32 = 0,

    /// The document drawn from its root, filling `size`.
    fn run(walk: *Walk, size: rows.Size) error{OutOfMemory}!void {
        assert(walk.count == 0);
        const root = &walk.doc.nodes[0];
        assert(root.kind == .svg);
        const header = svg_header.root_of(root.attributes);
        const whole: Clip = .{ .x0 = 0, .y0 = 0, .x1 = size.width, .y1 = size.height };
        // Without a view box, its own size in user units stretched to the picture's,
        // which has its shape (svg_header.zig `size`)
        const own = svg_header.size_of(&header);
        const view = header.view_box orelse svg_header.ViewBox{
            .x = 0,
            .y = 0,
            .width = @floatFromInt(own.width),
            .height = @floatFromInt(own.height),
        };
        const fit: svg_header.Fit = if (header.view_box != null) header.fit else .{
            .stretch = true,
        };
        const width: f32 = @floatFromInt(size.width);
        const height: f32 = @floatFromInt(size.height);
        const ctm = svg_path.placement_matrix(svg_header.placement(view, fit, width, height));
        const viewport: Viewport = .{ .width = view.width, .height = view.height };
        const declared: svg_style.Declared =
            .of(root.element(), walk.doc.sheet, walk.painter.budget);
        const style = svg_style.computed(&.{}, &declared, viewport);
        if (!style.displayed) return;
        const opened = try walk.open(&style, null, whole, ctm, viewport);
        walk.push(.{
            .element = 0,
            .next = root.first_child,
            .style = style,
            .ctm = ctm,
            .viewport = viewport,
            .uses = 0,
            .opened = opened,
        });
        try walk.steps();
    }

    /// Draws the elements until every one open has ended, or the picture's time is spent:
    /// each step one element, work the budget pays.
    fn steps(walk: *Walk) error{OutOfMemory}!void {
        assert(walk.count == 1); // The root's
        assert(walk.frames[0].element == 0);
        for (0..page_work.page_work_max + 1) |_| {
            // The elements whose children are all drawn end
            for (0..frames_max) |_| {
                if (walk.count == 0) return;
                if (walk.top().next != svg_tree.none) break;
                try walk.pop();
            }
            assert(walk.top().next != svg_tree.none); // A cell's end leaves what it's for next
            const frame = &walk.frames[walk.count - 1];
            const child = frame.next;
            frame.next = if (frame.only) svg_tree.none else walk.doc.nodes[child].next_sibling;
            if (!walk.painter.budget.spend(walk.doc.element_work(child))) {
                // The picture's time spent: what's open ends, and nothing more is drawn
                for (0..walk.count) |_| try walk.pop();
                return;
            }
            try walk.visit(child);
        }
        unreachable; // Each step spends some of the budget
    }

    fn push(walk: *Walk, frame: Frame) void {
        assert(walk.count < frames_max);
        walk.frames[walk.count] = frame;
        walk.count += 1;
    }

    fn pop(walk: *Walk) error{OutOfMemory}!void {
        assert(walk.count > 0);
        walk.count -= 1;
        const frame = &walk.frames[walk.count];
        walk.close(&frame.opened);
        if (frame.cell == null) return;
        // A pattern's cell, drawn again for its next run while the picture's time lasts
        const next = walk.servers.patterns.ended(walk.painter) orelse return;
        try walk.cell_run(&next);
    }

    /// Element `child` of the frame on top is painted in a pattern whose `cell` isn't
    /// drawn yet: the cell drawn next, by a frame of its own, then the element, from its
    /// start.
    fn cell_first(walk: *Walk, child: u32, cell: *const svg_pattern.Cell) error{OutOfMemory}!void {
        assert(walk.count > 0);
        assert(cell.run == 0);
        walk.frames[walk.count - 1].next = child;
        try walk.cell_run(cell);
    }

    /// A run of a pattern's cell (13.3): its content's children drawn into its tile's
    /// pixels, in the style of where the pattern is written, not where it's painted
    /// (13.3: "inherit from their ancestors"). Not begun, its tile left unmade and
    /// painting nothing, past the frames or the picture's time.
    fn cell_run(walk: *Walk, cell: *const svg_pattern.Cell) error{OutOfMemory}!void {
        if (walk.count == frames_max) return;
        const doc = walk.doc;
        const style = walk.style_in_place(cell.content, cell.viewport) orelse return;
        try walk.servers.patterns.begun(walk.painter, cell);
        const page = walk.painter.page;
        const whole: Clip = .{ .x0 = 0, .y0 = 0, .x1 = page.width, .y1 = page.height };
        assert(doc.nodes[cell.content].kind == .pattern);
        walk.push(.{
            .element = cell.content,
            .next = doc.nodes[cell.content].first_child,
            .style = style,
            .ctm = cell.to_pixels,
            .viewport = cell.viewport,
            .uses = 0, // Its own, so its tile is the same wherever it's first painted
            .opened = .{ .clip = whole },
            .cell = cell.*,
        });
    }

    /// The style of `element` where it's written: inherited from each element it's in,
    /// the outermost first, their lengths' percentages of `viewport`: the root, or, in a
    /// damaged file, one written after the root's end. Null once reading them spends the
    /// picture's time.
    fn style_in_place(walk: *Walk, element: u32, viewport: Viewport) ?Style {
        const doc = walk.doc;
        const budget = walk.painter.budget;
        var around: [svg_tree.depth_max]u32 = undefined;
        var count: u32 = 0;
        var at = element;
        for (0..svg_tree.depth_max + 1) |_| {
            if (at == svg_tree.none) break;
            around[count] = at;
            count += 1;
            at = doc.nodes[at].parent;
        } else unreachable; // No element is kept deeper
        assert(count > 0); // Itself, at least
        var style: Style = .{};
        for (0..count) |inside| {
            const index = around[count - 1 - inside];
            if (!budget.spend(doc.element_work(index))) return null;
            const declared: svg_style.Declared =
                .of(doc.nodes[index].element(), doc.sheet, budget);
            style = svg_style.computed(&style, &declared, viewport);
        }
        return style;
    }

    /// The frame drawing now: its children's parent's.
    fn top(walk: *Walk) *const Frame {
        assert(walk.count > 0);
        return &walk.frames[walk.count - 1];
    }

    /// Draws element `child` of the frame on top: a container's children after it, by a
    /// frame of its own; anything else at once.
    fn visit(walk: *Walk, child: u32) error{OutOfMemory}!void {
        assert(child < walk.doc.nodes.len);
        const node = &walk.doc.nodes[child];
        const parent = walk.top();
        if (!drawn_alone(node.kind, walk.doc.nodes[parent.element].kind)) return;
        const declared: svg_style.Declared =
            .of(node.element(), walk.doc.sheet, walk.painter.budget);
        const style = svg_style.computed(&parent.style, &declared, parent.viewport);
        if (!style.displayed) return;
        const placing: Placing = .{
            .style = &style,
            .ctm = own_transform(node).then(parent.ctm),
            .parent = parent,
        };
        switch (node.kind) {
            .g, .a, .@"switch" => try walk.enter(child, &placing),
            .svg, .symbol => try walk.viewport_of(child, &placing),
            .use => try walk.use(child, &placing),
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => {
                try walk.shape(child, &placing);
            },
            .text => try walk.text(child, &placing),
            .image => try walk.placed_image(node, &placing),
            // Never drawn alone, as checked above
            .defs, .tspan, .clip_path, .linear_gradient, .radial_gradient => unreachable,
            .stop, .pattern, .chars => unreachable,
        }
        assert(walk.count <= frames_max);
    }

    /// A group's children drawn by a frame of its own, its clip and opacity opened
    /// first: all of them, or a `switch`'s first (5.8.2: noface supports no feature or
    /// extension a child may test for, and `foreignObject` isn't kept, so the first
    /// kept is the one whose test passes).
    fn enter(walk: *Walk, element: u32, placing: *const Placing) error{OutOfMemory}!void {
        if (walk.count == frames_max) return;
        const parent = placing.parent;
        const node = &walk.doc.nodes[element];
        assert(node.kind == .g or node.kind == .a or node.kind == .@"switch");
        const opened = try walk.open(
            placing.style,
            null,
            parent.opened_clip(),
            placing.ctm,
            parent.viewport,
        );
        walk.push(.{
            .element = element,
            .next = node.first_child,
            .only = node.kind == .@"switch",
            .style = placing.style.*,
            .ctm = placing.ctm,
            .viewport = parent.viewport,
            .uses = parent.uses,
            .opened = opened,
        });
        assert(walk.top().element == element);
    }

    /// `use` (5.6): the element it names drawn as its one child, moved by its `x` and
    /// `y`, its style inherited from the `use`; none past `uses_max` deep.
    fn use(walk: *Walk, element: u32, placing: *const Placing) error{OutOfMemory}!void {
        const parent = placing.parent;
        if (parent.uses == uses_max) return;
        if (walk.count == frames_max) return;
        const node = &walk.doc.nodes[element];
        assert(node.kind == .use);
        const target = walk.doc.by_href(node) orelse return;
        const x = length_of(node, "x", placing.style, parent.viewport.width, 0);
        const y = length_of(node, "y", placing.style, parent.viewport.height, 0);
        const moved = (Matrix{ .e = x, .f = y }).then(placing.ctm);
        const opened = try walk.open(
            placing.style,
            null,
            parent.opened_clip(),
            moved,
            parent.viewport,
        );
        walk.push(.{
            .element = element,
            .next = target,
            .only = true,
            .style = placing.style.*,
            .ctm = moved,
            .viewport = parent.viewport,
            .uses = parent.uses + 1,
            .opened = opened,
        });
        assert(walk.top().uses <= uses_max);
    }

    /// A nested `svg`, or a `symbol` a `use` draws (5.1.2, 5.5): a viewport of its own at
    /// its `x` and `y`, its size its `width` and `height` (a symbol's its `use`'s), all of
    /// its parent's unless given, its view box placed in it, and clipped to it.
    fn viewport_of(walk: *Walk, element: u32, placing: *const Placing) error{OutOfMemory}!void {
        if (walk.count == frames_max) return;
        const parent = placing.parent;
        const style = placing.style;
        const node = &walk.doc.nodes[element];
        assert(node.kind == .svg or node.kind == .symbol);
        // A symbol is drawn only by a `use`, the frame it's drawn in
        const sized = if (node.kind == .symbol) &walk.doc.nodes[parent.element] else node;
        const whole = parent.viewport;
        const x = length_of(node, "x", style, whole.width, 0);
        const y = length_of(node, "y", style, whole.height, 0);
        const width = length_of(sized, "width", style, whole.width, whole.width);
        const height = length_of(sized, "height", style, whole.height, whole.height);
        if (!(width > 0) or !(height > 0)) return; // Drawn as nothing (5.1.2)
        const header = svg_header.root_of(node.attributes);
        const at = (Matrix{ .e = x, .f = y }).then(placing.ctm);
        var inner = at;
        var viewport: Viewport = .{ .width = width, .height = height };
        if (header.view_box) |box| {
            const fitted = svg_header.placement(box, header.fit, width, height);
            inner = svg_path.placement_matrix(fitted).then(at);
            viewport = .{ .width = box.width, .height = box.height };
        }
        const bounds: Box = .{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = height };
        var opened = try walk.open(style, null, parent.opened_clip(), placing.ctm, parent.viewport);
        opened = try walk.clip_box(opened, bounds, at);
        walk.push(.{
            .element = element,
            .next = node.first_child,
            .style = style.*,
            .ctm = inner,
            .viewport = viewport,
            .uses = parent.uses,
            .opened = opened,
        });
        assert(walk.top().element == element);
    }

    /// A shape (8, 9): its geometry's box read first, for what its paint and clip may
    /// be in units of; then filled, then stroked, each as its style says. One painted in
    /// a pattern waits for the pattern's cell to be drawn (`cell_first`).
    fn shape(walk: *Walk, element: u32, placing: *const Placing) error{OutOfMemory}!void {
        const node = &walk.doc.nodes[element];
        assert(is_shape(node.kind));
        const style = placing.style;
        if (!style.visible) return;
        const viewport = placing.parent.viewport;
        var bounds: svg_path.Bounds = .{};
        geometry(node, style, viewport, &bounds);
        const box = bounds.box();
        const placed: svg_paint.Placed = .{ .box = box, .ctm = placing.ctm, .viewport = viewport };
        const painter = walk.painter;
        const servers = &walk.servers;
        servers.patterns.element_begun();
        const fill = switch (try servers.ready(painter, style.fill, style.fill_opacity, &placed)) {
            .ink => |inked| inked,
            .nothing => null,
            .cell => |cell| return walk.cell_first(element, &cell),
        };
        // A stroke of no width is none (11.4)
        const stroked: svg_style.Painting = if (style.stroke_width > 0) style.stroke else .none;
        const stroke = switch (try servers.ready(painter, stroked, style.stroke_opacity, &placed)) {
            .ink => |inked| inked,
            .nothing => null,
            .cell => |cell| return walk.cell_first(element, &cell),
        };
        if (fill == null and stroke == null) return;
        const within = placing.parent.opened_clip();
        const opened = try walk.open(style, box, within, placing.ctm, viewport);
        defer walk.close(&opened);
        var pen: svg_path.Pen = .{
            .path = painter.path,
            .budget = painter.budget,
            .ctm = placing.ctm,
        };
        geometry(node, style, viewport, &pen);
        var paint: Paint = .{ .clip = opened.clip, .line_width = style.stroke_width };
        if (fill) |inked| {
            paint.fill = inked.ink;
            paint.fill_alpha = inked.alpha;
            painter.fill(style.fill_rule, &paint);
        }
        if (stroke) |inked| walk.stroke_path(&paint, style, inked, placing.ctm);
        painter.path.clear();
        assert(painter.raster.between_shapes());
    }

    /// The path built stroked in `inked`, as `style` draws its lines.
    fn stroke_path(
        walk: *Walk,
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
        walk.painter.stroke(walk.painter.path, stroke, paint);
    }

    /// `text` (10), once the patterns it's painted in have their cells drawn.
    fn text(walk: *Walk, node: u32, placing: *const Placing) error{OutOfMemory}!void {
        walk.servers.patterns.element_begun();
        const cell = try walk.text_drawn(node, placing) orelse return;
        try walk.cell_first(node, &cell);
        assert(walk.painter.raster.between_shapes());
    }

    /// `text` `node` drawn by svg_text.zig, laid out in the texts' room: nothing of it,
    /// but a pattern's cell handed back, where that's to be drawn first.
    fn text_drawn(
        walk: *Walk,
        node: u32,
        placing: *const Placing,
    ) error{OutOfMemory}!?svg_pattern.Cell {
        assert(walk.doc.nodes[node].kind == .text);
        const parent = placing.parent;
        const opened = try walk.open(
            placing.style,
            null,
            parent.opened_clip(),
            placing.ctm,
            parent.viewport,
        );
        defer walk.close(&opened);
        // The text before is drawn, or waits for its pattern and is laid out again
        _ = walk.text_room.reset(.retain_capacity);
        const setting: svg_text.Setting = .{
            .doc = walk.doc,
            .painter = walk.painter,
            .servers = &walk.servers,
            .scratch = walk.text_room.allocator(),
            .clip = opened.clip,
            .ctm = placing.ctm,
            .viewport = parent.viewport,
        };
        return svg_text.draw(&setting, node, placing.style);
    }

    /// `image` (5.7): the part its `href` names, a decoded picture's grays, placed in its
    /// viewport as its `preserveAspectRatio` says, clipped to it when it covers it.
    fn placed_image(
        walk: *Walk,
        node: *const Node,
        placing: *const Placing,
    ) error{OutOfMemory}!void {
        assert(node.kind == .image);
        const style = placing.style;
        const ctm = placing.ctm;
        const index = walk.part_of(node) orelse return;
        const own = walk.parts[index].image;
        assert(own.width > 0); // As the book read its size
        const whole = placing.parent.viewport;
        const own_width: f32 = @floatFromInt(own.width);
        const own_height: f32 = @floatFromInt(own.height);
        const x = length_of(node, "x", style, whole.width, 0);
        const y = length_of(node, "y", style, whole.height, 0);
        const width = length_of(node, "width", style, whole.width, own_width);
        const height = length_of(node, "height", style, whole.height, own_height);
        if (!(width > 0) or !(height > 0) or !style.visible) return;
        const scale = ctm.scale();
        const gray = try walk.decoded_part(index, width * scale, height * scale) orelse return;
        const box: Box = .{ .x0 = x, .y0 = y, .x1 = x + width, .y1 = y + height };
        var opened = try walk.open(style, box, placing.parent.opened_clip(), ctm, whole);
        defer walk.close(&opened);
        const fit = svg_header.fit_of(node.attribute("preserveAspectRatio") orelse "");
        if (fit.slice) opened = try walk.clip_box(opened, box, ctm);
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
        try picture.draw_grays(walk.painter, at, &paint, gray.pixels, gray.width, gray.height);
    }

    /// The part an `image`'s `href` names, as the book read it.
    fn part_of(walk: *const Walk, node: *const Node) ?u32 {
        const href = node.attribute("href") orelse return null;
        for (walk.parts, 0..) |part, index| {
            if (std.mem.eql(u8, part.href, href)) return @intCast(index);
        }
        return null;
    }

    /// Part `index`'s grays, decoded the first time to fit `width` by `height` pixels,
    /// at least one each way: null for one that won't decode, another SVG among them.
    fn decoded_part(
        walk: *Walk,
        index: u32,
        width: f32,
        height: f32,
    ) error{OutOfMemory}!?decoded.Gray {
        assert(index < walk.parts.len);
        const found = try walk.decoded.getOrPut(walk.work, index);
        if (found.found_existing) return found.value_ptr.*;
        found.value_ptr.* = null;
        const own = walk.parts[index].image;
        const box: rows.Size = .{ .width = whole_pixels(width), .height = whole_pixels(height) };
        const encoded: image.Encoded = .{ .bytes = own.data, .inflate_to = own.inflate_to };
        const decoding = image.decode_fitted(walk.work, walk.painter.decoders, encoded, box);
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
        walk: *Walk,
        style: *const Style,
        box: ?Box,
        within: Clip,
        ctm: Matrix,
        viewport: Viewport,
    ) error{OutOfMemory}!Opened {
        assert(walk.painter.raster.between_shapes());
        var opened: Opened = .{ .clip = within };
        if (style.clip_path) |id| opened = try walk.clip_path(opened, id, box, ctm, viewport);
        const layers = &walk.layers;
        // Past the groups the layers hold, drawn straight, its opacity left out
        if (style.opacity < 1 and layers.holds_another()) {
            const under: Paint = .{ .clip = opened.clip, .fill_alpha = style.opacity };
            var inner = under;
            try layers.group_begun(walk.painter, &inner, false);
            opened.group = under;
        }
        assert(opened.clip.x1 <= walk.painter.page.width);
        return opened;
    }

    /// What `open` opened, ended: the group put back, the clip's masks let go of.
    fn close(walk: *Walk, opened: *const Opened) void {
        assert(walk.painter.raster.between_shapes());
        if (opened.group) |*under| walk.layers.group_ended(walk.painter, under);
        if (opened.clipped) walk.painter.masks.restore();
        assert(walk.painter.path.contours.items.len == 0);
    }

    /// The clip narrowed by the `clipPath` `id` names (14.3.5): its shapes' union, each
    /// through its own transform and the clip path's, in user space or the element's
    /// box (`clipPathUnits`), their lengths of `viewport`; left as it is for one that
    /// names none, or of a box the element hasn't.
    fn clip_path(
        walk: *Walk,
        opened: Opened,
        id: []const u8,
        box: ?Box,
        ctm: Matrix,
        viewport: Viewport,
    ) error{OutOfMemory}!Opened {
        assert(id.len > 0);
        const doc = walk.doc;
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
        const rule = walk.clip_shapes(clip_node, placed, viewport);
        const made = try walk.narrowed(opened, rule);
        assert(made.clipped);
        return made;
    }

    /// The clip path's shapes made one path, each through its own transform and
    /// `placed`, their lengths of `viewport`: the clip rule of its first, or nonzero.
    fn clip_shapes(walk: *Walk, clip_node: u32, placed: Matrix, viewport: Viewport) raster.Rule {
        const doc = walk.doc;
        assert(doc.nodes[clip_node].kind == .clip_path);
        var rule: ?raster.Rule = null;
        var child = doc.nodes[clip_node].first_child;
        for (0..svg_tree.elements_max) |_| {
            if (child == svg_tree.none) break;
            const node = &doc.nodes[child];
            child = node.next_sibling;
            if (!is_shape(node.kind)) continue;
            const declared: svg_style.Declared =
                .of(node.element(), doc.sheet, walk.painter.budget);
            const style = svg_style.computed(&.{}, &declared, viewport);
            if (!style.displayed) continue;
            var pen: svg_path.Pen = .{
                .path = walk.painter.path,
                .budget = walk.painter.budget,
                .ctm = own_transform(node).then(placed),
            };
            geometry(node, &style, viewport, &pen);
            if (rule == null) rule = style.clip_rule;
        }
        assert(walk.painter.raster.between_shapes());
        return rule orelse .nonzero;
    }

    /// The clip narrowed to the box `bounds` through `ctm`: a viewport's, or a picture's
    /// that covers it.
    fn clip_box(
        walk: *Walk,
        opened: Opened,
        bounds: Box,
        ctm: Matrix,
    ) error{OutOfMemory}!Opened {
        assert(bounds.x0 <= bounds.x1);
        var pen: svg_path.Pen = .{
            .path = walk.painter.path,
            .budget = walk.painter.budget,
            .ctm = ctm,
        };
        const size = [2]f32{ bounds.x1 - bounds.x0, bounds.y1 - bounds.y0 };
        svg_path.rectangle(&pen, .{ bounds.x0, bounds.y0 }, size, .{ 0, 0 });
        const made = try walk.narrowed(opened, .nonzero);
        assert(made.clipped);
        return made;
    }

    /// The clip narrowed by the path built, by `rule`, its masks saved to be let go of as
    /// the element ends.
    fn narrowed(walk: *Walk, opened: Opened, rule: raster.Rule) error{OutOfMemory}!Opened {
        const painter = walk.painter;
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

/// Whether an element of `kind` is drawn as a child of an element of `parent`: what's
/// only read for drawing others never is, and a `symbol` only by a `use` (5.5).
// Assertions: it names each kind's part, and every kind is one.
fn drawn_alone(kind: svg_tree.Kind, parent: svg_tree.Kind) bool {
    return switch (kind) {
        .g, .a, .@"switch", .svg, .use, .text, .image => true,
        .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => true,
        .symbol => parent == .use,
        .defs, .tspan, .clip_path, .linear_gradient, .radial_gradient, .stop => false,
        .pattern, .chars => false,
    };
}

fn is_shape(kind: svg_tree.Kind) bool {
    return switch (kind) {
        .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => true,
        .svg, .g, .a, .@"switch", .symbol, .defs, .use, .text, .tspan, .image => false,
        .clip_path, .linear_gradient, .radial_gradient, .stop, .pattern, .chars => false,
    };
}

/// An element's own transform (7.6): none where it has none, or one that doesn't read.
fn own_transform(node: *const Node) Matrix {
    const said = node.attribute("transform") orelse return .{};
    return svg_path.transform_of(said) orelse .{};
}

/// An element's length `name` in user units, its percentage of `whole`, its `em` of
/// its font's size; `default` where it has none, or one that isn't a length.
// Assertions: it reads the file's own attribute, which may hold anything.
fn length_of(
    node: *const Node,
    name: []const u8,
    style: *const Style,
    whole: f32,
    default: f32,
) f32 {
    const said = node.attribute(name) orelse return default;
    const length = numbers.length_of(said) orelse return default;
    return length.px(style.font_size, whole) orelse default;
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
    const pixels = try test_source(&.{ .bytes = svg, .styles = styles }, 30, 10);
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
    const pixels = try test_source(&.{ .bytes = svg.items, .styles = styles.items }, 20, 20);
    defer alloc.free(pixels);
    // The first rectangles white over the path, the rest never reached, nor in seconds
    try expect_gray(255, pixels, 20, 10, 10);
}
