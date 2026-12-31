//! A PDF's letters as drawn once: each glyph's coverage at a size and a quarter-pixel place,
//! kept from page to page as the raster gives it (gfx/raster.zig `Capture`), and inked,
//! clipped and coloured each time it's painted (painter.zig `TextSink`), to the bit as the
//! glyph traced would be.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;

/// The memory letters are kept in, their table and their coverage together: twice as much
/// drew a 219-page book no faster on the device.
pub const letters_bytes: u32 = 1 << 20;
/// The places a letter is drawn at within a pixel, each way: eighths were so rarely drawn
/// again that they saved next to nothing, and whole pixels moved letters visibly.
const quarters = 4;
/// The table's slots, a power of two as the table rounds up to one: a third of what's kept,
/// full about when the rest is, at the 100 bytes a letter's coverage takes on average.
const table_slots = 8192;
/// The most letters kept at once: as many as the table holds at its fullest.
const letters_max = table_slots * std.hash_map.default_max_load_percentage / 100;
/// The most a letter's coverage may take, so that a heading's never crowd out a page's
/// worth of body text's: larger ones are traced and filled where they're set.
pub const letter_bytes_max = letters_bytes / 16;
/// The side of the largest square letter kept.
pub const letter_side_max: u32 = std.math.sqrt(letter_bytes_max);
/// How far from the page's corner a letter kept may be placed, in pixels: past any screen.
pub const reach: f32 = std.math.maxInt(i16);

comptime {
    assert(letter_bytes_max * 4 <= letters_bytes);
    assert(letter_bytes_max == 256 * 256);
    assert(letter_side_max * letter_side_max == letter_bytes_max);
    assert(quarters > 0);
}

/// A letter as drawn: its glyph in its font, by its address, at a size and a quarter-pixel
/// place. An upright letter's matrix has its size in `a` and `d` alone, kept as their bits.
pub const Key = struct {
    font: *const anyopaque,
    glyph: u32,
    a: u32,
    d: u32,
    quarter_x: u8,
    quarter_y: u8,
};

/// Where a letter set by `matrix` is drawn: the whole pixel its origin is in, and the
/// quarter of it nearest, each way.
pub const Place = struct {
    x: i32,
    y: i32,
    quarter_x: u8,
    quarter_y: u8,

    /// Null for a letter too far off the page to keep, or of a size no number gives.
    pub fn of(matrix: Matrix) ?Place {
        if (!(@abs(matrix.e) < reach and @abs(matrix.f) < reach)) return null;
        if (!std.math.isFinite(matrix.a) or !std.math.isFinite(matrix.d)) return null;
        const quarters_x: i32 = @intFromFloat(@round(matrix.e * quarters));
        const quarters_y: i32 = @intFromFloat(@round(matrix.f * quarters));
        const place: Place = .{
            .x = @divFloor(quarters_x, quarters),
            .y = @divFloor(quarters_y, quarters),
            .quarter_x = @intCast(@mod(quarters_x, quarters)),
            .quarter_y = @intCast(@mod(quarters_y, quarters)),
        };
        assert(place.quarter_x < quarters);
        assert(place.quarter_y < quarters);
        return place;
    }

    /// `matrix` moved to draw at this place's quarter within the pixel at the origin.
    pub fn snapped(place: Place, matrix: Matrix) Matrix {
        assert(place.quarter_x < quarters);
        assert(place.quarter_y < quarters);
        var moved = matrix;
        moved.e = @as(f32, @floatFromInt(place.quarter_x)) / quarters;
        moved.f = @as(f32, @floatFromInt(place.quarter_y)) / quarters;
        return moved;
    }

    pub fn key(place: Place, font: *const anyopaque, glyph: u32, matrix: Matrix) Key {
        assert(matrix.b == 0);
        assert(matrix.c == 0);
        return .{
            .font = font,
            .glyph = glyph,
            .a = @bitCast(matrix.a),
            .d = @bitCast(matrix.d),
            .quarter_x = place.quarter_x,
            .quarter_y = place.quarter_y,
        };
    }
};

/// A letter's coverage, a byte a pixel row by row, `width` by `height`, its top left
/// corner `x`, `y` pixels from the whole pixel it's placed in.
pub const Coverage = struct {
    bytes: []const u8,
    width: u32,
    height: u32,
    x: i32,
    y: i32,
};

/// A letter as kept: where its coverage lies in the kept bytes, its size and corner, whether
/// it was painted since the last fill, and whether the fill under way keeps it.
const Kept = struct {
    at: u32,
    width: u32,
    height: u32,
    x: i32,
    y: i32,
    painted: bool = false,
    kept_on: bool = false,
};

/// A letter painted since the last fill: where its coverage lies, and its entry, good until
/// the fill rehashes the table.
const Painted = struct { at: u32, kept: *Kept };

