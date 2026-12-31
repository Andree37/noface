//! TrueType and OpenType fonts (TrueType or CFF outlines): measuring and drawing text
//! onto a page.
const std = @import("std");
const assert = std.debug.assert;
const Page = @import("page.zig").Page;
const truetype = @import("truetype.zig");
const sfnt = @import("sfnt.zig");
const glyph_cache = @import("glyph_cache.zig");
const unicode = @import("../text/unicode.zig");

/// Marks that sit over the letter before and take no room of their own.
const is_combining = unicode.is_combining;
const code_point_max = unicode.code_point_max;

const Glyph = glyph_cache.Drawn;
const Metrics = glyph_cache.Metrics;

/// A typeface at a size. Its glyphs are kept in the glyph cache (`glyph_cache.zig`),
/// under its id, which every copy of it shares: a copy draws the same glyphs.
pub const Font = struct {
    info: truetype.Info,
    scale: f32,
    ascent: i32,
    /// How far its lowest letters reach under the baseline, in pixels.
    descent: i32,
    line_height: i32,
    /// How tall its capitals stand over the baseline, in pixels: an H's height. What a
    /// label is centred by in its row, button or key (`centred_baseline`).
    cap_height: i32,
    id: u32,

    /// Whether `ttf` is a font that can set text: every table inside the file, and letters
    /// among its characters.
    pub fn usable(ttf: []const u8) bool {
        if (!tables_inside(ttf)) return false;
        assert(ttf.len >= sfnt.table_directory_size);
        const info = truetype.init(ttf) orelse return false;
        return truetype.glyph_index(&info, 'a') != 0 and truetype.glyph_index(&info, 'A') != 0;
    }

    /// A TrueType or OpenType font (or the first of a collection) whose tables all lie
    /// within `data`: the font reader's own rule (gfx/truetype.zig).
    pub const tables_inside = sfnt.tables_inside;

    pub fn init(ttf: []const u8, px: f32, line_spacing: f32) !Font {
        assert(px > 0);
        assert(line_spacing >= 1);
        const info = truetype.init(ttf) orelse return error.BadFont;
        const scale = truetype.scale_for_pixel_height(&info, px);
        assert(scale > 0);
        const vertical = truetype.vertical_metrics(&info);
        const font: Font = .{
            .info = info,
            .scale = scale,
            .ascent = @intFromFloat(@as(f32, @floatFromInt(vertical.ascent)) * scale),
            .descent = @intFromFloat(@ceil(@as(f32, @floatFromInt(-vertical.descent)) * scale)),
            .line_height = @intFromFloat(px * line_spacing),
            .cap_height = cap_height_of(&info, scale),
            .id = glyph_cache.new_font_id(),
        };
        assert(font.cap_height >= 0);
        return font;
    }

    /// The H's height over the baseline at `scale`; the A's in a font without an H, and
    /// none in one with neither (a symbol font, which sets no labels).
    fn cap_height_of(info: *const truetype.Info, scale: f32) i32 {
        assert(scale > 0);
        var glyph = truetype.glyph_index(info, 'H');
        if (glyph == 0) glyph = truetype.glyph_index(info, 'A');
        if (glyph == 0) return 0;
        const box = truetype.glyph_bitmap_box(info, scale, glyph);
        return @max(-box.y_offset, 0);
    }

    /// The baseline that centres a line's capitals in a band `height` tall from `top`:
    /// a label in its row, button or key, worked out from the font, not measured by eye.
    pub fn centred_baseline(f: *const Font, top: i32, height: i32) i32 {
        assert(height > f.cap_height);
        const baseline = top + @divTrunc(height + f.cap_height, 2);
        assert(baseline > top);
        return baseline;
    }

    /// The band a line on `baseline` takes, from its tallest letters' tops to its lowest
    /// letters' feet: what a tint behind faded text covers.
    fn line_band(f: *const Font, baseline: i32) struct { top: u32, height: u32 } {
        assert(baseline >= f.ascent);
        assert(f.descent >= 0);
        return .{ .top = @intCast(baseline - f.ascent), .height = @intCast(f.ascent + f.descent) };
    }

    /// Fades the line on `baseline`, from `x` for `width`: tints its band, so quiet text
    /// (a subtitle, a note) is lighter, and nothing over or under it is.
    pub fn fade(f: *const Font, page: Page, x: u32, baseline: i32, width: u32, shade: u8) void {
        const band = f.line_band(baseline);
        page.tint(x, band.top, width, band.height, shade);
    }

    /// The baseline that puts a line's capitals' middle at `middle`: a label beside an
    /// icon, on the icon's middle.
    pub fn centred_on(f: *const Font, middle: i32) i32 {
        assert(f.cap_height >= 0);
        const baseline = middle + @divTrunc(f.cap_height, 2);
        assert(baseline >= middle);
        return baseline;
    }

    /// Gives every font `ttf` to draw the characters it hasn't got: a book's Chinese
    /// name in a Latin font, say. Whether it opened as a font.
    pub fn use_fallback(ttf: []const u8) !bool {
        const cache = try glyph_cache.get();
        if (!tables_inside(ttf)) return false;
        assert(cache.fallback == null);
        cache.fallback = truetype.init(ttf) orelse return false;
        return true;
    }

    /// An em at its size, in pixels: what a book's lengths are counted in.
    pub fn em(f: *const Font) f32 {
        const px = @as(f32, @floatFromInt(truetype.units_per_em(&f.info))) * f.scale;
        assert(std.math.isFinite(px));
        assert(px >= 0);
        return px;
    }

    fn reference(f: *const Font) glyph_cache.FontRef {
        assert(f.id > 0);
        assert(std.math.isFinite(f.scale));
        return .{ .id = f.id, .info = &f.info, .scale = f.scale };
    }

    /// A character's glyph and advance, for measuring.
    fn metrics(f: *const Font, cache: *glyph_cache.Cache, code_point: u32) Metrics {
        assert(code_point <= code_point_max);
        const m = cache.metrics(f.reference(), code_point);
        assert(std.math.isFinite(m.advance));
        return m;
    }

    /// Kerning between two glyphs of the font's own face; a fallback glyph has none,
    /// its index being another face's.
    fn kern(f: *const Font, cache: *glyph_cache.Cache, a: Metrics, b: Metrics) f32 {
        assert(std.math.isFinite(f.scale));
        assert(f.scale > 0);
        switch (a.face) {
            .own => {},
            .fallback => return 0,
        }
        switch (b.face) {
            .own => {},
            .fallback => return 0,
        }
        const units = cache.kern(f.reference(), a.index, b.index);
        const kerned = @as(f32, @floatFromInt(units)) * f.scale;
        const no_closer = -a.advance;
        assert(no_closer <= 0);
        return @max(kerned, no_closer);
    }

    pub fn measure(f: *const Font, word: []const u8) !f32 {
        const cache = try glyph_cache.get();
        var width: f32 = 0;
        var previous: ?Metrics = null;
        var it = unicode.Characters{ .text = word };
        while (it.next()) |c| {
            const code_point = c.cp;
            if (is_combining(code_point) or unicode.is_invisible(code_point)) continue;
            const g = f.metrics(cache, code_point);
            if (previous) |p| width += f.kern(cache, p, g);
            width += g.advance;
            previous = g;
        }
        if (previous == null) assert(width == 0);
        return width;
    }

    /// Bytes of `word` that fit in `avail`, always at least one character.
    pub fn fit(f: *const Font, word: []const u8, avail: f32) !u32 {
        assert(word.len <= std.math.maxInt(u32));
        const cache = try glyph_cache.get();
        var width: f32 = 0;
        var previous: ?Metrics = null;
        var last: u32 = 0;
        var it = unicode.Characters{ .text = word };
        while (it.next()) |c| {
            const code_point = c.cp;
            if (is_combining(code_point) or unicode.is_invisible(code_point)) {
                last = it.at;
                continue;
            }
            const g = f.metrics(cache, code_point);
            if (previous) |p| width += f.kern(cache, p, g);
            width += g.advance;
            if (width > avail and last > 0) break;
            last = it.at;
            previous = g;
        }
        assert(last <= word.len);
        if (word.len > 0) assert(last > 0);
        return last;
    }

    /// Draws `word` with its first letter's pen at `x_start`, each glyph as soon as the
    /// cache hands it over, before the cache is used again.
    pub fn draw(f: *const Font, page: Page, x_start: f32, baseline: i32, word: []const u8) !void {
        assert(std.math.isFinite(x_start));
        assert(page.holds_rows());
        const cache = try glyph_cache.get();
        var x = x_start;
        var previous: ?Metrics = null;
        var it = unicode.Characters{ .text = word };
        var base_x = x;
        while (it.next()) |c| {
            const code_point = c.cp;
            assert(code_point <= code_point_max);
            if (unicode.is_invisible(code_point)) continue;
            const g = cache.drawn(f.reference(), code_point);
            if (is_combining(code_point)) {
                const in_no_font = g.index == 0;
                if (in_no_font) continue;
                const letter = if (previous) |p| p.advance else 0;
                const mark = @as(f32, @floatFromInt(g.width));
                const centred = (letter - mark) / 2;
                const mark_x: i32 = @intFromFloat(base_x + centred);
                blit(page, &g, mark_x, baseline + g.y_offset);
                continue;
            }
            const glyph: Metrics = .{ .index = g.index, .face = g.face, .advance = g.advance };
            if (previous) |p| x += f.kern(cache, p, glyph);
            blit(page, &g, @as(i32, @intFromFloat(x)) + g.x_offset, baseline + g.y_offset);
            base_x = x;
            x += g.advance;
            previous = glyph;
        }
    }
};

