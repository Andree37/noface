//! Polygons turned into coverage, antialiased exactly: each edge adds the signed area it
//! sweeps across each pixel to an accumulation buffer, and a running sum along each row
//! gives every pixel's winding, read by the nonzero or the even-odd rule (ISO 32000-1,
//! 8.5.3.3). The same buffer fills a page's shapes, its glyphs at any transform and its
//! clipping masks; rows touched are cleared as they're read, so it's ready again after.
const std = @import("std");
const assert = std.debug.assert;

pub const Rule = enum { nonzero, even_odd };

/// A point in device pixels, y down.
pub const Point = struct { x: f32, y: f32 };

pub const Raster = struct {
    width: u32,
    height: u32,
    /// Each row's accumulation, `width + 2` cells: an edge's last cell may fall past
    /// the right edge by up to two.
    acc: []f32,
    /// The rows any edge touched since the last read: only they are summed and cleared.
    top: u32,
    bottom: u32,

    pub fn init(alloc: std.mem.Allocator, width: u32, height: u32) error{OutOfMemory}!Raster {
        assert(width > 0);
        assert(height > 0);
        // A page's or a viewport's size: its cells fit 32 bits, as the device's do
        assert((@as(u64, width) + 2) * height <= std.math.maxInt(u32));
        const acc = try alloc.alloc(f32, (width + 2) * height);
        @memset(acc, 0);
        return .{ .width = width, .height = height, .acc = acc, .top = height, .bottom = 0 };
    }

    fn stride(r: *const Raster) u32 {
        return r.width + 2;
    }

    /// Adds the line from `a` to `b` to the coverage being built.
    pub fn line(r: *Raster, a: Point, b: Point) void {
        assert(r.acc.len == @as(u64, r.stride()) * r.height);
        if (!finite(a) or !finite(b)) return; // A point no number gives: nothing drawn
        if (a.y == b.y) return; // A horizontal edge sweeps no area
        const dir: f32 = if (a.y < b.y) 1 else -1;
        const p0 = if (a.y < b.y) a else b;
        const p1 = if (a.y < b.y) b else a;
        const h: f32 = @floatFromInt(r.height);
        if (p1.y <= 0 or p0.y >= h) return; // Above or below the page
        const dxdy = (p1.x - p0.x) / (p1.y - p0.y);
        const y_start = @max(p0.y, 0);
        const y_end = @min(p1.y, h);
        var x = p0.x + (y_start - p0.y) * dxdy;
        const first: u32 = @intFromFloat(@floor(y_start));
        const last: u32 = @intFromFloat(@ceil(y_end));
        r.top = @min(r.top, first);
        r.bottom = @max(r.bottom, last);
        for (first..last) |row| {
            const y: f32 = @floatFromInt(row);
            const dy = @min(y + 1, y_end) - @max(y, y_start);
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
        const x0 = std.math.clamp(@min(xa, xb), 0, w);
        const x1 = std.math.clamp(@max(xa, xb), 0, w);
        const cells = r.acc[row * r.stride() ..][0..r.stride()];
        const x0_floor = @floor(x0);
        const x0i: u32 = @intFromFloat(x0_floor);
        const x1i: u32 = @intFromFloat(@ceil(x1));
        assert(x1i <= r.width);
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
        const x1f = x1 - @ceil(x1) + 1;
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
    /// then ready for the next shape.
    pub fn finish(r: *Raster, rule: Rule, sink: anytype) void {
        assert(r.top <= r.height);
        assert(r.bottom <= r.height);
        if (r.top >= r.bottom) {
            r.top = r.height;
            return;
        }
        for (r.top..r.bottom) |row| {
            const cells = r.acc[row * r.stride() ..][0..r.stride()];
            var sum: f32 = 0;
            for (cells[0..r.width], 0..) |*c, x| {
                sum += c.*;
                c.* = 0;
                const coverage = cover(sum, rule);
                if (coverage > 0) sink.pixel(@intCast(x), @intCast(row), coverage);
            }
            @memset(cells[r.width..], 0);
        }
        r.top = r.height;
        r.bottom = 0;
    }
};

/// A winding sum as coverage from 0 to 1, by the fill rule.
fn cover(sum: f32, rule: Rule) f32 {
    const a = @abs(sum);
    assert(!(a < 0));
    return switch (rule) {
        .nonzero => @min(a, 1),
        .even_odd => blk: {
            const t = @mod(a, 2);
            break :blk if (t > 1) 2 - t else t;
        },
    };
}

fn finite(p: Point) bool {
    return std.math.isFinite(p.x) and std.math.isFinite(p.y);
}

/// The coverage a test reads back: one byte a pixel.
const TestSink = struct {
    pixels: []u8,
    width: u32,

    pub fn pixel(s: *TestSink, x: u32, y: u32, coverage: f32) void {
        s.pixels[y * s.width + x] = @intFromFloat(@round(coverage * 255));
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
