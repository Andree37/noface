//! A PDF page drawn in grays (ISO 32000-1, 8): its content walked with the graphics
//! state (pdf/walk.zig, as its text is read), each command the walk reads painted
//! through the painter (painter.zig): paths filled and stroked through the raster,
//! clipped by rectangles or masks, colours of any space taken as the gray an e-ink
//! panel shows, and pictures sampled through their transform (picture.zig). Text is
//! drawn by text_draw.zig. What can't be read, or is past what a page may take, is
//! passed over, never a crash.
const std = @import("std");
const assert = std.debug.assert;
const Size = @import("../gfx/rows.zig").Size;
const Budget = @import("../gfx/work_budget.zig").Budget;
const pdf_document = @import("../pdf/document.zig");
const test_files = @import("../pdf/test_files.zig");
const pdf_object = @import("../pdf/object.zig");
const text_state = @import("../pdf/text_state.zig");
const walk = @import("../pdf/walk.zig");
const pdf_text = @import("../pdf/text.zig");
const truetype = @import("../gfx/truetype.zig");
const fit = @import("fit.zig");
const text_draw = @import("text_draw.zig");
const Page = @import("../gfx/page.zig").Page;
const raster = @import("../gfx/raster.zig");
const page_work = @import("page_work.zig");
const workspace = @import("../gfx/workspace.zig");
const page_work_max = page_work.page_work_max;
const path_mod = @import("path.zig");
const color_mod = @import("color.zig");
const picture = @import("picture.zig");
const Kept = @import("picture_kept.zig").Kept;
const shading = @import("shading.zig");
const tile = @import("tile.zig");
const tiling = @import("tiling.zig");
const transparency = @import("transparency.zig");
const painter_mod = @import("painter.zig");
const device_profile = @import("../model/device.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;
const Matrix = @import("../pdf/matrix.zig").Matrix;
const Cell = walk.Cell;
const Command = walk.Command;
const Fonts = text_draw.Fonts;
const Point = raster.Point;
const Painter = painter_mod.Painter;
const Raster = painter_mod.Raster;
const raster_rows = painter_mod.raster_rows;
const Paint = painter_mod.Paint;
const Ink = painter_mod.Ink;
const Clip = painter_mod.Clip;
const placeholder_gray = @import("../gfx/decoded.zig").placeholder_gray;

pub const Error = pdf_document.Error;

/// The graphics state as a page is drawn: the walk's (pdf/walk.zig), in fonts that keep
/// their glyphs' outlines as they're first drawn, and how it paints.
pub const State = walk.Graphics(text_draw.Font, Paint);

/// Page `page_index` of `doc` drawn on white within `width` by `height`, at its own
/// shape (fit.zig), its pixels and all it reads in `work`: as a library's cover and a
/// page measured for its margins see it. Text is drawn in `fonts`, those not yet kept
/// read into `work`; its JBIG2 pictures found in `pictures` and kept there
/// (picture_kept.zig). Shapes are made in `shape_raster`'s rooms and filled in its
/// raster, which must hold a row of the width, and is left empty again for the next
/// draw. A part of it that can't be read leaves it drawn as far as it got, still the
/// page; memory running out goes up, its pictures too (picture.zig `draw`), as what's
/// left out may be ink it has: never a page without a picture it has. Its pictures
/// are decoded in `decoders`.
pub fn draw_fitted(
    doc: *Document,
    work: std.mem.Allocator,
    decoders: workspace.Memory,
    page_index: u32,
    size_most: Size,
    fonts: *text_draw.Fonts,
    pictures: *Kept,
    shape_raster: *Raster,
) error{OutOfMemory}!Page {
    assert(page_index < doc.pages.len);
    assert(size_most.width > 0);
    assert(size_most.height > 0);
    const pdf_page = doc.pages[page_index];
    const size = fit.size(pdf_page, size_most.width, size_most.height);
    const pixels = try work.alloc(u8, size.width * size.height); // Small: its size in 32 bits
    const target: Page = .{
        .buf = pixels,
        .width = size.width,
        .height = size.height,
        .stride = size.width,
    };
    const device = fit.into(pdf_page, size.width, size.height);
    // What the page's drawing may do in its time (page_work.zig): past it, passed over
    var budget: Budget = .{ .left = page_work_max };
    const lent: Lent = .{
        .fonts = fonts,
        .pictures = pictures,
        .shape_raster = shape_raster,
        .decoders = decoders,
        .budget = &budget,
    };
    draw_lent(picture.draw, doc, work, page_index, target, device, lent, null) catch |err| {
        try pdf_document.pass_over(err);
    };
    assert(budget.left <= page_work_max);
    assert(target.width <= size_most.width);
    return target;
}

/// Draws page `page_index` of `doc` into `target`, the page's units turned into the
/// target's pixels by `device` (the reader's fit, zoom and rotation), on white, for a
/// page shown to read. Text is drawn in `fonts`, those not yet kept read into the
/// page's memory, `work`; its JBIG2 pictures found in `pictures` and kept there
/// (picture_kept.zig). Shapes are made in `shape_raster`'s rooms and filled in its
/// raster, which must hold a row of the target's width, and is left empty again for the
/// next draw. The page's characters are put in `collector`, when given, by the walk
/// `pdf_text.chars` reads them by: all of them once it returns, some of them when it
/// fails. Every picture appears, as itself or, where the page's memory can't hold it,
/// as a box of the placeholder's gray, and the page goes on past it (picture.zig
/// `draw_or_box`). Its pictures are decoded in `decoders`.
pub fn draw_shown(
    doc: *Document,
    work: std.mem.Allocator,
    decoders: workspace.Memory,
    page_index: u32,
    target: Page,
    device: Matrix,
    fonts: *text_draw.Fonts,
    pictures: *Kept,
    shape_raster: *Raster,
    collector: ?*walk.Collector,
) Error!void {
    assert(page_index < doc.pages.len);
    var budget: Budget = .{ .left = page_work_max };
    const lent: Lent = .{
        .fonts = fonts,
        .pictures = pictures,
        .shape_raster = shape_raster,
        .decoders = decoders,
        .budget = &budget,
    };
    const boxed = picture.draw_or_box;
    try draw_lent(boxed, doc, work, page_index, target, device, lent, collector);
    assert(budget.left <= page_work_max);
}

/// What drawing a page borrows from whoever draws it: the fonts, the pictures kept, the
/// raster and its rooms, where its pictures are decoded, the page's budget of work.
const Lent = struct {
    fonts: *text_draw.Fonts,
    pictures: *Kept,
    shape_raster: *Raster,
    decoders: workspace.Memory,
    budget: *Budget,
};

/// `draw_fitted` or `draw_shown`, its pictures drawn by `draw_picture`, its work charged to
/// what's left of `lent.budget`.
fn draw_lent(
    draw_picture: DrawPicture,
    doc: *Document,
    work: std.mem.Allocator,
    page_index: u32,
    target: Page,
    device: Matrix,
    lent: Lent,
    collector: ?*walk.Collector,
) Error!void {
    assert(page_index < doc.pages.len);
    assert(target.holds_rows());
    const fonts = lent.fonts;
    const shape_raster = lent.shape_raster;
    // What fonts this page reads but can't keep live in its memory, alone
    fonts.start_page();
    for (0..target.height) |y| @memset(target.buf[y * target.stride ..][0..target.width], 255);
    shape_raster.raster.resize(target.width, target.height);
    // Every shape drawn whole, as `Raster.draw` draws them: empty for the next draw
    defer assert(shape_raster.raster.between_shapes());
    const rooms = &shape_raster.rooms;
    // The page's clips' masks, its cells' too, as long as the page is drawn
    var masks: painter_mod.Masks = .{};
    var drawing: Drawing = .{
        .doc = doc,
        .painter = try .init(.{
            .page = target,
            .raster = &shape_raster.raster,
            .rooms = rooms,
            .masks = &masks,
            .work = work,
            .decoders = lent.decoders,
            .budget = lent.budget,
        }),
        .fonts = fonts,
        .pictures = .{ .kept = lent.pictures },
        .device = device,
        .draw_picture = draw_picture,
    };
    const page = doc.pages[page_index];
    if (try transparency.paper_told(doc, work, lent.budget, page.resources)) {
        const alphas = try work.alloc(u8, @as(u32, target.stride) * target.height);
        drawing.painter.surface = .of_clear_page(target, alphas);
    }
    const whole: Clip = .{ .x0 = 0, .y0 = 0, .x1 = target.width, .y1 = target.height };
    const stream = try walk.page_contents(doc, work, page);
    const graphics: State = .{ .ctm = device, .paint = .{ .clip = whole } };
    try walk.walk(doc, work, lent.budget, &drawing, collector, stream, page.resources, graphics);
    assert(drawing.cells_drawn == 0); // Each cell begun ended with its frame
    assert(drawing.layers.count == 0); // Each group and mask begun ended with its frame
    assert(drawing.layers.room.used == 0);
    // Each cell's content let go of as its tile was made, but one the walk refused last
    if (drawing.pending == null) assert(drawing.cell_room.used == 0);
}

/// How a page's pictures are drawn: whole or failing (picture.zig `draw`, for
/// `draw_fitted`), or boxed where memory can't hold them (`draw_or_box`, for `draw_shown`).
const DrawPicture = *const fn (
    painter: *Painter,
    made: *picture.Made,
    spaces: *color_mod.Spaces,
    doc: *Document,
    ctm: Matrix,
    paint: *const Paint,
    resources: Dict,
    source: picture.Source,
) Error!void;

/// What a page is drawn with as the walk reads it, the walk's sink (pdf/walk.zig): its
/// fonts, what it paints through, and how it draws pictures.
const Drawing = struct {
    doc: *Document,
    draw_picture: DrawPicture,
    painter: Painter,
    /// The fonts lent by whoever draws, kept from page to page.
    fonts: *text_draw.Fonts,
    /// The fonts this page reads that aren't kept, in its memory: each read once a page.
    page_fonts: std.AutoHashMapUnmanaged(walk.FontName, *text_draw.Font) = .empty,
    /// The page's pictures' grays, each made once however often it's drawn, and the
    /// JBIG2 pictures kept from drawing to drawing, lent.
    pictures: picture.Made,
    /// The colour spaces the page has read, each once however often it's set.
    spaces: color_mod.Spaces = .empty,
    /// The shadings the page has read, each once however often it's painted.
    shadings: shading.Shadings = .empty,
    /// The page's space to the device's: where its patterns are placed from (8.7.3.1).
    /// Inside a pattern's cell, the cell's space to the pixels it's drawn in.
    device: Matrix,
    /// The tiling patterns' tiles the page has made, each once however often it's set.
    tiles: tile.Tiles = .{},
    /// The cell handed to the walk last, its run, until the walk begins it: never, when
    /// the walk refuses it (inside itself, or too deep), or another colour is set.
    pending: ?CellPending = null,
    /// The cells being drawn, innermost last, each with what it was drawn from: no more
    /// than the walk's frames.
    cells: [walk.forms_depth_max]CellBegun = undefined,
    cells_drawn: u32 = 0,
    /// Where the cells' content is unpacked, each cell's as long as it's drawn.
    cell_room: page_work.Room = .{ .bytes_most = cell_room_bytes_most },
    /// The layers the page's transparency groups and soft masks are drawn into.
    layers: transparency.Layers = .{},

    /// A run of a pattern's cell (tile.zig `runs_max`): the tile it's drawn for, and the
    /// cell as the walk runs it.
    /// Its content lies in the cells' room from `mark` on.
    const CellPending = struct { tile: *tile.Tile, cell: walk.Cell, run: u32, mark: u32 };
    /// A cell's run being drawn, as it was handed to the walk, and the device it was begun
    /// in, put back as it ends.
    const CellBegun = struct { was: CellPending, run: Painter.CellRun, device: Matrix };

    /// Picture `source` the content asks drawn in `graphics`, as the drawing draws
    /// pictures (`draw_picture`), its grays made once a page.
    fn picture_drawn(
        drawing: *Drawing,
        graphics: *const State,
        resources: Dict,
        source: picture.Source,
    ) Error!void {
        const painter = &drawing.painter;
        assert(painter.raster.between_shapes()); // A picture is no shape
        const ctm = graphics.ctm;
        const made = &drawing.pictures;
        const spaces = &drawing.spaces;
        const doc = drawing.doc;
        const state = &graphics.paint;
        try drawing.draw_picture(painter, made, spaces, doc, ctm, state, resources, source);
        assert(painter.raster.between_shapes());
    }

    /// A transparency group's form begun by the walk in `graphics`, its `/Group`
    /// dictionary `attributes`, drawn into a layer of its own as its painting asks
    /// (transparency.zig `Layers.group_begun`).
    pub fn group_begun(drawing: *Drawing, graphics: *State, attributes: Dict) Error!void {
        const painter = &drawing.painter;
        const state = &graphics.paint;
        const isolated = try transparency.isolated_flag(drawing.doc, attributes);
        try drawing.layers.group_begun(painter, state, isolated);
        assert(painter.surface.box.x1 <= painter.page.width);
    }

    /// The font `named` gives, read the first time it's asked for: kept, or this page's.
    pub fn font(drawing: *Drawing, named: Object) Error!?*text_draw.Font {
        const name = walk.FontName.of(named) orelse return null;
        if (drawing.page_fonts.get(name)) |page_font| return page_font;
        const read_font = try drawing.fonts.get(drawing.doc, drawing.painter.work, named) orelse
            return null;
        switch (read_font.lifetime) {
            .kept => {},
            .page => try drawing.page_fonts.putNoClobber(drawing.painter.work, name, read_font),
        }
        if (read_font.lifetime == .page) assert(drawing.page_fonts.get(name).? == read_font);
        return read_font;
    }

    /// A glyph placed, drawn in its font, or its Type 3 description handed back for the
    /// walk to run; nothing with no font set.
    pub fn glyph(
        drawing: *Drawing,
        graphics: *const State,
        placed: text_state.Placed,
    ) Error!?walk.GlyphDescription {
        const set_in = graphics.font orelse return null;
        assert(graphics.text.mode <= text_state.mode_invisible_clip); // The last mode
        const set: text_draw.Setting = .{
            .font = set_in,
            .mode = graphics.text.mode,
            .ctm = graphics.ctm,
            .paint = &graphics.paint,
        };
        return text_draw.draw(&drawing.painter, drawing.fonts, set, placed);
    }

    /// What the content asks drawn or set, each command whole, a picture it asks drawn
    /// drawn as the drawing draws pictures.
    pub fn command(
        drawing: *Drawing,
        graphics: *State,
        resources: Dict,
        walk_command: walk.Command,
    ) Error!void {
        const source = try drawing.command_run(graphics, resources, walk_command) orelse return;
        try drawing.picture_drawn(graphics, resources, source);
    }

    /// The transparency group drawn in a layer of its own ended, its layer put onto
    /// what's under it (transparency.zig `Layers`).
    pub fn group_ended(drawing: *Drawing, under: *State) Error!void {
        drawing.layers.group_ended(&drawing.painter, &under.paint);
    }

    pub fn mask_begun(drawing: *Drawing, graphics: *State) Error!void {
        return drawing.layers.mask_begun(&drawing.painter, &graphics.paint);
    }

    pub fn mask_ended(drawing: *Drawing, under: *State) Error!void {
        return drawing.layers.mask_ended(&drawing.painter, &under.paint);
    }

    /// What the content asks drawn or set, each command whole: null once it's done, or
    /// the picture it asks drawn, which `command` draws.
    fn command_run(
        drawing: *Drawing,
        graphics: *State,
        resources: Dict,
        walk_command: walk.Command,
    ) Error!?picture.Source {
        const painter = &drawing.painter;
        const state = &graphics.paint;
        const ctm = graphics.ctm;
        assert(painter.raster.between_shapes()); // The raster is left empty after each shape
        switch (walk_command) {
            .move_to => |at| painter.path.move_to(in_device(ctm, at)),
            .line_to => |at| painter.path.line_to(in_device(ctm, at)),
            .curve_to => |curve| curve_to(painter, ctm, curve),
            .rectangle => |rect| rectangle(painter, ctm, rect),
            .close => painter.path.close(),
            .painting => |painting| try paint(painter, state, ctm, painting),
            .shading => |name| try drawing.shade(graphics, resources, name),
            .line_width => |width| state.line_width = width,
            .line_cap => |cap| state.cap = cap_of(cap),
            .line_join => |join| state.join = join_of(join),
            .miter_limit => |limit| state.miter_limit = limit,
            .dash => |dash| set_dash(state, dash),
            .text_end => state.clip = try painter.text_clip_end(state.clip),
            .save => painter.masks.save(),
            .restore => painter.masks.restore(),
            .color_space => |set| {
                const spaces = &drawing.spaces;
                try set_color_space(drawing.doc, painter.work, spaces, state, resources, set);
            },
            .image => |stream| return .{ .stream = stream },
            .inline_image => |image| return .{ .inline_image = image },
        }
        assert(painter.raster.between_shapes());
        return null;
    }

    /// A colour set (8.6.8): its space a device space the operator names, or the
    /// target's own; the gray its components make in it, or, in a pattern space, the
    /// pattern the last of them names, a tiling pattern's made ready as each operator
    /// paints in it (`ink_ready`).
    pub fn color(
        drawing: *Drawing,
        graphics: *State,
        resources: Dict,
        set: walk.Color,
    ) Error!void {
        const state = &graphics.paint;
        const space = switch (set.target) {
            .fill => &state.fill_space,
            .stroke => &state.stroke_space,
        };
        const painted = switch (set.target) {
            .fill => &state.fill,
            .stroke => &state.stroke,
        };
        if (set.space) |named| space.* = switch (named) {
            .gray => .gray,
            .rgb => .rgb,
            .cmyk => .cmyk,
        };
        painted.* = switch (space.*) {
            .pattern => |under| try drawing.pattern_ink(graphics, resources, set, under),
            .gray, .rgb, .cmyk, .lab, .tint, .inks, .indexed => .{
                .gray = color_mod.of(space.*, set.components),
            },
        };
        if (set.space != null) assert(space.* != .indexed); // A device space, named
        assert(space.components() <= color_mod.components_max);
    }

    /// The inks about to be painted in made ready: a tiling pattern set (`Ink.pattern`)
    /// made ready for what this operator's painting reaches, through a tile the page has
    /// made that holds it, or a new one, whose cell is handed back for the walk to draw
    /// before it paints; the fill's first, the stroke's when the walk asks again. The
    /// state keeps the pattern as asked, so each operator is made ready for its own
    /// reach. Null once every ink is ready.
    pub fn ink_ready(drawing: *Drawing, graphics: *State) Error!?walk.Cell {
        // A cell handed back before and not begun was refused: never drawn, its
        // content let go of
        if (drawing.pending) |refused| drawing.cell_room.rewind(refused.mark);
        drawing.pending = null;
        // One of the page's own operators, not of a cell drawn for one: the tiles made
        // for those before it are done with, found again or their memory given up
        if (drawing.cells_drawn == 0) drawing.tiles.operator += 1;
        const state = &graphics.paint;
        const inks = [_]struct { *Ink, Painted }{
            .{ &state.fill, .filled },
            .{ &state.stroke, .stroked },
        };
        for (inks) |each| {
            const painted, const how = each;
            if (painted.* != .pattern) continue;
            const set = &painted.pattern;
            const seen = painted_reach(&drawing.painter, graphics, how);
            set.ready = try drawing.tiled_ink(set.asked, seen);
            const pending = drawing.pending orelse continue;
            assert(pending.run == 0); // A new tile's first run
            return pending.cell;
        }
        assert(drawing.pending == null);
        return null;
    }

    /// What the pattern the last of `set`'s components names paints in (8.7.3), placed
    /// by its matrix in the content stream's default space: a shading pattern's grays,
    /// or nothing for one whose shading can't be read; a tiling pattern's tile, an
    /// uncoloured one's painted in the colour the components before its name give in
    /// `under`; a name no pattern has, or a type none is, the pattern gray.
    // Assertions: it reads the file's own pattern, which may hold anything.
    fn pattern_ink(
        drawing: *Drawing,
        graphics: *const State,
        resources: Dict,
        set: walk.Color,
        under: ?color_mod.Base,
    ) Error!Ink {
        const components = set.components;
        const flat: Ink = .{ .gray = color_mod.pattern_gray };
        if (components.len == 0) return flat;
        const name = components[components.len - 1].as_name() orelse return flat;
        const doc = drawing.doc;
        const patterns = try doc.dict_of(resources.get("Pattern")) orelse return flat;
        const named = patterns.get(name) orelse return flat;
        const pattern = try doc.dict_of(named) orelse return flat;
        const kind = (try doc.deref(pattern.get("PatternType") orelse .null)).number();
        var matrix: Matrix = .{};
        if (pattern.get("Matrix")) |given| {
            const value = try doc.deref(given);
            if (value == .array) matrix = Matrix.of(value.array) orelse .{};
        }
        const to_device = matrix.then(graphics.stream_space).then(drawing.device);
        if (kind == tiling_pattern) {
            // A tiling pattern is a stream, so given by reference: one in place is none
            if (named != .ref) return .nothing;
            // An uncoloured pattern's colour, in a space that names none taken as gray
            const in_space: color_mod.Space = if (under) |base| base.space() else .gray;
            const gray = color_mod.of(in_space, components[0 .. components.len - 1]);
            const asked: tiling.Asked = .{
                .ref = named.ref,
                .dict = pattern,
                .to_device = to_device,
                .gray = gray,
            };
            return .{ .pattern = .{ .asked = asked } };
        }
        if (kind != shading_pattern) return flat;
        const given = pattern.get("Shading") orelse return .nothing;
        const read = try drawing.shading_read(given, to_device) orelse return .nothing;
        const painted: shading.Painted = .of_pattern(read);
        const painter = &drawing.painter;
        const shaded: shading.Shaded = .of(read, to_device, painted, painter.budget, painter.page);
        return .{ .shaded = shaded };
    }

    /// The tiling pattern `asked` made ready for an operator painting inside `seen`,
    /// which all it paints is inside (`painted_reach`): a tile the page has made that
    /// holds it, or a new one, its cell handed to the walk to draw (`pending`); nothing
    /// where none of it shows, the pattern gray for one whose tile doesn't fit what's
    /// left of the page's memory for them. An uncoloured one painted in its gray.
    fn tiled_ink(drawing: *Drawing, asked: tiling.Asked, seen: raster.Box) Error!tile.Ready {
        const flat: tile.Ready = .{ .gray = color_mod.pattern_gray };
        const cell = try tiling.cell_of(drawing.doc, asked.dict) orelse return .nothing;
        const plan = switch (tile.Plan.of(asked.ref.num, &cell, asked.to_device, seen)) {
            .planned => |plan| plan,
            .nothing => return .nothing,
            .too_large => return flat,
        };
        const made = drawing.tiles.find(plan) orelse
            try drawing.tile_begun(&asked, drawing.tile_planned(&asked, &cell, plan)) orelse
            return flat;
        assert(made.plan.pattern == asked.ref.num);
        const gray = if (made.plan.coloured) null else asked.gray;
        return .{ .tiled = .{ .tile = made, .gray = gray } };
    }

    /// The plan a new tile is made by for `asked`, its cell `cell`, whose operator's own
    /// reach `plan` is, no tile serving it: that, or, once the tiles made for the pattern
    /// placed so take as much memory as it, one grown from the last (`tile.grown_reach`)
    /// that fits what's left of the page's memory for tiles and the raster's band. So a
    /// few shapes in a pattern take tiles of their own reach, and shapes scattered over a
    /// page in one take a few tiles grown, never a tile each and a search through them,
    /// their memory no more than twice what tiles of each one's reach would take.
    fn tile_planned(
        drawing: *Drawing,
        asked: *const tiling.Asked,
        cell: *const tile.Cell,
        plan: tile.Plan,
    ) tile.Plan {
        assert(plan.pattern == asked.ref.num);
        assert(drawing.tiles.find(plan) == null);
        const placed = drawing.tiles.placed(plan) orelse return plan;
        const page = drawing.painter.page;
        const reach = tile.grown_reach(placed.last.plan.seen, plan.seen, page.width, page.height);
        const grown = switch (tile.Plan.of(asked.ref.num, cell, asked.to_device, reach)) {
            .planned => |grown| grown,
            .nothing, .too_large => return plan,
        };
        // Grown once the memory its smaller tiles take has paid for it
        if (placed.bytes < grown.bytes()) return plan;
        if (!(grown.bytes() <= drawing.tiles.bytes_left)) return plan;
        // A cell grown may be wider than the raster draws across
        if (!drawing.painter.raster.holds(grown.x.cell_pixels)) return plan;
        // It holds the operator's reach, but its cell's edges are rounded apart
        if (!grown.serves(plan)) return plan;
        return grown;
    }

    /// A new tile for `plan`, of the pattern `asked`: its cell's content unpacked on top
    /// of the cells' room (`unpacked`), handed to the walk to draw (`pending`), and let go
    /// of once its tile is made (`cell_ended`). Null when its cell can't be read, is wider
    /// than the raster's band, or the tile doesn't fit what's left of the page's memory
    /// for them: the pattern stands in as its gray.
    fn tile_begun(
        drawing: *Drawing,
        asked: *const tiling.Asked,
        plan: tile.Plan,
    ) Error!?*tile.Tile {
        assert(plan.pattern == asked.ref.num);
        assert(drawing.tiles.find(plan) == null);
        const painter = &drawing.painter;
        if (!painter.raster.holds(plan.x.cell_pixels)) return null;
        const doc = drawing.doc;
        const room = &drawing.cell_room;
        const mark = room.used;
        const content = try unpacked(room, painter.work, doc, asked.ref) orelse return null;
        const fresh = try drawing.tiles.make(painter.work, plan) orelse {
            room.rewind(mark);
            return null;
        };
        const cell: walk.Cell = .{
            .ref = asked.ref,
            .content = content,
            .matrix = plan.cell_matrix(),
            .resources = try doc.dict_of(asked.dict.get("Resources")),
            .uncolored = !plan.coloured,
        };
        drawing.pending = .{ .tile = fresh, .cell = cell, .run = 0, .mark = mark };
        return fresh;
    }

    /// The cell handed back last begun by the walk, in `graphics`: drawn from now on
    /// into its run's page, by a painter of its own (`Painter.for_cell`), the cell's
    /// space to its pixels its device, its paint the initial state's (8.7.3.1), clipped
    /// to the page. What it's drawn from kept, put back as it ends.
    pub fn cell_begun(drawing: *Drawing, graphics: *State) Error!void {
        const was = drawing.pending.?; // The walk begins only the cell handed back
        drawing.pending = null;
        assert(drawing.cells_drawn < drawing.cells.len); // No deeper than the walk's frames
        const begun = &drawing.cells[drawing.cells_drawn];
        begun.was = was;
        begun.device = drawing.device;
        try begun.run.begin(&drawing.painter, was.tile, was.run);
        drawing.cells_drawn += 1;
        drawing.device = was.cell.matrix;
        const page = drawing.painter.page;
        graphics.paint = .{ .clip = .{ .x0 = 0, .y0 = 0, .x1 = page.width, .y1 = page.height } };
    }

    /// The innermost cell begun has ended: its painter and device put back, and the
    /// cell handed back to be run again, on black, or, its runs all drawn, its tile made
    /// from them.
    pub fn cell_ended(drawing: *Drawing) Error!?walk.Cell {
        assert(drawing.cells_drawn > 0); // The walk ends only the cells it begun
        drawing.cells_drawn -= 1;
        const ended = &drawing.cells[drawing.cells_drawn];
        assert(ended.run.tile == ended.was.tile);
        drawing.device = ended.device;
        if (ended.run.end(&drawing.painter)) |next| {
            drawing.pending = ended.was;
            drawing.pending.?.run = next;
            return ended.was.cell;
        }
        // Its content let go of, and any a cell inside it handed back and the walk
        // refused: the room as it was before the cell's content was unpacked
        drawing.pending = null;
        drawing.cell_room.rewind(ended.was.mark);
        return null;
    }

    /// `gs` (8.4.5): the graphics state parameter dictionary `parameters` set, but for
    /// its font, which the walk sets, and its soft mask (11.6.5.2): none, or the mask
    /// its dictionary asks for, its group handed back for the walk to draw
    /// (transparency.zig `Layers.mask_begun`), the state without a mask until it's made.
    /// Null when no group's to be drawn.
    // Assertions: it reads the file's own dictionary, whatever it holds.
    pub fn graphics_state(
        drawing: *Drawing,
        graphics: *State,
        parameters: Dict,
    ) Error!?pdf_object.Ref {
        const doc = drawing.doc;
        const state = &graphics.paint;
        try parameters_set(doc, drawing.painter.budget, state, parameters);
        const given = parameters.get("SMask") orelse return null;
        drawing.painter.masks.let_go(state.soft_mask);
        state.soft_mask = null;
        const work = drawing.painter.work;
        const spaces = &drawing.spaces;
        const asking = try transparency.mask_asked(doc, work, spaces, given) orelse return null;
        drawing.layers.asked = asking.asked;
        return asking.group;
    }

    /// `sh` (8.7.4.2): the shading the resources name painted over the clip, in user
    /// space; nothing for one that can't be read.
    fn shade(drawing: *Drawing, graphics: *const State, resources: Dict, name: Object) Error!void {
        const named = try drawing.doc.dict_of(resources.get("Shading")) orelse return;
        const given = named.get(name.as_name() orelse return) orelse return;
        const ctm = graphics.ctm;
        const read = try drawing.shading_read(given, ctm) orelse return;
        const painter = &drawing.painter;
        const shaded: shading.Shaded = .of(read, ctm, .of_sh(read), painter.budget, painter.page);
        drawing.painter.paint_shading(&shaded, &graphics.paint);
    }

    /// The shading `given`, to be painted through `to_device`, read once a page: null
    /// for one that can't be read, or placed by a transform that squashes it flat.
    fn shading_read(
        drawing: *Drawing,
        given: Object,
        to_device: Matrix,
    ) Error!?*const shading.Shading {
        if (to_device.inverted() == null) return null; // Squashed flat: nowhere
        // Device pixels to a unit of shading space, as a mesh is cut by
        const scale = to_device.scale();
        const painter = &drawing.painter;
        const doc = drawing.doc;
        const budget = painter.budget;
        const shadings = &drawing.shadings;
        const spaces = &drawing.spaces;
        const work = painter.work;
        const read = try shading.kept(doc, work, spaces, shadings, given, scale, budget) orelse
            return null;
        assert(read.work >= 1);
        return read;
    }
};

/// The most a page's pattern cells' room (`Drawing.cell_room`, 8.7.3.2) holds: the
/// bytes of cells and masks' groups a page's walk reads (pdf/walk.zig
/// `drawn_walked_max`), which a cell's content is charged to. Each cell's content is
/// put on top of that of the cells drawing it and let go of as its tile is made, so a
/// page of hundreds of cells holds at once only the content of those drawn inside each
/// other; a cell whose content doesn't fit stands in as its pattern's gray. A form's
/// and a Type 3 glyph's content is the walk's, kept for the page instead, as each is
/// drawn again and again, where a cell is drawn once into its tile.
const cell_room_bytes_most = walk.drawn_walked_max;
/// How often the cells' room is made again, each twice as large, from its least to most.
const cell_room_growths_max =
    std.math.log2_int(u32, cell_room_bytes_most / page_work.Room.bytes_least) + 1;

comptime {
    assert(page_work.Room.bytes_least << (cell_room_growths_max - 1) >= cell_room_bytes_most);
    assert(cell_room_bytes_most <= page_work.page_work_bytes / 4);
}

/// Content stream `ref` unpacked on top of what `room` holds, the block made larger in
/// `work` while no cell's content is in it; null for content that can't be read, or
/// doesn't fit.
fn unpacked(
    room: *page_work.Room,
    work: std.mem.Allocator,
    doc: *Document,
    ref: pdf_object.Ref,
) Error!?walk.Content {
    assert(room.bytes_most == cell_room_bytes_most);
    for (0..cell_room_growths_max + 1) |_| {
        var fixed: std.heap.FixedBufferAllocator = .init(room.left());
        if (walk.content_of(doc, fixed.allocator(), ref, cell_room_bytes_most)) |read| {
            // Kept only when read: what reading one that can't be took is free again
            const content = read orelse return null;
            _ = room.take(@intCast(fixed.end_index));
            return content;
        } else |err| switch (err) {
            error.OutOfMemory => {}, // The room too small for it
        }
        // A cell inside another unpacks into what's left: the block holds content
        const larger: u32 = @intCast(room.block.len + 1);
        if (!try room.grown(work, larger)) return null;
    }
    return null;
}

/// A pattern's `/PatternType` (8.7.3.1, tables 75 and 76): a tiling pattern's, or a
/// shading pattern's.
const tiling_pattern = 1;
const shading_pattern = 2;

/// How a path is painted in an ink: filled, or stroked.
const Painted = enum { filled, stroked };

/// The pixels what's about to be painted may reach: the clip's box, narrowed to the path
/// being painted, a pixel past its points filled, and as far as its stroke may reach
/// stroked (path.zig `Stroke.reach`, a pixel more); the clip's box
/// alone for text or a picture, which leave no path.
fn painted_reach(painter: *const Painter, graphics: *const State, how: Painted) raster.Box {
    const clip = graphics.paint.clip.box();
    const points = painter.path.points.items;
    if (points.len == 0) return clip;
    const past: f32 = switch (how) {
        .filled => 1,
        .stroked => stroked: {
            var dashes: [path_mod.dash_max]f32 = undefined;
            const stroke = painter_mod.stroke_of(&graphics.paint, graphics.ctm, &dashes);
            break :stroked stroke.reach() + 1;
        },
    };
    var low: [2]f32 = .{ std.math.floatMax(f32), std.math.floatMax(f32) };
    var high: [2]f32 = .{ -std.math.floatMax(f32), -std.math.floatMax(f32) };
    for (points) |point| {
        low = .{ @min(low[0], point.x), @min(low[1], point.y) };
        high = .{ @max(high[0], point.x), @max(high[1], point.y) };
    }
    const reach: [4]f32 = .{ low[0] - past, low[1] - past, high[0] + past, high[1] + past };
    const across: [2]f32 = .{ @floatFromInt(clip.x0), @floatFromInt(clip.x1) };
    const down: [2]f32 = .{ @floatFromInt(clip.y0), @floatFromInt(clip.y1) };
    const box: [4]f32 = .{
        std.math.clamp(@floor(reach[0]), across[0], across[1]),
        std.math.clamp(@floor(reach[1]), down[0], down[1]),
        std.math.clamp(@ceil(reach[2]), across[0], across[1]),
        std.math.clamp(@ceil(reach[3]), down[0], down[1]),
    };
    // A point no number gives: the clip's box, as far as anything may reach
    for (box) |side| if (!std.math.isFinite(side)) return clip;
    const x0: u32 = @intFromFloat(box[0]);
    const y0: u32 = @intFromFloat(box[1]);
    const narrowed: raster.Box = .{
        .x0 = x0,
        .y0 = y0,
        .x1 = @max(x0, @as(u32, @intFromFloat(box[2]))),
        .y1 = @max(y0, @as(u32, @intFromFloat(box[3]))),
    };
    assert(narrowed.x1 <= clip.x1);
    assert(narrowed.y1 <= clip.y1);
    return narrowed;
}

/// A point of user space as the device's: through the current transformation.
fn in_device(ctm: Matrix, at: walk.Point) Point {
    const device_point = ctm.apply(at.x, at.y);
    return .{ .x = device_point[0], .y = device_point[1] };
}

/// The raster's fill rule for a rule the content names.
fn rule_of(rule: walk.Rule) raster.Rule {
    return switch (rule) {
        .nonzero => .nonzero,
        .even_odd => .even_odd,
    };
}

/// `c`, `v` and `y` (8.5.2.2): `v`'s first control point the current point, where the
/// path is; a curve with no start begins one at its end.
fn curve_to(painter: *Painter, ctm: Matrix, curve: walk.Curve) void {
    const second = in_device(ctm, curve.control_second);
    const to = in_device(ctm, curve.to);
    const current = painter.path.current orelse second;
    const first = if (curve.control_first) |at| in_device(ctm, at) else current;
    painter.path.curve_to(painter.budget, first, second, to);
}

/// `re`: a closed subpath of the rectangle's corners in turn, through the transform,
/// kept as a rectangle by the path; it takes a move alone's place, as any move does.
fn rectangle(painter: *Painter, ctm: Matrix, rect: walk.Rectangle) void {
    const count = painter.path.contours.items.len;
    painter.path.rectangle(.{
        in_device(ctm, .{ .x = rect.x, .y = rect.y }),
        in_device(ctm, .{ .x = rect.x + rect.width, .y = rect.y }),
        in_device(ctm, .{ .x = rect.x + rect.width, .y = rect.y + rect.height }),
        in_device(ctm, .{ .x = rect.x, .y = rect.y + rect.height }),
    });
    assert(painter.path.current != null); // Closed back to its corner
    // A contour of its own, or in place of a move alone just before it, or none for a
    // path out of room
    assert(painter.path.contours.items.len >= count);
    assert(painter.path.contours.items.len <= count + 1);
}

/// The painting operators (8.5.3): fill, stroke, both, or neither; then any clip the
/// path asked for, and the path is done.
fn paint(
    painter: *Painter,
    state: *Paint,
    ctm: Matrix,
    painting: walk.Painting,
) error{OutOfMemory}!void {
    if (painting.close) painter.path.close();
    if (painting.fill) |rule| {
        painter.fill(rule_of(rule), state);
    }
    if (painting.stroke) {
        var dashes: [path_mod.dash_max]f32 = undefined;
        const style = painter_mod.stroke_of(state, ctm, &dashes);
        painter.stroke(painter.path, style, state);
    }
    if (painting.clip) |rule| state.clip = try painter.clip_to(state.clip, rule_of(rule));
    painter.path.clear();
    assert(painter.path.contours.items.len == 0);
    assert(painter.raster.between_shapes());
}

/// `cs` and `CS` (8.6.8): the space the resources name, or a device space by name, its
/// initial colour with it.
fn set_color_space(
    doc: *Document,
    work: std.mem.Allocator,
    spaces: *color_mod.Spaces,
    state: *Paint,
    resources: Dict,
    set: @FieldType(walk.Command, "color_space"),
) Error!void {
    const target = set.target;
    const space = try color_mod.named(doc, work, spaces, resources, set.name);
    assert(space.components() >= 1);
    assert(space.components() <= color_mod.components_max);
    switch (target) {
        .fill => {
            state.fill_space = space;
            state.fill = .{ .gray = color_mod.initial(space) };
        },
        .stroke => {
            state.stroke_space = space;
            state.stroke = .{ .gray = color_mod.initial(space) };
        },
    }
}

/// `d`, or a graphics state's `/D`: the pattern's lengths and phase, kept as the line's.
fn set_dash(state: *Paint, dash: walk.Dash) void {
    comptime assert(walk.dash_lengths_max <= path_mod.dash_max);
    assert(dash.count <= walk.dash_lengths_max);
    @memcpy(state.dashes[0..dash.count], dash.lengths[0..dash.count]);
    state.dash_count = dash.count;
    state.dash_phase = dash.phase;
}

/// A graphics state parameter dictionary's (8.4.5, table 58) line style, constant
/// opacities (11.6.4.4) and blend mode (11.6.3) set in `state`, its work `budget`'s.
// Assertions: it only reads the file's own dictionary; `walk.Dash.of` reads the dashes.
fn parameters_set(
    doc: *Document,
    budget: *Budget,
    state: *Paint,
    parameters: Dict,
) Error!void {
    if (parameters.get("LW")) |value| {
        const width = (try doc.deref(value)).number() orelse painter_mod.line_width_default;
        state.line_width = @floatCast(@max(width, 0));
    }
    if (parameters.get("LC")) |value| {
        state.cap = cap_of(.of((try doc.deref(value)).number() orelse 0));
    }
    if (parameters.get("LJ")) |value| {
        state.join = join_of(.of((try doc.deref(value)).number() orelse 0));
    }
    if (parameters.get("CA")) |value| state.stroke_alpha = opacity(try doc.deref(value));
    if (parameters.get("ca")) |value| state.fill_alpha = opacity(try doc.deref(value));
    if (parameters.get("D")) |value| {
        const dash = try doc.deref(value);
        if (dash == .array and dash.array.len == 2) {
            set_dash(state, .of(dash.array[0], dash.array[1]));
        }
    }
    if (parameters.get("BM")) |value| {
        state.blend = try transparency.blend_of(doc, budget, value);
    }
}

fn opacity(value: Object) f32 {
    const number = value.number() orelse return 1;
    return @floatCast(std.math.clamp(number, 0, 1));
}

/// A line cap as a stroke draws it.
fn cap_of(cap: walk.LineCap) path_mod.Cap {
    return switch (cap) {
        .butt => .butt,
        .round => .round,
        .square => .square,
    };
}

/// A line join as a stroke draws it.
fn join_of(join: walk.LineJoin) path_mod.Join {
    return switch (join) {
        .miter => .miter,
        .round => .round,
        .bevel => .bevel,
    };
}

/// A page of the test PDFs drawn into pixels, `size` square at one pixel a unit.
fn test_draw(alloc: std.mem.Allocator, page_content: []const u8, size: u32) ![]u8 {
    assert(size > 0);
    const stream = try test_files.stream(alloc, "", page_content);
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 40 40] /Contents 4 0 R " ++
            "/Resources << /XObject << /Im 5 0 R >> /ColorSpace << /Self 6 0 R >> >> >>",
        stream,
        "<< /Type /XObject /Subtype /Image /Width 2 /Height 1 /BitsPerComponent 8 " ++
            "/ColorSpace /DeviceGray /Length 2 >>\nstream\n\x00\xff\nendstream",
        "[/Indexed 6 0 R 255 <00>]",
    });
    var doc = try Document.open(alloc, pdf, "");
    const pixels = try alloc.alloc(u8, size * size);
    const target: Page = .{ .buf = pixels, .width = size, .height = size, .stride = size };
    // The page's units to pixels: y flipped, as a page's y runs up and the screen's down
    const scale: f32 = @as(f32, @floatFromInt(size)) / 40;
    const to_device: Matrix = .{ .a = scale, .d = -scale, .f = @floatFromInt(size) };
    var shape_raster = try Raster.init(alloc, size, size);
    var fonts = try Fonts.init(alloc, null);
    var kept_none: Kept = .none;
    try draw_shown(
        &doc,
        alloc,
        test_decoders,
        0,
        target,
        to_device,
        &fonts,
        &kept_none,
        &shape_raster,
        null,
    );
    assert(pixels.len == @as(u64, size) * size);
    return pixels;
}