/// Draws a glyph's coverage onto a page, darkening what's already there. Clipped to
/// the page once, here, so the rows drawn need no test per pixel.
fn blit(p: Page, g: *const Glyph, x: i32, y: i32) void {
    const source = g.pixels orelse return;
    assert(p.holds_rows());
    assert(source.len == @as(u64, @intCast(g.width)) * @as(u64, @intCast(g.height)));
    const left: i64 = x;
    const top: i64 = y;
    const column_start = std.math.clamp(-left, 0, g.width);
    const column_end = std.math.clamp(@as(i64, p.width) - left, 0, g.width);
    const row_start = std.math.clamp(-top, 0, g.height);
    const row_end = std.math.clamp(@as(i64, p.height) - top, 0, g.height);
    if (column_start >= column_end) return;
    if (row_start >= row_end) return;
    assert(left + column_start >= 0);
    assert(left + column_end <= p.width);
    assert(top + row_start >= 0);
    assert(top + row_end <= p.height);
    const glyph_width: u32 = @intCast(g.width);
    const target_first: u32 = @intCast((top + row_start) * p.stride + left + column_start);
    const source_first: u32 = @intCast(row_start * glyph_width + column_start);
    blit_rows(&.{
        .target = p.buf[target_first..],
        .target_stride = p.stride,
        .source = source[source_first..],
        .source_stride = glyph_width,
        .rows = @intCast(row_end - row_start),
        .columns = @intCast(column_end - column_start),
    });
}

