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
//! A page's shapes make at most `page_work_max` pieces of work between them (an edge,
//! a step along a dash pattern): past it, the rest of its shapes are passed over. One
//! shape holds at most `shape_edges_max` edges: past it, that shape is. So a page of
//! millions of dashes, or of millions of shapes, is drawn in bounded time and memory.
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

/// The most work one page's shapes make between them, each edge added and each step
/// along a dash pattern a piece: past it the rest of its shapes are passed over. Eighty
/// times the busiest page of a 219-page book (51 thousand edges), and past the busiest
/// of the pdf.js test corpus (3.6 million, a page of paths made to test speed): a few
/// seconds of drawing on a Paperwhite at the most.
pub const page_work_max: u32 = 1 << 22;
/// The most edges one shape holds: past it the shape is passed over. Thirty times the
/// largest shape of that book (7.7 thousand edges); 7 MB of edges, which a page's work
/// memory holds with room. A page of 3000 lines dashed a thousandth of a unit at a
/// time, which once took seconds a draw, passes it in a few milliseconds.
pub const shape_edges_max: u32 = 1 << 18;

comptime {
    assert(chunk_cells > 0);
    assert(std.math.isPowerOfTwo(chunk_cells)); // A chunk's place is a shift away
    assert(word_marks == 1 << @bitSizeOf(u6)); // A mark's place in its word is a u6
    assert(coverage_least * std.math.maxInt(u8) < 0.5);
    assert(shape_edges_max <= page_work_max); // A shape is some of a page's work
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

/// A shape as its edges, added once (`line`) and drawn band by band (`Raster.draw`), in
/// a page's memory, and the page's budget of work (`page_work_max`): made for each
/// page, its list emptied for each shape (`begin`).
pub const Shape = struct {
    work: std.mem.Allocator,
    edges: std.ArrayList(Edge) = .empty,
    /// The size drawn in: a page's, as its raster is set to.
    width: u32,
    height: u32,
    /// The rows the edges reach: from `top` to one past `bottom`, none while `top` is
    /// at the height.
    top: u32,
    bottom: u32,
    /// The least and most across any edge reaches, on the page.
    left: f32,
    right: f32,
    /// Work the page may still make.
    work_left: u32 = page_work_max,
    /// The page's budget ran out as the shape was made, or the shape's edges past
    /// `shape_edges_max`: drawn as nothing.
    over: bool = false,

    /// A page's shapes, `width` by `height` pixels, their edges in `work`.
    pub fn init(work: std.mem.Allocator, width: u32, height: u32) Shape {
        assert(width > 0);
        assert(height > 0);
        var s: Shape = .{
            .work = work,
            .width = width,
            .height = height,
            .top = undefined,
            .bottom = undefined,
            .left = undefined,
            .right = undefined,
        };
        s.begin();
        return s;
    }

    /// Emptied for the next shape, the page's budget as it's left.
    pub fn begin(s: *Shape) void {
        s.edges.clearRetainingCapacity();
        s.top = s.height;
        s.bottom = 0;
        s.left = @floatFromInt(s.width);
        s.right = 0;
        s.over = false;
        assert(s.work_left <= page_work_max);
    }

    /// Whether `count` more pieces of work fit the page's budget, taken from it when
    /// they do, and the shape isn't over; when they don't, the shape and the rest of the
    /// page are over, drawn as nothing.
    pub fn spend(s: *Shape, count: u32) bool {
        if (s.over) return false;
        if (count > s.work_left) {
            s.over = true;
            s.work_left = 0;
            return false;
        }
        s.work_left -= count;
        assert(s.work_left <= page_work_max);
        return true;
    }

    /// Adds the edge from `a` to `b`: none for one that sweeps no area in the page's
    /// rows. One beside the page is kept: its winding is read across the row, and one
    /// past the right edge carries the row's reading to that edge.
    pub fn line(s: *Shape, a: Point, b: Point) error{OutOfMemory}!void {
        if (!s.spend(1)) return;
        if (s.edges.items.len == shape_edges_max) {
            s.over = true; // Too many to hold: this shape alone passed over
            return;
        }
        if (!finite(a) or !finite(b)) return; // A point no number gives: nothing drawn
        if (a.y == b.y) return; // A horizontal edge sweeps no area
        const down = a.y < b.y;
        const p0 = if (down) a else b;
        const p1 = if (down) b else a;
        const h: f32 = @floatFromInt(s.height);
        const w: f32 = @floatFromInt(s.width);
        if (p1.y <= 0 or p0.y >= h) return; // Above or below the page
        const y_start = most(p0.y, 0);
        const y_end = least(p1.y, h);
        const across_per_row = (p1.x - p0.x) / (p1.y - p0.y);
        // Both within the page, so not below 0: a whole conversion is their floor
        const first: u32 = @intFromFloat(y_start);
        const last: u32 = ceil_whole(y_end);
        assert(first < last);
        assert(last <= s.height);
        s.top = @min(s.top, first);
        s.bottom = @max(s.bottom, last);
        s.left = least(s.left, most(least(p0.x, p1.x), 0));
        s.right = most(s.right, least(most(p0.x, p1.x), w));
        try s.edges.append(s.work, .{
            .x = p0.x + (y_start - p0.y) * across_per_row,
            .across_per_row = across_per_row,
            .y_start = y_start,
            .y_end = y_end,
            .winding = if (down) 1 else -1,
            .row = first,
            .last = last,
        });
    }

    /// The pixels the shape's coverage may reach: its edges' rows, and their columns
    /// with the two cells past them an edge's share falls in. None for no edges.
    pub fn reach(s: *const Shape) ?Box {
        if (s.top >= s.bottom) return null;
        assert(s.left <= s.right);
        // Both on the page, so not below 0: a whole conversion is a floor
        const box: Box = .{
            .x0 = @intFromFloat(s.left),
            .y0 = s.top,
            .x1 = @min(s.width, ceil_whole(s.right) + row_past),
            .y1 = s.bottom,
        };
        assert(box.x0 <= box.x1);
        return box;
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
        var r: Raster = .{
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
        r.resize(width, rows);
        assert(r.band_rows == rows);
        return r;
    }

    /// Lets go of the cells, made in `alloc` by `init`.
    pub fn deinit(r: *Raster, alloc: std.mem.Allocator) void {
        assert(r.cells.len > 0);
        assert(r.marks.len > 0);
        alloc.free(r.marks);
        alloc.free(r.cells);
        r.* = undefined;
    }

    /// Whether a row `width` wide fits the cells made.
    pub fn holds(r: *const Raster, width: u32) bool {
        assert(width > 0);
        return @as(u64, width) + row_past <= r.cells.len;
    }

    /// Whether it's between shapes, every cell nothing, ready for the next.
    pub fn between_shapes(r: *const Raster) bool {
        return r.band_top == r.band_end and r.left == r.width;
    }

    /// Set to draw `width` by `height` from now on, between shapes: every cell is
    /// nothing then, so the rows of the new size start empty. A band holds as many rows
    /// of the new width as the cells do.
    pub fn resize(r: *Raster, width: u32, height: u32) void {
        assert(r.holds(width));
        assert(height > 0);
        assert(r.band_top == r.band_end); // Between shapes: no band drawn
        r.width = width;
        r.height = height;
        r.band_rows = @intCast(r.cells.len / r.stride());
        r.untouched_columns();
        assert(r.band_rows > 0);
    }

    fn untouched_columns(r: *Raster) void {
        r.left = r.width;
        r.right = 0;
    }

    fn stride(r: *const Raster) u32 {
        return r.width + row_past;
    }

    /// Draws `shape`, made for this size, into `sink` by `rule`, band by band down the
    /// rows it reaches, each edge carried on from the band above. The sink takes runs
    /// of pixels of one coverage (`run(x0, x1, y, coverage)`), at least
    /// `coverage_least`, row by row down the shape: a run is a pixel and the empty
    /// cells after it, which leave the sum, so the coverage, as it was. Every cell is
    /// nothing again after, ready for the next shape; the shape's edges are stepped to
    /// their ends, so it's drawn once. One past the page's budget is drawn as nothing.
    pub fn draw(r: *Raster, shape: *Shape, rule: Rule, sink: anytype) void {
        assert(r.between_shapes());
        assert(shape.width == r.width);
        assert(shape.height == r.height);
        if (shape.over) return;
        var from = shape.top;
        // Each band at least a row further down: no more bands than rows
        for (0..r.height) |_| {
            if (from >= shape.bottom) break;
            r.band_top = from;
            r.band_end = from + @min(r.band_rows, shape.bottom - from);
            for (shape.edges.items) |*edge| r.step(edge);
            r.read_band(rule, sink);
            from = r.band_end;
        } else assert(from >= shape.bottom);
        r.band_top = 0;
        r.band_end = 0;
        assert(r.between_shapes());
    }

    /// Edge `edge`'s share of the band's rows: down from the row it reached, as a
    /// whole page's buffer steps it, so its rows in the band get the same x.
    fn step(r: *Raster, edge: *Edge) void {
        assert(edge.last <= r.height);
        if (edge.row >= edge.last or edge.row >= r.band_end) return; // Done, or below
        assert(edge.row >= r.band_top); // Stepped through every band above
        const stop = @min(edge.last, r.band_end);
        while (edge.row < stop) : (edge.row += 1) {
            const y: f32 = @floatFromInt(edge.row);
            const dy = least(y + 1, edge.y_end) - most(y, edge.y_start);
            const x_next = edge.x + edge.across_per_row * dy;
            r.span(edge.row - r.band_top, edge.x, x_next, dy * edge.winding);
            edge.x = x_next;
        }
    }

    /// One band row's share of an edge running from `xa` to `xb` across it, `d` its
    /// signed height there.
    fn span(r: *Raster, row: u32, xa: f32, xb: f32, d: f32) void {
        assert(row < r.band_end - r.band_top);
        const w: f32 = @floatFromInt(r.width);
        // Each kept on the page, as `std.math.clamp` keeps it, so not below 0: a whole
        // conversion is its floor
        const x0 = most(0, least(least(xa, xb), w));
        const x1 = most(0, least(most(xa, xb), w));
        const cells = r.cells[row * r.stride() ..][0..r.stride()];
        const x0_whole: u32 = @intFromFloat(x0);
        const x0_floor: f32 = @floatFromInt(x0_whole);
        const x1_whole: u32 = ceil_whole(x1);
        assert(x1_whole <= r.width);
        r.left = @min(r.left, x0_whole);
        r.right = @max(r.right, x1_whole + row_past); // The cells its share may reach
        // The cells added to below: `x0_whole` and the one after it, or up to `x1_whole`
        const row_at = row * r.stride();
        r.mark(row_at + x0_whole, row_at + @max(x0_whole + 1, x1_whole));
        if (x1_whole <= x0_whole + 1) {
            // Within one pixel: its share by where the edge crosses it on average
            const mid = 0.5 * (x0 + x1) - x0_floor;
            cells[x0_whole] += d - d * mid;
            cells[x0_whole + 1] += d * mid;
            return;
        }
        const s = 1 / (x1 - x0);
        const x0_part = x0 - x0_floor;
        const first_area = 0.5 * s * (1 - x0_part) * (1 - x0_part);
        const x1_part = x1 - @as(f32, @floatFromInt(x1_whole)) + 1;
        const last_area = 0.5 * s * x1_part * x1_part;
        cells[x0_whole] += d * first_area;
        if (x1_whole == x0_whole + 2) {
            cells[x0_whole + 1] += d * (1 - first_area - last_area);
        } else {
            const second_area = s * (1.5 - x0_part);
            cells[x0_whole + 1] += d * (second_area - first_area);
            for (x0_whole + 2..x1_whole - 1) |x| cells[x] += d * s;
            const before_last = second_area + @as(f32, @floatFromInt(x1_whole - x0_whole - 3)) * s;
            cells[x1_whole - 1] += d * (1 - before_last - last_area);
        }
        cells[x1_whole] += d * last_area;
    }

    /// Marks the chunks holding cells `first` to `last` of `cells`, both counted.
    fn mark(r: *Raster, first: u32, last: u32) void {
        assert(first <= last);
        assert(last < r.cells.len);
        var chunk = first / chunk_cells;
        while (chunk <= last / chunk_cells) : (chunk += 1) {
            const bit: u6 = @truncate(chunk); // Its place in its word: the low bits
            r.marks[chunk / word_marks] |= @as(u64, 1) << bit;
        }
    }

    /// The band's coverage, row by row into `sink`, each row's cells read and cleared,
    /// then its columns untouched again for the next band.
    fn read_band(r: *Raster, rule: Rule, sink: anytype) void {
        assert(r.band_top < r.band_end);
        assert(r.band_end - r.band_top <= r.band_rows);
        if (r.left < r.right) {
            // Every cell an edge touched lies in these columns; a row's sum is nothing
            // left of them, and past them stays as it was at their end, nothing once a
            // shape closes: so only they are read
            const right = @min(r.right, r.stride());
            // Past the page's right edge: cleared, never drawn
            const end = @min(right, r.width);
            assert(r.left <= end);
            for (r.band_top..r.band_end) |row| {
                const at: u32 = @intCast((row - r.band_top) * r.stride());
                r.read_row(at, end, @intCast(row), rule, sink);
                @memset(r.cells[at + end .. at + right], 0);
            }
            // Every mark lies in the band's cells, the rest nothing already: the words
            // holding them cleared whole
            const count = (r.band_end - r.band_top) * r.stride();
            @memset(r.marks[0 .. (count - 1) / chunk_cells / word_marks + 1], 0);
        }
        r.untouched_columns();
    }

    /// Row `row`'s cells, from `at` in `cells`, summed from the touched columns' left
    /// to `end` into coverage, run by run into `sink`, each cleared as it's read.
    fn read_row(r: *Raster, at: u32, end: u32, row: u32, rule: Rule, sink: anytype) void {
        assert(r.left <= end);
        assert(end <= r.width);
        const cells = r.cells[at..][0..end];
        var sum: f32 = 0;
        var x = r.next_cell(cells, at, r.left);
        while (x < end) {
            sum += cells[x];
            cells[x] = 0;
            const to = r.next_cell(cells, at, x + 1);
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
    fn next_cell(r: *const Raster, cells: []const f32, at: u32, from: u32) u32 {
        const end: u32 = @intCast(cells.len);
        assert(from <= end);
        var x = from;
        while (x < end) : (x += 1) {
            if ((at + x) % chunk_cells == 0 and x - from >= chunk_cells) {
                x = r.marked_from(at, x, end);
                if (x == end) break;
            }
            if (cells[x] != 0) break;
        }
        return x;
    }

    /// `x` when its chunk is marked, else where the next marked chunk before `end`
    /// starts, `end` for none: the first cell from `x` that may not be nothing.
    fn marked_from(r: *const Raster, at: u32, x: u32, end: u32) u32 {
        assert(x <= end);
        assert(at + end <= r.cells.len);
        if (x == end) return end;
        const chunk = (at + x) / chunk_cells;
        if (r.marked(chunk)) return x;
        const last = (at + end - 1) / chunk_cells;
        if (chunk == last) return end;
        const next = r.next_mark(chunk + 1, last) orelse return end;
        return next * chunk_cells - at; // Past `x`: its chunk is after `x`'s
    }

    fn marked(r: *const Raster, chunk: u32) bool {
        const bit: u6 = @truncate(chunk); // Its place in its word: the low bits
        return r.marks[chunk / word_marks] >> bit & 1 != 0;
    }

    /// The first marked chunk from `from` to `last`, both counted: null for none.
    fn next_mark(r: *const Raster, from: u32, last: u32) ?u32 {
        assert(from <= last);
        assert(last / word_marks < r.marks.len);
        var word = from / word_marks;
        const bit: u6 = @truncate(from); // Its place in its word: the low bits
        var bits = r.marks[word] & (~@as(u64, 0) << bit);
        while (bits == 0) {
            word += 1;
            if (word > last / word_marks) return null;
            bits = r.marks[word];
        }
        const found = word * word_marks + @ctz(bits);
        return if (found <= last) found else null;
    }
};

/// A winding sum as coverage from 0 to 1, by the fill rule.
fn cover(sum: f32, rule: Rule) f32 {
    const a = @abs(sum);
    assert(!(a < 0));
    return switch (rule) {
        .nonzero => least(a, 1),
        .even_odd => blk: {
            // `@mod(a, 2)`: what's past the even whole number below, exact as each step
            // is; a number this large is even, and one no number gives covers nothing
            if (!(a < whole_from)) break :blk 0;
            const halves: u32 = @intFromFloat(a / 2);
            const t = a - 2 * @as(f32, @floatFromInt(halves));
            break :blk if (t > 1) 2 - t else t;
        },
    };
}

/// How a coordinate is made a whole pixel: to the nearest, or to the one it falls in.
pub const Rounding = enum { nearest, down };

/// A device coordinate as a whole pixel, `rounding` as asked, kept from 0 to `most`, the
/// edge of what's drawn: past it nothing is.
pub fn whole_pixel(v: f32, most_pixel: u32, comptime rounding: Rounding) u32 {
    if (!(v > 0)) return 0;
    if (!(v < @as(f32, @floatFromInt(most_pixel)))) return most_pixel;
    // Between 0 and a page's size, so a whole conversion is its floor
    const pixel = switch (rounding) {
        .nearest => round_whole(v),
        .down => @as(u32, @intFromFloat(v)),
    };
    assert(pixel <= most_pixel);
    return pixel;
}

/// `@intFromFloat(@round(v))` for `v` no less than 0: a half rounded up.
pub fn round_whole(v: f32) u32 {
    assert(v >= 0);
    assert(v < whole_from);
    const whole: u32 = @intFromFloat(v); // Toward 0: its floor, as it isn't below 0
    const rest = v - @as(f32, @floatFromInt(whole)); // Exact: the part past the whole
    return whole + @intFromBool(rest >= 0.5);
}

/// `@ceil(v)` as a whole number, for `v` no less than 0.
fn ceil_whole(v: f32) u32 {
    assert(v >= 0);
    assert(v < whole_from);
    const whole: u32 = @intFromFloat(v);
    return whole + @intFromBool(@as(f32, @floatFromInt(whole)) < v);
}

/// `@min(a, b)`, a NaN giving the other as `@min` does.
pub fn least(a: f32, b: f32) f32 {
    return if (b < a or std.math.isNan(a)) b else a;
}

/// `@max(a, b)`, a NaN giving the other as `@max` does.
pub fn most(a: f32, b: f32) f32 {
    return if (b > a or std.math.isNan(a)) b else a;
}

fn finite(p: Point) bool {
    return std.math.isFinite(p.x) and std.math.isFinite(p.y);
}

/// The coverage a test reads back: one byte a pixel.
const TestSink = struct {
    pixels: []u8,
    width: u32,

    pub fn run(s: *TestSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        for (x0..x1) |x| s.pixels[y * s.width + x] = @intFromFloat(@round(coverage * 255));
    }
};

/// Polygons, each closed, as a test's shape for raster `r`, in `alloc`.
fn shape_of(alloc: std.mem.Allocator, r: *const Raster, polygons: []const []const Point) !Shape {
    var shape: Shape = .init(alloc, r.width, r.height);
    for (polygons) |points| {
        for (points, 0..) |p, i| try shape.line(p, points[(i + 1) % points.len]);
    }
    return shape;
}

fn draw_polygons(
    r: *Raster,
    polygons: []const []const Point,
    rule: Rule,
    sink: anytype,
) !void {
    var shape = try shape_of(std.testing.allocator, r, polygons);
    defer shape.edges.deinit(std.testing.allocator);
    r.draw(&shape, rule, sink);
}

fn expect_empty(r: *const Raster) !void {
    for (r.cells) |c| try std.testing.expectEqual(@as(f32, 0), c);
    for (r.marks) |m| try std.testing.expectEqual(@as(u64, 0), m);
}

test "a square fills its pixels whole, a half-pixel edge half" {
    var r = try Raster.init(std.testing.allocator, 8, 8);
    defer r.deinit(std.testing.allocator);
    var pixels: [64]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 8 };
    const square = [_]Point{
        .{ .x = 2, .y = 2 }, .{ .x = 5.5, .y = 2 }, .{ .x = 5.5, .y = 6 }, .{ .x = 2, .y = 6 },
    };
    try draw_polygons(&r, &.{&square}, .nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[3 * 8 + 3]);
    try std.testing.expectEqual(@as(u8, 128), pixels[3 * 8 + 5]);
    try std.testing.expectEqual(@as(u8, 0), pixels[3 * 8 + 6]);
    try std.testing.expectEqual(@as(u8, 0), pixels[1 * 8 + 3]);
    try expect_empty(&r); // Cleared for the next
}

test "a square inside a square: a hole by even-odd, filled by nonzero" {
    var r = try Raster.init(std.testing.allocator, 10, 10);
    defer r.deinit(std.testing.allocator);
    const outer = [_]Point{
        .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 0 }, .{ .x = 10, .y = 10 }, .{ .x = 0, .y = 10 },
    };
    const inner = [_]Point{
        .{ .x = 3, .y = 3 }, .{ .x = 7, .y = 3 }, .{ .x = 7, .y = 7 }, .{ .x = 3, .y = 7 },
    };
    var pixels: [100]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 10 };
    try draw_polygons(&r, &.{ &outer, &inner }, .even_odd, &sink);
    try std.testing.expectEqual(@as(u8, 0), pixels[5 * 10 + 5]);
    try std.testing.expectEqual(@as(u8, 255), pixels[1 * 10 + 1]);
    @memset(&pixels, 0);
    try draw_polygons(&r, &.{ &outer, &inner }, .nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[5 * 10 + 5]);
}

test "shapes past the page's edges and points no number gives are drawn safely" {
    var r = try Raster.init(std.testing.allocator, 4, 4);
    defer r.deinit(std.testing.allocator);
    var pixels: [16]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 4 };
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    try draw_polygons(&r, &.{
        &.{ .{ .x = -100, .y = -100 }, .{ .x = 100, .y = -50 }, .{ .x = 50, .y = 100 } },
        &.{ .{ .x = nan, .y = 0 }, .{ .x = 1, .y = 3 } },
        &.{ .{ .x = 0, .y = inf }, .{ .x = 1, .y = 3 } },
    }, .nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[2 * 4 + 2]);
    var prng = std.Random.DefaultPrng.init(0x726173);
    for (0..2000) |_| {
        const rand = prng.random();
        const p = [_]Point{
            .{ .x = rand.float(f32) * 40 - 20, .y = rand.float(f32) * 40 - 20 },
            .{ .x = rand.float(f32) * 40 - 20, .y = rand.float(f32) * 40 - 20 },
            .{ .x = rand.float(f32) * 40 - 20, .y = rand.float(f32) * 40 - 20 },
        };
        try draw_polygons(&r, &.{&p}, if (rand.boolean()) .nonzero else .even_odd, &sink);
    }
    try expect_empty(&r);
}

