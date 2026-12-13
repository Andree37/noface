//! Where the font and picture decoders take their memory from: a budget, like
//! everything else, so glyph bitmaps and decoded pictures show up in its numbers.
//! There is none until one is given: the device and the scenarios give
//! the decoders' region (`setup.decoders`), and each tool or test its own, so nothing
//! decodes on memory nobody chose.
//!
//! Pictures are decoded on more than one thread (a cover made on a thread of work, the
//! covers shown decoded by the screen's), all from the one budget: every use of it
//! takes `held` first, its allocations and its report alike, so its numbers are never
//! changed by two threads at once. A lock costs no memory, where a budget for each
//! thread would need room for the largest picture twice.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const Alignment = std.mem.Alignment;

var budget_in_use: ?*memory.Budget = null;
/// Taken by every use of the budget in use: what it does under it is a few sums, so a
/// thread waiting for it spins.
var held = std.atomic.Value(bool).init(false);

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
    return .{ .ptr = budget, .vtable = &locked };
}

/// The budget in use's line in the log (`memory.Budget.report`), its numbers read
/// under the lock.
pub fn report() void {
    const budget = budget_in_use orelse @panic("decoders reported before decoder_memory.use");
    take();
    defer give_back();
    budget.report();
}

fn take() void {
    // Bounded: the thread holding it does a few sums and lets go
    while (held.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
    assert(held.load(.monotonic));
}

fn give_back() void {
    assert(held.load(.monotonic)); // Taken by this thread, the only one in
    held.store(false, .release);
}

/// The budget's own allocator, each call under the lock.
const locked = std.mem.Allocator.VTable{
    .alloc = locked_alloc,
    .resize = locked_resize,
    .remap = locked_remap,
    .free = locked_free,
};

// Assertions: the budget's own allocator checks the block, under the lock (`budget_of`)
fn locked_alloc(
    context: *anyopaque,
    len: usize, // usize: std.mem.Allocator's interface
    alignment: Alignment,
    ra: usize, // usize: std.mem.Allocator's interface
) ?[*]u8 {
    assert(len > 0); // The allocator interface asks for no empty block
    take();
    defer give_back();
    return budget_of(context).allocator().rawAlloc(len, alignment, ra);
}

// Assertions: the budget's own allocator checks the block, under the lock (`budget_of`)
fn locked_resize(
    context: *anyopaque,
    block: []u8,
    alignment: Alignment,
    len: usize, // usize: std.mem.Allocator's interface
    ra: usize, // usize: std.mem.Allocator's interface
) bool {
    assert(block.len > 0); // A block handed out, never an empty one
    take();
    defer give_back();
    return budget_of(context).allocator().rawResize(block, alignment, len, ra);
}

// Assertions: the budget's own allocator checks the block, under the lock (`budget_of`)
fn locked_remap(
    context: *anyopaque,
    block: []u8,
    alignment: Alignment,
    len: usize, // usize: std.mem.Allocator's interface
    ra: usize, // usize: std.mem.Allocator's interface
) ?[*]u8 {
    assert(block.len > 0); // A block handed out, never an empty one
    take();
    defer give_back();
    return budget_of(context).allocator().rawRemap(block, alignment, len, ra);
}

// Assertions: the budget's own allocator checks the block, under the lock (`budget_of`)
fn locked_free(
    context: *anyopaque,
    block: []u8,
    alignment: Alignment,
    ra: usize, // usize: std.mem.Allocator's interface
) void {
    assert(block.len > 0); // A block handed out, never an empty one
    take();
    defer give_back();
    budget_of(context).allocator().rawFree(block, alignment, ra);
}

/// The budget an allocator from `allocator` points at: the one in use when it was made.
fn budget_of(context: *anyopaque) *memory.Budget {
    const budget: *memory.Budget = @ptrCast(@alignCast(context));
    assert(held.load(.monotonic)); // Read under the lock only
    assert(budget.live <= budget.limit);
    return budget;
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

test "two threads decoding from the one budget leave its numbers as if one had" {
    const limit = 1 << 20;
    const gpa = std.testing.allocator;
    var budget = memory.Budget{ .name = "decoders", .child = gpa, .limit = limit };
    use(&budget);
    defer stop_using(&budget);
    const other = try std.Thread.spawn(.{}, test_take_and_give, .{});
    try test_take_and_give();
    other.join();
    try std.testing.expectEqual(@as(u64, 0), budget.live);
    try std.testing.expectEqual(@as(u64, 2 * test_rounds), budget.allocations);
}

const test_rounds = 2000;

fn test_take_and_give() !void {
    for (0..test_rounds) |_| {
        const block = try allocator().alloc(u8, 64);
        allocator().free(block);
    }
}