fn pixel_at(pixels: []const u8, size: u32, x: u32, y: u32) u8 {
    return pixels[y * size + x];
}

/// The tests' decoders: the testing allocator, as large a workspace as the app's.
const test_decoders: workspace.Memory = .{
    .parent = std.testing.allocator,
    .limit = workspace.bytes_max,
};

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

test "a page filling in an indexed space built on itself draws, refused, not read forever" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Once, setting the colour read the space inside itself until the stack ran out
    const pixels = try test_draw(arena.allocator(), "/Self cs 0 sc 0 0 20 20 re f", 40);
    try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 40, 5, 35)); // As gray, black
}

test "inline pictures drawn one after another each in its own indexed space in place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // The same index, 0, black in the first picture's table and white in the second's:
    // once, the second was drawn in the first's space, kept by the address both were
    // read at; and `/I`, Indexed abbreviated, read as gray
    const content = "q 20 0 0 20 0 0 cm BI /W 1 /H 1 /BPC 8 /CS [/I /G 1 <00ff>] " ++
        "ID \x00 EI Q q 20 0 0 20 20 0 cm BI /W 1 /H 1 /BPC 8 /CS [/I /G 1 <ff00>] " ++
        "ID \x00 EI Q";
    const pixels = try test_draw(arena.allocator(), content, 40);
    try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 40, 10, 30));
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 30, 30));
}