/// A block of a glyph's coverage and where on a page it goes, `rows` rows of `columns`
/// pixels.
const BlitRows = struct {
    target: []u8,
    target_stride: u32,
    source: []const u8,
    source_stride: u32,
    rows: u32,
    columns: u32,
};

/// How many rows ahead of the one drawn a glyph's page rows are asked of memory, each in a
/// cache line of its own: the fastest of 2, 4 and 8, measured on a Paperwhite 12.
const rows_ahead = 4;

/// The hot loop of `blit`: each row darkened whole, its bounds checked once a row,
/// not once a pixel.
fn blit_rows(b: *const BlitRows) void {
    assert(b.rows > 0);
    assert(b.columns > 0);
    assert(b.columns <= b.target_stride);
    assert(b.columns <= b.source_stride);
    assert(@as(u64, b.rows - 1) * b.target_stride + b.columns <= b.target.len);
    assert(@as(u64, b.rows - 1) * b.source_stride + b.columns <= b.source.len);
    const ahead_at = rows_ahead * b.target_stride;
    for (0..@min(rows_ahead, b.rows)) |row| {
        prefetch_row(b.target, @intCast(row * b.target_stride));
    }
    var target_at: u32 = 0;
    var source_at: u32 = 0;
    for (0..b.rows) |row| {
        if (row + rows_ahead < b.rows) prefetch_row(b.target, target_at + ahead_at);
        const target = b.target[target_at..][0..b.columns];
        const source = b.source[source_at..][0..b.columns];
        for (target, source) |*pixel, coverage| pixel.* = @min(pixel.*, 255 - coverage);
        target_at += b.target_stride;
        source_at += b.source_stride;
    }
}

