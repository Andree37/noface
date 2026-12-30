//! Polygons turned into coverage, antialiased exactly: each edge adds the signed area it
//! sweeps across each pixel to an accumulation buffer, and a running sum along each row
//! gives every pixel's winding, read by the nonzero or the even-odd rule (ISO 32000-1,
//! 8.5.3.3). The one rasterizer: it fills a PDF page's shapes, its glyphs at any
//! transform and its clipping masks (render/), and a font's glyphs for the interface
//! and books (truetype.zig `glyph_bitmap`); rows are cleared as they're read, so it's
//! ready again after.
//!
//! A shape is its edges, worked out once (`Shape`, which render/path.zig flattens
//! fills, strokes and dashes into, and truetype.zig a glyph's outline) and kept in room
//! made once beside the raster by whoever draws (render/painter.zig `Rooms` for pages),
//! those above or below the rows it's made for left out. The buffer holds a band of
//! rows, not a page's: a shape is drawn band by band down the rows it reaches
//! (`Raster.draw`), as a row's coverage comes from that row's cells alone. Each edge is
//! stepped down from where it starts, and each band carries on from where the band
//! above left it, so each row gets the very numbers a buffer of the whole page would:
//! the pixels are the same. Most shapes (a letter, a line of a table, a word's
//! underline) fit in one band.
//!
//! A page's drawing does at most so many pieces of work (work_budget.zig,
//! render/page_work.zig `page_work_max`), what its time on the device allows: each edge
//! made, each cell an edge steps through as it's stepped, each pixel a shape's rows and
//! columns reach. Past it, the rest of the page is passed over. One shape holds at most
//! the edges its room does in the rows it's made for: past it, its edges are counted row by row in
//! one pass, and it's made again in windows of rows chosen from the counts, each
//! holding no more (`RowCounts`, render/page_work.zig `window_from`), a row alone
//! reached by more drawn in batches of edges. So a page of millions of dashes, or of
//! millions of shapes each as large as the page, is drawn in bounded time and memory,
//! and a shape of millions of edges is drawn whole while its time lasts. A glyph's
//! shape is charged as any is, but never cut short by it: its size bounds its work.
//!
//! A point far past any page (a damaged file's, a number near the largest a float
//! holds) is brought within `coordinate_most` along its edge before the edge is made,
//! so the raster's sums stay finite and the page's pixels are what they would be.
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
const Budget = @import("work_budget.zig").Budget;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;

pub const Rule = enum { nonzero, even_odd };

/// A point in device pixels, y down.
pub const Point = struct { x: f32, y: f32 };

/// Pixels from the first to one past the last column and row.
pub const Box = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,

    /// The part of `box` inside `other`: nothing, its corners together, where they don't
    /// meet.
    pub fn intersection(box: Box, other: Box) Box {
        assert(box.x0 <= box.x1);
        assert(box.y0 <= box.y1);
        assert(other.x0 <= other.x1);
        assert(other.y0 <= other.y1);
        const x0 = @max(box.x0, other.x0);
        const y0 = @max(box.y0, other.y0);
        return .{
            .x0 = x0,
            .y0 = y0,
            .x1 = @max(x0, @min(box.x1, other.x1)),
            .y1 = @max(y0, @min(box.y1, other.y1)),
        };
    }
};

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
const coverage_least: f32 = 0.5 / @as(f32, std.math.maxInt(u8) + 1);

/// The work making an edge takes before any of its rows, with its share of beginning its
/// shape: so a pattern of millions of dashes, each a few edges, is work as much as it
/// takes time. Its rows and columns are charged as it's stepped.
const edge_work_made = 330;
/// The work looking at an edge that adds nothing: lying flat, outside the rows a shape
/// is made for, held by a batch before, or counted. So a path of millions of edges past
/// the page is work too, while a shape made again window by window pays mostly for what
/// each holds.
const edge_work_passed = 40;
/// The work stepping an edge down a row takes, and across a column in it.
const row_work = 115;
const column_work = 10;
/// The work reading a cell of a row takes.
const cell_work = 16;
/// The most cells read to pass over the empty ones before the next that isn't
/// (`Raster.next_cell`): those of the chunk it starts in and a whole one after, past which
/// the marks are looked at.
const cells_passed_most = 2 * chunk_cells;
comptime {
    assert(chunk_cells > 0);
    assert(std.math.isPowerOfTwo(chunk_cells)); // A chunk's place is a shift away
    assert(word_marks == 1 << @bitSizeOf(u6)); // A mark's place in its word is a u6
    assert(coverage_least * std.math.maxInt(u8) < 0.5);
}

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

/// The work a sink takes putting each pixel a shape covers, one covered in part and one
/// covered whole: blended with what's under it either way, or stored as it is where it's
/// covered whole, a run set at once.
pub const AreaWork = struct {
    part: u32,
    whole: u32,

    pub const blended: AreaWork = .{ .part = blended_work, .whole = blended_work };
    pub const stored: AreaWork = .{ .part = blended_work, .whole = stored_work };
    pub const masked: AreaWork = .{ .part = blended_work, .whole = masked_work };
    pub const faded: AreaWork = .{ .part = blended_work, .whole = faded_work };

    /// `area` with `more` work for each pixel, either way it's covered.
    pub fn with(area: AreaWork, more: u32) AreaWork {
        assert(area.whole <= area.part);
        return .{ .part = area.part + more, .whole = area.whole + more };
    }
};

/// The work moving a pixel toward a gray by its share takes, setting one of a run to a
/// gray by a mask, moving one of a run toward a gray all by one share, and storing one of
/// a run set at once.
pub const blended_work = 50;
const masked_work = 5;
const faded_work = 22;
const stored_work = 1;

/// A sink handing each run on to `sink`, the part of it within the sink's bounds, as a
/// page's shape under a clip reaches far past it, and counting the work its pixels take
/// as `area` says the sink puts them.
fn Counted(comptime SinkPointer: type) type {
    comptime assert(@typeInfo(SinkPointer).pointer.size == .one);
    return struct {
        sink: SinkPointer,
        area: AreaWork,
        bounds: Box,
        work: u64 = 0,

        fn of(sink: SinkPointer, area: AreaWork) @This() {
            const bounds = sink.bounds();
            assert(bounds.x0 <= bounds.x1);
            assert(bounds.y0 <= bounds.y1);
            return .{ .sink = sink, .area = area, .bounds = bounds };
        }

        pub fn run(counted: *@This(), x0: u32, x1: u32, y: u32, coverage: f32) void {
            assert(x0 < x1);
            assert(coverage <= 1);
            counted.work += run_work;
            const bounds = counted.bounds;
            if (y < bounds.y0 or y >= bounds.y1) return;
            const from = @max(x0, bounds.x0);
            const to = @min(x1, bounds.x1);
            if (from >= to) return;
            const pixels: u64 = to - from;
            const pixel_work = if (coverage >= 1) counted.area.whole else counted.area.part;
            counted.work += pixels * pixel_work;
            counted.sink.run(from, to, y, coverage);
        }
    };
}

