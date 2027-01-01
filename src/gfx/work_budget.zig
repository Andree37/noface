//! What drawing one page may still do, in pieces of work: its content walked, its shapes,
//! its pictures' decoding and their samples. A piece is a nanosecond on the Paperwhite
//! (12th generation), and each kind of work has its price beside the code that does it.
const std = @import("std");
const assert = std.debug.assert;

/// What drawing one page may still do, in pieces of work. Once something asks more than is
/// left, the page's time is spent: nothing more is drawn or read.
pub const Budget = struct {
    left: u64,
    /// Whether something asked more than was left.
    spent: bool = false,

    /// All the work there is, for what is drawn on no page's time.
    pub const unlimited: Budget = .{ .left = std.math.maxInt(u64) };

    /// Whether `cost` more pieces fit: taken when they do, and all that's left when not.
    pub fn spend(budget: *Budget, cost: u64) bool {
        const fits = cost <= budget.left;
        if (fits) budget.left -= cost else budget.overspend();
        return fits;
    }

    /// Something asked more than it was given of what's left: nothing more fits.
    pub fn overspend(budget: *Budget) void {
        budget.left = 0;
        budget.spent = true;
    }

    /// Gives back `cost` pieces set aside for work that didn't take them, to a budget not
    /// spent since.
    pub fn give_back(budget: *Budget, cost: u64) void {
        if (budget.spent) assert(budget.left == 0);
        budget.left += if (budget.spent) 0 else cost;
        assert(budget.spent or budget.left >= cost);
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
    try std.testing.expect(budget.spend(7));
    budget.give_back(3);
    try std.testing.expectEqual(@as(u64, 3), budget.left);
    try std.testing.expect(!budget.spend(8));
    budget.give_back(5);
    try std.testing.expect(!budget.spend(1));
}
