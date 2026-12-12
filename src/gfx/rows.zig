//! Pictures leave the decoders row by row, into a `Sink` that scales them to the size
//! wanted as they come, so a whole picture is never held: each target pixel the box
//! mean of the source pixels under it (box_mean.zig), its footprint exactly its share
//! of the picture (`box_mean.Side.exact`), worked out a target row at a time while rows
//! come in order, or into a sum per target pixel while an interlaced PNG's passes come.
//! The grays are exactly `test_scale`'s, the box mean over a whole picture written out
//! plainly, which the tests hold them to.
const std = @import("std");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const box_mean = @import("box_mean.zig");
const decoded = @import("decoded.zig");
const Side = box_mean.Side;

pub const Size = struct { width: u32, height: u32 };

/// How rows come: in order, top to bottom, or as an interlaced PNG's passes, each a
/// row with pixels some columns apart.
pub const Order = enum { rows, passes };

/// The target pixels source pixel `index` counts toward, of `source` along a side shrunk
/// or grown to `target`: those whose footprints (`Side.exact`) cover some of it, from
/// `first` to before `end`.
const Targets = struct { first: u32, end: u32 };

fn targets_of(index: u32, source: u32, target: u32) Targets {
    assert(index < source);
    assert(target > 0);
    // Source pixel `index` runs from `index * target` to `(index + 1) * target` in
    // `target`ths of a source pixel; target pixel `t` from `t * source` on
    const first: u32 = @intCast(@as(u64, index) * target / source);
    const end: u32 = @intCast(div_ceil(u64, (@as(u64, index) + 1) * target, source));
    assert(first < end);
    assert(end <= target);
    return .{ .first = first, .end = end };
}

/// The largest size with a picture's shape that fits inside a box.
pub fn fitted(picture: Size, box: Size) Size {
    assert(picture.width > 0);
    assert(picture.height > 0);
    assert(box.width > 0);
    assert(box.height > 0);
    const width: u64 = picture.width;
    const height: u64 = picture.height;
    var fit: Size = undefined;
    if (width * box.height > height * box.width) {
        fit = .{ .width = box.width, .height = @intCast(@max(1, height * box.width / width)) };
    } else {
        fit = .{ .width = @intCast(@max(1, width * box.height / height)), .height = box.height };
    }
    assert(fit.width <= box.width);
    assert(fit.height <= box.height);
    return fit;
}