/// The work handing a sink a run of pixels takes, however short.
const run_work = 170;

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
    /// Its edges in the rows it's made for passed what its room holds: made again in
    /// windows of fewer rows (render/painter.zig), as each row's coverage is its edges' there
    /// alone, or in batches of edges for a row that alone holds more.
    edges_full,
};

/// How a shape's work is charged to the page's budget, edge by edge as it's made and
/// stepped: the shape passed over once the budget can't pay, or drawn whole whatever's
/// left, as a letter kept for the pages after is (its size bounds its work).
const Charge = enum { each_edge, as_whole };

/// What making a shape keeps: its edges, after the first `skip` of those in its rows
/// (a row of more edges than a shape holds is drawn in batches), or a count of the rows
/// each edge reaches (`RowCounts`), to choose its windows from.
pub const Making = union(enum) {
    edges: u64,
    counts: *RowCounts,
};

/// A shape as its edges, added once (`line`) and drawn band by band (`Raster.draw`), in
/// room made once by whoever draws (render/painter.zig's for a page), emptied for each
/// shape (`begin`). The work it takes is charged to its budget edge by edge (`Charge`).
pub const Shape = struct {
    /// Its edges, in room made once (a page's, render/page_work.zig `shape_edges_max`): full,
    /// the shape is over.
    edges: std.ArrayList(Edge),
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
    /// The page's budget, lent by whoever draws the page, or one of all the work there is
    /// (`Budget.unlimited`) for a shape drawn on no page's time.
    budget: *Budget,
    charge: Charge,
    making: Making,
    /// The edges in the window it has looked at, those a batch passes over too.
    seen: u64,
    /// Why it's drawn as nothing; null while it's drawn.
    over: ?Over,

    /// A page's shapes, `width` by `height` pixels, their edges in `room`, their work
    /// charged to `budget`.
    pub fn init(room: []Edge, width: u32, height: u32, budget: *Budget) Shape {
        assert(width > 0);
        assert(height > 0);
        assert(room.len > 0);
        assert(room.len <= std.math.maxInt(u32)); // Its edges are counted in 32 bits
        var shape: Shape = .{
            .edges = .initBuffer(room),
            .width = width,
            .height = height,
            .window = undefined,
            .top = undefined,
            .bottom = undefined,
            .left = undefined,
            .right = undefined,
            .budget = budget,
            .charge = undefined,
            .making = undefined,
            .seen = undefined,
            .over = undefined,
        };
        shape.begin(shape.whole(), .each_edge);
        return shape;
    }

    /// All the page's rows.
    pub fn whole(shape: *const Shape) Rows {
        return .{ .top = 0, .bottom = shape.height };
    }

    /// Emptied for the next shape, made for the rows `window`, charged as `charge` says.
    pub fn begin(shape: *Shape, window: Rows, charge: Charge) void {
        shape.begun(window, charge, .{ .edges = 0 });
    }

    /// Emptied for the next batch of a shape's edges in the rows `window`, those after
    /// the first `skip` it holds there, which the batches before it held.
    pub fn begin_batch(shape: *Shape, window: Rows, skip: u64) void {
        shape.begun(window, .each_edge, .{ .edges = skip });
    }

    /// Emptied to count the rows each of a shape's edges reaches in `counts`, emptied
    /// for it, its edges kept nowhere.
    pub fn begin_count(shape: *Shape, counts: *RowCounts) void {
        assert(counts.firsts.len == shape.height + 1);
        counts.clear();
        shape.begun(shape.whole(), .each_edge, .{ .counts = counts });
    }

    fn begun(shape: *Shape, window: Rows, charge: Charge, making: Making) void {
        assert(window.top < window.bottom);
        assert(window.bottom <= shape.height);
        shape.edges.clearRetainingCapacity();
        shape.window = window;
        shape.top = window.bottom;
        shape.bottom = window.top;
        shape.left = @floatFromInt(shape.width);
        shape.right = 0;
        shape.charge = charge;
        shape.making = making;
        shape.seen = 0;
        shape.over = null;
    }

    /// Whether `cost` more pieces of work fit the page's budget, taken from it when
    /// they do, and the shape isn't over; when they don't, the shape is over, and with
    /// the budget spent the rest of the page too. One drawn whole is never over for it.
    pub fn spend(shape: *Shape, cost: u64) bool {
        assert(shape.top <= shape.window.bottom);
        if (shape.over != null) return false;
        return shape.paid(cost);
    }

    /// Whether the page's budget pays `cost`, whatever the shape's state: the work of
    /// stepping edges already made. When it can't, the shape is over, its time spent, but
    /// one drawn whole.
    fn paid(shape: *Shape, cost: u64) bool {
        const budget = shape.budget;
        if (budget.spend(cost)) return true;
        if (shape.charge == .as_whole) return true;
        shape.over = .work_spent;
        assert(budget.left == 0);
        return false;
    }

    /// What's left of the page's budget for this shape: all there is for one drawn whole.
    fn work_left(shape: *const Shape) u64 {
        if (shape.charge == .as_whole) return std.math.maxInt(u64);
        return shape.budget.left;
    }

    /// Work done drawing it charged to the page's budget: all that's left when it's
    /// more, so nothing after it is drawn. It was drawn whole all the same.
    fn charge_drawn(shape: *Shape, cost: u64) void {
        assert(shape.over == null);
        const budget = shape.budget;
        if (!budget.spend(cost)) assert(budget.left == 0);
    }

    /// Adds the edge from `from` to `to`, its part in the window's rows: none for one that
    /// sweeps no area there. One beside the page is kept: its winding is read across
    /// the row, and one past the right edge carries the row's reading to that edge. A
    /// point past `coordinate_most` either way is brought to it along the edge
    /// (`line_cut`). Its making is work; its rows and columns are charged as
    /// they're stepped (`Raster.draw`).
    pub fn line(shape: *Shape, from: Point, to: Point) void {
        if (shape.over != null) return;
        // Within it, as nearly every point is, each is a number too
        if (within_most(from) and within_most(to)) return shape.line_within(from, to);
        if (!finite(from) or !finite(to)) {
            _ = shape.spend(edge_work_passed); // A point no number gives: nothing
            return;
        }
        shape.line_cut(from, to);
    }

    /// The edge from `from` to `to`, reaching past `coordinate_most`, cut where it
    /// crosses each side of the square that far out, each part past it moved onto
    /// that side: a part beside the square runs along it, winding every row it spans
    /// as before, and one above, below or past a corner lies flat and adds nothing.
    /// So each point within the square has the winding it had, and every number the
    /// raster takes of the parts is finite. Worked out in f64, where no difference of
    /// two f32s overflows.
    fn line_cut(shape: *Shape, from: Point, to: Point) void {
        const start = [2]f64{ from.x, from.y };
        const end = [2]f64{ to.x, to.y };
        // Where along it it crosses each side: four at most, and its two ends
        var cuts: [2 + 4]f64 = undefined;
        cuts[0] = 0;
        cuts[1] = 1;
        var count: u32 = 2;
        for (0..2) |axis| {
            for ([2]f64{ -coordinate_most, coordinate_most }) |side| {
                const before = start[axis] - side;
                const after = end[axis] - side;
                if ((before < 0 and after > 0) or (before > 0 and after < 0)) {
                    cuts[count] = before / (before - after);
                    count += 1;
                }
            }
        }
        assert(count <= cuts.len);
        std.mem.sort(f64, cuts[0..count], {}, std.sort.asc(f64));
        for (cuts[0 .. count - 1], cuts[1..count]) |cut_from, cut_to| {
            shape.line_within(on_square(start, end, cut_from), on_square(start, end, cut_to));
        }
    }

    /// Adds the edge from `from` to `to`, both within `coordinate_most`, as making it
    /// asks: kept, passed over in a batch, or its rows counted. Both are numbers, so
    /// every least and most of them below is one compare (`least_of`): `line` found
    /// them within, and `line_cut` brings them there.
    fn line_within(shape: *Shape, from: Point, to: Point) void {
        if (shape.over != null) return;
        if (!shape.crosses_window(from, to)) {
            _ = shape.spend(edge_work_passed); // Flat, or outside the window
            return;
        }
        switch (shape.making) {
            .counts => |counts| {
                const made = shape.edge_of(from, to);
                assert(made.stepped == 0); // Counted for the whole page
                counts.add(made.edge.row, made.edge.last);
                _ = shape.spend(edge_work_passed);
            },
            .edges => |skip| {
                shape.seen += 1;
                if (shape.seen <= skip) {
                    _ = shape.spend(edge_work_passed); // A batch before held it
                    return;
                }
                shape.keep(shape.edge_of(from, to), from, to);
            },
        }
    }

    /// The edge `made` from `from` to `to`, kept with the shape's reach: when there's
    /// room, and the budget pays for its making and its stepping down to the window.
    fn keep(shape: *Shape, made: Made, from: Point, to: Point) void {
        const edge = made.edge;
        assert(edge.row < edge.last);
        assert(edge.last <= shape.window.bottom);
        if (shape.edges.items.len == shape.edges.capacity) {
            shape.over = .edges_full; // Too many to hold in these rows
            return;
        }
        if (!shape.spend(edge_work_made + made.stepped * edge_work_passed)) return;
        shape.top = @min(shape.top, edge.row);
        shape.bottom = @max(shape.bottom, edge.last);
        const page_width: f32 = @floatFromInt(shape.width);
        shape.left = least_of(shape.left, most_of(least_of(from.x, to.x), 0));
        shape.right = most_of(shape.right, least_of(most_of(from.x, to.x), page_width));
        shape.edges.appendAssumeCapacity(edge);
    }

    /// Whether the edge from `from` to `to` sweeps any area in the window's rows: none
    /// for a horizontal edge, or one above or below them.
    fn crosses_window(shape: *const Shape, from: Point, to: Point) bool {
        if (from.y == to.y) return false; // A horizontal edge sweeps no area
        const top: f32 = @floatFromInt(shape.window.top);
        const bottom: f32 = @floatFromInt(shape.window.bottom);
        return least_of(from.y, to.y) < bottom and most_of(from.y, to.y) > top;
    }

    /// An edge as made for the window, and the rows it was stepped down to reach it.
    const Made = struct { edge: Edge, stepped: u32 };

    /// The edge from `from` to `to`, which crosses the window, as the raster steps it
    /// from the window's top: where it is there worked out as a raster of the whole
    /// page steps it, from where it enters the page's rows down each row above the
    /// window, so a shape drawn window by window is drawn to the very pixel as at once.
    fn edge_of(shape: *const Shape, from: Point, to: Point) Made {
        assert(from.y != to.y); // Not flat, as `crosses_window` found
        const down = from.y < to.y;
        const upper = if (down) from else to;
        const lower = if (down) to else from;
        const page_start = most_of(upper.y, 0);
        // Each within `coordinate_most`: their difference finite
        const across_per_row = (lower.x - upper.x) / (lower.y - upper.y);
        const x_page = upper.x + (page_start - upper.y) * across_per_row;
        // Within the page, so not below 0: a whole conversion is its floor
        const page_first: u32 = @intFromFloat(page_start);
        const first = @max(page_first, shape.window.top);
        // Stepped down to the window's top, when it starts above it
        const x = if (first == page_first) x_page else x: {
            const page_end = least_of(lower.y, @floatFromInt(shape.height));
            var stepped = x_page;
            for (page_first..first) |row| {
                const y: f32 = @floatFromInt(row);
                const rise = least_of(y + 1, page_end) - most_of(y, page_start);
                stepped = stepped + across_per_row * rise; // As `Raster.step` steps it
            }
            break :x stepped;
        };
        // A slope no number gives (a sliver of rise across the page) can leave no
        // number where it starts. Stepped, such an x stays no number, and each row holds
        // it at the page's right edge, where its share falls past every column read: it
        // stands there instead, not moving, giving each row the same numbers
        const stands = std.math.isNan(x);
        const top: f32 = @floatFromInt(shape.window.top);
        const y_end = least_of(lower.y, @floatFromInt(shape.window.bottom));
        const last: u32 = ceil_whole(y_end);
        assert(first < last);
        assert(last <= shape.window.bottom);
        const edge: Edge = .{
            .x = if (stands) @floatFromInt(shape.width) else x,
            .across_per_row = if (stands) 0 else across_per_row,
            .y_start = most_of(upper.y, top),
            .y_end = y_end,
            .winding = if (down) 1 else -1,
            .row = first,
            .last = last,
        };
        return .{ .edge = edge, .stepped = first - page_first };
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

/// The farthest a point is taken from the page's origin, either way: from here up
/// every f32 is a whole even number (`whole_from`), so no place on a page is finer, and
/// two points within it differ by a finite number however an edge's slope multiplies
/// it. A page is far smaller.
pub const coordinate_most: f32 = whole_from;

fn within_most(point: Point) bool {
    return @abs(point.x) <= coordinate_most and @abs(point.y) <= coordinate_most;
}

/// The point `along` of the way from `start` to `end`, held within `coordinate_most`:
/// worked out from the nearer end, so an end is that end exactly.
fn on_square(start: [2]f64, end: [2]f64, along: f64) Point {
    assert(along >= 0);
    assert(along <= 1);
    var point: [2]f64 = undefined;
    for (&point, start, end) |*value, from, to| {
        const exact = if (along <= 0.5)
            from + (to - from) * along
        else
            to + (from - to) * (1 - along);
        value.* = std.math.clamp(exact, -coordinate_most, coordinate_most);
    }
    return .{ .x = @floatCast(point[0]), .y = @floatCast(point[1]) };
}

/// How many of a shape's edges reach each row, counted in one pass when it holds more
/// than a shape does (`Shape.begin_count`): from them the windows of rows each holding
/// no more are chosen (render/page_work.zig `window_from`) before any is made, so each is made
/// once. Its lists are made once for the page, a row each and one past them.
pub const RowCounts = struct {
    /// Counted, the edges whose first row each row is; summed (`sum`), those whose first
    /// row is above it.
    firsts: []u32,
    /// Counted, the edges whose rows end just above each row; summed, those ended
    /// above it.
    lasts: []u32,

    /// Counts for `height` rows, in `alloc`, which keeps them as long as they're used.
    pub fn init(alloc: std.mem.Allocator, height: u32) error{OutOfMemory}!RowCounts {
        assert(height > 0);
        const firsts = try alloc.alloc(u32, height + 1);
        errdefer alloc.free(firsts);
        const lasts = try alloc.alloc(u32, height + 1);
        return .{ .firsts = firsts, .lasts = lasts };
    }

    pub fn deinit(counts: *RowCounts, alloc: std.mem.Allocator) void {
        assert(counts.firsts.len == counts.lasts.len);
        // The last made first: a bump region takes back only what's at its end
        alloc.free(counts.lasts);
        alloc.free(counts.firsts);
        counts.* = undefined;
    }

    fn clear(counts: *RowCounts) void {
        assert(counts.firsts.len == counts.lasts.len);
        @memset(counts.firsts, 0);
        @memset(counts.lasts, 0);
    }

    /// An edge whose rows are `first` to one past `last`.
    fn add(counts: *RowCounts, first: u32, last: u32) void {
        assert(first < last);
        assert(last < counts.lasts.len);
        // Each count fits 32 bits: a page's budget, which pays a piece for each edge
        // counted, is spent long before (render/page_work.zig)
        assert(counts.firsts[first] < std.math.maxInt(u32));
        assert(counts.lasts[last] < std.math.maxInt(u32));
        counts.firsts[first] += 1;
        counts.lasts[last] += 1;
    }

    /// Each row's counts summed with those above it, so the edges any rows reach are
    /// a difference (`held`).
    pub fn sum(counts: *RowCounts) void {
        var started: u32 = 0;
        for (counts.firsts) |*first| {
            const here = first.*;
            first.* = started; // Those starting above this row
            started += here;
        }
        var ended: u32 = 0;
        for (counts.lasts) |*last| {
            ended += last.*;
            last.* = ended; // Those ended by this row
        }
        assert(started == ended); // Every edge counted starts once and ends once
    }

    /// The edges reaching rows `rows`, once summed: those starting above their bottom,
    /// less those ended by their top.
    pub fn held(counts: *const RowCounts, rows: Rows) u64 {
        assert(rows.top < rows.bottom);
        assert(rows.bottom < counts.firsts.len);
        assert(counts.lasts[rows.top] <= counts.firsts[rows.bottom]);
        return counts.firsts[rows.bottom] - counts.lasts[rows.top];
    }
};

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
        const count = cells_count(width, rows);
        const cells = try alloc.alloc(f32, count);
        errdefer alloc.free(cells);
        const marks = try alloc.alloc(u64, marks_count(count));
        return .of_cells(cells, marks, width, rows);
    }

    /// The cells a raster for shapes up to `width` wide, its band `rows` rows of it,
    /// holds.
    pub fn cells_count(width: u32, rows: u32) u32 {
        assert(width > 0);
        assert(rows > 0);
        // A screen's or a page's size: its cells fit 32 bits, as the device's do
        assert((@as(u64, width) + row_past) * rows <= std.math.maxInt(u32));
        return (width + row_past) * rows;
    }

    /// The words marking `cells` cells: a word for each whole word's cells, and one for
    /// those past them.
    pub fn marks_count(cells: u32) u32 {
        assert(cells > 0);
        return cells / (chunk_cells * word_marks) + 1;
    }

    /// A raster for shapes up to `width` wide, its band `rows` rows of it, set to that
    /// size, over `cells` and `marks`, as many as `cells_count` and `marks_count` say:
    /// whoever made them keeps them, for as long as the raster draws.
    fn of_cells(cells: []f32, marks: []u64, width: u32, rows: u32) Raster {
        assert(cells.len == cells_count(width, rows));
        assert(marks.len == marks_count(@intCast(cells.len)));
        @memset(cells, 0);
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
    /// their ends, so it's drawn once. One over (`Shape.over`) is drawn as nothing.
    /// Each row and column an edge steps through is work for the page's budget, charged
    /// band by band as it's stepped: a band the budget can't pay for is dropped unread,
    /// with the rest of the shape, as the page's time is spent. The pixels handed to the
    /// sink are work too, as `area` says the sink puts them, charged once they're drawn
    /// (a stroked frame's are its border's, not the box it reaches), with the cells read
    /// to find them.
    pub fn draw(raster: *Raster, shape: *Shape, rule: Rule, area: AreaWork, sink: anytype) void {
        assert(raster.between_shapes());
        assert(shape.width == raster.width);
        assert(shape.height == raster.height);
        if (shape.over != null) return;
        var counted: Counted(@TypeOf(sink)) = .of(sink, area);
        var cells_read: u64 = 0;
        var from = shape.top;
        // Each band at least a row further down: no more bands than rows
        for (0..raster.height) |_| {
            if (from >= shape.bottom) break;
            raster.band_top = from;
            raster.band_end = from + @min(raster.band_rows, shape.bottom - from);
            if (!raster.step_edges(shape)) break; // The page's time spent: dropped
            cells_read += raster.read_band(rule, &counted);
            from = raster.band_end;
        } else assert(from >= shape.bottom);
        raster.band_top = 0;
        raster.band_end = 0;
        if (shape.over == null) shape.charge_drawn(counted.work + cells_read * cell_work);
        assert(raster.between_shapes());
    }

    /// Starts a band of rows `rows`, which a band holds, for a shape whose edges there
    /// are more than a shape holds, added batch by batch (`batch_add`) and then read
    /// once (`batch_read`): the cells add up every batch's coverage as one shape's.
    pub fn batch_begin(raster: *Raster, rows: Rows) void {
        assert(raster.between_shapes());
        assert(rows.top < rows.bottom);
        assert(rows.count() <= raster.band_rows);
        assert(rows.bottom <= raster.height);
        raster.band_top = rows.top;
        raster.band_end = rows.bottom;
    }

    /// A batch of a shape's edges, made for the band's rows (`Shape.begin_batch`),
    /// stepped into the band: false when the page's budget can't pay, the band then
    /// dropped unread.
    pub fn batch_add(raster: *Raster, shape: *Shape) bool {
        assert(raster.band_top < raster.band_end);
        assert(shape.window.top == raster.band_top);
        assert(shape.window.bottom == raster.band_end);
        // Its edges filled the room, or it's the last: either way all are stepped
        if (shape.over) |over| assert(over == .edges_full);
        if (raster.step_edges(shape)) return true;
        raster.band_top = 0;
        raster.band_end = 0;
        assert(raster.between_shapes());
        return false;
    }

    /// The band its batches were added to emptied unread: a batch ran out of the page's
    /// time as it was made.
    pub fn batch_drop(raster: *Raster) void {
        assert(raster.band_top < raster.band_end);
        raster.drop_band();
        raster.band_top = 0;
        raster.band_end = 0;
        assert(raster.between_shapes());
    }

    /// The band its batches were added to read into `sink` by `rule`, its pixels
    /// charged as `draw` charges them to `shape`, the last batch, and every cell nothing
    /// again after.
    pub fn batch_read(
        raster: *Raster,
        shape: *Shape,
        rule: Rule,
        area: AreaWork,
        sink: anytype,
    ) void {
        assert(raster.band_top < raster.band_end);
        assert(shape.over == null); // The last batch, holding the rest
        var counted: Counted(@TypeOf(sink)) = .of(sink, area);
        const cells_read = raster.read_band(rule, &counted);
        raster.band_top = 0;
        raster.band_end = 0;
        shape.charge_drawn(counted.work + cells_read * cell_work);
        assert(raster.between_shapes());
    }

    /// Each of `shape`'s edges stepped through the band, the work charged to the page's
    /// budget: false, the band's cells emptied unread and the shape over, when what's
    /// left can't pay. Each edge's work is counted as it's stepped, so it's stopped at
    /// the first past what's left. A batch's shape may be over for its room filled.
    fn step_edges(raster: *Raster, shape: *Shape) bool {
        assert(raster.band_top < raster.band_end);
        if (shape.over) |over| assert(over == .edges_full);
        const left = shape.work_left();
        var work: u64 = 0;
        for (shape.edges.items) |*edge| {
            work += raster.step(edge);
            if (work > left) break;
        }
        if (shape.paid(work)) return true;
        raster.drop_band();
        return false;
    }

    /// The band's cells emptied without reading them: a band whose edges were stepped
    /// in part, as the page's time ran out.
    fn drop_band(raster: *Raster) void {
        assert(raster.band_top < raster.band_end);
        if (raster.left < raster.right) {
            const right = @min(raster.right, raster.stride());
            for (raster.band_top..raster.band_end) |row| {
                const at: u32 = @intCast((row - raster.band_top) * raster.stride());
                @memset(raster.cells[at + raster.left .. at + right], 0);
            }
            const count = (raster.band_end - raster.band_top) * raster.stride();
            @memset(raster.marks[0..@intCast(div_ceil(u64, count, chunk_cells * word_marks))], 0);
        }
        raster.untouched_columns();
        assert(raster.left == raster.width);
    }

    /// Edge `edge`'s share of the band's rows: down from the row it reached, as a
    /// whole page's buffer steps it, so its rows in the band get the same x. The work
    /// it took: `row_work` a row, and `column_work` for the column it starts in and each
    /// it crosses on the page, as it runs one way.
    fn step(raster: *Raster, edge: *Edge) u64 {
        assert(edge.last <= raster.height);
        if (edge.row >= edge.last or edge.row >= raster.band_end) return 0; // Done, or below
        assert(edge.row >= raster.band_top); // Stepped through every band above
        const stop = @min(edge.last, raster.band_end);
        const rows: u64 = stop - edge.row;
        const column_from = raster.column_of(edge.x);
        // Worked out once an edge, not once a row: the page's width as a span holds x
        // to it, where each row starts in the cells, and the row's top, whole numbers
        // all, so each step down is exact
        const page_width: f32 = @floatFromInt(raster.width);
        const row_cells = raster.stride();
        var row_at = (edge.row - raster.band_top) * row_cells;
        var y: f32 = @floatFromInt(edge.row);
        // Every row's cells in the band's, so a span reaches them unchecked
        assert((stop - raster.band_top) * row_cells <= raster.cells.len);
        // Numbers all, as `Shape.edge_of` makes them: so is every x stepped from them,
        // its rise above nothing and its slope one way (`least_of`)
        assert(!std.math.isNan(edge.x));
        assert(!std.math.isNan(edge.y_start));
        assert(!std.math.isNan(edge.y_end));
        // Each x held to the page once, each row's ends then the lesser and the greater
        // of its top's and its foot's: held, as holding keeps their order
        var held = on_page(edge.x, page_width);
        while (edge.row < stop) : (edge.row += 1) {
            const rise = least_of(y + 1, edge.y_end) - most_of(y, edge.y_start);
            const x_next = edge.x + edge.across_per_row * rise;
            const held_next = on_page(x_next, page_width);
            const signed_height = rise * edge.winding;
            if (held_next < held) {
                raster.span(row_at, held_next, held, signed_height);
            } else {
                raster.span(row_at, held, held_next, signed_height);
            }
            edge.x = x_next;
            held = held_next;
            row_at += row_cells;
            y += 1;
        }
        const column_to = raster.column_of(edge.x);
        const columns = @max(column_from, column_to) - @min(column_from, column_to);
        assert(columns <= raster.width);
        return rows * row_work + (columns + 1) * column_work;
    }

    /// The column `x`, a number, falls in, held to the page as `step` holds it.
    fn column_of(raster: *const Raster, x: f32) u32 {
        const page_width: f32 = @floatFromInt(raster.width);
        // Kept on the page, so not below 0: a whole conversion is its floor
        const column: u32 = @intFromFloat(on_page(x, page_width));
        assert(column <= raster.width);
        return column;
    }

    /// One band row's share of an edge running across it from `x0` to `x1`, the lesser
    /// first, both held to the page (`on_page`), `signed_height` its signed height there:
    /// the row's cells from `row_at`. The row's cells are in the band's, which `step`
    /// asserts once an edge, and each cell added to is one of the row's, as x is held
    /// to the page and a row has `row_past` cells past it.
    fn span(raster: *Raster, row_at: u32, x0: f32, x1: f32, signed_height: f32) void {
        // Not below 0, as held: a whole conversion is its floor
        const cells = raster.cells.ptr + row_at;
        const x0_whole: u32 = @intFromFloat(x0);
        const x0_floor: f32 = @floatFromInt(x0_whole);
        raster.left = @min(raster.left, x0_whole);
        // Within one pixel, its ceiling at most the next whole number: as `x1` is no
        // less than that pixel's left, its ceiling is one more unless it lies there
        if (x1 <= x0_floor + 1) {
            const x1_whole = x0_whole + @intFromBool(x1 > x0_floor);
            raster.right = @max(raster.right, x1_whole + row_past); // The cells it may reach
            raster.mark_pair(row_at + x0_whole); // Its pixel's cell and the one after
            // Its share by where the edge crosses it on average
            const middle = 0.5 * (x0 + x1) - x0_floor;
            cells[x0_whole] += signed_height - signed_height * middle;
            cells[x0_whole + 1] += signed_height * middle;
            return;
        }
        const x1_whole: u32 = ceil_whole(x1);
        assert(x1_whole <= raster.width);
        assert(x1_whole > x0_whole + 1);
        raster.right = @max(raster.right, x1_whole + row_past); // The cells its share may reach
        raster.mark(row_at + x0_whole, row_at + x1_whole); // The cells added to below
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

    /// Marks the chunks holding cell `first` of `cells` and the one after it: one
    /// chunk, or two where `first` ends one.
    fn mark_pair(raster: *Raster, first: u32) void {
        assert(first + 1 < raster.cells.len);
        const chunk = first / chunk_cells;
        const next = (first + 1) / chunk_cells;
        assert(next - chunk <= 1);
        const bit: u6 = @truncate(chunk); // Its place in its word: the low bits
        const next_bit: u6 = @truncate(next);
        raster.marks[chunk / word_marks] |= @as(u64, 1) << bit;
        raster.marks[next / word_marks] |= @as(u64, 1) << next_bit;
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
    /// then its columns untouched again for the next band. The cells it read.
    fn read_band(raster: *Raster, rule: Rule, sink: anytype) u64 {
        assert(raster.band_top < raster.band_end);
        assert(raster.band_end - raster.band_top <= raster.band_rows);
        var cells_read: u64 = 0;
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
                cells_read += raster.read_row(at, end, @intCast(row), rule, sink);
                @memset(raster.cells[at + end .. at + right], 0);
            }
            // Every mark lies in the band's cells, the rest nothing already: the words
            // holding them cleared whole
            const count = (raster.band_end - raster.band_top) * raster.stride();
            @memset(raster.marks[0..@intCast(div_ceil(u64, count, chunk_cells * word_marks))], 0);
        }
        raster.untouched_columns();
        return cells_read;
    }

    /// Row `row`'s cells, from `at` in `cells`, summed from the touched columns' left
    /// to `end` into coverage, run by run into `sink`, each cleared as it's read. The
    /// cells it read.
    fn read_row(raster: *Raster, at: u32, end: u32, row: u32, rule: Rule, sink: anytype) u32 {
        assert(raster.left <= end);
        assert(end <= raster.width);
        const cells = raster.cells[at..][0..end];
        var sum: f32 = 0;
        var x = raster.next_cell(cells, at, raster.left);
        var cells_read: u32 = @min(x - raster.left, cells_passed_most);
        while (x < end) {
            sum += cells[x];
            cells[x] = 0;
            const to = raster.next_cell(cells, at, x + 1);
            cells_read += @min(to - x, cells_passed_most);
            const coverage = cover(sum, rule);
            if (coverage >= coverage_least) sink.run(x, to, row, coverage);
            x = to;
        }
        return cells_read;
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

/// A byte of coverage when the pixel is covered whole.
pub const coverage_full = std.math.maxInt(u8);
/// A byte's most, as a page's bytes hold both grays and shares: white, or a pixel
/// covered whole. And the values a byte takes.
pub const byte_full = std.math.maxInt(u8);
pub const byte_values = byte_full + 1;

/// Writes a shape's coverage as the raster gives it, a byte a pixel, rounded to the
/// nearest of `coverage_full` steps, into a bitmap cleared before it: a PDF's letter
/// (render/letters.zig), a font's glyph (truetype.zig `glyph_bitmap`).
pub const Capture = struct {
    bytes: []u8,
    width: u32,

    pub fn run(capture: *Capture, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(coverage <= 1);
        const byte: u8 = @intCast(round_whole(coverage * coverage_full));
        @memset(capture.bytes[y * capture.width ..][x0..x1], byte);
    }

    /// The bitmap's pixels: past its right edge only a sum's rounding is left, which covers
    /// nothing. None for a letter that inks nothing, a space's.
    pub fn bounds(capture: *const Capture) Box {
        const height: u32 = @intCast(capture.bytes.len / @max(capture.width, 1));
        assert(height * capture.width == capture.bytes.len);
        return .{ .x0 = 0, .y0 = 0, .x1 = capture.width, .y1 = height };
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

/// The pixels a box from `low` to `high`, its least and most corners in device pixels,
/// touches: from the one its least corner falls in to one past the one its most corner
/// falls in, kept within `width` by `height`, the edge of what's drawn. A box past an
/// edge touches none: its sides meet there.
pub fn covering_box(low: [2]f32, high: [2]f32, width: u32, height: u32) Box {
    const box: Box = .{
        .x0 = pixel_in(low[0], width),
        .y0 = pixel_in(low[1], height),
        .x1 = pixel_past(high[0], width),
        .y1 = pixel_past(high[1], height),
    };
    assert(box.x1 <= width);
    assert(box.y1 <= height);
    return box;
}

/// The pixel a device coordinate falls in, kept from 0 to `most_pixel`, the edge of
/// what's drawn: past it nothing is.
fn pixel_in(value: f32, most_pixel: u32) u32 {
    if (!(value > 0)) return 0;
    if (!(value < @as(f32, @floatFromInt(most_pixel)))) return most_pixel;
    // Between 0 and a page's size, so a whole conversion is its floor
    const pixel: u32 = @intFromFloat(value);
    assert(pixel < most_pixel);
    return pixel;
}

/// One past the pixel a device coordinate falls in, kept from 0 to `most_pixel`, the
/// edge of what's drawn: before 0 none is.
fn pixel_past(value: f32, most_pixel: u32) u32 {
    if (!(value >= 0)) return 0;
    if (!(value < @as(f32, @floatFromInt(most_pixel)))) return most_pixel;
    // Between 0 and a page's size, so a whole conversion is its floor
    const past = @as(u32, @intFromFloat(value)) + 1;
    assert(past >= 1);
    assert(past <= most_pixel);
    return past;
}

/// The box from `low` to `high`, its least and most corners in device pixels, its sides
/// moved to the nearest edges between pixels, kept within `width` by `height`.
pub fn nearest_box(low: [2]f32, high: [2]f32, width: u32, height: u32) Box {
    const box: Box = .{
        .x0 = nearest_edge(low[0], width),
        .y0 = nearest_edge(low[1], height),
        .x1 = nearest_edge(high[0], width),
        .y1 = nearest_edge(high[1], height),
    };
    assert(box.x1 <= width);
    assert(box.y1 <= height);
    return box;
}

/// The edge between pixels nearest a device coordinate, kept from 0 to `most_pixel`,
/// the edge of what's drawn.
fn nearest_edge(value: f32, most_pixel: u32) u32 {
    if (!(value > 0)) return 0;
    if (!(value < @as(f32, @floatFromInt(most_pixel)))) return most_pixel;
    const edge = round_whole(value);
    assert(edge <= most_pixel);
    return edge;
}

/// Byte `below` moved toward `toward` by `share` of the way, from 0 to 1, rounded to the
/// nearest. Inline, and its share the caller's to assert: it's each pixel's.
pub inline fn moved(below: u8, toward: u8, share: f32) u8 {
    const from: f32 = @floatFromInt(below);
    const to: f32 = @floatFromInt(toward);
    // Between the two, so not below 0
    return @intCast(round_whole(from + (to - from) * share));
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

/// `x`, a number, held to the page from 0 to `page_width`, as `std.math.clamp` holds it.
fn on_page(x: f32, page_width: f32) f32 {
    return most_of(0, least_of(x, page_width));
}

/// `least(first, second)` for a `first` that's a number, the very same: one compare,
/// where a NaN `second` gives `first` as it does there.
fn least_of(first: f32, second: f32) f32 {
    return if (second < first) second else first;
}

/// `most(first, second)` for a `first` that's a number, the very same.
fn most_of(first: f32, second: f32) f32 {
    return if (second > first) second else first;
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

/// The edges a test's shape holds.
const test_edges_max = 1 << 10;
/// The work a test's budget starts with: more than any test's shapes take.
const test_work_max = 1 << 30;

/// A test's shape, `width` by `height`, room for `test_edges_max` edges made in `alloc`:
/// let go of with `shape.edges.deinit(alloc)`.
fn test_shape(alloc: std.mem.Allocator, width: u32, height: u32, budget: *Budget) !Shape {
    const room = try alloc.alloc(Edge, test_edges_max);
    return .init(room, width, height, budget);
}

/// Polygons, each closed, added to `shape`.
fn add_polygons(shape: *Shape, polygons: []const []const Point) void {
    assert(polygons.len > 0);
    for (polygons) |points| {
        for (points, 0..) |point, index| shape.line(point, points[(index + 1) % points.len]);
    }
}

/// Polygons, each closed, as a test's shape for `raster`, in `alloc`, its work charged to
/// `budget`.
fn shape_of(
    alloc: std.mem.Allocator,
    raster: *const Raster,
    polygons: []const []const Point,
    budget: *Budget,
) !Shape {
    assert(polygons.len > 0);
    var shape = try test_shape(alloc, raster.width, raster.height, budget);
    assert(shape.budget == budget);
    add_polygons(&shape, polygons);
    return shape;
}

fn draw_polygons(
    raster: *Raster,
    polygons: []const []const Point,
    rule: Rule,
    sink: anytype,
) !void {
    assert(raster.between_shapes());
    var budget: Budget = .unlimited; // A test's: no page pays for it
    var shape = try shape_of(std.testing.allocator, raster, polygons, &budget);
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
    var sink: Capture = .{ .bytes = &pixels, .width = 8 };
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
    var sink: Capture = .{ .bytes = &pixels, .width = 10 };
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
    var sink: Capture = .{ .bytes = &pixels, .width = 4 };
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
    var sink: Capture = .{ .bytes = &pixels, .width = 4 };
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

    /// Every run's, wherever it lies.
    pub fn bounds(_: *const RunList) Box {
        const past = std.math.maxInt(u32);
        return .{ .x0 = 0, .y0 = 0, .x1 = past, .y1 = past };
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
    // Not a size: a test's random frame on a test's page, not the screen's layout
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
        var budget: Budget = .unlimited;
        var shape = try shape_of(std.testing.allocator, &raster, &polygons, &budget);
        defer shape.edges.deinit(std.testing.allocator);
        const rule: Rule = if (rand.boolean()) .nonzero else .even_odd;
        if (shape.top >= shape.bottom) continue;
        // As `draw` does it, its one band read cell by cell before it's read
        raster.band_top = shape.top;
        raster.band_end = shape.bottom;
        for (shape.edges.items) |*edge| _ = raster.step(edge);
        var want: RunList = .{};
        defer want.deinit();
        runs_of_every_cell(&raster, rule, &want);
        var got: RunList = .{};
        defer got.deinit();
        _ = raster.read_band(rule, &got);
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
        var budget: Budget = .unlimited;
        var shape = try shape_of(alloc, &raster, &polygons, &budget);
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
    // Its two upright sides are made, its two flat ones looked at: room for three of
    // its four edges
    const square = [_]Point{
        .{ .x = 2, .y = 2 }, .{ .x = 6, .y = 2 }, .{ .x = 6, .y = 6 }, .{ .x = 2, .y = 6 },
    };
    var budget: Budget = .{ .left = 2 * edge_work_passed + edge_work_made };
    var shape = try test_shape(alloc, 8, 8, &budget);
    defer shape.edges.deinit(alloc);
    add_polygons(&shape, &.{&square});
    try std.testing.expectEqual(@as(?Over, .work_spent), shape.over);
    var pixels: [64]u8 = @splat(0);
    var sink: Capture = .{ .bytes = &pixels, .width = 8 };
    raster.draw(&shape, .nonzero, .blended, &sink);
    try std.testing.expect(std.mem.allEqual(u8, &pixels, 0)); // Not drawn half closed
    shape.begin(shape.whole(), .each_edge);
    shape.line(square[0], square[1]);
    try std.testing.expectEqual(@as(?Over, .work_spent), shape.over); // Nor any after it
}

test "an edge's work is its making, then its rows and columns as it's stepped" {
    const alloc = std.testing.allocator;
    var raster = try Raster.init(alloc, 40, 30);
    defer raster.deinit(alloc);
    var budget: Budget = .{ .left = test_work_max };
    var shape = try test_shape(alloc, 40, 30, &budget);
    defer shape.edges.deinit(alloc);
    // From above the page to below it, across past its right edge: made, a few pieces
    shape.line(.{ .x = 10, .y = -10 }, .{ .x = 90, .y = 50 });
    try std.testing.expectEqual(@as(u64, edge_work_made), test_work_max - budget.left);
    // Stepped, the column it starts in, its rows on the page, and the
    // columns it crosses there: from 23 and a third, where it enters the page's rows,
    // to the page's right edge
    var pixels: [40 * 30]u8 = @splat(0);
    var sink: Capture = .{ .bytes = &pixels, .width = 40 };
    var counted: Counted(*Capture) = .of(&sink, .stored);
    raster.band_top = 0;
    raster.band_end = 30;
    const before = budget.left;
    try std.testing.expect(raster.step_edges(&shape));
    const stepped = before - budget.left;
    _ = raster.read_band(.nonzero, &counted);
    raster.band_end = 0;
    const columns = 1 + (40 - 23);
    try std.testing.expectEqual(@as(u64, 30 * row_work + columns * column_work), stepped);
    // A square's four edges, then its pixels as it's drawn
    shape.begin(shape.whole(), .each_edge);
    const square = [_]Point{
        .{ .x = 2, .y = 2 }, .{ .x = 12, .y = 2 }, .{ .x = 12, .y = 22 }, .{ .x = 2, .y = 22 },
    };
    const start = budget.left;
    add_polygons(&shape, &.{&square});
    const made = start - budget.left;
    try std.testing.expectEqual(2 * edge_work_passed + 2 * edge_work_made, made);
    // Its sides' rows, and its pixels as they're handed on: blended, each its 10 by 20
    // inside, in a run a row with its cells read, and stored, a run at once
    raster.draw(&shape, .nonzero, .blended, &sink);
    const sides = 2 * (column_work + 20 * row_work); // Upright: no column crossed
    const blended = start - budget.left - made - sides;
    const reading = 20 * (run_work + 40 * cell_work);
    try std.testing.expect(blended > 10 * 20 * blended_work);
    try std.testing.expect(blended <= 10 * 20 * blended_work + reading);
    try std.testing.expectEqual(@as(u8, 255), pixels[10 * 40 + 5]);
    const again = budget.left;
    shape.begin(shape.whole(), .each_edge);
    add_polygons(&shape, &.{&square});
    raster.draw(&shape, .nonzero, .stored, &sink);
    const stored = again - budget.left - made - sides;
    try std.testing.expectEqual(10 * 20 * (blended_work - stored_work), blended - stored);
}

test "a row of more edges than a shape holds, drawn in batches, is drawn as in one" {
    const alloc = std.testing.allocator;
    const width = 57;
    const height = 9;
    var raster = try Raster.init(alloc, width, height);
    defer raster.deinit(alloc);
    var prng = std.Random.DefaultPrng.init(0x6261746368);
    const rand = prng.random();
    // A room of a few edges, so each row's edges take several batches
    const small = try alloc.alloc(Edge, 3);
    var unlimited: Budget = .unlimited;
    var batched: Shape = .init(small, width, height, &unlimited);
    defer batched.edges.deinit(alloc);
    var whole = try test_shape(alloc, width, height, &unlimited);
    defer whole.edges.deinit(alloc);
    for (0..100) |_| {
        var points: [11]Point = undefined;
        const polygons = random_shape(rand, width, height, &points);
        for (0..height) |top| {
            const row: Rows = .{ .top = @intCast(top), .bottom = @intCast(top + 1) };
            whole.begin(row, .each_edge);
            add_polygons(&whole, &polygons);
            var want: RunList = .{};
            defer want.deinit();
            raster.draw(&whole, .nonzero, .blended, &want);
            var got: RunList = .{};
            defer got.deinit();
            raster.batch_begin(row);
            var skip: u64 = 0;
            for (0..test_edges_max) |_| {
                batched.begin_batch(row, skip);
                add_polygons(&batched, &polygons);
                try std.testing.expect(raster.batch_add(&batched));
                if (batched.over == null) break;
                skip += batched.edges.items.len;
            } else return error.TestUnexpectedResult;
            raster.batch_read(&batched, .nonzero, .blended, &got);
            try std.testing.expectEqualSlices([3]u32, want.runs.items, got.runs.items);
            try std.testing.expectEqualSlices(f32, want.coverages.items, got.coverages.items);
            try expect_empty(&raster);
        }
    }
}

test "points near the largest a float holds are brought in along their edges" {
    const alloc = std.testing.allocator;
    var raster = try Raster.init(alloc, 40, 40);
    defer raster.deinit(alloc);
    // The half of the page left of its diagonal, as a triangle whose corners lie a
    // hundred pixels past it and one whose corners lie near the largest float: once,
    // their differences overflowed, and the edges were drawn from numbers no edge has
    const far = std.math.floatMax(f32) * 0.75;
    const near_triangle = [_]Point{
        .{ .x = -100, .y = -100 }, .{ .x = 100, .y = 100 }, .{ .x = -100, .y = 100 },
    };
    const far_triangle = [_]Point{
        .{ .x = -far, .y = -far }, .{ .x = far, .y = far }, .{ .x = -far, .y = far },
    };
    var want: RunList = .{};
    defer want.deinit();
    try draw_polygons(&raster, &.{&near_triangle}, .nonzero, &want);
    var got: RunList = .{};
    defer got.deinit();
    try draw_polygons(&raster, &.{&far_triangle}, .nonzero, &got);
    try std.testing.expect(want.runs.items.len >= 40);
    try std.testing.expectEqualSlices([3]u32, want.runs.items, got.runs.items);
    try std.testing.expectEqualSlices(f32, want.coverages.items, got.coverages.items);
    try expect_empty(&raster);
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
        const floor: u32 = @intFromFloat(@floor(value));
        const covered = covering_box(.{ value, value }, .{ value, value }, 300, 300);
        try std.testing.expectEqual(floor, covered.x0);
        try std.testing.expectEqual(@min(300, floor + 1), covered.x1);
        const nearest = nearest_box(.{ value, value }, .{ value, value }, 300, 300);
        try std.testing.expectEqual(@min(300, round_whole(value)), nearest.x0);
        const wrapped = @mod(value, 7);
        try std.testing.expectEqual(cover(wrapped, .even_odd), cover_by_mod(wrapped));
    }
    const nan = std.math.nan(f32);
    try std.testing.expectEqual(@as(f32, 3), least(nan, 3));
    try std.testing.expectEqual(@as(f32, 3), least(3, nan));
    try std.testing.expectEqual(@as(f32, 3), most(nan, 3));
    try std.testing.expectEqual(@as(f32, 3), most(3, nan));
    try std.testing.expectEqual(@as(f32, 1), cover(nan, .nonzero)); // As `@min(nan, 1)`
    const unknown = nearest_box(.{ nan, nan }, .{ nan, nan }, 300, 300);
    try std.testing.expectEqual(Box{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 }, unknown);
    // Past an edge a box touches nothing: its sides meet there
    const past = covering_box(.{ 1e30, -2 }, .{ 2e30, -1 }, 300, 300);
    try std.testing.expectEqual(Box{ .x0 = 300, .y0 = 0, .x1 = 300, .y1 = 0 }, past);
}

/// The even-odd coverage as `@mod` gives it, which `cover` matches.
fn cover_by_mod(sum: f32) f32 {
    const past_even = @mod(sum, 2);
    return if (past_even > 1) 2 - past_even else past_even;
}
