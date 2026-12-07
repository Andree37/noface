//! Where the font and picture decoders take their memory from: a budget, like
//! everything else, so glyph bitmaps and decoded pictures show up in its numbers.
//! There is none until one is given: the device and the scenarios give
//! the decoders' region (`setup.decoders`), and each tool or test its own, so nothing
//! decodes on memory nobody chose.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");

var budget_in_use: ?*memory.Budget = null;

/// Sends the decoders' allocations to `budget` from now on. Call before any font or
/// picture is used: a glyph's bitmap is freed, if ever, to the budget it came from.
pub fn use(budget: *memory.Budget) void {
    // A budget with no room could never hold a glyph
    assert(budget.limit > 0);
    budget_in_use = budget;
    assert(budget.live <= budget.limit);
}

/// Forgets the budget given to `use`: for a caller whose budget is about to go away (a
/// test's, or a scenario's), so nothing is left pointing at it.
pub fn stop_using(budget: *memory.Budget) void {
    assert(budget_in_use == budget); // Only the budget in use is let go of
    assert(budget.live <= budget.limit);
    budget_in_use = null;
}

/// Where the font and picture decoders take their memory from: the budget given to
/// `use`, which must have been called first.
pub fn allocator() std.mem.Allocator {
    const budget = budget_in_use orelse @panic("decoders used before decoder_memory.use");
    assert(budget.limit > 0);
    assert(budget.live <= budget.limit);
    return budget.allocator();
}

test "the decoders take their memory from the budget in use" {
    const limit = 1 << 20;
    const gpa = std.testing.allocator;
    var budget = memory.Budget{ .name = "decoders", .child = gpa, .limit = limit };
    use(&budget);
    defer stop_using(&budget);
    const block = try allocator().alloc(u8, 100);
    try std.testing.expectEqual(@as(u64, 100), budget.live);
    allocator().free(block);
    try std.testing.expectEqual(@as(u64, 0), budget.live);
    try std.testing.expectError(error.OutOfMemory, allocator().alloc(u8, 2 << 20));
}