test "a bowtie clips to its two triangles, never to the box its corners sit on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Once, any four points on a box's corners were taken for the box: the bowtie
    // clipped nothing away
    const content = "0 0 m 10 10 l 10 0 l 0 10 l h W n 0 g 0 0 10 10 re f";
    const pixels = try test_draw(arena.allocator(), content, 40);
    try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 40, 1, 34)); // Its left triangle
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 5, 38)); // Between the two
}

test "a page of thousands of lines dashed a thousandth of a unit draws in bounded time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Once, each line was cut into up to 4096 dashes for each band of the page, a draw
    // taking seconds, and past those the pattern went wrong. Each step along its dashes
    // is work for the page's budget, which its time on the device bounds: they spend it
    // and are passed over, with what the page draws after them, what it drew before kept
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "0 g 0 0 10 10 re f [0.001 0.001] 0 d 0.1 w ");
    const lines = 3000;
    for (0..lines) |line| {
        try content.print(alloc, "0 {d} m 40 {d} l ", .{ line % 40, line * 7 % 40 });
    }
    try content.appendSlice(alloc, "S 0 g 30 30 10 10 re f");
    const pixels = try test_draw(alloc, content.items, 40);
    try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 40, 5, 35)); // Drawn before
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 20, 20)); // The lines
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 35, 5)); // After them
}

test "random content draws safely" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x706167);
    const inline_picture = "BI /W 1 /H 1 /BPC 8 /CS /G ID \x80 EI";
    const words = [_][]const u8{
        "q",  "Q",  "1",              "0",  "-5",           "100", "0.5", "re",
        "m",  "l",  "c",              "h",  "f",            "S",   "B*",  "W",
        "n",  "cm", "g",              "rg", "k",            "w",   "d",   "[2 1]",
        "J",  "j",  "/Im",            "Do", inline_picture, "v",   "y",   "/Self",
        "cs", "sc", "1 0 0 1 3 4 cm", "s",  "b*",           "W*",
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

/// The ink in `pixels` (size square): how many pixels aren't white.
fn ink(pixels: []const u8) u32 {
    var count: u32 = 0;
    for (pixels) |pixel| count += @intFromBool(pixel < 200);
    return count;
}

/// A one-page PDF writing "HH" at 40 units in font `font`, with `objects` after it.
fn text_page(
    alloc: std.mem.Allocator,
    mode: u8,
    font: []const u8,
    objects: []const []const u8,
) ![]u8 {
    assert(mode <= text_state.mode_invisible_clip);
    assert(font.len > 0);
    const show = "BT /F1 40 Tf {d} Tr 5 10 Td (HH) Tj ET";
    const content = try std.fmt.allocPrint(alloc, show, .{mode});
    const stream = try test_files.stream(alloc, "", content);
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> >> >>",
        stream,
        font,
    });
    try bodies.appendSlice(alloc, objects);
    return test_files.pdf(alloc, bodies.items);
}

fn drawn(alloc: std.mem.Allocator, pdf: []const u8) ![]u8 {
    var fonts = try Fonts.init(alloc, null);
    return drawn_with(alloc, pdf, &fonts);
}

fn drawn_with(alloc: std.mem.Allocator, pdf: []const u8, fonts: *Fonts) ![]u8 {
    var doc = try Document.open(alloc, pdf, "");
    assert(doc.pages.len == 1); // As `text_page` makes it
    const pixels = try alloc.alloc(u8, 100 * 60);
    const target: Page = .{ .buf = pixels, .width = 100, .height = 60, .stride = 100 };
    var shape_raster = try Raster.init(alloc, target.width, target.height);
    var kept_none: Kept = .none;
    const device: Matrix = .{ .d = -1, .f = 60 };
    try draw_shown(
        &doc,
        alloc,
        test_decoders,
        0,
        target,
        device,
        fonts,
        &kept_none,
        &shape_raster,
        null,
    );
    assert(shape_raster.raster.between_shapes()); // Left empty, as the next draw needs it
    return pixels;
}

