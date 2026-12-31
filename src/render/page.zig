//! A PDF page drawn in grays (ISO 32000-1, 8): what its content asks (pdf/walk.zig) painted
//! through the painter (painter.zig), its paths, clips, colours, patterns, groups and
//! pictures (picture.zig), and its text (text_draw.zig). What can't be read, or is past
//! what a page may take (page_work.zig), is passed over.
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

/// Page `page_index` of `doc` drawn on white in `work`, at its own shape within `size_most`
/// (fit.zig), as far as it can be read: out of memory where a picture of its doesn't fit.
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
    const pixels = try work.alloc(u8, size.width * size.height);
    const target: Page = .{
        .buf = pixels,
        .width = size.width,
        .height = size.height,
        .stride = size.width,
    };
    const device = fit.into(pdf_page, size.width, size.height);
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

/// Page `page_index` of `doc` drawn on white into `target`, its units turned into pixels by
/// `device`, a picture past the memory of `work` a gray box, its characters in `collector`.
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

/// What drawing a page borrows from whoever draws it.
const Lent = struct {
    /// The fonts kept from page to page: one not kept yet is read into the page's memory.
    fonts: *text_draw.Fonts,
    /// The JBIG2 pictures kept from drawing to drawing.
    pictures: *Kept,
    /// The raster, holding a row of the page, and its shapes' rooms, left empty after.
    shape_raster: *Raster,
    /// Where the page's pictures are decoded.
    decoders: workspace.Memory,
    /// The work the page may still do.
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
    fonts.start_page();
    for (0..target.height) |y| @memset(target.buf[y * target.stride ..][0..target.width], 255);
    shape_raster.raster.resize(target.width, target.height);
    defer assert(shape_raster.raster.between_shapes());
    const rooms = &shape_raster.rooms;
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
    assert(drawing.cells_drawn == 0);
    assert(drawing.layers.count == 0);
    assert(drawing.layers.room.used == 0);
    drawing.let_go_of_refused();
    assert(drawing.cell_room.used == 0);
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
    /// The cell handed to the walk last, its run, until the walk begins it: never one the
    /// walk refuses, inside itself or too deep (`let_go_of_refused`).
    pending: ?CellPending = null,
    /// The cells being drawn, innermost last, each with what it was drawn from: no more
    /// than the walk's frames.
    cells: [walk.forms_depth_max]CellBegun = undefined,
    cells_drawn: u32 = 0,
    /// Where the cells' content is unpacked, each cell's as long as it's drawn.
    cell_room: page_work.Room = .{ .bytes_most = cell_room_bytes_most },
    /// The layers the page's transparency groups and soft masks are drawn into.
    layers: transparency.Layers = .{},

    /// A run of a pattern's cell to draw (tile.zig `runs_max`): the tile it's for, the cell
    /// as the walk runs it, and where its content starts in the cells' room.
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
        assert(painter.raster.between_shapes());
        const ctm = graphics.ctm;
        const made = &drawing.pictures;
        const spaces = &drawing.spaces;
        const doc = drawing.doc;
        const state = &graphics.paint;
        try drawing.draw_picture(painter, made, spaces, doc, ctm, state, resources, source);
        assert(painter.raster.between_shapes());
    }

    /// A transparency group's form begun by the walk in `graphics`, its `/Group` dictionary
    /// `attributes`: drawn into a layer of its own as its painting asks (transparency.zig).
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
        assert(drawing.painter.raster.between_shapes());
        assert(graphics.text.mode <= text_state.mode_invisible_clip);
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
        assert(painter.raster.between_shapes());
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

    /// A colour set (8.6.8), in the space named or the target's own: the gray its components
    /// make there, or the pattern the last of them names.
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
        if (set.space != null) assert(space.* != .indexed);
        assert(space.components() <= color_mod.components_max);
    }

    /// The cell an ink about to be painted in needs drawn first, the fill's before the
    /// stroke's: null once each is ready for what this operator's painting reaches.
    pub fn ink_ready(drawing: *Drawing, graphics: *State) Error!?walk.Cell {
        drawing.let_go_of_refused();
        const operator_of_page = drawing.cells_drawn == 0;
        if (operator_of_page) drawing.tiles.operator += 1;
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
            assert(pending.run == 0);
            return pending.cell;
        }
        assert(drawing.pending == null);
        return null;
    }

    /// Lets go of the content of a cell handed to the walk and never begun, if one is: the
    /// walk refused it.
    fn let_go_of_refused(drawing: *Drawing) void {
        const refused = drawing.pending orelse return;
        assert(refused.mark <= drawing.cell_room.used);
        drawing.cell_room.rewind(refused.mark);
        drawing.pending = null;
    }

    /// The ink of the pattern the last of `set`'s components names (8.7.3), those before it
    /// a colour in `under`: the pattern gray for a name no pattern has, or a type none is.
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
            const color_given = components[0 .. components.len - 1];
            return tiling_ink(named, pattern, to_device, color_given, under);
        }
        if (kind == shading_pattern) return drawing.shading_ink(pattern, to_device);
        return flat;
    }

    /// Tiling pattern `pattern`, given as `named`, placed by `to_device`, an uncoloured one
    /// in the gray of `color_given` in `under`. Its cell is a stream, so given by reference.
    fn tiling_ink(
        named: Object,
        pattern: Dict,
        to_device: Matrix,
        color_given: []const Object,
        under: ?color_mod.Base,
    ) Ink {
        if (named != .ref) return .nothing;
        const space: color_mod.Space = if (under) |base| base.space() else .gray;
        return .{ .pattern = .{ .asked = .{
            .ref = named.ref,
            .dict = pattern,
            .to_device = to_device,
            .gray = color_mod.of(space, color_given),
        } } };
    }

    /// Shading pattern `pattern` placed by `to_device`: nothing for one whose shading can't
    /// be read.
    fn shading_ink(drawing: *Drawing, pattern: Dict, to_device: Matrix) Error!Ink {
        const given = pattern.get("Shading") orelse return .nothing;
        const read = try drawing.shading_read(given, to_device) orelse return .nothing;
        const painted: shading.Painted = .of_pattern(read);
        const painter = &drawing.painter;
        const shaded: shading.Shaded = .of(read, to_device, painted, painter.budget, painter.page);
        return .{ .shaded = shaded };
    }

    /// The tiling pattern `asked` made ready for an operator painting inside `seen`: in a
    /// tile the page has made that holds it, or a new one, its cell then `pending`.
    fn tiled_ink(drawing: *Drawing, asked: tiling.Asked, seen: raster.Box) Error!tile.Ready {
        assert(seen.x0 <= seen.x1);
        assert(seen.y0 <= seen.y1);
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

    /// The plan to make a new tile for `asked` by: its operator's own reach, `plan`, or, once
    /// the pattern's tiles take as much memory as it, one grown (`tile.grown_reach`).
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
        const paid_for = placed.bytes >= grown.bytes();
        const fits_memory = grown.bytes() <= drawing.tiles.bytes_left;
        const drawable = fits_memory and drawing.painter.raster.holds(grown.x.cell_pixels);
        return if (paid_for and drawable and grown.serves(plan)) grown else plan;
    }

    /// A new tile for `plan`, of the pattern `asked`, its cell `pending`, the cell's content
    /// on top of the cells' room: null for a cell that can't be read, or drawn in the memory left.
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

    /// The cell handed back last begun by the walk in `graphics` (8.7.3.1): drawn into its
    /// run's page by a painter of its own, from the initial state, until it ends.
    pub fn cell_begun(drawing: *Drawing, graphics: *State) Error!void {
        const was = drawing.pending.?;
        drawing.pending = null;
        assert(drawing.cells_drawn < drawing.cells.len);
        const begun = &drawing.cells[drawing.cells_drawn];
        begun.was = was;
        begun.device = drawing.device;
        try begun.run.begin(&drawing.painter, was.tile, was.run);
        drawing.cells_drawn += 1;
        drawing.device = was.cell.matrix;
        const page = drawing.painter.page;
        graphics.paint = .{ .clip = .{ .x0 = 0, .y0 = 0, .x1 = page.width, .y1 = page.height } };
    }

    /// The innermost cell begun has ended, its painter and device put back: the cell handed
    /// back to be run again, or null once its runs are all drawn and its tile made of them.
    pub fn cell_ended(drawing: *Drawing) Error!?walk.Cell {
        assert(drawing.cells_drawn > 0);
        drawing.cells_drawn -= 1;
        const ended = &drawing.cells[drawing.cells_drawn];
        assert(ended.run.tile == ended.was.tile);
        drawing.device = ended.device;
        if (ended.run.end(&drawing.painter)) |next| {
            drawing.pending = ended.was;
            drawing.pending.?.run = next;
            return ended.was.cell;
        }
        drawing.pending = null;
        drawing.cell_room.rewind(ended.was.mark);
        return null;
    }

    /// `gs` (8.4.5): the parameters the painting has set from `parameters`, and the group its
    /// soft mask asks for (11.6.5.2) handed back for the walk to draw: null for none.
    pub fn graphics_state(
        drawing: *Drawing,
        graphics: *State,
        parameters: Dict,
    ) Error!?pdf_object.Ref {
        assert(drawing.painter.raster.between_shapes());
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
        assert(drawing.painter.raster.between_shapes());
        const named = try drawing.doc.dict_of(resources.get("Shading")) orelse return;
        const given = named.get(name.as_name() orelse return) orelse return;
        const ctm = graphics.ctm;
        const read = try drawing.shading_read(given, ctm) orelse return;
        const painter = &drawing.painter;
        const shaded: shading.Shaded = .of(read, ctm, .of_sh(read), painter.budget, painter.page);
        drawing.painter.paint_shading(&shaded, &graphics.paint);
        assert(drawing.painter.raster.between_shapes());
    }

    /// The shading `given`, to be painted through `to_device`, read once a page: null
    /// for one that can't be read, or placed by a transform that squashes it flat.
    fn shading_read(
        drawing: *Drawing,
        given: Object,
        to_device: Matrix,
    ) Error!?*const shading.Shading {
        if (to_device.inverted() == null) return null;
        const pixels_per_unit = to_device.scale();
        const painter = &drawing.painter;
        const doc = drawing.doc;
        const budget = painter.budget;
        const shadings = &drawing.shadings;
        const spaces = &drawing.spaces;
        const work = painter.work;
        const read = try shading.kept(
            doc,
            work,
            spaces,
            shadings,
            given,
            pixels_per_unit,
            budget,
        ) orelse return null;
        assert(read.work >= 1);
        return read;
    }
};

