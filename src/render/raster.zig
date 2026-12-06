//! Polygons turned into coverage, antialiased exactly: each edge adds the signed area it
//! sweeps across each pixel to an accumulation buffer, and a running sum along each row
//! gives every pixel's winding, read by the nonzero or the even-odd rule (ISO 32000-1,
//! 8.5.3.3). The same buffer fills a page's shapes, its glyphs at any transform and its
//! clipping masks; rows are cleared as they're read, so it's ready again after.
//!
//! A shape is its edges, worked out once (`Shape`, which path.zig flattens fills,
//! strokes and dashes into) and kept in the page's memory, those above or below it
//! left out. The buffer holds a band of rows, not a page's: a shape is drawn band by
//! band down the rows it reaches (`Raster.draw`), as a row's coverage comes from that
//! row's cells alone. Each edge is stepped down from where it starts, and each band
//! carries on from where the band above left it, so each row gets the very numbers a
//! buffer of the whole page would: the pixels are the same. Most shapes (a letter, a
//! line of a table, a word's underline) fit in one band.
//!
//! A page's drawing does at most `page_work_max` pieces of work (`Budget`), what its
//! time on the device allows: each cell an edge steps through, each pixel a shape's
//! rows and columns reach. Past it, the rest of the page is passed over. One shape
//! holds at most `shape_edges_max` edges in the rows it's made for: past it, it's made
//! again in fewer rows at a time. So a page of millions of dashes, or of millions of
//! shapes each as large as the page, is drawn in bounded time and memory.
//!
//! Only the rows and columns edges reached are read: a glyph costs its own size, not
//! the page's width. Within them only the chunks of cells an edge added to are read:
//! a stroked frame costs its border, not the empty page inside it, and a filled
//! shape's inside is painted without its cells being read. Between shapes every cell
//! is nothing, whatever width it was last set to, so one buffer, made for the widest
//! drawn, serves every draw after.
//!
//! The Kindle's ARMv7 has no instruction for a float's floor, ceiling or rounding, nor
//! for `@min` and `@max` (their rule for a NaN), so each is a call into the C library:
//! per pixel and per edge piece here, each is done with a conversion and compares
//! instead, giving the very same numbers.
const std = @import("std");
const assert = std.debug.assert;
const device = @import("../model/device.zig");

pub const Rule = enum { nonzero, even_odd };

/// A point in device pixels, y down.
pub const Point = struct { x: f32, y: f32 };

/// Pixels from the first to one past the last column and row.
pub const Box = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// From here up every f32 is a whole even number: 24 bits of significand.
const whole_from: f32 = 1 << (std.math.floatMantissaBits(f32) + 1);

/// The cells one mark stands for: as many as a cache line holds, so a chunk passed
/// over is about a line never read.
const chunk_cells: u32 = std.atomic.cache_line / @sizeOf(f32);
/// The marks one word of them holds.
const word_marks: u32 = @bitSizeOf(u64);
/// The cells a row has past its width: an edge's last cell may fall past the right
/// edge by up to two.
const row_past: u32 = 2;

/// The least coverage drawn. Whatever it's drawn into keeps it in a byte (a page's
/// gray, a clip's mask, a letter's bitmap), rounded to the nearest of 255 steps, so
/// less than half a step shows nowhere. Edges that cancel leave that much behind in a
/// sum's rounding, as across a stroked frame's empty inside, which would otherwise be
/// blended pixel by pixel for nothing. Half of a 256th, a little under half of a
/// 255th, so a product's own rounding can't carry it to a step.
pub const coverage_least: f32 = 0.5 / @as(f32, std.math.maxInt(u8) + 1);

/// The most work one page's drawing may do: how long a page may take on the device
/// (`device.page_draw_ms_max`) at the work it does in a millisecond, measured on it
/// (`device.draw_work_per_ms`). Each cell an edge steps through and each pixel a shape
/// may cover is a piece (`Budget`): past it, the rest of the page is passed over.
pub const page_work_max: u64 =
    @as(u64, device.page_draw_ms_max(device.target)) * device.draw_work_per_ms(device.target);
/// The work making an edge takes before any of its rows, as much as blending a dozen
/// or so pixels, measured: so a pattern of millions of dashes, each a few edges, is
/// work as much as it takes time.
const edge_work_made = 16;
/// The work looking at an edge that adds nothing, lying flat or outside the rows a
/// shape is made for: a piece, so a path of millions of edges past the page is work too,
/// while a shape made again row window by row window pays mostly for what each holds.
const edge_work_passed = 1;
/// The work stepping an edge down a row takes, three times a pixel's blending, measured.
const row_work = 3;
/// The memory one shape's edges may take: a quarter of the page's work memory
/// (`page.work_bytes`), the rest left for its content, fonts and pictures.
pub const shape_edges_bytes: u32 = page_work_bytes / 4;
/// The memory one page's drawing is given (setup.zig's `pages` region, which checks it
/// holds this): its content unpacked, its fonts and pictures, its shapes' edges.
pub const page_work_bytes: u32 = 32 << 20;
/// The most edges one shape holds in the rows it's made for: past it, it's made again
/// in fewer rows at a time (`Shape.window`), so a map's coastline of a million edges is
/// drawn whole, band by band, in bounded memory.
pub const shape_edges_max: u32 = shape_edges_bytes / @sizeOf(Edge);

comptime {
    assert(chunk_cells > 0);
    assert(std.math.isPowerOfTwo(chunk_cells)); // A chunk's place is a shift away
    assert(word_marks == 1 << @bitSizeOf(u6)); // A mark's place in its word is a u6
    assert(coverage_least * std.math.maxInt(u8) < 0.5);
    // A page's work holds a few screens of the largest device's pixels at least, so a
    // page with a background, a picture and its text over them is drawn whole
    assert(page_work_max >= 4 * @as(u64, device_pixels_most));
    // The largest shape a page holds is a fraction of what the page may do
    assert(shape_edges_max <= page_work_max);
    assert(@as(u64, shape_edges_max) * @sizeOf(Edge) <= shape_edges_bytes);
}

/// The most pixels any device's screen has: what one page's drawing covers at most.
pub const device_pixels_most: u32 = pixels: {
    var largest: u32 = 0;
    for (std.enums.values(device.Model)) |model| {
        const screen = device.screen(model);
        largest = @max(largest, screen.width_px * screen.height_px);
    }
    break :pixels largest;
};