test "a Type 3 font's glyphs are drawn by their descriptions, in any mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // `H` a square its em wide: a coloured glyph's own gray, or an uncoloured one's
    // white passed over for the text's black
    const Case = struct { description: []const u8, gray: u8 };
    const cases = [_]Case{
        .{ .description = "1000 0 0 0 1000 1000 d1 1 g 0 0 1000 1000 re f", .gray = 0 },
        .{ .description = "1000 0 d0 0.5 g 0 0 1000 1000 re f", .gray = 128 },
    };
    const font = "<< /Type /Font /Subtype /Type3 /FontMatrix [0.001 0 0 0.001 0 0] " ++
        "/FirstChar 72 /Widths [1000] /CharProcs << /square 6 0 R >> " ++
        "/Encoding << /Differences [72 /square] >> >>";
    for (cases) |case| {
        const description = try test_files.stream(alloc, "", case.description);
        // Filled or invisible alike: the mode has no effect on a Type 3 glyph (9.3.6)
        for ([_]u8{ text_state.mode_fill, text_state.mode_invisible }) |mode| {
            const pdf = try text_page(alloc, mode, font, &.{description});
            const pixels = try drawn(alloc, pdf);
            // Each `H` 40 units square from (5, 10) on, the next after it, y flipped
            try std.testing.expectEqual(case.gray, pixels[(60 - 30) * 100 + 25]);
            try std.testing.expectEqual(case.gray, pixels[(60 - 30) * 100 + 65]);
            try std.testing.expectEqual(@as(u8, 255), pixels[(60 - 30) * 100 + 95]);
            try std.testing.expectEqual(@as(u8, 255), pixels[(60 - 55) * 100 + 25]);
        }
    }
}

test "text is drawn from its embedded TrueType font, or the stand-in face, invisible text not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const program = try test_files.stream(alloc, "", ttf);
    const embedded_font = "<< /Type /Font /Subtype /TrueType /BaseFont /Go " ++
        "/FirstChar 72 /LastChar 72 /Widths [700] /Encoding /WinAnsiEncoding " ++
        "/FontDescriptor 6 0 R >>";
    const descriptor = "<< /Type /FontDescriptor /FontName /Go /Flags 32 /FontFile2 7 0 R >>";
    const with_font = try text_page(alloc, 0, embedded_font, &.{ descriptor, program });
    const embedded_ink = ink(try drawn(alloc, with_font));
    try std.testing.expect(embedded_ink > 100); // Two big letters' worth
    const plain_font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica " ++
        "/Encoding /WinAnsiEncoding >>";
    const without = try text_page(alloc, 0, plain_font, &.{});
    var no_face = try Fonts.init(alloc, null);
    try std.testing.expectEqual(@as(u32, 0), ink(try drawn_with(alloc, without, &no_face)));
    try std.testing.expect(!no_face.stand_in_drawn); // None given, none drawn
    var own = try Fonts.init(alloc, .{});
    try std.testing.expect(ink(try drawn_with(alloc, with_font, &own)) > 100);
    try std.testing.expect(!own.stand_in_drawn); // Its own program drawn
    var standing = try Fonts.init(alloc, .{});
    try std.testing.expect(ink(try drawn_with(alloc, without, &standing)) > 100);
    try std.testing.expect(standing.stand_in_drawn);
    const invisible = try text_page(alloc, 3, embedded_font, &.{ descriptor, program });
    try std.testing.expectEqual(@as(u32, 0), ink(try drawn(alloc, invisible)));
}

test "text in a stroking mode has its outline stroked, and filled only when it fills" {
    // Once every mode that draws filled its glyphs: an outlined title drew solid
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const program = try test_files.stream(alloc, "", ttf);
    const font = "<< /Type /Font /Subtype /TrueType /BaseFont /Go " ++
        "/FirstChar 72 /LastChar 72 /Widths [700] /Encoding /WinAnsiEncoding " ++
        "/FontDescriptor 6 0 R >>";
    const descriptor = "<< /Type /FontDescriptor /FontName /Go /Flags 32 /FontFile2 7 0 R >>";
    const objects = [_][]const u8{ descriptor, program };
    const filled = ink(try drawn(alloc, try text_page(alloc, 0, font, &objects)));
    const stroked = ink(try drawn(alloc, try text_page(alloc, 1, font, &objects)));
    const both = ink(try drawn(alloc, try text_page(alloc, 2, font, &objects)));
    // A hairline round each letter: less than its fill, more than none
    try std.testing.expect(stroked > 0);
    try std.testing.expect(stroked < filled);
    // Filled and stroked: the fill and its edge, a line's half past it
    try std.testing.expect(both > filled);
}

test "fonts are kept from page to page, and let go of whole when their memory fills" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const program = try test_files.stream(alloc, "", ttf);
    const embedded_font = "<< /Type /Font /Subtype /TrueType /BaseFont /Go " ++
        "/FirstChar 72 /LastChar 72 /Widths [700] /Encoding /WinAnsiEncoding " ++
        "/FontDescriptor 6 0 R >>";
    const descriptor = "<< /Type /FontDescriptor /FontName /Go /Flags 32 /FontFile2 7 0 R >>";
    const pdf = try text_page(alloc, 0, embedded_font, &.{ descriptor, program });
    // Drawn twice with room to keep the font: the second time from what was kept
    var roomy = try Fonts.init(alloc, null);
    const first = try drawn_with(alloc, pdf, &roomy);
    const kept = roomy.used();
    try std.testing.expect(kept > roomy.fonts_from + ttf.len); // The program, copied
    try std.testing.expectEqualSlices(u8, first, try drawn_with(alloc, pdf, &roomy));
    try std.testing.expectEqual(kept, roomy.used()); // Nothing read again
    // Room for the table alone: each page reads the font in its own memory, the same
    const table_only = try alloc.alloc(u8, roomy.fonts_from + @alignOf(u64)); // And alignment
    var cramped = try Fonts.init_in(table_only, try .init(alloc), null);
    try std.testing.expectEqualSlices(u8, first, try drawn_with(alloc, pdf, &cramped));
    try std.testing.expect(cramped.full);
    try std.testing.expectEqualSlices(u8, first, try drawn_with(alloc, pdf, &cramped));
}

test "a font that can't be kept is read once a page however often the page sets it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const program = try test_files.stream(alloc, "", ttf);
    const font = "<< /Type /Font /Subtype /TrueType /BaseFont /Go /FirstChar 72 " ++
        "/LastChar 72 /Widths [700] /Encoding /WinAnsiEncoding /FontDescriptor 5 0 R >>";
    const descriptor = "<< /Type /FontDescriptor /FontName /Go /Flags 32 /FontFile2 6 0 R >>";
    // Once, past the kept fonts' table, each `Tf` read and unpacked the font again
    var work_used: [2]u64 = undefined;
    for (&work_used, [_]u32{ 1, 40 }) |*used, sets| {
        var content: std.ArrayList(u8) = .empty;
        for (0..sets) |_| try content.appendSlice(alloc, "BT /F1 40 Tf 5 10 Td (H) Tj ET ");
        const pdf = try test_files.pdf(alloc, &.{
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 7 0 R " ++
                "/Resources << /Font << /F1 4 0 R >> >> >>",
            font,
            descriptor,
            program,
            try test_files.stream(alloc, "", content.items),
        });
        var doc = try Document.open(alloc, pdf, "");
        // Room for the fonts' table alone: each font this page's
        const roomy = try Fonts.init(alloc, null);
        const table_only = try alloc.alloc(u8, roomy.fonts_from + @alignOf(u64));
        var fonts = try Fonts.init_in(table_only, try .init(alloc), null);
        const pixels = try alloc.alloc(u8, 100 * 60);
        const target: Page = .{ .buf = pixels, .width = 100, .height = 60, .stride = 100 };
        var shape_raster = try Raster.init(alloc, target.width, target.height);
        const work_memory = try alloc.alloc(u8, 4 << 20);
        var work = std.heap.FixedBufferAllocator.init(work_memory);
        const device: Matrix = .{ .d = -1, .f = 60 };
        var kept: Kept = .none;
        const into = work.allocator();
        try draw_shown(
            &doc,
            into,
            test_decoders,
            0,
            target,
            device,
            &fonts,
            &kept,
            &shape_raster,
            null,
        );
        try std.testing.expect(fonts.full); // Not kept
        used.* = work.end_index;
    }
    // Forty sets of it take a few operands more than one, never forty fonts' programs
    try std.testing.expect(work_used[1] < work_used[0] + ttf.len);
}

test "a page that runs out of memory partway keeps no letter it didn't draw" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const program = try test_files.stream(alloc, "", ttf);
    const embedded_font = "<< /Type /Font /Subtype /TrueType /BaseFont /Go " ++
        "/FirstChar 72 /LastChar 72 /Widths [700] /Encoding /WinAnsiEncoding " ++
        "/FontDescriptor 6 0 R >>";
    const descriptor = "<< /Type /FontDescriptor /FontName /Go /Flags 32 /FontFile2 7 0 R >>";
    const pdf = try text_page(alloc, 0, embedded_font, &.{ descriptor, program });
    const want = try drawn(alloc, pdf);
    var doc = try Document.open(alloc, pdf, "");
    const pixels = try alloc.alloc(u8, 100 * 60);
    const target: Page = .{ .buf = pixels, .width = 100, .height = 60, .stride = 100 };
    const device: Matrix = .{ .d = -1, .f = 60 };
    var shape_raster = try Raster.init(alloc, target.width, target.height);
    // The page's memory runs out at each of its requests in turn, its font kept and
    // its letters drawn anew each time: once, a letter was kept before it was traced,
    // and when tracing ran out it stayed kept blank, missing from every page after
    var fonts = try Fonts.init(alloc, null);
    var kept_none: Kept = .none;
    try draw_shown(
        &doc,
        alloc,
        test_decoders,
        0,
        target,
        device,
        &fonts,
        &kept_none,
        &shape_raster,
        null,
    );
    var failures: u32 = 0;
    for (0..1 << 12) |fail_index| {
        fonts.letters.empty();
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const work = failing.allocator();
        const kept = &kept_none;
        draw_shown(
            &doc,
            work,
            test_decoders,
            0,
            target,
            device,
            &fonts,
            kept,
            &shape_raster,
            null,
        ) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            failures += 1;
            try draw_shown(
                &doc,
                alloc,
                test_decoders,
                0,
                target,
                device,
                &fonts,
                &kept_none,
                &shape_raster,
                null,
            );
            try std.testing.expectEqualSlices(u8, want, pixels);
            continue;
        };
        break; // Drawn whole: every request it makes was met
    } else return error.NeverDrawn;
    try std.testing.expect(failures > 0);
}

const TestPdf = struct { data: []const u8, password: []const u8 };

/// Every PDF the tests read, each with a password that opens it ("user" for those
/// locked to open, none for the rest).
const test_pdfs = [_]TestPdf{
    .{ .data = @embedFile("../pdf/testdata/plain.pdf"), .password = "" },
    .{ .data = @embedFile("../testdata/pages.pdf"), .password = "" },
    .{ .data = @embedFile("../testdata/locked.pdf"), .password = "user" },
    .{ .data = @embedFile("../pdf/testdata/rc4_40_owner.pdf"), .password = "" },
    .{ .data = @embedFile("../pdf/testdata/rc4_40_user.pdf"), .password = "user" },
    .{ .data = @embedFile("../pdf/testdata/rc4_128_owner.pdf"), .password = "" },
    .{ .data = @embedFile("../pdf/testdata/rc4_128_user.pdf"), .password = "user" },
    .{ .data = @embedFile("../pdf/testdata/aes_128_owner.pdf"), .password = "" },
    .{ .data = @embedFile("../pdf/testdata/aes_128_user.pdf"), .password = "user" },
    .{ .data = @embedFile("../pdf/testdata/aes_256_owner.pdf"), .password = "" },
    .{ .data = @embedFile("../pdf/testdata/aes_256_user.pdf"), .password = "user" },
};

test "the characters collected as a page is drawn are the page's text's, to the bit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Drawn small and large, turned and moved, as a device may place a page: what's
    // collected is in the page's own units whatever the device
    const devices = [_]Matrix{
        .{ .a = 0.5, .d = -0.5, .f = 400 },
        .{ .a = 0, .b = 1.3, .c = 1.3, .d = 0, .e = -7.25, .f = 3.5 },
    };
    // And a page drawing text through the state a page's text is read with: saved and
    // restored, moved by `cm`, set in forms with their own matrix, kerned, scaled,
    // raised, invisible, with no font and with a font no program draws
    const show = "BT /F1 12 Tf 72 700 Td (Hello) Tj 3 Tr ( hidden) Tj 0 Tr ET " ++
        "q 0.5 0.2 -0.2 0.5 100 300 cm BT /F1 9 Tf 150 Tz 2 Ts 1 2 Td " ++
        "[(Ke) -120 (rned) 400 (gap)] TJ 14 TL T* (next) ' ET /X1 Do Q " ++
        "BT /F9 10 Tf (no font) Tj ET q 1 0 0 1 10 10 cm /X1 Do Q";
    const stream = try test_files.stream(alloc, "", show);
    const form = "BT /F1 10 Tf 0 0 Td (form) Tj ET";
    const form_dict = "/Type /XObject /Subtype /Form /BBox [0 0 100 100] /Matrix [0 1 -1 0 30 40]";
    const form_object = try test_files.stream(alloc, form_dict, form);
    const state_page = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> /XObject << /X1 6 0 R >> >> >>",
        stream,
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>",
        form_object,
    });
    var pdfs: [test_pdfs.len + 1]TestPdf = undefined;
    @memcpy(pdfs[0..test_pdfs.len], &test_pdfs);
    pdfs[test_pdfs.len] = .{ .data = state_page, .password = "" };
    var counted: u64 = 0;
    for (pdfs) |pdf| {
        var doc = try Document.open(alloc, pdf.data, pdf.password);
        const pixels = try alloc.alloc(u8, 300 * 400);
        const target: Page = .{ .buf = pixels, .width = 300, .height = 400, .stride = 300 };
        const plain = try alloc.alloc(u8, pixels.len);
        const plain_target: Page = .{ .buf = plain, .width = 300, .height = 400, .stride = 300 };
        var shape_raster = try Raster.init(alloc, target.width, raster_rows);
        var fonts = try Fonts.init(alloc, .{});
        for (doc.pages, 0..) |page, i| {
            const want = try pdf_text.chars(&doc, alloc, page);
            counted += want.len;
            for (devices) |device| {
                var collector: pdf_text.Collector = .{ .alloc = alloc };
                const index: u32 = @intCast(i);
                var kept: Kept = .none;
                try draw_shown(
                    &doc,
                    alloc,
                    test_decoders,
                    index,
                    target,
                    device,
                    &fonts,
                    &kept,
                    &shape_raster,
                    &collector,
                );
                // Collecting takes nothing from the drawing: the same pixels without it
                try draw_shown(
                    &doc,
                    alloc,
                    test_decoders,
                    index,
                    plain_target,
                    device,
                    &fonts,
                    &kept,
                    &shape_raster,
                    null,
                );
                try std.testing.expectEqualSlices(u8, pixels, plain);
                // To the bit: the same characters, in the same order, at the same places,
                // as both are made by the same steps on the same numbers
                const got = collector.list.items;
                try std.testing.expectEqual(want.len, got.len);
                for (want, got) |wanted, found| {
                    try std.testing.expectEqual(wanted.code_point, found.code_point);
                    const want_box = [5]f32{
                        wanted.x0, wanted.y0, wanted.x1, wanted.y1, wanted.size,
                    };
                    const got_box = [5]f32{ found.x0, found.y0, found.x1, found.y1, found.size };
                    for (want_box, got_box) |want_value, got_value| {
                        try std.testing.expectEqual(
                            @as(u32, @bitCast(want_value)),
                            @as(u32, @bitCast(got_value)),
                        );
                    }
                }
            }
        }
    }
    try std.testing.expect(counted > 0);
}

/// The size of the pages the cases below draw, at a pixel a unit.
const case_width = 200;
const case_height = 120;