/// The most the cells' room (`Drawing.cell_room`, 8.7.3.2) holds: as many bytes of cells
/// as a page's walk reads.
const cell_room_bytes_most = walk.drawn_walked_max;
/// How often the cells' room is made again, each twice as large, from its least to most.
const cell_room_growths_max =
    std.math.log2_int(u32, cell_room_bytes_most / page_work.Room.bytes_least) + 1;

comptime {
    assert(page_work.Room.bytes_least << (cell_room_growths_max - 1) >= cell_room_bytes_most);
    assert(cell_room_bytes_most <= page_work.page_work_bytes / 4);
}

/// Content stream `ref` unpacked on top of what `room` holds, which is grown in `work` to
/// fit it: null for content that can't be read, or doesn't fit.
fn unpacked(
    room: *page_work.Room,
    work: std.mem.Allocator,
    doc: *Document,
    ref: pdf_object.Ref,
) Error!?walk.Content {
    assert(room.bytes_most == cell_room_bytes_most);
    for (0..cell_room_growths_max + 1) |_| {
        var fixed: std.heap.FixedBufferAllocator = .init(room.left());
        const larger: u32 = @intCast(room.block.len + 1);
        if (walk.content_of(doc, fixed.allocator(), ref, cell_room_bytes_most)) |read| {
            const content = read orelse return null;
            _ = room.take(@intCast(fixed.end_index));
            return content;
        } else |err| switch (err) {
            error.OutOfMemory => if (!try room.grown(work, larger)) return null,
        }
    }
    return null;
}

/// A pattern's `/PatternType` (8.7.3.1, tables 75 and 76): a tiling pattern's, or a
/// shading pattern's.
const tiling_pattern = 1;
const shading_pattern = 2;

/// How a path is painted in an ink: filled, or stroked.
const Painted = enum { filled, stroked };

/// The pixels an operator about to paint may reach: the clip's box, narrowed to the path it
/// paints, as far past its points as a fill or a stroke goes. Text and pictures have none.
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
    assert(painter.path.current != null);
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
    assert(state.stroke_alpha <= 1);
    assert(state.fill_alpha <= 1);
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

/// A page of the test PDFs drawn into pixels, `size` square, its 40 units square turned from
/// y up to the screen's y down.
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

/// A place on a page drawn, its row counted from the page's foot, the gray it's to have,
/// give or take `within`, and what's there, said when it has another.
const Spot = struct { what: []const u8, x: u32, y_up: u32, gray: u8, within: u8 = 0 };