/// What drawing one page may still do, in pieces of work (`page_work_max`): a piece is
/// a cell an edge steps through, a pixel a shape's rows and columns reach, a step along
/// a dash pattern, a sample of a picture. Once something asks more than is left, the
/// page's time is spent: nothing more is drawn.
pub const Budget = struct {
    left: u64 = page_work_max,

    /// Whether `cost` more pieces fit, taken when they do; when they don't, none are
    /// left for anything after.
    pub fn spend(budget: *Budget, cost: u64) bool {
        assert(budget.left <= page_work_max);
        if (cost > budget.left) {
            budget.left = 0;
            return false;
        }
        budget.left -= cost;
        assert(budget.left < page_work_max or cost == 0);
        return true;
    }
};

/// One edge of a shape as the raster steps it down the rows it crosses: where it is
/// across at the top of the next row it adds to, how far it moves across a row, its
/// top and bottom on the page, which way it winds, and its rows.
pub const Edge = struct {
    x: f32,
    across_per_row: f32,
    y_start: f32,
    y_end: f32,
    /// 1 for an edge running down, -1 for one running up.
    winding: f32,
    /// The next row it adds to, and one past its last.
    row: u32,
    last: u32,
};

/// How a sink puts the pixels a shape covers, and so the work each takes: blended with
/// what's under it, a piece of work each, or stored as it is, a run at a time where
/// it's covered whole, the run set at once, about a sixteenth of that, measured.
pub const AreaWork = enum { blended, stored };

/// A sink handing each run on to `sink`, counting the work its pixels take as `area`
/// says the sink puts them.
fn Counted(comptime SinkPointer: type) type {
    comptime assert(@typeInfo(SinkPointer).pointer.size == .one);
    return struct {
        sink: SinkPointer,
        area: AreaWork,
        work: u64 = 0,

        pub fn run(counted: *@This(), x0: u32, x1: u32, y: u32, coverage: f32) void {
            assert(x0 < x1);
            assert(coverage <= 1);
            const pixels = x1 - x0;
            // A run covered whole is stored at once by a sink that stores; any other
            // pixel is blended
            const stored = counted.area == .stored and coverage >= 1;
            counted.work += if (stored) pixels / stored_pixels_per_work + 1 else pixels;
            counted.sink.run(x0, x1, y, coverage);
        }
    };
}

/// The pixels stored at once a piece of work pays for: as a run of them is set at
/// once, each takes a sixteenth of a blended pixel's time, measured on the device.
const stored_pixels_per_work = 16;

/// Rows of a page: from `top` to one past `bottom`.
pub const Rows = struct {
    top: u32,
    bottom: u32,

    fn count(rows: Rows) u32 {
        assert(rows.top <= rows.bottom);
        return rows.bottom - rows.top;
    }
};

/// Why a shape is drawn as nothing.
pub const Over = enum {
    /// The page's budget ran out as it was made or drawn: it, and the page's shapes
    /// after it, are passed over.
    work_spent,
    /// Its edges in the rows it's made for passed `shape_edges_max`: made again in
    /// fewer rows (painter.zig), as each row's coverage is its edges' there alone.
    edges_full,
};

/// A shape as its edges, added once (`line`) and drawn band by band (`Raster.draw`), in
/// a page's memory: made for each page, its list emptied for each shape (`begin`). The
/// work it takes is charged to the page's budget edge by edge, but a letter's, charged
/// as a whole.
pub const Shape = struct {
    work: std.mem.Allocator,
    edges: std.ArrayList(Edge) = .empty,
    /// The size drawn in: a page's, as its raster is set to.
    width: u32,
    height: u32,
    /// The rows the shape is made for: its edges' parts in them alone are kept.
    window: Rows,
    /// The rows the edges reach: from `top` to one past `bottom`, none while `top` is
    /// at the window's bottom.
    top: u32,
    bottom: u32,
    /// The least and most across any edge reaches, on the page.
    left: f32,
    right: f32,
    /// The page's budget, lent by whoever draws the page; null for a shape charged as a
    /// whole, a letter's (`edges_work`), or a test's.
    budget: ?*Budget,
    /// Why it's drawn as nothing; null while it's drawn.
    over: ?Over = null,

    /// A page's shapes, `width` by `height` pixels, their edges in `work`, their work
    /// charged to `budget` when given.
    pub fn init(work: std.mem.Allocator, width: u32, height: u32, budget: ?*Budget) Shape {
        assert(width > 0);
        assert(height > 0);
        var shape: Shape = .{
            .work = work,
            .width = width,
            .height = height,
            .window = undefined,
            .top = undefined,
            .bottom = undefined,
            .left = undefined,
            .right = undefined,
            .budget = budget,
        };
        shape.begin(shape.whole());
        return shape;
    }

    /// All the page's rows.
    pub fn whole(shape: *const Shape) Rows {
        return .{ .top = 0, .bottom = shape.height };
    }

    /// Emptied for the next shape, made for the rows `window`, the page's budget as it's
    /// left.
    pub fn begin(shape: *Shape, window: Rows) void {
        assert(window.top < window.bottom);
        assert(window.bottom <= shape.height);
        shape.edges.clearRetainingCapacity();
        shape.window = window;
        shape.top = window.bottom;
        shape.bottom = window.top;
        shape.left = @floatFromInt(shape.width);
        shape.right = 0;
        shape.over = null;
    }

    /// Whether `cost` more pieces of work fit the page's budget, taken from it when
    /// they do, and the shape isn't over; when they don't, the shape is over, and with
    /// the budget spent the rest of the page too. One charged as a whole costs nothing here.
    pub fn spend(shape: *Shape, cost: u64) bool {
        assert(shape.top <= shape.window.bottom);
        if (shape.over != null) return false;
        const budget = shape.budget orelse return true;
        if (budget.spend(cost)) return true;
        shape.over = .work_spent;
        assert(budget.left == 0);
        return false;
    }

    /// Work done drawing it charged to the page's budget: all that's left when it's
    /// more, so nothing after it is drawn. It was drawn whole all the same.
    pub fn charge_drawn(shape: *Shape, cost: u64) void {
        assert(shape.over == null);
        const budget = shape.budget orelse return;
        if (!budget.spend(cost)) assert(budget.left == 0);
    }

    /// Adds the edge from `from` to `to`, its part in the window's rows: none for one that
    /// sweeps no area there. One beside the page is kept: its winding is read across
    /// the row, and one past the right edge carries the row's reading to that edge. Its
    /// work is a piece for each row it steps down and each column it crosses.
    pub fn line(shape: *Shape, from: Point, to: Point) error{OutOfMemory}!void {
        if (shape.over != null) return;
        const made = shape.edge_of(from, to);
        // Worked out for a page's shape alone: a letter's is charged as a whole
        if (shape.budget != null) {
            const across = @abs(to.x - from.x);
            const width = shape.width;
            const cost = if (made) |edge| edge_work(edge, across, width) else edge_work_passed;
            if (!shape.spend(cost)) return;
        }
        const edge = made orelse return;
        if (shape.edges.items.len == shape_edges_max) {
            shape.over = .edges_full; // Too many to hold in these rows
            return;
        }
        assert(edge.row < edge.last);
        assert(edge.last <= shape.window.bottom);
        shape.top = @min(shape.top, edge.row);
        shape.bottom = @max(shape.bottom, edge.last);
        const page_width: f32 = @floatFromInt(shape.width);
        shape.left = least(shape.left, most(least(from.x, to.x), 0));
        shape.right = most(shape.right, least(most(from.x, to.x), page_width));
        try shape.edges.append(shape.work, edge);
    }

    /// The edge from `from` to `to` in the window's rows, as the raster steps it: null for
    /// none, a point no number gives, a horizontal edge or one above or below them.
    fn edge_of(shape: *const Shape, from: Point, to: Point) ?Edge {
        if (!finite(from) or !finite(to)) return null; // A point no number gives: nothing
        if (from.y == to.y) return null; // A horizontal edge sweeps no area
        const down = from.y < to.y;
        const upper = if (down) from else to;
        const lower = if (down) to else from;
        const top: f32 = @floatFromInt(shape.window.top);
        const bottom: f32 = @floatFromInt(shape.window.bottom);
        if (lower.y <= top or upper.y >= bottom) return null; // Above or below the window
        const y_start = most(upper.y, top);
        const y_end = least(lower.y, bottom);
        const across_per_row = (lower.x - upper.x) / (lower.y - upper.y);
        // Both within the page, so not below 0: a whole conversion is their floor
        const first: u32 = @intFromFloat(y_start);
        const last: u32 = ceil_whole(y_end);
        assert(first < last);
        assert(last <= shape.window.bottom);
        return .{
            .x = upper.x + (y_start - upper.y) * across_per_row,
            .across_per_row = across_per_row,
            .y_start = y_start,
            .y_end = y_end,
            .winding = if (down) 1 else -1,
            .row = first,
            .last = last,
        };
    }

    /// The pixels the shape's coverage may reach: its edges' rows, and their columns
    /// with the two cells past them an edge's share falls in. None for no edges.
    pub fn reach(shape: *const Shape) ?Box {
        if (shape.top >= shape.bottom) return null;
        assert(shape.left <= shape.right);
        // Both on the page, so not below 0: a whole conversion is a floor
        const box: Box = .{
            .x0 = @intFromFloat(shape.left),
            .y0 = shape.top,
            .x1 = @min(shape.width, ceil_whole(shape.right) + row_past),
            .y1 = shape.bottom,
        };
        assert(box.x0 <= box.x1);
        return box;
    }
};

