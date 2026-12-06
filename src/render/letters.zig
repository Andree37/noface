//! A PDF's letters as drawn once: each glyph's coverage at a size and a quarter-pixel
//! place, kept from page to page and painted again wherever the same letter is set.
//! A page sets a few hundred letters a thousand and more times, and a book the same
//! ones on every page; tracing and filling each outline every time was most of a
//! page's drawing. The coverage is kept as the raster gives it, and inked through a
//! table of text's contrast made once (painter.zig `TextSink`), so it paints to the bit
//! as the glyph traced would; kept already inked, each byte would be rounded twice.
//! The clip, the alpha and the fill colour apply each time it's painted.
const std = @import("std");
const assert = std.debug.assert;
const raster = @import("raster.zig");
const memory = @import("../base/memory.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;

/// The memory letters are kept in, their table and their coverage together. A 219-page
/// book's text drawn and measured at the device's size filled it 14 times over the
/// whole book, each time emptied whole and drawn again, 89 letters in 100 painted from
/// what was kept; twice as much filled it 5 times, and drew pages no faster on the
/// device.
pub const letters_bytes: u32 = 1 << 20;
/// Places a letter is drawn at within a pixel, each way: set nearest the quarter pixel
/// it's placed at, an eighth of a pixel off at most, which no eye sees at the device's
/// resolution. Eighths kept a letter's edges closer to where it's set but were drawn
/// so rarely again that they saved next to nothing; whole pixels moved letters visibly.
pub const quarters = 4;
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
/// A byte of coverage when the pixel is covered whole.
pub const coverage_full = std.math.maxInt(u8);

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
/// corner, as `Coverage` has them.
const Kept = struct {
    at: u32,
    width: u32,
    height: u32,
    x: i32,
    y: i32,
};

/// The letters drawn, kept in memory of their own until it fills, then let go of whole.
pub const Letters = struct {
    /// The table, made once at its full size, then the coverage kept, up to
    /// `letters_bytes`.
    kept: std.heap.FixedBufferAllocator,
    map: std.AutoHashMapUnmanaged(Key, Kept),
    /// Where the coverage starts in `kept`, past the table.
    coverage_from: u32,
    /// Where a letter is drawn before it's kept, so only one drawn whole is, and before
    /// it's painted when it isn't kept: one of a font read in a page's memory, whose
    /// address may be another font's on the next page.
    scratch: []u8,

    /// Letters kept in `letters_bytes`, and the scratch, taken from `alloc`, which
    /// lasts as long as they're used. The kept memory is handed out from the start as
    /// letters are kept, so only what's used becomes memory (`memory.untouched_in`).
    pub fn init(alloc: std.mem.Allocator) error{OutOfMemory}!Letters {
        var letters: Letters = .{
            .kept = .init(try memory.untouched_in(alloc, u8, letters_bytes)),
            .map = .empty,
            .coverage_from = 0,
            .scratch = try alloc.alloc(u8, letter_bytes_max),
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

    /// The letter `key` names, when it's kept.
    pub fn get(letters: *const Letters, key: Key) ?Coverage {
        const found = letters.map.get(key) orelse return null;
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
    /// on, to be drawn into at once: when what's kept is full, all of it is let go of
    /// first.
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
        const room = letters_bytes - letters.kept.end_index;
        if (letters.map.count() == letters_max or room < size) letters.empty();
        // Room for the largest letter is left past the table, as `init` checked; bytes
        // need no alignment, so they're taken as they come
        const at: u32 = @intCast(letters.kept.end_index);
        letters.kept.end_index += size;
        assert(letters.kept.end_index <= letters_bytes);
        const bytes = letters.kept.buffer[at..][0..size];
        const kept_letter: Kept = .{ .at = at, .width = width, .height = height, .x = x, .y = y };
        letters.map.putAssumeCapacityNoClobber(key, kept_letter);
        return bytes;
    }
};

/// Writes a letter's coverage as the raster gives it, a byte a pixel, into a bitmap
/// cleared before it.
pub const Capture = struct {
    bytes: []u8,
    width: u32,

    pub fn run(capture: *Capture, x0: u32, x1: u32, y: u32, coverage: f32) void {
        assert(x0 < x1);
        assert(coverage <= 1);
        // Past the letter's right edge only a sum's rounding is left: it covers nothing
        const end = @min(x1, capture.width);
        if (x0 >= end) return;
        const byte: u8 = @intCast(raster.round_whole(coverage * coverage_full));
        @memset(capture.bytes[y * capture.width ..][x0..end], byte);
    }
};

test "a letter is placed at the nearest quarter of a pixel, below the origin too" {
    const place = Place.of(.{ .a = 10, .d = 10, .e = 12.6, .f = -3.2 }).?;
    try std.testing.expectEqual(@as(i32, 12), place.x);
    try std.testing.expectEqual(@as(u8, 2), place.quarter_x); // 12.5 nearest 12.6
    try std.testing.expectEqual(@as(i32, -4), place.y);
    try std.testing.expectEqual(@as(u8, 3), place.quarter_y); // -3.25 nearest -3.2
    try std.testing.expect(Place.of(.{ .e = reach * 2 }) == null);
    try std.testing.expect(Place.of(.{ .e = std.math.nan(f32) }) == null);
}

test "letters are kept until full, then let go of whole" {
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
    const first = letters.get(place.key(font, 1, matrix)).?;
    try std.testing.expectEqual(@as(u8, 1), first.bytes[0]);
    _ = letters.keep(place.key(font, glyph, matrix), widest, 1, 0, 0);
    try std.testing.expect(letters.get(place.key(font, 1, matrix)) == null); // Let go of whole
    try std.testing.expect(letters.get(place.key(font, glyph, matrix)) != null);
}