/// Asks for the page's row at `at` to be brought into the cache, to be drawn into soon.
/// Only a hint: the drawing reads and writes it the same either way.
fn prefetch_row(target: []u8, at: u32) void {
    assert(at < target.len);
    @prefetch(target[at..].ptr, .{ .rw = .write, .locality = 3, .cache = .data });
}

test "a glyph drawn across any edge of the page is clipped there, pixel for pixel" {
    var coverage: [7 * 5]u8 = undefined;
    for (&coverage, 0..) |*pixel, index| pixel.* = @intCast(index * 7 % 256);
    const g = Glyph{
        .index = 1,
        .face = .own,
        .advance = 7,
        .width = 7,
        .height = 5,
        .x_offset = 0,
        .y_offset = 0,
        .pixels = &coverage,
    };
    var drawn: [12 * 9]u8 = undefined;
    var expected: [12 * 9]u8 = undefined;
    const columns = 10;
    const columns_in_memory = 12;
    const page = Page{
        .buf = &drawn,
        .width = columns,
        .height = 9,
        .stride = columns_in_memory,
    };
    const places = [_][2]i32{
        .{ 2, 2 },   .{ -3, 1 },  .{ 6, 1 },  .{ 2, -2 },                   .{ 2, 7 },
        .{ -6, -4 }, .{ 9, 8 },   .{ -7, 0 }, .{ 10, 0 },                   .{ 0, 9 },
        .{ 0, -5 },  .{ -3, -3 }, .{ 5, 6 },  .{ std.math.minInt(i32), 0 },
    };
    for (places) |place| {
        for (&drawn, &expected, 0..) |*a, *b, index| {
            a.* = @intCast(255 - index % 200);
            b.* = a.*;
        }
        blit(page, &g, place[0], place[1]);
        for (0..5) |row| for (0..7) |column| {
            const x = @as(i64, place[0]) + @as(i64, @intCast(column));
            const y = @as(i64, place[1]) + @as(i64, @intCast(row));
            if (x < 0 or y < 0 or x >= page.width or y >= page.height) continue;
            const at: u32 = @intCast(y * page.stride + x);
            expected[at] = @min(expected[at], 255 - coverage[row * 7 + column]);
        };
        try std.testing.expectEqualSlices(u8, &expected, &drawn);
    }
}

test "files that aren't fonts are turned down before they're read" {
    try std.testing.expect(!Font.tables_inside(""));
    const html = "<!doctype html><html><head><title>font</title></head>";
    try std.testing.expect(!Font.tables_inside(html));
    var zeros: [4096]u8 = @splat(0);
    try std.testing.expect(!Font.tables_inside(&zeros));
    const go = @embedFile("../testdata/fonts/Go-Regular.ttf");
    try std.testing.expect(Font.tables_inside(go));
    try std.testing.expect(!Font.tables_inside(go[0 .. go.len / 2]));
}

test "a font with no height is turned down, not scaled by infinity or flipped" {
    const go = @embedFile("../testdata/fonts/Go-Regular.ttf");
    for ([_]i16{ 0, 1 }) |above| {
        var flat: [go.len]u8 = go.*;
        const hhea = sfnt.table_at(&flat, 0, "hhea").?.offset;
        const ascent_at = hhea + 4;
        const descent_at = ascent_at + 2;
        const ascent = std.mem.readInt(i16, flat[ascent_at..][0..2], .big);
        std.mem.writeInt(i16, flat[descent_at..][0..2], ascent + above, .big);
        try std.testing.expectError(error.BadFont, Font.init(&flat, 30, 1.2));
        try std.testing.expect(!Font.usable(&flat));
    }
}

test "a glyph whose box lies past any page draws nothing, at the pen, never overflowing" {
    const go = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const info = truetype.init(go).?;
    const scale_of_billions_of_pixels = 1e7;
    var font: Font = .{
        .info = info,
        .scale = scale_of_billions_of_pixels,
        .ascent = 0,
        .descent = 0,
        .line_height = 1,
        .cap_height = 0,
        .id = glyph_cache.new_font_id(),
    };
    var pixels: [16 * 16]u8 = @splat(255);
    const page = Page{ .buf = &pixels, .width = 16, .height = 16, .stride = 16 };
    for ([_][]const u8{ "W", "g", "j" }) |letter| {
        try font.draw(page, -1, -1, letter);
        const glyph = truetype.glyph_index(&info, letter[0]);
        const box = truetype.glyph_bitmap_box(&info, font.scale, glyph);
        try std.testing.expectEqual(@as(i32, 0), box.width);
        try std.testing.expectEqual(@as(i32, 0), box.x_offset);
        try std.testing.expectEqual(@as(i32, 0), box.y_offset);
    }
    for (pixels) |pixel| try std.testing.expectEqual(@as(u8, 255), pixel);
}