/// The work making `count` edges takes, their rows and columns aside: a letter's, whose
/// size bounds those (letters.zig), charged as a whole.
pub fn edges_work(count: u64) u64 {
    assert(count <= shape_edges_max);
    return count * edge_work_made;
}

/// The work stepping `edge` takes: making it, each row it steps down, and a piece for
/// each column it crosses on the page, as each row's share of it adds to a cell for each:
/// as many as it runs `across` from end to end, the page's width at most, which its part
/// in the page's rows crosses no more of. Worked out for every edge a page makes, so in
/// a few steps.
fn edge_work(edge: Edge, across: f32, width: u32) u64 {
    assert(edge.row < edge.last);
    const rows: u64 = edge.last - edge.row;
    // Not below 0, and within the page's width: a whole conversion is its floor; a NaN
    // or one past the page crosses the page's width
    const columns: u64 = if (across < @as(f32, @floatFromInt(width)))
        @as(u32, @intFromFloat(across)) + 1
    else
        width;
    assert(columns <= width);
    return edge_work_made + rows * row_work + columns;
}

pub const Raster = struct {
    /// The size set (`resize`): what the next shapes are drawn in. Any height: the
    /// band moves down it.
    width: u32,
    height: u32,
    /// The rows a band holds at the width set: as many as the cells hold.
    band_rows: u32,
    /// The band being drawn: rows `band_top` to `band_end` of the size set, their cells
    /// from the start of `cells`. None between shapes.
    band_top: u32,
    band_end: u32,
    /// Each band row's accumulation, `width + row_past` cells.
    cells: []f32,
    /// A bit for each `chunk_cells` of `cells`, counted along it as one run of cells
    /// whatever the width set, set when an edge adds to a cell in it: a chunk not marked
    /// holds nothing, so it's passed over unread. Cleared with the cells they mark.
    marks: []u64,
    /// The columns any edge touched in the band: left of them every row sums to
    /// nothing, and past them (and the two cells an edge's share may reach beyond)
    /// each sum is back to what it was left of them.
    left: u32,
    right: u32,

    /// A raster for shapes up to `width` wide, its band `rows` rows of it, set to that
    /// size, its cells in `alloc`: whoever keeps it frees them with `deinit`.
    pub fn init(
        alloc: std.mem.Allocator,
        width: u32,
        rows: u32,
    ) error{OutOfMemory}!Raster {
        assert(width > 0);
        assert(rows > 0);
        // A screen's or a page's size: its cells fit 32 bits, as the device's do
        assert((@as(u64, width) + row_past) * rows <= std.math.maxInt(u32));
        const count = (width + row_past) * rows;
        const cells = try alloc.alloc(f32, count);
        errdefer alloc.free(cells);
        @memset(cells, 0);
        // A word for each whole word's cells, and one for those past them
        const marks = try alloc.alloc(u64, count / (chunk_cells * word_marks) + 1);
        @memset(marks, 0);
        var raster: Raster = .{
            .width = undefined,
            .height = undefined,
            .band_rows = undefined,
            .band_top = 0,
            .band_end = 0,
            .cells = cells,
            .marks = marks,
            .left = undefined,
            .right = undefined,
        };
        raster.resize(width, rows);
        assert(raster.band_rows == rows);
        return raster;
    }

    /// Lets go of the cells, made in `alloc` by `init`.
    pub fn deinit(raster: *Raster, alloc: std.mem.Allocator) void {
        assert(raster.cells.len > 0);
        assert(raster.marks.len > 0);
        alloc.free(raster.marks);
        alloc.free(raster.cells);
        raster.* = undefined;
    }

    /// Whether a row `width` wide fits the cells made.
    pub fn holds(raster: *const Raster, width: u32) bool {
        assert(width > 0);
        return @as(u64, width) + row_past <= raster.cells.len;
    }

    /// Whether it's between shapes, every cell nothing, ready for the next.
    pub fn between_shapes(raster: *const Raster) bool {
        return raster.band_top == raster.band_end and raster.left == raster.width;
    }

    /// Set to draw `width` by `height` from now on, between shapes: every cell is
    /// nothing then, so the rows of the new size start empty. A band holds as many rows
    /// of the new width as the cells do.
    pub fn resize(raster: *Raster, width: u32, height: u32) void {
        assert(raster.holds(width));
        assert(height > 0);
        assert(raster.band_top == raster.band_end); // Between shapes: no band drawn
        raster.width = width;
        raster.height = height;
        raster.band_rows = @intCast(raster.cells.len / raster.stride());
        raster.untouched_columns();
        assert(raster.band_rows > 0);
    }

    fn untouched_columns(raster: *Raster) void {
        raster.left = raster.width;
        raster.right = 0;
    }

    fn stride(raster: *const Raster) u32 {
        return raster.width + row_past;
    }

    /// Draws `shape`, made for this size, into `sink` by `rule`, band by band down the
    /// rows it reaches, each edge carried on from the band above. The sink takes runs
    /// of pixels of one coverage (`run(x0, x1, y, coverage)`), at least
    /// `coverage_least`, row by row down the shape: a run is a pixel and the empty
    /// cells after it, which leave the sum, so the coverage, as it was. Every cell is
    /// nothing again after, ready for the next shape; the shape's edges are stepped to
    /// their ends, so it's drawn once. One over (`Shape.over`) is drawn as nothing. The
    /// pixels handed to the sink are work for the page's budget, as `area` says the sink
    /// puts them, charged once they're drawn (a stroked frame's are its border's, not
    /// the box it reaches): past what's left, the rest of the page is passed over.
    pub fn draw(raster: *Raster, shape: *Shape, rule: Rule, area: AreaWork, sink: anytype) void {
        assert(raster.between_shapes());
        assert(shape.width == raster.width);
        assert(shape.height == raster.height);
        if (shape.over != null) return;
        // Each row it reaches read, a piece of work, and each pixel handed on
        const rows = shape.bottom -| shape.top;
        var counted: Counted(@TypeOf(sink)) = .{ .sink = sink, .area = area, .work = rows };
        var from = shape.top;
        // Each band at least a row further down: no more bands than rows
        for (0..raster.height) |_| {
            if (from >= shape.bottom) break;
            raster.band_top = from;
            raster.band_end = from + @min(raster.band_rows, shape.bottom - from);
            for (shape.edges.items) |*edge| raster.step(edge);
            raster.read_band(rule, &counted);
            from = raster.band_end;
        } else assert(from >= shape.bottom);
        raster.band_top = 0;
        raster.band_end = 0;
        shape.charge_drawn(counted.work);
        assert(raster.between_shapes());
    }

    /// Edge `edge`'s share of the band's rows: down from the row it reached, as a
    /// whole page's buffer steps it, so its rows in the band get the same x.
    fn step(raster: *Raster, edge: *Edge) void {
        assert(edge.last <= raster.height);
        if (edge.row >= edge.last or edge.row >= raster.band_end) return; // Done, or below
        assert(edge.row >= raster.band_top); // Stepped through every band above
        const stop = @min(edge.last, raster.band_end);
        while (edge.row < stop) : (edge.row += 1) {
            const y: f32 = @floatFromInt(edge.row);
            const rise = least(y + 1, edge.y_end) - most(y, edge.y_start);
            const x_next = edge.x + edge.across_per_row * rise;
            raster.span(edge.row - raster.band_top, edge.x, x_next, rise * edge.winding);
            edge.x = x_next;
        }
    }

    /// One band row's share of an edge running from `x_start` to `x_end` across it,
    /// `signed_height` its
    /// signed height there.
    fn span(raster: *Raster, row: u32, x_start: f32, x_end: f32, signed_height: f32) void {
        assert(row < raster.band_end - raster.band_top);
        const page_width: f32 = @floatFromInt(raster.width);
        // Each kept on the page, as `std.math.clamp` keeps it, so not below 0: a whole
        // conversion is its floor
        const x0 = most(0, least(least(x_start, x_end), page_width));
        const x1 = most(0, least(most(x_start, x_end), page_width));
        const cells = raster.cells[row * raster.stride() ..][0..raster.stride()];
        const x0_whole: u32 = @intFromFloat(x0);
        const x0_floor: f32 = @floatFromInt(x0_whole);
        const x1_whole: u32 = ceil_whole(x1);
        assert(x1_whole <= raster.width);
        raster.left = @min(raster.left, x0_whole);
        raster.right = @max(raster.right, x1_whole + row_past); // The cells its share may reach
        // The cells added to below: `x0_whole` and the one after it, or up to `x1_whole`
        const row_at = row * raster.stride();
        raster.mark(row_at + x0_whole, row_at + @max(x0_whole + 1, x1_whole));
        if (x1_whole <= x0_whole + 1) {
            // Within one pixel: its share by where the edge crosses it on average
            const middle = 0.5 * (x0 + x1) - x0_floor;
            cells[x0_whole] += signed_height - signed_height * middle;
            cells[x0_whole + 1] += signed_height * middle;
            return;
        }
        const inverse_width = 1 / (x1 - x0);
        const x0_part = x0 - x0_floor;
        const first_area = 0.5 * inverse_width * (1 - x0_part) * (1 - x0_part);
        const x1_part = x1 - @as(f32, @floatFromInt(x1_whole)) + 1;
        const last_area = 0.5 * inverse_width * x1_part * x1_part;
        cells[x0_whole] += signed_height * first_area;
        if (x1_whole == x0_whole + 2) {
            cells[x0_whole + 1] += signed_height * (1 - first_area - last_area);
        } else {
            const second_area = inverse_width * (1.5 - x0_part);
            cells[x0_whole + 1] += signed_height * (second_area - first_area);
            for (x0_whole + 2..x1_whole - 1) |x| cells[x] += signed_height * inverse_width;
            const before_last = second_area +
                @as(f32, @floatFromInt(x1_whole - x0_whole - 3)) * inverse_width;
            cells[x1_whole - 1] += signed_height * (1 - before_last - last_area);
        }
        cells[x1_whole] += signed_height * last_area;
    }

    /// Marks the chunks holding cells `first` to `last` of `cells`, both counted.
    fn mark(raster: *Raster, first: u32, last: u32) void {
        assert(first <= last);
        assert(last < raster.cells.len);
        var chunk = first / chunk_cells;
        while (chunk <= last / chunk_cells) : (chunk += 1) {
            const bit: u6 = @truncate(chunk); // Its place in its word: the low bits
            raster.marks[chunk / word_marks] |= @as(u64, 1) << bit;
        }
    }

    /// The band's coverage, row by row into `sink`, each row's cells read and cleared,
    /// then its columns untouched again for the next band.
    fn read_band(raster: *Raster, rule: Rule, sink: anytype) void {
        assert(raster.band_top < raster.band_end);
        assert(raster.band_end - raster.band_top <= raster.band_rows);
        if (raster.left < raster.right) {
            // Every cell an edge touched lies in these columns; a row's sum is nothing
            // left of them, and past them stays as it was at their end, nothing once a
            // shape closes: so only they are read
            const right = @min(raster.right, raster.stride());
            // Past the page's right edge: cleared, never drawn
            const end = @min(right, raster.width);
            assert(raster.left <= end);
            for (raster.band_top..raster.band_end) |row| {
                const at: u32 = @intCast((row - raster.band_top) * raster.stride());
                raster.read_row(at, end, @intCast(row), rule, sink);
                @memset(raster.cells[at + end .. at + right], 0);
            }
            // Every mark lies in the band's cells, the rest nothing already: the words
            // holding them cleared whole
            const count = (raster.band_end - raster.band_top) * raster.stride();
            @memset(raster.marks[0 .. (count - 1) / chunk_cells / word_marks + 1], 0);
        }
        raster.untouched_columns();
    }

    /// Row `row`'s cells, from `at` in `cells`, summed from the touched columns' left
    /// to `end` into coverage, run by run into `sink`, each cleared as it's read.
    fn read_row(raster: *Raster, at: u32, end: u32, row: u32, rule: Rule, sink: anytype) void {
        assert(raster.left <= end);
        assert(end <= raster.width);
        const cells = raster.cells[at..][0..end];
        var sum: f32 = 0;
        var x = raster.next_cell(cells, at, raster.left);
        while (x < end) {
            sum += cells[x];
            cells[x] = 0;
            const to = raster.next_cell(cells, at, x + 1);
            const coverage = cover(sum, rule);
            if (coverage >= coverage_least) sink.run(x, to, row, coverage);
            x = to;
        }
    }

    /// The first of `cells`, the row from `at`, from `from` on that isn't nothing,
    /// their length for none: the chunks not marked passed over unread, as nothing in
    /// them changes the sum. The marks are looked at where a chunk starts after a whole
    /// chunk of nothing: a shorter gap, as between a letter's edges, is read through
    /// for less than looking.
    fn next_cell(raster: *const Raster, cells: []const f32, at: u32, from: u32) u32 {
        const end: u32 = @intCast(cells.len);
        assert(from <= end);
        var x = from;
        while (x < end) : (x += 1) {
            if ((at + x) % chunk_cells == 0 and x - from >= chunk_cells) {
                x = raster.marked_from(at, x, end);
                if (x == end) break;
            }
            if (cells[x] != 0) break;
        }
        return x;
    }

    /// `x` when its chunk is marked, else where the next marked chunk before `end`
    /// starts, `end` for none: the first cell from `x` that may not be nothing.
    fn marked_from(raster: *const Raster, at: u32, x: u32, end: u32) u32 {
        assert(x <= end);
        assert(at + end <= raster.cells.len);
        if (x == end) return end;
        const chunk = (at + x) / chunk_cells;
        if (raster.marked(chunk)) return x;
        const last = (at + end - 1) / chunk_cells;
        if (chunk == last) return end;
        const next = raster.next_mark(chunk + 1, last) orelse return end;
        return next * chunk_cells - at; // Past `x`: its chunk is after `x`'s
    }

    fn marked(raster: *const Raster, chunk: u32) bool {
        const bit: u6 = @truncate(chunk); // Its place in its word: the low bits
        return raster.marks[chunk / word_marks] >> bit & 1 != 0;
    }

    /// The first marked chunk from `from` to `last`, both counted: null for none.
    fn next_mark(raster: *const Raster, from: u32, last: u32) ?u32 {
        assert(from <= last);
        assert(last / word_marks < raster.marks.len);
        var word = from / word_marks;
        const bit: u6 = @truncate(from); // Its place in its word: the low bits
        var bits = raster.marks[word] & (~@as(u64, 0) << bit);
        while (bits == 0) {
            word += 1;
            if (word > last / word_marks) return null;
            bits = raster.marks[word];
        }
        const found = word * word_marks + @ctz(bits);
        return if (found <= last) found else null;
    }
};