fn expect_spots(pixels: []const u8, width: u32, spots: []const Spot) !void {
    assert(width > 0);
    assert(pixels.len % width == 0);
    const height = pixels.len / width;
    for (spots) |spot| {
        const gray = pixels[(height - 1 - spot.y_up) * width + spot.x];
        const least = spot.gray -| spot.within;
        const most = spot.gray +| spot.within;
        if (gray >= least and gray <= most) continue;
        std.debug.print("{s}: gray {d}, not {d}\n", .{ spot.what, gray, spot.gray });
        return error.TestUnexpectedResult;
    }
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
    const gray_square = "0.5 g 0 0 20 20 re f ";
    const black_line = "0 G 2 w 0 30 m 40 30 l S ";
    const picture_clipped_to_its_left = "q 20 20 10 10 re W n 20 0 0 10 20 20 cm /Im Do Q";
    const content = gray_square ++ black_line ++ picture_clipped_to_its_left;
    const pixels = try test_draw(alloc, content, 40);
    try expect_spots(pixels, 40, &.{
        .{ .what = "the square", .x = 5, .y_up = 4, .gray = 128 },
        .{ .what = "beside the square", .x = 25, .y_up = 4, .gray = 255 },
        .{ .what = "the line", .x = 10, .y_up = 29, .gray = 0 },
        .{ .what = "above the line", .x = 10, .y_up = 34, .gray = 255 },
        .{ .what = "the picture's black half", .x = 25, .y_up = 24, .gray = 0 },
        .{ .what = "the picture's half clipped away", .x = 35, .y_up = 24, .gray = 255 },
    });
}

test "a page filling in an indexed space built on itself draws in gray, the space refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pixels = try test_draw(arena.allocator(), "/Self cs 0 sc 0 0 20 20 re f", 40);
    try expect_spots(pixels, 40, &.{.{ .what = "the square", .x = 5, .y_up = 4, .gray = 0 }});
}

test "inline pictures one after another are each drawn in its own /I space, given in place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const black_first = "/CS [/I /G 1 <00ff>] ";
    const white_first = "/CS [/I /G 1 <ff00>] ";
    const content = "q 20 0 0 20 0 0 cm BI /W 1 /H 1 /BPC 8 " ++ black_first ++
        "ID \x00 EI Q q 20 0 0 20 20 0 cm BI /W 1 /H 1 /BPC 8 " ++ white_first ++
        "ID \x00 EI Q";
    const pixels = try test_draw(arena.allocator(), content, 40);
    try expect_spots(pixels, 40, &.{
        .{ .what = "the first picture", .x = 10, .y_up = 9, .gray = 0 },
        .{ .what = "the second picture", .x = 30, .y_up = 9, .gray = 255 },
    });
}

test "a bowtie clips to its two triangles, never to the box its corners sit on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const content = "0 0 m 10 10 l 10 0 l 0 10 l h W n 0 g 0 0 10 10 re f";
    const pixels = try test_draw(arena.allocator(), content, 40);
    try expect_spots(pixels, 40, &.{
        .{ .what = "its left triangle", .x = 1, .y_up = 5, .gray = 0 },
        .{ .what = "between its triangles", .x = 5, .y_up = 1, .gray = 255 },
    });
}

test "thousands of lines dashed a thousandth of a unit spend the page's time, what's before kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "0 g 0 0 10 10 re f [0.001 0.001] 0 d 0.1 w ");
    const lines = 3000;
    for (0..lines) |line| {
        try content.print(alloc, "0 {d} m 40 {d} l ", .{ line % 40, line * 7 % 40 });
    }
    try content.appendSlice(alloc, "S 0 g 30 30 10 10 re f");
    const pixels = try test_draw(alloc, content.items, 40);
    try expect_spots(pixels, 40, &.{
        .{ .what = "the square before the lines", .x = 5, .y_up = 4, .gray = 0 },
        .{ .what = "the lines", .x = 20, .y_up = 19, .gray = 255 },
        .{ .what = "the square after them", .x = 35, .y_up = 34, .gray = 255 },
    });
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
    assert(doc.pages.len == 1);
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
    assert(shape_raster.raster.between_shapes());
    return pixels;
}

test "a Type 3 font's glyphs are drawn by their descriptions in any mode, uncoloured as text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const Case = struct { description: []const u8, gray: u8 };
    const uncoloured = "1000 0 0 0 1000 1000 d1 1 g 0 0 1000 1000 re f";
    const coloured = "1000 0 d0 0.5 g 0 0 1000 1000 re f";
    const cases = [_]Case{
        .{ .description = uncoloured, .gray = 0 },
        .{ .description = coloured, .gray = 128 },
    };
    const font = "<< /Type /Font /Subtype /Type3 /FontMatrix [0.001 0 0 0.001 0 0] " ++
        "/FirstChar 72 /Widths [1000] /CharProcs << /square 6 0 R >> " ++
        "/Encoding << /Differences [72 /square] >> >>";
    for (cases) |case| {
        const description = try test_files.stream(alloc, "", case.description);
        // ISO 32000-1, 9.3.6
        for ([_]u8{ text_state.mode_fill, text_state.mode_invisible }) |mode| {
            const pdf = try text_page(alloc, mode, font, &.{description});
            try expect_spots(try drawn(alloc, pdf), 100, &.{
                .{ .what = "the first H, 40 units square", .x = 25, .y_up = 29, .gray = case.gray },
                .{ .what = "the second H", .x = 65, .y_up = 29, .gray = case.gray },
                .{ .what = "right of them", .x = 95, .y_up = 29, .gray = 255 },
                .{ .what = "above them", .x = 25, .y_up = 54, .gray = 255 },
            });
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
    const two_letters_ink_min = 100;
    try std.testing.expect(ink(try drawn(alloc, with_font)) > two_letters_ink_min);
    const plain_font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica " ++
        "/Encoding /WinAnsiEncoding >>";
    const without = try text_page(alloc, 0, plain_font, &.{});
    var no_face = try Fonts.init(alloc, null);
    try std.testing.expectEqual(@as(u32, 0), ink(try drawn_with(alloc, without, &no_face)));
    try std.testing.expect(!no_face.stand_in_drawn);
    var own = try Fonts.init(alloc, .{});
    try std.testing.expect(ink(try drawn_with(alloc, with_font, &own)) > two_letters_ink_min);
    try std.testing.expect(!own.stand_in_drawn);
    var standing = try Fonts.init(alloc, .{});
    try std.testing.expect(ink(try drawn_with(alloc, without, &standing)) > two_letters_ink_min);
    try std.testing.expect(standing.stand_in_drawn);
    const invisible = try text_page(alloc, 3, embedded_font, &.{ descriptor, program });
    try std.testing.expectEqual(@as(u32, 0), ink(try drawn(alloc, invisible)));
}

test "text in a stroking mode has its outline stroked, and filled only when it fills" {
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
    try std.testing.expect(stroked > 0);
    try std.testing.expect(stroked < filled);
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
    var roomy = try Fonts.init(alloc, null);
    const first = try drawn_with(alloc, pdf, &roomy);
    const kept = roomy.used();
    const program_copied = kept > roomy.fonts_from + ttf.len;
    try std.testing.expect(program_copied);
    try std.testing.expectEqualSlices(u8, first, try drawn_with(alloc, pdf, &roomy));
    try std.testing.expectEqual(kept, roomy.used());
    const table_only = try alloc.alloc(u8, roomy.fonts_from + @alignOf(u64));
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
        try std.testing.expect(fonts.full);
        used.* = work.end_index;
    }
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
        break;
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

test "the characters collected as a page is drawn are its text's to the bit, its pixels the same" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const devices = [_]Matrix{
        .{ .a = 0.5, .d = -0.5, .f = 400 },
        .{ .a = 0, .b = 1.3, .c = 1.3, .d = 0, .e = -7.25, .f = 3.5 },
    };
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
    const first_page_object = 7;
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    var kids: std.ArrayList(u8) = .empty;
    for (0..contents.len) |index| {
        try kids.print(alloc, "{d} 0 R ", .{first_page_object + index * 2});
    }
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
    assert(bodies.items.len == first_page_object - 1);
    for (contents, 0..) |content, index| {
        try bodies.append(alloc, try std.fmt.allocPrint(alloc, "<< /Type /Page /Parent 2 0 R " ++
            "/MediaBox [0 0 {d} {d}] /Contents {d} 0 R /Resources << /Font << /F1 3 0 R >> " ++
            "/XObject << /Im 6 0 R >> >> >>", .{
            case_width, case_height, first_page_object + 1 + index * 2,
        }));
        try bodies.append(alloc, try test_files.stream(alloc, "", content));
    }
    return test_files.pdf(alloc, bodies.items);
}