/// A PDF of a page for each of `contents`, `case_width` by `case_height`, each with
/// font /F1 (Go, embedded) and picture /Im, whose stream `image_stream` is when given.
fn case_pdf(
    alloc: std.mem.Allocator,
    contents: []const []const u8,
    image_stream: ?[]const u8,
) ![]u8 {
    assert(contents.len > 0);
    assert(contents.len < 1000); // Object numbers as the cases count them
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    var kids: std.ArrayList(u8) = .empty;
    for (0..contents.len) |index| try kids.print(alloc, "{d} 0 R ", .{7 + index * 2});
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        try std.fmt.allocPrint(alloc, "<< /Type /Pages /Kids [{s}] /Count {d} >>", .{
            kids.items, contents.len,
        }),
        "<< /Type /Font /Subtype /TrueType /BaseFont /Go /FirstChar 72 /LastChar 72 " ++
            "/Widths [700] /Encoding /WinAnsiEncoding /FontDescriptor 4 0 R >>",
        "<< /Type /FontDescriptor /FontName /Go /Flags 32 /FontFile2 5 0 R >>",
        try test_files.stream(alloc, "", ttf),
        image_stream orelse "<< >>",
    });
    for (contents, 0..) |content, index| {
        try bodies.append(alloc, try std.fmt.allocPrint(alloc, "<< /Type /Page /Parent 2 0 R " ++
            "/MediaBox [0 0 {d} {d}] /Contents {d} 0 R /Resources << /Font << /F1 3 0 R >> " ++
            "/XObject << /Im 6 0 R >> >> >>", .{ case_width, case_height, 8 + index * 2 }));
        try bodies.append(alloc, try test_files.stream(alloc, "", content));
    }
    return test_files.pdf(alloc, bodies.items);
}

/// What drawing a case's page made: its pixels, and its error when it failed.
const CaseDrawn = struct { pixels: []u8, failed: ?Error };

/// Page `index` of `doc` drawn at a pixel a unit, its pictures by `draw_picture`, in `fonts` and
/// `shape_raster`, its memory `work`, its budget `budget_left`.
fn case_draw(
    draw_picture: DrawPicture,
    alloc: std.mem.Allocator,
    doc: *Document,
    work: std.mem.Allocator,
    index: u32,
    lent: Lent,
) !CaseDrawn {
    assert(index < doc.pages.len);
    assert(lent.budget.left <= page_work_max);
    const pixels = try alloc.alloc(u8, case_width * case_height);
    const target: Page = .{
        .buf = pixels,
        .width = case_width,
        .height = case_height,
        .stride = case_width,
    };
    const device: Matrix = .{ .d = -1, .f = case_height };
    draw_lent(draw_picture, doc, work, index, target, device, lent, null) catch |err| {
        return .{ .pixels = pixels, .failed = err };
    };
    return .{ .pixels = pixels, .failed = null };
}

/// The fonts and raster a case draws with, and a budget of `budget_left`.
const CaseTools = struct {
    fonts: Fonts,
    pictures: Kept = .none,
    shape_raster: Raster,
    budget: Budget,

    fn init(alloc: std.mem.Allocator) !CaseTools {
        comptime assert(case_width <= raster_rows * raster_rows); // A raster holds a row
        comptime assert(case_height > 0);
        return .{
            .fonts = try Fonts.init(alloc, null),
            .shape_raster = try Raster.init(alloc, case_width, raster_rows),
            .budget = .{ .left = page_work_max },
        };
    }

    /// Lent to a page, with `budget_left` to spend.
    fn lent(tools: *CaseTools, budget_left: u64) Lent {
        assert(budget_left <= page_work_max);
        tools.budget = .{ .left = budget_left };
        assert(tools.shape_raster.raster.holds(case_width));
        return .{
            .fonts = &tools.fonts,
            .pictures = &tools.pictures,
            .shape_raster = &tools.shape_raster,
            .decoders = test_decoders,
            .budget = &tools.budget,
        };
    }
};

/// Text a case shows: "HH" at 40 units.
const case_text = "0 g BT /F1 40 Tf 5 60 Td (HH) Tj ET ";

test "a page whose budget runs out keeps no letter it didn't draw, for pages after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try case_pdf(alloc, &.{ case_text, case_text }, null);
    var doc = try Document.open(alloc, pdf, "");
    var fresh = try CaseTools.init(alloc);
    const alone = try case_draw(picture.draw, alloc, &doc, alloc, 1, fresh.lent(page_work_max));
    try std.testing.expect(ink(alone.pixels) > 0);
    // Once, a letter past the budget was kept undrawn: blank on every page after
    var tools = try CaseTools.init(alloc);
    const spent = try case_draw(picture.draw, alloc, &doc, alloc, 0, tools.lent(0));
    try std.testing.expectEqual(@as(u32, 0), ink(spent.pixels));
    const after = try case_draw(picture.draw, alloc, &doc, alloc, 1, tools.lent(page_work_max));
    try std.testing.expectEqualSlices(u8, alone.pixels, after.pixels);
}

test "a clip of more edges than a shape holds clips as its shape filled draws" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Thousands of curves across the page in one path: once, past the most edges a
    // shape holds, the clip took the page to nothing, and the fill was passed over
    var path: std.ArrayList(u8) = .empty;
    try path.appendSlice(alloc, "0 0 m ");
    const curves = page_work.shape_edges_max / 64 + 100;
    for (0..curves) |index| {
        const x: u32 = if (index % 2 == 0) case_width else 0;
        try path.print(alloc, "{d} 0 {d} {d} {d} {d} c ", .{
            x, x, case_height, case_width - x, case_height,
        });
    }
    const clipped = try std.mem.concat(alloc, u8, &.{ path.items, "h W n 0 0 200 120 re f" });
    const filled = try std.mem.concat(alloc, u8, &.{ path.items, "h f" });
    const pdf = try case_pdf(alloc, &.{ clipped, filled }, null);
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    const by_clip = try case_draw(picture.draw, alloc, &doc, alloc, 0, tools.lent(page_work_max));
    const by_fill = try case_draw(picture.draw, alloc, &doc, alloc, 1, tools.lent(page_work_max));
    try std.testing.expect(ink(by_fill.pixels) > 0);
    try std.testing.expectEqualSlices(u8, by_fill.pixels, by_clip.pixels);
}

test "subpaths of no length stroke a dot with round caps alone, a move alone nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // ISO 32000-1, 8.5.3.2: a subpath of points all at one place is a dot with round
    // caps, nothing with butt or square ones, whose way is anyone's guess; a move
    // alone is no subpath, and a move after a move takes its place (8.5.2.1)
    const Case = struct { content: []const u8, inked: bool };
    const cases = [_]Case{
        .{ .content = "2 J 20 w 50 60 m 50 60 l S", .inked = false },
        .{ .content = "0 J 20 w 50 60 m 50 60 l S", .inked = false },
        .{ .content = "1 J 20 w 50 60 m 50 60 l S", .inked = true },
        .{ .content = "1 J 20 w 50 60 m h S", .inked = true },
        .{ .content = "1 J 20 w 50 60 m S", .inked = false },
        .{ .content = "1 J 20 w 20 60 m 60 60 m 100 60 m 140 60 m S", .inked = false },
        .{ .content = "1 J 20 w 20 60 m 60 60 m 100 60 l S", .inked = true },
        // A rectangle after a move alone takes its place: once, a wrong count of
        // contours stopped the page
        .{ .content = "0 g 5 5 m 20 20 100 60 re f", .inked = true },
    };
    var contents: [cases.len][]const u8 = undefined;
    for (&contents, cases) |*content, case| content.* = case.content;
    const pdf = try case_pdf(alloc, &contents, null);
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    for (cases, 0..) |case, index| {
        const lent = tools.lent(page_work_max);
        const drawn_case = try case_draw(picture.draw, alloc, &doc, alloc, @intCast(index), lent);
        try std.testing.expectEqual(case.inked, ink(drawn_case.pixels) > 0);
    }
    // The line from the second move, not the first
    const line = try case_draw(
        picture.draw,
        alloc,
        &doc,
        alloc,
        cases.len - 2,
        tools.lent(page_work_max),
    );
    try std.testing.expectEqual(@as(u8, 255), pixel_at_case(line.pixels, 30, 60));
    try std.testing.expectEqual(@as(u8, 0), pixel_at_case(line.pixels, 80, 60));
}

test "a dash of no length with square caps faces the way its path runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Dots every 40 units along a line at 45 degrees: each a square turned with it, a
    // diamond on the page, where once each was a square lying square to the page
    const pdf = try case_pdf(alloc, &.{"2 J 20 w [0 40] 0 d 20 10 m 120 110 l S"}, null);
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    const dots = try case_draw(picture.draw, alloc, &doc, alloc, 0, tools.lent(page_work_max));
    // The first dot at (20, 10), y up: its centre inked, the corner a square lying
    // square to the page would have, 9 units each way, not; its diamond's tip, past
    // where that square's side would be, is
    try std.testing.expectEqual(@as(u8, 0), pixel_at_case(dots.pixels, 20, 10));
    try std.testing.expectEqual(@as(u8, 255), pixel_at_case(dots.pixels, 29, 19));
    try std.testing.expectEqual(@as(u8, 0), pixel_at_case(dots.pixels, 20, 20));
}

test "a dash turning a corner turns it, joined, never cutting across" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A square's sides, one dash 250 long round three of them: once drawn as the chord
    // from its start to its end, through the square's inside
    const dashed = "4 w [250 1000] 0 d 50 10 m 150 10 l 150 110 l 50 110 l h S";
    const solid = "4 w 50 10 m 150 10 l 150 110 l 100 110 l S";
    const pdf = try case_pdf(alloc, &.{ dashed, solid }, null);
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    const by_dash = try case_draw(picture.draw, alloc, &doc, alloc, 0, tools.lent(page_work_max));
    const by_line = try case_draw(picture.draw, alloc, &doc, alloc, 1, tools.lent(page_work_max));
    try std.testing.expectEqual(@as(u8, 255), pixel_at_case(by_dash.pixels, 100, 60));
    try std.testing.expectEqualSlices(u8, by_line.pixels, by_dash.pixels);
}

test "a stroke of more edges than a shape holds is drawn whole, as one line at a time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Rows of round dots, all in one stroke: once, past the most edges a shape holds,
    // all of it was passed over
    const style = "1 J 0.6 w [0.5 1] 0 d ";
    var one: std.ArrayList(u8) = .empty;
    var each: std.ArrayList(u8) = .empty;
    try one.appendSlice(alloc, style);
    try each.appendSlice(alloc, style);
    // A row of dots on each row of the page, each dot its caps' two discs: past the
    // most edges a shape holds together, apart from each other
    const dots_per_row = case_width * 2 / 3;
    const disc_edges = 14; // Of a disc's 16, those not lying flat, at least
    comptime assert(case_height * dots_per_row * 2 * disc_edges > page_work.shape_edges_max);
    for (0..case_height) |y| {
        try one.print(alloc, "0 {d} m 200 {d} l ", .{ y, y });
        try each.print(alloc, "0 {d} m 200 {d} l S ", .{ y, y });
    }
    try one.appendSlice(alloc, "S");
    const pdf = try case_pdf(alloc, &.{ one.items, each.items }, null);
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    const together = try case_draw(picture.draw, alloc, &doc, alloc, 0, tools.lent(page_work_max));
    const apart = try case_draw(picture.draw, alloc, &doc, alloc, 1, tools.lent(page_work_max));
    try std.testing.expect(ink(apart.pixels) > 0);
    try std.testing.expectEqual(ink(apart.pixels), ink(together.pixels));
}

test "clips in thousands of saves take the memory of one, their masks let go at Q" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Each a triangle's clip in its own q and Q, the page filled inside the last: once,
    // every mask was kept for the page, and once memory ran out the rest filled
    // unclipped
    const clip = "q 0 0 m 200 0 l 0 120 l h W n 0 g 0 0 200 120 re f Q ";
    var many: std.ArrayList(u8) = .empty;
    for (0..400) |_| try many.appendSlice(alloc, "q 0 0 m 200 0 l 0 120 l h W n Q ");
    try many.appendSlice(alloc, clip);
    const pdf = try case_pdf(alloc, &.{ clip, many.items }, null);
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    const memory_bytes = 1 << 20; // Room for a few masks, not hundreds
    const buffer = try alloc.alloc(u8, memory_bytes);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    const once = try case_draw(
        picture.draw,
        alloc,
        &doc,
        fixed.allocator(),
        0,
        tools.lent(page_work_max),
    );
    fixed.reset();
    const lent = tools.lent(page_work_max);
    const repeated = try case_draw(picture.draw, alloc, &doc, fixed.allocator(), 1, lent);
    try std.testing.expect(repeated.failed == null);
    try std.testing.expect(ink(once.pixels) < case_width * case_height); // Half, clipped
    try std.testing.expectEqualSlices(u8, once.pixels, repeated.pixels);
}

test "a picture of more samples than a page's memory holds is sampled down, the page drawn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // 8000 by 8000 bits, a megabyte a thousand rows: once made 64 MB of grays, past a
    // page's memory, and the page failed there, its text after it lost
    const side = 8000;
    const bits = try alloc.alloc(u8, side / 8 * side);
    @memset(bits, 0x0f);
    const image_dict = std.fmt.comptimePrint("/Type /XObject /Subtype /Image /Width {d} " ++
        "/Height {d} /BitsPerComponent 1 /ColorSpace /DeviceGray", .{ side, side });
    const image_stream = try test_files.stream(alloc, image_dict, bits);
    const text = "0 g BT /F1 40 Tf 110 60 Td (HH) Tj ET "; // Right of the picture
    const shown = "q 100 0 0 100 0 0 cm /Im Do Q " ++ text;
    const pdf = try case_pdf(alloc, &.{ text, shown }, image_stream);
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    const text_alone = try case_draw(
        picture.draw,
        alloc,
        &doc,
        alloc,
        0,
        tools.lent(page_work_max),
    );
    const buffer = try alloc.alloc(u8, page_work.page_work_bytes);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    const lent = tools.lent(page_work_max);
    const with_picture = try case_draw(picture.draw, alloc, &doc, fixed.allocator(), 1, lent);
    try std.testing.expect(with_picture.failed == null);
    // The text right of the picture as it is alone
    for (100..case_width) |x| {
        for (0..case_height) |y| {
            const at = y * case_width + x;
            try std.testing.expectEqual(text_alone.pixels[at], with_picture.pixels[at]);
        }
    }
    try std.testing.expect(ink(text_alone.pixels) > 0);
    const middle_row = (case_height / 2) * case_width;
    try std.testing.expect(ink(with_picture.pixels[middle_row..][0..100]) > 0); // Picture
}

/// A picture as wide as no page short of memory holds a row of it and its grays: its
/// samples read a row at a time, a picture's memory is a row's and its grays'.
pub const test_wide_picture = .{ .width = 3_000_000, .height = 1 };

/// A picture XObject of `width` by `height` samples, `components` a sample (gray or
/// RGB), 8 bits each, Flate-compressed: each row the same random bytes, as a scanned
/// page compresses well and unpacks to megabytes.
pub fn test_picture_stream(
    alloc: std.mem.Allocator,
    width: u32,
    height: u32,
    components: u32,
) ![]u8 {
    assert(width > 0);
    assert(components == 1 or components == 3);
    const row = try alloc.alloc(u8, width * components);
    var prng = std.Random.DefaultPrng.init(1);
    prng.random().bytes(row);
    const samples = try alloc.alloc(u8, row.len * height);
    for (0..height) |y| @memcpy(samples[y * row.len ..][0..row.len], row);
    const space = if (components == 1) "/DeviceGray" else "/DeviceRGB";
    const dict = try std.fmt.allocPrint(alloc, "/Type /XObject /Subtype /Image /Width {d} " ++
        "/Height {d} /ColorSpace {s} /BitsPerComponent 8 /Filter /FlateDecode", .{
        width, height, space,
    });
    return test_files.stream(alloc, dict, try test_files.flate(alloc, samples));
}

