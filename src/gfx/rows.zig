//! Pictures leave the decoders row by row, into a `Sink` that scales them to the size
//! wanted as they come, so a whole picture is never held: a box filter whose sums are
//! kept per picture column while rows come in order, or per pixel while an interlaced
//! PNG's passes come. The grays are exactly `test_scale`'s, the box filter over a
//! whole picture written out plainly, which the tests hold them to.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const decoded = @import("decoded.zig");

pub const Size = struct { width: u32, height: u32 };

/// How rows come: in order, top to bottom, or as an interlaced PNG's passes, each a
/// row with pixels some columns apart.
pub const Order = enum { rows, passes };

/// The source pixels target pixel `index` averages, of `source` along a side shrunk or
/// grown to `target`: as `test_scale` works them out.
pub const Span = struct { from: u32, to: u32 };

fn span(index: u32, source: u32, target: u32) Span {
    assert(index < target);
    assert(source > 0);
    const from: u32 = @intCast(@as(u64, index) * source / target);
    const to = @max(@as(u32, @intCast(@as(u64, index + 1) * source / target)), from + 1);
    assert(to <= source);
    return .{ .from = from, .to = to };
}

/// The target pixels source pixel `index` counts toward: one when a side shrinks, a
/// run when it grows (each of those that pixel alone). The other way round from `span`.
fn targets_of(index: u32, source: u32, target: u32) Span {
    assert(index < source);
    assert(target > 0);
    if (target <= source) {
        const only: u32 = @intCast(((@as(u64, index) + 1) * target - 1) / source);
        return .{ .from = only, .to = only + 1 };
    }
    const from: u32 = @intCast(divide_up(@as(u64, index) * target, source));
    const to: u32 = @intCast(divide_up((@as(u64, index) + 1) * target, source));
    assert(to > from);
    return .{ .from = from, .to = to };
}