/// The share of the coverage the letters a fill keeps may take: half, so that each fill
/// makes room for as much again.
const kept_on_share = 2;

/// The letters drawn, kept in memory of their own until it fills; then those painted
/// since the last fill are kept, up to half of it, and the rest let go of.
pub const Letters = struct {
    /// The table, made once at its full size, then the coverage kept, up to
    /// `letters_bytes`.
    kept: std.heap.FixedBufferAllocator,
    map: std.AutoHashMapUnmanaged(Key, Kept),
    /// Where the coverage starts in `kept`, past the table.
    coverage_from: u32,
    /// Where a letter of a font read in a page's memory is drawn: never kept, as the font's
    /// address may be another's on the next page.
    scratch: []u8,
    /// Where a fill lists the letters it keeps, sorted by where their coverage lies, one for
    /// each the table may hold.
    painted: []Painted,

    /// The memory letters take from the allocator they're made in: what's kept, the
    /// scratch, and the list a fill makes.
    pub const memory_bytes: u64 = letters_bytes + letter_bytes_max +
        @as(u64, letters_max) * @sizeOf(Painted);

    /// Letters kept in memory from `alloc`, which lasts as long as they're used, and is
    /// touched only as letters are kept (`memory.untouched_in`).
    pub fn init(alloc: std.mem.Allocator) error{OutOfMemory}!Letters {
        var letters: Letters = .{
            .kept = .init(try memory.untouched_in(alloc, u8, letters_bytes)),
            .map = .empty,
            .coverage_from = 0,
            .scratch = try alloc.alloc(u8, letter_bytes_max),
            .painted = try alloc.alloc(Painted, letters_max),
        };
        try letters.map.ensureTotalCapacity(letters.kept.allocator(), letters_max);
        assert(letters.map.capacity() == table_slots);
        letters.coverage_from = @intCast(letters.kept.end_index);
        assert(letters.coverage_from + letter_bytes_max <= letters_bytes);
        return letters;
    }

    /// Every letter let go of: with the fonts they were drawn in, or when full.
    pub fn empty(letters: *Letters) void {
        assert(letters.kept.end_index >= letters.coverage_from);
        letters.map.clearRetainingCapacity();
        letters.kept.end_index = letters.coverage_from;
        assert(letters.map.count() == 0);
    }

    /// What's kept, in bytes: the table and the coverage.
    pub fn used(letters: *const Letters) u64 {
        assert(letters.kept.end_index <= letters_bytes);
        return letters.kept.end_index;
    }

    /// The letter `key` names, when it's kept: painted, so the next fill keeps it.
    pub fn get(letters: *Letters, key: Key) ?Coverage {
        const found = letters.map.getPtr(key) orelse return null;
        found.painted = true;
        const size = found.width * found.height;
        const bytes = letters.kept.buffer[found.at..][0..size];
        assert(size <= letter_bytes_max);
        return .{
            .bytes = bytes,
            .width = found.width,
            .height = found.height,
            .x = found.x,
            .y = found.y,
        };
    }

    /// Room for letter `key`'s coverage, `width` by `height`, kept under it from now on, to be
    /// drawn into at once: what's kept is let go of to make it, as little as does (`turn`).
    pub fn keep(
        letters: *Letters,
        key: Key,
        width: u32,
        height: u32,
        x: i32,
        y: i32,
    ) []u8 {
        const size = width * height;
        assert(size <= letter_bytes_max);
        assert(letters.map.get(key) == null);
        if (!letters.fits(size)) letters.turn();
        if (!letters.fits(size)) letters.empty();
        const at: u32 = @intCast(letters.kept.end_index);
        letters.kept.end_index += size;
        assert(letters.kept.end_index <= letters_bytes);
        const bytes = letters.kept.buffer[at..][0..size];
        const kept_letter: Kept = .{ .at = at, .width = width, .height = height, .x = x, .y = y };
        assert(!kept_letter.painted);
        letters.map.putAssumeCapacityNoClobber(key, kept_letter);
        return bytes;
    }

    /// Whether a letter of `size` bytes has room, and a slot in the table.
    fn fits(letters: *const Letters, size: u32) bool {
        assert(size <= letter_bytes_max);
        assert(letters.kept.end_index <= letters_bytes);
        if (letters.map.count() == letters_max) return false;
        return letters_bytes - letters.kept.end_index >= size;
    }

    /// The fill: the letters painted since the last one moved down to the start of the
    /// coverage, up to `kept_on_share` of it, and every other let go of.
    fn turn(letters: *Letters) void {
        assert(letters.kept.end_index >= letters.coverage_from);
        var count: u32 = 0;
        var entries = letters.map.iterator();
        while (entries.next()) |entry| {
            if (!entry.value_ptr.painted) continue;
            letters.painted[count] = .{ .at = entry.value_ptr.at, .kept = entry.value_ptr };
            count += 1;
        }
        const painted = letters.painted[0..count];
        std.sort.pdq(Painted, painted, {}, lies_before);
        const buffer = letters.kept.buffer;
        const room = (letters_bytes - letters.coverage_from) / kept_on_share;
        var end: u32 = letters.coverage_from;
        for (painted) |letter| {
            const kept = letter.kept;
            const size = kept.width * kept.height;
            const past_share = end + size > letters.coverage_from + room;
            if (past_share) break;
            if (size > 0) assert(end <= kept.at);
            std.mem.copyForwards(u8, buffer[end..][0..size], buffer[kept.at..][0..size]);
            kept.at = end;
            kept.painted = false;
            kept.kept_on = true;
            end += size;
        }
        entries = letters.map.iterator();
        while (entries.next()) |entry| {
            if (entry.value_ptr.kept_on) {
                entry.value_ptr.kept_on = false;
            } else letters.map.removeByPtr(entry.key_ptr);
        }
        letters.map.rehash(std.hash_map.AutoContext(Key){});
        letters.kept.end_index = end;
        assert(letters.map.count() <= count);
        assert(end - letters.coverage_from <= room);
    }
};

