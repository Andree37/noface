//! A tiling pattern (ISO 32000-1, 8.7.3.2; an SVG's `pattern`, svg_pattern.zig) as it's
//! painted: its cell drawn once into a tile of the device's pixels, through the walk of
//! whoever paints in it (page.zig, svg.zig), and each pixel a shape paints in it looked
//! up through the pattern's matrix, modulo its steps. The tile
//! lies square to the pattern's space, at the device's pixels along each of its axes, so
//! a turned or slanted pattern is sampled through its inverse, the nearest pixel taken.
//! Where the steps are shorter than the cell's box the cells overlap: the cell is drawn
//! whole and folded into one step's tile, each later cell over the ones before. Where
//! they're longer, the tile holds only the part of the cell the clip lets show, as
//! everything painted in the pattern is inside the clip it's set under. TilingType 2 and
//! 3 are drawn as 1 is: their spacing differs from it by less than a device pixel.
const std = @import("std");
const assert = std.debug.assert;
const Budget = @import("../gfx/work_budget.zig").Budget;
const pdf_document = @import("../pdf/document.zig");
const pdf_object = @import("../pdf/object.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;
const raster = @import("../gfx/raster.zig");
const Page = @import("../gfx/page.zig").Page;
const page_work = @import("page_work.zig");
const Document = pdf_document.Document;
const Dict = pdf_object.Dict;

/// The memory a page's tiles take at most (page_work.zig's share): a pattern whose tile
/// doesn't fit what's left stands in as the pattern gray (color.zig `pattern_gray`).
const tile_bytes_max: u32 = page_work.tile_bytes_max;

/// A pattern's `/PaintType` for an uncoloured one (8.7.3.2, table 75): its cell is a
/// shape, painted in the colour the pattern is set with.
const paint_type_uncoloured = 2;

/// How often a cell is drawn: on white, and a coloured one on black too, so where it
/// paints and the grays it paints there are told apart (`Tile.finish`).
const runs_max = 2;

/// The work a pixel of each of a cell's runs takes made into its shares and grays
/// (`Tile.finish`).
const finished_pixel_work = 20;
/// The work finding a pixel a pattern paints in its tile takes (`Cursor`), and laying it
/// alone when the tile has ink there, as no run of them is one gray.
const found_pixel_work = 62;
const inked_pixel_work = 40;
const byte_full = raster.byte_full;

/// What a gray and how much of a pixel a pattern paints there.
pub const Dab = struct { gray: u8, share: f32 };

/// One of the tile's axes, the pattern space's x or y: the cells repeat along it every
/// `step` units (`/XStep`, `/YStep`, either way); the tile starts `from` units from
/// the box's lower edge and holds `pixels` pixels, `scale` a unit; the cell is drawn
/// in `cell_pixels`, `cell_scale` a unit, more than the tile's where cells overlap and
/// are folded into it.
const Axis = struct {
    step: f32,
    from: f32,
    scale: f32,
    pixels: u32,
    cell_scale: f32,
    cell_pixels: u32,

    /// The axis of a box `extent` long, cells `step` apart, the device's `scale` pixels
    /// a unit, of which `seen` may show (from the box's lower edge, unwrapped): nothing
    /// when none of it shows, too large when its pixels pass `pixels_most`.
    fn of(extent: f64, step: f64, scale: f64, seen: [2]f64, pixels_most: u32) Planned(Axis) {
        assert(extent > 0);
        assert(step > 0);
        // Cells a pixel or more apart are drawn a whole number of pixels a step, so they
        // meet on pixels' edges; closer, a step is folded into one pixel, the cell drawn
        // at the device's scale
        const per_step = @round(step * scale);
        const tile_scale = @max(per_step, 1) / step;
        const cell_scale = if (per_step >= 1) tile_scale else scale;
        var from: f64 = 0;
        var to: f64 = extent;
        // Cells apart: what of one shows, the rest of it never drawn
        if (step >= extent and per_step >= 1 and seen[1] - seen[0] < step) {
            const low = seen[0] - @floor(seen[0] / step) * step;
            const high = low + (seen[1] - seen[0]);
            // Less than a step is seen, so of two cells at most: the one `low` falls in,
            // from there on, and the next, from its start. Of both, all between
            const first_seen = low < extent;
            const next_seen = high > step;
            from = if (next_seen) 0 else @floor(low * tile_scale) / tile_scale;
            to = @min(if (first_seen) high else high - step, extent);
        }
        if (!(from < to)) return .nothing;
        const pixels = @max(1, @ceil(@min(step, to - from) * tile_scale));
        const cell_pixels = @max(pixels, @ceil((to - from) * cell_scale));
        if (!(cell_pixels <= pixels_most)) return .too_large;
        const axis: Axis = .{
            .step = @floatCast(step),
            .from = @floatCast(from),
            .scale = @floatCast(tile_scale),
            .pixels = @intFromFloat(pixels),
            .cell_scale = @floatCast(cell_scale),
            .cell_pixels = @intFromFloat(cell_pixels),
        };
        // Placed so small or large its scales leave a 32-bit float's range: none of it
        const scales_held = axis.scale > 0 and axis.cell_scale > 0 and axis.step > 0;
        if (!(scales_held and std.math.isFinite(axis.scale * axis.cell_scale))) return .nothing;
        assert(axis.pixels >= 1);
        assert(axis.pixels <= axis.cell_pixels);
        return .{ .planned = axis };
    }

    /// Where `at` units from the box's lower edge falls within a step, the cells
    /// repeated along the axis every step: at once for a place a step or less outside,
    /// as a row's next pixel is.
    inline fn in_step(axis: Axis, at: f32) f32 {
        assert(axis.step > 0);
        const step = axis.step;
        const near = if (at < 0) at + step else if (at >= step) at - step else at;
        const within = if (near >= 0 and near < step) near else at - @floor(at / step) * step;
        // Rounding may land on the step's end, or just before its start: its start
        const placed = if (within >= 0 and within < step) within else 0;
        assert(placed >= 0);
        assert(placed < step);
        return placed;
    }

    /// `within` a step moved on `by`, itself within a step (`in_step`): wrapped at the
    /// step's end once at most, as a row's next pixel is.
    inline fn moved(axis: Axis, within: f32, by: f32) f32 {
        const on = within + by;
        const wrapped = if (on >= axis.step) on - axis.step else on;
        // Rounding may land on the step's end: its start, the same place
        return if (wrapped < axis.step) wrapped else 0;
    }

    /// The tile's pixel at `within` units into a step (`in_step`): null where the tile
    /// holds nothing of the cell there.
    inline fn pixel_in_step(axis: Axis, within: f32) ?u32 {
        assert(axis.pixels >= 1);
        assert(!(within >= axis.step));
        const pixel = (within - axis.from) * axis.scale;
        if (!(pixel >= 0 and pixel < @as(f32, @floatFromInt(axis.pixels)))) return null;
        return @min(axis.pixels - 1, @as(u32, @intFromFloat(pixel)));
    }

    /// The tile's pixel the cell's pixel `pixel` is folded into: the same place, a
    /// whole number of steps away.
    fn folded(axis: Axis, pixel: u32) ?u32 {
        assert(pixel < axis.cell_pixels);
        const at = axis.from + (@as(f32, @floatFromInt(pixel)) + 0.5) / axis.cell_scale;
        return axis.pixel_in_step(axis.in_step(at));
    }

    /// Whether the tile holds the cells cut as `axis` does: the same pixels, and as
    /// much of the cell as it holds or more.
    fn holds(axis: Axis, wanted: Axis) bool {
        assert(axis.scale == wanted.scale);
        const end = axis.from + @as(f32, @floatFromInt(axis.pixels)) / axis.scale;
        const wanted_end = wanted.from + @as(f32, @floatFromInt(wanted.pixels)) / wanted.scale;
        return axis.step == wanted.step and axis.from <= wanted.from and end >= wanted_end;
    }
};

/// A tiling pattern set as a colour: pattern `ref`, its dictionary `dict`, placed by
/// `to_device`, an uncoloured one painted in `gray`. No tile is made as it's set, only
/// as it's painted, when what it paints is known, so a pattern set and never painted
/// takes none of the page's memory for tiles (page.zig `ink_ready`).
pub const Asked = struct {
    ref: pdf_object.Ref,
    dict: Dict,
    to_device: Matrix,
    gray: u8,
};

/// A tiling pattern as the graphics state keeps it: the pattern `asked` for, never a
/// tile, as each operator painting in it reaches pixels of its own; and what the
/// operator being painted paints it in, made ready for that operator's reach
/// (page.zig `ink_ready`), nothing before any is.
pub const Set = struct {
    asked: Asked,
    ready: Ready = .nothing,
};

/// What a tiling pattern paints in for one operator: a tile that holds what it
/// reaches, the pattern gray where its tile doesn't fit the page's memory, or nothing
/// where none of it shows.
pub const Ready = union(enum) { tiled: Tiled, gray: u8, nothing };

/// A pattern's cell as its tile is planned from: its box, its lower corner and how far
/// it goes from there, how far apart the cells lie, all in the pattern's space, and
/// whether it paints colours of its own.
pub const Cell = struct {
    low: [2]f64,
    extent: [2]f64,
    step: [2]f64,
    coloured: bool,

    /// The cell a PDF's pattern dictionary gives (8.7.3.2, table 75): null for one whose
    /// box or steps can't be read, or draw nothing.
    // Assertions: it reads the file's own dictionary, which may hold anything.
    pub fn read(doc: *Document, dict: Dict) pdf_document.Error!?Cell {
        const box = try numbers(doc, dict.get("BBox"), 4) orelse return null;
        const step_x = @abs(try number(doc, dict.get("XStep")) orelse return null);
        const step_y = @abs(try number(doc, dict.get("YStep")) orelse return null);
        const kind = try number(doc, dict.get("PaintType")) orelse 1;
        const extent = [2]f64{ @abs(box[2] - box[0]), @abs(box[3] - box[1]) };
        if (!(extent[0] > 0 and extent[1] > 0 and step_x > 0 and step_y > 0)) return null;
        return .{
            .low = .{ @min(box[0], box[2]), @min(box[1], box[3]) },
            .extent = extent,
            .step = .{ step_x, step_y },
            .coloured = kind != paint_type_uncoloured,
        };
    }
};

/// What planning gives: the plan, or nothing to draw, or too large to.
fn Planned(comptime Plan_: type) type {
    return union(enum) { planned: Plan_, nothing, too_large };
}

/// How a pattern's tile is made and looked up: which pattern, its space to the device,
/// whether it's coloured, its box's lower corner, and its two axes.
pub const Plan = struct {
    pattern: u32,
    to_device: Matrix,
    /// The device's pixels to the pattern's space, from the box's lower corner.
    to_cell: Matrix,
    coloured: bool,
    /// The box's lower corner, in the pattern's space.
    low: [2]f32,
    x: Axis,
    y: Axis,
    /// The device pixels it was planned to hold (`of`'s `seen`).
    seen: raster.Box,

    /// Pattern `pattern`, its cell `cell`, placed by `to_device`, which already holds
    /// the pattern's own matrix, as seen through the device pixels of `seen`: nothing
    /// for a placing that squashes it flat; too large for a tile past `tile_bytes_max`.
    pub fn of(
        pattern: u32,
        cell: *const Cell,
        to_device: Matrix,
        seen: raster.Box,
    ) Planned(Plan) {
        const bytes_most = tile_bytes_max;
        assert(cell.extent[0] > 0);
        assert(cell.extent[1] > 0);
        const from_device = to_device.inverted() orelse return .nothing;
        const low_x, const low_y = cell.low;
        const shift: Matrix = .{ .e = @floatCast(-low_x), .f = @floatCast(-low_y) };
        const to_cell = from_device.then(shift);
        const seen_x, const seen_y = seen_range(to_cell, seen);
        // Pixels a unit along each of the pattern's axes, as the device lays them
        const scale_x = std.math.hypot(@as(f64, to_device.a), @as(f64, to_device.b));
        const scale_y = std.math.hypot(@as(f64, to_device.c), @as(f64, to_device.d));
        // Each axis no longer than the memory, so the tile's size is worked out unbroken
        const x = switch (Axis.of(cell.extent[0], cell.step[0], scale_x, seen_x, bytes_most)) {
            .planned => |axis| axis,
            .nothing => return .nothing,
            .too_large => return .too_large,
        };
        const y = switch (Axis.of(cell.extent[1], cell.step[1], scale_y, seen_y, bytes_most)) {
            .planned => |axis| axis,
            .nothing => return .nothing,
            .too_large => return .too_large,
        };
        const plan: Plan = .{
            .pattern = pattern,
            .to_device = to_device,
            .to_cell = to_cell,
            .coloured = cell.coloured,
            .low = .{ @floatCast(low_x), @floatCast(low_y) },
            .x = x,
            .y = y,
            .seen = seen,
        };
        if (!(plan.bytes() <= bytes_most)) return .too_large;
        return .{ .planned = plan };
    }

    /// The memory its tile takes: a page a run for its cell, and the tile's grays and
    /// shares beside them where the cells overlap.
    pub fn bytes(plan: Plan) u64 {
        assert(plan.x.pixels <= plan.x.cell_pixels);
        assert(plan.y.pixels <= plan.y.cell_pixels);
        const planes: u64 = plan.run_count();
        const cell = @as(u64, plan.x.cell_pixels) * plan.y.cell_pixels * planes;
        const tile = @as(u64, plan.x.pixels) * plan.y.pixels * planes;
        return if (plan.folds()) cell + tile else cell;
    }

    /// How many runs its cell is drawn in: on white, and a coloured one's on black too.
    pub fn run_count(plan: Plan) u32 {
        const count: u32 = if (plan.coloured) runs_max else 1;
        assert(count >= 1);
        return count;
    }

    /// Whether the cells overlap, so the cell is folded into a tile smaller than it.
    fn folds(plan: Plan) bool {
        return plan.x.pixels < plan.x.cell_pixels or plan.y.pixels < plan.y.cell_pixels;
    }

    /// The cell's space to the pixels it's drawn in: the part of its box the tile
    /// holds, top row first, as a device's.
    pub fn cell_matrix(plan: Plan) Matrix {
        const x = plan.x;
        const y = plan.y;
        const top: f32 = @floatFromInt(y.cell_pixels);
        const matrix: Matrix = .{
            .a = x.cell_scale,
            .d = -y.cell_scale,
            .e = -(plan.low[0] + x.from) * x.cell_scale,
            .f = top + (plan.low[1] + y.from) * y.cell_scale,
        };
        assert(matrix.a > 0);
        assert(matrix.d < 0);
        return matrix;
    }

    /// Whether a tile made by `plan` serves `wanted` too: the same pattern placed alike,
    /// as much of it held.
    pub fn serves(plan: Plan, wanted: Plan) bool {
        assert(plan.pattern == wanted.pattern);
        const same_place = std.meta.eql(plan.to_device, wanted.to_device);
        return same_place and plan.x.holds(wanted.x) and plan.y.holds(wanted.y);
    }
};

/// The device pixels a pattern's tile grown from its `last` is planned to hold, for an
/// operator reaching `seen`: both, twice as wide and high, inside the page `width` by
/// `height`. So each tile grown for a pattern placed alike holds at least twice the
/// last's sides, or the page's.
pub fn grown_reach(last: raster.Box, seen: raster.Box, width: u32, height: u32) raster.Box {
    assert(last.x0 <= last.x1);
    assert(seen.x0 <= seen.x1);
    const joined: raster.Box = .{
        .x0 = @min(last.x0, seen.x0),
        .y0 = @min(last.y0, seen.y0),
        .x1 = @max(last.x1, seen.x1),
        .y1 = @max(last.y1, seen.y1),
    };
    const half_x = @max(1, (joined.x1 - joined.x0) / 2);
    const half_y = @max(1, (joined.y1 - joined.y0) / 2);
    const grown: raster.Box = .{
        .x0 = @min(joined.x0 -| half_x, width),
        .y0 = @min(joined.y0 -| half_y, height),
        .x1 = @min(joined.x1 +| half_x, width),
        .y1 = @min(joined.y1 +| half_y, height),
    };
    assert(grown.x0 <= grown.x1);
    assert(grown.y0 <= grown.y1);
    return grown;
}

/// The range of the box's space, from its lower corner, the device pixels of `seen`
/// reach through `to_cell`, along each axis.
fn seen_range(to_cell: Matrix, seen: raster.Box) [2][2]f64 {
    assert(seen.x0 <= seen.x1);
    assert(seen.y0 <= seen.y1);
    const bounds = to_cell.bounds(.{
        .x0 = @floatFromInt(seen.x0),
        .y0 = @floatFromInt(seen.y0),
        .x1 = @floatFromInt(seen.x1),
        .y1 = @floatFromInt(seen.y1),
    });
    return .{ .{ bounds.x0, bounds.x1 }, .{ bounds.y0, bounds.y1 } };
}

/// A pattern's tile: each pixel's share of it the cell covers, and for a coloured cell
/// the gray it paints there, top row first; made in the pages its cell's runs are
/// drawn into, or apart from them where the cells overlap and are folded.
pub const Tile = struct {
    plan: Plan,
    /// How much of each pixel the cell covers, 0 none to 255 whole.
    shares: []u8,
    /// Each pixel's gray where the cell paints it: a coloured cell's; empty for an
    /// uncoloured one, painted in the colour it's set with.
    grays: []u8,
    /// The pages its cell is drawn into, one a run, each the cell's pixels: on white,
    /// and a coloured cell's on black.
    runs: [runs_max][]u8,
    /// Whether its runs are drawn and its shares and grays worked out from them: until
    /// then it paints nothing, as a pattern drawn inside its own cell does.
    made: bool = false,
    /// How many of its pixels have ink, once it's made.
    inked: u32 = 0,
    /// The memory its planes lie in, as much as the tile it was first taken for needed.
    block: []u8,
    /// The operator it was last found or made for (`Tiles.operator`).
    used: u32,
    /// The next tile of the same pattern, placed otherwise (`Tiles`).
    next: ?*Tile = null,

    /// A tile for `plan`, first used by `operator`, its planes in `memory`, which holds
    /// them: its runs' pages, and its own planes when the cells are folded into it.
    fn init(memory: []u8, plan: Plan, operator: u32) Tile {
        assert(memory.len >= plan.bytes());
        const cell_size = plan.x.cell_pixels * plan.y.cell_pixels;
        const tile_size = plan.x.pixels * plan.y.pixels;
        var tile: Tile = .{
            .plan = plan,
            .shares = &.{},
            .grays = &.{},
            .runs = @splat(&.{}),
            .block = memory,
            .used = operator,
        };
        var block = memory;
        for (tile.runs[0..plan.run_count()]) |*run| {
            run.* = block[0..cell_size];
            block = block[cell_size..];
        }
        // Folded: planes of the tile's own, nothing covered until the cells are
        if (plan.folds()) {
            tile.shares = block[0..tile_size];
            @memset(tile.shares, 0);
            if (plan.coloured) tile.grays = block[tile_size..][0..tile_size];
        } else {
            tile.shares = tile.runs[0];
            tile.grays = tile.runs[1];
        }
        assert(tile.shares.len == tile_size);
        assert(tile.grays.len == if (plan.coloured) tile_size else 0);
        return tile;
    }

    /// The page run `run` draws the cell into, painted its ground: white, then black.
    pub fn run_page(tile: *Tile, run: u32) Page {
        assert(run < tile.plan.run_count());
        const plan = tile.plan;
        const page: Page = .{
            .buf = tile.runs[run],
            .width = plan.x.cell_pixels,
            .height = plan.y.cell_pixels,
            .stride = plan.x.cell_pixels,
        };
        @memset(page.buf, if (run == 0) byte_full else 0);
        assert(page.holds_rows());
        return page;
    }

    /// Its shares and grays from its runs: each pixel's share what turned it from white
    /// and from black alike, its gray what the black showed of it; folded into the
    /// tile where the cells overlap. Charged to `budget`: past it, never made.
    pub fn finish(tile: *Tile, budget: *Budget) void {
        assert(!tile.made);
        const coloured = tile.plan.coloured;
        const cell_size: u64 = tile.runs[0].len;
        const finishing = cell_size * tile.plan.run_count() * finished_pixel_work;
        if (!budget.spend(finishing)) return; // The page's time spent
        // In place: the white run's page becomes the shares, the black run's the grays
        for (tile.runs[0], 0..) |*share, index| {
            const on_white: f32 = @floatFromInt(share.*);
            const on_black: f32 = if (coloured) @floatFromInt(tile.runs[1][index]) else 0;
            const covered = raster.least(raster.most(1 - (on_white - on_black) / byte_full, 0), 1);
            share.* = @intCast(raster.round_whole(covered * byte_full));
            if (!coloured) continue;
            const gray = if (covered > 0) raster.least(on_black / covered, byte_full) else 0;
            tile.runs[1][index] = @intCast(raster.round_whole(gray));
        }
        if (tile.plan.folds()) tile.fold();
        for (tile.shares) |share| tile.inked += @intFromBool(share > 0);
        tile.made = true;
        assert(tile.shares.len == tile.plan.x.pixels * tile.plan.y.pixels);
        assert(tile.inked <= tile.shares.len);
    }

    /// The work each pixel a shape paints in the tile takes past its own: found, and laid
    /// for as many as have ink, as the tile over and over holds them.
    pub fn pixel_work(tile: *const Tile) u32 {
        const pixels = tile.shares.len;
        assert(pixels > 0);
        assert(tile.inked <= pixels);
        const laid = @as(u64, inked_pixel_work) * tile.inked / pixels;
        return found_pixel_work + @as(u32, @intCast(laid));
    }

    /// The cell, its shares and grays worked out, folded into the tile: each of its
    /// pixels put over the tile's where its place falls a whole number of steps away,
    /// in the order the cells are painted, row by row of cells from the bottom, each
    /// row from the left, so a later cell's paint lies over an earlier one's.
    fn fold(tile: *Tile) void {
        const plan = tile.plan;
        assert(plan.folds());
        assert(tile.shares.ptr != tile.runs[0].ptr);
        const width = plan.x.cell_pixels;
        const height = plan.y.cell_pixels;
        // The cell's top rows lie in the cells furthest up, its right columns in those
        // furthest right: painted first, so its rows from the top, each from the right
        for (0..height) |row_index| {
            const row: u32 = @intCast(row_index);
            const tile_up = plan.y.folded(height - 1 - row) orelse continue;
            const tile_row = plan.y.pixels - 1 - tile_up;
            for (0..width) |back| {
                const column: u32 = width - 1 - @as(u32, @intCast(back));
                const tile_column = plan.x.folded(column) orelse continue;
                tile.put_over(tile_row * plan.x.pixels + tile_column, row * width + column);
            }
        }
    }

    /// The cell's pixel `from` put over the tile's pixel `to`, its share covering it.
    fn put_over(tile: *Tile, to: u32, from: u32) void {
        assert(to < tile.shares.len);
        assert(from < tile.runs[0].len);
        const share: f32 = @as(f32, @floatFromInt(tile.runs[0][from])) / byte_full;
        if (!(share > 0)) return;
        const below: f32 = @as(f32, @floatFromInt(tile.shares[to])) / byte_full;
        const covered = share + below * (1 - share);
        tile.shares[to] = @intCast(raster.round_whole(covered * byte_full));
        if (!tile.plan.coloured) return;
        const gray: f32 = @floatFromInt(tile.runs[1][from]);
        const gray_below: f32 = @floatFromInt(tile.grays[to]);
        const mixed = (gray * share + gray_below * below * (1 - share)) / covered;
        tile.grays[to] = @intCast(raster.round_whole(raster.least(mixed, byte_full)));
    }

    /// The tile's pixel at `within` units into a step along each axis (`Axis.in_step`):
    /// null where the cells leave it.
    inline fn pixel_at(tile: *const Tile, within: [2]f32) ?u32 {
        const plan = &tile.plan;
        const column = plan.x.pixel_in_step(within[0]) orelse return null;
        const up = plan.y.pixel_in_step(within[1]) orelse return null;
        assert(column < plan.x.pixels);
        const index = (plan.y.pixels - 1 - up) * plan.x.pixels + column;
        assert(index < tile.shares.len);
        return index;
    }
};

/// A tiling pattern as a painter's ink: its tile, and the gray an uncoloured one is
/// painted in, null for a coloured one's own.
pub const Tiled = struct {
    tile: *const Tile,
    gray: ?u8,

    /// The gray and share the pattern paints at device pixel `x`, `y`: none where its
    /// cells leave the pixel, or before its tile is made.
    pub fn dab(tiled: *const Tiled, x: u32, y: u32) ?Dab {
        var cursor = tiled.row(x, y);
        return cursor.next();
    }

    /// A cursor along row `y` from pixel `x`, each pixel's dab found in turn.
    pub fn row(tiled: *const Tiled, x: u32, y: u32) Cursor {
        const plan = &tiled.tile.plan;
        if (tiled.gray == null) assert(plan.coloured);
        const centre_x = @as(f32, @floatFromInt(x)) + 0.5;
        const at = plan.to_cell.apply(centre_x, @as(f32, @floatFromInt(y)) + 0.5);
        // A pixel's way taken within a step, so each move wraps once at most
        const cursor: Cursor = .{
            .tiled = tiled,
            .within = .{ plan.x.in_step(at[0]), plan.y.in_step(at[1]) },
            .across = .{ plan.x.in_step(plan.to_cell.a), plan.y.in_step(plan.to_cell.b) },
        };
        assert(cursor.within[0] < plan.x.step);
        return cursor;
    }
};

/// The pixels of a row a pattern paints, found one after another: where each falls in
/// a step along each axis moved on by a pixel's way through the pattern's matrix, so
/// each is found by an add and a compare, not a division.
const Cursor = struct {
    tiled: *const Tiled,
    /// Where the next pixel's centre falls within a step along each axis.
    within: [2]f32,
    /// How far a pixel to the right moves it, along each axis, within a step.
    across: [2]f32,

    /// The gray and share the pattern paints at the next pixel, as `Tiled.dab` gives
    /// them; the cursor moved on to the pixel after it.
    pub inline fn next(cursor: *Cursor) ?Dab {
        const tile = cursor.tiled.tile;
        const plan = &tile.plan;
        const here = cursor.within;
        cursor.within = .{
            plan.x.moved(here[0], cursor.across[0]),
            plan.y.moved(here[1], cursor.across[1]),
        };
        if (!tile.made) return null;
        const index = tile.pixel_at(here) orelse return null;
        const share = tile.shares[index];
        if (share == 0) return null;
        const gray = cursor.tiled.gray orelse tile.grays[index];
        assert(cursor.within[0] < plan.x.step);
        assert(cursor.within[1] < plan.y.step);
        return .{ .gray = gray, .share = @as(f32, @floatFromInt(share)) / byte_full };
    }
};

/// The tiles a page has made, by pattern: each the head of its pattern's tiles, the
/// pattern placed otherwise or more of it seen in each.
pub const Tiles = struct {
    heads: std.AutoHashMapUnmanaged(u32, *Tile) = .empty,
    /// How many tiles it holds, all patterns'.
    count: u32 = 0,
    /// The memory its tiles may still take (`tile_bytes_max`).
    bytes_left: u64 = tile_bytes_max,
    /// The operator of the page's own content painting now, counted from its first: the
    /// tiles found or made for it, and for the operators of the cells it draws, are in
    /// use, those still being drawn among them; any other may give its memory up
    /// (`given_up`), one never made as its page's time ran out as much as any.
    operator: u32 = 0,

    /// The tile made for `plan`'s pattern that serves it, if any, in use from now on.
    pub fn find(tiles: *const Tiles, plan: Plan) ?*Tile {
        assert(tiles.bytes_left <= tile_bytes_max);
        assert(tiles.heads.count() <= tiles.count);
        var at = tiles.heads.get(plan.pattern);
        // Each tile of the pattern once: its list holds no more than all the tiles
        for (0..tiles.count + 1) |_| {
            const tile = at orelse return null;
            if (tile.plan.serves(plan)) {
                tile.used = tiles.operator;
                return tile;
            }
            at = tile.next;
        } else unreachable; // A list ends: each tile is put at a head once
    }

    /// The tiles made for `plan`'s pattern placed as `plan` places it, however much of
    /// it each holds: the last made, and the memory they take together. Null for none.
    pub fn placed(tiles: *const Tiles, plan: Plan) ?Placed {
        assert(tiles.heads.count() <= tiles.count);
        var found: ?Placed = null;
        var at = tiles.heads.get(plan.pattern);
        // Each tile of the pattern once, the last made first: its list holds no more
        // than all the tiles
        for (0..tiles.count + 1) |_| {
            const tile = at orelse break;
            if (std.meta.eql(tile.plan.to_device, plan.to_device)) {
                if (found) |*so_far| {
                    so_far.bytes += tile.plan.bytes();
                } else found = .{ .last = tile, .bytes = tile.plan.bytes() };
            }
            at = tile.next;
        } else unreachable; // A list ends: each tile is put at a head once
        if (found) |so_far| assert(so_far.bytes >= so_far.last.plan.bytes());
        return found;
    }

    /// What `placed` finds.
    pub const Placed = struct { last: *const Tile, bytes: u64 };

    /// A tile for `plan`, made in `work` and kept, its memory taken from what's left, or
    /// from a tile no longer in use; null when neither holds it. So any number of
    /// patterns painted in turn, their tiles no larger than those before, are all drawn;
    /// one larger than every tile given up isn't, as their blocks are never joined.
    pub fn make(tiles: *Tiles, work: std.mem.Allocator, plan: Plan) error{OutOfMemory}!?*Tile {
        const size = plan.bytes();
        assert(size > 0);
        try tiles.heads.ensureUnusedCapacity(work, 1);
        const tile = if (size <= tiles.bytes_left) fresh: {
            const tile = try work.create(Tile);
            const block = try work.alloc(u8, @intCast(size));
            tiles.bytes_left -= size;
            tiles.count += 1;
            tile.* = .init(block, plan, tiles.operator);
            break :fresh tile;
        } else reused: {
            const tile = tiles.given_up(size) orelse return null;
            tile.* = .init(tile.block, plan, tiles.operator);
            break :reused tile;
        };
        const head = tiles.heads.getOrPutAssumeCapacity(plan.pattern);
        tile.next = if (head.found_existing) head.value_ptr.* else null;
        head.value_ptr.* = tile;
        assert(tiles.heads.get(plan.pattern).? == tile);
        return tile;
    }

    /// The tile of the least memory that holds `size` bytes of those not in use, the
    /// longest unused of those alike, taken out of its pattern's list: null for none.
    fn given_up(tiles: *Tiles, size: u64) ?*Tile {
        assert(size > tiles.bytes_left);
        var best: ?*Tile = null;
        var lists = tiles.heads.valueIterator();
        while (lists.next()) |head| {
            var at: ?*Tile = head.*;
            while (at) |tile| : (at = tile.next) { // A list ends, as in `find`
                if (tile.used == tiles.operator) continue;
                if (tile.block.len < size) continue;
                const so_far = best orelse {
                    best = tile;
                    continue;
                };
                if (tile.block.len > so_far.block.len) continue;
                const older = tile.used < so_far.used;
                if (tile.block.len < so_far.block.len or older) best = tile;
            }
        }
        const found = best orelse return null;
        tiles.take_out(found);
        return found;
    }

    /// `tile` out of its pattern's list, and the pattern with its last.
    fn take_out(tiles: *Tiles, tile: *Tile) void {
        const pattern = tile.plan.pattern;
        const head = tiles.heads.getPtr(pattern).?;
        if (head.* == tile) {
            if (tile.next) |next| head.* = next else assert(tiles.heads.remove(pattern));
            return;
        }
        var before = head.*;
        for (0..tiles.count) |_| {
            if (before.next == tile) break;
            before = before.next.?; // It's in the list, as every tile kept is
        } else unreachable;
        before.next = tile.next;
    }
};

/// A number the dictionary gives, null for none or one not finite.
fn number(doc: *Document, given: ?pdf_object.Object) pdf_document.Error!?f64 {
    const value = try doc.deref(given orelse return null);
    const read = value.number() orelse return null;
    return if (std.math.isFinite(read)) read else null;
}

/// The `count` numbers an array the dictionary gives holds, null for anything else.
// Assertions: it reads the file's own object, which may hold anything.
fn numbers(
    doc: *Document,
    given: ?pdf_object.Object,
    comptime count: u32,
) pdf_document.Error!?[count]f64 {
    const value = try doc.deref(given orelse return null);
    if (value != .array or value.array.len != count) return null;
    var read: [count]f64 = undefined;
    for (value.array, &read) |item, *out| out.* = try number(doc, item) orelse return null;
    return read;
}