test "a picture the page's memory can't hold is a gray box where it's shown, the rest drawn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A row of 3 MB samples, read as it comes, it and its grays past the page's memory
    // here
    const wide = test_wide_picture;
    const scan = try test_picture_stream(alloc, wide.width, wide.height, 1);
    const text = "0 g BT /F1 40 Tf 110 60 Td (HH) Tj ET "; // Right of the picture
    const shown = "q 100 0 0 100 0 0 cm /Im Do Q " ++ text;
    const pdf = try case_pdf(alloc, &.{ text, shown }, scan);
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    const text_alone = try case_draw(
        picture.draw,
        alloc,
        &doc,
        alloc,
        0,
        tools.lent(page_work_max),
    );
    try std.testing.expect(ink(text_alone.pixels) > 0);
    const memory = try alloc.alloc(u8, 4 << 20);
    var fixed = std.heap.FixedBufferAllocator.init(memory);
    const lent = tools.lent(page_work_max);
    const boxed = try case_draw(picture.draw_or_box, alloc, &doc, fixed.allocator(), 1, lent);
    try std.testing.expect(boxed.failed == null);
    // The text right of the picture as it is alone
    for (0..case_height) |y| {
        const at = y * case_width;
        const right = 100;
        const want = text_alone.pixels[at + right ..][0 .. case_width - right];
        try std.testing.expectEqualSlices(u8, want, boxed.pixels[at + right ..][0..want.len]);
    }
    // The picture's square, the bottom 100 rows' left 100 columns, all the placeholder's
    for (case_height - 100..case_height) |y| {
        for (boxed.pixels[y * case_width ..][0..100]) |pixel| {
            try std.testing.expectEqual(placeholder_gray, pixel);
        }
    }
    // Above it, the page's white
    for (boxed.pixels[0 .. (case_height - 100) * case_width][0..100]) |pixel| {
        try std.testing.expectEqual(@as(u8, 255), pixel);
    }
    // Drawn whole or not at all, the same page is short of memory
    fixed.reset();
    const whole = try case_draw(
        picture.draw,
        alloc,
        &doc,
        fixed.allocator(),
        1,
        tools.lent(page_work_max),
    );
    try std.testing.expectEqual(@as(?Error, error.OutOfMemory), whole.failed);
}

fn pixel_at_case(pixels: []const u8, x: u32, y_up: u32) u8 {
    assert(x < case_width);
    assert(y_up < case_height);
    return pixels[(case_height - 1 - y_up) * case_width + x];
}

/// A TrueType glyph of `points` points on one contour, every one off the curve and far
/// from the last: a damaged font's, each a curve cut into the most lines one may be.
fn damaged_glyph(alloc: std.mem.Allocator, points: u16) ![]u8 {
    assert(points > 1);
    var glyph: std.ArrayList(u8) = .empty;
    const header = [_]i16{ 1, -30000, -30000, 30000, 30000 }; // One contour and its box
    for (header) |value| try glyph.appendSlice(alloc, &std.mem.toBytes(@byteSwap(value)));
    try glyph.appendSlice(alloc, &std.mem.toBytes(@byteSwap(points - 1))); // Its last point
    try glyph.appendSlice(alloc, &.{ 0, 0 }); // No instructions
    try glyph.appendNTimes(alloc, 0, points); // Off the curve, each x and y in 16 bits
    for (0..2) |axis| {
        for (0..points) |index| {
            const step: i16 = if ((index + axis) % 2 == 0) 20000 else -20000;
            try glyph.appendSlice(alloc, &std.mem.toBytes(@byteSwap(step)));
        }
    }
    // Its header, its last point and no instructions, then a flag and two words a point
    assert(glyph.items.len == header.len * 2 + 4 + @as(u32, points) * 5);
    return glyph.items;
}

test "a damaged glyph of more points than a letter's shape holds is read once, drawn as none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Once, each of a page's hundreds of glyphs was traced from a damaged font's huge
    // outline every time it was set, unbounded: seconds on a computer, a minute on the
    // device. Now an outline past the points a shape holds is kept as none when it's
    // first read, and the page takes no time to speak of
    const points: u16 = painter_mod.outline_points_max + 1;
    const program = try truetype.test_font(alloc, &.{ "", try damaged_glyph(alloc, points) });
    var content: std.ArrayList(u8) = .empty;
    for (0..400) |index| {
        // Code 1, glyph 1: a font with no map for its codes draws each its glyph
        try content.print(alloc, "BT /F1 {d} Tf 5 10 Td (\\001) Tj ET ", .{20 + index % 30});
    }
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 120] /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> >> >>",
        try test_files.stream(alloc, "", content.items),
        "<< /Type /Font /Subtype /TrueType /BaseFont /Damaged /FirstChar 1 /LastChar 1 " ++
            "/Widths [500] /Encoding /WinAnsiEncoding /FontDescriptor 6 0 R >>",
        "<< /Type /FontDescriptor /FontName /Damaged /Flags 32 /FontFile2 7 0 R >>",
        try test_files.stream(alloc, "", program),
    });
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    const started = now_ms();
    const drawn_case = try case_draw(
        picture.draw,
        alloc,
        &doc,
        alloc,
        0,
        tools.lent(page_work_max),
    );
    const took = now_ms() - started;
    try std.testing.expectEqual(@as(u32, 0), ink(drawn_case.pixels));
    try std.testing.expect(took < device_profile.page_draw_ms_max(device_profile.target));
    // Read once and kept as none
    var kept = tools.fonts.map.valueIterator();
    const font = kept.next().?.*;
    try std.testing.expectEqual(@as(usize, 0), font.outlines.get(1).?.len);
}

/// Now, in milliseconds, for a test that times itself.
fn now_ms() i64 {
    var spec: std.c.timespec = undefined;
    const failed = std.c.clock_gettime(.MONOTONIC, &spec);
    assert(failed == 0);
    return @as(i64, spec.sec) * std.time.ms_per_s + @divTrunc(spec.nsec, std.time.ns_per_ms);
}

/// A one-page PDF of `content`, `width` by `height` units, with font /F1 (Go, embedded)
/// and font /F2 of `program`, a TrueType program, when given.
fn page_pdf(
    alloc: std.mem.Allocator,
    content: []const u8,
    width: u32,
    height: u32,
    program: ?[]const u8,
) ![]u8 {
    assert(width > 0);
    assert(height > 0);
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const given: []const u8 = program orelse "";
    return test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        try std.fmt.allocPrint(alloc, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {d} {d}] " ++
            "/Contents 4 0 R /Resources << /Font << /F1 5 0 R /F2 7 0 R >> >> >>", .{
            width, height,
        }),
        try test_files.stream(alloc, "", content),
        "<< /Type /Font /Subtype /TrueType /BaseFont /Go /FirstChar 72 /LastChar 72 " ++
            "/Widths [700] /Encoding /WinAnsiEncoding /FontDescriptor 6 0 R >>",
        "<< /Type /FontDescriptor /FontName /Go /Flags 32 /FontFile2 9 0 R >>",
        "<< /Type /Font /Subtype /TrueType /BaseFont /Damaged /FirstChar 1 /LastChar 1 " ++
            "/Widths [500] /Encoding /WinAnsiEncoding /FontDescriptor 8 0 R >>",
        "<< /Type /FontDescriptor /FontName /Damaged /Flags 32 /FontFile2 10 0 R >>",
        try test_files.stream(alloc, "", ttf),
        try test_files.stream(alloc, "", given),
    });
}

/// What a page drawn in a page's own memory gave: its pixels, its error when it failed,
/// and the work its budget had left.
const Drawn = struct { pixels: []u8, failed: ?Error, left: u64 };

/// A test page's size in its units, and the pixels a unit is drawn at.
const Sheet = struct { width: u32, height: u32, pixels_per_unit: u32 = 1 };

/// The one page of `pdf`, its size `sheet`, drawn as `sheet` says in as much memory as a
/// page is given (`page_work.page_work_bytes`), with the page's whole budget.
fn drawn_in_page_memory(alloc: std.mem.Allocator, pdf: []const u8, sheet: Sheet) !Drawn {
    assert(sheet.pixels_per_unit > 0);
    var doc = try Document.open(alloc, pdf, "");
    assert(doc.pages.len == 1);
    const width = sheet.width * sheet.pixels_per_unit;
    const height = sheet.height * sheet.pixels_per_unit;
    const pixels = try alloc.alloc(u8, width * height);
    const target: Page = .{ .buf = pixels, .width = width, .height = height, .stride = width };
    const memory = try alloc.alloc(u8, page_work.page_work_bytes);
    var fixed = std.heap.FixedBufferAllocator.init(memory);
    var fonts = try Fonts.init(alloc, null);
    var shape_raster = try Raster.init(alloc, width, raster_rows);
    var budget: Budget = .{ .left = page_work_max };
    var pictures: Kept = .none;
    const lent: Lent = .{
        .fonts = &fonts,
        .pictures = &pictures,
        .shape_raster = &shape_raster,
        .decoders = test_decoders,
        .budget = &budget,
    };
    const scale: f32 = @floatFromInt(sheet.pixels_per_unit);
    const device: Matrix = .{ .a = scale, .d = -scale, .f = @floatFromInt(height) };
    draw_lent(picture.draw, &doc, fixed.allocator(), 0, target, device, lent, null) catch |err| {
        return .{ .pixels = pixels, .failed = err, .left = budget.left };
    };
    assert(budget.left <= page_work_max);
    return .{ .pixels = pixels, .failed = null, .left = budget.left };
}

test "a fill of 120,000 triangles draws in a page's memory, as their fills in parts do" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Each triangle in its own 2 by 2 cell, so filled at once or in parts each pixel is
    // covered by one alone. Once, a shape's edges and a path's points and contours were
    // grown by doubling in the page's memory, every outgrown copy left there: a fill of
    // a hundred thousand triangles ran out of it, and the page was lost
    const columns = 300;
    const triangles = 120_000;
    const width = 2 * columns;
    const height = 2 * triangles / columns;
    var whole: std.ArrayList(u8) = .empty;
    var parts: std.ArrayList(u8) = .empty;
    for (0..triangles) |index| {
        const x = index % columns * 2;
        const y = index / columns * 2;
        const triangle = "{d} {d} m {d}.5 {d} l {d} {d}.5 l h ";
        try whole.print(alloc, triangle, .{ x, y, x + 1, y, x, y + 1 });
        try parts.print(alloc, triangle, .{ x, y, x + 1, y, x, y + 1 });
        if (index % 20_000 == 19_999) try parts.appendSlice(alloc, "f ");
    }
    try whole.appendSlice(alloc, "f");
    const at_once = try page_pdf(alloc, whole.items, width, height, null);
    const in_parts = try page_pdf(alloc, parts.items, width, height, null);
    const sheet: Sheet = .{ .width = width, .height = height };
    const drawn_whole = try drawn_in_page_memory(alloc, at_once, sheet);
    const drawn_parts = try drawn_in_page_memory(alloc, in_parts, sheet);
    try std.testing.expectEqual(@as(?Error, null), drawn_parts.failed);
    try std.testing.expectEqual(@as(?Error, null), drawn_whole.failed);
    try std.testing.expect(ink(drawn_whole.pixels) >= triangles);
    try std.testing.expectEqualSlices(u8, drawn_parts.pixels, drawn_whole.pixels);
}

/// A coastline of `segments` lines winding out from the middle of a page 612 by 792
/// units, closed, and filled.
fn coastline(alloc: std.mem.Allocator, segments: u32) ![]const u8 {
    assert(segments > 0);
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "0.5 g 306 396 m ");
    for (0..segments) |index| {
        const along = @as(f64, @floatFromInt(index)) / @as(f64, @floatFromInt(segments));
        const radius = 50 + 250 * along;
        const angle = @as(f64, @floatFromInt(index)) * 0.05;
        const x = 306 + radius * @cos(angle) * 0.9;
        const y = 396 + radius * @sin(angle) * 1.2;
        try content.print(alloc, "{d:.2} {d:.2} l ", .{ x, y });
    }
    try content.appendSlice(alloc, "h f");
    assert(content.items.len > segments * "0 0 l ".len); // A line each
    return content.items;
}

test "a coastline of twice the edges a shape holds draws whole in the page's time, as fewer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // More edges than a shape holds, drawn at two pixels a unit, as a screen shows a
    // page: once, the shape was made whole and charged for all its rows before it was
    // found too large, then again for half the page, which spent the page's time with
    // half of it drawn. Twice as many as a shape holds, and a quarter fewer, each more
    // than it holds: a coastline of 320,000 segments, as this once drew, takes longer
    // than a page's time to read as well as draw (pdf/walk.zig `byte_work`)
    const segments_more = 2 * page_work.shape_edges_max;
    const segments_fewer = segments_more / 4 * 3;
    comptime assert(segments_fewer > page_work.shape_edges_max);
    const sheet: Sheet = .{ .width = 612, .height = 792, .pixels_per_unit = 2 };
    const fewer = try drawn_in_page_memory(
        alloc,
        try page_pdf(alloc, try coastline(alloc, segments_fewer), sheet.width, sheet.height, null),
        sheet,
    );
    const more = try drawn_in_page_memory(
        alloc,
        try page_pdf(alloc, try coastline(alloc, segments_more), sheet.width, sheet.height, null),
        sheet,
    );
    try std.testing.expectEqual(@as(?Error, null), fewer.failed);
    try std.testing.expectEqual(@as(?Error, null), more.failed);
    // Within the page's time: none of its budget refused
    try std.testing.expect(more.left > 0);
    // Both fill the same ring, but for its winding's own pixels
    const inked = ink(more.pixels);
    try std.testing.expect(inked * 50 >= ink(fewer.pixels) * 49);
    try std.testing.expect(inked * 49 <= ink(fewer.pixels) * 50);
}

test "a row of more edges than a shape holds is drawn, and the shape around it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Thousands of curves across the page within a pixel's height, then the page's
    // rectangle below them, in one path: once, as the curves' row alone held more edges
    // than a shape does, the whole fill was passed over
    const width = 612;
    const height = 792;
    var drawn_pages: [2]Drawn = undefined;
    for (&drawn_pages, [_]u32{ 1000, 6000 }) |*drawn_page, curves| {
        var content: std.ArrayList(u8) = .empty;
        try content.appendSlice(alloc, "0.5 g 0 791.2 m ");
        const curve = "612 791.9 0 791.2 612 791.9 c 0 791.2 l ";
        for (0..curves) |_| try content.appendSlice(alloc, curve);
        try content.appendSlice(alloc, "0 0 m 612 0 l 612 700 l 0 700 l h f");
        const pdf = try page_pdf(alloc, content.items, width, height, null);
        drawn_page.* = try drawn_in_page_memory(alloc, pdf, .{ .width = width, .height = height });
        try std.testing.expectEqual(@as(?Error, null), drawn_page.failed);
        try std.testing.expect(drawn_page.left > 0); // Within the page's time
    }
    const page_rectangle = width * 700;
    try std.testing.expect(ink(drawn_pages[1].pixels) >= page_rectangle);
    try std.testing.expectEqualSlices(u8, drawn_pages[0].pixels, drawn_pages[1].pixels);
}

test "a font of huge damaged glyphs takes none of a page's memory, its text after drawn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Thirty glyphs of 65,000 points each, and one made of twenty copies of the first:
    // once each was read whole before it was found past the points a glyph may have,
    // its points left in the page's memory, and the composite's 1.3 million points
    // with them ran it out, losing the page
    const points = 65_000;
    var glyphs: std.ArrayList([]const u8) = .empty;
    try glyphs.append(alloc, "");
    const huge = try damaged_glyph(alloc, points);
    for (0..30) |_| try glyphs.append(alloc, huge);
    try glyphs.append(alloc, try truetype.test_composite(alloc, 1, 20));
    const program = try truetype.test_font(alloc, glyphs.items);
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "BT /F2 30 Tf 5 10 Td ");
    for (1..32) |code| try content.print(alloc, "<{x:0>2}> Tj ", .{code});
    try content.appendSlice(alloc, "ET ");
    const text = "0 g BT /F1 40 Tf 5 60 Td (HH) Tj ET";
    try content.appendSlice(alloc, text);
    const width = 200;
    const height = 120;
    const damaged = try page_pdf(alloc, content.items, width, height, program);
    const alone = try page_pdf(alloc, text, width, height, program);
    const sheet: Sheet = .{ .width = width, .height = height };
    const drawn_damaged = try drawn_in_page_memory(alloc, damaged, sheet);
    const drawn_alone = try drawn_in_page_memory(alloc, alone, sheet);
    try std.testing.expectEqual(@as(?Error, null), drawn_damaged.failed);
    try std.testing.expect(ink(drawn_alone.pixels) > 0);
    try std.testing.expectEqualSlices(u8, drawn_alone.pixels, drawn_damaged.pixels);
}