test "one raster serves widths up to the one it was made for, at any height" {
    var r = try Raster.init(std.testing.allocator, 10, 10);
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(r.holds(4));
    try std.testing.expect(!r.holds(119));
    r.resize(4, 50); // Its band holds 20 rows of 4: the rest drawn in more bands
    try std.testing.expectEqual(@as(u32, 20), r.band_rows);
    const tall = [_]Point{
        .{ .x = 1, .y = 1 }, .{ .x = 3, .y = 1 }, .{ .x = 3, .y = 45 }, .{ .x = 1, .y = 45 },
    };
    var pixels: [200]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 4 };
    try draw_polygons(&r, &.{&tall}, .nonzero, &sink);
    for (0..50) |y| {
        const inside = y >= 1 and y < 45;
        try std.testing.expectEqual(@as(u8, if (inside) 255 else 0), pixels[y * 4 + 2]);
        try std.testing.expectEqual(@as(u8, 0), pixels[y * 4 + 3]);
    }
    try expect_empty(&r);
}

/// The runs a sink is given, kept in order.
const RunList = struct {
    runs: std.ArrayList([3]u32) = .empty,
    coverages: std.ArrayList(f32) = .empty,

    pub fn run(l: *RunList, x0: u32, x1: u32, y: u32, coverage: f32) void {
        l.runs.append(std.testing.allocator, .{ x0, x1, y }) catch @panic("test memory");
        l.coverages.append(std.testing.allocator, coverage) catch @panic("test memory");
    }

    fn deinit(l: *RunList) void {
        l.runs.deinit(std.testing.allocator);
        l.coverages.deinit(std.testing.allocator);
    }
};

