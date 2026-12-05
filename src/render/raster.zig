//! Polygons turned into coverage, antialiased exactly: each edge adds the signed area it
//! sweeps across each pixel to an accumulation buffer, and a running sum along each row
//! gives every pixel's winding, read by the nonzero or the even-odd rule (ISO 32000-1,
//! 8.5.3.3). The same buffer fills a page's shapes, its glyphs at any transform and its
//! clipping masks; rows touched are cleared as they're read, so it's ready again after.
//! Only the rows and columns edges reached are read: a glyph costs its own size, not
//! the page's width. Between shapes every cell is nothing, whatever size it was last
//! set to, so one buffer, made for the largest size drawn, serves every draw after.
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

pub const Raster = struct {
    /// The size set (`resize`): what the next shapes are drawn in.
    width: u32,
    height: u32,
    /// Each row's accumulation, `width + 2` cells for the size set: an edge's last cell
    /// may fall past the right edge by up to two. Room past them for the size it was
    /// made for.
    acc: []f32,
    /// The rows any edge touched since the last read: only they are summed and cleared.
    top: u32,
    bottom: u32,
    /// The columns any edge touched since: left of them every row sums to nothing, and
    /// past them (and the two cells an edge's share may reach beyond) each sum is back
    /// to what it was left of them.
    left: u32,
    right: u32,

    /// A raster for shapes up to `width` by `height`, set to that size, its cells in
    /// `alloc`: whoever keeps it frees `acc`.
    pub fn init(alloc: std.mem.Allocator, width: u32, height: u32) error{OutOfMemory}!Raster {
        assert(width > 0);
        assert(height > 0);
        // A page's or a viewport's size: its cells fit 32 bits, as the device's do
        assert((@as(u64, width) + 2) * height <= std.math.maxInt(u32));
        const acc = try alloc.alloc(f32, (width + 2) * height);
        @memset(acc, 0);
        var r: Raster = .{
            .width = width,
            .height = height,
            .acc = acc,
            .top = undefined,
            .bottom = undefined,
            .left = undefined,
            .right = undefined,
        };
        r.untouched();
        return r;
    }

    /// Whether `width` by `height` fits the cells made.
    pub fn holds(r: *const Raster, width: u32, height: u32) bool {
        assert(width > 0);
        assert(height > 0);
        return (@as(u64, width) + 2) * height <= r.acc.len;
    }

    /// Set to draw `width` by `height` from now on, between shapes: every cell is
    /// nothing then, so the rows of the new size start empty.
    pub fn resize(r: *Raster, width: u32, height: u32) void {
        assert(r.holds(width, height));
        assert(r.top == r.height); // Between shapes: no edge since the last read
        r.width = width;
        r.height = height;
        r.untouched();
    }

    fn untouched(r: *Raster) void {
        r.top = r.height;
        r.bottom = 0;
        r.left = r.width;
        r.right = 0;
    }

    fn stride(r: *const Raster) u32 {
        return r.width + 2;
    }

    /// The pixels the shape being built reached, null for none: outside them its
    /// coverage is nothing, as `finish` reads it.
    pub fn reach(r: *const Raster) ?Box {
        assert(r.top <= r.height);
        assert(r.left <= r.width);
        const x1 = @min(r.right, r.width);
        const box: Box = .{ .x0 = r.left, .y0 = r.top, .x1 = x1, .y1 = r.bottom };
        if (box.x0 >= box.x1 or box.y0 >= box.y1) return null;
        return box;
    }

    /// The cells a shape left unread, one stopped part-way, made nothing again: ready
    /// for the next shape, its coverage dropped.
    pub fn clear(r: *Raster) void {
        var none: Dropped = .{};
        r.finish(.nonzero, &none);
        assert(r.top == r.height);
    }

    /// Adds the line from `a` to `b` to the coverage being built.
    pub fn line(r: *Raster, a: Point, b: Point) void {
        assert(r.acc.len >= @as(u64, r.stride()) * r.height);
        if (!finite(a) or !finite(b)) return; // A point no number gives: nothing drawn
        if (a.y == b.y) return; // A horizontal edge sweeps no area
        const dir: f32 = if (a.y < b.y) 1 else -1;
        const p0 = if (a.y < b.y) a else b;
        const p1 = if (a.y < b.y) b else a;
        const h: f32 = @floatFromInt(r.height);
        if (p1.y <= 0 or p0.y >= h) return; // Above or below the page
        const dxdy = (p1.x - p0.x) / (p1.y - p0.y);
        const y_start = most(p0.y, 0);
        const y_end = least(p1.y, h);
        var x = p0.x + (y_start - p0.y) * dxdy;
        // Both within the page, so not below 0: a whole conversion is their floor
        const first: u32 = @intFromFloat(y_start);
        const last: u32 = ceil_whole(y_end);
        r.top = @min(r.top, first);
        r.bottom = @max(r.bottom, last);
        for (first..last) |row| {
            const y: f32 = @floatFromInt(row);
            const dy = least(y + 1, y_end) - most(y, y_start);
            const x_next = x + dxdy * dy;
            r.span(@intCast(row), x, x_next, dy * dir);
            x = x_next;
        }
        assert(r.bottom <= r.height);
    }

    /// One row's share of an edge running from `xa` to `xb` across it, `d` its signed
    /// height there.
    fn span(r: *Raster, row: u32, xa: f32, xb: f32, d: f32) void {
        assert(row < r.height);
        const w: f32 = @floatFromInt(r.width);
        // Each kept on the page, as `std.math.clamp` keeps it, so not below 0: a whole
        // conversion is its floor
        const x0 = most(0, least(least(xa, xb), w));
        const x1 = most(0, least(most(xa, xb), w));
        const cells = r.acc[row * r.stride() ..][0..r.stride()];
        const x0i: u32 = @intFromFloat(x0);
        const x0_floor: f32 = @floatFromInt(x0i);
        const x1i: u32 = ceil_whole(x1);
        assert(x1i <= r.width);
        r.left = @min(r.left, x0i);
        r.right = @max(r.right, x1i + 2); // The cells its share may reach
        if (x1i <= x0i + 1) {
            // Within one pixel: its share by where the edge crosses it on average
            const mid = 0.5 * (x0 + x1) - x0_floor;
            cells[x0i] += d - d * mid;
            cells[x0i + 1] += d * mid;
            return;
        }
        const s = 1 / (x1 - x0);
        const x0f = x0 - x0_floor;
        const a0 = 0.5 * s * (1 - x0f) * (1 - x0f);
        const x1f = x1 - @as(f32, @floatFromInt(x1i)) + 1;
        const am = 0.5 * s * x1f * x1f;
        cells[x0i] += d * a0;
        if (x1i == x0i + 2) {
            cells[x0i + 1] += d * (1 - a0 - am);
        } else {
            const a1 = s * (1.5 - x0f);
            cells[x0i + 1] += d * (a1 - a0);
            for (x0i + 2..x1i - 1) |xi| cells[xi] += d * s;
            const a2 = a1 + @as(f32, @floatFromInt(x1i - x0i - 3)) * s;
            cells[x1i - 1] += d * (1 - a2 - am);
        }
        cells[x1i] += d * am;
    }

    /// The coverage built, row by row into `sink` (each row's cells read and cleared),
    /// then ready for the next shape. The sink takes runs of pixels of one coverage
    /// (`run(x0, x1, y, coverage)`): a run is a pixel and the empty cells after it,
    /// which leave the sum, so the coverage, as it was.
    pub fn finish(r: *Raster, rule: Rule, sink: anytype) void {
        assert(r.top <= r.height);
        assert(r.bottom <= r.height);
        if (r.top < r.bottom and r.left < r.right) {
            // Every cell an edge touched lies in these columns; a row's sum is nothing
            // left of them, and past them stays as it was at their end, nothing once a
            // shape closes: so only they are read
            const right = @min(r.right, r.stride());
            // Past the page's right edge: cleared, never drawn
            const end = @min(right, r.width);
            assert(r.left <= end);
            for (r.top..r.bottom) |row| {
                const cells = r.acc[row * r.stride() ..][0..right];
                read_row(cells, r.left, end, @intCast(row), rule, sink);
                @memset(cells[end..right], 0);
            }
        }
        r.untouched();
    }
};