/// Where a decoder's rows go. Set `size` and `out`, hand it to the decoder, which
/// calls `begin` once it knows the picture's size and then gives it every row; then
/// `finish` gives the pixels, `size` of them, owned by `out`. `abandon` frees them if
/// decoding failed.
pub const Sink = struct {
    /// The size the picture leaves at, whatever its own.
    size: Size,
    out: Allocator,
    source: Size = .{ .width = 0, .height = 0 },
    pixels: []u8 = &.{}, // Made by `begin`: none while waiting
    mode: Mode = .waiting,
    rows_in: u32 = 0,
    rows_out: u32 = 0,

    /// How rows become the result: copied or scattered at the picture's own size, or
    /// summed into boxes when it's scaled.
    pub const Mode = union(enum) {
        waiting, // For `begin`
        copy, // Rows in order, as they are
        scatter, // An interlaced picture's passes, as they are
        box: Box, // Rows in order, scaled
        cells: Cells, // Passes, scaled: a sum per target pixel
        done,
    };

    /// Rows summed into target rows as they come, the target row under way (`rows_out`)
    /// written out once its last source row has come. Down and across are summed in
    /// the order that reads each source row once and writes each target row once, so
    /// the work is the source's pixels and the target's, however a side is scaled.
    pub const Box = struct {
        /// Each target column's footprint across.
        columns: []Side,
        sums: Sums,

        pub const Sums = union(enum) {
            /// A picture kept as tall or made shorter, each target row several source
            /// rows: each source row, times its share of the row under way, added into
            /// a sum per source column, a whole row at a time; each target column's
            /// sums weighted across once the row is done.
            down: []u32,
            /// A picture made taller, each source row several target rows: each source
            /// row weighted across once, into a sum per target column (`row`), and that,
            /// times its share, into each target row it counts toward (`open`).
            across: struct { row: []u64, open: []u64 },
        };
    };

    /// An interlaced picture's samples, each weighted into the sum of every target
    /// pixel whose footprint covers it.
    pub const Cells = struct {
        columns: []Side,
        sums: []u64,
    };

    /// Makes room for a picture of `source` pixels, its rows coming in `order`: the
    /// result's in `out`, the sums in `work`.
    pub fn begin(sink: *Sink, work: Allocator, source: Size, order: Order) !void {
        assert(sink.mode == .waiting);
        assert(source.width > 0);
        assert(source.height > 0);
        const size = sink.size;
        assert(size.width > 0);
        assert(size.height > 0);
        // The size is the caller's, checked against its memory before decoding
        const count = @as(u64, size.width) * size.height;
        assert(count <= decoded.pixels_max);
        sink.source = source;
        sink.pixels = try sink.out.alloc(u8, @intCast(count));
        errdefer sink.abandon();
        const same = size.width == source.width and size.height == source.height;
        if (same) {
            sink.mode = if (order == .rows) .copy else .scatter;
            return;
        }
        const columns = try work.alloc(Side, size.width);
        for (columns, 0..) |*column, x| column.* = .exact(@intCast(x), source.width, size.width);
        if (order == .rows) {
            const sums: Box.Sums = if (size.height <= source.height)
                .{ .down = try work.alloc(u32, source.width) }
            else
                .{ .across = .{
                    .row = try work.alloc(u64, size.width),
                    .open = try work.alloc(u64, size.width),
                } };
            switch (sums) {
                .down => |open| @memset(open, 0),
                .across => |across| @memset(across.open, 0),
            }
            sink.mode = .{ .box = .{ .columns = columns, .sums = sums } };
            return;
        }
        const sums = try work.alloc(u64, @intCast(count));
        @memset(sums, 0);
        sink.mode = .{ .cells = .{ .columns = columns, .sums = sums } };
    }

    /// The next row, in order, of at least the picture's width.
    pub fn put_row(sink: *Sink, row: []const u8) void {
        assert(row.len >= sink.source.width);
        assert(sink.rows_in < sink.source.height);
        const y = sink.rows_in;
        sink.rows_in += 1;
        const width = sink.size.width;
        switch (sink.mode) {
            .copy => @memcpy(sink.pixels[y * width ..][0..width], row[0..width]),
            .box => |*box| sink.put_row_box(box, row[0..sink.source.width], y),
            .waiting, .scatter, .cells, .done => unreachable, // Rows come in order
        }
    }

    /// Source row `y` into each target row it counts toward, times its share of each,
    /// each of those it ends written out: one row under way at most when a side
    /// shrinks, several ended by one source row when it grows.
    fn put_row_box(sink: *Sink, box: *Box, row: []const u8, y: u32) void {
        assert(sink.mode == .box);
        assert(row.len == sink.source.width);
        switch (box.sums) {
            .down => {},
            .across => |across| for (across.row, box.columns) |*sum, column| {
                sum.* = box_mean.weighted(u8, row, column);
            },
        }
        const height = sink.size.height;
        for (sink.rows_out..height) |_| {
            const rows: Side = .exact(sink.rows_out, sink.source.height, height);
            if (rows.first > y) break; // The next target row starts below this one
            const share = rows.share(y);
            switch (box.sums) {
                .down => |open| add_row(open, row, share),
                .across => |across| for (across.open, across.row) |*sum, weighted| {
                    sum.* += weighted * share;
                },
            }
            if (rows.end > y + 1) break; // Under way: it ends at a later source row
            sink.write_open(box);
        }
        // Every target row this source row ends is written, the next starts below it
        // or is under way
        if (sink.rows_out < height) {
            assert(Side.exact(sink.rows_out, sink.source.height, height).end > y + 1);
        }
    }

    /// The target row under way written out, each pixel the mean of its sums, and the
    /// next begun with none.
    fn write_open(sink: *Sink, box: *Box) void {
        assert(sink.rows_out < sink.size.height);
        const width = sink.size.width;
        const line = sink.pixels[sink.rows_out * width ..][0..width];
        // Every box's weights add up to the whole picture's: shares of exact footprints
        const total = @as(u64, sink.source.width) * sink.source.height;
        switch (box.sums) {
            .down => |open| {
                for (line, box.columns) |*pixel, column| {
                    pixel.* = box_mean.mean(box_mean.weighted(u32, open, column), total);
                }
                @memset(open, 0);
            },
            .across => |across| {
                for (line, across.open) |*pixel, sum| pixel.* = box_mean.mean(sum, total);
                @memset(across.open, 0);
            },
        }
        sink.rows_out += 1;
    }

    /// Every row still to come, in order, all of it `gray`: the same pixels as each row
    /// put, but written straight, the target row under way finished from its sums and
    /// each after it filled, so a picture whose data ran out early is done in the time
    /// of its target's rows, however many source rows it's missing.
    pub fn fill_rest(sink: *Sink, gray: u8) void {
        assert(sink.rows_in <= sink.source.height);
        const width = sink.size.width;
        switch (sink.mode) {
            .copy => {
                @memset(sink.pixels[sink.rows_in * width ..], gray);
                sink.rows_out = sink.size.height;
            },
            .box => |*box| sink.fill_rest_box(box, gray),
            .waiting, .scatter, .cells, .done => unreachable, // Rows come in order
        }
        sink.rows_in = sink.source.height;
        assert(sink.rows_out == sink.size.height);
    }

    /// `fill_rest` for rows summed into target rows: the row under way given `gray` for
    /// each share of it still to come, then every row after it `gray`, which a box of
    /// one gray averages to.
    fn fill_rest_box(sink: *Sink, box: *Box, gray: u8) void {
        assert(sink.mode == .box);
        const height = sink.size.height;
        if (sink.rows_out == height) return; // Every row came
        const rows: Side = .exact(sink.rows_out, sink.source.height, height);
        assert(rows.end > sink.rows_in); // Its last source row is still to come
        const still = rows.total() - rows.before(sink.rows_in);
        // Every source row still to come `gray`, times its share: across, `gray` times
        // each column's whole share
        switch (box.sums) {
            .down => |open| for (open) |*sum| {
                sum.* += @intCast(gray * still);
            },
            .across => |across| for (across.open) |*sum| {
                sum.* += @as(u64, gray) * sink.source.width * still;
            },
        }
        sink.write_open(box);
        @memset(sink.pixels[sink.rows_out * sink.size.width ..], gray);
        sink.rows_out = height;
    }

    /// A row of an interlaced pass: `values` are the pixels of picture row `y` at
    /// columns `x_start`, `x_start + x_step`, and so on.
    pub fn put_pass_row(sink: *Sink, y: u32, x_start: u32, x_step: u32, values: []const u8) void {
        assert(y < sink.source.height);
        assert(x_step > 0);
        if (values.len > 0) assert(x_start + (values.len - 1) * x_step < sink.source.width);
        switch (sink.mode) {
            .scatter => {
                const line = sink.pixels[y * sink.size.width ..][0..sink.size.width];
                for (values, 0..) |value, index| line[x_start + index * x_step] = value;
            },
            .cells => |*cells| sink.put_cells(cells, y, x_start, x_step, values),
            .waiting, .copy, .box, .done => unreachable, // Passes come as passes
        }
    }

    /// Each value into the sum of every target pixel whose footprint covers it, times
    /// its share across and down.
    fn put_cells(
        sink: *Sink,
        cells: *Cells,
        y: u32,
        x_start: u32,
        x_step: u32,
        values: []const u8,
    ) void {
        assert(sink.mode == .cells);
        assert(cells.sums.len == @as(u64, sink.size.width) * sink.size.height);
        const width = sink.size.width;
        const height = sink.size.height;
        const rows = targets_of(y, sink.source.height, height);
        for (values, 0..) |value, index| {
            const x: u32 = @intCast(x_start + index * x_step);
            const columns = targets_of(x, sink.source.width, width);
            for (rows.first..rows.end) |row| {
                const down = Side.exact(@intCast(row), sink.source.height, height).share(y);
                const line = cells.sums[row * width ..][0..width];
                for (columns.first..columns.end) |column| {
                    const across = cells.columns[column].share(x);
                    line[column] += @as(u64, value) * across * down;
                }
            }
        }
    }

    /// The scaled picture, once every row has come. The caller owns it.
    pub fn finish(sink: *Sink) []u8 {
        switch (sink.mode) {
            .copy => assert(sink.rows_in == sink.source.height),
            .box => {
                assert(sink.rows_in == sink.source.height);
                assert(sink.rows_out == sink.size.height);
            },
            .cells => |cells| {
                const total = @as(u64, sink.source.width) * sink.source.height;
                for (sink.pixels, cells.sums) |*pixel, sum| pixel.* = box_mean.mean(sum, total);
            },
            .scatter => {},
            .waiting, .done => unreachable, // Begun, and finished once
        }
        sink.mode = .done;
        const pixels = sink.pixels;
        sink.pixels = &.{};
        assert(pixels.len == @as(u64, sink.size.width) * sink.size.height);
        return pixels;
    }

    /// Frees the result of a picture that won't finish, if `begin` made one, ready to
    /// `begin` again. The sums are the work allocator's.
    pub fn abandon(sink: *Sink) void {
        assert(sink.mode != .done);
        sink.out.free(sink.pixels); // Empty while waiting: freeing none frees nothing
        sink.* = .{ .size = sink.size, .out = sink.out };
        assert(sink.mode == .waiting);
    }
};

