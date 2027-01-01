//! Memory with a budget, out of a region of address space taken from the system once, at
//! startup. A budget counts what it hands out, keeps the peak, and refuses anything past
//! its limit, an error the caller handles. Every lifetime in noface (the app, an open book,
//! a single action) has one (docs/TIGER_STYLE.md, "Memory is reserved at startup").
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const div_ceil = @import("arithmetic.zig").div_ceil;
const log = std.log.scoped(.memory);
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Set once startup has reserved every region: from then on noface asks the system for
/// no memory, which `Region.reserve` and a budget without a region assert.
pub var sealed: bool = false;

/// How many times this file has asked the system for memory: once per region.
pub var system_requests: u32 = 0;

/// Allocations a budget without a region asked of the system after `seal`, each a bug.
pub var late_requests: u32 = 0;

/// Ends startup: every region is reserved, and no more may be.
pub fn seal() void {
    assert(!sealed);
    assert(system_requests > 0);
    sealed = true;
}

/// A `T` left as its place on the stack was, for a hot path to write before it reads: safe
/// builds fill one declared `undefined` with 0xaa each time.
pub fn unfilled(comptime T: type) T {
    @setRuntimeSafety(false);
    var value: T = undefined;
    _ = &value;
    return value;
}

/// `count` items of `T` from `alloc`, freed with `alloc.free`, their pages out of memory until
/// written: `Allocator.alloc` fills a new block with 0xaa in safe builds.
pub fn untouched_in(alloc: Allocator, comptime T: type, count: u32) error{OutOfMemory}![]T {
    assert(count > 0);
    assert(@sizeOf(T) > 0);
    const bytes = @as(u64, @sizeOf(T)) * count;
    const raw = alloc.rawAlloc(@intCast(bytes), .of(T), @returnAddress()) orelse
        return error.OutOfMemory;
    const items: [*]T = @ptrCast(@alignCast(raw));
    return items[0..count];
}

/// What a heap region hands out whole, and cuts into slots for small blocks.
pub const unit_bytes: u32 = 64 << 10;

/// A heap region's most units: 128 MB. Its tables have two bytes and a bit per unit.
const units_max: u32 = 2048;

/// Small blocks go in slots of 16 bytes to 32 KB, each class twice the last; a larger block
/// is a run of whole units.
const slot_bytes_min: u32 = 16;
const slot_classes: u32 = 12;

/// In `Region.taken`: a unit cut into slots, which stays so.
const slab: u16 = std.math.maxInt(u16);
/// In `Region.slots_free`: no slot free.
const no_slot: u32 = 0;

comptime {
    assert(slot_bytes_min << slot_classes == unit_bytes);
    const next_free_bytes = @sizeOf(u32);
    assert(slot_bytes_min >= next_free_bytes);
    const longest_run = units_max;
    assert(longest_run < slab);
    assert(unit_bytes % std.heap.page_size_max == 0);
}

/// Where a bump region's blocks end, a multiple of this: blocks at alignments up to it, freed
/// last first, leave nothing between them.
pub const bump_align: u32 = @alignOf(u64);

comptime {
    assert(unit_bytes % bump_align == 0);
}

/// The bytes a block of `len` takes of a bump region, which its budget counts: up to where
/// the next may start.
pub fn bump_room(len: u64) u64 {
    assert(len > 0);
    const room = std.mem.alignForward(u64, len, bump_align);
    assert(room - len < bump_align);
    return room;
}

