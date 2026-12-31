//! Where a page laid out by its file (a PDF) has ink, for cropping it: its middle, its head
//! and foot bands, and its column of text. Found from counts of ink across its rows and
//! columns, by the same rules for ink drawn (render/crop.zig) and for its text's boxes
//! (pdf/text_ink.zig). All as the page is shown, top down, in shares of its width and height.
const std = @import("std");
const assert = std.debug.assert;

/// A row or column at the ink's edge holding fewer inked cells is a speck (dust, a scan's
/// shadow): a millimetre or so, on a page at a quarter of a Kindle's screen or in points.
pub const speck_max = 3;
/// A head or foot band is a line of small type, no more than this share of the page high: a
/// heading or a figure is taller.
const band_parts = 40;
/// Running heads and page numbers are set within this share of the page from its edge.
const band_within_parts = 10;
/// The least gap between a band and the rest, as a share of the page: more than there is
/// between lines of text, so a page's first line is no band.
const band_gap_parts = 50;
/// The least share of the middle's inked rows that a column of text covers, at its edge too:
/// a number or a note hanging in the margin beside a few lines covers fewer.
const column_rows_parts = std.enums.EnumArray(Counted, u32).init(.{
    .drawn = 20,
    .boxes = 4,
});

/// How a page's ink was counted.
pub const Counted = enum {
    /// Pixels drawn: a letter inks few of its rows at its edge.
    drawn,
    /// Letters' boxes laid out: each fills its line's height.
    boxes,
};

comptime {
    const band_fits_near_edge = band_parts > band_within_parts;
    const gap_fits_near_edge = band_gap_parts > band_within_parts;
    assert(band_fits_near_edge);
    assert(gap_fits_near_edge);
}

/// A part of the page, in shares of it: from `x0` to `x1` across, `y0` to `y1` down.
pub const Box = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    /// The box taking in both.
    pub fn join(a: Box, b: Box) Box {
        assert(a.x0 <= a.x1);
        assert(b.x0 <= b.x1);
        return .{
            .x0 = @min(a.x0, b.x0),
            .y0 = @min(a.y0, b.y0),
            .x1 = @max(a.x1, b.x1),
            .y1 = @max(a.y1, b.y1),
        };
    }
};

/// A thin band of ink at the page's top or foot, and where the rest of its ink starts
/// past the gap: under a head, over a foot.
pub const Band = struct { box: Box, rest: f32 };

/// Where a page's ink is.
pub const Shape = struct {
    /// All its ink but the head and foot bands.
    middle: Box,
    head: ?Band = null,
    foot: ?Band = null,
    /// The middle's column of text, across: the columns with ink on many of its rows.
    column: [2]f32,

    /// Its ink, with the head and the foot band or without (`head`, `foot` false).
    pub fn ink(s: Shape, head: bool, foot: bool) Box {
        assert(s.middle.x0 < s.middle.x1);
        assert(s.middle.y0 < s.middle.y1);
        var box = s.middle;
        if (head and s.head != null) box = box.join(s.head.?.box);
        if (foot and s.foot != null) box = box.join(s.foot.?.box);
        return box;
    }

    /// Whether it's a shape `shape_of` makes: what's read back from a file is held to this
    /// before anything takes it for a page's ink.
    pub fn well_made(s: Shape) bool {
        const m = s.middle;
        if (!(share(m.x0) and share(m.x1) and share(m.y0) and share(m.y1))) return false;
        if (!(m.x0 < m.x1 and m.y0 < m.y1)) return false;
        if (!(share(s.column[0]) and share(s.column[1]) and s.column[0] <= s.column[1])) {
            return false;
        }
        if (s.head) |h| {
            if (!(band_made(h) and h.box.y1 <= h.rest and h.rest <= m.y0)) return false;
        }
        if (s.foot) |f| {
            if (!(band_made(f) and f.rest <= f.box.y0 and m.y1 <= f.rest)) return false;
        }
        return true;
    }
};

