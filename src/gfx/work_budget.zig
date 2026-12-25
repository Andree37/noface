//! What drawing one page may still do, in pieces of work: a page's content walked
//! (pdf/walk.zig, which reads it through this file alone, lent), its shapes (raster.zig),
//! its pictures' decoding (jpx.zig, render/picture.zig) and their samples are charged to
//! it, and a picture or a glyph drawn on no page's time is given all the work there is.
//! A page's text read is charged the walk alone, on a budget of its own.
const std = @import("std");
const assert = std.debug.assert;

/// What drawing one page may still do, in pieces of work (a page's starts at
/// render/page_work.zig `page_work_max`): a piece is a cell an edge steps through, a pixel a
/// shape's rows and columns reach, a step along a dash pattern, a sample of a picture, a
/// share of an operator or a byte of content read. Once something asks more than is
/// left, the page's time is spent: nothing more is drawn or read.
pub const Budget = struct {
    left: u64,

    /// Work done on no page's time (a book's picture, a cover, a font's glyph, a test's
    /// shape): all the work there is.
    pub const unlimited: Budget = .{ .left = std.math.maxInt(u64) };

    /// Whether `cost` more pieces fit, taken when they do; when they don't, none are
    /// left for anything after.
    pub fn spend(budget: *Budget, cost: u64) bool {
        const fits = cost <= budget.left;
        budget.left = if (fits) budget.left - cost else 0;
        return fits;
    }
};

test "a budget pays what fits, and nothing more once something doesn't" {
    var budget: Budget = .{ .left = 10 };
    try std.testing.expect(budget.spend(4));
    try std.testing.expectEqual(@as(u64, 6), budget.left);
    try std.testing.expect(!budget.spend(7));
    try std.testing.expectEqual(@as(u64, 0), budget.left);
    try std.testing.expect(!budget.spend(1));
}