/// The grays added at once by `add_row`: as many as the target's vector registers hold.
const row_lanes = std.simd.suggestVectorLength(u8) orelse 1;

comptime {
    // A column's sums: every row of the tallest picture, its shares adding up to its
    // height, times the lightest gray
    assert(@as(u64, decoded.side_max) * std.math.maxInt(u8) <= std.math.maxInt(u32));
}

/// Adds a source row, each gray times `share`, to each source column's sum, `row_lanes`
/// columns at a time. A hot loop: plain arguments. Wrapping, as no sum can pass 32 bits
/// (a column's shares down add up to the picture's height at most, the comptime above):
/// the checks would only cost.
fn add_row(sums: []u32, row: []const u8, share: u32) void {
    assert(sums.len == row.len);
    assert(share > 0);
    const Lanes = @Vector(row_lanes, u32);
    const by: Lanes = @splat(share);
    const whole: u32 = @intCast(row.len - row.len % row_lanes);
    var at: u32 = 0;
    while (at < whole) : (at += row_lanes) {
        const values: @Vector(row_lanes, u8) = row[at..][0..row_lanes].*;
        const before: Lanes = sums[at..][0..row_lanes].*;
        sums[at..][0..row_lanes].* = before +% @as(Lanes, values) *% by;
    }
    for (sums[whole..], row[whole..]) |*sum, value| sum.* +%= @as(u32, value) *% share;
}