/// What drawing a case's page made: its pixels, and its error when it failed.
const CaseDrawn = struct { pixels: []u8, failed: ?Error };

/// Page `index` of `doc` drawn at a pixel a unit, its pictures by `draw_picture`, with
/// what's `lent`, its memory `work`.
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
        comptime assert(case_width <= raster_rows * raster_rows);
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

/// A page of `content` alone, drawn in a page's whole budget.
fn case_pixels(alloc: std.mem.Allocator, content: []const u8) ![]u8 {
    assert(content.len > 0);
    const pdf = try case_pdf(alloc, &.{content}, null);
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    const page = try case_draw(picture.draw, alloc, &doc, alloc, 0, tools.lent(page_work_max));
    try std.testing.expect(page.failed == null);
    assert(page.pixels.len == case_width * case_height);
    return page.pixels;
}

test "a subpath of no length strokes a dot with round caps alone, a move alone nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // ISO 32000-1, 8.5.3.2
    const Case = struct { content: []const u8, inked: bool };
    const cases = [_]Case{
        .{ .content = "2 J 20 w 50 60 m 50 60 l S", .inked = false },
        .{ .content = "0 J 20 w 50 60 m 50 60 l S", .inked = false },
        .{ .content = "1 J 20 w 50 60 m 50 60 l S", .inked = true },
        .{ .content = "1 J 20 w 50 60 m h S", .inked = true },
        .{ .content = "1 J 20 w 50 60 m S", .inked = false },
        .{ .content = "1 J 20 w 20 60 m 60 60 m 100 60 m 140 60 m S", .inked = false },
    };
    for (cases) |case| {
        const pixels = try case_pixels(alloc, case.content);
        try std.testing.expectEqual(case.inked, ink(pixels) > 0);
    }
}

test "a move, or a rectangle, takes the place of a move alone just before it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // ISO 32000-1, 8.5.2.1
    const line = try case_pixels(alloc, "1 J 20 w 20 60 m 60 60 m 100 60 l S");
    try expect_spots(line, case_width, &.{
        .{ .what = "from the first move", .x = 30, .y_up = 60, .gray = 255 },
        .{ .what = "from the second move", .x = 80, .y_up = 60, .gray = 0 },
    });
    const rectangle_filled = try case_pixels(alloc, "0 g 5 5 m 20 20 100 60 re f");
    try expect_spots(rectangle_filled, case_width, &.{
        .{ .what = "the rectangle", .x = 70, .y_up = 50, .gray = 0 },
        .{ .what = "the move before it", .x = 8, .y_up = 8, .gray = 255 },
    });
}

test "a dash of no length with square caps faces the way its path runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const dots = try case_pixels(alloc, "2 J 20 w [0 40] 0 d 20 10 m 120 110 l S");
    try expect_spots(dots, case_width, &.{
        .{ .what = "the first dot's centre", .x = 20, .y_up = 10, .gray = 0 },
        .{ .what = "the corner of a dot square to the page", .x = 29, .y_up = 19, .gray = 255 },
        .{ .what = "the tip of one turned with the line", .x = 20, .y_up = 20, .gray = 0 },
    });
}

test "a dash turning a corner turns it, joined, never cutting across" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const dashed = "4 w [250 1000] 0 d 50 10 m 150 10 l 150 110 l 50 110 l h S";
    const solid = "4 w 50 10 m 150 10 l 150 110 l 100 110 l S";
    const by_dash = try case_pixels(alloc, dashed);
    try expect_spots(by_dash, case_width, &.{
        .{ .what = "on the way across", .x = 100, .y_up = 60, .gray = 255 },
    });
    try std.testing.expectEqualSlices(u8, try case_pixels(alloc, solid), by_dash);
}

test "a stroke of more edges than a shape holds is drawn whole, as one line at a time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const style = "1 J 0.6 w [0.5 1] 0 d ";
    var one: std.ArrayList(u8) = .empty;
    var each: std.ArrayList(u8) = .empty;
    try one.appendSlice(alloc, style);
    try each.appendSlice(alloc, style);
    const dots_per_row = case_width * 2 / 3;
    const discs_per_dot = 2;
    const disc_edges_min = 14;
    const dot_edges_min = discs_per_dot * disc_edges_min;
    comptime assert(case_height * dots_per_row * dot_edges_min > page_work.shape_edges_max);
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

