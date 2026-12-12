//! A PDF's letters as drawn once: each glyph's coverage at a size and a quarter-pixel
//! place, kept from page to page and painted again wherever the same letter is set.
//! A page sets a few hundred letters a thousand and more times, and a book the same
//! ones on every page; tracing and filling each outline every time was most of a
//! page's drawing. The coverage is kept as the raster gives it (gfx/raster.zig
//! `Capture`), and inked through a table of text's contrast made once (painter.zig
//! `TextSink`), so it paints to the bit as the glyph traced would; kept already inked,
//! each byte would be rounded twice.
//! The clip, the alpha and the fill colour apply each time it's painted.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;

/// The memory letters are kept in, their table and their coverage together. A 219-page
/// book's text drawn and measured at the device's size filled it 14 times over the
/// whole book, 89 letters in 100 painted from what was kept when each fill let go of
/// all; twice as much filled it 5 times, and drew pages no faster on the device. Each
/// fill now keeps the letters painted since the last (`Letters.turn`), a book's body
/// text among them, so those are drawn once, not once a fill.
pub const letters_bytes: u32 = 1 << 20;
/// Places a letter is drawn at within a pixel, each way: set nearest the quarter pixel
/// it's placed at, an eighth of a pixel off at most, which no eye sees at the device's
/// resolution. Eighths kept a letter's edges closer to where it's set but were drawn
/// so rarely again that they saved next to nothing; whole pixels moved letters visibly.
const quarters = 4;
/// The table's slots, made once at their full size in the kept memory: a power of two,
/// as the table rounds up to one. A third of what's kept; letters drawn at the device's
/// size and at the size a page is measured at average about 100 bytes of coverage
/// (measured), so the rest fills about when the table does.
const table_slots = 8192;
/// The most letters kept at once: as many as the table holds at its fullest.
const letters_max = table_slots * std.hash_map.default_max_load_percentage / 100;
/// The most a letter's coverage may take: 256 pixels square, a sixteenth of what's
/// kept, so a heading's or a drop cap's never crowd out a page's worth of body text's.
/// Larger ones are traced and filled where they're set.
pub const letter_bytes_max = letters_bytes / 16;
/// The side of the largest square letter kept.
pub const letter_side_max: u32 = std.math.sqrt(letter_bytes_max);
/// Letters placed farther than this from the page's corner, in pixels, are off any
/// screen when they're small enough to keep: they're traced where they're set.
pub const reach: f32 = std.math.maxInt(i16);

comptime {
    assert(letter_bytes_max * 4 <= letters_bytes);
    assert(letter_bytes_max == 256 * 256);
    assert(letter_side_max * letter_side_max == letter_bytes_max);
    assert(quarters > 0);
}

/// A letter as drawn: its glyph in its font, at a size, at a quarter-pixel place. The
/// font by its address, which the fonts keep (text_draw.zig `Fonts`) until they let go
/// of them and these with them. Only upright letters are kept, so the matrix's `a` and
/// `d`, as their bits, are the whole of its size: its `b` and `c` are nothing.
pub const Key = struct {
    font: *const anyopaque,
    glyph: u32,
    a: u32,
    d: u32,
    quarter_x: u8,
    quarter_y: u8,
};