/// The runs every cell of the band's touched columns gives, read one by one: what
/// `read_band` gives, passing over the chunks no edge added to.
fn runs_of_every_cell(r: *const Raster, rule: Rule, list: *RunList) void {
    if (r.left >= r.right) return;
    const end = @min(r.right, r.width);
    for (r.band_top..r.band_end) |row| {
        const cells = r.cells[(row - r.band_top) * r.stride() ..][0..end];
        var sum: f32 = 0;
        var x = r.left;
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
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const x0 = rand.float(f32) * w * 1.2 - w * 0.1;
    const y0 = rand.float(f32) * h * 1.2 - h * 0.1;
    const x1 = x0 + rand.float(f32) * w;
    const y1 = y0 + rand.float(f32) * h;
    const t = rand.float(f32) * 3;
    points[0..8].* = .{
        .{ .x = x0, .y = y0 },         .{ .x = x1, .y = y0 },
        .{ .x = x1, .y = y1 },         .{ .x = x0, .y = y1 },
        .{ .x = x0 + t, .y = y0 + t }, .{ .x = x0 + t, .y = y1 - t },
        .{ .x = x1 - t, .y = y1 - t }, .{ .x = x1 - t, .y = y0 + t },
    };
    for (points[8..]) |*p| p.* = .{ .x = rand.float(f32) * w, .y = rand.float(f32) * h };
    return .{ points[0..4], points[4..8], points[8..11] };
}

test "only the chunks edges added to are read, the runs those of every cell" {
    var r = try Raster.init(std.testing.allocator, 203, 61);
    defer r.deinit(std.testing.allocator);
    var prng = std.Random.DefaultPrng.init(0x6d61726b);
    const rand = prng.random();
    for (0..500) |_| {
        // A width whose rows end mid-chunk, so a chunk is marked from two rows
        const width = rand.intRangeAtMost(u32, 1, 120);
        r.resize(width, @intCast(r.cells.len / (width + row_past)));
        var points: [11]Point = undefined;
        const polygons = random_shape(rand, width, r.height, &points);
        var shape = try shape_of(std.testing.allocator, &r, &polygons);
        defer shape.edges.deinit(std.testing.allocator);
        const rule: Rule = if (rand.boolean()) .nonzero else .even_odd;
        if (shape.top >= shape.bottom) continue;
        // As `draw` does it, its one band read cell by cell before it's read
        r.band_top = shape.top;
        r.band_end = shape.bottom;
        for (shape.edges.items) |*edge| r.step(edge);
        var want: RunList = .{};
        defer want.deinit();
        runs_of_every_cell(&r, rule, &want);
        var got: RunList = .{};
        defer got.deinit();
        r.read_band(rule, &got);
        r.band_top = 0;
        r.band_end = 0;
        try std.testing.expectEqualSlices([3]u32, want.runs.items, got.runs.items);
        try std.testing.expectEqualSlices(f32, want.coverages.items, got.coverages.items);
        try expect_empty(&r);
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
    var r = try Raster.init(alloc, 57, 90);
    defer r.deinit(alloc);
    var prng = std.Random.DefaultPrng.init(0x7265616368);
    const rand = prng.random();
    for (0..500) |_| {
        var points: [11]Point = undefined;
        const polygons = random_shape(rand, r.width, r.height, &points);
        var shape = try shape_of(alloc, &r, &polygons);
        defer shape.edges.deinit(alloc);
        const reach = shape.reach();
        var got: RunList = .{};
        defer got.deinit();
        r.draw(&shape, .nonzero, &got);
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
    var r = try Raster.init(alloc, 8, 8);
    defer r.deinit(alloc);
    var shape: Shape = .init(alloc, 8, 8);
    defer shape.edges.deinit(alloc);
    shape.work_left = 3; // Room for three edges of the four a square has
    const square = [_]Point{
        .{ .x = 2, .y = 2 }, .{ .x = 6, .y = 2 }, .{ .x = 6, .y = 6 }, .{ .x = 2, .y = 6 },
    };
    for (square, 0..) |p, i| try shape.line(p, square[(i + 1) % square.len]);
    try std.testing.expect(shape.over);
    var pixels: [64]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 8 };
    r.draw(&shape, .nonzero, &sink);
    try std.testing.expect(std.mem.allEqual(u8, &pixels, 0)); // Not drawn half closed
    shape.begin();
    try shape.line(square[0], square[1]);
    try std.testing.expect(shape.over); // And none after it on the page
}

test "rounding, ceilings and least and most as the builtins give them" {
    var prng = std.Random.DefaultPrng.init(0x726f756e);
    const rand = prng.random();
    const edges = [_]f32{ 0, 0.5, 0.49999997, 1.5, 2.5, 254.5, 255, std.math.floatEps(f32) };
    for (edges) |v| {
        try std.testing.expectEqual(@as(u32, @intFromFloat(@round(v))), round_whole(v));
        try std.testing.expectEqual(@as(u32, @intFromFloat(@ceil(v))), ceil_whole(v));
    }
    for (0..10000) |_| {
        const v = rand.float(f32) * 300;
        try std.testing.expectEqual(@as(u32, @intFromFloat(@round(v))), round_whole(v));
        try std.testing.expectEqual(@as(u32, @intFromFloat(@ceil(v))), ceil_whole(v));
        try std.testing.expectEqual(@as(u32, @intFromFloat(@floor(v))), whole_pixel(v, 300, .down));
        try std.testing.expectEqual(@min(300, round_whole(v)), whole_pixel(v, 300, .nearest));
        const a = @mod(v, 7);
        try std.testing.expectEqual(cover(a, .even_odd), cover_by_mod(a));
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
fn cover_by_mod(a: f32) f32 {
    const t = @mod(a, 2);
    return if (t > 1) 2 - t else t;
}