test "clips in hundreds of saves take the memory of one, their masks let go at Q" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const clip = "q 0 0 m 200 0 l 0 120 l h W n 0 g 0 0 200 120 re f Q ";
    var many: std.ArrayList(u8) = .empty;
    for (0..400) |_| try many.appendSlice(alloc, "q 0 0 m 200 0 l 0 120 l h W n Q ");
    try many.appendSlice(alloc, clip);
    const pdf = try case_pdf(alloc, &.{ clip, many.items }, null);
    var doc = try Document.open(alloc, pdf, "");
    var tools = try CaseTools.init(alloc);
    const masks_held = 40;
    const buffer = try alloc.alloc(u8, masks_held * case_width * case_height);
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
    try std.testing.expect(ink(once.pixels) < case_width * case_height);
    try std.testing.expectEqualSlices(u8, once.pixels, repeated.pixels);
}

test "a picture of more samples than a page's memory holds is sampled down, the page drawn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const side = 8000;
    const bits = try alloc.alloc(u8, side / 8 * side);
    @memset(bits, 0x0f);
    const image_dict = std.fmt.comptimePrint("/Type /XObject /Subtype /Image /Width {d} " ++
        "/Height {d} /BitsPerComponent 1 /ColorSpace /DeviceGray", .{ side, side });
    const image_stream = try test_files.stream(alloc, image_dict, bits);
    const text_at_right = "0 g BT /F1 40 Tf 110 60 Td (HH) Tj ET ";
    const shown = "q 100 0 0 100 0 0 cm /Im Do Q " ++ text_at_right;
    const pdf = try case_pdf(alloc, &.{ text_at_right, shown }, image_stream);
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
    for (100..case_width) |x| {
        for (0..case_height) |y| {
            const at = y * case_width + x;
            try std.testing.expectEqual(text_alone.pixels[at], with_picture.pixels[at]);
        }
    }
    try std.testing.expect(ink(text_alone.pixels) > 0);
    const middle_row = (case_height / 2) * case_width;
    const picture_row = with_picture.pixels[middle_row..][0..100];
    try std.testing.expect(ink(picture_row) > 0);
}

/// A picture as wide as no page short of memory holds a row of it and its grays: its
/// samples read a row at a time, a picture's memory is a row's and its grays'.
pub const test_wide_picture = .{ .width = 3_000_000, .height = 1 };

/// A picture XObject of `width` by `height` samples of `components` bytes, gray or RGB,
/// Flate-compressed: each row the same random bytes, small as a scanned page's are.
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
    const wide = test_wide_picture;
    const scan = try test_picture_stream(alloc, wide.width, wide.height, 1);
    const text_at_right = "0 g BT /F1 40 Tf 110 60 Td (HH) Tj ET ";
    const shown = "q 100 0 0 100 0 0 cm /Im Do Q " ++ text_at_right;
    const pdf = try case_pdf(alloc, &.{ text_at_right, shown }, scan);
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
    const picture_side = 100;
    const picture_top = case_height - picture_side;
    for (0..case_height) |y| {
        const want = text_alone.pixels[y * case_width ..][picture_side..case_width];
        const row = boxed.pixels[y * case_width ..][0..case_width];
        try std.testing.expectEqualSlices(u8, want, row[picture_side..]);
        const left_gray: u8 = if (y < picture_top) 255 else placeholder_gray;
        for (row[0..picture_side]) |pixel| try std.testing.expectEqual(left_gray, pixel);
    }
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

/// A TrueType glyph of `points` points on one contour, every one off the curve and far
/// from the last: a damaged font's, each a curve cut into the most lines one may be.
fn damaged_glyph(alloc: std.mem.Allocator, points: u16) ![]u8 {
    assert(points > 1);
    var glyph: std.ArrayList(u8) = .empty;
    const contours = 1;
    const header = [_]i16{ contours, -30000, -30000, 30000, 30000 };
    for (header) |value| try glyph.appendSlice(alloc, &std.mem.toBytes(@byteSwap(value)));
    const last_point = points - 1;
    try glyph.appendSlice(alloc, &std.mem.toBytes(@byteSwap(last_point)));
    const instructions_bytes: u16 = 0;
    try glyph.appendSlice(alloc, &std.mem.toBytes(instructions_bytes));
    const off_curve_in_words: u8 = 0;
    try glyph.appendNTimes(alloc, off_curve_in_words, points);
    for (0..2) |axis| {
        for (0..points) |index| {
            const step: i16 = if ((index + axis) % 2 == 0) 20000 else -20000;
            try glyph.appendSlice(alloc, &std.mem.toBytes(@byteSwap(step)));
        }
    }
    const lead_bytes = @sizeOf(@TypeOf(header)) + @sizeOf(u16) + @sizeOf(u16);
    const point_bytes = @sizeOf(u8) + 2 * @sizeOf(i16);
    assert(glyph.items.len == lead_bytes + @as(u32, points) * point_bytes);
    return glyph.items;
}

test "a damaged glyph of more points than a letter's shape holds is read once, drawn as none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const points: u16 = painter_mod.outline_points_max + 1;
    const program = try truetype.test_font(alloc, &.{ "", try damaged_glyph(alloc, points) });
    var content: std.ArrayList(u8) = .empty;
    for (0..400) |index| {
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
    assert(content.items.len > segments * "0 0 l ".len);
    return content.items;
}

test "a coastline of twice the edges a shape holds draws whole in the page's time, as fewer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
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
    const in_time = more.left > 0;
    try std.testing.expect(in_time);
    const inked = ink(more.pixels);
    try std.testing.expect(inked * 50 >= ink(fewer.pixels) * 49);
    try std.testing.expect(inked * 49 <= ink(fewer.pixels) * 50);
}

test "a row of more edges than a shape holds is drawn, and the shape around it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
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
        const in_time = drawn_page.left > 0;
        try std.testing.expect(in_time);
    }
    const page_rectangle = width * 700;
    try std.testing.expect(ink(drawn_pages[1].pixels) >= page_rectangle);
    try std.testing.expectEqualSlices(u8, drawn_pages[0].pixels, drawn_pages[1].pixels);
}

test "a font of huge damaged glyphs takes none of a page's memory, its text after drawn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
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

/// Whether two counts of pixels are within a tenth of each other.
fn is_near(a: u32, b: u32) bool {
    return a * 10 >= b * 9 and a * 9 <= b * 10;
}

const case_fill = "0 g 0 0 200 120 re f";