/// Whether `v` is a share of the page: from its start to its end, never NaN.
fn share(v: f32) bool {
    return v >= 0 and v <= 1;
}

/// Whether band `b` lies within the page, some ink across and down.
fn band_made(b: Band) bool {
    const box = b.box;
    if (!(share(box.x0) and share(box.x1) and share(box.y0) and share(box.y1))) return false;
    return share(b.rest) and box.x0 < box.x1 and box.y0 < box.y1;
}

/// Rows of a page, by index from the top: one past the last and the first with ink,
/// and the rows of its head and foot bands.
pub const Rows = struct {
    count: u32,
    head: ?Span,
    foot: ?Span,

    /// The part of the page row `y` is in.
    pub fn part(r: Rows, y: u32) Part {
        assert(y < r.count);
        if (r.head) |h| if (y < h.end) return .head;
        if (r.foot) |f| if (y >= f.start) return .foot;
        return .middle;
    }
};

/// A band's rows, from `start` to one past `end`, and `rest`: the first row of the other ink
/// under a head, one past its last over a foot.
pub const Span = struct { start: u32, end: u32, rest: u32 };

pub const Part = enum { head, middle, foot };

/// Counts of ink in each column, over each part's rows, and how they were counted.
pub const Columns = struct {
    head: []const u32,
    middle: []const u32,
    foot: []const u32,
    counted: Counted,
};

/// The rows of a page whose rows hold `counts` inked cells each, top down: its head and
/// foot bands found. Null when it has no ink.
pub fn rows_of(counts: []const u32) ?Rows {
    assert(counts.len > 0);
    const count: u32 = @intCast(counts.len);
    const first = next_inked(counts, 0) orelse return null;
    const head = head_of(counts, first);
    const top = if (head) |h| h.rest else first;
    const foot = foot_of(counts, top);
    assert(foot == null or foot.?.start > top);
    return .{ .count = count, .head = head, .foot = foot };
}

/// The first band of ink, from row `first`, when it's a head.
fn head_of(counts: []const u32, first: u32) ?Span {
    const end = next_blank(counts, first);
    const rest = next_inked(counts, end) orelse return null;
    const head: Span = .{ .start = first, .end = end, .rest = rest };
    return if (thin(head, end, rest - end, @intCast(counts.len))) head else null;
}

/// The last band of ink, among the rows from `top`, one with ink, when it's a foot.
fn foot_of(counts: []const u32, top: u32) ?Span {
    const count: u32 = @intCast(counts.len);
    const last = last_inked(counts, top, count).?;
    const start = last_blank(counts, top, last) orelse return null;
    const rest_last = last_inked(counts, top, start).?;
    const foot: Span = .{ .start = start, .end = last + 1, .rest = rest_last + 1 };
    return if (thin(foot, count - start, start - rest_last - 1, count)) foot else null;
}

/// Whether band `b`, reaching `reach` rows from its edge of the page's `count` with a
/// gap of `gap` rows to the rest, is a head or a foot: thin, near the edge, apart.
fn thin(b: Span, reach: u32, gap: u32, count: u32) bool {
    assert(b.start < b.end);
    assert(reach <= count);
    const short = (b.end - b.start) * band_parts <= count;
    const near = reach * band_within_parts <= count;
    const apart = gap * band_gap_parts >= count;
    return short and near and apart;
}