/// A winding sum as coverage from 0 to 1, by the fill rule.
fn cover(sum: f32, rule: Rule) f32 {
    const magnitude = @abs(sum);
    assert(!(magnitude < 0));
    return switch (rule) {
        .nonzero => least(magnitude, 1),
        .even_odd => blk: {
            // `@mod(magnitude, 2)`: what's past the even whole number below, exact as each step
            // is; a number this large is even, and one no number gives covers nothing
            if (!(magnitude < whole_from)) break :blk 0;
            const halves: u32 = @intFromFloat(magnitude / 2);
            const past_even = magnitude - 2 * @as(f32, @floatFromInt(halves));
            break :blk if (past_even > 1) 2 - past_even else past_even;
        },
    };
}

/// How a coordinate is made a whole pixel: to the nearest, or to the one it falls in.
pub const Rounding = enum { nearest, down };

/// A device coordinate as a whole pixel, `rounding` as asked, kept from 0 to `most`, the
/// edge of what's drawn: past it nothing is.
pub fn whole_pixel(value: f32, most_pixel: u32, comptime rounding: Rounding) u32 {
    if (!(value > 0)) return 0;
    if (!(value < @as(f32, @floatFromInt(most_pixel)))) return most_pixel;
    // Between 0 and a page's size, so a whole conversion is its floor
    const pixel = switch (rounding) {
        .nearest => round_whole(value),
        .down => @as(u32, @intFromFloat(value)),
    };
    assert(pixel <= most_pixel);
    return pixel;
}