test "text in a clipping mode, drawn or not, clips what's drawn after it to its glyphs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // ISO 32000-1, 9.3.6
    const text = ink(try case_pixels(alloc, "0 g BT /F1 40 Tf 5 60 Td (HH) Tj ET"));
    try std.testing.expect(text > 0);
    const undrawn = "BT /F1 40 Tf 7 Tr 5 60 Td (HH) Tj ET ";
    const filled = "BT /F1 40 Tf 4 Tr 5 60 Td (HH) Tj ET ";
    for ([_][]const u8{ undrawn, filled }) |clipping| {
        const pixels = try case_pixels(alloc, try std.mem.concat(alloc, u8, &.{
            clipping, case_fill,
        }));
        try std.testing.expect(is_near(ink(pixels), text));
        try expect_spots(pixels, case_width, &.{
            .{ .what = "right of the letters", .x = 150, .y_up = 20, .gray = 255 },
        });
    }
    const space = "BT /F1 40 Tf 7 Tr 5 60 Td ( ) Tj ET ";
    const by_a_space = try case_pixels(alloc, space ++ case_fill);
    try std.testing.expectEqual(@as(u32, 0), ink(by_a_space));
}

test "invisible text, a text clip put back by Q, and a text object of no glyph clip nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const invisible = "BT /F1 40 Tf 3 Tr 5 60 Td (HH) Tj ET ";
    const put_back = "q BT /F1 40 Tf 7 Tr 5 60 Td (HH) Tj ET Q ";
    const no_glyph = "BT /F1 40 Tf 7 Tr 5 60 Td ET ";
    for ([_][]const u8{ invisible, put_back, no_glyph }) |text| {
        const content = try std.mem.concat(alloc, u8, &.{ text, case_fill });
        const page_whole = case_width * case_height;
        try std.testing.expectEqual(page_whole, ink(try case_pixels(alloc, content)));
    }
}

test "a clip whose points lie near the largest number a float holds clips as one near the page" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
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
    const by_sh_in_a_clip = "q 0 0 50 30 re W n /S sh Q ";
    const by_pattern = "/Pattern cs /P scn 50 30 50 30 re f ";
    const unreadable = "/Broken scn 0 30 50 30 re f";
    const content = by_sh_in_a_clip ++ by_pattern ++ unreadable;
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
    try expect_spots(pixels, 100, &.{
        .{ .what = "sh, near its black", .x = 10, .y_up = 9, .gray = 26, .within = 2 },
        .{ .what = "sh, towards its white", .x = 40, .y_up = 9, .gray = 103, .within = 2 },
        .{ .what = "past the clip of sh", .x = 70, .y_up = 9, .gray = 255 },
        .{ .what = "the pattern", .x = 75, .y_up = 44, .gray = 192, .within = 2 },
        .{ .what = "the unreadable pattern", .x = 25, .y_up = 44, .gray = 255 },
    });
}

/// A mesh of one white triangle two units wide, a flag, x, y and gray of a byte each for
/// each vertex.
const test_mesh_triangle = "\x00\x00\x00\xff\x00\x02\x00\xff\x00\x00\x02\xff";
const test_mesh_dict = "/ShadingType 4 /ColorSpace /DeviceGray /BitsPerCoordinate 8 " ++
    "/BitsPerComponent 8 /BitsPerFlag 8 ";
const test_mesh = test_mesh_dict ++ "/Decode [0 255 0 255 0 1]";

test "a shading whose domain or decode spans past the largest number paints none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const near_most: [308]u8 = @splat('9');
    const mesh_dict = test_mesh_dict ++ "/Decode [-" ++ near_most ++ " " ++ near_most ++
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
        try test_files.stream(alloc, mesh_dict, test_mesh_triangle),
    });
    const pixels = try drawn(alloc, pdf);
    try expect_spots(pixels, 100, &.{
        .{ .what = "either shading", .x = 50, .y_up = 29, .gray = 255 },
        .{ .what = "the square after them", .x = 5, .y_up = 4, .gray = 0 },
    });
}

test "a page filling shapes many times with a small mesh's pattern is still drawn whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "/Pattern cs /P scn ");
    for (0..4000) |_| try content.appendSlice(alloc, "0 0 100 60 re f ");
    try content.appendSlice(alloc, "0 g 90 0 10 10 re f");
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Pattern << /P 5 0 R >> >> >>",
        try test_files.stream(alloc, "", content.items),
        "<< /PatternType 2 /Shading 6 0 R >>",
        try test_files.stream(alloc, test_mesh, test_mesh_triangle),
    });
    try expect_spots(try drawn(alloc, pdf), 100, &.{
        .{ .what = "the square after the fills", .x = 95, .y_up = 4, .gray = 0 },
        .{ .what = "where the mesh isn't", .x = 50, .y_up = 29, .gray = 255 },
    });
}

test "a mesh pattern's background is painted where its mesh isn't, however small the mesh" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Pattern << /P 5 0 R >> >> >>",
        try test_files.stream(alloc, "", "/Pattern cs /P scn 0 50 10 10 re f"),
        "<< /PatternType 2 /Shading 6 0 R >>",
        try test_files.stream(alloc, test_mesh ++ " /Background [0]", test_mesh_triangle),
    });
    try expect_spots(try drawn(alloc, pdf), 100, &.{
        .{ .what = "the background", .x = 5, .y_up = 54, .gray = 0 },
        .{ .what = "beside the fill", .x = 50, .y_up = 29, .gray = 255 },
    });
}

test "tiling patterns repeat their cells, folded where they overlap, what they leave unpainted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const gray_page = "0.5 g 0 0 100 60 re f ";
    const overlapping = "/Pattern cs /O scn 0 0 50 30 re f ";
    const corner_alone = "/C scn 50 0 50 30 re f ";
    const uncoloured_set_after_its_path = "0 30 50 30 re /Under cs 0.25 /U scn f ";
    const filled_with_corners = "/Pattern cs /N scn 50 30 50 30 re f";
    const content = gray_page ++ overlapping ++ corner_alone ++ uncoloured_set_after_its_path ++
        filled_with_corners;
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
    try expect_spots(pixels, 100, &.{
        .{ .what = "a cell's black over the white below it", .x = 12, .y_up = 12, .gray = 0 },
        .{ .what = "and in a later cell", .x = 27, .y_up = 17, .gray = 0 },
        .{ .what = "a cell's corner", .x = 62, .y_up = 2, .gray = 0 },
        .{ .what = "right of the corner", .x = 67, .y_up = 2, .gray = 128 },
        .{ .what = "above the corner", .x = 62, .y_up = 7, .gray = 128 },
        .{ .what = "an uncoloured cell in the colour set", .x = 2, .y_up = 32, .gray = 64 },
        .{ .what = "beside an uncoloured cell", .x = 7, .y_up = 32, .gray = 128 },
        .{ .what = "a pattern in a pattern's cell", .x = 52, .y_up = 32, .gray = 0 },
        .{ .what = "beside that pattern", .x = 57, .y_up = 32, .gray = 128 },
    });
}

