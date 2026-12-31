//! Ranges of codes a font's maps give, each mapping its codes in turn (ISO 32000-1: a
//! CMap's CIDs, 9.7.5.3; a composite font's widths, 9.7.4.3), made disjoint once they're
//! read, each code the last range's that holds it, and found by halves.
const std = @import("std");
const assert = std.debug.assert;

/// The most ranges one map is read with, past the few thousand of a real font's.
pub const ranges_max = 1 << 16;

/// `given`, the ranges a map gives in its order, as disjoint ranges sorted by `first`.
/// A `Range` has `first`, `last` and `part(range, first, last)`, its piece between them.
pub fn disjoint(
    comptime Range: type,
    alloc: std.mem.Allocator,
    given: []const Range,
) ![]const Range {
    assert(given.len <= ranges_max);
    for (given) |range| assert(range.first <= range.last);
    const bounds = try bounds_of(Range, alloc, given);
    const by_start = try alloc.alloc(u32, given.len);
    for (by_start, 0..) |*place, i| place.* = @intCast(i);
    std.sort.pdq(u32, by_start, given, Order(Range).starts_before);
    var started: Started = .initContext({});
    try started.ensureTotalCapacity(alloc, given.len);
    var out: std.ArrayList(Range) = try .initCapacity(alloc, bounds.len);
    var started_count: u32 = 0;
    var last_source: ?u32 = null;
    for (0..bounds.len -| 1) |i| {
        const at = bounds[i];
        for (by_start[started_count..]) |index| {
            if (given[index].first != at) break;
            try started.push(alloc, index);
            started_count += 1;
        }
        while (started.peek()) |top| {
            if (given[top].last >= at) break;
            _ = started.pop();
        }
        const top = started.peek() orelse {
            last_source = null;
            continue;
        };
        const piece_last: u32 = @intCast(bounds[i + 1] - 1);
        out.appendAssumeCapacity(given[top].part(@intCast(at), piece_last));
        if (last_source == top) merge(Range, &out, given[top]);
        last_source = top;
    }
    assert(started_count == given.len);
    assert(out.items.len < bounds.len or bounds.len == 0);
    return out.items;
}

/// Where the ranges of `given` start and are past their end, sorted, each once: between
/// two of these, the same ranges hold every code.
fn bounds_of(comptime Range: type, alloc: std.mem.Allocator, given: []const Range) ![]const u64 {
    const bounds = try alloc.alloc(u64, 2 * given.len);
    for (given, 0..) |range, i| {
        bounds[2 * i] = range.first;
        bounds[2 * i + 1] = @as(u64, range.last) + 1;
    }
    std.sort.pdq(u64, bounds, {}, std.sort.asc(u64));
    const kept = bounds[0..unique(bounds)];
    assert(kept.len != 1);
    if (kept.len > 0) assert(kept[0] < kept[kept.len - 1]);
    return kept;
}

/// The range that holds `code`, of `ranges` as `disjoint` makes them: null for none.
pub fn find(comptime Range: type, ranges: []const Range, code: u32) ?Range {
    const starting_by = std.sort.partitionPoint(Range, ranges, code, Starts(Range).by);
    assert(starting_by <= ranges.len);
    if (starting_by == 0) return null;
    const range = ranges[starting_by - 1];
    assert(range.first <= code);
    assert(range.first <= range.last);
    return if (code <= range.last) range else null;
}

/// Whether a range starts at or before a code: true for a sorted list's first ones.
fn Starts(comptime Range: type) type {
    return struct {
        fn by(code: u32, range: Range) bool {
            return range.first <= code;
        }
    };
}

/// The ranges started, by their place in the order given: the last given on top.
const Started = std.PriorityQueue(u32, void, later_first);

fn later_first(_: void, left: u32, right: u32) std.math.Order {
    return std.math.order(right, left);
}

fn Order(comptime Range: type) type {
    comptime assert(@FieldType(Range, "first") == u32);
    comptime assert(@FieldType(Range, "last") == u32);
    return struct {
        /// Whether range `left` starts before `right`, or at once and is given first.
        fn starts_before(given: []const Range, left: u32, right: u32) bool {
            if (given[left].first != given[right].first) {
                return given[left].first < given[right].first;
            }
            return left < right;
        }
    };
}

/// The sorted `values` with each kept once, at their start: how many there are.
fn unique(values: []u64) u32 {
    assert(values.len <= 2 * ranges_max);
    var count: u32 = 0;
    for (values) |value| {
        if (count > 0 and values[count - 1] == value) continue;
        values[count] = value;
        count += 1;
    }
    assert(count <= values.len);
    return count;
}

/// `out`'s last two pieces, both of `source` and one after the other, joined in one.
fn merge(comptime Range: type, out: *std.ArrayList(Range), source: Range) void {
    const pieces = out.items;
    assert(pieces.len >= 2);
    const before = pieces[pieces.len - 2];
    const after = pieces[pieces.len - 1];
    assert(before.last + 1 == after.first);
    pieces[pieces.len - 2] = source.part(before.first, after.last);
    out.items.len -= 1;
}

/// A test range: codes to values from `value` on.
const TestRange = struct {
    first: u32,
    last: u32,
    value: u32,

    fn part(range: TestRange, first: u32, last: u32) TestRange {
        assert(range.first <= first);
        assert(last <= range.last);
        return .{ .first = first, .last = last, .value = range.value + (first - range.first) };
    }
};

const test_wide: TestRange = .{ .first = 0, .last = 20, .value = 100 };
const test_narrow: TestRange = .{ .first = 5, .last = 9, .value = 500 };
const test_apart: TestRange = .{ .first = 30, .last = 30, .value = 7 };

test "a wide range holds its codes on both sides of a narrow one given after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const given = [_]TestRange{ test_wide, test_narrow, test_apart };
    const made = try disjoint(TestRange, arena.allocator(), &given);
    const want = [_]TestRange{
        .{ .first = 0, .last = 4, .value = 100 },
        .{ .first = 5, .last = 9, .value = 500 },
        .{ .first = 10, .last = 20, .value = 110 },
        .{ .first = 30, .last = 30, .value = 7 },
    };
    try std.testing.expectEqualSlices(TestRange, &want, made);
    try std.testing.expectEqual(want[2], find(TestRange, made, 15).?);
    try std.testing.expect(find(TestRange, made, 25) == null);
}

test "a wide range given after a narrow one inside it covers it, one range again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const given = [_]TestRange{ test_narrow, test_wide };
    const made = try disjoint(TestRange, arena.allocator(), &given);
    try std.testing.expectEqualSlices(TestRange, &.{test_wide}, made);
}

test "a range up to the highest code there is keeps its end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code_max = std.math.maxInt(u32);
    const highest = [_]TestRange{.{ .first = code_max - 15, .last = code_max, .value = 0 }};
    const made = try disjoint(TestRange, arena.allocator(), &highest);
    try std.testing.expectEqualSlices(TestRange, &highest, made);
}

test "a map of no ranges is of none once disjoint" {
    const made = try disjoint(TestRange, std.testing.allocator, &.{});
    try std.testing.expectEqual(0, made.len);
}