/// Where a letter set by `matrix` is drawn: the whole pixel its origin is in, and the
/// quarter of it nearest, each way. Null when it's too far off the page to keep, or its
/// size isn't a number.
pub const Place = struct {
    x: i32,
    y: i32,
    quarter_x: u8,
    quarter_y: u8,

    pub fn of(matrix: Matrix) ?Place {
        if (!(@abs(matrix.e) < reach and @abs(matrix.f) < reach)) return null;
        // A size no number gives draws nothing anyone could keep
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
        assert(matrix.b == 0); // Upright: `a` and `d` say all of its size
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

/// A letter as kept: where its coverage lies in the kept bytes, and its size and
/// corner, as `Coverage` has them; whether it was painted since the last fill, and
/// whether the fill under way keeps it.
const Kept = struct {
    at: u32,
    width: u32,
    height: u32,
    x: i32,
    y: i32,
    painted: bool = false,
    kept_on: bool = false,
};

/// A letter painted since the last fill, as the fill finds it: where its coverage lies,
/// and its entry, which stays where it is until the fill rehashes the table.
const Painted = struct { at: u32, kept: *Kept };

/// The share of the coverage the letters a fill keeps may take: half, so each fill
/// makes room for as much again, and its work is bounded by what it frees.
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
    /// Where a letter that isn't kept is drawn before it's painted: one of a font read
    /// in a page's memory, whose address may be another font's on the next page.
    scratch: []u8,
    /// Where a fill lists the letters it keeps, sorted by where their coverage lies,
    /// one for each the table may hold.
    painted: []Painted,

    /// The memory letters take from the allocator they're made in: what's kept, the
    /// scratch, and the list a fill makes.
    pub const memory_bytes: u64 = letters_bytes + letter_bytes_max +
        @as(u64, letters_max) * @sizeOf(Painted);

    /// Letters kept in `letters_bytes`, and the scratch, taken from `alloc`, which
    /// lasts as long as they're used. The kept memory is handed out from the start as
    /// letters are kept, so only what's used becomes memory (`memory.untouched_in`).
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

    /// Room for letter `key`'s coverage, `width` by `height`, kept under it from now
    /// on, to be drawn into at once: when what's kept is full, the letters painted
    /// since the last fill are kept and the rest let go of first (`turn`), or all of
    /// them, when those left no room.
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
        if (!letters.fits(size)) letters.empty(); // What was kept on took the room
        // Room for the largest letter is left past the table, as `init` checked; bytes
        // need no alignment, so they're taken as they come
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

    /// The fill: the letters painted since the last one moved down to the start of
    /// the coverage, in the order they lie, up to `kept_on_share` of it, their marks
    /// cleared; every other let go of, and the table rehashed of what it let go.
    fn turn(letters: *Letters) void {
        assert(letters.kept.end_index >= letters.coverage_from);
        var count: u32 = 0;
        var entries = letters.map.iterator();
        // Bounded: the table's slots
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
            if (end + size > letters.coverage_from + room) break; // Past the share kept on
            // Moved down, never over a letter still to move: one of no pixels lies anywhere
            if (size > 0) assert(end <= kept.at);
            std.mem.copyForwards(u8, buffer[end..][0..size], buffer[kept.at..][0..size]);
            kept.at = end;
            kept.painted = false;
            kept.kept_on = true;
            end += size;
        }
        entries = letters.map.iterator();
        // Bounded: the table's slots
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

/// Whether letter `a`'s coverage lies before letter `b`'s, to sort a fill's letters by: two of
/// no pixels may lie at the one place.
fn lies_before(context: void, a: Painted, b: Painted) bool {
    _ = context;
    return a.at < b.at;
}

test "a letter is placed at the nearest quarter of a pixel, below the origin too" {
    const place = Place.of(.{ .a = 10, .d = 10, .e = 12.6, .f = -3.2 }).?;
    try std.testing.expectEqual(@as(i32, 12), place.x);
    try std.testing.expectEqual(@as(u8, 2), place.quarter_x); // 12.5 nearest 12.6
    try std.testing.expectEqual(@as(i32, -4), place.y);
    try std.testing.expectEqual(@as(u8, 3), place.quarter_y); // -3.25 nearest -3.2
    try std.testing.expect(Place.of(.{ .e = reach * 2 }) == null);
    try std.testing.expect(Place.of(.{ .e = std.math.nan(f32) }) == null);
}

test "a fill keeps the letters painted since the last, as they were, and lets go of the rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var letters = try Letters.init(arena.allocator());
    const font: *const anyopaque = &letters;
    const matrix: Matrix = .{ .a = 10, .d = -10 };
    const widest: u32 = letter_bytes_max; // One row as large as a letter's may be
    const place = Place.of(matrix).?;
    var glyph: u32 = 1;
    // Letters of the largest size kept fill it within so many
    const fit = (letters_bytes - letters.coverage_from) / widest;
    while (glyph <= fit) : (glyph += 1) {
        const bytes = letters.keep(place.key(font, glyph, matrix), widest, 1, 0, 0);
        @memset(bytes, @intCast(glyph));
    }
    // The third painted, the others not: the fill keeps it, moved down, as it was
    _ = letters.get(place.key(font, 3, matrix)).?;
    _ = letters.keep(place.key(font, glyph, matrix), widest, 1, 0, 0);
    try std.testing.expect(letters.get(place.key(font, 1, matrix)) == null);
    try std.testing.expect(letters.get(place.key(font, 2, matrix)) == null);
    const third = letters.get(place.key(font, 3, matrix)).?;
    try std.testing.expect(std.mem.allEqual(u8, third.bytes, 3));
    try std.testing.expect(letters.get(place.key(font, glyph, matrix)) != null);
    try std.testing.expectEqual(@as(u32, 2), letters.map.count());
    // Filled again with none painted since: all of it let go of but what fills it
    var next = glyph + 1;
    for (0..fit) |_| {
        _ = letters.keep(place.key(font, next, matrix), widest, 1, 0, 0);
        next += 1;
    }
    try std.testing.expect(letters.map.count() <= fit);
    try std.testing.expect(letters.get(place.key(font, next - 1, matrix)) != null);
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
            // Each letter's bytes are its glyph's, whatever fills moved it
            try std.testing.expect(std.mem.allEqual(u8, kept.bytes, @truncate(glyph)));
            continue;
        }
        const width = random.uintLessThan(u32, 40);
        const height = random.uintLessThan(u32, 40);
        const bytes = letters.keep(key, width, height, 0, 0);
        @memset(bytes, @truncate(glyph));
    }
}