/// Row `row`'s cells from `from` to `end` summed into coverage, run by run into `sink`,
/// each cleared as it's read.
fn read_row(cells: []f32, from: u32, end: u32, row: u32, rule: Rule, sink: anytype) void {
    assert(from <= end);
    assert(end <= cells.len);
    var sum: f32 = 0;
    var x = from;
    while (x < end) {
        sum += cells[x];
        cells[x] = 0;
        var to = x + 1;
        while (to < end and cells[to] == 0) to += 1;
        const coverage = cover(sum, rule);
        if (coverage > 0) sink.run(x, to, row, coverage);
        x = to;
    }
}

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

/// Coverage let go of: a shape's cells cleared without drawing it.
const Dropped = struct {
    pub fn run(_: *Dropped, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(coverage > 0);
        _ = y;
    }
};

/// The coverage a test reads back: one byte a pixel.
const TestSink = struct {
    pixels: []u8,
    width: u32,

    pub fn run(s: *TestSink, x0: u32, x1: u32, y: u32, coverage: f32) void {
        for (x0..x1) |x| s.pixels[y * s.width + x] = @intFromFloat(@round(coverage * 255));
    }
};

fn polygon(r: *Raster, points: []const Point) void {
    for (points, 0..) |p, i| r.line(p, points[(i + 1) % points.len]);
}

