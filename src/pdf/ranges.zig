//! Ranges of codes a font's maps give, each mapping its codes in turn (a CMap's CIDs,
//! cmap.zig; a composite font's widths, text_font.zig), made disjoint once they're read:
//! where ranges overlap, each code is the last range's that holds it, as later entries
//! win in both (9.7.5.3, 9.7.4.3) and other readers take them. Then a code is found by
//! halves in one range, whichever ranges a file overlaps.
const std = @import("std");
const assert = std.debug.assert;

/// The most ranges one map is read with: past any real font's (a CMap or a font's
/// widths names a few thousand at most), a bound on its reading, not its fonts.
pub const ranges_max = 1 << 16;

/// `given`, the ranges a map gives in its order, as disjoint ranges sorted by `first`,
/// in `alloc`: each code the last given range's that holds it. `Range` has `first` and
/// `last` (`u32`s, `first <= last`), and `part(range, first, last) Range`, its piece from
/// `first` to `last`, which `range` holds.
pub fn disjoint(
    comptime Range: type,
    alloc: std.mem.Allocator,
    given: []const Range,
) ![]const Range {
    assert(given.len <= ranges_max);
    for (given) |range| assert(range.first <= range.last);
    // Where the ranges start and end: between two of these, the same ranges hold
    var bounds = try alloc.alloc(u64, 2 * given.len);
    for (given, 0..) |range, i| {
        bounds[2 * i] = range.first;
        bounds[2 * i + 1] = @as(u64, range.last) + 1;
    }
    std.sort.pdq(u64, bounds, {}, std.sort.asc(u64));
    bounds = bounds[0..unique(bounds)];
    // The ranges in the order they start, and those started so far, the last given first
    const order = try alloc.alloc(u32, given.len);
    for (order, 0..) |*place, i| place.* = @intCast(i);
    std.sort.pdq(u32, order, given, Order(Range).starts_before);
    var started: Started = .initContext({});
    try started.ensureTotalCapacity(alloc, given.len);
    var out: std.ArrayList(Range) = try .initCapacity(alloc, bounds.len);
    var next: u32 = 0; // The next range in `order` to start
    var last_source: ?u32 = null; // The range `out`'s last piece is of
    for (bounds, 0..) |at, i| {
        if (i + 1 == bounds.len) break; // Past the last bound, no range holds a code
        for (order[next..]) |index| {
            if (given[index].first != at) break;
            try started.push(alloc, index); // Into the room made for each above
            next += 1;
        }
        // The last given of those started that still hold `at`; ended ones let go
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
    assert(next == given.len);
    assert(out.items.len < bounds.len or bounds.len == 0);
    return out.items;
}

/// The ranges started, by their place in the order given: the last given on top.
/// The range of `ranges`, disjoint and sorted by `first` as `disjoint` makes them, that
/// holds `code`, found by halves: null for none.
pub fn find(comptime Range: type, ranges: []const Range, code: u32) ?Range {
    // The ranges starting at or before it, the last of them the one that may hold it
    const before = std.sort.partitionPoint(Range, ranges, code, Starts(Range).by);
    assert(before <= ranges.len);
    if (before == 0) return null;
    const range = ranges[before - 1];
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
    assert(values.len <= 2 * ranges_max); // Each range's start and end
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

test "overlapping ranges are made disjoint, each code by the last range holding it" {
    // A wide range given first, a narrow one inside it later, and one past both: once,
    // a code was found in the last range starting before it alone, so 15 (in the wide
    // range, past the narrow one) was taken as in none
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const given = [_]TestRange{
        .{ .first = 0, .last = 20, .value = 100 },
        .{ .first = 5, .last = 9, .value = 500 },
        .{ .first = 30, .last = 30, .value = 7 },
    };
    const made = try disjoint(TestRange, arena.allocator(), &given);
    const want = [_]TestRange{
        .{ .first = 0, .last = 4, .value = 100 },
        .{ .first = 5, .last = 9, .value = 500 },
        .{ .first = 10, .last = 20, .value = 110 },
        .{ .first = 30, .last = 30, .value = 7 },
    };
    try std.testing.expectEqualSlices(TestRange, &want, made);
    // The narrow range given first: the wide one later covers it, one range again
    const covered = [_]TestRange{ given[1], given[0] };
    const whole = try disjoint(TestRange, arena.allocator(), &covered);
    try std.testing.expectEqualSlices(TestRange, given[0..1], whole);
    // The highest code there is: its end is past what 32 bits hold
    const top = [_]TestRange{.{ .first = 0xffff_fff0, .last = 0xffff_ffff, .value = 0 }};
    const highest = try disjoint(TestRange, arena.allocator(), &top);
    try std.testing.expectEqualSlices(TestRange, &top, highest);
}
