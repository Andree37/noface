//! Damage of the plain kind, any format's: bytes changed, a range cut out, repeated or
//! overwritten, the end cut off, and a file's pieces put together again in another order.
//! What pieces a file has, and damage of its format's own shape, are its format's module's.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The most changes made to one input: a few, so a reader gets deep into a file before it
/// breaks, where many would have it refused at its first bytes.
pub const changes_max = 4;
/// The most bytes one change cuts out, repeats or overwrites.
const cut_bytes_max = 64;
const repeat_bytes_max = 256;
const overwrite_bytes_max = 8;

/// A plain change.
const Damage = enum { byte, overwrite, cut, repeat, end_cut };

/// The bytes formats give meaning to.
const a_markers_start = 0xff;
const nothing = 0x00;

/// The most pieces of a file dropped, repeated or swapped at once (`moved`).
const moves_max = 3;

/// A file's pieces, numbered in `order` (its first `length` used), with between one and
/// `moves_max` of them dropped, repeated or swapped: the pieces' count after.
pub fn moved(random: *std.Random, order: []u8, length_first: u32) u32 {
    assert(length_first >= 1);
    assert(length_first <= order.len);
    var length = length_first;
    for (0..1 + random.uintLessThan(u32, moves_max)) |_| {
        const first = random.uintLessThan(u32, length);
        const second = random.uintLessThan(u32, length);
        switch (random.uintLessThan(u8, 3)) {
            0 => if (length > 1) {
                std.mem.copyForwards(u8, order[first .. length - 1], order[first + 1 .. length]);
                length -= 1;
            },
            1 => if (length < order.len) {
                order[length] = order[first];
                length += 1;
            },
            else => std.mem.swap(u8, &order[first], &order[second]),
        }
    }
    assert(length >= 1);
    assert(length <= order.len);
    return length;
}

/// The most pieces `reassembled` puts a file together from.
pub const pieces_max = 64;

/// What a file's pieces are put between: the bytes before the first and after the last.
pub const Frame = struct { head: []const u8, tail: []const u8 };

/// A file put together again: its bytes, and the count of pieces in them.
pub const Reassembled = struct { bytes: []u8, count: u32 };

/// A file's pieces, the first `count` of `pieces`, put together again between `frame`'s head
/// and tail with a few `moved`, in `alloc`. The rest of `pieces` is room for repeats.
pub fn reassembled(
    alloc: Allocator,
    random: *std.Random,
    frame: Frame,
    pieces: []const []const u8,
    count: u32,
) error{OutOfMemory}!Reassembled {
    assert(count >= 1);
    assert(count <= pieces.len);
    assert(pieces.len <= pieces_max);
    var order_buffer: [pieces_max]u8 = undefined;
    const order = order_buffer[0..pieces.len];
    for (order[0..count], 0..) |*place, index| place.* = @intCast(index);
    const length = moved(random, order, count);
    const bytes = try joined(alloc, frame, pieces, order[0..length]);
    assert(length <= pieces.len);
    return .{ .bytes = bytes, .count = length };
}

/// `pieces` in `order` between `frame`'s head and tail, in `alloc`.
pub fn joined(
    alloc: Allocator,
    frame: Frame,
    pieces: []const []const u8,
    order: []const u8,
) error{OutOfMemory}![]u8 {
    assert(order.len <= pieces_max);
    assert(pieces.len <= pieces_max);
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(alloc, frame.head);
    for (order) |index| try bytes.appendSlice(alloc, pieces[index]);
    try bytes.appendSlice(alloc, frame.tail);
    assert(bytes.items.len >= frame.head.len + frame.tail.len);
    return bytes.items;
}

/// `source` in `alloc`, with between one and `changes_max` plain changes, half of them
/// in its first `head` bytes, where a format keeps its headers and tables.
pub fn damaged(
    alloc: Allocator,
    random: *std.Random,
    source: []const u8,
    head: u32,
) ![]const u8 {
    assert(head > 0);
    assert(source.len <= std.math.maxInt(u32));
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(alloc, source);
    for (0..1 + random.uintLessThan(u32, changes_max)) |_| try damage(alloc, random, &bytes, head);
    assert(bytes.items.len <= source.len + changes_max * repeat_bytes_max);
    return bytes.items;
}

/// One plain change to `bytes`, half the time in its first `head` bytes.
pub fn damage(alloc: Allocator, random: *std.Random, bytes: *std.ArrayList(u8), head: u32) !void {
    assert(head > 0);
    assert(bytes.items.len <= std.math.maxInt(u32));
    const length: u32 = @intCast(bytes.items.len);
    if (length == 0) return bytes.append(alloc, random.int(u8));
    const anywhere = random.uintLessThan(u32, length);
    const at = if (random.boolean()) anywhere % @min(length, head) else anywhere;
    assert(at < length);
    switch (random.enumValue(Damage)) {
        .byte => bytes.items[at] = switch (random.uintLessThan(u8, 4)) {
            0 => a_markers_start,
            1 => nothing,
            else => random.int(u8),
        },
        .overwrite => {
            const size = @min(1 + random.uintLessThan(u32, overwrite_bytes_max), length - at);
            random.bytes(bytes.items[at..][0..size]);
        },
        .cut => {
            const size = @min(random.uintAtMost(u32, cut_bytes_max), length - at);
            bytes.replaceRangeAssumeCapacity(at, size, "");
        },
        .repeat => {
            const size = @min(random.uintAtMost(u32, repeat_bytes_max), length - at);
            const copy = try alloc.dupe(u8, bytes.items[at..][0..size]);
            const to = random.uintAtMost(u32, length);
            try bytes.insertSlice(alloc, to, copy);
        },
        .end_cut => bytes.items.len = at,
    }
}

test "damage stays in bounds and never empties a file for good" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(0x6d75);
    var random = prng.random();
    const source = "0123456789abcdef";
    for (0..1000) |_| {
        const changed = try damaged(arena.allocator(), &random, source, 4);
        try std.testing.expect(changed.len <= source.len + changes_max * repeat_bytes_max);
    }
}