test "a character a font hasn't got comes from the fallback, as tall as the font's own" {
    const go = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const font_of_a_few_letters = @embedFile("../testdata/fonts/GoKernGpos.ttf");
    const few = font_of_a_few_letters;
    var font = try Font.init(few, 40, 1.2);
    var whole = try Font.init(go, 40, 1.2);
    try std.testing.expectEqual(@as(u32, 0), truetype.glyph_index(&font.info, 'z'));
    const missing = try font.measure("z");
    const cache = try glyph_cache.get();
    try std.testing.expect(try Font.use_fallback(go));
    defer cache.fallback = null;
    var with_fallback = try Font.init(few, 40, 1.2);
    const fallen_back = try with_fallback.measure("z");
    try std.testing.expect(fallen_back != missing);
    const both_are_go_at_one_height = try whole.measure("z");
    try std.testing.expectApproxEqAbs(both_are_go_at_one_height, fallen_back, 0.01);
}

test "a fallback that isn't a font is turned down, and the one given kept" {
    const cache = try glyph_cache.get();
    const go = @embedFile("../testdata/fonts/Go-Regular.ttf");
    try std.testing.expect(try Font.use_fallback(go));
    defer cache.fallback = null;
    try std.testing.expect(!try Font.use_fallback("not a font"));
    try std.testing.expect(cache.fallback != null);
}

test "words fit by whole characters, at least one" {
    const go = @embedFile("../testdata/fonts/Go-Regular.ttf");
    var font = try Font.init(go, 40, 1.2);
    try std.testing.expectEqual(@as(u32, 1), try font.fit("wide", 0));
    try std.testing.expectEqual(@as(u32, 4), try font.fit("wide", 10_000));
    try std.testing.expectEqual(@as(u32, 0), try font.fit("", 10));
    try std.testing.expectEqual(@as(f32, 0), try font.measure(""));
}

/// A hash of every glyph's metrics, then of every glyph's bitmap at each size, so a
/// test can hold the whole font to what it drew when the digest was taken.
fn test_font_digest(info: *const truetype.Info, sizes: []const f32) !u64 {
    assert(sizes.len > 0);
    assert(info.glyph_count > 0);
    var hasher = std.hash.Wyhash.init(0);
    for (0..info.glyph_count) |glyph| {
        const metrics = truetype.horizontal_metrics(info, @intCast(glyph));
        const advance_as_stb_has_it: i32 = metrics.advance;
        hasher.update(std.mem.asBytes(&advance_as_stb_has_it));
        hasher.update(std.mem.asBytes(&metrics.left_side_bearing));
    }
    for (sizes) |px| {
        const scale = truetype.scale_for_pixel_height(info, px);
        for (0..info.glyph_count) |glyph| {
            const allocator = std.testing.allocator;
            const bitmap = try truetype.glyph_bitmap(info, allocator, scale, @intCast(glyph));
            defer if (bitmap.pixels) |pixels| allocator.free(pixels);
            const box = [_]i32{ bitmap.width, bitmap.height, bitmap.x_offset, bitmap.y_offset };
            for (box) |value| hasher.update(std.mem.asBytes(&value));
            if (bitmap.pixels) |pixels| hasher.update(pixels);
        }
    }
    return hasher.final();
}

test "fonts draw the glyphs they drew: their metrics and bitmaps, as digests" {
    const cases = .{
        .{ "Go-Regular.ttf", 712, 0xe96004bf017ce9ab },
        .{ "Go-Bold.ttf", 712, 0x3387c7c6357f6ec1 },
        .{ "GoKernGpos.ttf", 13, 0xbb3d55b92a425f12 },
        .{ "GoKernTable.ttf", 13, 0xbb3d55b92a425f12 },
        .{ "GoCubic.otf", 13, 0xa10e08d877b17d32 },
    };
    inline for (cases) |case| {
        const info = truetype.init(@embedFile("../testdata/fonts/" ++ case[0])).?;
        try std.testing.expectEqual(@as(u32, case[1]), info.glyph_count);
        const digest = try test_font_digest(&info, &.{ 26, 46, 80.5 });
        try std.testing.expectEqual(@as(u64, case[2]), digest);
    }
}