/// Address space taken from the system once, at startup, its pages coming in as they're
/// first touched, handed out in blocks as its kind says.
pub const Region = struct {
    name: []const u8,
    kind: Kind,
    bytes: []align(unit_bytes) u8,
    /// A bump region's: where the next block goes, a multiple of `bump_align`.
    end: u32 = 0,
    /// The furthest `end` has been, ever.
    end_peak: u32 = 0,
    /// The furthest `end` has been since the region's pages were last given back.
    touched: u32 = 0,
    /// A heap region's, per unit: whether it's handed out.
    used: std.StaticBitSet(units_max) = .empty,
    /// At the first unit of a run handed out, the run's length in units; `slab` for a unit
    /// cut into slots.
    taken: [units_max]u16 = @splat(0),
    /// Per slot class: the first free slot, by its offset + 1, or `no_slot`.
    slots_free: [slot_classes]u32 = @splat(no_slot),
    /// Per slot class: where the next new slot is cut, a multiple of `unit_bytes` when that
    /// takes a new slab.
    slots_next: [slot_classes]u32 = @splat(0),
    units_taken: u32 = 0,
    units_peak: u32 = 0,
    /// Bytes whose pages went back to the system, ever.
    bytes_given_back: u64 = 0,

    pub const Kind = enum {
        /// Blocks are handed out and taken back in any order, as the app's are.
        heap,
        /// Blocks are handed out one after another, and all taken back at once, as a book's.
        bump,
    };

    /// What emptying a bump region does with the pages it touched.
    pub const Pages = enum { keep, give_back };

    /// Takes `size` bytes of address space from the system: only during startup.
    pub fn reserve(name: []const u8, kind: Kind, size: u32) !Region {
        assert(!sealed);
        assert(size % unit_bytes == 0);
        assert(size > 0);
        if (kind == .heap) assert(size <= units_max * unit_bytes);
        const pointer = std.heap.PageAllocator.map(size, .fromByteUnits(unit_bytes)) orelse
            return error.OutOfMemory;
        system_requests += 1;
        const bytes: []align(unit_bytes) u8 = @alignCast(pointer[0..size]);
        const region = Region{ .name = name, .kind = kind, .bytes = bytes };
        assert(region.units_taken == 0);
        return region;
    }

    /// Gives a test's own region's address space back; noface keeps its regions till it exits.
    pub fn release(region: *Region) void {
        assert(region.bytes.len > 0);
        assert(builtin.is_test);
        std.heap.PageAllocator.unmap(region.bytes);
        region.bytes = &.{};
    }

    /// Empties a bump region, handing the pages it touched back to the system or keeping
    /// them; the region stays reserved.
    pub fn reset(region: *Region, pages: Pages) void {
        assert(region.kind == .bump);
        assert(region.end <= region.touched);
        region.end = 0;
        if (pages == .give_back) region.give_back_past_end();
    }

    /// Hands the pages of a bump region past its end back to the system: all of them once
    /// it's emptied, or those a rewind let go of.
    pub fn give_back_past_end(region: *Region) void {
        assert(region.kind == .bump);
        assert(region.end <= region.touched);
        const from = std.mem.alignForward(u32, region.end, std.heap.page_size_min);
        const to = std.mem.alignForward(u32, region.touched, std.heap.page_size_min);
        if (to <= from) return;
        assert(to <= region.bytes.len);
        region.touched = from;
        region.give_back(@alignCast(region.bytes[from..to]));
    }

    /// Hands the pages wholly inside `block`, held still, back to the system, nothing in the block
    /// kept.
    pub fn empty_block(region: *Region, block: []u8) void {
        assert(region.offset_of(block.ptr) + block.len <= region.bytes.len);
        const page = std.heap.page_size_min;
        const from = std.mem.alignForward(u32, region.offset_of(block.ptr), page);
        const end: u32 = @intCast(region.offset_of(block.ptr) + block.len);
        const to = std.mem.alignBackward(u32, end, page);
        if (to <= from) return;
        region.give_back(@alignCast(region.bytes[from..to]));
    }

    /// Whether nothing is handed out: a bump region's end at its start.
    pub fn empty(region: *const Region) bool {
        assert(region.bytes.len > 0);
        assert(region.kind == .bump);
        return region.end == 0;
    }

    /// The most bytes of the region in use at once, slack and slabs included.
    pub fn used_peak(region: *const Region) u64 {
        assert(region.end_peak <= region.bytes.len);
        assert(region.units_peak <= units_max);
        return switch (region.kind) {
            .bump => region.end_peak,
            .heap => @as(u64, region.units_peak) * unit_bytes,
        };
    }

    fn units(region: *const Region) u32 {
        assert(region.kind == .heap);
        const count: u32 = @intCast(region.bytes.len / unit_bytes);
        assert(count <= units_max);
        return count;
    }

    fn offset_of(region: *const Region, pointer: [*]u8) u32 {
        assert(@intFromPtr(pointer) >= @intFromPtr(region.bytes.ptr));
        const at = @intFromPtr(pointer) - @intFromPtr(region.bytes.ptr);
        assert(at < region.bytes.len);
        return @intCast(at);
    }

    /// A block of `len` bytes at `alignment`, or null when the region has no room.
    fn take(region: *Region, len: u64, alignment: Alignment) ?[*]u8 {
        assert(len > 0);
        assert(region.bytes.len > 0);
        const align_bytes: u64 = alignment.toByteUnits();
        if (align_bytes > unit_bytes) return null;
        if (len > region.bytes.len) return null;
        return switch (region.kind) {
            .bump => region.bump_take(@intCast(len), @intCast(align_bytes)),
            .heap => region.heap_take(len, align_bytes),
        };
    }

    /// The bytes its budget counts for a block of `len`: on a bump region, all the room the
    /// block takes.
    fn counted(region: *const Region, len: u64) u64 {
        assert(len > 0);
        assert(region.bytes.len > 0);
        return switch (region.kind) {
            .bump => bump_room(len),
            .heap => len,
        };
    }

    /// Takes back a block `take` handed out, at its current length: the bytes it took back, as
    /// `counted`, on a bump region its last block's alone.
    fn give(region: *Region, block: []u8, alignment: Alignment) u64 {
        const at = region.offset_of(block.ptr);
        assert(at + block.len <= region.bytes.len);
        switch (region.kind) {
            .bump => {
                if (!region.is_last(block)) return 0;
                const room = region.end - at;
                assert(room == region.counted(block.len));
                region.end = at;
                return room;
            },
            .heap => {
                const size = slot_size(block.len, alignment.toByteUnits()).?;
                if (size < unit_bytes) {
                    region.slot_give(at, class_of(size));
                } else {
                    assert(at % unit_bytes == 0);
                    assert(region.taken[at / unit_bytes] == units_for(block.len));
                    region.run_give(at / unit_bytes);
                }
                return block.len;
            },
        }
    }

    /// Whether `block` can become `new_len` bytes where it is.
    fn resize(region: *Region, block: []u8, alignment: Alignment, new_len: u64) bool {
        const at = region.offset_of(block.ptr);
        assert(at + block.len <= region.bytes.len);
        assert(new_len > 0);
        switch (region.kind) {
            .bump => {
                if (!region.is_last(block)) return new_len <= block.len;
                if (at + new_len > region.bytes.len) return false;
                region.bump_past(at, @intCast(new_len));
                return true;
            },
            .heap => {
                const align_bytes = alignment.toByteUnits();
                const size = slot_size(block.len, align_bytes).?;
                const new_size = slot_size(new_len, align_bytes) orelse return false;
                const stays_a_run = size >= unit_bytes and new_size >= unit_bytes;
                if (!stays_a_run) return new_size == size;
                if (new_len > region.bytes.len) return false;
                return region.run_resize(at / unit_bytes, units_for(new_len));
            },
        }
    }

    /// Whether `block` is the last the bump region handed out: the one block it takes back.
    fn is_last(region: *const Region, block: []u8) bool {
        assert(region.kind == .bump);
        const at = region.offset_of(block.ptr);
        assert(at % bump_align == 0);
        return at + bump_room(block.len) == region.end;
    }

    /// Starts the region's peak again from what it holds now: a book's own, as it opens.
    pub fn restart_peak(region: *Region) void {
        assert(region.kind == .bump);
        assert(region.end <= region.end_peak);
        region.end_peak = region.end;
    }

    fn bump_take(region: *Region, len: u32, align_bytes: u32) ?[*]u8 {
        assert(region.kind == .bump);
        assert(std.math.isPowerOfTwo(align_bytes));
        const start = std.mem.alignForward(u32, region.end, align_bytes);
        if (@as(u64, start) + len > region.bytes.len) return null;
        region.bump_past(start, len);
        return region.bytes.ptr + start;
    }

    /// The region's end put past its last block, `len` bytes at `start`.
    fn bump_past(region: *Region, start: u32, len: u32) void {
        assert(region.kind == .bump);
        assert(start % bump_align == 0);
        const end: u32 = @intCast(start + bump_room(len));
        assert(end <= region.bytes.len);
        region.end = end;
        region.end_peak = @max(region.end_peak, end);
        region.touched = @max(region.touched, end);
    }

    fn heap_take(region: *Region, len: u64, align_bytes: u64) ?[*]u8 {
        assert(region.kind == .heap);
        assert(align_bytes <= unit_bytes);
        const size = slot_size(len, align_bytes) orelse return null;
        if (size < unit_bytes) return region.slot_take(class_of(size));
        const unit = region.run_take(units_for(len)) orelse return null;
        assert(unit < region.units());
        return region.bytes.ptr + unit * unit_bytes;
    }

    fn slot_take(region: *Region, class: u32) ?[*]u8 {
        assert(class < slot_classes);
        const size = slot_bytes_min << @intCast(class);
        const first = region.slots_free[class];
        if (first != no_slot) {
            const at = first - 1;
            assert(at % size == 0);
            region.slots_free[class] = std.mem.bytesToValue(u32, region.bytes[at..][0..4]);
            return region.bytes.ptr + at;
        }
        const slab_used_up = region.slots_next[class] % unit_bytes == 0;
        if (slab_used_up) {
            const unit = region.run_take(1) orelse return null;
            region.taken[unit] = slab;
            region.slots_next[class] = unit * unit_bytes;
        }
        const at = region.slots_next[class];
        region.slots_next[class] = at + size;
        assert(at % size == 0);
        return region.bytes.ptr + at;
    }

    fn slot_give(region: *Region, at: u32, class: u32) void {
        assert(class < slot_classes);
        assert(region.taken[at / unit_bytes] == slab);
        const next = region.slots_free[class];
        region.bytes[at..][0..4].* = std.mem.toBytes(next);
        region.slots_free[class] = at + 1;
    }

    /// The first `count` free units in a row, handed out as one run: its first unit.
    fn run_take(region: *Region, count: u32) ?u32 {
        assert(count > 0);
        assert(region.units_taken <= region.units());
        if (count > region.units() - region.units_taken) return null;
        var start: u32 = 0;
        for (0..region.units()) |unit| {
            if (region.used.isSet(unit)) {
                start = @intCast(unit + 1);
            } else if (unit + 1 - start == count) {
                region.mark(start, count);
                region.taken[start] = @intCast(count);
                return start;
            }
        }
        return null;
    }

    /// Frees the run that starts at `unit`, handing its pages back.
    fn run_give(region: *Region, unit: u32) void {
        const count = region.taken[unit];
        assert(count != slab);
        assert(count > 0);
        region.taken[unit] = 0;
        region.unmark(unit, count);
    }

    /// Whether the run at `unit` becomes `count` units where it is: a shrink always, a growth
    /// when the units after it are free.
    fn run_resize(region: *Region, unit: u32, count: u32) bool {
        const old = region.taken[unit];
        assert(old != slab);
        assert(old > 0);
        assert(count > 0);
        if (count < old) {
            region.unmark(unit + count, old - count);
        } else if (count > old) {
            if (unit + count > region.units()) return false;
            for (unit + old..unit + count) |next| {
                if (region.used.isSet(next)) return false;
            }
            region.mark(unit + old, count - old);
        }
        region.taken[unit] = @intCast(count);
        return true;
    }

    /// Hands out the `count` free units from `unit`.
    fn mark(region: *Region, unit: u32, count: u32) void {
        assert(count > 0);
        assert(unit + count <= region.units());
        region.used.setRangeValue(.{ .start = unit, .end = unit + count }, true);
        region.units_taken += count;
        region.units_peak = @max(region.units_peak, region.units_taken);
    }

    /// Takes back the `count` units from `unit`, and hands their pages to the system.
    fn unmark(region: *Region, unit: u32, count: u32) void {
        assert(count > 0);
        assert(region.units_taken >= count);
        region.used.setRangeValue(.{ .start = unit, .end = unit + count }, false);
        region.units_taken -= count;
        const start = unit * unit_bytes;
        region.give_back(@alignCast(region.bytes[start..][0 .. count * unit_bytes]));
    }

    /// Hands `pages`, nothing in them kept, back to the system, which gives them again,
    /// zeroed, when next touched. Pages the system won't take stay in memory.
    fn give_back(region: *Region, pages: []align(std.heap.page_size_min) u8) void {
        assert(pages.len > 0);
        assert(region.offset_of(pages.ptr) + pages.len <= region.bytes.len);
        std.posix.madvise(pages.ptr, pages.len, std.posix.MADV.DONTNEED) catch |err| {
            log.info("memory {s}: {d} KB not given back: {t}", .{
                region.name, pages.len / 1024, err,
            });
            return;
        };
        region.bytes_given_back += pages.len;
    }
};

