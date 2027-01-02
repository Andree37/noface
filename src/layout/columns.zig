//! How wide a table's columns are on a page (CSS 2.1, 17.5.2.2): each as wide as its longest
//! word, the room left shared by what each still wants for its longest line.
const std = @import("std");
const assert = std.debug.assert;
const columns_max = @import("../model/table.zig").columns_max;

/// Where a cell is set across its table: from its left, in pixels.
pub const Reach = struct { left: f32, width: f32 };

/// Widths of a table's columns in whole pixels, a gap between each two of them.
pub const Widths = struct {
    count: u32,
    gap: f32,
    of: [columns_max]f32 = @splat(0),

    /// Makes the `span` columns from `column`, and the gaps between them, as wide as `need`
    /// together, each by as much more.
    pub fn widen(widths: *Widths, column: u32, span: u32, need: f32) void {
        assert(span > 0);
        assert(need >= 0);
        const have = widths.reach(column, span).width;
        if (need <= have) return;
        const more = @ceil((need - have) / @as(f32, @floatFromInt(span)));
        for (widths.of[column..][0..span]) |*width| width.* += more;
        assert(widths.reach(column, span).width >= need);
    }

    /// The columns from `column` on, `span` of them, and the gaps between them.
    pub fn reach(widths: *const Widths, column: u32, span: u32) Reach {
        assert(span > 0);
        assert(column + span <= widths.count);
        var left: f32 = 0;
        for (widths.of[0..column]) |width| left += width + widths.gap;
        var wide: f32 = -widths.gap;
        for (widths.of[column..][0..span]) |width| wide += width + widths.gap;
        assert(wide >= 0);
        return .{ .left = left, .width = wide };
    }

    /// The whole table's.
    pub fn total(widths: *const Widths) f32 {
        return widths.reach(0, widths.count).width;
    }

    /// These with what's left of `room` shared: a column that `wanted` has wider by an even share
    /// at most gets all of that, and the others theirs by how much each wants.
    pub fn shared(widths: *const Widths, wanted: *const Widths, room: f32) Widths {
        assert(widths.count == wanted.count);
        assert(widths.total() <= room);
        var left_over = room - widths.total();
        var wants: [columns_max]f32 = @splat(0);
        var wanting: u32 = 0;
        for (&wants, widths.of, wanted.of) |*want, least, most| {
            want.* = @max(most - least, 0);
            if (want.* > 0) wanting += 1;
        }
        var out = widths.*;
        for (0..widths.count) |_| {
            const even = left_over / @as(f32, @floatFromInt(@max(wanting, 1)));
            const index = for (wants, 0..) |want, index| {
                if (want > 0 and want <= even) break index;
            } else break;
            out.of[index] += wants[index];
            left_over -= wants[index];
            wants[index] = 0;
            wanting -= 1;
        }
        var wanted_more: f32 = 0;
        for (wants) |want| wanted_more += want;
        if (wanted_more > 0) {
            for (&out.of, wants) |*width, want| width.* += @floor(left_over * want / wanted_more);
        }
        assert(out.total() <= room);
        return out;
    }
};

const test_between = 10;

fn test_widths(widths: []const f32) Widths {
    var out: Widths = .{ .count = @intCast(widths.len), .gap = test_between };
    @memcpy(out.of[0..widths.len], widths);
    return out;
}

test "columns get their longest words, and share the room left by what each still wants" {
    const least = test_widths(&.{ 50, 100, 30 });
    const wanted = test_widths(&.{ 50, 300, 130 });
    const least_total = 50 + 100 + 30 + 2 * test_between;
    const none_left = least.shared(&wanted, least_total);
    try std.testing.expectEqual(least.of, none_left.of);
    const half = least.shared(&wanted, least_total + 150);
    try std.testing.expectEqualSlices(f32, &.{ 50, 200, 80 }, half.of[0..3]);
    const labels = least.shared(&test_widths(&.{ 60, 300, 130 }), least_total + 160);
    try std.testing.expectEqualSlices(f32, &.{ 60, 200, 80 }, labels.of[0..3]);
    const plenty = least.shared(&wanted, 1000);
    try std.testing.expectEqual(wanted.of, plenty.of);
    const second: Reach = .{ .left = 50 + test_between, .width = 300 };
    try std.testing.expectEqual(second, plenty.reach(1, 1));
}

test "a cell over several columns widens them only by what it needs more than they have" {
    var widths = test_widths(&.{ 50, 30, 20 });
    widths.widen(1, 2, 30 + test_between + 20);
    try std.testing.expectEqualSlices(f32, &.{ 50, 30, 20 }, widths.of[0..3]);
    widths.widen(1, 2, 30 + test_between + 20 + 7);
    try std.testing.expectEqualSlices(f32, &.{ 50, 34, 24 }, widths.of[0..3]);
    widths.widen(0, 1, 60.5);
    try std.testing.expectEqual(@as(f32, 61), widths.of[0]);
}
