//! A PDF page's ink as its text lays it out: each letter's box counted into a grid of
//! the page as shown, a cell a point, and read by model/page_ink.zig's rules, as a page
//! drawn is. What the reader's crop takes a book's margins from without drawing its
//! pages (render/crop.zig). Text alone: a picture or a rule isn't in it, which the
//! reader's measure of each page it shows takes in.
const std = @import("std");
const assert = std.debug.assert;
const document = @import("document.zig");
const text = @import("text.zig");
const page_ink = @import("../model/page_ink.zig");

/// The most cells a side of the grid has: a page more than a metre and a half across
/// (a poster, or a damaged box) is counted coarser, its grid kept small.
const cells_max = 4096;

/// The cells a part of the grid takes: from the first to one past the last.
const Cells = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// Where page `page`'s ink is as its letters `chars` lay it out, counted in `work`;
/// null when it has no letters on it.
pub fn shape(
    work: std.mem.Allocator,
    page: document.Page,
    chars: []const text.Char,
) error{OutOfMemory}!?page_ink.Shape {
    assert(chars.len <= std.math.maxInt(u32));
    const size = page.shown_size();
    assert(size[0] > 0); // As every page's box has room
    assert(size[1] > 0);
    const grid: Grid = .{
        .page = page,
        .size = size,
        .width = cells(size[0]),
        .height = cells(size[1]),
    };
    const boxes = try runs(work, grid, chars);
    // Each count added from a cell to one past the last as a step up and a step down,
    // summed after: a run's cost, not its length's
    const rows = try work.alloc(u32, grid.height + 1);
    @memset(rows, 0);
    for (boxes) |at| step(rows, at.y0, at.y1, at.x1 - at.x0);
    total(rows);
    const split = page_ink.rows_of(rows[0..grid.height]) orelse return null;
    const part_length = grid.width + 1;
    const counts = try work.alloc(u32, 3 * part_length);
    @memset(counts, 0);
    const parts = [3][]u32{
        counts[0..part_length],
        counts[part_length..][0..part_length],
        counts[2 * part_length ..],
    };
    const head_end = if (split.head) |head| head.end else 0;
    const foot_start = if (split.foot) |foot| foot.start else grid.height;
    for (boxes) |at| {
        // The run's rows in each part: the head's, the middle's and the foot's
        step(parts[0], at.x0, at.x1, overlap(at, 0, head_end));
        step(parts[1], at.x0, at.x1, overlap(at, head_end, foot_start));
        step(parts[2], at.x0, at.x1, overlap(at, foot_start, grid.height));
    }
    for (parts) |part| total(part);
    const columns: page_ink.Columns = .{
        .head = parts[0][0..grid.width],
        .middle = parts[1][0..grid.width],
        .foot = parts[2][0..grid.width],
        .counted = .boxes,
    };
    return page_ink.shape_of(split, rows[0..grid.height], columns);
}

/// A page's grid: the page, its size as shown in points, and its cells across and down.
const Grid = struct { page: document.Page, size: [2]f32, width: u32, height: u32 };

/// The cells of the runs of letters `chars` sets on `grid`, in `work`: letters one
/// after another along a line, from the first's box to the last's, as one, as a line's
/// letters are in a page's content; the spaces between, which have no ink, taken in.
fn runs(work: std.mem.Allocator, grid: Grid, chars: []const text.Char) ![]const Cells {
    assert(grid.width > 0);
    assert(grid.height > 0);
    const boxes = try work.alloc(Cells, chars.len); // A run a letter at most
    var count: u32 = 0;
    var run: ?text.Char = null;
    for (chars) |char| {
        if (blank(char)) continue;
        if (run) |*current| {
            // Along the same line, further right: the run goes on
            if (current.y0 == char.y0 and current.y1 == char.y1 and char.x0 >= current.x0) {
                current.x1 = @max(current.x1, char.x1);
                continue;
            }
            if (cells_of(grid, current.*)) |at| {
                boxes[count] = at;
                count += 1;
            }
        }
        run = char;
    }
    if (run) |last| if (cells_of(grid, last)) |at| {
        boxes[count] = at;
        count += 1;
    };
    assert(count <= chars.len);
    return boxes[0..count];
}

/// Whether letter `char` is a space, which has no ink.
fn blank(char: text.Char) bool {
    if (char.code_point < 0x80) return std.ascii.isWhitespace(@intCast(char.code_point));
    return char.code_point == 0xa0; // A space that doesn't break
}

/// Adds `by` to `counts` from `from` to before `to`, as a step up at `from` and down at
/// `to`: what `total` sums. Wrapping, as a step down comes before what it takes from
/// is summed.
fn step(counts: []u32, from: u32, to: u32, by: u32) void {
    assert(from <= to);
    assert(to < counts.len);
    counts[from] +%= by;
    counts[to] -%= by;
}