/// The slot size a heap region keeps `len` bytes at `align_bytes` in, a power of two; from
/// `unit_bytes` on, a run of whole units.
fn slot_size(len: u64, align_bytes: u64) ?u64 {
    assert(len > 0);
    assert(std.math.isPowerOfTwo(align_bytes));
    return std.math.ceilPowerOfTwo(u64, @max(len, align_bytes, slot_bytes_min)) catch null;
}

fn class_of(size: u64) u32 {
    assert(size >= slot_bytes_min);
    assert(size < unit_bytes);
    return std.math.log2_int(u64, size) - std.math.log2_int(u64, slot_bytes_min);
}

/// The whole units a run of `len` bytes takes: at least one.
fn units_for(len: u64) u32 {
    assert(len > 0);
    assert(len <= @as(u64, units_max) * unit_bytes);
    const count: u32 = @intCast(div_ceil(u64, len, unit_bytes));
    assert(count >= 1);
    return count;
}

pub const Budget = struct {
    name: []const u8,
    /// Where its memory comes from: reserved at startup.
    region: ?*Region = null,
    /// Or, in tests and tools and before `seal`, the system.
    child: ?Allocator = null,
    /// The most bytes it hands out at once.
    limit: u64,
    /// Bytes this budget holds of its region: handed out and not yet taken back.
    live: u64 = 0,
    /// The most bytes live at once.
    peak: u64 = 0,
    /// Of `live`, bytes freed but held, as a bump region holds them till a rewind or reset.
    stranded: u64 = 0,
    allocations: u64 = 0,
    /// Requests turned down, for going over the limit or for want of room in the region.
    refused: u64 = 0,

    const vtable = Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    /// `count` items of `T` kept for good, as the free function `untouched`.
    pub fn untouched(budget: *Budget, comptime T: type, count: u32) ![]T {
        assert(count > 0);
        assert(budget.live <= budget.limit);
        const items = try untouched_in(budget.allocator(), T, count);
        assert(items.len == count);
        return items;
    }

    /// One `T` kept for good, as `untouched`.
    pub fn untouched_one(budget: *Budget, comptime T: type) !*T {
        const one = try budget.untouched(T, 1);
        assert(one.len == 1);
        return &one[0];
    }

    /// Gives the budget `limit` from now, what it holds fitting, its peak starting again from
    /// that.
    pub fn limit_to(budget: *Budget, limit: u64) void {
        assert(budget.live <= limit);
        if (budget.region) |region| assert(limit <= region.bytes.len);
        budget.limit = limit;
        budget.peak = budget.live;
    }

    /// Starts its counts again, for a budget kept for good and reported for each use, holding
    /// nothing as each starts.
    pub fn restart(budget: *Budget) void {
        assert(budget.live == 0);
        assert(budget.stranded == 0);
        budget.peak = budget.live;
        budget.allocations = 0;
        budget.refused = 0;
        if (budget.region) |region| {
            if (region.kind == .bump) region.restart_peak();
        }
    }

    pub fn allocator(budget: *Budget) Allocator {
        assert(budget.name.len > 0);
        assert(budget.live <= budget.limit);
        assert((budget.region == null) != (budget.child == null));
        return .{ .ptr = budget, .vtable = &vtable };
    }

    /// One line for the log: "memory book: 3120 KB live (40 KB stranded), 8440 KB peak,
    /// 1520 allocations, region 9216 of 131072 KB used at most".
    pub fn report(budget: *const Budget) void {
        assert(budget.live <= budget.peak);
        assert(budget.peak <= budget.limit);
        assert(budget.stranded <= budget.live);
        const over = if (budget.refused > 0) ", OVER LIMIT" else "";
        const region_format = ", region {d} of {d} KB used at most";
        const kb_most = std.math.maxInt(u64);
        const region_part_max = comptime std.fmt.count(region_format, .{ kb_most, kb_most });
        var region_buffer: [region_part_max]u8 = undefined;
        const region_part = if (budget.region) |region|
            std.fmt.bufPrint(&region_buffer, region_format, .{
                region.used_peak() / 1024,
                region.bytes.len / 1024,
            }) catch ""
        else
            "";
        log.info("memory {s}: {d} KB live ({d} KB stranded), {d} KB peak, {d} allocations{s}{s}", .{
            budget.name,
            budget.live / 1024,
            budget.stranded / 1024,
            budget.peak / 1024,
            budget.allocations,
            over,
            region_part,
        });
    }

    /// Forgets all a budget on a bump region handed out, at once: nothing it handed out may be
    /// used after.
    pub fn reset(budget: *Budget, pages: Region.Pages) void {
        const region = budget.region.?;
        assert(region.kind == .bump);
        assert(budget.live <= budget.limit);
        budget.live = 0;
        budget.stranded = 0;
        region.reset(pages);
        assert(region.empty());
    }

    /// Where a budget on a bump region has got to, for `rewind`.
    pub const Mark = struct { end: u32, live: u64, stranded: u64 };

    pub fn mark(budget: *const Budget) Mark {
        const region = budget.region.?;
        assert(region.kind == .bump);
        budget.assert_held();
        return .{ .end = region.end, .live = budget.live, .stranded = budget.stranded };
    }

    /// Forgets what the budget handed out since `at`, as `reset` forgets all of it: each turn
    /// of a loop's, on top of what it keeps throughout.
    pub fn rewind(budget: *Budget, at: Mark) void {
        const region = budget.region.?;
        assert(region.kind == .bump);
        assert(at.end <= region.end);
        assert(at.live <= budget.live);
        region.end = at.end;
        budget.live = at.live;
        budget.stranded = at.stranded;
    }

    /// The system's allocator, for a budget without a region. One asked for after `seal` is a
    /// bug: a crash in a debug build and in the tests, elsewhere counted and logged.
    fn system(budget: *Budget) Allocator {
        assert(budget.region == null);
        assert(budget.child != null);
        if (sealed) {
            const crash = builtin.mode == .debug or builtin.is_test;
            if (crash) @panic("memory asked of the system after startup");
            if (late_requests == 0) {
                log.info("memory {s}: asked of the system after startup", .{budget.name});
            }
            late_requests += 1;
        }
        return budget.child.?;
    }

    /// Whether `more` bytes fit under the limit, a request an `alloc` makes counted when it's
    /// turned down.
    fn fits(budget: *Budget, more: u64) bool {
        if (budget.has_room(more)) return true;
        budget.refuse("over its limit");
        return false;
    }

    fn has_room(budget: *const Budget, more: u64) bool {
        assert(budget.live <= budget.limit);
        assert(more > 0);
        return budget.live + more <= budget.limit;
    }

    /// Counts a request turned down, the first with why in the log.
    fn refuse(budget: *Budget, why: []const u8) void {
        assert(why.len > 0);
        assert(budget.live <= budget.limit);
        if (budget.refused == 0 and !builtin.is_test) {
            const limit_kb = budget.limit / 1024;
            log.info("memory {s}: {s} ({d} KB)", .{ budget.name, why, limit_kb });
        }
        budget.refused += 1;
    }

    fn grew(budget: *Budget, more: u64) void {
        assert(budget.live + more <= budget.limit);
        budget.live += more;
        budget.peak = @max(budget.peak, budget.live);
        assert(budget.peak >= budget.live);
    }

    /// Takes back `less` bytes this budget handed out.
    fn shrank(budget: *Budget, less: u64) void {
        assert(less <= budget.live);
        budget.live -= less;
        assert(budget.live <= budget.peak);
    }

    /// The bytes counted for a block of `len`: what its region takes for it, as its region
    /// says.
    fn counted(budget: *const Budget, len: u64) u64 {
        const bytes = if (budget.region) |region| region.counted(len) else len;
        assert(bytes >= len);
        return bytes;
    }

    /// What a budget on a bump region counts is within what the region has handed out.
    fn assert_held(budget: *const Budget) void {
        assert(budget.live <= budget.limit);
        assert(budget.stranded <= budget.live);
        const region = budget.region orelse return;
        if (region.kind == .bump) assert(budget.live <= region.end);
    }

    /// Whether a block counted as `old` bytes may be counted as `new`.
    fn may_resize(budget: *const Budget, old: u64, new: u64) bool {
        assert(old <= budget.live);
        assert(new > 0);
        return new <= old or budget.has_room(new - old);
    }

    /// Counts a block that went from `old` counted bytes to `new`, of which `taken_back` the
    /// region took back when it shrank.
    fn resized(budget: *Budget, old: u64, new: u64, taken_back: u64) void {
        assert(old <= budget.live);
        if (new > old) {
            assert(taken_back == 0);
            budget.grew(new - old);
        } else {
            budget.let_go(old - new, taken_back);
        }
        assert(new <= budget.live);
        budget.assert_held();
    }

    /// `freed` bytes this budget handed out are free again, `taken_back` of them taken back by
    /// the region, the rest stranded.
    fn let_go(budget: *Budget, freed: u64, taken_back: u64) void {
        assert(taken_back <= freed);
        budget.shrank(taken_back);
        budget.stranded += freed - taken_back;
        assert(budget.stranded <= budget.live);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
        const budget: *Budget = @ptrCast(@alignCast(context));
        assert(budget.live <= budget.limit);
        const bytes = budget.counted(len);
        if (!budget.fits(bytes)) return null;
        const taken = if (budget.region) |region|
            region.take(len, alignment)
        else
            budget.system().rawAlloc(len, alignment, return_address);
        const pointer = taken orelse {
            budget.refuse("out of room in its region");
            return null;
        };
        budget.grew(bytes);
        budget.allocations += 1;
        budget.assert_held();
        return pointer;
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        new_len: usize,
        return_address: usize,
    ) bool {
        const budget: *Budget = @ptrCast(@alignCast(context));
        const old = budget.counted(memory.len);
        const new = budget.counted(new_len);
        if (!budget.may_resize(old, new)) return false;
        const taken_back = budget.taken_back_by_resize(memory, new_len);
        const done = if (budget.region) |region|
            region.resize(memory, alignment, new_len)
        else
            budget.system().rawResize(memory, alignment, new_len, return_address);
        if (!done) return false;
        budget.resized(old, new, taken_back);
        return true;
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        new_len: usize,
        return_address: usize,
    ) ?[*]u8 {
        const budget: *Budget = @ptrCast(@alignCast(context));
        const old = budget.counted(memory.len);
        const new = budget.counted(new_len);
        if (!budget.may_resize(old, new)) return null;
        const taken_back = budget.taken_back_by_resize(memory, new_len);
        const moved = if (budget.region) |region|
            (if (region.resize(memory, alignment, new_len)) memory.ptr else null)
        else
            budget.system().rawRemap(memory, alignment, new_len, return_address);
        const pointer = moved orelse return null;
        budget.resized(old, new, taken_back);
        return pointer;
    }

    /// Takes a block back. One had from the system before `seal` goes back to it after too,
    /// which `system` would refuse.
    fn free(context: *anyopaque, memory: []u8, alignment: Alignment, return_address: usize) void {
        const budget: *Budget = @ptrCast(@alignCast(context));
        const bytes = budget.counted(memory.len);
        assert(bytes <= budget.live);
        assert(budget.allocations > 0);
        const taken_back = if (budget.region) |region|
            region.give(memory, alignment)
        else taken_back: {
            budget.child.?.rawFree(memory, alignment, return_address);
            break :taken_back memory.len;
        };
        budget.let_go(bytes, taken_back);
        budget.assert_held();
    }

    /// The bytes a region takes back should `memory` shrink to `new_len`: none from a bump
    /// region's block before its last.
    fn taken_back_by_resize(budget: *const Budget, memory: []u8, new_len: u64) u64 {
        if (new_len >= memory.len) return 0;
        const less = budget.counted(memory.len) - budget.counted(new_len);
        const region = budget.region orelse return less;
        return switch (region.kind) {
            .heap => less,
            .bump => if (region.is_last(memory)) less else 0,
        };
    }
};

