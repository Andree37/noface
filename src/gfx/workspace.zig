//! The memory one picture is decoded in: an arena over the decoders' memory, with a
//! fixed limit, every block handed back at once when the picture is done. A picture too
//! large for the limit is decoded smaller (image.zig).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// The most one picture's decoding may hold, besides its scaled result: a progressive gray
/// JPEG of `progressive_whole_pixels` decoded whole.
pub const bytes_max: u64 = 96 << 20;

/// The most pixels of a progressive gray JPEG decoded whole within `bytes_max`.
const progressive_whole_pixels: u64 = 44_000_000;
const coefficient_bits = 16;
const mask_bits = 1;
const progressive_bits_per_pixel = coefficient_bits + mask_bits;
/// What that picture's decoding holds besides its coefficients and masks: tables, rows
/// of samples, the scaler's sums. Far more than they come to, at its widest.
const progressive_besides_bytes: u64 = 4 << 20;

/// The most blocks a picture's decoding takes: tables, a few rows or planes per
/// component, and the scaler's sums. A decoder that took more would be a bug.
pub const blocks_max = 32;

comptime {
    assert(bytes_max <= std.math.maxInt(u32));
    assert(blocks_max >= 16);
    const coefficients_bytes = progressive_whole_pixels * progressive_bits_per_pixel / 8;
    assert(coefficients_bytes + progressive_besides_bytes <= bytes_max);
}

/// Where pictures are decoded, lent by whoever decodes: the memory each one's workspace
/// takes its blocks from, and the most one may take of it.
pub const Memory = struct {
    parent: Allocator,
    limit: u64,

    /// A workspace for one picture, within `memory`'s limit.
    pub fn workspace(memory: Memory) Workspace {
        assert(memory.limit > 0);
        assert(memory.limit <= bytes_max);
        return .init(memory.parent, memory.limit);
    }
};

pub const Workspace = struct {
    parent: Allocator,
    limit: u64,
    used: u64 = 0,
    peak: u64 = 0,
    /// Whether a block was refused for the workspace's own limit, which more of the parent's
    /// memory wouldn't mend, since the try under way began (`begin_try`).
    limit_reached: bool = false,
    blocks: [blocks_max]Block = undefined,
    count: u32 = 0,

    const Block = struct { memory: []u8, alignment: Alignment };

    /// How far a workspace has got, for `rewind`.
    pub const Mark = struct { count: u32, used: u64 };

    const vtable = Allocator.VTable{
        .alloc = alloc,
        .resize = Allocator.noResize,
        .remap = Allocator.noRemap,
        .free = free,
    };

    pub fn init(parent: Allocator, limit: u64) Workspace {
        assert(limit > 0);
        assert(limit <= std.math.maxInt(u32) * @as(u64, blocks_max));
        return .{ .parent = parent, .limit = limit };
    }

    /// An allocator whose blocks come back by `rewind` and `reset`, not `free`. A block
    /// isn't zeroed or filled: the decoders set what they read.
    pub fn allocator(work: *Workspace) Allocator {
        assert(work.used <= work.limit);
        assert(work.count <= blocks_max);
        return .{ .ptr = work, .vtable = &vtable };
    }

    pub fn mark(work: *const Workspace) Mark {
        assert(work.count <= blocks_max);
        assert(work.used <= work.limit);
        return .{ .count = work.count, .used = work.used };
    }

    /// `count` items of `T`, refused past the limit while still counted in 64 bits, as a
    /// 32-bit device can't make every such count a length.
    pub fn alloc_items(work: *Workspace, comptime T: type, count: u64) Allocator.Error![]T {
        comptime assert(@sizeOf(T) > 0);
        const bytes = std.math.mul(u64, count, @sizeOf(T)) catch std.math.maxInt(u64);
        if (work.refused(bytes)) return error.OutOfMemory;
        const items = try work.allocator().alloc(T, @intCast(count));
        assert(items.len == count);
        return items;
    }

    /// Whether `bytes` more are past the limit: a refusal that `limit_reached` records.
    fn refused(work: *Workspace, bytes: u64) bool {
        assert(work.used <= work.limit);
        if (bytes <= work.limit - work.used) return false;
        work.limit_reached = true;
        return true;
    }

    /// Hands back every block taken since `at`, the last first.
    pub fn rewind(work: *Workspace, at: Mark) void {
        assert(at.count <= work.count);
        assert(at.used <= work.used);
        for (0..work.count - at.count) |_| {
            work.count -= 1;
            const block = work.blocks[work.count];
            work.parent.rawFree(block.memory, block.alignment, @returnAddress());
        }
        work.used = at.used;
        assert(work.count == at.count);
    }

    /// Hands back every block taken since `at`, and forgets the refusals of the tries
    /// before: the try that begins is judged by its own.
    pub fn begin_try(work: *Workspace, at: Mark) void {
        work.rewind(at);
        work.limit_reached = false;
        assert(work.count == at.count);
        assert(work.used == at.used);
    }

    /// Hands back every block, and forgets every refusal: the workspace as new.
    pub fn reset(work: *Workspace) void {
        work.begin_try(.{ .count = 0, .used = 0 });
        assert(work.count == 0);
        assert(work.used == 0);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
        const work: *Workspace = @ptrCast(@alignCast(context));
        assert(work.used <= work.limit);
        assert(work.count < blocks_max);
        if (work.refused(len)) return null;
        const pointer = work.parent.rawAlloc(len, alignment, return_address) orelse return null;
        work.blocks[work.count] = .{ .memory = pointer[0..len], .alignment = alignment };
        work.count += 1;
        work.used += len;
        work.peak = @max(work.peak, work.used);
        assert(work.used <= work.limit);
        return pointer;
    }

    /// Only the last block comes back at once, as on a bump region; the others wait
    /// for `rewind` or `reset`.
    fn free(context: *anyopaque, memory: []u8, alignment: Alignment, return_address: usize) void {
        const work: *Workspace = @ptrCast(@alignCast(context));
        assert(work.count > 0);
        assert(memory.len <= work.used);
        const last = work.blocks[work.count - 1];
        if (last.memory.ptr != memory.ptr) return;
        assert(last.memory.len == memory.len);
        work.count -= 1;
        work.used -= memory.len;
        work.parent.rawFree(last.memory, alignment, return_address);
    }
};