test "text in a clipping mode clips what's drawn after its text object to its glyphs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // ISO 32000-1, 9.3.6: modes 4 to 7 add the glyphs to the clip at `ET`, 7 drawing
    // nothing. Once, mode 7 was passed over as invisible text, and a page filling its
    // whole box after it, as a picture behind words does, was painted black
    const fill = "0 g 0 0 200 120 re f";
    const cases = [_][]const u8{
        "0 g BT /F1 40 Tf 5 60 Td (HH) Tj ET", // The text, filled
        "BT /F1 40 Tf 7 Tr 5 60 Td (HH) Tj ET " ++ fill, // Clipped to it, then filled
        "BT /F1 40 Tf 4 Tr 5 60 Td (HH) Tj ET " ++ fill, // Filled and clipped
        "BT /F1 40 Tf 3 Tr 5 60 Td (HH) Tj ET " ++ fill, // Invisible: no clip
        "q BT /F1 40 Tf 7 Tr 5 60 Td (HH) Tj ET Q " ++ fill, // Its clip put back by `Q`
        "BT /F1 40 Tf 7 Tr 5 60 Td ET " ++ fill, // No glyph set: no clip
        "BT /F1 40 Tf 7 Tr 5 60 Td ( ) Tj ET " ++ fill, // A space: clipped to nothing
    };
    const pdf = try case_pdf(alloc, &cases, null);
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    var inked: [cases.len]u32 = undefined;
    for (&inked, 0..) |*count, index| {
        const lent = tools.lent(page_work_max);
        const drawn_case = try case_draw(picture.draw, alloc, &doc, alloc, @intCast(index), lent);
        try std.testing.expect(drawn_case.failed == null);
        count.* = ink(drawn_case.pixels);
        // Right of the letters, nothing clipped in: white
        if (index == 1) {
            try std.testing.expectEqual(@as(u8, 255), pixel_at_case(drawn_case.pixels, 150, 20));
        }
    }
    const page = case_width * case_height;
    try std.testing.expect(inked[0] > 0);
    // The glyphs' pixels, a little more or less of their edges than text's contrast gives
    try std.testing.expect(inked[1] * 10 >= inked[0] * 9);
    try std.testing.expect(inked[1] * 9 <= inked[0] * 10);
    try std.testing.expect(inked[2] * 10 >= inked[0] * 9);
    try std.testing.expect(inked[2] * 9 <= inked[0] * 10);
    try std.testing.expectEqual(page, inked[3]);
    try std.testing.expectEqual(page, inked[4]);
    try std.testing.expectEqual(page, inked[5]);
    try std.testing.expectEqual(@as(u32, 0), inked[6]);
}

test "a clip whose points lie near the largest number a float holds clips as one near the page" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // The page below its diagonal on the screen, as a triangle reaching a hundred units
    // past it and one reaching 3 times 10^38, its sides twice that, past the largest
    // float: once, the far one's edges overflowed as they were made, and its clip took
    // the page to nothing. The page's y runs up, the screen's down from its 40th unit
    const far = "300000000000000000000000000000000000000";
    const far_clip = "-" ++ far ++ " " ++ far ++ " m " ++ far ++ " -" ++ far ++ " l -" ++ far ++
        " -" ++ far ++ " l h W n 0 g 0 0 40 40 re f";
    const near_clip = "-100 140 m 100 -60 l -100 -60 l h W n 0 g 0 0 40 40 re f";
    const near = try test_draw(alloc, near_clip, 40);
    const far_drawn = try test_draw(alloc, far_clip, 40);
    try std.testing.expect(ink(near) >= 40 * 40 / 2);
    try std.testing.expect(ink(near) < 40 * 40);
    try std.testing.expectEqualSlices(u8, near, far_drawn);
}

test "a shading is painted over the clip by sh, and fills a shape as a pattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Black to white across the page: by `sh` in the lower left, clipped there; as a
    // pattern filling the upper right; a pattern whose shading can't be read paints none
    const content = "q 0 0 50 30 re W n /S sh Q /Pattern cs /P scn 50 30 50 30 re f " ++
        "/Broken scn 0 30 50 30 re f";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Shading << /S 5 0 R >> " ++
            "/Pattern << /P 6 0 R /Broken 7 0 R >> >> >>",
        try test_files.stream(alloc, "", content),
        "<< /ShadingType 2 /ColorSpace /DeviceGray /Coords [0 0 100 0] " ++
            "/Function << /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >> >>",
        "<< /PatternType 2 /Shading 5 0 R >>",
        "<< /PatternType 2 /Shading << /ShadingType 2 /ColorSpace /DeviceGray >> >>",
    });
    const pixels = try drawn(alloc, pdf);
    const width = 100;
    // Row 50 is the page's 10 up, row 15 its 45 up: each gray as far across as it lies
    const gray = struct {
        fn at(all: []const u8, x: u32, y: u32) f32 {
            return @floatFromInt(all[y * width + x]);
        }
    }.at;
    try std.testing.expectApproxEqAbs(@as(f32, 26), gray(pixels, 10, 50), 2);
    try std.testing.expectApproxEqAbs(@as(f32, 103), gray(pixels, 40, 50), 2);
    try std.testing.expectEqual(@as(f32, 255), gray(pixels, 70, 50)); // Past the clip
    try std.testing.expectApproxEqAbs(@as(f32, 192), gray(pixels, 75, 15), 2);
    try std.testing.expectEqual(@as(f32, 255), gray(pixels, 25, 15)); // The broken one's
}

test "a shading whose domain or decode spans past the largest number paints none" {
    // Each end a number, near the largest: once, a share of the span, 0 times infinity,
    // was no number, and the page's drawing failed an assertion
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const near_most: [308]u8 = @splat('9');
    const triangle = "\x00\x00\x00\xff\x00\x02\x00\xff\x00\x00\x02\xff";
    const mesh_dict = "/ShadingType 4 /ColorSpace /DeviceGray /BitsPerCoordinate 8 " ++
        "/BitsPerComponent 8 /BitsPerFlag 8 /Decode [-" ++ near_most ++ " " ++ near_most ++
        " 0 255 0 1]";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Shading << /S 5 0 R /M 6 0 R >> >> >>",
        try test_files.stream(alloc, "", "/S sh /M sh 0 g 0 0 10 10 re f"),
        "<< /ShadingType 2 /ColorSpace /DeviceGray /Coords [0 0 100 0] /Domain [-" ++
            near_most ++ " " ++ near_most ++ "] " ++
            "/Function << /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >> >>",
        try test_files.stream(alloc, mesh_dict, triangle),
    });
    const pixels = try drawn(alloc, pdf);
    const width = 100;
    try std.testing.expectEqual(@as(u8, 255), pixels[30 * width + 50]); // Neither painted
    try std.testing.expectEqual(@as(u8, 0), pixels[55 * width + 5]); // The square, drawn
}

test "a page filling shapes many times with a small mesh's pattern is still drawn whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A plot's thousands of pattern fills of the whole page, each a mesh of a triangle
    // in its corner, as a 3D plot draws its facets: once, each was charged for every
    // pixel of the page it covers, though its mesh paints a handful, and the page's
    // time ran out before the square drawn after them
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "/Pattern cs /P scn ");
    for (0..4000) |_| try content.appendSlice(alloc, "0 0 100 60 re f ");
    // Then the same mesh with a black background filling the top left: black where
    // the mesh isn't, as a pattern's background is painted, however small its mesh
    try content.appendSlice(alloc, "0 g 90 0 10 10 re f /Pattern cs /B scn 0 50 10 10 re f");
    // Flag, x, y and gray of each vertex, a byte each: a white triangle two units wide
    const triangle = "\x00\x00\x00\xff\x00\x02\x00\xff\x00\x00\x02\xff";
    const mesh_dict = "/ShadingType 4 /ColorSpace /DeviceGray " ++
        "/BitsPerCoordinate 8 /BitsPerComponent 8 /BitsPerFlag 8 /Decode [0 255 0 255 0 1]";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Pattern << /P 5 0 R /B 7 0 R >> >> >>",
        try test_files.stream(alloc, "", content.items),
        "<< /PatternType 2 /Shading 6 0 R >>",
        try test_files.stream(alloc, mesh_dict, triangle),
        "<< /PatternType 2 /Shading 8 0 R >>",
        try test_files.stream(alloc, mesh_dict ++ " /Background [0]", triangle),
    });
    const pixels = try drawn(alloc, pdf);
    const width = 100;
    try std.testing.expectEqual(@as(u8, 0), pixels[55 * width + 95]); // The square, drawn
    try std.testing.expectEqual(@as(u8, 255), pixels[30 * width + 50]); // No mesh there
    try std.testing.expectEqual(@as(u8, 0), pixels[5 * width + 5]); // The background
}

test "tiling patterns repeat their cells, folded where they overlap, what they leave unpainted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // On a gray page, a quarter of each page: overlapping cells, the later over the
    // earlier (O); cells painting a corner alone (C); an uncoloured one painted in the
    // colour given, its path built before it's set (U); a cell filled with C (N)
    const content = "0.5 g 0 0 100 60 re f /Pattern cs /O scn 0 0 50 30 re f " ++
        "/C scn 50 0 50 30 re f 0 30 50 30 re /Under cs 0.25 /U scn f " ++
        "/Pattern cs /N scn 50 30 50 30 re f";
    const box = "/PatternType 1 /PaintType 1 /TilingType 1 /XStep 10 /YStep 10 ";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /ColorSpace << /Under [/Pattern /DeviceGray] >> " ++
            "/Pattern << /O 5 0 R /C 6 0 R /U 7 0 R /N 8 0 R >> >> >>",
        try test_files.stream(alloc, "", content),
        try test_files.stream(alloc, box ++ "/BBox [0 0 20 20]", "0 g 0 0 10 10 re f " ++
            "1 g 10 10 10 10 re f"),
        try test_files.stream(alloc, box ++ "/BBox [0 0 10 10]", "0 g 0 0 5 5 re f"),
        try test_files.stream(alloc, "/PatternType 1 /PaintType 2 /TilingType 1 " ++
            "/XStep 10 /YStep 10 /BBox [0 0 10 10]", "1 g 0 0 5 10 re f"),
        try test_files.stream(alloc, box ++ "/BBox [0 0 10 10] " ++
            "/Resources << /Pattern << /C 6 0 R >> >>", "/Pattern cs /C scn 0 0 10 10 re f"),
    });
    const pixels = try drawn(alloc, pdf);
    const at = struct {
        fn gray(all: []const u8, x: u32, y_up: u32) u8 {
            return all[(59 - y_up) * 100 + x];
        }
    }.gray;
    // The cell over the one below and left of it: its black, not their white
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 12, 12));
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 27, 17));
    // A corner painted, the rest of each cell the page below
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 62, 2));
    try std.testing.expectEqual(@as(u8, 128), at(pixels, 67, 2));
    try std.testing.expectEqual(@as(u8, 128), at(pixels, 62, 7));
    // Uncoloured: in the colour given, its own white ignored, the path kept
    try std.testing.expectEqual(@as(u8, 64), at(pixels, 2, 32));
    try std.testing.expectEqual(@as(u8, 128), at(pixels, 7, 32));
    // A pattern's cell filled with another, placed in its space
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 52, 32));
    try std.testing.expectEqual(@as(u8, 128), at(pixels, 57, 32));
}

test "a tiling pattern paints every shape painted in it, not only the first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Once its tile was made for the first shape alone and kept in the state: the
    // squares and lines after it, and the square after one between its cells, unpainted
    const content = "/Pattern cs /P scn 10 30 20 20 re f 60 30 20 20 re f " ++
        "/Pattern CS /P SCN 4 w 10 55 m 30 55 l S 70 55 m 90 55 l S " ++
        "/G scn 40 2 10 10 re f 2 2 10 10 re f";
    const steps = "/PatternType 1 /PaintType 1 /TilingType 1 /XStep 100 /YStep 100 ";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Pattern << /P 5 0 R /G 6 0 R >> >> >>",
        try test_files.stream(alloc, "", content),
        try test_files.stream(alloc, steps ++ "/BBox [0 0 100 100]", "0 g 0 0 100 100 re f"),
        try test_files.stream(alloc, steps ++ "/BBox [0 0 20 20]", "0 g 0 0 20 20 re f"),
    });
    const pixels = try drawn(alloc, pdf);
    const at = struct {
        fn gray(all: []const u8, x: u32, y_up: u32) u8 {
            return all[(59 - y_up) * 100 + x];
        }
    }.gray;
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 20, 40));
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 70, 40));
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 20, 55));
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 80, 55));
    // The square between the cells unpainted, the one inside a cell painted
    try std.testing.expectEqual(@as(u8, 255), at(pixels, 45, 7));
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 7, 7));
}

test "shapes scattered over a page in one pattern are each painted, by a few tiles grown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Once each square was made a tile of its own, the page's tiles searched through
    // for every one after: a page of hundreds took time and memory to its bound
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "/Pattern cs /P scn ");
    const across = 10;
    const down = 6;
    for (0..down) |row| for (0..across) |column| {
        try content.print(alloc, "{d} {d} 2 2 re f ", .{ column * 10 + 4, row * 10 + 4 });
    };
    const steps = "/PatternType 1 /PaintType 1 /TilingType 1 /XStep 100 /YStep 100 ";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Pattern << /P 5 0 R >> >> >>",
        try test_files.stream(alloc, "", content.items),
        try test_files.stream(alloc, steps ++ "/BBox [0 0 100 100]", "0 g 0 0 100 100 re f"),
    });
    const pixels = try drawn(alloc, pdf);
    for (0..down) |row| for (0..across) |column| {
        const x = column * 10 + 4;
        const y_up = row * 10 + 4;
        try std.testing.expectEqual(@as(u8, 0), pixels[(59 - y_up) * 100 + x]);
        // Between the squares, nothing painted
        try std.testing.expectEqual(@as(u8, 255), pixels[(59 - y_up) * 100 + x + 3]);
    };
}

test "a pattern whose box starts inside the page takes a tile of what shows of it alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // The page reaches left of the box, into the step before it, and the box far past
    // the page: once taken for a view gone round the cell, all of it asked for, too
    // large, and the pattern gray stood in
    const cell = "/PatternType 1 /PaintType 1 /TilingType 1 /XStep 90000 /YStep 90000 " ++
        "/BBox [40 0 80000 80000]";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Pattern << /P 5 0 R >> >> >>",
        try test_files.stream(alloc, "", "/Pattern cs /P scn 0 0 100 60 re f"),
        try test_files.stream(alloc, cell, "0 g 0 0 80 60 re f"),
    });
    const pixels = try drawn(alloc, pdf);
    try std.testing.expectEqual(@as(u8, 255), pixels[30 * 100 + 20]); // Left of the box
    try std.testing.expectEqual(@as(u8, 0), pixels[30 * 100 + 60]);
    try std.testing.expectEqual(@as(u8, 255), pixels[30 * 100 + 90]); // Unpainted by it
}

test "a page of more patterns than its tiles' memory holds paints in every one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Each the page's size and painted once, all white but the last: once each kept its
    // tile, and those after the memory ran out were painted in the pattern gray
    const tile_bytes = 100 * 60 * 2; // A coloured cell's two runs
    const count = page_work.tile_bytes_max / tile_bytes + 2;
    const first = 5;
    var content: std.ArrayList(u8) = .empty;
    var patterns: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "/Pattern cs ");
    var objects: std.ArrayList([]const u8) = .empty;
    try objects.appendNTimes(alloc, "", first - 1);
    const dict = "/PatternType 1 /PaintType 1 /TilingType 1 /XStep 100 /YStep 100 " ++
        "/BBox [0 0 100 100]";
    for (0..count) |index| {
        try content.print(alloc, "/P{d} scn 0 0 100 60 re f ", .{index});
        try patterns.print(alloc, "/P{d} {d} 0 R ", .{ index, first + index });
        const cell = if (index + 1 == count) "0 g 0 0 100 100 re f" else "1 g 0 0 100 100 re f";
        try objects.append(alloc, try test_files.stream(alloc, dict, cell));
    }
    objects.items[0] = "<< /Type /Catalog /Pages 2 0 R >>";
    objects.items[1] = "<< /Type /Pages /Kids [3 0 R] /Count 1 >>";
    objects.items[2] = try std.fmt.allocPrint(alloc, "<< /Type /Page /Parent 2 0 R " ++
        "/MediaBox [0 0 100 60] /Contents 4 0 R /Resources << /Pattern << {s}>> >> >>", .{
        patterns.items,
    });
    objects.items[3] = try test_files.stream(alloc, "", content.items);
    const pixels = try drawn(alloc, try test_files.pdf(alloc, objects.items));
    for (pixels) |pixel| try std.testing.expectEqual(@as(u8, 0), pixel);
}