/// The box mean over a whole picture, written out plainly: each target pixel's every
/// source pixel's overlap with it across and down, in `target`ths of a source pixel,
/// multiplied, its gray weighted by that, and the sum's mean rounded to the nearest.
/// What the sink's grays must be, for the tests.
pub fn test_scale(source: []const u8, source_size: Size, target: []u8, target_size: Size) void {
    assert(source_size.width > 0);
    assert(source_size.height > 0);
    assert(source.len >= @as(u64, source_size.width) * source_size.height);
    assert(target.len >= @as(u64, target_size.width) * target_size.height);
    const total = @as(u64, source_size.width) * source_size.height;
    for (0..target_size.height) |y| {
        const down = test_overlaps(@intCast(y), source_size.height, target_size.height);
        for (0..target_size.width) |x| {
            const across = test_overlaps(@intCast(x), source_size.width, target_size.width);
            var sum: u64 = 0;
            for (down.first..down.end) |j| {
                for (across.first..across.end) |i| {
                    const share_down = test_overlap(@intCast(y), @intCast(j), down);
                    const share_across = test_overlap(@intCast(x), @intCast(i), across);
                    sum += @as(u64, source[j * source_size.width + i]) * share_across * share_down;
                }
            }
            target[y * target_size.width + x] = @intCast((sum + total / 2) / total);
        }
    }
}

/// The source pixels target pixel `index` of a side of `source` pixels made `target`
/// may cover, from `first` to before `end`, and the side's lengths, for the tests.
const TestOverlaps = struct { first: u32, end: u32, source: u32, target: u32 };

fn test_overlaps(index: u32, source: u32, target: u32) TestOverlaps {
    assert(index < target);
    const first: u32 = @intCast(@as(u64, index) * source / target);
    const end: u32 = @intCast(div_ceil(u64, (@as(u64, index) + 1) * source, target));
    assert(first < end);
    return .{ .first = first, .end = end, .source = source, .target = target };
}