/// Whether letter `a`'s coverage lies before letter `b`'s: two of no pixels may lie at the
/// one place.
fn lies_before(context: void, a: Painted, b: Painted) bool {
    _ = context;
    return a.at < b.at;
}

test "a letter is placed at the nearest quarter of a pixel, below the origin too" {
    const x_nearest_half: f32 = 12.6;
    const y_nearest_quarter_below: f32 = -3.2;
    const matrix: Matrix = .{ .a = 10, .d = 10, .e = x_nearest_half, .f = y_nearest_quarter_below };
    const place = Place.of(matrix).?;
    try std.testing.expectEqual(@as(i32, 12), place.x);
    try std.testing.expectEqual(@as(u8, 2), place.quarter_x);
    try std.testing.expectEqual(@as(i32, -4), place.y);
    try std.testing.expectEqual(@as(u8, 3), place.quarter_y);
    try std.testing.expect(Place.of(.{ .e = reach * 2 }) == null);
    try std.testing.expect(Place.of(.{ .e = std.math.nan(f32) }) == null);
}

test "a fill keeps the letters painted since the last, as they were, and lets go of the rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var letters = try Letters.init(arena.allocator());
    const font: *const anyopaque = &letters;
    const matrix: Matrix = .{ .a = 10, .d = -10 };
    const widest: u32 = letter_bytes_max;
    const place = Place.of(matrix).?;
    const largest_held = (letters_bytes - letters.coverage_from) / widest;
    for (1..largest_held + 1) |glyph| {
        const key = place.key(font, @intCast(glyph), matrix);
        @memset(letters.keep(key, widest, 1, 0, 0), @intCast(glyph));
    }
    const painted = place.key(font, 3, matrix);
    _ = letters.get(painted).?;
    const filling = place.key(font, largest_held + 1, matrix);
    _ = letters.keep(filling, widest, 1, 0, 0);
    try std.testing.expect(letters.get(place.key(font, 1, matrix)) == null);
    try std.testing.expect(letters.get(place.key(font, 2, matrix)) == null);
    try std.testing.expect(std.mem.allEqual(u8, letters.get(painted).?.bytes, 3));
    try std.testing.expect(letters.get(filling) != null);
    try std.testing.expectEqual(@as(u32, 2), letters.map.count());
    var last = filling;
    for (1..largest_held + 1) |more| {
        last = place.key(font, @intCast(largest_held + 1 + more), matrix);
        _ = letters.keep(last, widest, 1, 0, 0);
    }
    try std.testing.expect(letters.map.count() <= largest_held);
    try std.testing.expect(letters.get(last) != null);
}

test "letters kept, painted and filled over and over keep each one's coverage as it was drawn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var letters = try Letters.init(arena.allocator());
    const font: *const anyopaque = &letters;
    var prng = std.Random.DefaultPrng.init(0x6c657474);
    const random = prng.random();
    const glyphs = 3000;
    for (0..60_000) |_| {
        const glyph = random.uintLessThan(u32, glyphs);
        const matrix: Matrix = .{ .a = @floatFromInt(1 + glyph % 7), .d = -10 };
        const key = Place.of(matrix).?.key(font, glyph, matrix);
        if (letters.get(key)) |kept| {
            try std.testing.expect(std.mem.allEqual(u8, kept.bytes, @truncate(glyph)));
            continue;
        }
        const width = random.uintLessThan(u32, 40);
        const height = random.uintLessThan(u32, 40);
        const bytes = letters.keep(key, width, height, 0, 0);
        @memset(bytes, @truncate(glyph));
    }
}
