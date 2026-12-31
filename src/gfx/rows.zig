//! Pictures leave the decoders row by row, into a `Sink` that scales them to the size wanted
//! as they come, so a whole picture is never held: each target pixel is the box mean of the
//! source pixels under it (box_mean.zig), its footprint exactly its share of the picture.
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

/// The target pixels one source pixel counts toward, those whose footprints (`Side.exact`)
/// cover some of it: from `first` to before `end`.
const Targets = struct { first: u32, end: u32 };

fn targets_of(index: u32, source: u32, target: u32) Targets {
    assert(index < source);
    assert(target > 0);
    const start_in_targets = @as(u64, index) * target;
    const end_in_targets = start_in_targets + target;
    const first: u32 = @intCast(start_in_targets / source);
    const end: u32 = @intCast(div_ceil(u64, end_in_targets, source));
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

/// Where a decoder's rows go, once it calls `begin` with the picture's size: to `finish`,
/// which gives `size` pixels owned by `out`, or `abandon` for a decoding that failed.
pub const Sink = struct {
    /// The size the picture leaves at, whatever its own.
    size: Size,
    out: Allocator,
    source: Size = .{ .width = 0, .height = 0 },
    /// Made by `begin`: none while waiting.
    pixels: []u8 = &.{},
    mode: Mode = .waiting,
    rows_in: u32 = 0,
    rows_out: u32 = 0,

    /// How rows become the result: copied or scattered at the picture's own size, or
    /// summed into boxes when it's scaled.
    pub const Mode = union(enum) {
        waiting,
        /// Rows in order, as they are.
        copy,
        /// An interlaced picture's passes, as they are.
        scatter,
        /// Rows in order, scaled.
        box: Box,
        /// Passes, scaled: a sum per target pixel.
        cells: Cells,
        done,
    };

    /// Rows summed into target rows as they come, each source row read once and each target
    /// row written once, as its last source row comes.
    pub const Box = struct {
        /// Each target column's footprint across.
        columns: []Side,
        sums: Sums,

        pub const Sums = union(enum) {
            /// Each target row several source rows: a sum per source column, weighted
            /// across once the row is done.
            down: []u32,
            /// Each source row several target rows: weighted across once, into a sum per
            /// target column (`row`), and that into each target row it counts toward (`open`).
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
            .waiting, .scatter, .cells, .done => unreachable,
        }
    }

    /// Source row `y` into each target row it counts toward, times its share of each, each
    /// of those it ends written out.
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
            const starts_below = rows.first > y;
            if (starts_below) break;
            const share = rows.share(y);
            switch (box.sums) {
                .down => |open| box_mean.add_down(u32, open, row, share),
                .across => |across| for (across.open, across.row) |*sum, weighted| {
                    sum.* += weighted * share;
                },
            }
            const ends_below = rows.end > y + 1;
            if (ends_below) break;
            sink.write_open(box);
        }
        if (sink.rows_out < height) {
            assert(Side.exact(sink.rows_out, sink.source.height, height).end > y + 1);
        }
    }

    /// What the weights of every box add up to, their footprints being exact: the pixels of
    /// the whole picture.
    fn weights_total(sink: *const Sink) u64 {
        assert(sink.source.width > 0);
        assert(sink.source.height > 0);
        return @as(u64, sink.source.width) * sink.source.height;
    }

    /// The target row under way written out, each pixel the mean of its sums, and the
    /// next begun with none.
    fn write_open(sink: *Sink, box: *Box) void {
        assert(sink.rows_out < sink.size.height);
        const width = sink.size.width;
        const line = sink.pixels[sink.rows_out * width ..][0..width];
        const total = sink.weights_total();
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

    /// Every row still to come, in order, all of it `gray`, in the time of the target's rows,
    /// however many source rows are missing.
    pub fn fill_rest(sink: *Sink, gray: u8) void {
        assert(sink.rows_in <= sink.source.height);
        const width = sink.size.width;
        switch (sink.mode) {
            .copy => {
                @memset(sink.pixels[sink.rows_in * width ..], gray);
                sink.rows_out = sink.size.height;
            },
            .box => |*box| sink.fill_rest_box(box, gray),
            .waiting, .scatter, .cells, .done => unreachable,
        }
        sink.rows_in = sink.source.height;
        assert(sink.rows_out == sink.size.height);
    }

    /// `fill_rest` for rows summed into target rows: the row under way given `gray` for
    /// each share of it still to come, then every row after it `gray`.
    fn fill_rest_box(sink: *Sink, box: *Box, gray: u8) void {
        assert(sink.mode == .box);
        const height = sink.size.height;
        const every_row_came = sink.rows_out == height;
        if (every_row_came) return;
        const rows: Side = .exact(sink.rows_out, sink.source.height, height);
        assert(rows.end > sink.rows_in);
        const still = rows.total() - rows.before(sink.rows_in);
        const gray_across = @as(u64, gray) * sink.source.width;
        switch (box.sums) {
            .down => |open| for (open) |*sum| {
                sum.* += @intCast(gray * still);
            },
            .across => |across| for (across.open) |*sum| {
                sum.* += gray_across * still;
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
            .waiting, .copy, .box, .done => unreachable,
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
                const total = sink.weights_total();
                for (sink.pixels, cells.sums) |*pixel, sum| pixel.* = box_mean.mean(sum, total);
            },
            .scatter => {},
            .waiting, .done => unreachable,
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
        sink.out.free(sink.pixels);
        sink.* = .{ .size = sink.size, .out = sink.out };
        assert(sink.mode == .waiting);
    }
};

/// The most a column's sum holds: every row of the tallest picture, its shares adding up to
/// its height, times the lightest gray.
const column_sum_max = @as(u64, decoded.side_max) * std.math.maxInt(u8);

comptime {
    assert(column_sum_max <= std.math.maxInt(u32));
}

/// The box mean over a whole picture, written out plainly, each source pixel weighted by its
/// overlap with the target's across and down: what the sink's grays must be, for the tests.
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
    const adam7_starts = [_][2]u8{
        .{ 0, 0 }, .{ 4, 0 }, .{ 0, 4 }, .{ 2, 0 }, .{ 0, 2 }, .{ 1, 0 }, .{ 0, 1 },
    };
    const adam7_steps = [_][2]u8{
        .{ 8, 8 }, .{ 8, 8 }, .{ 4, 8 }, .{ 4, 4 }, .{ 2, 4 }, .{ 2, 2 }, .{ 1, 2 },
    };
    var values: [64]u8 = undefined;
    for (adam7_starts, adam7_steps) |start, step| {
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
        const to_a_few_pixels = index % 3 == 0;
        const size = Size{
            .width = 1 + random.uintLessThan(u32, if (to_a_few_pixels) 4 else 300),
            .height = 1 + random.uintLessThan(u32, if (to_a_few_pixels) 2 else 60),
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

test "the whole picture's box mean averages down and repeats up" {
    const four = [_]u8{ 0, 100, 200, 100 };
    var one: [1]u8 = undefined;
    test_scale(&four, .{ .width = 2, .height = 2 }, &one, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(@as(u8, 100), one[0]);
    const two = [_]u8{ 10, 20 };
    var wide: [4]u8 = undefined;
    test_scale(&two, .{ .width = 2, .height = 1 }, &wide, .{ .width = 4, .height = 1 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 10, 20, 20 }, &wide);
}

test "a target pixel that straddles two samples mixes them by how much it covers of each" {
    const two = [_]u8{ 10, 20 };
    var three: [3]u8 = undefined;
    test_scale(&two, .{ .width = 2, .height = 1 }, &three, .{ .width = 3, .height = 1 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 15, 20 }, &three);
    const row = [_]u8{ 0, 101, 200 };
    var halves: [2]u8 = undefined;
    test_scale(&row, .{ .width = 3, .height = 1 }, &halves, .{ .width = 2, .height = 1 });
    const thirds = [_]u32{ 0 * 2 + 101, 101 + 200 * 2 };
    const nearest = [_]u8{ (thirds[0] + 1) / 3, (thirds[1] + 1) / 3 };
    try std.testing.expectEqualSlices(u8, &nearest, &halves);
}

test "a box of one gray averages to that gray, however many samples it takes" {
    const one = Size{ .width = 1, .height = 1 };
    const many = Size{ .width = 5000, .height = 4000 };
    comptime assert(@as(u64, many.width) * many.height * 255 > std.math.maxInt(u32));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u8{ 0, 1, 128, 254, 255 }) |gray| {
        var sink = Sink{ .size = one, .out = std.testing.allocator };
        try sink.begin(arena.allocator(), many, .rows);
        const row: [many.width]u8 = @splat(gray);
        for (0..many.height) |_| sink.put_row(&row);
        const got = sink.finish();
        defer std.testing.allocator.free(got);
        try std.testing.expectEqual(gray, got[0]);
    }
}

test "the whole picture's box mean sums a box past 32 bits" {
    const size = Size{ .width = 5000, .height = 4000 };
    comptime assert(@as(u64, size.width) * size.height * 255 > std.math.maxInt(u32));
    const white = try std.testing.allocator.alloc(u8, size.width * size.height);
    defer std.testing.allocator.free(white);
    @memset(white, 255);
    var one: [1]u8 = undefined;
    test_scale(white, size, &one, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(@as(u8, 255), one[0]);
}