test "a square fills its pixels whole, a half-pixel edge half" {
    var r = try Raster.init(std.testing.allocator, 8, 8);
    defer std.testing.allocator.free(r.acc);
    var pixels: [64]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 8 };
    const square = [_]Point{
        .{ .x = 2, .y = 2 }, .{ .x = 5.5, .y = 2 }, .{ .x = 5.5, .y = 6 }, .{ .x = 2, .y = 6 },
    };
    polygon(&r, &square);
    r.finish(.nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[3 * 8 + 3]);
    try std.testing.expectEqual(@as(u8, 128), pixels[3 * 8 + 5]);
    try std.testing.expectEqual(@as(u8, 0), pixels[3 * 8 + 6]);
    try std.testing.expectEqual(@as(u8, 0), pixels[1 * 8 + 3]);
    for (r.acc) |c| try std.testing.expectEqual(@as(f32, 0), c); // Cleared for the next
}

test "a square inside a square: a hole by even-odd, filled by nonzero" {
    var r = try Raster.init(std.testing.allocator, 10, 10);
    defer std.testing.allocator.free(r.acc);
    const outer = [_]Point{
        .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 0 }, .{ .x = 10, .y = 10 }, .{ .x = 0, .y = 10 },
    };
    const inner = [_]Point{
        .{ .x = 3, .y = 3 }, .{ .x = 7, .y = 3 }, .{ .x = 7, .y = 7 }, .{ .x = 3, .y = 7 },
    };
    var pixels: [100]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 10 };
    polygon(&r, &outer);
    polygon(&r, &inner);
    r.finish(.even_odd, &sink);
    try std.testing.expectEqual(@as(u8, 0), pixels[5 * 10 + 5]);
    try std.testing.expectEqual(@as(u8, 255), pixels[1 * 10 + 1]);
    @memset(&pixels, 0);
    polygon(&r, &outer);
    polygon(&r, &inner);
    r.finish(.nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[5 * 10 + 5]);
}

test "shapes past the page's edges and points no number gives are drawn safely" {
    var r = try Raster.init(std.testing.allocator, 4, 4);
    defer std.testing.allocator.free(r.acc);
    var pixels: [16]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 4 };
    polygon(&r, &.{ .{ .x = -100, .y = -100 }, .{ .x = 100, .y = -50 }, .{ .x = 50, .y = 100 } });
    r.line(.{ .x = std.math.nan(f32), .y = 0 }, .{ .x = 1, .y = 3 });
    r.line(.{ .x = 0, .y = std.math.inf(f32) }, .{ .x = 1, .y = 3 });
    r.finish(.nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[2 * 4 + 2]);
    var prng = std.Random.DefaultPrng.init(0x726173);
    for (0..2000) |_| {
        const rand = prng.random();
        const p = [_]Point{
            .{ .x = rand.float(f32) * 40 - 20, .y = rand.float(f32) * 40 - 20 },
            .{ .x = rand.float(f32) * 40 - 20, .y = rand.float(f32) * 40 - 20 },
            .{ .x = rand.float(f32) * 40 - 20, .y = rand.float(f32) * 40 - 20 },
        };
        polygon(&r, &p);
        r.finish(if (rand.boolean()) .nonzero else .even_odd, &sink);
    }
}

test "one raster serves sizes up to the one it was made for, a shape left part-way cleared" {
    var r = try Raster.init(std.testing.allocator, 10, 10);
    defer std.testing.allocator.free(r.acc);
    try std.testing.expect(r.holds(4, 20));
    try std.testing.expect(!r.holds(11, 10));
    const square = [_]Point{
        .{ .x = 1, .y = 1 }, .{ .x = 3, .y = 1 }, .{ .x = 3, .y = 3 }, .{ .x = 1, .y = 3 },
    };
    polygon(&r, &square);
    try std.testing.expectEqual(Box{ .x0 = 1, .y0 = 1, .x1 = 5, .y1 = 3 }, r.reach().?);
    r.clear(); // Stopped part-way: its cells let go of
    for (r.acc) |c| try std.testing.expectEqual(@as(f32, 0), c);
    try std.testing.expect(r.reach() == null);
    r.resize(4, 20);
    var pixels: [80]u8 = @splat(0);
    var sink: TestSink = .{ .pixels = &pixels, .width = 4 };
    polygon(&r, &square);
    r.finish(.nonzero, &sink);
    try std.testing.expectEqual(@as(u8, 255), pixels[2 * 4 + 2]);
    try std.testing.expectEqual(@as(u8, 0), pixels[2 * 4 + 3]);
    for (r.acc) |c| try std.testing.expectEqual(@as(f32, 0), c);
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
        const a = @mod(v, 7);
        try std.testing.expectEqual(cover(a, .even_odd), cover_by_mod(a));
    }
    const nan = std.math.nan(f32);
    try std.testing.expectEqual(@as(f32, 3), least(nan, 3));
    try std.testing.expectEqual(@as(f32, 3), least(3, nan));
    try std.testing.expectEqual(@as(f32, 3), most(nan, 3));
    try std.testing.expectEqual(@as(f32, 3), most(3, nan));
    try std.testing.expectEqual(@as(f32, 1), cover(nan, .nonzero)); // As `@min(nan, 1)`
}

/// The even-odd coverage as `@mod` gives it, which `cover` matches.
fn cover_by_mod(a: f32) f32 {
    const t = @mod(a, 2);
    return if (t > 1) 2 - t else t;
}