test "a tiling pattern given in place, so of no stream for its cell, paints nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const in_place = "<< /PatternType 1 /PaintType 1 /TilingType 1 /XStep 10 /YStep 10 " ++
        "/BBox [0 0 10 10] >>";
    const resources = "<< /Pattern << /P " ++ in_place ++ " >> >>";
    const page = try drawn_square(alloc, resources, "/Pattern cs /P scn 0 0 40 40 re f", &.{});
    try std.testing.expectEqual(null, page.failed);
    try std.testing.expectEqual(@as(u32, 0), ink(page.pixels));
}

test "an uncoloured tiling pattern in a space that names none for it takes its colour as gray" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cell = try test_files.stream(alloc, "/PatternType 1 /PaintType 2 /TilingType 1 " ++
        "/XStep 10 /YStep 10 /BBox [0 0 10 10]", "0 0 10 10 re f");
    const content = "/Pattern cs 0.25 /P scn 0 0 40 40 re f";
    const page = try drawn_square(alloc, "<< /Pattern << /P 5 0 R >> >>", content, &.{cell});
    try expect_spots(page.pixels, 40, &.{
        .{ .what = "the pattern", .x = 20, .y_up = 20, .gray = 64 },
    });
}

test "a tiling pattern paints every shape painted in it, not only the first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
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
    try expect_spots(pixels, 100, &.{
        .{ .what = "the first square", .x = 20, .y_up = 40, .gray = 0 },
        .{ .what = "the second square", .x = 70, .y_up = 40, .gray = 0 },
        .{ .what = "the first line", .x = 20, .y_up = 55, .gray = 0 },
        .{ .what = "the second line", .x = 80, .y_up = 55, .gray = 0 },
        .{ .what = "a square between the cells", .x = 45, .y_up = 7, .gray = 255 },
        .{ .what = "a square inside a cell, after it", .x = 7, .y_up = 7, .gray = 0 },
    });
}

test "shapes scattered over a page in one pattern are each painted, and nothing between them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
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
        const x: u32 = @intCast(column * 10 + 4);
        const y_up: u32 = @intCast(row * 10 + 4);
        try expect_spots(pixels, 100, &.{
            .{ .what = "a square", .x = x, .y_up = y_up, .gray = 0 },
            .{ .what = "between two squares", .x = x + 3, .y_up = y_up, .gray = 255 },
        });
    };
}

test "shapes scattered over a page in one pattern share tiles, each costing a drawing of its cell" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const lines_a_cell = 200;
    const cell: [lines_a_cell]["0 5 m 100 5 l S ".len]u8 = @splat("0 5 m 100 5 l S ".*);
    const squares_a_side = 8;
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "/Pattern cs /P scn 0 0 4 4 re f ");
    const one = try pattern_work(alloc, content.items, std.mem.sliceAsBytes(&cell));
    for (1..squares_a_side * squares_a_side) |index| {
        const column = index % squares_a_side;
        const row = index / squares_a_side;
        try content.print(alloc, "{d} {d} 4 4 re f ", .{ column * 5, row * 5 });
    }
    const all = try pattern_work(alloc, content.items, std.mem.sliceAsBytes(&cell));
    const tile_for_each = one * squares_a_side * squares_a_side;
    try std.testing.expect(all < tile_for_each / 2);
}

/// The work a page of `content` takes, its pattern `/P` of the content `cell`.
fn pattern_work(alloc: std.mem.Allocator, content: []const u8, cell: []const u8) !u64 {
    const dict = "/PatternType 1 /PaintType 1 /TilingType 1 /XStep 100 /YStep 100 " ++
        "/BBox [0 0 100 100]";
    const page = try drawn_square(alloc, "<< /Pattern << /P 5 0 R >> >>", content, &.{
        try test_files.stream(alloc, dict, cell),
    });
    try std.testing.expect(page.failed == null);
    assert(page.left > 0);
    return page_work_max - page.left;
}

test "a pattern whose box starts inside the page takes a tile of what shows of it alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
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
    try expect_spots(pixels, 100, &.{
        .{ .what = "left of the box", .x = 20, .y_up = 29, .gray = 255 },
        .{ .what = "the cell's square, in the box", .x = 60, .y_up = 29, .gray = 0 },
        .{ .what = "the box past the square", .x = 90, .y_up = 29, .gray = 255 },
    });
}

test "a page of more patterns than its tiles' memory holds paints in every one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const coloured_runs = 2;
    const tile_bytes = 100 * 60 * coloured_runs;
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
        const last = index + 1 == count;
        const cell = if (last) "0 g 0 0 100 100 re f" else "1 g 0 0 100 100 re f";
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
    try expect_spots(pixels, 100, &.{
        .{ .what = "the square before the pattern", .x = 10, .y_up = 59, .gray = 0 },
        .{ .what = "the pattern", .x = 90, .y_up = 59, .gray = 255 },
    });
}

test "a tiling pattern whose cell can't be read stands in as the pattern gray, one after it drawn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const content = "/Pattern cs /Unreadable scn 0 0 50 60 re f /P scn 50 0 50 60 re f";
    const box = "/PatternType 1 /PaintType 1 /TilingType 1 /XStep 10 /YStep 10 " ++
        "/BBox [0 0 10 10]";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Pattern << /Unreadable 5 0 R /P 6 0 R >> >> >>",
        try test_files.stream(alloc, "", content),
        "<< " ++ box ++ " >>",
        try test_files.stream(alloc, box, "0 g 0 0 10 10 re f"),
    });
    const pixels = try drawn(alloc, pdf);
    try expect_spots(pixels, 100, &.{
        .{ .what = "the unreadable one", .x = 25, .y_up = 29, .gray = color_mod.pattern_gray },
        .{ .what = "the one after it", .x = 75, .y_up = 29, .gray = 0 },
    });
}