/// Where the ink of a page with rows `rows` and column counts `columns` is; null when
/// what's left of it is specks alone in no column.
pub fn shape_of(rows: Rows, row_counts: []const u32, columns: Columns) ?Shape {
    assert(row_counts.len == rows.count);
    assert(columns.middle.len > 0);
    const width: f32 = @floatFromInt(columns.middle.len);
    const height: f32 = @floatFromInt(rows.count);
    const top = if (rows.head) |h| h.rest else 0;
    const end = if (rows.foot) |f| f.rest else rows.count;
    assert(top < end);
    const down = inked(row_counts[top..end]) orelse return null;
    const across = inked(columns.middle) orelse return null;
    const middle: Box = .{
        .x0 = @as(f32, @floatFromInt(across[0])) / width,
        .y0 = @as(f32, @floatFromInt(top + down[0])) / height,
        .x1 = @as(f32, @floatFromInt(across[1])) / width,
        .y1 = @as(f32, @floatFromInt(top + down[1])) / height,
    };
    var inked_rows: u32 = 0;
    for (row_counts[top..end]) |c| inked_rows += @intFromBool(c > 0);
    const parts = column_rows_parts.get(columns.counted);
    const dense = column(columns.middle, inked_rows / parts) orelse across;
    const made: Shape = .{
        .middle = middle,
        .head = band(rows.head, columns.head, width, height),
        .foot = band(rows.foot, columns.foot, width, height),
        .column = .{
            @as(f32, @floatFromInt(dense[0])) / width,
            @as(f32, @floatFromInt(dense[1])) / width,
        },
    };
    assert(made.well_made());
    return made;
}

/// Band `span` as shares of a page `width` by `height`, across where `counts` say it has
/// ink; null where they, counted over fewer rows, say it has none.
fn band(span: ?Span, counts: []const u32, width: f32, height: f32) ?Band {
    const s = span orelse return null;
    assert(s.start < s.end);
    assert(counts.len > 0);
    const across = inked(counts) orelse return null;
    return .{
        .box = .{
            .x0 = @as(f32, @floatFromInt(across[0])) / width,
            .y0 = @as(f32, @floatFromInt(s.start)) / height,
            .x1 = @as(f32, @floatFromInt(across[1])) / width,
            .y1 = @as(f32, @floatFromInt(s.end)) / height,
        },
        .rest = @as(f32, @floatFromInt(s.rest)) / height,
    };
}

/// The first and one past the last of `counts` (a column's) with ink on at least
/// `rows` rows, and more than a speck; null for none.
fn column(counts: []const u32, rows: u32) ?[2]u32 {
    assert(counts.len > 0);
    const least = @max(speck_max, rows);
    var first: ?u32 = null;
    var end: u32 = 0;
    for (counts, 0..) |c, x| {
        if (c < least) continue;
        if (first == null) first = @intCast(x);
        end = @as(u32, @intCast(x)) + 1;
    }
    const from = first orelse return null;
    assert(from < end);
    return .{ from, end };
}

/// The first and one past the last of `counts` that's more than a speck, or the specks'
/// when there's nothing else; null when there's no ink at all.
pub fn inked(counts: []const u32) ?[2]u32 {
    assert(counts.len > 0);
    const all = any_ink(counts) orelse return null;
    var first = all[0];
    while (first < all[1] and counts[first] < speck_max) first += 1;
    var end = all[1];
    while (end > first and counts[end - 1] < speck_max) end -= 1;
    if (first < end) return .{ first, end };
    return all;
}

/// The first and one past the last of `counts` with any ink, specks and all; null when
/// there's none.
pub fn any_ink(counts: []const u32) ?[2]u32 {
    assert(counts.len <= std.math.maxInt(u32));
    const first = next_inked(counts, 0) orelse return null;
    const last = last_inked(counts, first, @intCast(counts.len)).?;
    assert(first <= last);
    return .{ first, last + 1 };
}

/// The first row from `from` with ink; null for none.
fn next_inked(counts: []const u32, from: u32) ?u32 {
    assert(from <= counts.len);
    for (counts[from..], from..) |c, y| if (c > 0) return @intCast(y);
    return null;
}

/// The first row from `from` with no ink, or one past the last.
fn next_blank(counts: []const u32, from: u32) u32 {
    assert(from < counts.len);
    for (counts[from..], from..) |c, y| if (c == 0) return @intCast(y);
    return @intCast(counts.len);
}