test "a budget counts what is live and refuses what doesn't fit, till enough is freed" {
    var b = Budget{ .name = "test", .child = std.testing.allocator, .limit = 100 };
    const a = b.allocator();
    const x = try a.alloc(u8, 60);
    try std.testing.expectEqual(@as(u64, 60), b.live);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 50));
    try std.testing.expectEqual(@as(u64, 1), b.refused);
    a.free(x);
    try std.testing.expectEqual(@as(u64, 0), b.live);
    try std.testing.expectEqual(@as(u64, 60), b.peak);
    const y = try a.alloc(u8, 90);
    a.free(y);
}

test "arenas on a budget count their blocks, and reset gives them back" {
    var b = Budget{ .name = "test", .child = std.testing.allocator, .limit = 1 << 20 };
    var arena = std.heap.ArenaAllocator.init(b.allocator());
    _ = try arena.allocator().alloc(u8, 5000);
    try std.testing.expect(b.live >= 5000);
    arena.deinit();
    try std.testing.expectEqual(@as(u64, 0), b.live);
}

test "a heap region passes the standard allocator tests" {
    var region = try Region.reserve("test", .heap, 4 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    try std.heap.testAllocator(b.allocator());
    try std.heap.testAllocatorAligned(b.allocator());
    try std.heap.testAllocatorAlignedShrink(b.allocator());
    try std.testing.expectEqual(@as(u64, 0), b.live);
}

test "blocks of every size freed out of order leave a heap region whole but for its slabs" {
    var region = try Region.reserve("test", .heap, 4 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const a = b.allocator();
    for (0..slot_classes) |class| {
        const small = try a.alloc(u8, slot_bytes_min << @intCast(class));
        a.free(small);
    }
    var blocks: [6][]u8 = undefined;
    for (&blocks, 0..) |*block, i| block.* = try a.alloc(u8, (unit_bytes << @intCast(i % 3)) - 7);
    for ([_]u32{ 3, 0, 5, 1, 4, 2 }) |i| a.free(blocks[i]);
    const slabs = region.units_taken;
    try std.testing.expectEqual(slot_classes, slabs);
    for (region.taken[0..region.units()]) |t| try std.testing.expect(t == 0 or t == slab);
    try std.testing.expectEqual(slabs, @as(u32, @intCast(region.used.count())));
    const half_the_region = try a.alloc(u8, 2 << 20);
    a.free(half_the_region);
    try std.testing.expectEqual(slabs, region.units_taken);
}

test "a heap region keeps a big block in whole units, not a power of two" {
    var region = try Region.reserve("test", .heap, 64 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const a = b.allocator();
    const large = try a.alloc(u8, 40 << 20);
    defer a.free(large);
    const medium = try a.alloc(u8, 20 << 20);
    defer a.free(medium);
    try std.testing.expectEqual(@as(u32, 60 << 20), region.units_taken * unit_bytes);
    const past_the_rest = 4 << 20;
    const all_but_a_unit = past_the_rest - unit_bytes;
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, past_the_rest + 1));
    a.free(try a.alloc(u8, all_but_a_unit));
}

test "a run of units shrinks where it is, its end free again, and grows back into it" {
    var region = try Region.reserve("test", .heap, 32 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const a = b.allocator();
    var run = try a.alloc(u8, 20 << 20);
    defer a.free(run);
    const at = run.ptr;
    run = try a.realloc(run, 3 << 20);
    try std.testing.expectEqual(@as(u32, 3 << 20), region.units_taken * unit_bytes);
    run = try a.realloc(run, (20 << 20) + 1);
    try std.testing.expect(run.ptr == at);
    try std.testing.expectEqual(@as(u32, (20 << 20) + unit_bytes), region.units_taken * unit_bytes);
}

test "a slot never becomes a run where it is, nor a run a slot" {
    var region = try Region.reserve("test", .heap, 1 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const a = b.allocator();
    const slot = try a.alloc(u8, 100);
    defer a.free(slot);
    try std.testing.expect(!a.resize(slot, 200 << 10));
    const run = try a.alloc(u8, 200 << 10);
    defer a.free(run);
    try std.testing.expect(!a.resize(run, 100));
}

test "a heap region gives a freed run's pages back, zeroed, and keeps a freed slot's slab" {
    var region = try Region.reserve("test", .heap, 4 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const a = b.allocator();
    const small = try a.alloc(u8, 100);
    const big = try a.alloc(u8, 1 << 20);
    @memset(big, 0x55);
    const big_start: u32 = @intCast(big.ptr - region.bytes.ptr);
    try std.testing.expectEqual(@as(u64, 0), region.bytes_given_back);
    a.free(big);
    try std.testing.expectEqual(@as(u64, 1 << 20), region.bytes_given_back);
    a.free(small);
    try std.testing.expectEqual(@as(u64, 1 << 20), region.bytes_given_back);
    if (builtin.os.tag == .linux) {
        try std.testing.expectEqual(@as(u8, 0), region.bytes[big_start + 4096]);
    }
    const again = try a.alloc(u8, 1 << 20);
    defer a.free(again);
    try std.testing.expect(again.len == 1 << 20);
}

test "a bump region's last block grows where it is, and comes back when freed" {
    var region = try Region.reserve("test", .bump, 2 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const a = b.allocator();
    var list: std.ArrayList(u32) = .empty;
    for (0..100_000) |i| try list.append(a, @intCast(i));
    try std.testing.expectEqual(list.capacity * 4, region.end);
    const end = region.end;
    const last = try a.alloc(u8, 3000);
    a.free(last);
    try std.testing.expectEqual(end, region.end);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 4 << 20));
    b.reset(.keep);
    try std.testing.expect(region.empty());
    try std.testing.expectEqual(@as(u64, 0), b.live);
}

test "blocks a bump region frees last first are all taken back, at alignments up to 8" {
    var region = try Region.reserve("test", .bump, unit_bytes);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = unit_bytes };
    const a = b.allocator();
    const kept = try a.alloc(u8, 3);
    const end = region.end;
    const odd = try a.alloc(u8, 5);
    const wide = try a.alloc(u64, 2);
    const one = try a.alloc(u8, 1);
    const half = try a.alloc(u32, 3);
    a.free(half);
    a.free(one);
    a.free(wide);
    a.free(odd);
    try std.testing.expectEqual(end, region.end);
    try std.testing.expectEqual(bump_room(kept.len), b.live);
    try std.testing.expectEqual(0, b.stranded);
}

test "a block shrunk under another is counted by its room, all of it taken back when freed" {
    var region = try Region.reserve("test", .bump, unit_bytes);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = unit_bytes };
    const a = b.allocator();
    var block = try a.alloc(u8, 2 * bump_align);
    const above = try a.alloc(u8, bump_align);
    const within_its_room = bump_align + 1;
    try std.testing.expect(a.resize(block, within_its_room));
    block.len = within_its_room;
    try std.testing.expectEqual(0, b.stranded);
    a.free(above);
    a.free(block);
    try std.testing.expectEqual(0, b.mark().live);
    try std.testing.expect(region.empty());
    b.restart();
}

test "a budget alone on a bump region counts to its end, whatever's resized and freed" {
    var region = try Region.reserve("test", .bump, unit_bytes);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = unit_bytes / 2 };
    var prng = std.Random.DefaultPrng.init(58);
    const random = prng.random();
    var blocks: RandomBlocks = .{ .budget = &b };
    for (0..100) |_| {
        for (0..200) |_| {
            try blocks.step(random);
            try std.testing.expectEqual(region.end, b.mark().live);
        }
        while (blocks.count > 0) {
            blocks.free(blocks.count - 1);
            try std.testing.expectEqual(region.end, b.mark().live);
        }
        b.reset(.keep);
        b.restart();
    }
}