/// How much of source pixel `index` target pixel `target_index` covers, in `target`ths
/// of a source pixel: their spans' overlap.
fn test_overlap(target_index: u32, index: u32, side: TestOverlaps) u64 {
    assert(index >= side.first);
    assert(index < side.end);
    const from = @max(@as(u64, target_index) * side.source, @as(u64, index) * side.target);
    const to = @min(@as(u64, target_index + 1) * side.source, @as(u64, index + 1) * side.target);
    return if (to > from) to - from else 0;
}

fn test_scaled(source: []const u8, source_size: Size, size: Size, order: Order) ![]u8 {
    assert(source.len == @as(u64, source_size.width) * source_size.height);
    assert(size.width > 0);
    var sink = Sink{ .size = size, .out = std.testing.allocator };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try sink.begin(arena.allocator(), source_size, order);
    const width = source_size.width;
    if (order == .rows) {
        for (0..source_size.height) |y| sink.put_row(source[y * width ..][0..width]);
        return sink.finish();
    }
    // Adam7's passes, as a PNG's come
    const starts = [_][2]u8{
        .{ 0, 0 }, .{ 4, 0 }, .{ 0, 4 }, .{ 2, 0 }, .{ 0, 2 }, .{ 1, 0 }, .{ 0, 1 },
    };
    const steps = [_][2]u8{
        .{ 8, 8 }, .{ 8, 8 }, .{ 4, 8 }, .{ 4, 4 }, .{ 2, 4 }, .{ 2, 2 }, .{ 1, 2 },
    };
    var values: [64]u8 = undefined;
    for (starts, steps) |start, step| {
        var y: u32 = start[1];
        while (y < source_size.height) : (y += step[1]) {
            var count: u32 = 0;
            var x: u32 = start[0];
            while (x < width) : (x += step[0]) {
                values[count] = source[y * width + x];
                count += 1;
            }
            sink.put_pass_row(y, start[0], step[0], values[0..count]);
        }
    }
    return sink.finish();
}

test "rows scaled as they come are exactly the whole picture scaled" {
    var prng = std.Random.DefaultPrng.init(0x726f7773);
    const random = prng.random();
    var source: [64 * 64]u8 = undefined;
    var whole: [80 * 80]u8 = undefined;
    for (0..400) |_| {
        const source_size = Size{
            .width = 1 + random.uintLessThan(u32, 64),
            .height = 1 + random.uintLessThan(u32, 64),
        };
        const size = Size{
            .width = 1 + random.uintLessThan(u32, 80),
            .height = 1 + random.uintLessThan(u32, 80),
        };
        const pixels = source[0 .. source_size.width * source_size.height];
        random.bytes(pixels);
        const want = whole[0 .. size.width * size.height];
        test_scale(pixels, source_size, want, size);
        for ([_]Order{ .rows, .passes }) |order| {
            const got = try test_scaled(pixels, source_size, size, order);
            defer std.testing.allocator.free(got);
            try std.testing.expectEqualSlices(u8, want, got);
        }
    }
}

test "the rows left filled with one gray at once are those rows put one by one" {
    // A picture whose data ran out is finished so, its missing rows never made one by
    // one: the same grays, at its own size, grown or shrunk by any boxes
    var prng = std.Random.DefaultPrng.init(0x66696c6c);
    const random = prng.random();
    var source: [64 * 64]u8 = undefined;
    for (0..400) |_| {
        const source_size = Size{
            .width = 1 + random.uintLessThan(u32, 64),
            .height = 1 + random.uintLessThan(u32, 64),
        };
        const size = if (random.boolean()) source_size else Size{
            .width = 1 + random.uintLessThan(u32, 80),
            .height = 1 + random.uintLessThan(u32, 80),
        };
        const width = source_size.width;
        const pixels = source[0 .. width * source_size.height];
        random.bytes(pixels);
        const rows_put = random.uintAtMost(u32, source_size.height);
        const gray = random.int(u8);
        @memset(pixels[rows_put * width ..], gray);
        const want = try test_scaled(pixels, source_size, size, .rows);
        defer std.testing.allocator.free(want);
        var sink = Sink{ .size = size, .out = std.testing.allocator };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try sink.begin(arena.allocator(), source_size, .rows);
        for (0..rows_put) |y| sink.put_row(pixels[y * width ..][0..width]);
        sink.fill_rest(gray);
        const got = sink.finish();
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualSlices(u8, want, got);
    }
}