test "kerning comes from GPOS pairs and classes, or from the kern table" {
    const gpos = truetype.init(@embedFile("../testdata/fonts/GoKernGpos.ttf")).?;
    const table = truetype.init(@embedFile("../testdata/fonts/GoKernTable.ttf")).?;
    const cubic = truetype.init(@embedFile("../testdata/fonts/GoCubic.otf")).?;
    const fonts = [_]*const truetype.Info{ &gpos, &table, &cubic };
    for (fonts) |info| {
        const a = truetype.glyph_index(info, 'A');
        const v = truetype.glyph_index(info, 'V');
        try std.testing.expectEqual(@as(i32, -120), truetype.kern_advance(info, a, v));
        try std.testing.expectEqual(@as(i32, 0), truetype.kern_advance(info, v, a));
    }
    for ([_]*const truetype.Info{ &gpos, &cubic }) |info| {
        const w = truetype.glyph_index(info, 'W');
        const e = truetype.glyph_index(info, 'e');
        try std.testing.expectEqual(@as(i32, -45), truetype.kern_advance(info, w, e));
    }
    const o = truetype.glyph_index(&table, 'o');
    const v = truetype.glyph_index(&table, 'V');
    try std.testing.expectEqual(@as(i32, -40), truetype.kern_advance(&table, v, o));
}

test "damaged fonts draw blank or wrong glyphs, never crash" {
    const fonts = [_][]const u8{
        @embedFile("../testdata/fonts/GoKernGpos.ttf"),
        @embedFile("../testdata/fonts/GoCubic.otf"),
    };
    var prng = std.Random.DefaultPrng.init(0xf0e7);
    const random = prng.random();
    var buffer: [16 << 10]u8 = undefined;
    for (fonts) |font| {
        for (0..300) |round| {
            const damaged = buffer[0..font.len];
            @memcpy(damaged, font);
            const cut = random.uintLessThan(u32, @intCast(font.len));
            const cut_short = round % 3 == 0;
            const length = if (cut_short) cut else font.len;
            for (0..1 + random.uintLessThan(u32, 8)) |_| {
                damaged[random.uintLessThan(u32, @intCast(font.len))] = random.int(u8);
            }
            const info = truetype.init(damaged[0..length]) orelse continue;
            try test_draw_everything(&info);
        }
    }
}

fn test_draw_everything(info: *const truetype.Info) !void {
    assert(info.data.len > 0);
    assert(info.index_map != 0);
    const allocator = std.testing.allocator;

    for ([_]u32{ 'A', 'V', 'a', 'o', 'y', 0xf6, 0x1f600 }) |code_point| {
        const glyph = truetype.glyph_index(info, code_point);
        _ = truetype.horizontal_metrics(info, glyph);
        _ = truetype.kern_advance(info, glyph, truetype.glyph_index(info, 'V'));
        const scale = truetype.scale_for_pixel_height(info, 40);
        const bitmap = try truetype.glyph_bitmap(info, allocator, scale, glyph);
        if (bitmap.pixels) |pixels| allocator.free(pixels);
    }
}

test "a label's capitals are centred in their band, an H standing as tall as the font says" {
    const go = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const font = try Font.init(go, 40, 1);
    try std.testing.expect(font.cap_height * 2 > 40);
    try std.testing.expect(font.cap_height < font.ascent);
    const baseline = font.centred_baseline(100, 112);
    const over = baseline - font.cap_height - 100;
    const under = 100 + 112 - baseline;
    const rounded_to_a_pixel = @abs(over - under) <= 1;
    try std.testing.expect(rounded_to_a_pixel);
}

test "a word with a byte that isn't text keeps its width, and only fits where it fits" {
    const go = @embedFile("../testdata/fonts/Go-Regular.ttf");
    var font = try Font.init(go, 40, 1.2);
    const e_acute_in_latin1 = "\xe9";
    const latin1 = "caf" ++ e_acute_in_latin1 ++ " au lait";
    try std.testing.expect(try font.measure(latin1) > try font.measure("caf au lait"));
    const too_narrow = try font.measure("caf");
    try std.testing.expect(try font.fit(latin1, too_narrow) < latin1.len);
}