/// The last row from `from` to before `end` with ink; null for none.
fn last_inked(counts: []const u32, from: u32, end: u32) ?u32 {
    assert(from <= end);
    assert(end <= counts.len);
    var y = end;
    while (y > from) : (y -= 1) if (counts[y - 1] > 0) return y - 1;
    return null;
}

/// Where the band ending at row `last` starts, past the blank rows over it; null when no
/// ink from `from` on lies over those.
fn last_blank(counts: []const u32, from: u32, last: u32) ?u32 {
    assert(from <= last);
    assert(counts[last] > 0);
    var y = last;
    while (y > from and counts[y - 1] > 0) y -= 1;
    const ink_over_gap = last_inked(counts, from, y) != null;
    return if (ink_over_gap) y else null;
}

/// The rows of a page of 400: lines of text 8 high with gaps of 3, from row 34 on.
fn test_lines() [400]u32 {
    var counts: [400]u32 = @splat(0);
    var y: u32 = 34;
    while (y + 8 < 360) : (y += 11) {
        for (y..y + 8) |r| counts[r] = 200;
    }
    return counts;
}

test "a thin band at the top, apart from the rest, is a head" {
    var counts = test_lines();
    for (16..22) |y| counts[y] = 50;
    const rows = rows_of(&counts).?;
    try std.testing.expectEqual(Span{ .start = 16, .end = 22, .rest = 34 }, rows.head.?);
    try std.testing.expectEqual(Part.head, rows.part(20));
    try std.testing.expectEqual(Part.middle, rows.part(22));
}

test "a page's first and last lines, no further apart than any, are no head and no foot" {
    const rows = rows_of(&test_lines()).?;
    try std.testing.expect(rows.head == null);
    try std.testing.expect(rows.foot == null);
}

test "a page number apart at the foot is a foot; a tall heading is not a head" {
    var counts: [400]u32 = @splat(0);
    const tall_heading = 90;
    const text = 200;
    const page_number = 9;
    for (20..60) |y| counts[y] = tall_heading;
    for (80..340) |y| counts[y] = text;
    for (380..386) |y| counts[y] = page_number;
    const rows = rows_of(&counts).?;
    try std.testing.expect(rows.head == null);
    try std.testing.expectEqual(Span{ .start = 380, .end = 386, .rest = 340 }, rows.foot.?);
    try std.testing.expect(rows_of(&@as([4]u32, @splat(0))) == null);
}

test "the column is where most rows have ink, past a number hanging beside it" {
    var middle: [100]u32 = @splat(0);
    const rows_of_text = 150;
    const rows_of_number = 6;
    for (20..80) |x| middle[x] = rows_of_text;
    for (5..12) |x| middle[x] = rows_of_number;
    var rows: [400]u32 = @splat(0);
    for (100..300) |y| rows[y] = 60;
    const r = rows_of(&rows).?;
    const none: [100]u32 = @splat(0);
    const columns: Columns = .{
        .head = &none,
        .middle = &middle,
        .foot = &none,
        .counted = .drawn,
    };
    const s = shape_of(r, &rows, columns).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), s.middle.x0, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), s.column[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), s.column[1], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), s.middle.y0, 0.001);
    try std.testing.expectEqual(s.middle, s.ink(true, true));
}

test "a speck at the ink's edge is passed over, a page of specks kept" {
    const counts = [_]u32{ 0, 1, 0, 0, 9, 12, 8, 0, 2, 0 };
    try std.testing.expectEqual([2]u32{ 4, 7 }, inked(&counts).?);
    const specks = [_]u32{ 0, 1, 0, 2, 0 };
    try std.testing.expectEqual([2]u32{ 1, 4 }, inked(&specks).?);
    try std.testing.expect(inked(&[_]u32{ 0, 0 }) == null);
    try std.testing.expectEqual([2]u32{ 1, 9 }, any_ink(&counts).?);
    try std.testing.expect(any_ink(&[_]u32{ 0, 0 }) == null);
}