test "a picture kept at its size comes out as it went in" {
    var source: [12 * 7]u8 = undefined;
    for (&source, 0..) |*pixel, index| pixel.* = @intCast(index * 3 % 256);
    const size = Size{ .width = 12, .height = 7 };
    for ([_]Order{ .rows, .passes }) |order| {
        const got = try test_scaled(&source, size, size, order);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualSlices(u8, &source, got);
    }
}

test "rows scaled as they come are the whole picture scaled, wide and in large boxes" {
    // Rows of hundreds of pixels, and boxes of any shape: grown, shrunk by fractions,
    // shrunk to a few pixels of thousands of samples each
    var prng = std.Random.DefaultPrng.init(0x626f786573);
    const random = prng.random();
    const source = try std.testing.allocator.alloc(u8, 700 * 90);
    defer std.testing.allocator.free(source);
    var whole: [300 * 60]u8 = undefined;
    for (0..120) |index| {
        const source_size = Size{
            .width = 1 + random.uintLessThan(u32, 700),
            .height = 1 + random.uintLessThan(u32, 90),
        };
        // Every third picture shrunk to a few pixels
        const small = index % 3 == 0;
        const size = Size{
            .width = 1 + random.uintLessThan(u32, if (small) 4 else 300),
            .height = 1 + random.uintLessThan(u32, if (small) 2 else 60),
        };
        const pixels = source[0 .. source_size.width * source_size.height];
        random.bytes(pixels);
        const want = whole[0 .. size.width * size.height];
        test_scale(pixels, source_size, want, size);
        const got = try test_scaled(pixels, source_size, size, .rows);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualSlices(u8, want, got);
    }
}

test "the whole picture's box mean averages down, repeats up, and mixes where a pixel straddles" {
    const four = [_]u8{ 0, 100, 200, 100 };
    var one: [1]u8 = undefined;
    test_scale(&four, .{ .width = 2, .height = 2 }, &one, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(@as(u8, 100), one[0]);
    const two = [_]u8{ 10, 20 };
    var wide: [4]u8 = undefined;
    test_scale(&two, .{ .width = 2, .height = 1 }, &wide, .{ .width = 4, .height = 1 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 10, 20, 20 }, &wide);
    // The middle of three pixels covers a third of each sample: their mean
    var three: [3]u8 = undefined;
    test_scale(&two, .{ .width = 2, .height = 1 }, &three, .{ .width = 3, .height = 1 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 15, 20 }, &three);
    // Two of three samples to one pixel each, a sample and a half: the middle split
    const row = [_]u8{ 0, 101, 200 };
    var halves: [2]u8 = undefined;
    test_scale(&row, .{ .width = 3, .height = 1 }, &halves, .{ .width = 2, .height = 1 });
    // (0 * 2 + 101) / 3 = 33.67, (101 + 200 * 2) / 3 = 167: each rounded to the nearest
    try std.testing.expectEqualSlices(u8, &[_]u8{ 34, 167 }, &halves);
}

test "a box of one gray averages to that gray, however many samples it takes" {
    // 5000 x 4000 white to one pixel: 20 million times 255, past what 32 bits hold
    const one = Size{ .width = 1, .height = 1 };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u8{ 0, 1, 128, 254, 255 }) |gray| {
        var sink = Sink{ .size = one, .out = std.testing.allocator };
        try sink.begin(arena.allocator(), .{ .width = 5000, .height = 4000 }, .rows);
        const row: [5000]u8 = @splat(gray);
        for (0..4000) |_| sink.put_row(&row);
        const got = sink.finish();
        defer std.testing.allocator.free(got);
        try std.testing.expectEqual(gray, got[0]);
    }
}

test "the whole picture's box mean sums a box past 32 bits" {
    // 5000 x 4000 white to one pixel: 20 million times 255, past what 32 bits hold
    const size = Size{ .width = 5000, .height = 4000 };
    const white = try std.testing.allocator.alloc(u8, size.width * size.height);
    defer std.testing.allocator.free(white);
    @memset(white, 255);
    var one: [1]u8 = undefined;
    test_scale(white, size, &one, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(@as(u8, 255), one[0]);
}