/// Each of `counts` its steps summed from the first: what the steps add there.
fn total(counts: []u32) void {
    assert(counts.len > 0);
    var sum: u32 = 0;
    for (counts) |*count| {
        sum +%= count.*;
        count.* = sum;
    }
    assert(sum == 0); // Every step up stepped down again
}

/// The rows of `at` from row `from` to before `end`.
fn overlap(at: Cells, from: u32, end: u32) u32 {
    assert(at.y0 < at.y1);
    assert(from <= end);
    const low = @max(at.y0, from);
    const high = @min(at.y1, end);
    return if (low < high) high - low else 0;
}

/// A grid's cells along a side `points` long: a cell a point, at least one, at most
/// `cells_max`.
fn cells(points: f32) u32 {
    assert(points > 0);
    const most: f32 = @floatFromInt(cells_max);
    const count: u32 = @intFromFloat(@min(@ceil(points), most));
    return @max(count, 1);
}

/// The cells letter (or run) `char` takes on `grid`: null for one off the page.
fn cells_of(grid: Grid, char: text.Char) ?Cells {
    assert(grid.width > 0);
    assert(grid.height > 0);
    const first = shown(grid.page, grid.size, char.x0, char.y0);
    const second = shown(grid.page, grid.size, char.x1, char.y1);
    const width: f32 = @floatFromInt(grid.width);
    const height: f32 = @floatFromInt(grid.height);
    const x0 = std.math.clamp(@floor(@min(first[0], second[0]) * width), 0, width);
    const x1 = std.math.clamp(@ceil(@max(first[0], second[0]) * width), 0, width);
    const y0 = std.math.clamp(@floor(@min(first[1], second[1]) * height), 0, height);
    const y1 = std.math.clamp(@ceil(@max(first[1], second[1]) * height), 0, height);
    // Off the page, or a NaN: not on it
    if (!(x0 < x1 and y0 < y1)) return null;
    return .{
        .x0 = @intFromFloat(x0),
        .y0 = @intFromFloat(y0),
        .x1 = @intFromFloat(x1),
        .y1 = @intFromFloat(y1),
    };
}

/// Point (`x`, `y`) of page `page`, shown `size` points, as shares of it across and
/// down as shown, turned as the page asks, as render/fit.zig turns it.
// Assertions: arithmetic on the file's own numbers; the page's box checked as it's read.
fn shown(page: document.Page, size: [2]f32, x: f32, y: f32) [2]f32 {
    const right = x - page.crop.x0; // From the crop box's left, its bottom
    const up = y - page.crop.y0;
    const turn = page.rotate.shown(.{
        .scale = 1,
        .width = page.crop.width(),
        .height = page.crop.height(),
    });
    const at = turn.apply(right, up);
    return .{ at[0] / size[0], at[1] / size[1] };
}

test "a page's text lays out its ink: a running head apart, the column past a number" {
    const box: document.Box = .{ .x0 = 0, .y0 = 0, .x1 = 500, .y1 = 600 };
    const page: document.Page = .{
        .dict = .{},
        .media = box,
        .crop = box,
        .rotate = .none,
        .resources = .{},
    };
    var chars: std.ArrayList(text.Char) = .empty;
    defer chars.deinit(std.testing.allocator);
    const allocator = std.testing.allocator;
    // A head at the top, 8 points high, then 40 lines from x 100 to 400, 10 high, 14
    // apart, and a number hanging at x 70 beside one of them
    try chars.append(allocator, letter(100, 572, 300, 10));
    var line: u32 = 0;
    while (line < 40) : (line += 1) {
        const base = 540 - @as(f32, @floatFromInt(line)) * 14;
        try chars.append(allocator, letter(100, base, 300, 10));
    }
    try chars.append(allocator, letter(70, 540, 20, 10));
    try chars.append(allocator, .{
        .code_point = ' ',
        .x0 = 0,
        .y0 = 0,
        .x1 = 500,
        .y1 = 600,
        .size = 1,
    });
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ink = (try shape(arena.allocator(), page, chars.items)).?;
    try std.testing.expect(ink.head != null);
    try std.testing.expectApproxEqAbs(@as(f32, 0.14), ink.middle.x0, 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), ink.column[0], 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), ink.column[1], 0.005);
    // The page turned a quarter: its text's top is at the shown page's right
    var turned = page;
    turned.rotate = .quarter;
    const turned_ink = (try shape(arena.allocator(), turned, chars.items)).?;
    try std.testing.expect(turned_ink.middle.x1 > 0.9);
    try std.testing.expect(turned_ink.head == null);
}

/// A letter `wide` across from `x`, its baseline at `y`, `size` high, boxed as
/// text.zig boxes one.
fn letter(x: f32, y: f32, wide: f32, size: f32) text.Char {
    assert(wide > 0);
    assert(size > 0);
    return .{
        .code_point = 'a',
        .x0 = x,
        .y0 = y - size * 0.2,
        .x1 = x + wide,
        .y1 = y + size * 0.8,
        .size = size,
    };
}