/// Blocks of a test's budget, in the order they were handed out, at every alignment up to
/// `bump_align`.
const RandomBlocks = struct {
    budget: *Budget,
    blocks: [32]Block = undefined,
    count: u32 = 0,

    const Block = struct { memory: []u8, alignment: Alignment };
    const len_max = 5 * bump_align;

    /// One block handed out, resized or freed, or one handed out and rewound.
    fn step(blocks: *RandomBlocks, random: std.Random) !void {
        assert(blocks.count <= blocks.blocks.len);
        const len = random.intRangeAtMost(u32, 1, len_max);
        if (blocks.count == 0) return blocks.add(random, len);
        const last = blocks.count - 1;
        const at = if (random.boolean()) last else random.uintAtMost(u32, last);
        switch (random.uintLessThan(u32, 4)) {
            0 => if (blocks.count < blocks.blocks.len) try blocks.add(random, len),
            1 => blocks.resize(at, len),
            2 => blocks.free(at),
            3 => {
                const start = blocks.budget.mark();
                _ = try blocks.budget.allocator().alloc(u8, len);
                blocks.budget.rewind(start);
            },
            else => unreachable,
        }
        assert(blocks.count <= blocks.blocks.len);
    }

    fn add(blocks: *RandomBlocks, random: std.Random, len: u32) !void {
        assert(blocks.count < blocks.blocks.len);
        const alignment: Alignment = .fromByteUnits(@as(u32, 1) << random.uintAtMost(u2, 3));
        assert(alignment.toByteUnits() <= bump_align);
        const pointer = blocks.budget.allocator().rawAlloc(len, alignment, @returnAddress()) orelse
            return error.OutOfMemory;
        blocks.blocks[blocks.count] = .{ .memory = pointer[0..len], .alignment = alignment };
        blocks.count += 1;
    }

    fn resize(blocks: *RandomBlocks, at: u32, len: u32) void {
        assert(at < blocks.count);
        assert(len > 0);
        const block = &blocks.blocks[at];
        const a = blocks.budget.allocator();
        if (a.rawResize(block.memory, block.alignment, len, @returnAddress())) {
            block.memory.len = len;
        }
    }

    fn free(blocks: *RandomBlocks, at: u32) void {
        assert(at < blocks.count);
        const block = blocks.blocks[at];
        blocks.budget.allocator().rawFree(block.memory, block.alignment, @returnAddress());
        blocks.count -= 1;
        const after = blocks.blocks[at + 1 .. blocks.count + 1];
        std.mem.copyForwards(Block, blocks.blocks[at..blocks.count], after);
    }
};