/// `@intFromFloat(@round(value))` for `value` no less than 0: a half rounded up.
pub fn round_whole(value: f32) u32 {
    assert(value >= 0);
    assert(value < whole_from);
    const whole: u32 = @intFromFloat(value); // Toward 0: its floor, as it isn't below 0
    const rest = value - @as(f32, @floatFromInt(whole)); // Exact: the part past the whole
    return whole + @intFromBool(rest >= 0.5);
}

/// `@ceil(value)` as a whole number, for `value` no less than 0.
fn ceil_whole(value: f32) u32 {
    assert(value >= 0);
    assert(value < whole_from);
    const whole: u32 = @intFromFloat(value);
    return whole + @intFromBool(@as(f32, @floatFromInt(whole)) < value);
}

/// `@min(first, second)`, a NaN giving the other as `@min` does.
pub fn least(first: f32, second: f32) f32 {
    return if (second < first or std.math.isNan(first)) second else first;
}

/// `@max(first, second)`, a NaN giving the other as `@max` does.
pub fn most(first: f32, second: f32) f32 {
    return if (second > first or std.math.isNan(first)) second else first;
}

fn finite(point: Point) bool {
    return std.math.isFinite(point.x) and std.math.isFinite(point.y);
}

/// The coverage a test reads back: one byte a pixel.
const TestSink = struct {
    pixels: []u8,
    width: u32,

    pub fn run(sink: *TestSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        for (x0..x1) |x| sink.pixels[y * sink.width + x] = @intFromFloat(@round(coverage * 255));
    }
};