/// `a / b`, rounded up.
pub fn divide_up(a: u64, b: u64) u64 {
    assert(b > 0);
    assert(a <= std.math.maxInt(u64) - b);
    return (a + b - 1) / b;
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
        box: Boxes, // Rows in order, scaled
        cells: Sums, // Passes, scaled: a sum per target pixel
        done,
    };

    /// Sums of source grays, in 32 bits when a box is small enough that a multiply
    /// divides its sum by its area (`reciprocal_area_max`), which then fits them too:
    /// in 64 bits otherwise.
    pub const Sums = union(enum) { narrow: []u32, wide: []u64 };
    /// Boxes summed in 32 or 64 bits, as `Sums`.
    pub const Boxes = union(enum) { narrow: Box(u32), wide: Box(u64) };

    /// Rows summed into boxes as they come, in sums of type `Sum`: each source column's
    /// over the rows so far of a target row, then each target column's box summed
    /// straight from those once the target row's last source row has come.
    pub fn Box(comptime Sum: type) type {
        return struct {
            const Self = @This();

            /// A sum per source column, then a zero: what a box with no last column adds.
            sums: []Sum,
            /// Each target column's first source column.
            from: []u32,
            /// The source column a box wider than `columns_least` ends at, or the zero
            /// after the last column for one that isn't: every box adds one, so no
            /// pixel asks which it is.
            last: []u32,
            /// What divides each target column's box by its area (`divisor`): for a
            /// target row `rows_least` source rows tall, and one row taller.
            divisors: [2][]Sum,
            /// Shrunk, a side's boxes are as many source pixels across as it shrinks by,
            /// rounded down or up; grown, each is one.
            columns_least: u32,
            rows_least: u32,

            fn init(work: Allocator, source: Size, target: Size) !Self {
                assert(source.width > 0);
                assert(target.width > 0);
                const rows_most = @max(1, divide_up(source.height, target.height));
                const box = Self{
                    .sums = try work.alloc(Sum, source.width + 1),
                    .from = try work.alloc(u32, target.width),
                    .last = try work.alloc(u32, target.width),
                    .divisors = .{
                        try work.alloc(Sum, target.width),
                        try work.alloc(Sum, target.width),
                    },
                    .columns_least = @max(1, source.width / target.width),
                    .rows_least = @max(1, source.height / target.height),
                };
                assert(rows_most - box.rows_least <= 1);
                @memset(box.sums, 0);
                const by = box.divisors;
                for (box.from, box.last, by[0], by[1], 0..) |*from, *last, *short, *tall, x| {
                    const each = span(@intCast(x), source.width, target.width);
                    const width = each.to - each.from;
                    assert(width - box.columns_least <= 1);
                    from.* = each.from;
                    last.* = if (width > box.columns_least) each.to - 1 else source.width;
                    // What `emit_row` reads, unchecked
                    assert(each.from + box.columns_least <= source.width);
                    assert(last.* <= source.width);
                    short.* = divisor(Sum, @as(u64, box.rows_least) * width);
                    tall.* = divisor(Sum, rows_most * width);
                }
                return box;
            }
        };
    }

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
        // In 32 bits when a multiply divides a whole box of white by its area
        const box_pixels = divide_up(source.width, size.width) *
            divide_up(source.height, size.height);
        comptime assert(reciprocal_area_max * gray_max <= std.math.maxInt(u32));
        const narrow = box_pixels <= reciprocal_area_max;
        if (order == .rows) {
            // Rows add into a sum per source column, a whole row at a time, and are
            // summed across only once a target row is done: fewer steps than across
            // each row
            sink.mode = .{ .box = if (narrow)
                .{ .narrow = try Box(u32).init(work, source, size) }
            else
                .{ .wide = try Box(u64).init(work, source, size) } };
            return;
        }
        const sums: Sums = if (narrow)
            .{ .narrow = try work.alloc(u32, @intCast(count)) }
        else
            .{ .wide = try work.alloc(u64, @intCast(count)) };
        switch (sums) {
            inline else => |cells| @memset(cells, 0),
        }
        sink.mode = .{ .cells = sums };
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
            .box => |*boxes| switch (boxes.*) {
                .narrow => |*box| sink.put_row_box(u32, box, row),
                .wide => |*box| sink.put_row_box(u64, box, row),
            },
            .waiting, .scatter, .cells, .done => unreachable, // Rows come in order
        }
    }

    /// Adds a row to each source column's sum, and writes out every target row it ends.
    fn put_row_box(sink: *Sink, comptime Sum: type, box: *Box(Sum), row: []const u8) void {
        const sums = box.sums;
        const width = sink.source.width;
        assert(sink.mode == .box);
        assert(sums.len == @as(u64, width) + 1);
        assert(sums[width] == 0); // After the last column: what a narrow box adds
        // The last target row ends at the last source row: one is still to come
        assert(sink.rows_out < sink.size.height);
        const y = sink.rows_in - 1;
        const height = sink.size.height;
        const rows = span(sink.rows_out, sink.source.height, height);
        assert(rows.from <= y);
        assert(y < rows.to);
        // A target row's first source row starts its sums: none to clear before it
        if (y == rows.from) {
            start_row(Sum, sums[0..width], row[0..width]);
        } else {
            add_row(Sum, sums[0..width], row[0..width]);
        }
        if (rows.to != y + 1) return;
        // Target rows end in order; growing, several end at the same source row
        while (sink.rows_out < height) {
            const ended = span(sink.rows_out, sink.source.height, height);
            if (ended.to != y + 1) break;
            const line = sink.pixels[sink.rows_out * sink.size.width ..][0..sink.size.width];
            emit_row(Sum, line, box, ended.to - ended.from);
            sink.rows_out += 1;
        }
        // The next target row starts at a later source row, which starts its sums.
        // (Only a target row ending here could share this row, and every one was written.)
        if (sink.rows_out < height) {
            assert(span(sink.rows_out, sink.source.height, height).from > y);
        }
        assert(sink.rows_out <= height);
    }

    /// Every row still to come, in order, all of it `gray`: the same pixels as each row
    /// put, but written straight, the target row under way finished from one pass over
    /// its sums and each after it filled, so a picture whose data ran out early is done
    /// in the time of its target's rows, however many source rows it's missing.
    pub fn fill_rest(sink: *Sink, gray: u8) void {
        assert(sink.rows_in <= sink.source.height);
        const width = sink.size.width;
        switch (sink.mode) {
            .copy => {
                @memset(sink.pixels[sink.rows_in * width ..], gray);
                sink.rows_out = sink.size.height;
            },
            .box => |*boxes| switch (boxes.*) {
                .narrow => |*box| sink.fill_rest_box(u32, box, gray),
                .wide => |*box| sink.fill_rest_box(u64, box, gray),
            },
            .waiting, .scatter, .cells, .done => unreachable, // Rows come in order
        }
        sink.rows_in = sink.source.height;
        assert(sink.rows_out == sink.size.height);
    }

    /// `fill_rest` for rows summed into boxes.
    fn fill_rest_box(sink: *Sink, comptime Sum: type, box: *Box(Sum), gray: u8) void {
        assert(sink.mode == .box);
        const height = sink.size.height;
        if (sink.rows_out == height) return; // Every row came
        const source_width = sink.source.width;
        const rows = span(sink.rows_out, sink.source.height, height);
        assert(rows.to > sink.rows_in); // Its last source row is still to come
        if (rows.from < sink.rows_in) {
            // Begun: each column's sum gets the gray of every row it's still to come
            const left = rows.to - sink.rows_in;
            for (box.sums[0..source_width]) |*sum| sum.* += @as(Sum, gray) * left;
            // Target rows end in order; growing, several end at the same source row
            while (sink.rows_out < height) {
                const ended = span(sink.rows_out, sink.source.height, height);
                if (ended.to != rows.to) break;
                const line = sink.pixels[sink.rows_out * sink.size.width ..][0..sink.size.width];
                emit_row(Sum, line, box, ended.to - ended.from);
                sink.rows_out += 1;
            }
        }
        // Each box after it all the gray, which averages to itself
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
            .cells => |sums| switch (sums) {
                .narrow => |cells| sink.put_cells(u32, cells, y, x_start, x_step, values),
                .wide => |cells| sink.put_cells(u64, cells, y, x_start, x_step, values),
            },
            .waiting, .copy, .box, .done => unreachable, // Passes come as passes
        }
    }

    fn put_cells(
        sink: *Sink,
        comptime Sum: type,
        sums: []Sum,
        y: u32,
        x_start: u32,
        x_step: u32,
        values: []const u8,
    ) void {
        assert(sink.mode == .cells);
        assert(sums.len == @as(u64, sink.size.width) * sink.size.height);
        const width = sink.size.width;
        const rows = targets_of(y, sink.source.height, sink.size.height);
        for (values, 0..) |value, index| {
            const x: u32 = @intCast(x_start + index * x_step);
            const columns = targets_of(x, sink.source.width, width);
            for (rows.from..rows.to) |row| {
                for (sums[row * width + columns.from ..][0 .. columns.to - columns.from]) |*sum| {
                    sum.* += value;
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
            .cells => |sums| switch (sums) {
                .narrow => |cells| sink.finish_cells(u32, cells),
                .wide => |cells| sink.finish_cells(u64, cells),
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

    fn finish_cells(sink: *Sink, comptime Sum: type, sums: []const Sum) void {
        assert(sink.mode == .cells);
        assert(sums.len == sink.pixels.len);
        const width = sink.size.width;
        for (0..sink.size.height) |row| {
            const rows = span(@intCast(row), sink.source.height, sink.size.height);
            for (0..width) |column| {
                const columns = span(@intCast(column), sink.source.width, width);
                const area = @as(Sum, rows.to - rows.from) * (columns.to - columns.from);
                sink.pixels[row * width + column] = @intCast(sums[row * width + column] / area);
            }
        }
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

/// Starts each source column's sum at a source row's gray, `row_lanes` columns at a
/// time. A hot loop: plain arguments.
fn start_row(comptime Sum: type, sums: []Sum, row: []const u8) void {
    assert(sums.len == row.len);
    assert(row.len > 0);
    const whole: u32 = @intCast(row.len - row.len % row_lanes);
    var at: u32 = 0;
    while (at < whole) : (at += row_lanes) {
        const values: @Vector(row_lanes, u8) = row[at..][0..row_lanes].*;
        sums[at..][0..row_lanes].* = @as(@Vector(row_lanes, Sum), values);
    }
    for (sums[whole..], row[whole..]) |*sum, value| sum.* = value;
}

/// Adds a source row to each source column's sum, `row_lanes` columns at a time. A hot
/// loop: plain arguments. Wrapping adds, as no sum can pass its type (`Sink.begin`
/// picked it so a box of white fits): the checks are only cost.
fn add_row(comptime Sum: type, sums: []Sum, row: []const u8) void {
    assert(sums.len == row.len);
    assert(row.len > 0);
    const Lanes = @Vector(row_lanes, Sum);
    const whole: u32 = @intCast(row.len - row.len % row_lanes);
    var at: u32 = 0;
    while (at < whole) : (at += row_lanes) {
        const values: @Vector(row_lanes, u8) = row[at..][0..row_lanes].*;
        const before: Lanes = sums[at..][0..row_lanes].*;
        sums[at..][0..row_lanes].* = before +% @as(Lanes, values);
    }
    for (sums[whole..], row[whole..]) |*sum, value| sum.* +%= value;
}

/// The lightest gray, which a box's sum is at most its area times.
const gray_max = std.math.maxInt(u8);

/// The largest box a 32-bit multiply averages exactly (`reciprocal`). With
/// m = floor((2^32 - 1) / area) and r its remainder, (sum + 1) * m / 2^32 is
/// (sum + 1) / area less (sum + 1) * (r + 1) / (area * 2^32), so it rounds down to
/// sum / area when (sum + 1) * (r + 1) <= 2^32: for every sum a box can have when
/// area * (gray_max * area + 1) <= 2^32, as r < area.
const reciprocal_area_max = std.math.sqrt(@as(u64, (1 << 32) / gray_max));

comptime {
    const most: u64 = reciprocal_area_max;
    assert(most * (gray_max * most + 1) <= 1 << 32);
    assert((most + 1) * (gray_max * (most + 1) + 1) > 1 << 32); // The largest such
}

/// What divides a box's sum by `area` with a multiply, for `divided`.
fn reciprocal(area: u32) u32 {
    assert(area > 0);
    assert(area <= reciprocal_area_max);
    return std.math.maxInt(u32) / area;
}

/// A box's sum divided by its area, with its `reciprocal`: one 32 by 32-bit multiply
/// to 64 bits, where a divide costs many more steps on the device. Wrapping and
/// truncated: a box's sum is far below 2^32 and its average a gray
/// (`reciprocal_area_max`, and a test of every area), so checks would only cost.
fn divided(sum: u32, by: u32) u8 {
    return @truncate((@as(u64, sum +% 1) * by) >> 32);
}

/// What `averaged` divides a box of `area` pixels by: a reciprocal for 32-bit sums,
/// the area itself for 64.
fn divisor(comptime Sum: type, area: u64) Sum {
    assert(area > 0);
    return switch (Sum) {
        u32 => reciprocal(@intCast(area)),
        u64 => area,
        else => @compileError("sums are 32 or 64 bits"),
    };
}

/// A box's sum divided by its area, given its `divisor`.
fn averaged(comptime Sum: type, sum: Sum, by: Sum) u8 {
    return switch (Sum) {
        u32 => divided(sum, by),
        u64 => @intCast(sum / by),
        else => @compileError("sums are 32 or 64 bits"),
    };
}

/// A target row of `rows` source rows from its source columns' sums, each box
/// averaged. A hot loop: no tests per pixel, and the box's slices read once.
fn emit_row(comptime Sum: type, line: []u8, box: *const Sink.Box(Sum), rows: u32) void {
    assert(line.len == box.from.len);
    assert(rows >= box.rows_least);
    assert(rows - box.rows_least <= 1);
    // Unchecked: `Box.init` kept every box's columns inside the sums
    const sums = box.sums.ptr;
    // The columns of a box between its first and its last
    const inside = box.columns_least - 1;
    const divisors = box.divisors[rows - box.rows_least];
    for (line, box.from, box.last, divisors) |*pixel, from, last, by| {
        // Wrapping, as no box's sum can pass its type
        var sum = sums[from] +% sums[last];
        for (sums[from + 1 ..][0..inside]) |column| sum +%= column;
        pixel.* = averaged(Sum, sum, by);
    }
}

/// The source pixels target pixel `target` covers along a side `source_length` long in
/// the source and `target_length` in the target: at least one.
fn test_covered(target: u32, source_length: u32, target_length: u32) Span {
    assert(target < target_length);
    assert(source_length > 0);
    const from: u32 = @intCast(@as(u64, target) * source_length / target_length);
    const to: u32 = @intCast(@as(u64, target + 1) * source_length / target_length);
    return .{ .from = from, .to = @max(to, from + 1) };
}

/// The box filter over a whole picture, written out plainly: each output pixel the
/// average of the source pixels it covers. What the sink's grays must be, for the tests.
pub fn test_scale(source: []const u8, source_size: Size, target: []u8, target_size: Size) void {
    assert(source_size.width > 0);
    assert(source_size.height > 0);
    assert(source.len >= @as(u64, source_size.width) * source_size.height);
    assert(target.len >= @as(u64, target_size.width) * target_size.height);
    // In 64 bits: a picture can be millions of pixels along one side, and a box of
    // millions of white pixels sums past 32 bits
    for (0..target_size.height) |y| {
        const rows = test_covered(@intCast(y), source_size.height, target_size.height);
        for (0..target_size.width) |x| {
            const columns = test_covered(@intCast(x), source_size.width, target_size.width);
            var sum: u64 = 0;
            for (rows.from..rows.to) |source_y| {
                const at = source_y * source_size.width;
                for (columns.from..columns.to) |source_x| sum += source[at + source_x];
            }
            const count = (rows.to - rows.from) * (columns.to - columns.from);
            target[y * target_size.width + x] = @intCast(sum / count);
        }
    }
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
    // Rows wider than the vectors that add them, ending part way through one, and
    // boxes of any shape: grown, shrunk by fractions, shrunk past what a multiply
    // divides (summed in 64 bits)
    var prng = std.Random.DefaultPrng.init(0x626f786573);
    const random = prng.random();
    const source = try std.testing.allocator.alloc(u8, 700 * 90);
    defer std.testing.allocator.free(source);
    var whole: [300 * 60]u8 = undefined;
    var kinds: [2]u32 = .{ 0, 0 }; // Pictures summed in 32 bits, then in 64
    for (0..120) |index| {
        const source_size = Size{
            .width = 1 + random.uintLessThan(u32, 700),
            .height = 1 + random.uintLessThan(u32, 90),
        };
        // Every third picture shrunk to a few pixels, its boxes past a multiply's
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
        const box_pixels = divide_up(source_size.width, size.width) *
            divide_up(source_size.height, size.height);
        const same = std.meta.eql(source_size, size);
        if (!same) kinds[@intFromBool(box_pixels > reciprocal_area_max)] += 1;
    }
    try std.testing.expect(kinds[0] > 0 and kinds[1] > 0);
}

test "a multiply divides every box's sum by its area exactly" {
    // Rounding (sum + 1) * reciprocal down only grows with the sum, so a quotient
    // right at both ends of each run of sums giving it is right all through the run
    var area: u32 = 1;
    while (area <= reciprocal_area_max) : (area += 1) {
        const by = reciprocal(area);
        for (0..std.math.maxInt(u8) + 1) |quotient| {
            const first: u32 = @intCast(quotient * area);
            try std.testing.expectEqual(@as(u8, @intCast(quotient)), divided(first, by));
            const last = first + area - 1;
            try std.testing.expectEqual(@as(u8, @intCast(quotient)), divided(last, by));
        }
    }
}

test "the largest boxes a multiply divides average each gray to itself" {
    // One box of all `reciprocal_area_max` pixels, a row of them and a square-ish block
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const one = Size{ .width = 1, .height = 1 };
    const shapes = [_]Size{
        .{ .width = reciprocal_area_max, .height = 1 },
        .{ .width = 57, .height = 72 },
    };
    comptime assert(57 * 72 == reciprocal_area_max);
    const row = try arena.allocator().alloc(u8, reciprocal_area_max);
    for (shapes) |shape| {
        for ([_]u8{ 0, 1, 128, 254, 255 }) |gray| {
            var sink = Sink{ .size = one, .out = std.testing.allocator };
            try sink.begin(arena.allocator(), shape, .rows);
            try std.testing.expect(sink.mode.box == .narrow);
            @memset(row, gray);
            for (0..shape.height) |_| sink.put_row(row[0..shape.width]);
            const got = sink.finish();
            defer std.testing.allocator.free(got);
            try std.testing.expectEqual(gray, got[0]);
        }
    }
}

test "a box too large for 32-bit sums is summed in 64" {
    // 5000 x 4000 white to one pixel: 20 million times 255 is past 32 bits
    const one = Size{ .width = 1, .height = 1 };
    var sink = Sink{ .size = one, .out = std.testing.allocator };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try sink.begin(arena.allocator(), .{ .width = 5000, .height = 4000 }, .rows);
    try std.testing.expectEqual(@as(usize, 5000 + 1), sink.mode.box.wide.sums.len);
    const white: [5000]u8 = @splat(255);
    for (0..4000) |_| sink.put_row(&white);
    const got = sink.finish();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqual(@as(u8, 255), got[0]);
    // A box a multiply divides sums in 32 bits, one a pixel larger in 64
    var small = Sink{ .size = one, .out = std.testing.allocator };
    const most = Size{ .width = reciprocal_area_max, .height = 1 };
    try small.begin(arena.allocator(), most, .rows);
    try std.testing.expect(small.mode.box == .narrow);
    small.abandon();
    const past = Size{ .width = reciprocal_area_max + 1, .height = 1 };
    try small.begin(arena.allocator(), past, .rows);
    try std.testing.expect(small.mode.box == .wide);
    small.abandon();
}

test "the whole picture's box filter averages down and repeats up" {
    const four = [_]u8{ 0, 100, 200, 100 };
    var one: [1]u8 = undefined;
    test_scale(&four, .{ .width = 2, .height = 2 }, &one, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(@as(u8, 100), one[0]);
    const two = [_]u8{ 10, 20 };
    var wide: [4]u8 = undefined;
    test_scale(&two, .{ .width = 2, .height = 1 }, &wide, .{ .width = 4, .height = 1 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 10, 20, 20 }, &wide);
}

test "the whole picture's box filter sums a box past 32 bits" {
    // 5000 x 4000 white to one pixel: 20 million times 255, past what 32 bits hold
    const size = Size{ .width = 5000, .height = 4000 };
    const white = try std.testing.allocator.alloc(u8, size.width * size.height);
    defer std.testing.allocator.free(white);
    @memset(white, 255);
    var one: [1]u8 = undefined;
    test_scale(white, size, &one, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(@as(u8, 255), one[0]);
}