test "blend modes, a group's alpha and soft masks paint as transparency asks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const gray_page = "0.5 g 0 0 100 60 re f ";
    const multiplied = "q /Mul gs 0.5 g 0 0 20 30 re f Q ";
    const groups_halved = "q /Half gs /Isolated Do /Joined Do Q ";
    const under_a_luminosity_mask = "q /Lum gs 0 g 40 0 20 30 re f Q /Masked Do ";
    const under_an_alpha_mask_then_none = "q /Alp gs 0 g 60 0 20 30 re f " ++
        "/None gs 60 30 20 30 re f Q ";
    const screened = "q /Scr gs 0.5 g 80 0 20 30 re f Q";
    const content = gray_page ++ multiplied ++ groups_halved ++ under_a_luminosity_mask ++
        under_an_alpha_mask_then_none ++ screened;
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
    try expect_spots(pixels, 100, &.{
        .{ .what = "half multiplied by half", .x = 10, .y_up = 15, .gray = 64 },
        .{ .what = "an isolated group's black, halved", .x = 25, .y_up = 15, .gray = 64 },
        .{ .what = "its white over black, halved once", .x = 35, .y_up = 15, .gray = 192 },
        .{ .what = "a joined group's black, halved", .x = 25, .y_up = 45, .gray = 64 },
        .{ .what = "its white over black, halved once", .x = 35, .y_up = 45, .gray = 192 },
        .{ .what = "a luminosity mask's white", .x = 45, .y_up = 15, .gray = 0 },
        .{ .what = "past its box, its backdrop black", .x = 55, .y_up = 15, .gray = 128 },
        .{ .what = "a mask's white in a group", .x = 45, .y_up = 45, .gray = 0 },
        .{ .what = "past its box, its backdrop white", .x = 55, .y_up = 45, .gray = 0 },
        .{ .what = "an alpha mask's paint, halved", .x = 65, .y_up = 15, .gray = 64 },
        .{ .what = "where the alpha mask has none", .x = 75, .y_up = 15, .gray = 128 },
        .{ .what = "once the mask is let go of", .x = 75, .y_up = 45, .gray = 0 },
        .{ .what = "screened, the first mode known", .x = 90, .y_up = 15, .gray = 192 },
        .{ .what = "the page around", .x = 90, .y_up = 45, .gray = 128 },
    });
}

test "what blends on bare paper is laid as itself, as a page is a group of its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const resources = "/Resources << /ExtGState << /Dif << /BM /Difference >> >> >> ";
    const box = "/Subtype /Form /BBox [0 0 40 40] ";
    const blending = "/Dif gs 0 g 0 0 20 40 re f 1 g 0 0 20 20 re f";
    const Case = struct { page_resources: []const u8, content: []const u8, inner_form: []const u8 };
    const named_by_the_page: Case = .{
        .page_resources = resources,
        .content = blending,
        .inner_form = "",
    };
    const named_by_a_form_in_a_form: Case = .{
        .page_resources = "/Resources << /XObject << /In 5 0 R >> >> ",
        .content = "/In Do",
        .inner_form = blending,
    };
    const naming_itself = "/Resources << /XObject << /In 6 0 R /Self 5 0 R >> >>";
    for ([_]Case{ named_by_the_page, named_by_a_form_in_a_form }) |case| {
        const pdf = try test_files.pdf(alloc, &.{
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            try std.mem.concat(alloc, u8, &.{
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 40 40] /Contents 4 0 R ",
                case.page_resources,
                ">>",
            }),
            try test_files.stream(alloc, "", case.content),
            try test_files.stream(alloc, box ++ naming_itself, "/In Do"),
            try test_files.stream(alloc, box ++ resources, case.inner_form),
        });
        try expect_spots(try drawn(alloc, pdf), 100, &.{
            .{ .what = "black on bare paper", .x = 10, .y_up = 30, .gray = 0 },
            .{ .what = "white on that black", .x = 10, .y_up = 10, .gray = 255 },
            .{ .what = "the paper", .x = 30, .y_up = 30, .gray = 255 },
        });
    }
}

test "layers that leave most of the page as it was cost it little of its time" {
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
    try painted.appendSlice(alloc, "0 g 99 99 1 1 re f");
    const isolated_group = "/I true";
    const joined_group = "";
    for ([_][]const u8{ isolated_group, joined_group }) |isolated| {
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
            const last_square = page.pixels[5 * 1000 + 995];
            try std.testing.expect(last_square < 255);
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
    assert(resources.len > 0);
    assert(content.len > 0);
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
    const set_by_a_state = "<< /ExtGState << /G << /Font [" ++ font ++ " 40] >> >> >>";
    const form = "<< /XObject << /X 5 0 R >> >>";
    const Case = struct { resources: []const u8, content: []const u8, object: []const u8 };
    const in_a_group_of_no_kind: Case = .{
        .resources = form,
        .content = "/X Do",
        .object = try test_files.stream(alloc, box ++ states ++ "/Group << /I true >>", black),
    };
    const in_a_group: Case = .{
        .resources = form,
        .content = "/X Do",
        .object = try test_files.stream(
            alloc,
            box ++ states ++ "/Group << /S /Transparency >>",
            black,
        ),
    };
    const in_a_font_given_in_place: Case = .{
        .resources = "<< /Font << /F " ++ font ++ " >> >>",
        .content = "BT /F 40 Tf (H) Tj ET",
        .object = glyph,
    };
    const in_a_font_a_state_sets: Case = .{
        .resources = set_by_a_state,
        .content = "/G gs BT (H) Tj ET",
        .object = glyph,
    };
    for ([_]Case{
        in_a_group_of_no_kind,
        in_a_group,
        in_a_font_given_in_place,
        in_a_font_a_state_sets,
    }) |case| {
        const page = try drawn_square(alloc, case.resources, case.content, &.{case.object});
        try std.testing.expectEqual(null, page.failed);
        try expect_spots(page.pixels, 40, &.{
            .{ .what = "black on bare paper", .x = 20, .y_up = 19, .gray = 0 },
        });
    }
}

test "resources many forms share are looked through once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const forms = 2000;
    const shared_whole = "5 0 R";
    const sharing_its_forms = "<< /XObject 6 0 R >>";
    for ([_][]const u8{ shared_whole, sharing_its_forms }) |resources| {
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
        try expect_spots(page.pixels, 40, &.{
            .{ .what = "the first form", .x = 20, .y_up = 19, .gray = 0 },
        });
        try std.testing.expect(page_work_max - page.left < 10 * forms * walk.turn_work);
    }
}

test "each name of a blend mode's array is paid for, as it's looked for and as it's set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const names = 1000;
    var modes: std.ArrayList(u8) = .empty;
    for (0..names) |_| try modes.appendSlice(alloc, "/None ");
    const array = try std.fmt.allocPrint(alloc, "[{s}/Difference]", .{modes.items});
    const states = "<< /ExtGState << /G << /BM 5 0 R >> >> >>";
    const page = try drawn_square(alloc, states, "/G gs 0 g 0 0 40 40 re f", &.{array});
    try expect_spots(page.pixels, 40, &.{
        .{ .what = "the last mode's black", .x = 20, .y_up = 19, .gray = 0 },
    });
    const names_read = 2 * names;
    try std.testing.expect(page_work_max - page.left > names_read * walk.turn_work);
}

test "a gradient on a layer is charged each of its pixels put" {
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