/// Polygons, each closed, as a test's shape for `raster`, in `alloc`.
fn shape_of(
    alloc: std.mem.Allocator,
    raster: *const Raster,
    polygons: []const []const Point,
) !Shape {
    assert(polygons.len > 0);
    var shape: Shape = .init(alloc, raster.width, raster.height, null);
    assert(shape.budget == null); // A test's: no page pays for it
    for (polygons) |points| {
        for (points, 0..) |point, index| try shape.line(point, points[(index + 1) % points.len]);
    }
    return shape;
}

fn draw_polygons(
    raster: *Raster,
    polygons: []const []const Point,
    rule: Rule,
    sink: anytype,
) !void {
    assert(raster.between_shapes());
    var shape = try shape_of(std.testing.allocator, raster, polygons);
    defer shape.edges.deinit(std.testing.allocator);
    raster.draw(&shape, rule, .blended, sink);
    assert(raster.between_shapes());
}

fn expect_empty(raster: *const Raster) !void {
    for (raster.cells) |cell| try std.testing.expectEqual(@as(f32, 0), cell);
    for (raster.marks) |mark_word| try std.testing.expectEqual(@as(u64, 0), mark_word);
}

test "a square fills its pixels whole, a half-pixel edge half" {
    var raster = try Raster.init(std.testing.allocator, 8, 8);
    defer raster.deinit(std.testing.allocator);
    var pixels: [64]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 8 };
    const square = [_]Point{
        .{ .x = 2, .y = 2 }, .{ .x = 5.5, .y = 2 }, .{ .x = 5.5, .y = 6 }, .{ .x = 2, .y = 6 },
    };
    try draw_polygons(&raster, &.{&square}, .nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[3 * 8 + 3]);
    try std.testing.expectEqual(@as(u8, 128), pixels[3 * 8 + 5]);
    try std.testing.expectEqual(@as(u8, 0), pixels[3 * 8 + 6]);
    try std.testing.expectEqual(@as(u8, 0), pixels[1 * 8 + 3]);
    try expect_empty(&raster); // Cleared for the next
}

test "a square inside a square: a hole by even-odd, filled by nonzero" {
    var raster = try Raster.init(std.testing.allocator, 10, 10);
    defer raster.deinit(std.testing.allocator);
    const outer = [_]Point{
        .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 0 }, .{ .x = 10, .y = 10 }, .{ .x = 0, .y = 10 },
    };
    const inner = [_]Point{
        .{ .x = 3, .y = 3 }, .{ .x = 7, .y = 3 }, .{ .x = 7, .y = 7 }, .{ .x = 3, .y = 7 },
    };
    var pixels: [100]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 10 };
    try draw_polygons(&raster, &.{ &outer, &inner }, .even_odd, &sink);
    try std.testing.expectEqual(@as(u8, 0), pixels[5 * 10 + 5]);
    try std.testing.expectEqual(@as(u8, 255), pixels[1 * 10 + 1]);
    @memset(&pixels, 0);
    try draw_polygons(&raster, &.{ &outer, &inner }, .nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[5 * 10 + 5]);
}

test "shapes past the page's edges and points no number gives are drawn safely" {
    var raster = try Raster.init(std.testing.allocator, 4, 4);
    defer raster.deinit(std.testing.allocator);
    var pixels: [16]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 4 };
    const nan = std.math.nan(f32);
    const infinity = std.math.inf(f32);
    try draw_polygons(&raster, &.{
        &.{ .{ .x = -100, .y = -100 }, .{ .x = 100, .y = -50 }, .{ .x = 50, .y = 100 } },
        &.{ .{ .x = nan, .y = 0 }, .{ .x = 1, .y = 3 } },
        &.{ .{ .x = 0, .y = infinity }, .{ .x = 1, .y = 3 } },
    }, .nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[2 * 4 + 2]);
    var prng = std.Random.DefaultPrng.init(0x726173);
    for (0..2000) |_| {
        const rand = prng.random();
        const triangle = [_]Point{
            .{ .x = rand.float(f32) * 40 - 20, .y = rand.float(f32) * 40 - 20 },
            .{ .x = rand.float(f32) * 40 - 20, .y = rand.float(f32) * 40 - 20 },
            .{ .x = rand.float(f32) * 40 - 20, .y = rand.float(f32) * 40 - 20 },
        };
        try draw_polygons(
            &raster,
            &.{&triangle},
            if (rand.boolean()) .nonzero else .even_odd,
            &sink,
        );
    }
    try expect_empty(&raster);
}

test "one raster serves widths up to the one it was made for, at any height" {
    var raster = try Raster.init(std.testing.allocator, 10, 10);
    defer raster.deinit(std.testing.allocator);
    try std.testing.expect(raster.holds(4));
    try std.testing.expect(!raster.holds(119));
    raster.resize(4, 50); // Its band holds 20 rows of 4: the rest drawn in more bands
    try std.testing.expectEqual(@as(u32, 20), raster.band_rows);
    const tall = [_]Point{
        .{ .x = 1, .y = 1 }, .{ .x = 3, .y = 1 }, .{ .x = 3, .y = 45 }, .{ .x = 1, .y = 45 },
    };
    var pixels: [200]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 4 };
    try draw_polygons(&raster, &.{&tall}, .nonzero, &sink);
    for (0..50) |y| {
        const inside = y >= 1 and y < 45;
        try std.testing.expectEqual(@as(u8, if (inside) 255 else 0), pixels[y * 4 + 2]);
        try std.testing.expectEqual(@as(u8, 0), pixels[y * 4 + 3]);
    }
    try expect_empty(&raster);
}

