//! What drawing one page may still do, in pieces of work: a page's content walked
//! (pdf/walk.zig, which reads it through this file alone, lent), its shapes (raster.zig),
//! its pictures' decoding (jpx.zig, render/picture.zig) and their samples are charged to
//! it, and a picture or a glyph drawn on no page's time is given all the work there is.
//! A page's text read is charged the walk alone, on a budget of its own.
//!
//! A piece of work is a nanosecond on the Paperwhite (12th generation). Each kind of work
//! has its price beside the code that does it, fitted together to pages each made of one
//! kind of drawing and to the pdf.js corpus's slowest, drawn there by the app's own build
//! with its safety checks: most pages are charged what they took to half as much again,
//! none far less. So a change to one kind's code is measured there again.
const std = @import("std");
const assert = std.debug.assert;

/// What drawing one page may still do, in pieces of work (a page's starts at
/// render/page_work.zig `page_work_max`): an edge's rows, the pixels a shape covers, the
/// steps along a dash pattern, a picture's samples, the operators and bytes of content
/// read, each at its price. Once something asks more than is left, the page's time is
/// spent: nothing more is drawn or read.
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

    /// `cost` pieces, spent before as the most some work may take, that it didn't take:
    /// left again, unless the budget is spent since, which then stays spent.
    pub fn give_back(budget: *Budget, cost: u64) void {
        if (budget.left == 0) return;
        budget.left += cost; // No more than was spent of it, so no more than it began with
        assert(budget.left >= cost);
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

test "a budget is given back what work set aside didn't take, but not once it's spent" {
    var budget: Budget = .{ .left = 10 };
    try std.testing.expect(budget.spend(8));
    budget.give_back(5);
    try std.testing.expectEqual(@as(u64, 7), budget.left);
    try std.testing.expect(!budget.spend(8));
    budget.give_back(5);
    try std.testing.expect(!budget.spend(1));
}
