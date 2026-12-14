//! Where the screen's picture decoders take their memory from: a budget, like
//! everything else, so decoded pictures show up in its numbers. There is none until
//! one is given: the device and the scenarios give the decoders' region
//! (`setup.decoders`), and each tool or test its own, so nothing decodes on memory
//! nobody chose.
//!
//! It's the event loop's alone: a picture decoded on another thread (a cover made on
//! the worker, screens/books.zig) is lent memory of its own, so nothing here is ever
//! touched by two threads, and needs no lock.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const workspace = @import("workspace.zig");

var budget_in_use: ?*memory.Budget = null;
/// The thread that gave the budget: the only one that decodes in it.
var used_by: std.Thread.Id = undefined;

/// Sends the screen's decoding to `budget` from now on, on this thread alone. Call
/// before any picture is decoded.
pub fn use(budget: *memory.Budget) void {
    // A budget with no room could never hold a picture's decoding
    assert(budget.limit > 0);
    budget_in_use = budget;
    used_by = std.Thread.getCurrentId();
    assert(budget.live <= budget.limit);
}

/// Forgets the budget given to `use`: for a caller whose budget is about to go away (a
/// test's, or a scenario's), so nothing is left pointing at it.
pub fn stop_using(budget: *memory.Budget) void {
    assert(budget_in_use == budget); // Only the budget in use is let go of
    assert(used_by == std.Thread.getCurrentId());
    assert(budget.live <= budget.limit);
    budget_in_use = null;
}

/// The screen's decoders as pictures are decoded in them: the budget given to `use`,
/// which must have been called first on this thread, and a picture's workspace limit
/// (the app's decoders hold more than it: setup.zig).
pub fn lent() workspace.Memory {
    const budget = in_use();
    return .{ .parent = budget.allocator(), .limit = workspace.bytes_max };
}

/// The budget in use's line in the log (`memory.Budget.report`).
pub fn report() void {
    in_use().report();
}

/// The budget given to `use`, on the thread that gave it.
fn in_use() *memory.Budget {
    const budget = budget_in_use orelse @panic("decoders used before decoder_memory.use");
    assert(used_by == std.Thread.getCurrentId()); // The event loop's alone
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