/// The runs a sink is given, kept in order.
const RunList = struct {
    runs: std.ArrayList([3]u32) = .empty,
    coverages: std.ArrayList(f32) = .empty,

    pub fn run(list: *RunList, x0: u32, x1: u32, y: u32, coverage: f32) void {
        list.runs.append(std.testing.allocator, .{ x0, x1, y }) catch @panic("test memory");
        list.coverages.append(std.testing.allocator, coverage) catch @panic("test memory");
    }

    fn deinit(list: *RunList) void {
        list.runs.deinit(std.testing.allocator);
        list.coverages.deinit(std.testing.allocator);
    }
};

/// The runs every cell of the band's touched columns gives, read one by one: what
/// `read_band` gives, passing over the chunks no edge added to.
fn runs_of_every_cell(raster: *const Raster, rule: Rule, list: *RunList) void {
    assert(raster.band_top <= raster.band_end);
    if (raster.left >= raster.right) return;
    const end = @min(raster.right, raster.width);
    for (raster.band_top..raster.band_end) |row| {
        const cells = raster.cells[(row - raster.band_top) * raster.stride() ..][0..end];
        var sum: f32 = 0;
        var x = raster.left;
        while (x < end) {
            sum += cells[x];
            var to = x + 1;
            while (to < end and cells[to] == 0) to += 1;
            const coverage = cover(sum, rule);
            if (coverage >= coverage_least) list.run(x, to, @intCast(row), coverage);
            x = to;
        }
    }
}

/// A frame (a rectangle with one inside it wound the other way, its inside empty) and
/// a triangle, at random within `width` by `height` and a little past.
fn random_shape(rand: std.Random, width: u32, height: u32, points: *[11]Point) [3][]Point {
    assert(width > 0);
    assert(height > 0);
    const page_width: f32 = @floatFromInt(width);
    const page_height: f32 = @floatFromInt(height);
    const x0 = rand.float(f32) * page_width * 1.2 - page_width * 0.1;
    const y0 = rand.float(f32) * page_height * 1.2 - page_height * 0.1;
    const x1 = x0 + rand.float(f32) * page_width;
    const y1 = y0 + rand.float(f32) * page_height;
    const inset = rand.float(f32) * 3;
    points[0..8].* = .{
        .{ .x = x0, .y = y0 },                 .{ .x = x1, .y = y0 },
        .{ .x = x1, .y = y1 },                 .{ .x = x0, .y = y1 },
        .{ .x = x0 + inset, .y = y0 + inset }, .{ .x = x0 + inset, .y = y1 - inset },
        .{ .x = x1 - inset, .y = y1 - inset }, .{ .x = x1 - inset, .y = y0 + inset },
    };
    for (points[8..]) |*point| {
        point.* = .{ .x = rand.float(f32) * page_width, .y = rand.float(f32) * page_height };
    }
    return .{ points[0..4], points[4..8], points[8..11] };
}

test "only the chunks edges added to are read, the runs those of every cell" {
    var raster = try Raster.init(std.testing.allocator, 203, 61);
    defer raster.deinit(std.testing.allocator);
    var prng = std.Random.DefaultPrng.init(0x6d61726b);
    const rand = prng.random();
    for (0..500) |_| {
        // A width whose rows end mid-chunk, so a chunk is marked from two rows
        const width = rand.intRangeAtMost(u32, 1, 120);
        raster.resize(width, @intCast(raster.cells.len / (width + row_past)));
        var points: [11]Point = undefined;
        const polygons = random_shape(rand, width, raster.height, &points);
        var shape = try shape_of(std.testing.allocator, &raster, &polygons);
        defer shape.edges.deinit(std.testing.allocator);
        const rule: Rule = if (rand.boolean()) .nonzero else .even_odd;
        if (shape.top >= shape.bottom) continue;
        // As `draw` does it, its one band read cell by cell before it's read
        raster.band_top = shape.top;
        raster.band_end = shape.bottom;
        for (shape.edges.items) |*edge| raster.step(edge);
        var want: RunList = .{};
        defer want.deinit();
        runs_of_every_cell(&raster, rule, &want);
        var got: RunList = .{};
        defer got.deinit();
        raster.read_band(rule, &got);
        raster.band_top = 0;
        raster.band_end = 0;
        try std.testing.expectEqualSlices([3]u32, want.runs.items, got.runs.items);
        try std.testing.expectEqualSlices(f32, want.coverages.items, got.coverages.items);
        try expect_empty(&raster);
    }
}

test "a shape drawn in bands is drawn as in one: the same runs, the same coverage" {
    const alloc = std.testing.allocator;
    const width = 57;
    const height = 90;
    var whole = try Raster.init(alloc, width, height);
    defer whole.deinit(alloc);
    var prng = std.Random.DefaultPrng.init(0x62616e64);
    const rand = prng.random();
    for (0..500) |_| {
        // Bands from a row to the whole page, so shapes cross from one to the next
        var banded = try Raster.init(alloc, width, rand.intRangeAtMost(u32, 1, height));
        defer banded.deinit(alloc);
        banded.resize(width, height);
        var points: [11]Point = undefined;
        const polygons = random_shape(rand, width, height, &points);
        const rule: Rule = if (rand.boolean()) .nonzero else .even_odd;
        var want: RunList = .{};
        defer want.deinit();
        try draw_polygons(&whole, &polygons, rule, &want);
        var got: RunList = .{};
        defer got.deinit();
        try draw_polygons(&banded, &polygons, rule, &got);
        try std.testing.expectEqualSlices([3]u32, want.runs.items, got.runs.items);
        try std.testing.expectEqualSlices(f32, want.coverages.items, got.coverages.items);
        try expect_empty(&banded);
    }
}

test "a shape's reach holds every pixel it covers" {
    const alloc = std.testing.allocator;
    var raster = try Raster.init(alloc, 57, 90);
    defer raster.deinit(alloc);
    var prng = std.Random.DefaultPrng.init(0x7265616368);
    const rand = prng.random();
    for (0..500) |_| {
        var points: [11]Point = undefined;
        const polygons = random_shape(rand, raster.width, raster.height, &points);
        var shape = try shape_of(alloc, &raster, &polygons);
        defer shape.edges.deinit(alloc);
        const reach = shape.reach();
        var got: RunList = .{};
        defer got.deinit();
        raster.draw(&shape, .nonzero, .blended, &got);
        for (got.runs.items) |run| {
            const box = reach.?;
            try std.testing.expect(run[0] >= box.x0);
            try std.testing.expect(run[0] < box.x1); // A run's first pixel is covered
            try std.testing.expect(run[2] >= box.y0);
            try std.testing.expect(run[2] < box.y1);
        }
    }
}

