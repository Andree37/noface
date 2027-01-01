//! The space a chapter's markup leaves between two paragraphs (CSS 2.1, 8.3.1): the margins
//! and padding of the blocks that end and start there, the empty lines, and a rule.
const std = @import("std");
const assert = std.debug.assert;

/// A line's height in ems, about: a browser's for usual text (CSS 2.1, 10.8.1).
pub const line_ems = 1.2;
/// The most space one leaves, past any page's height.
const ems_max = 30.0;
const tenths_per_line = 10;

comptime {
    assert(ems_max / line_ems * tenths_per_line <= std.math.maxInt(u8));
}

/// A block's space above or under its text, in ems of the book's.
pub const Edge = struct { margin: f32 = 0, padding: f32 = 0 };

/// What lies between the last paragraph read and the next.
pub const Gap = struct {
    /// What later margins are added to, in ems.
    settled: f32 = 0,
    /// The largest of the margins that meet, and the most negative.
    largest: f32 = 0,
    least: f32 = 0,
    /// A rule is drawn in it.
    rule: bool = false,
    /// The line it starts on has text or a picture.
    line_filled: bool = false,

    /// After a paragraph or a picture.
    pub const after_line: Gap = .{ .line_filled = true };

    /// A block starts, its margin outside its padding.
    pub fn open(gap: *Gap, edge: *const Edge) void {
        gap.meet(edge.margin);
        gap.pad(edge.padding);
        assert(!gap.line_filled);
    }

    /// A block ends.
    pub fn close(gap: *Gap, edge: *const Edge) void {
        gap.pad(edge.padding);
        gap.meet(edge.margin);
        assert(!gap.line_filled);
    }

    /// A line break: one on a line without text leaves the line empty.
    pub fn end_line(gap: *Gap) void {
        if (!gap.line_filled) gap.pad(line_ems);
        gap.line_filled = false;
        assert(gap.settled >= -ems_max);
    }

    /// A rule, on a line of its own.
    pub fn add_rule(gap: *Gap) void {
        gap.pad(line_ems);
        gap.rule = true;
        assert(!gap.line_filled);
    }

    /// A page starts here: what came before it stays on the last, a rule with it.
    pub fn start_page(gap: *Gap) void {
        gap.* = .{};
        assert(!gap.rule);
        assert(gap.tenths() == 0);
    }

    fn meet(gap: *Gap, margin: f32) void {
        assert(std.math.isFinite(margin));
        gap.line_filled = false;
        gap.largest = @min(@max(gap.largest, margin), ems_max);
        gap.least = @max(@min(gap.least, margin), -ems_max);
        assert(gap.largest >= gap.least);
    }

    fn pad(gap: *Gap, padding: f32) void {
        gap.line_filled = false;
        if (!(padding > 0)) return;
        gap.settled = std.math.clamp(gap.met() + padding, -ems_max, ems_max);
        gap.largest = 0;
        gap.least = 0;
        assert(gap.met() == gap.settled);
    }

    fn met(gap: *const Gap) f32 {
        return gap.settled + gap.largest + gap.least;
    }

    /// Its height in ems.
    fn ems(gap: *const Gap) f32 {
        return std.math.clamp(gap.met(), 0, ems_max);
    }

    /// Its height in tenths of a line.
    pub fn tenths(gap: *const Gap) u8 {
        return @intFromFloat(@round(gap.ems() / line_ems * tenths_per_line));
    }
};

test "margins that meet are the largest of them, a negative one taken off, padding added" {
    var gap: Gap = .after_line;
    gap.close(&.{ .margin = 1 });
    gap.open(&.{ .margin = 3 });
    gap.open(&.{ .margin = 2 });
    try std.testing.expectEqual(@as(f32, 3), gap.ems());
    gap.open(&.{ .margin = -1, .padding = 2 });
    try std.testing.expectEqual(@as(f32, 4), gap.ems());
    gap.open(&.{ .margin = 1 });
    try std.testing.expectEqual(@as(f32, 5), gap.ems());
    gap.open(&.{ .margin = -ems_max });
    try std.testing.expectEqual(@as(f32, 0), gap.ems());
    for (0..3) |_| gap.open(&.{ .padding = ems_max });
    try std.testing.expectEqual(@as(f32, ems_max), gap.ems());
}

test "a line break after text ends its line, and the next leaves one empty" {
    var gap: Gap = .after_line;
    gap.end_line();
    try std.testing.expectEqual(@as(f32, 0), gap.ems());
    gap.end_line();
    try std.testing.expectEqual(@as(f32, line_ems), gap.ems());
    gap.open(&.{});
    gap.end_line();
    try std.testing.expectEqual(@as(f32, 2 * line_ems), gap.ems());
}
