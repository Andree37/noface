//! Where the screen's picture decoders take their memory from: the budget they're given,
//! and none before. It is the event loop's, which may lend it whole to a job beside it, so
//! no two threads ever touch it at once.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const workspace = @import("workspace.zig");

var budget_in_use: ?*memory.Budget = null;
/// The thread that gave the budget: the only one that decodes in it when it isn't lent.
var used_by: std.Thread.Id = undefined;
/// Whether the budget is lent to a job beside the event loop (`lend_beside`).
var lent_beside = false;

/// Sends the screen's decoding to `budget` from now on, on this thread alone.
pub fn use(budget: *memory.Budget) void {
    assert(budget.limit > 0);
    assert(!lent_beside);
    budget_in_use = budget;
    used_by = std.Thread.getCurrentId();
    assert(budget.live <= budget.limit);
}

/// Forgets the budget given to `use`, before it goes away.
pub fn stop_using(budget: *memory.Budget) void {
    assert(budget_in_use == budget);
    assert(!lent_beside);
    assert(used_by == std.Thread.getCurrentId());
    assert(budget.live <= budget.limit);
    budget_in_use = null;
}

/// The screen's decoders as pictures are decoded in them: the budget given to `use`, and a
/// picture's workspace limit.
pub fn lent() workspace.Memory {
    const budget = in_use();
    return .{ .parent = budget.allocator(), .limit = workspace.bytes_max };
}

/// Lends the budget in use to a job beside the event loop, which decodes in it, as given
/// by `lent` before, until it's taken back.
pub fn lend_beside() void {
    _ = in_use();
    lent_beside = true;
}

/// Takes back the budget lent to the job beside the event loop, which is done with it.
pub fn take_back() void {
    assert(lent_beside);
    lent_beside = false;
    _ = in_use();
}

/// The budget in use's line in the log (`memory.Budget.report`).
pub fn report() void {
    in_use().report();
}

/// The budget given to `use`, on the thread that gave it, not lent to a job beside.
fn in_use() *memory.Budget {
    const budget = budget_in_use orelse @panic("decoders used before decoder_memory.use");
    assert(used_by == std.Thread.getCurrentId());
    assert(!lent_beside);
    assert(budget.live <= budget.limit);
    return budget;
}

test "the screen's decoders take their memory from the budget in use" {
    const limit = workspace.bytes_max + 1;
    const gpa = std.testing.allocator;
    var budget = memory.Budget{ .name = "decoders", .child = gpa, .limit = limit };
    use(&budget);
    defer stop_using(&budget);
    const decoders = lent();
    try std.testing.expectEqual(workspace.bytes_max, decoders.limit);
    const block = try decoders.parent.alloc(u8, 100);
    try std.testing.expectEqual(@as(u64, 100), budget.live);
    decoders.parent.free(block);
    try std.testing.expectEqual(@as(u64, 0), budget.live);
    const past = decoders.parent.alloc(u8, limit + 1);
    try std.testing.expectError(error.OutOfMemory, past);
}

test "the decoders lent beside and taken back are the event loop's again" {
    const gpa = std.testing.allocator;
    var budget = memory.Budget{ .name = "decoders", .child = gpa, .limit = workspace.bytes_max };
    use(&budget);
    defer stop_using(&budget);
    lend_beside();
    take_back();
    try std.testing.expectEqual(workspace.bytes_max, lent().limit);
}