test "a page's shapes past its budget are drawn as nothing" {
    const alloc = std.testing.allocator;
    var raster = try Raster.init(alloc, 8, 8);
    defer raster.deinit(alloc);
    // Its two upright sides step 4 rows each, its two flat ones none: room for three
    // of its four edges
    const square = [_]Point{
        .{ .x = 2, .y = 2 }, .{ .x = 6, .y = 2 }, .{ .x = 6, .y = 6 }, .{ .x = 2, .y = 6 },
    };
    const upright = edge_work_made + 4 * row_work + 1; // Its one column
    var budget: Budget = .{ .left = 2 * edge_work_passed + upright };
    var shape: Shape = .init(alloc, 8, 8, &budget);
    defer shape.edges.deinit(alloc);
    for (square, 0..) |point, index| try shape.line(point, square[(index + 1) % square.len]);
    try std.testing.expectEqual(@as(?Over, .work_spent), shape.over);
    var pixels: [64]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 8 };
    raster.draw(&shape, .nonzero, .blended, &sink);
    try std.testing.expect(std.mem.allEqual(u8, &pixels, 0)); // Not drawn half closed
    shape.begin(shape.whole());
    try shape.line(square[0], square[1]);
    try std.testing.expectEqual(@as(?Over, .work_spent), shape.over); // Nor any after it
}

test "an edge's work is its rows and columns, a shape's drawing the pixels it reaches" {
    const alloc = std.testing.allocator;
    var raster = try Raster.init(alloc, 40, 30);
    defer raster.deinit(alloc);
    var budget: Budget = .{};
    var shape: Shape = .init(alloc, 40, 30, &budget);
    defer shape.edges.deinit(alloc);
    // From above the page to below it, across past its right edge: its rows on the page
    // and its columns there alone
    try shape.line(.{ .x = 10, .y = -10 }, .{ .x = 90, .y = 50 });
    const stepped = page_work_max - budget.left;
    try std.testing.expectEqual(@as(u64, edge_work_made + 30 * row_work + 40), stepped);
    // A square's four edges, then its pixels as it's drawn
    shape.begin(shape.whole());
    const square = [_]Point{
        .{ .x = 2, .y = 2 }, .{ .x = 12, .y = 2 }, .{ .x = 12, .y = 22 }, .{ .x = 2, .y = 22 },
    };
    for (square, 0..) |point, index| try shape.line(point, square[(index + 1) % square.len]);
    const made = page_work_max - budget.left;
    const sides = 2 * edge_work_passed + 2 * (edge_work_made + 20 * row_work + 1);
    try std.testing.expectEqual(stepped + sides, made);
    // Its pixels as they're handed on: blended, a piece each, its 10 by 20 inside and
    // the runs after each row's edges, and stored, a run at once
    var pixels: [40 * 30]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 40 };
    raster.draw(&shape, .nonzero, .blended, &sink);
    const blended = page_work_max - budget.left - made;
    try std.testing.expect(blended >= 10 * 20);
    try std.testing.expect(blended <= 40 * 20);
    try std.testing.expectEqual(@as(u8, 255), pixels[10 * 40 + 5]);
    const before = budget.left;
    shape.begin(shape.whole());
    for (square, 0..) |point, index| try shape.line(point, square[(index + 1) % square.len]);
    const remade = before - budget.left;
    raster.draw(&shape, .nonzero, .stored, &sink);
    try std.testing.expect(before - budget.left - remade < blended / 4); // Far fewer
}

test "a shape past the edges it holds is over, made again in fewer rows it fits" {
    const alloc = std.testing.allocator;
    var budget: Budget = .{};
    var shape: Shape = .init(alloc, 8, shape_edges_max, &budget);
    defer shape.edges.deinit(alloc);
    // One edge more than a shape holds, each a row of its own
    for (0..shape_edges_max + 1) |row| {
        const y: f32 = @floatFromInt(row % shape_edges_max);
        try shape.line(.{ .x = 1, .y = y }, .{ .x = 1, .y = y + 1 });
    }
    try std.testing.expectEqual(@as(?Over, .edges_full), shape.over);
    // In half the rows, half the edges: held
    shape.begin(.{ .top = 0, .bottom = shape_edges_max / 2 });
    for (0..shape_edges_max + 1) |row| {
        const y: f32 = @floatFromInt(row % shape_edges_max);
        try shape.line(.{ .x = 1, .y = y }, .{ .x = 1, .y = y + 1 });
    }
    try std.testing.expectEqual(@as(?Over, null), shape.over);
    try std.testing.expectEqual(shape_edges_max / 2 + 1, shape.edges.items.len);
}

test "rounding, ceilings and least and most as the builtins give them" {
    var prng = std.Random.DefaultPrng.init(0x726f756e);
    const rand = prng.random();
    const edges = [_]f32{ 0, 0.5, 0.49999997, 1.5, 2.5, 254.5, 255, std.math.floatEps(f32) };
    for (edges) |value| {
        try std.testing.expectEqual(@as(u32, @intFromFloat(@round(value))), round_whole(value));
        try std.testing.expectEqual(@as(u32, @intFromFloat(@ceil(value))), ceil_whole(value));
    }
    for (0..10000) |_| {
        const value = rand.float(f32) * 300;
        try std.testing.expectEqual(@as(u32, @intFromFloat(@round(value))), round_whole(value));
        try std.testing.expectEqual(@as(u32, @intFromFloat(@ceil(value))), ceil_whole(value));
        try std.testing.expectEqual(
            @as(u32, @intFromFloat(@floor(value))),
            whole_pixel(value, 300, .down),
        );
        try std.testing.expectEqual(
            @min(300, round_whole(value)),
            whole_pixel(value, 300, .nearest),
        );
        const wrapped = @mod(value, 7);
        try std.testing.expectEqual(cover(wrapped, .even_odd), cover_by_mod(wrapped));
    }
    const nan = std.math.nan(f32);
    try std.testing.expectEqual(@as(f32, 3), least(nan, 3));
    try std.testing.expectEqual(@as(f32, 3), least(3, nan));
    try std.testing.expectEqual(@as(f32, 3), most(nan, 3));
    try std.testing.expectEqual(@as(f32, 3), most(3, nan));
    try std.testing.expectEqual(@as(f32, 1), cover(nan, .nonzero)); // As `@min(nan, 1)`
    try std.testing.expectEqual(@as(u32, 0), whole_pixel(nan, 300, .nearest));
    try std.testing.expectEqual(@as(u32, 300), whole_pixel(1e30, 300, .down));
}

/// The even-odd coverage as `@mod` gives it, which `cover` matches.
fn cover_by_mod(sum: f32) f32 {
    const past_even = @mod(sum, 2);
    return if (past_even > 1) 2 - past_even else past_even;
}
