//! JBIG2's bitmaps (ITU-T T.88 | ISO/IEC 14492, 5.6): rows of bits, the first pixel of
//! each byte its highest bit, a row a whole number of bytes, and their combination by the
//! operators a region, a symbol instance or a pattern is drawn with (7.4.1.5, 6.4.5,
//! 6.6.5.2, 8.2). Every bitmap a decoding makes is held in its `Memory`, whose bytes are
//! counted against the most it's given; and every piece of its work, a pixel decoded or
//! drawn, against the most it may do (`Work`). Past either, decoding stops, the page as
//! composed so far kept.
const std = @import("std");
const assert = std.debug.assert;
const mq = @import("../gfx/mq.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;

/// What a JBIG2 decoding stops with: data that can't be what the Recommendation says
/// (`Damaged`), past the memory it's given (`TooLarge`) or the work it may do (`Spent`),
/// or the memory under it running out, which isn't the data's.
pub const Error = error{ Damaged, TooLarge, Spent, OutOfMemory };

/// The combination operators (7.4.1.5): a region's with the page, a symbol instance's
/// with its text region (OR to XNOR, 7.4.3.1.1), a pattern's with its halftone region.
pub const Operator = enum(u3) {
    @"or" = 0,
    @"and" = 1,
    xor = 2,
    xnor = 3,
    replace = 4,

    /// The operator a field's value names: null for one past REPLACE, which none is.
    pub fn of(value: u32) ?Operator {
        if (value > @backingInt(Operator.replace)) return null;
        return @fromBackingInt(@intCast(value));
    }

    /// `target`'s bits combined with `source`'s.
    // Assertions: every byte of either is one to combine, by any operator.
    fn apply(operator: Operator, target: u8, source: u8) u8 {
        return switch (operator) {
            .@"or" => target | source,
            .@"and" => target & source,
            .xor => target ^ source,
            .xnor => ~(target ^ source),
            .replace => source,
        };
    }
};

/// A decoding's memory: every block taken from one arena over the memory lent, counted
/// against `bytes_left`; all of it given back at once as the decoding ends (`deinit`).
pub const Memory = struct {
    arena: std.heap.ArenaAllocator,
    bytes_left: u64,

    pub fn init(lent: std.mem.Allocator, bytes_max: u64) Memory {
        assert(bytes_max > 0);
        return .{ .arena = .init(lent), .bytes_left = bytes_max };
    }

    pub fn deinit(memory: *Memory) void {
        memory.arena.deinit();
        memory.* = undefined;
    }

    /// `count` items of `T`, counted: `TooLarge` past what's left.
    pub fn alloc(memory: *Memory, comptime T: type, count: u64) Error![]T {
        const bytes = std.math.mul(u64, count, @sizeOf(T)) catch return error.TooLarge;
        if (bytes > memory.bytes_left) return error.TooLarge;
        const left_before = memory.bytes_left;
        memory.bytes_left -= bytes;
        const made = try memory.arena.allocator().alloc(T, @intCast(count));
        assert(made.len == count);
        assert(memory.bytes_left + bytes == left_before);
        return made;
    }

    /// What the decoders lent memory from it take theirs from (the MMR rows' room,
    /// pdf/ccitt.zig): counted as they ask, by `bytes` first.
    pub fn lend(memory: *Memory, bytes: u64) Error!std.mem.Allocator {
        if (bytes > memory.bytes_left) return error.TooLarge;
        const left_before = memory.bytes_left;
        memory.bytes_left -= bytes;
        assert(memory.bytes_left <= left_before);
        return memory.arena.allocator();
    }
};

/// The pieces of work a decoding may still do, each paid for as it's done: a piece is
/// an arithmetic decision's time (E.3.2, the MQ decoder counts its own), and every other
/// step is counted in as many as it takes of those, measured with the pdf.js corpus's
/// JBIG2 pictures and a page-sized scan, so a page's budget sees what its picture takes.
/// A step is paid for once it's done, a row or a value at a time: past what's left, the
/// decoding stops there, and the work says it was spent: what was decoded is the page
/// so far, not the whole of it.
pub const Work = struct {
    left: u64,
    done: u64 = 0,
    spent: bool = false,

    /// What a piece takes of a page's work (gfx/work_budget.zig).
    pub const piece_work = 25;

    pub fn spend(work: *Work, pieces: u64) error{Spent}!void {
        if (pieces > work.left) {
            work.spent = true;
            return error.Spent;
        }
        assert(!work.spent); // Nothing is decoded past the first step it can't pay for
        work.left -= pieces;
        work.done += pieces;
        assert(work.done >= pieces);
    }

    /// The decisions and renormalisations `decoder` made since it was last paid for.
    pub fn arithmetic(work: *Work, decoder: *mq.Decoder) error{Spent}!void {
        const renormalised = decoder.renormalisations * renormalisation_pieces;
        const pieces = decoder.decisions + renormalised;
        decoder.decisions = 0;
        decoder.renormalisations = 0;
        return work.spend(pieces);
    }

    /// A bitmap of `width` by `height` drawn into another, a byte combined at a time.
    pub fn drawn(work: *Work, width: u64, height: u64) error{Spent}!void {
        return work.spend(div_ceil(u64, width, 8) * height + height);
    }

    /// A bitmap of `width` by `height` made, filled or copied whole: `made_bytes_per_piece`
    /// of its bytes a piece.
    pub fn made(work: *Work, width: u64, height: u64) error{Spent}!void {
        return work.spend(div_ceil(u64, width, 8) * height / made_bytes_per_piece + 1);
    }

    /// `width` by `height` pixels each visited (a halftone grid's cells, a bitplane's
    /// values).
    pub fn pixels(work: *Work, width: u64, height: u64) error{Spent}!void {
        return work.spend(width * height + height);
    }

    /// `count` contexts reset (E.3.7), `contexts_per_piece` a piece.
    pub fn reset(work: *Work, count: u64) error{Spent}!void {
        return work.spend(count / contexts_per_piece + 1);
    }
};

/// The pieces a renormalisation takes (E.3.3), past its decision's: fitted where every
/// other decision renormalises (pdf.js's bitmap-trailing-7fff-stripped-harder) and where
/// few do (a page-sized scan), 10.2 ns at the 2.4 ns a decision takes, 4.3 decisions'
/// time, rounded up.
const renormalisation_pieces = 5;
/// The pieces a refined pixel's template takes past its decision (6.3.5.3): its pixels
/// read from two bitmaps, measured at 1.3 to 1.7 decisions' time, rounded up.
pub const refined_pixel_pieces = 2;
/// The pieces an MMR code takes (6.2.6, pdf/ccitt.zig `codes`): 9 ns a code in pdf.js's
/// MMR coded pictures, at the 2.4 ns a decision takes, 3.8, rounded up and a piece more,
/// so a code as slow as CCITT data's slowest (15 ns, render/picture.zig) is paid for too.
pub const mmr_code_pieces = 5;
/// The contexts reset in a piece's time: each a byte written.
const contexts_per_piece = 16;
/// The bytes a bitmap's filled or copied in a piece's time, a block at a time: far
/// more, measured, than this.
const made_bytes_per_piece = 64;

/// A bitmap: `height` rows of `width` pixels, each row `stride` bytes, the bits past its
/// width 0.
pub const Bitmap = struct {
    width: u32,
    height: u32,
    stride: u32,
    bytes: []u8,

    /// A bitmap of `width` by `height` pixels, every one `value`.
    pub fn init(memory: *Memory, width: u32, height: u32, value: u1) Error!Bitmap {
        const stride: u32 = @intCast(div_ceil(u64, width, 8));
        const size = @as(u64, stride) * height;
        var bitmap: Bitmap = .{
            .width = width,
            .height = height,
            .stride = stride,
            .bytes = try memory.alloc(u8, size),
        };
        bitmap.fill(value);
        assert(bitmap.bytes.len == size);
        assert(@as(u64, stride) * 8 >= width);
        return bitmap;
    }

    /// Every pixel `value`, the bits past each row's width left 0.
    pub fn fill(bitmap: *Bitmap, value: u1) void {
        @memset(bitmap.bytes, if (value == 1) 0xff else 0);
        if (value == 1) bitmap.clear_past_width();
        assert(bitmap.bytes.len == @as(u64, bitmap.stride) * bitmap.height);
    }

    /// The bits past each row's width made 0, as every bitmap keeps them: after its
    /// rows are written whole (a collective bitmap's plain rows, 6.5.9).
    pub fn clear_past_width(bitmap: *Bitmap) void {
        const used = bitmap.width % 8;
        if (used == 0) return;
        assert(bitmap.stride > 0);
        const keep: u8 = @truncate(@as(u16, 0xff00) >> @intCast(used));
        for (0..bitmap.height) |y| bitmap.row(@intCast(y))[bitmap.stride - 1] &= keep;
        assert(keep != 0);
    }

    pub fn row(bitmap: *const Bitmap, y: u32) []u8 {
        assert(y < bitmap.height);
        return bitmap.bytes[@intCast(@as(u64, y) * bitmap.stride)..][0..bitmap.stride];
    }

    pub fn set(bitmap: *Bitmap, x: u32, y: u32, value: u1) void {
        assert(x < bitmap.width);
        assert(y < bitmap.height);
        const byte = &bitmap.row(y)[x / 8];
        const bit = @as(u8, 0x80) >> @intCast(x % 8);
        if (value == 1) byte.* |= bit else byte.* &= ~bit;
    }

    /// Row `y` made a copy of the row above it, or every pixel 0 for the first: a typical
    /// row (6.2.5.7 3c).
    pub fn copy_row_above(bitmap: *Bitmap, y: u32) void {
        const target = bitmap.row(y);
        if (y == 0) @memset(target, 0) else @memcpy(target, bitmap.row(y - 1));
        assert(target.len == bitmap.stride);
    }

    /// Columns `first` to before `first + width` of every row, as a bitmap of their own:
    /// one symbol of a height class's collective bitmap (6.5.5 4d), one pattern of a
    /// pattern dictionary's (6.7.5 4a).
    pub fn columns(
        bitmap: *const Bitmap,
        memory: *Memory,
        first: u32,
        width: u32,
    ) Error!Bitmap {
        assert(@as(u64, first) + width <= bitmap.width);
        var out: Bitmap = try .init(memory, width, bitmap.height, 0);
        out.draw(bitmap, -@as(i64, first), 0, .replace);
        assert(out.width == width);
        return out;
    }

    /// `source` drawn with its top left pixel at `x`, `y`, each of its pixels combined
    /// with the one under it by `operator`; what falls outside left out (6.4.5 3c viii,
    /// 6.6.5.2, 8.2). A byte of the target at a time, its source bits shifted into place.
    pub fn draw(target: *Bitmap, source: *const Bitmap, x: i64, y: i64, operator: Operator) void {
        const left = @max(x, 0);
        const right = @min(x + source.width, @as(i64, target.width));
        const top = @max(y, 0);
        const bottom = @min(y + source.height, @as(i64, target.height));
        if (left >= right or top >= bottom) return; // Wholly outside
        const columns_drawn: Columns = .{
            .x = x,
            .left = @intCast(left),
            .right = @intCast(right),
        };
        assert(columns_drawn.right <= @as(u64, target.stride) * 8);
        for (@intCast(top)..@intCast(bottom)) |row_y| {
            const into = target.row(@intCast(row_y));
            const from = source.row(@intCast(@as(i64, @intCast(row_y)) - y));
            draw_row(into, from, columns_drawn, operator);
        }
        assert(bottom <= target.height);
    }
};

/// Where a source's row is drawn into a target's: its first pixel at the target's `x`,
/// the target's pixels `left` to before `right` changed.
const Columns = struct { x: i64, left: u32, right: u32 };

/// One row of a source drawn into one of a target.
fn draw_row(into: []u8, from: []const u8, columns: Columns, operator: Operator) void {
    assert(columns.left < columns.right);
    assert(columns.right <= @as(u64, into.len) * 8);
    const first_byte = columns.left / 8;
    const last_byte = (columns.right - 1) / 8;
    const first_mask = @as(u8, 0xff) >> @intCast(columns.left % 8);
    const last_mask: u8 = @truncate(@as(u16, 0xff00) >> @intCast((columns.right - 1) % 8 + 1));
    for (first_byte..last_byte + 1) |index| {
        const start = @as(i64, @intCast(index * 8));
        var mask: u8 = 0xff;
        if (index == first_byte) mask &= first_mask;
        if (index == last_byte) mask &= last_mask;
        const source = bits_at(from, start - columns.x);
        const old = into[index];
        into[index] = (old & ~mask) | (operator.apply(old, source) & mask);
    }
}

/// The pixel of `row` at `x`, the first of each byte its highest bit (6.2.5.1): 0
/// outside it. A row's bits past its width are 0, so its bytes bound it.
pub inline fn pixel_at(row: []const u8, x: i64) u32 {
    if (x < 0) return 0;
    const index: u64 = @intCast(x >> 3);
    if (index >= row.len) return 0;
    return row[@intCast(index)] >> @intCast(7 - (x & 7)) & 1;
}

/// The eight bits of `row` from bit `start` on, the first the highest: 0 for those
/// outside it.
pub fn bits_at(row: []const u8, start: i64) u8 {
    const index = @divFloor(start, 8);
    const shift: u4 = @intCast(@mod(start, 8));
    assert(shift < 8);
    const high = byte_or_zero(row, index);
    const low = byte_or_zero(row, index + 1);
    const both = @as(u16, high) << 8 | low;
    const bits: u8 = @truncate(both << shift >> 8);
    assert(start >= 0 or index < 0);
    return bits;
}

fn byte_or_zero(row: []const u8, index: i64) u8 {
    if (index < 0 or index >= row.len) return 0;
    return row[@intCast(index)];
}

/// The pixel at `x`, `y` of `bitmap`.
fn test_pixel(bitmap: *const Bitmap, x: i64, y: i64) u8 {
    assert(x >= 0);
    assert(y >= 0);
    return @intCast(pixel_at(bitmap.row(@intCast(y)), x));
}

test "a bitmap drawn at any offset combines each of its pixels with the one under it" {
    var memory: Memory = .init(std.testing.allocator, 1 << 16);
    defer memory.deinit();
    var source: Bitmap = try .init(&memory, 11, 3, 0);
    for (0..11) |x| source.set(@intCast(x), 1, @intCast(x % 2));
    source.set(0, 0, 1);
    source.set(10, 2, 1);
    for ([_]i64{ -9, -3, 0, 1, 5, 7, 13, 20 }) |x| {
        for ([_]i64{ -2, 0, 1, 4 }) |y| {
            for (std.enums.values(Operator)) |operator| {
                var target: Bitmap = try .init(&memory, 21, 5, 0);
                for (0..21) |tx| target.set(@intCast(tx), 2, @intCast(tx % 3 % 2));
                var expected = target;
                expected.bytes = try memory.alloc(u8, target.bytes.len);
                @memcpy(expected.bytes, target.bytes);
                for (0..5) |ty| for (0..21) |tx| {
                    const sx = @as(i64, @intCast(tx)) - x;
                    const sy = @as(i64, @intCast(ty)) - y;
                    if (sx < 0 or sy < 0 or sx >= 11 or sy >= 3) continue;
                    const old: u8 = test_pixel(&target, @intCast(tx), @intCast(ty));
                    const new: u1 = @truncate(operator.apply(old, test_pixel(&source, sx, sy)));
                    expected.set(@intCast(tx), @intCast(ty), new);
                };
                target.draw(&source, x, y, operator);
                try std.testing.expectEqualSlices(u8, expected.bytes, target.bytes);
            }
        }
    }
}

test "a bitmap's memory is counted, and refused past the most it's given" {
    var memory: Memory = .init(std.testing.allocator, 100);
    defer memory.deinit();
    const filled: Bitmap = try .init(&memory, 13, 4, 1);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xf8 }, filled.row(3));
    try std.testing.expectError(error.TooLarge, Bitmap.init(&memory, 800, 1, 0));
}
