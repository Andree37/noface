//! An SVG picture drawn into grays (SVG 1.1 Second Edition), its elements as svg_walk.zig
//! goes through them, by the painter a PDF's page is drawn by (painter.zig). What's drawn of
//! an SVG, and what bounds one, is in docs/ARCHITECTURE.md ("How an SVG is drawn").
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

/// The memory one SVG's drawing takes besides its raster and rooms, as much as a PDF page's
/// (its content, fonts and pictures), and let go of whole as it's drawn.
const work_bytes: u32 = page_work.page_work_bytes;

comptime {
    assert(work_bytes >= page_work.device_pixels_most);
}

/// The most bytes an SVG inflates to, its tree and all it's drawn with in the rest.
const inflated_bytes_max = work_bytes / 2;

/// `OutOfMemory` is memory not lent now, which may come later: a picture that `work_bytes`
/// is too little for is drawn as far as it goes.
pub const Error = error{ OutOfMemory, Undecodable };

/// An SVG as a book keeps it: its bytes, deflated or not (`inflate_to`), the pictures its
/// `<image>`s name, and the style sheets of the chapter it's written into (6.4).
pub const Source = struct {
    bytes: []const u8,
    inflate_to: ?u32 = null,
    parts: []const book.Part = &.{},
    styles: []const []const u8 = &.{},

    /// An SVG among a book's pictures.
    pub fn of(kept: *const book.Image) Source {
        assert(kept.svg);
        assert(kept.width > 0);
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

/// The bytes of the raster's band a pixel's width of it takes, its cells alone.
const band_column_bytes = @sizeOf(f32) * painter_mod.raster_rows;

/// The widest picture `draw` draws in memory of `limit` with some left to lend the pictures
/// in it: 0 when not even a pixel's width fits.
pub fn width_most(limit: u64) u32 {
    assert(limit <= workspace.bytes_max);
    var fits: u32 = 0;
    var past: u32 = @intCast(limit / band_column_bytes + 1);
    assert(own_bytes_at(past) >= limit);
    for (0..@bitSizeOf(u32) + 1) |_| {
        if (past - fits <= 1) break;
        const middle = fits + (past - fits) / 2;
        if (own_bytes_at(middle) < limit) fits = middle else past = middle;
    } else unreachable;
    assert(own_bytes_at(fits + 1) >= limit);
    assert(fits == 0 or own_bytes_at(fits) < limit);
    return fits;
}

/// The SVG in `source` drawn at `size` on white, no wider than `width_most` of the memory
/// lent: its grays in `out`, which the caller owns, all else in `memory_in`.
pub fn draw(
    out: std.mem.Allocator,
    memory_in: workspace.Memory,
    source: *const Source,
    size: rows.Size,
) Error![]u8 {
    assert(size.width > 0);
    assert(size.height > 0);
    assert(@as(u64, size.width) * size.height <= std.math.maxInt(u32));
    const parent = memory_in.parent;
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
    lent.raster.resize(size.width, size.height);
    var masks: painter_mod.Masks = .{};
    paint_document(&doc, source.parts, .{
        .page = page,
        .raster = &lent.raster,
        .rooms = &lent.rooms,
        .masks = &masks,
        .work = work,
        .decoders = for_pictures,
        .budget = &budget,
    }) catch |err| switch (err) {
        error.OutOfMemory => {},
    };
    assert(lent.raster.between_shapes());
    return pixels;
}

/// `doc` drawn onto `lent.page`, the pictures it names in `parts`: `OutOfMemory` with what
/// was drawn before `lent.work` ran short left there.
fn paint_document(
    doc: *const svg_tree.Document,
    parts: []const book.Part,
    lent: Painter.Lent,
) error{OutOfMemory}!void {
    assert(doc.nodes.len > 0);
    var painter: Painter = try .init(lent);
    const walk = try lent.work.create(svg_walk.Walk);
    walk.* = .{ .doc = doc, .budget = lent.budget };
    const drawing = try lent.work.create(Drawing);
    drawing.* = .{
        .walk = walk,
        .painter = &painter,
        .servers = .init(doc),
        .parts = parts,
        .text_room = .init(lent.work),
    };
    try drawing.run(.{ .width = lent.page.width, .height = lent.page.height });
    assert(walk.count == 0);
}

/// The SVG in `data` read into `work`, its rules and its chapter's, `styles`, charged to
/// `budget`: `Undecodable` too for a tree past what a picture's memory ever holds.
pub fn document(
    work: std.mem.Allocator,
    data: []const u8,
    styles: []const []const u8,
    budget: *Budget,
) Error!svg_tree.Document {
    const parsed = svg_tree.parse(work, data, styles, budget) catch
        return error.Undecodable;
    const doc = parsed orelse return error.Undecodable;
    assert(doc.nodes.len > 0);
    assert(doc.nodes[0].kind == .svg);
    return doc;
}

/// The SVG's own bytes: as they are, or inflated into `work`.
pub fn markup(work: std.mem.Allocator, source: *const Source) Error![]const u8 {
    assert(source.bytes.len <= std.math.maxInt(u32));
    const size = source.inflate_to orelse return source.bytes;
    if (size > inflated_bytes_max) return error.Undecodable;
    const inflated = work.alloc(u8, size) catch return error.Undecodable;
    inflate.exact(source.bytes, inflated) catch return error.Undecodable;
    assert(inflated.len == size);
    return inflated;
}

/// What an element drawn has set that's undone as it ends.
const Opened = struct {
    clip: Clip,
    /// Whether it narrowed the clip, its masks to be let go of.
    clipped: bool = false,
    /// The paint that lays the group it's drawn in.
    group: ?Paint = null,
    /// Whether it's a pattern drawn into its tile, the innermost of `Patterns.drawn`.
    is_cell: bool = false,
};

/// Where a shape, a text or an image is drawn, and the clip it's drawn in: its parent's.
const Placing = struct { placed: *const svg_walk.Placed, within: Clip };

/// What's opened, for its bounding box: the innermost element the walk has entered, or a
/// shape, a text or an image in it.
const Subject = union(enum) { innermost, leaf: u32 };

const Drawing = struct {
    painter: *Painter,
    servers: svg_paint.Servers,
    layers: transparency.Layers = .{},
    parts: []const book.Part,
    /// Each part's grays, made the first time it's drawn: null for one that won't decode.
    decoded: std.AutoHashMapUnmanaged(u32, ?decoded.Gray) = .empty,
    /// The room each text is laid out in, emptied for the next: a text's patterns, kept in
    /// `Painter.work` past the text, would leave its layout there too, never let go of.
    text_room: std.heap.ArenaAllocator,
    /// The walk whose steps it draws, and what each element entered in it opened.
    walk: *svg_walk.Walk,
    /// One that goes through an element again to measure it, made the first time one is.
    measuring: ?*svg_walk.Walk = null,
    kept: [svg_walk.frames_max]Opened = undefined,

    /// The document drawn from its root, filling `size`: what each element entered opens is
    /// closed as it ends, the leaves in it drawn between.
    fn run(drawing: *Drawing, size: rows.Size) error{OutOfMemory}!void {
        const walk = drawing.walk;
        const root = walk.start(size) orelse return;
        drawing.kept[0] = try drawing.enter(&root, drawing.page_clip());
        while (walk.next()) |step| switch (step) {
            .entered => |*entered| {
                const at = walk.count - 1;
                assert(at > 0);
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
        assert(drawing.walk.count > 0);
        const opened = try drawing.open(placed, .innermost, within);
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
            .image => try drawing.placed_image(element, &placing),
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => {
                try drawing.shape(element, &placing);
            },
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

    /// The pattern's `cell` element `child` of the frame on top is painted in, not drawn yet,
    /// drawn next, by a frame of its own, then the element from its start.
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

    /// A run of a pattern's cell (13.3): its content's children drawn into its tile's pixels.
    /// Past the frames or the budget it's not begun, its tile unmade and painting nothing.
    fn cell_run(drawing: *Drawing, cell: *const svg_pattern.Cell) error{OutOfMemory}!void {
        const walk = drawing.walk;
        assert(walk.doc.nodes[cell.content].kind == .pattern);
        if (!walk.enter_apart(cell.content, cell.to_pixels, cell.viewport)) return;
        try drawing.servers.patterns.begun(drawing.painter, cell);
        drawing.kept[walk.count - 1] = .{ .clip = drawing.page_clip(), .is_cell = true };
        assert(drawing.painter.raster.between_shapes());
    }

    /// A shape (8, 9) filled, then stroked, by the box of its geometry, which its paint and clip
    /// may be in units of: once a pattern it's painted in has its cell drawn (`cell_first`).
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
        // SVG 1.1, 11.4
        const stroked: svg_style.Painting = if (style.stroke_width > 0) style.stroke else .none;
        const opacity = style.stroke_opacity;
        const stroke = switch (try servers.ready(painter, stroked, opacity, &painted)) {
            .ink => |inked| inked,
            .nothing => null,
            .cell => |cell| return drawing.cell_first(element, &cell),
        };
        if (fill == null and stroke == null) return;
        const within = placing.within;
        const opened = try drawing.open(placed, .{ .leaf = element }, within);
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

    /// `text` `node` drawn by svg_text.zig, laid out in the texts' room: or nothing of it, and
    /// a pattern's cell handed back, where that's to be drawn first.
    fn text_drawn(
        drawing: *Drawing,
        node: u32,
        placing: *const Placing,
    ) error{OutOfMemory}!?svg_pattern.Cell {
        assert(drawing.walk.doc.nodes[node].kind == .text);
        const placed = placing.placed;
        const style = &placed.style;
        const within = placing.within;
        const opened = try drawing.open(placed, .{ .leaf = node }, within);
        defer drawing.close(&opened);
        const painting: svg_text.Painting = .{
            .setting = drawing.text_setting(placed.viewport),
            .painter = drawing.painter,
            .servers = &drawing.servers,
            .clip = opened.clip,
            .ctm = placed.ctm,
        };
        return svg_text.draw(&painting, node, style);
    }

    /// What a text of `viewport` is laid out with, the room emptied of the one before.
    fn text_setting(drawing: *Drawing, viewport: Viewport) svg_text.Setting {
        assert(drawing.walk.budget == drawing.painter.budget);
        assert(!(viewport.width < 0));
        _ = drawing.text_room.reset(.retain_capacity);
        return .{
            .doc = drawing.walk.doc,
            .budget = drawing.painter.budget,
            .scratch = drawing.text_room.allocator(),
            .viewport = viewport,
        };
    }

    /// `image` (5.7): the part its `href` names, a decoded picture's grays, placed in its
    /// viewport as its `preserveAspectRatio` says, clipped to it when it covers it.
    fn placed_image(
        drawing: *Drawing,
        element: u32,
        placing: *const Placing,
    ) error{OutOfMemory}!void {
        const node = &drawing.walk.doc.nodes[element];
        assert(node.kind == .image);
        const style = &placing.placed.style;
        const ctm = placing.placed.ctm;
        const index = drawing.part_of(node) orelse return;
        const own = drawing.parts[index].image;
        assert(own.width > 0);
        const own_width: f32 = @floatFromInt(own.width);
        const own_height: f32 = @floatFromInt(own.height);
        const box = drawing.image_box(node, placing.placed) orelse return;
        if (!style.visible) return;
        const width = box.x1 - box.x0;
        const height = box.y1 - box.y0;
        const scale = ctm.scale();
        const gray = try drawing.decoded_part(index, width * scale, height * scale) orelse return;
        var opened = try drawing.open(placing.placed, .{ .leaf = element }, placing.within);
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
        const from_unit_square: Matrix = .{
            .a = own_width * placed.scale_x,
            .d = -own_height * placed.scale_y,
            .e = box.x0 + placed.move_x,
            .f = box.y0 + placed.move_y + own_height * placed.scale_y,
        };
        const paint: Paint = .{ .clip = opened.clip };
        const at = from_unit_square.then(ctm);
        try picture.draw_grays(drawing.painter, at, &paint, gray.pixels, gray.width, gray.height);
    }

    /// The box `image` (5.7) `node`, placed as `placed`, gives its picture, as large as that is
    /// each way it doesn't say: null for one of no room.
    fn image_box(drawing: *const Drawing, node: *const Node, placed: *const svg_walk.Placed) ?Box {
        assert(node.kind == .image);
        const style = &placed.style;
        const whole = placed.viewport;
        const own: rows.Size = if (drawing.part_of(node)) |index| .{
            .width = drawing.parts[index].image.width,
            .height = drawing.parts[index].image.height,
        } else .{ .width = 0, .height = 0 };
        const x = length_of(node, "x", style, whole.width, 0);
        const y = length_of(node, "y", style, whole.height, 0);
        const width = length_of(node, "width", style, whole.width, @floatFromInt(own.width));
        const height = length_of(node, "height", style, whole.height, @floatFromInt(own.height));
        if (!(width > 0) or !(height > 0)) return null;
        return .{ .x0 = x, .y0 = y, .x1 = x + width, .y1 = y + height };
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

    /// What `subject`, placed as `placed`, opens before it's drawn: its clip path (14.3.5)
    /// narrowing the clip `within`; then, for an opacity less than whole, a group (14.5).
    fn open(
        drawing: *Drawing,
        placed: *const svg_walk.Placed,
        subject: Subject,
        within: Clip,
    ) error{OutOfMemory}!Opened {
        assert(drawing.painter.raster.between_shapes());
        const style = &placed.style;
        assert(style.displayed);
        var opened: Opened = .{ .clip = within };
        if (style.clip_path) |id| opened = try drawing.clip_path(opened, id, placed, subject);
        const layers = &drawing.layers;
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

    /// The box (7.11) of `subject`, placed as `placed`, in its own user space, all in it taken in
    /// whether or not it's seen: null for one of no geometry.
    fn box_of(
        drawing: *Drawing,
        placed: *const svg_walk.Placed,
        subject: Subject,
    ) error{OutOfMemory}!?Box {
        assert(placed.style.displayed);
        var bounds: svg_path.Bounds = .{};
        switch (subject) {
            .leaf => |element| try drawing.take_in(&bounds, element, placed),
            .innermost => {
                const walk = drawing.walk;
                const again = drawing.measuring orelse made: {
                    const made = try drawing.painter.work.create(svg_walk.Walk);
                    made.* = .{ .doc = walk.doc, .budget = walk.budget };
                    drawing.measuring = made;
                    break :made made;
                };
                again.start_inside(walk);
                while (again.next()) |step| switch (step) {
                    .leaf => |*leaf| {
                        bounds.ctm = leaf.placed.ctm;
                        try drawing.take_in(&bounds, leaf.element, &leaf.placed);
                    },
                    .entered, .ended => {},
                };
                assert(again.count == 0);
            },
        }
        return bounds.box();
    }

    /// The geometry of a shape, a text or an image, placed as `placed`, taken into `bounds`.
    fn take_in(
        drawing: *Drawing,
        bounds: *svg_path.Bounds,
        element: u32,
        placed: *const svg_walk.Placed,
    ) error{OutOfMemory}!void {
        const node = &drawing.walk.doc.nodes[element];
        const style = &placed.style;
        assert(style.displayed);
        assert(is_shape(node.kind) or node.kind == .text or node.kind == .image);
        if (node.kind == .text) {
            const setting = drawing.text_setting(placed.viewport);
            try svg_text.take_in(&setting, element, style, bounds);
        } else if (node.kind == .image) {
            if (drawing.image_box(node, placed)) |box| bounds.take_in(box);
        } else {
            geometry(node, style, placed.viewport, bounds);
        }
    }

    /// The clip narrowed by the `clipPath` `id` names (14.3.5) for `subject`, placed as `placed`:
    /// as it is for one that names none, or in units (7.11) of a box of no width or height.
    fn clip_path(
        drawing: *Drawing,
        opened: Opened,
        id: []const u8,
        placed: *const svg_walk.Placed,
        subject: Subject,
    ) error{OutOfMemory}!Opened {
        assert(id.len > 0);
        const doc = drawing.walk.doc;
        const clip_node = doc.by_id(id) orelse return opened;
        const node = &doc.nodes[clip_node];
        if (node.kind != .clip_path) return opened;
        if (!drawing.painter.budget.spend(doc.element_work(clip_node))) return opened;
        var units: Matrix = .{};
        const said = node.attribute("clipPathUnits") orelse "";
        if (std.mem.eql(u8, said, "objectBoundingBox")) {
            const box = try drawing.box_of(placed, subject);
            units = svg_path.box_units(box) orelse return opened;
        }
        const to_pixels = own_transform(node).then(units).then(placed.ctm);
        const rule = drawing.clip_shapes(clip_node, to_pixels, placed.viewport);
        const made = try drawing.narrowed(opened, rule);
        assert(made.clipped);
        return made;
    }

    /// The clip path's shapes made one path, each charged as it's read, through its own transform
    /// and `placed`, its lengths of `viewport`: the clip rule of its first, or nonzero.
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
            const is_read = is_shape(node.kind);
            const work = if (is_read) doc.element_work(element) else svg_tree.visit_work;
            if (!drawing.painter.budget.spend(work)) break;
            if (!is_read) continue;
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
    assert(style.font_size >= 0);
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
    // SVG 1.1, 9.2
    const not_given = -1;
    const rx = length_of(node, "rx", style, w, not_given);
    const ry = length_of(node, "ry", style, h, not_given);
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
    const svg = "<svg width='10' height='10'><clipPath id='c'><rect x='50' width='5' " ++
        "height='5'/></clipPath><g clip-path='url(#c)'><rect width='10' height='10'/>" ++
        "<rect width='5' height='5' clip-path='url(#c)'/></g></svg>";
    const pixels = try test_drawn(svg, 10, 10, &.{});
    defer std.testing.allocator.free(pixels);
    for (pixels) |pixel| try std.testing.expectEqual(@as(u8, 255), pixel);
}

test "a megabyte of attributes is read in a picture's time, what's after it drawn" {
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
    const rectangle = test_gray(pixels, 100, 25, 25);
    const paper = test_gray(pixels, 100, 5, 5);
    const circle = test_gray(pixels, 100, 75, 25);
    const circle_stroke = test_gray(pixels, 100, 75, 15);
    const hairline = test_gray(pixels, 100, 50, 49);
    try std.testing.expectEqual(@as(u8, 0), rectangle);
    try std.testing.expectEqual(@as(u8, 255), paper);
    try std.testing.expect(circle > 100);
    try std.testing.expect(circle < 160);
    try std.testing.expect(circle_stroke < 64);
    try std.testing.expect(hairline < 160);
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
    const ramp_start = test_gray(pixels, 40, 1, 2);
    try std.testing.expect(ramp_start < 40);
    try std.testing.expect(test_gray(pixels, 40, 18, 2) > test_gray(pixels, 40, 4, 2));
    const clipped_away = test_gray(pixels, 40, 30, 2);
    try std.testing.expectEqual(@as(u8, 255), clipped_away);
    const half_clear = test_gray(pixels, 40, 30, 30);
    try std.testing.expect(half_clear > 110);
    try std.testing.expect(half_clear < 145);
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
    try std.testing.expect(left < right);
    const middle = @as(i32, @intCast(left + right)) - 2 * 100;
    try std.testing.expect(@abs(middle) < 12);
}

test "an image draws the picture its part holds, placed as it asks, and nothing without one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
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
    const black_half = test_gray(pixels, 40, 3, 10);
    const white_half = test_gray(pixels, 40, 16, 10);
    const missing = test_gray(pixels, 40, 30, 10);
    try std.testing.expect(black_half < 32);
    try std.testing.expect(white_half > 224);
    try std.testing.expectEqual(@as(u8, 255), missing);
}

test "the root's own clip path is of its viewport, as it opens before anything's in it" {
    const clipped = "<svg viewBox='0 0 10 10' clip-path='url(#left)'><clipPath id='left'>" ++
        "<rect width='50%' height='100%'/></clipPath><rect width='10' height='10'/></svg>";
    const pixels = try test_drawn(clipped, 10, 10, &.{});
    defer std.testing.allocator.free(pixels);
    const inside_clip = test_gray(pixels, 10, 2, 5);
    const past_clip = test_gray(pixels, 10, 8, 5);
    try std.testing.expect(inside_clip < 64);
    try std.testing.expectEqual(@as(u8, 255), past_clip);
}

test "a clip path in units of a box is of the box of all that's in the group it clips" {
    const alloc = std.testing.allocator;
    const right_half = "<image x='20' width='20' height='40' preserveAspectRatio='none' " ++
        "href='p.png'/>";
    var black = [_]u8{0};
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const dot: Page = .{ .buf = &black, .width = 1, .height = 1, .stride = 1 };
    const png = try png_write.gray(arena.allocator(), dot, &.{});
    const parts = [_]book.Part{.{
        .href = "p.png",
        .image = .{ .data = png, .width = 1, .height = 1 },
    }};
    const forty_wide = [_][]const u8{
        "<g clip-path='url(#left)'><rect width='40' height='40'/></g>",
        "<g transform='translate(-40) scale(2)' clip-path='url(#left)'>" ++
            "<g transform='translate(20)'><rect width='5' height='20'/>" ++
            "<rect x='15' width='5' height='20'/><rect width='20' height='20'/></g></g>",
        "<g clip-path='url(#left)'><rect width='20' height='40'/>" ++ right_half ++ "</g>",
        "<use href='#both' clip-path='url(#left)'/>",
        "<svg width='40' height='40' viewBox='0 0 4 4' clip-path='url(#left)'>" ++
            "<rect width='4' height='4'/></svg>",
    };
    for (forty_wide) |group| {
        const pixels = try test_half_clipped(group, &parts);
        defer alloc.free(pixels);
        try std.testing.expectEqual(@as(u8, 0), test_gray(pixels, 40, 10, 20));
        try std.testing.expectEqual(@as(u8, 255), test_gray(pixels, 40, 30, 20));
    }
    const what_is_clipped_in_it_counts_whole = "<g clip-path='url(#left)'>" ++
        "<g clip-path='url(#left)'><rect width='80' height='40'/></g></g>";
    const pixels = try test_half_clipped(what_is_clipped_in_it_counts_whole, &.{});
    defer alloc.free(pixels);
    try std.testing.expectEqual(@as(u8, 0), test_gray(pixels, 40, 30, 20));
}

test "a clip path in units of a box clips a text by its characters' box" {
    const alloc = std.testing.allocator;
    const words = " x='0' y='30' font-size='20'>HHHH</text>";
    const whole = try test_half_clipped("<text" ++ words, &.{});
    defer alloc.free(whole);
    const clipped = try test_half_clipped("<text clip-path='url(#left)'" ++ words, &.{});
    defer alloc.free(clipped);
    var inked: [2]u32 = .{ 0, 0 };
    for ([_][]const u8{ whole, clipped }, &inked) |pixels, *count| {
        for (pixels) |pixel| count.* += @intFromBool(pixel < 128);
    }
    try std.testing.expect(inked[1] > 0);
    try std.testing.expect(inked[1] * 4 < inked[0] * 3);
}

test "a clip path in units of a box of no width or height is ignored, whatever it clips" {
    const line = "<line x1='5' x2='35' y1='20' y2='20' stroke='black' stroke-width='12'/>";
    const clipped = [_][]const u8{
        "<line clip-path='url(#left)' x1='5' x2='35' y1='20' y2='20' stroke='black' " ++
            "stroke-width='12'/>",
        "<g clip-path='url(#left)'>" ++ line ++ "</g>",
        "<g clip-path='url(#left)' transform='rotate(180 20 20) scale(.7)'>" ++
            "<g transform='scale(1.42857)'>" ++ line ++ "</g></g>",
        "<g clip-path='url(#left)'><g transform='rotate(90 20 20)'>" ++ line ++ "</g></g>",
        "<defs><g id='ruled'>" ++ line ++ "</g></defs>" ++
            "<use href='#ruled' clip-path='url(#left)'/>",
        "<svg clip-path='url(#left)' viewBox='0 0 40 40'>" ++ line ++ "</svg>",
    };
    for (clipped) |drawing| {
        const pixels = try test_half_clipped(drawing, &.{});
        defer std.testing.allocator.free(pixels);
        try std.testing.expectEqual(@as(u8, 0), test_gray(pixels, 40, 20, 20));
        var inked: u32 = 0;
        for (pixels) |pixel| inked += @intFromBool(pixel < 128);
        const line_length = 30;
        const line_width = 12;
        try std.testing.expectEqual(line_length * line_width, inked);
    }
}

test "a transform list is charged each time it's read: a clip path's, its shapes', a gradient's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const list: [10_000]["scale(1)".len]u8 = @splat("scale(1)".*);
    const transform = std.mem.sliceAsBytes(&list);
    const list_work = transform.len * svg_tree.attribute_byte_work;
    const readings = page_work.page_work_max / list_work + 1;
    const servers = [_][2][]const u8{
        .{ "<clipPath id='c' transform='", "'><rect width='1' height='1'/></clipPath>" },
        .{ "<clipPath id='c'><rect width='1' height='1' transform='", "'/></clipPath>" },
        .{ "<linearGradient id='c' gradientTransform='", "'><stop/></linearGradient>" },
    };
    for (servers, 0..) |server, index| {
        var svg: std.ArrayList(u8) = .empty;
        try svg.print(alloc, "<svg width='10' height='10'>{s}{s}{s}", .{
            server[0], transform, server[1],
        });
        const is_gradient = index == 2;
        for (0..@intCast(readings)) |reading| {
            if (is_gradient) try svg.print(alloc, "<linearGradient id='g{d}' href='#c'/>" ++
                "<path fill='url(#g{d})' d='M0 0h1v1'/>", .{ reading, reading }) else {
                try svg.appendSlice(alloc, "<g clip-path='url(#c)'/>");
            }
        }
        try svg.appendSlice(alloc, "<rect width='10' height='10'/></svg>");
        const pixels = try test_drawn(svg.items, 10, 10, &.{});
        defer std.testing.allocator.free(pixels);
        try std.testing.expectEqual(@as(u8, 255), test_gray(pixels, 10, 8, 2));
    }
}

/// `drawing`, in 40 by 40 pixels, where `left` clips to the left half of a box and `both` is a
/// group filling the picture.
fn test_half_clipped(drawing: []const u8, parts: []const book.Part) ![]u8 {
    const alloc = std.testing.allocator;
    const svg = try std.mem.concat(alloc, u8, &.{
        "<svg width='40' height='40'><defs><g id='both'><rect width='40' height='40'/></g>",
        "<clipPath id='left' clipPathUnits='objectBoundingBox'>",
        "<rect width='0.5' height='1'/></clipPath></defs>",
        drawing,
        "</svg>",
    });
    defer alloc.free(svg);
    return test_drawn(svg, 40, 40, parts);
}

test "a length past a float is as good as not given: a rectangle of none, nothing drawn" {
    const svg = "<svg width='10' height='10'><svg x='-1e38in' width='1e38in' " ++
        "height='1e38in'><rect width='1e38in' height='5' stroke-width='1e38in' " ++
        "font-size='1e38in' stroke-dasharray='1e38in 1'/></svg>" ++
        "<rect y='5' width='10' height='1e38in'/></svg>";
    const pixels = try test_drawn(svg, 10, 10, &.{});
    defer std.testing.allocator.free(pixels);
    for (pixels) |pixel| try std.testing.expectEqual(@as(u8, 255), pixel);
}

test "what isn't an SVG isn't drawn, and a damaged one is drawn as far as it reads" {
    try std.testing.expectError(error.Undecodable, test_drawn("<html/>", 10, 10, &.{}));
    try std.testing.expectError(error.Undecodable, test_drawn("not markup", 10, 10, &.{}));
    const damaged = "<svg viewBox='0 0 10 10'><path d='M0 0 L10 0 L10 10 Z L5' fill='black'/>" ++
        "<g><g><rect width='3' height='3' transform='rotate(oops'/><use href='#self' id='self'/>";
    const pixels = try test_drawn(damaged, 10, 10, &.{});
    defer std.testing.allocator.free(pixels);
    const path_before_error = test_gray(pixels, 10, 8, 2);
    const rectangle_untransformed = test_gray(pixels, 10, 1, 1);
    try std.testing.expect(path_before_error < 64);
    try std.testing.expect(rectangle_untransformed < 64);
}

/// Expects the gray at `x`, `y` to be `expected`, rounding either way.
fn expect_gray(expected: u8, pixels: []const u8, width: u32, x: u32, y: u32) !void {
    const found = test_gray(pixels, width, x, y);
    if (@abs(@as(i32, found) - expected) <= 1) return;
    std.debug.print("pixel {d}, {d}: {d}, not {d}\n", .{ x, y, found, expected });
    return error.TestExpectedEqual;
}

test "a shape is filled and stroked with a pattern, laid from its box (13.3)" {
    const svg = "<svg width='60' height='60'><rect width='60' height='60' fill='#808080'/>" ++
        "<defs><pattern id='p' width='25%' height='0.25' viewBox='0 0 2 2'>" ++
        "<rect width='1' height='2'/></pattern></defs>" ++
        "<rect x='10' y='10' width='40' height='40' fill='url(#p)' fill-opacity='1'/></svg>";
    const pixels = try test_drawn(svg, 60, 60, &.{});
    defer std.testing.allocator.free(pixels);
    const under = test_gray(pixels, 60, 2, 2);
    const tile_width = 40 / 4;
    for (0..4) |column| {
        const left: u32 = @intCast(10 + column * tile_width);
        const bare = left + tile_width / 2;
        try expect_gray(0, pixels, 60, left + 1, 30);
        try expect_gray(0, pixels, 60, left + 4, 11);
        try expect_gray(under, pixels, 60, bare + 1, 30);
        try expect_gray(under, pixels, 60, bare + 4, 48);
    }
    const past_shape = 10 + 40;
    try expect_gray(under, pixels, 60, past_shape + 1, 30);
    const stroked = "<svg width='40' height='40'><pattern id='p' width='4' height='4' " ++
        "patternUnits='userSpaceOnUse'><rect width='4' height='2'/></pattern>" ++
        "<path d='M0 20 H40' stroke-width='16' stroke='url(#p)' stroke-opacity='0.5'/></svg>";
    const lines = try test_drawn(stroked, 40, 40, &.{});
    defer std.testing.allocator.free(lines);
    const half_black = 128;
    try expect_gray(half_black, lines, 40, 20, 13);
    try expect_gray(255, lines, 40, 20, 14);
    try expect_gray(half_black, lines, 40, 20, 16);
    const above_stroke = 20 - 16 / 2 - 4;
    try expect_gray(255, lines, 40, 20, above_stroke);
}

test "a pattern's content lies from its tile's corner, wherever that's placed (13.3)" {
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
}

test "a pattern takes its size, units and content along its hrefs, under its transform (13.3)" {
    const taken = "<svg width='40' height='40'><pattern id='a' href='#b' " ++
        "patternTransform='scale(2)'/><pattern id='b' xlink:href='#c' width='.25' " ++
        "height='.25'/><pattern id='c' width='1' height='1' " ++
        "patternContentUnits='objectBoundingBox'><rect width='.125' height='1'/></pattern>" ++
        "<rect width='40' height='40' fill='url(#a)'/></svg>";
    const doubled = try test_drawn(taken, 40, 40, &.{});
    defer std.testing.allocator.free(doubled);
    try expect_gray(0, doubled, 40, 1, 20);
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
    try expect_gray(255, pixels, 20, 2, 5);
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
        const inked_row = 20;
        const bare_row = 22;
        if (test_gray(pixels, 80, @intCast(x), inked_row) == 0) black += 1;
        try expect_gray(255, pixels, 80, @intCast(x), bare_row);
    }
    try std.testing.expect(black > 20);
    try std.testing.expect(black < 80);
}

test "a pattern is laid with its group, and one that paints nothing has no colour instead" {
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
    try expect_gray(255, pixels, 20, 10, 12);
    try expect_gray(255, pixels, 20, 10, 17);
}

test "a chapter's rules style an SVG written into it, its own the later of two alike" {
    const svg = "<svg width='30' height='10'><style>.b { fill: black }</style>" ++
        "<pattern id='p' width='1' height='.4'><rect width='30' height='2'/></pattern>" ++
        "<rect class='a' width='10' height='10'/><rect class='b' x='10' width='10' " ++
        "height='10'/><rect id='c' x='20' width='10' height='10'/></svg>";
    const styles = "p { margin: 0 } .a { fill: url(#p) } .b, #c { fill: white }";
    const pixels = try test_source(&.{ .bytes = svg, .styles = &.{styles} }, 30, 10);
    defer std.testing.allocator.free(pixels);
    try expect_gray(0, pixels, 30, 5, 1);
    try expect_gray(255, pixels, 30, 5, 3);
    try expect_gray(0, pixels, 30, 15, 5);
    try expect_gray(255, pixels, 30, 25, 5);
    const unstyled = try test_source(&.{ .bytes = svg }, 30, 10);
    defer std.testing.allocator.free(unstyled);
    try expect_gray(0, unstyled, 30, 5, 3);
    try expect_gray(0, unstyled, 30, 25, 5);
}

test "patterns going round, in themselves or each other, paint nothing there, the rest drawn" {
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
    try expect_gray(255, pixels, 20, 2, 2);
    try expect_gray(0, pixels, 20, 10, 7);
    try expect_gray(0, pixels, 20, 2, 15);
    try expect_gray(255, pixels, 20, 12, 15);
}

test "a pattern written after the root's end is painted in, styled by what it's in" {
    const svg = "<svg width='10' height='10'><rect width='10' height='10' fill='url(#p)'/>" ++
        "</svg><g fill='#808080'><pattern id='p' width='1' height='1'>" ++
        "<rect width='10' height='10'/></pattern></g>";
    const pixels = try test_drawn(svg, 10, 10, &.{});
    defer std.testing.allocator.free(pixels);
    const group_gray = test_gray(pixels, 10, 5, 5);
    try std.testing.expect(group_gray > 100);
    try std.testing.expect(group_gray < 160);
}

test "a pattern in itself, smaller each time, paints nothing there, never a gray" {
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

test "patterns of sizes past any, or none, stay in their shapes, what's after them drawn" {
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
        const after = 18;
        const between_shapes = 13;
        try expect_gray(0, pixels, 20, 10, after);
        try expect_gray(255, pixels, 20, 10, between_shapes);
    };
}

test "a text laid out again for hundreds of tiles, one a tspan, leaves room for what's after" {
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
    const endings = [_][]const u8{ "", ".x{fill:red", "}", "/* open" };
    for (endings) |ending| {
        const sheet = try std.mem.concat(alloc, u8, &.{ text.items, ending });
        defer alloc.free(sheet);
        const svg = "<svg width='9' height='9'><rect class='a' width='9' height='9'/></svg>";
        const pixels = try test_source(&.{ .bytes = svg, .styles = &.{ sheet, own } }, 9, 9);
        defer alloc.free(pixels);
        try expect_gray(255, pixels, 9, 4, 4);
    }
}

test "opacities past the groups drawn inside each other are left out, what's in them drawn" {
    const alloc = std.testing.allocator;
    var svg: std.ArrayList(u8) = .empty;
    defer svg.deinit(alloc);
    try svg.appendSlice(alloc, "<svg width='9' height='9'>");
    const layers: transparency.Layers = .{};
    for (0..layers.stack.len) |_| try svg.appendSlice(alloc, "<g opacity='.999'>");
    try svg.appendSlice(alloc, "<rect width='9' height='9' opacity='0'/></svg>");
    const pixels = try test_drawn(svg.items, 9, 9, &.{});
    defer alloc.free(pixels);
    try std.testing.expect(test_gray(pixels, 9, 4, 4) < 64);
}

test "a style sheet's text is charged for each element it styles, those past the budget undrawn" {
    const alloc = std.testing.allocator;
    var styles: std.ArrayList(u8) = .empty;
    defer styles.deinit(alloc);
    try styles.appendSlice(alloc, "rect,rect,rect { fill: white;");
    try styles.appendNTimes(alloc, 'x', 1 << 20);
    var svg: std.ArrayList(u8) = .empty;
    defer svg.deinit(alloc);
    try svg.appendSlice(alloc, "<svg width='20' height='20'><path d='M0 0h20v20h-20z'/>");
    for (0..5000) |_| try svg.appendSlice(alloc, "<rect width='20' height='20'/>");
    try svg.appendSlice(alloc, "<path d='M0 0h20v20h-20z'/></svg>");
    const pixels = try test_source(&.{ .bytes = svg.items, .styles = &.{styles.items} }, 20, 20);
    defer alloc.free(pixels);
    try expect_gray(255, pixels, 20, 10, 10);
}