test "a tiling pattern whose cell spends the page's time leaves what was drawn before it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Lines of dashes too many to draw: the page's time runs out in the cell, its tile
    // left unmade
    var cell: std.ArrayList(u8) = .empty;
    try cell.appendSlice(alloc, "0 g 1 w [0.001 0.001] 0 d ");
    for (0..3000) |_| try cell.appendSlice(alloc, "0 5 m 100 5 l S ");
    const pixels = try drawn(alloc, try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Pattern << /D 5 0 R >> >> >>",
        try test_files.stream(alloc, "", "0 g 0 0 50 60 re f " ++
            "/Pattern cs /D scn 50 0 50 60 re f"),
        try test_files.stream(alloc, "/PatternType 1 /PaintType 1 /TilingType 1 " ++
            "/XStep 100 /YStep 100 /BBox [0 0 100 100]", cell.items),
    }));
    try std.testing.expectEqual(@as(u8, 0), pixels[10]);
    try std.testing.expectEqual(@as(u8, 255), pixels[90]);
}

test "a tiling pattern whose cell can't be read stands in as its gray, its reading let go of" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Pattern 5 is no stream: once, what reading it took was kept, and the page's end
    // found the cells' room not empty. Pattern 6 after it is drawn
    const content = "/Pattern cs /B scn 0 0 50 60 re f /P scn 50 0 50 60 re f";
    const box = "/PatternType 1 /PaintType 1 /TilingType 1 /XStep 10 /YStep 10 " ++
        "/BBox [0 0 10 10]";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Pattern << /B 5 0 R /P 6 0 R >> >> >>",
        try test_files.stream(alloc, "", content),
        "<< " ++ box ++ " >>",
        try test_files.stream(alloc, box, "0 g 0 0 10 10 re f"),
    });
    const pixels = try drawn(alloc, pdf);
    try std.testing.expectEqual(@as(u8, color_mod.pattern_gray), pixels[30 * 100 + 25]);
    try std.testing.expectEqual(@as(u8, 0), pixels[30 * 100 + 75]);
}

test "blend modes, a group's alpha and soft masks paint as transparency asks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // On a gray page, a fifth of its width each: multiplied; a group of black with
    // white over half of it, at half its alpha, isolated below and not above; filled
    // under a luminosity mask white on its left, then an alpha mask on its left, halved
    // by its transfer, the mask let go of above; screened, the first mode known taken
    const content = "0.5 g 0 0 100 60 re f q /Mul gs 0.5 g 0 0 20 30 re f Q " ++
        "q /Half gs /Isolated Do /Joined Do Q q /Lum gs 0 g 40 0 20 30 re f Q /Masked Do " ++
        "q /Alp gs 0 g 60 0 20 30 re f /None gs 60 30 20 30 re f Q " ++
        "q /Scr gs 0.5 g 80 0 20 30 re f Q";
    const group = "/Subtype /Form /Group << /S /Transparency /I true >> ";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /XObject << /Isolated 5 0 R /Joined 6 0 R /Masked 9 0 R >> " ++
            "/ExtGState << " ++
            "/Mul << /BM /Multiply >> /Half << /ca 0.5 >> " ++
            "/Lum << /SMask << /S /Luminosity /G 7 0 R >> >> " ++
            "/Upper << /SMask << /S /Luminosity /G 10 0 R /BC [1] >> >> " ++
            "/Alp << /SMask << /S /Alpha /G 8 0 R /TR << /FunctionType 2 /Domain [0 1] " ++
            "/C0 [0] /C1 [0.5] /N 1 >> >> >> /None << /SMask /None >> " ++
            "/Scr << /BM [/Unknown /Screen] >> >> >> >>",
        try test_files.stream(alloc, "", content),
        try test_files.stream(alloc, group ++ "/BBox [20 0 40 30]", "0 g 20 0 20 30 re f " ++
            "1 g 30 0 10 30 re f"),
        try test_files.stream(alloc, "/Subtype /Form /Group << /S /Transparency >> " ++
            "/BBox [20 30 40 60]", "0 g 20 30 20 30 re f 1 g 30 30 10 30 re f"),
        try test_files.stream(alloc, group ++ "/BBox [40 0 50 30]", "1 g 40 0 10 30 re f"),
        try test_files.stream(alloc, group ++ "/BBox [60 0 80 30]", "0.3 g 60 0 10 30 re f"),
        try test_files.stream(alloc, group ++ "/BBox [40 30 60 60]", "/Upper gs 0 g " ++
            "40 30 20 30 re f"),
        try test_files.stream(alloc, group ++ "/BBox [40 30 50 60]", "1 g 40 30 10 30 re f"),
    });
    const pixels = try drawn(alloc, pdf);
    const at = struct {
        fn gray(all: []const u8, x: u32, y_up: u32) u8 {
            return all[(59 - y_up) * 100 + x];
        }
    }.gray;
    try std.testing.expectEqual(@as(u8, 64), at(pixels, 10, 15)); // A half of a half
    // The group's white over its black, the group then halved: never its black halved
    // and its white over that halved again
    for ([_]u32{ 15, 45 }) |y_up| {
        try std.testing.expectEqual(@as(u8, 64), at(pixels, 25, y_up));
        try std.testing.expectEqual(@as(u8, 192), at(pixels, 35, y_up));
    }
    // Painted where the luminosity mask's group is white, past its box as its backdrop
    // is: not on the page, where the backdrop's black, and on a white one in a group
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 45, 15));
    try std.testing.expectEqual(@as(u8, 128), at(pixels, 55, 15));
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 45, 45));
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 55, 45));
    // Half painted where the alpha mask's group paints, through its transfer; none
    // where it doesn't; whole once the mask's let go of
    try std.testing.expectEqual(@as(u8, 64), at(pixels, 65, 15));
    try std.testing.expectEqual(@as(u8, 128), at(pixels, 75, 15));
    try std.testing.expectEqual(@as(u8, 0), at(pixels, 75, 45));
    try std.testing.expectEqual(@as(u8, 192), at(pixels, 90, 15)); // Screened
    try std.testing.expectEqual(@as(u8, 128), at(pixels, 90, 45)); // The page around
}

test "what blends on bare paper is laid as itself, as a page is a group of its own" {
    // Drawn on white, black by Difference left white: a crop mark, a drawing's lines and a
    // logo's highlights were lost (pdf.js corpus: issue269_2, transparency_group,
    // issue13520)
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const resources = "/Resources << /ExtGState << /Dif << /BM /Difference >> >> >> ";
    const box = "/Subtype /Form /BBox [0 0 40 40] ";
    const pages = [_]struct { []const u8, []const u8, []const u8 }{
        // Named by the page, and by a form drawn in a form it draws
        .{ resources, "/Dif gs 0 g 0 0 20 40 re f 1 g 0 0 20 20 re f", "" },
        .{ "", "/In Do", "/Dif gs 0 g 0 0 20 40 re f 1 g 0 0 20 20 re f" },
    };
    for (pages) |page| {
        const pdf = try test_files.pdf(alloc, &.{
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            try std.mem.concat(alloc, u8, &.{
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 40 40] /Contents 4 0 R ",
                if (page[0].len > 0) page[0] else "/Resources << /XObject << /In 5 0 R >> >> ",
                ">>",
            }),
            try test_files.stream(alloc, "", page[1]),
            // Its resources name itself too, looked at once
            try test_files.stream(
                alloc,
                box ++ "/Resources << /XObject << /In 6 0 R /Self 5 0 R >> >>",
                "/In Do",
            ),
            try test_files.stream(alloc, box ++ resources, page[2]),
        });
        const pixels = try drawn(alloc, pdf);
        try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 100, 10, 29)); // On nothing
        try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 100, 10, 49)); // On black
        try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 100, 30, 29)); // Paper
    }
}

test "layers that leave most of the page as it was cost it little of its time" {
    // Each charged as if its group had painted all of it, a page of many small groups ran
    // out of time and lost its last ones (pdf.js corpus: bug1721218_reduced, images)
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const sheet: Sheet = .{ .width = 100, .height = 100, .pixels_per_unit = 10 };
    const groups = 40;
    const small = "0 g 0 0 1 1 re f";
    const whole = "0 g 0 0 100 100 re f";
    var painted: std.ArrayList(u8) = .empty;
    try painted.appendSlice(alloc, "/H gs ");
    for (0..groups) |_| try painted.appendSlice(alloc, "/G Do ");
    try painted.appendSlice(alloc, "0 g 99 99 1 1 re f"); // Last, in the far corner
    for ([_][]const u8{ "/I true", "" }) |isolated| { // Laid by itself, and joined
        var spent: [2]u64 = undefined;
        for ([_][]const u8{ small, whole }, &spent) |content, *of| {
            const pdf = try test_files.pdf(alloc, &.{
                "<< /Type /Catalog /Pages 2 0 R >>",
                "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R " ++
                    "/Resources << /ExtGState << /H << /ca 0.5 >> >> " ++
                    "/XObject << /G 5 0 R >> >> >>",
                try test_files.stream(alloc, "", painted.items),
                try test_files.stream(alloc, try std.fmt.allocPrint(
                    alloc,
                    "/Subtype /Form /BBox [0 0 100 100] /Group << /S /Transparency {s} >>",
                    .{isolated},
                ), content),
            });
            const page = try drawn_in_page_memory(alloc, pdf, sheet);
            try std.testing.expectEqual(null, page.failed);
            of.* = page_work_max - page.left;
            try std.testing.expect(pixel_at(page.pixels, 1000, 995, 5) < 255); // Its last
        }
        try std.testing.expect(spent[0] < page_work_max / 2);
        try std.testing.expect(spent[1] > 2 * spent[0]);
    }
}

/// The one page, 40 units square, of `resources` drawing `content`, `rest` its objects
/// from 5 on, drawn as `drawn` does.
fn drawn_square(
    alloc: std.mem.Allocator,
    resources: []const u8,
    content: []const u8,
    rest: []const []const u8,
) !Drawn {
    var objects: std.ArrayList([]const u8) = .empty;
    try objects.appendSlice(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        try std.fmt.allocPrint(alloc, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 40 40] " ++
            "/Contents 4 0 R /Resources {s} >>", .{resources}),
        try test_files.stream(alloc, "", content),
    });
    try objects.appendSlice(alloc, rest);
    const pdf = try test_files.pdf(alloc, objects.items);
    return drawn_in_page_memory(alloc, pdf, .{ .width = 40, .height = 40 });
}

test "a blend mode is found wherever the page may draw by it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const states = "/Resources << /ExtGState << /Dif << /BM /Difference >> >> >> ";
    const box = "/Subtype /Form /BBox [0 0 40 40] ";
    const black = "/Dif gs 0 g 0 0 40 40 re f";
    const font = "<< /Type /Font /Subtype /Type3 /FontMatrix [0.001 0 0 0.001 0 0] " ++
        "/FirstChar 72 /Widths [1000] /CharProcs << /square 5 0 R >> " ++
        "/Encoding << /Differences [72 /square] >> " ++ states ++ ">>";
    const glyph = try test_files.stream(alloc, "", "1000 0 d0 /Dif gs 0 g 0 0 1000 1000 re f");
    const set = "<< /ExtGState << /G << /Font [" ++ font ++ " 40] >> >> >>";
    const form = "<< /XObject << /X 5 0 R >> >>";
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        // A group of no kind is none, whatever it says of itself
        .{ form, "/X Do", try test_files.stream(
            alloc,
            box ++ states ++ "/Group << /I true >>",
            black,
        ) },
        .{ form, "/X Do", try test_files.stream(
            alloc,
            box ++ states ++ "/Group << /S /Transparency >>",
            black,
        ) },
        // A Type 3 font given in place, and one a graphics state sets
        .{ "<< /Font << /F " ++ font ++ " >> >>", "BT /F 40 Tf (H) Tj ET", glyph },
        .{ set, "/G gs BT (H) Tj ET", glyph },
    };
    for (cases) |case| {
        const page = try drawn_square(alloc, case[0], case[1], &.{case[2]});
        try std.testing.expectEqual(null, page.failed);
        try std.testing.expectEqual(@as(u8, 0), pixel_at(page.pixels, 40, 20, 20));
    }
}

test "resources many forms share are looked through once" {
    // Looked through again for each form naming them, two thousand took the page's time
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const forms = 2000;
    // Shared whole, and by the dictionary of forms in each form's own
    for ([_][]const u8{ "5 0 R", "<< /XObject 6 0 R >>" }) |resources| {
        var named: std.ArrayList(u8) = .empty;
        var rest: std.ArrayList([]const u8) = .empty;
        try rest.appendSlice(alloc, &.{ "<< /XObject 6 0 R >>", "" });
        const entries = try std.mem.concat(alloc, u8, &.{
            "/Subtype /Form /BBox [0 0 40 40] /Resources ", resources,
        });
        for (0..forms) |index| {
            try named.print(alloc, "/X{d} {d} 0 R ", .{ index, 7 + index });
            try rest.append(alloc, try test_files.stream(alloc, entries, "0 g 0 0 40 40 re f"));
        }
        rest.items[1] = try std.fmt.allocPrint(alloc, "<< {s} >>", .{named.items});
        const page = try drawn_square(alloc, resources, "/X0 Do", rest.items);
        try std.testing.expectEqual(@as(u8, 0), pixel_at(page.pixels, 40, 20, 20));
        try std.testing.expect(page_work_max - page.left < 10 * forms * walk.turn_work);
    }
}

test "each name of a blend mode's array is paid for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const names = 1000;
    var modes: std.ArrayList(u8) = .empty;
    for (0..names) |_| try modes.appendSlice(alloc, "/None ");
    const array = try std.fmt.allocPrint(alloc, "[{s}/Difference]", .{modes.items});
    const states = "<< /ExtGState << /G << /BM 5 0 R >> >> >>";
    const page = try drawn_square(alloc, states, "/G gs 0 g 0 0 40 40 re f", &.{array});
    try std.testing.expectEqual(@as(u8, 0), pixel_at(page.pixels, 40, 20, 20));
    // Looked for on the page, then set by it
    try std.testing.expect(page_work_max - page.left > 2 * names * walk.turn_work);
}

test "a gradient on a layer is charged each of its pixels put" {
    // Charged as a gray's, stored a run at a time, pages of them ran past their time
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const shading_of = "/Pattern << /P << /PatternType 2 /Shading << /ShadingType 2 " ++
        "/ColorSpace /DeviceGray /Coords [0 0 40 0] /Function << /FunctionType 2 " ++
        "/Domain [0 1] /C0 [0] /C1 [1] /N 1 >> >> >> >>";
    const box = "/Subtype /Form /BBox [0 0 40 40] /Resources << " ++ shading_of ++ " >> ";
    const fill = "/Pattern cs /P scn 0 0 40 40 re f";
    var spent: [2]u64 = undefined;
    for ([_][]const u8{ "", "/Group << /S /Transparency /I true >>" }, &spent) |group, *of| {
        const entries = try std.mem.concat(alloc, u8, &.{ box, group });
        const page = try drawn_square(alloc, "<< /XObject << /X 5 0 R >> >>", "/X Do", &.{
            try test_files.stream(alloc, entries, fill),
        });
        try std.testing.expectEqual(null, page.failed);
        of.* = page_work_max - page.left;
    }
    const pixels = 40 * 40;
    try std.testing.expect(spent[1] > spent[0] + 2 * pixels * raster.blended_work);
}