test "a loop's memory for each turn is rewound to what it keeps throughout" {
    var region = try Region.reserve("test", .bump, 2 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const a = b.allocator();
    const kept = try a.alloc(u8, 1000);
    const each_turn = b.mark();
    for (0..10) |_| {
        b.rewind(each_turn);
        _ = try a.alloc(u8, 100_000);
    }
    try std.testing.expectEqual(@as(u64, 1000 + 100_000), b.live);
    try std.testing.expectEqual(@as(u32, 1000 + 100_000), region.end);
    try std.testing.expect(kept.ptr == region.bytes.ptr);
}

test "a bump region emptied gives the pages it touched back, its peak kept" {
    var region = try Region.reserve("test", .bump, 2 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    _ = try b.allocator().alloc(u8, 1 << 20);
    b.reset(.give_back);
    try std.testing.expectEqual(@as(u32, 0), region.touched);
    try std.testing.expectEqual(@as(u64, 1 << 20), region.bytes_given_back);
    try std.testing.expect(region.end_peak >= 1 << 20);
}

test "a second budget on a bump region rewinds to its mark, and its pages go back" {
    var region = try Region.reserve("book", .bump, 4 << 20);
    defer region.release();
    var book = Budget{ .name = "book", .region = &region, .limit = region.bytes.len };
    const kept = try book.allocator().alloc(u8, 1000);
    const end = region.end;
    var viewer = Budget{ .name = "picture", .region = &region, .limit = 2 << 20 };
    const start = viewer.mark();
    _ = try viewer.allocator().alloc(u8, 1 << 20);
    try std.testing.expect(region.touched >= end + (1 << 20));
    viewer.rewind(start);
    region.give_back_past_end();
    try std.testing.expectEqual(end, region.end);
    const first_unit_alone = region.touched < unit_bytes;
    try std.testing.expect(first_unit_alone);
    try std.testing.expectEqual(@as(u64, 1000), book.live);
    try std.testing.expect(kept.ptr == region.bytes.ptr);
    const given_back = region.bytes_given_back;
    region.give_back_past_end();
    try std.testing.expectEqual(given_back, region.bytes_given_back);
    try std.testing.expectEqual(end, region.end);
}

test "a block had from the system before seal goes back to it after" {
    var b = Budget{ .name = "test", .child = std.testing.allocator, .limit = 100 };
    const block = try b.allocator().alloc(u8, 60);
    sealed = true;
    defer sealed = false;
    b.allocator().free(block);
    try std.testing.expectEqual(@as(u64, 0), b.live);
}

test "after seal, budgets on regions ask the system for nothing, a book too big an error" {
    var app = try Region.reserve("app", .heap, 8 << 20);
    defer app.release();
    var book = try Region.reserve("book", .bump, 2 << 20);
    defer book.release();
    var app_budget = Budget{ .name = "app", .region = &app, .limit = app.bytes.len };
    const requests = system_requests;
    sealed = true;
    defer sealed = false;
    const a = app_budget.allocator();
    var kept: [16][]u8 = @splat(&.{});
    const books_opened_in_turn = 40;
    for (0..books_opened_in_turn) |round| {
        var book_budget = Budget{ .name = "book", .region = &book, .limit = book.bytes.len };
        const b = book_budget.allocator();
        for (0..50) |i| _ = try b.alloc(u8, 1 + (round * 997 + i * 131) % 20000);
        const slot = round % kept.len;
        a.free(kept[slot]);
        kept[slot] = try a.alloc(u8, 1 + (round * 7919) % 150_000);
        try std.testing.expectError(error.OutOfMemory, b.alloc(u8, 4 << 20));
        book_budget.reset(.give_back);
    }
    for (kept) |block| a.free(block);
    try std.testing.expectEqual(@as(u64, 0), app_budget.live);
    try std.testing.expectEqual(requests, system_requests);
    try std.testing.expectEqual(@as(u32, 0), late_requests);
}

test "an untouched block isn't filled, so its pages stay out of memory until written" {
    var region = try Region.reserve("test", .bump, 4 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const block = try b.untouched(u8, 1 << 20);
    try std.testing.expectEqual(@as(u64, 1 << 20), b.live);
    if (builtin.os.tag == .linux) try std.testing.expectEqual(@as(u8, 0), block[4096]);
    const one = try b.untouched_one(u64);
    one.* = 7;
    try std.testing.expectEqual(@as(u64, 7), one.*);
}

test "a bump region's budget counts the copies a list grown between other blocks leaves" {
    var region = try Region.reserve("test", .bump, 1 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const a = b.allocator();
    var list: std.ArrayList(u64) = .empty;
    for (0..8) |i| {
        try list.appendNTimes(a, 'x', 125);
        const after_the_list = 2 + i;
        _ = try a.alloc(u64, after_the_list);
    }
    try std.testing.expect(b.stranded > 0);
    try std.testing.expectEqual(@as(u64, region.end), b.live);
    try std.testing.expect(b.peak >= b.live);
}

test "freed blocks a bump region holds still count against the budget's limit" {
    var region = try Region.reserve("test", .bump, 1 << 20);
    defer region.release();
    const limit_below_region = 4096;
    var b = Budget{ .name = "test", .region = &region, .limit = limit_below_region };
    const a = b.allocator();
    const first = try a.alloc(u8, 3000);
    const after_first = try a.alloc(u8, 16);
    a.free(first);
    try std.testing.expectEqual(@as(u64, 3000), b.stranded);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 3000));
    try std.testing.expectEqual(@as(u32, 16), @as(u32, @intCast(after_first.len)));
}

test "a block that can't grow in place, moved instead, isn't counted as refused" {
    var region = try Region.reserve("test", .bump, 1 << 20);
    defer region.release();
    var b = Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const a = b.allocator();
    const block = try a.alloc(u8, 13 * bump_align);
    const after_block = try a.alloc(u8, 2 * bump_align);
    try std.testing.expect(!a.resize(block, 200));
    try std.testing.expect(after_block.ptr == block.ptr + block.len);
    const moved = try a.realloc(block, 200);
    try std.testing.expectEqual(@as(usize, 200), moved.len);
    try std.testing.expectEqual(@as(u64, 0), b.refused);
}