test "a workspace hands its blocks back at once, and keeps to its limit" {
    var work = Workspace.init(std.testing.allocator, 1000);
    const alloc = work.allocator();
    _ = try alloc.alloc(u8, 400);
    const kept = work.mark();
    _ = try alloc.alloc(u32, 100);
    try std.testing.expect(!work.limit_reached);
    try std.testing.expectError(error.OutOfMemory, alloc.alloc(u8, 300));
    try std.testing.expect(work.limit_reached);
    try std.testing.expectEqual(@as(u64, 800), work.used);
    work.rewind(kept);
    try std.testing.expect(work.limit_reached);
    try std.testing.expectEqual(@as(u64, 400), work.used);
    work.begin_try(kept);
    try std.testing.expect(!work.limit_reached);
    const last = try alloc.alloc(u8, 600);
    try std.testing.expectEqual(@as(u64, 1000), work.peak);
    work.reset();
    try std.testing.expectEqual(@as(u32, 0), work.count);
    try std.testing.expectEqual(@as(usize, 600), last.len);
}

test "the last block freed comes back at once, any other at the reset" {
    var work = Workspace.init(std.testing.allocator, 1000);
    const alloc = work.allocator();
    const first = try alloc.alloc(u8, 400);
    const last = try alloc.alloc(u8, 600);
    alloc.free(first);
    try std.testing.expectEqual(@as(u64, 1000), work.used);
    alloc.free(last);
    try std.testing.expectEqual(@as(u64, 400), work.used);
    try std.testing.expectEqual(@as(u64, 1000), work.peak);
    work.reset();
    try std.testing.expectEqual(@as(u32, 0), work.count);
}

test "items counted past what 32 bits say are refused for the limit, never made a length" {
    var work = Workspace.init(std.testing.allocator, 1000);
    defer work.reset();
    const items = try work.alloc_items(u32, 250);
    try std.testing.expectEqual(@as(u64, 1000), work.used);
    try std.testing.expectEqual(@as(usize, 250), items.len);
    work.reset();
    const past_32_bits = @as(u64, std.math.maxInt(u32)) + 1;
    try std.testing.expectError(error.OutOfMemory, work.alloc_items(i32, past_32_bits));
    try std.testing.expect(work.limit_reached);
    work.reset();
    const past_64_bits = work.alloc_items(u64, std.math.maxInt(u64));
    try std.testing.expectError(error.OutOfMemory, past_64_bits);
    try std.testing.expect(work.limit_reached);
    try std.testing.expectEqual(@as(u64, 0), work.used);
}

test "a workspace tells its own limit from the parent's memory running out" {
    var parent = std.heap.FixedBufferAllocator.init(&.{});
    var work = Workspace.init(parent.allocator(), 1000);
    try std.testing.expectError(error.OutOfMemory, work.allocator().alloc(u8, 10));
    try std.testing.expect(!work.limit_reached);
    try std.testing.expectError(error.OutOfMemory, work.allocator().alloc(u8, 1001));
    try std.testing.expect(work.limit_reached);
    work.reset();
}
