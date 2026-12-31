//! A page's text drawn (ISO 32000-1, 9.4 and 9.6): each font read once and kept, and each
//! glyph's outline painted where the text state places it (pdf/text_state.zig), filled,
//! stroked and gathered for the clip as its rendering mode asks (9.3.6). A Type 3 glyph is
//! drawn by its description, which the walk runs (9.6.5).
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_object = @import("../pdf/object.zig");
const text_font = @import("../pdf/text_font.zig");
const text_state = @import("../pdf/text_state.zig");
const walk = @import("../pdf/walk.zig");
const Vertex = @import("../gfx/outline.zig").Vertex;
const glyphs = @import("glyphs.zig");
const stand_in_faces = @import("stand_in.zig");
const painter_mod = @import("painter.zig");
const path_mod = @import("path.zig");
const raster = @import("../gfx/raster.zig");
const truetype = @import("../gfx/truetype.zig");
const workspace = @import("../gfx/workspace.zig");
const Budget = @import("../gfx/work_budget.zig").Budget;
const letters_mod = @import("letters.zig");
const page_work = @import("page_work.zig");
const memory = @import("../base/memory.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Matrix = @import("../pdf/matrix.zig").Matrix;
const Painter = painter_mod.Painter;

/// The memory a document's fonts are kept in while it's open, their programs and the outlines
/// drawn: about twice what a 219-page book set in 36 fonts takes.
pub const kept_bytes: u32 = 2 << 20;
/// The most fonts kept at once: their table is made once, at its full size, in the
/// kept memory. A page setting more keeps the rest in its own memory, read once.
const kept_fonts_max = 256;

/// A font as both its text and its glyphs.
pub const Font = struct {
    text: text_font.Font,
    program: glyphs.Program,
    /// The outlines drawn so far, by glyph, each as first read.
    outlines: std.AutoHashMapUnmanaged(u32, []const Vertex),
    /// The glyphs its program has, read once: past them, none is drawn.
    glyph_count: u32,
    lifetime: Lifetime,

    /// Font `text` and `program` in `alloc`, no outline read yet.
    fn made(
        alloc: std.mem.Allocator,
        text: text_font.Font,
        program: glyphs.Program,
        lifetime: Lifetime,
    ) error{OutOfMemory}!*Font {
        const font = try alloc.create(Font);
        font.* = .{
            .text = text,
            .program = program,
            .outlines = .empty,
            .glyph_count = program.glyph_count(),
            .lifetime = lifetime,
        };
        assert(font.outlines.count() == 0);
        return font;
    }
};

/// How long a font lasts: kept with the document's fonts, its outlines and letters too, or
/// as long as the page it's read for.
const Lifetime = enum { kept, page };

/// The fonts a document's pages are drawn in, by its object numbers, each read once and kept
/// with its glyphs' outlines and its letters, from page to page, outside any page's memory.
pub const Fonts = struct {
    /// Fonts read in a page's memory and copied here, up to `kept_bytes`.
    kept: std.heap.FixedBufferAllocator,
    /// Each font kept by its object's number, the table in `kept` for good.
    map: std.AutoHashMapUnmanaged(u32, *Font),
    /// Where the fonts start in `kept`, past their table.
    fonts_from: u32,
    /// The faces drawn for fonts with no program noface draws (stand_in.zig): null for none,
    /// those fonts not drawn at all.
    stand_in: ?stand_in_faces.Faces,
    /// The letters drawn in the fonts kept, by the fonts' addresses, so let go of with them.
    letters: letters_mod.Letters,
    /// The kept memory ran out, or the table filled: all is let go of before the next page.
    full: bool = false,
    /// Whether any font read since these were made was drawn in a stand-in face: pages
    /// measured with them then depend on which face that is (reader/fixed_store.zig).
    stand_in_drawn: bool = false,

    /// Fonts kept in memory from `alloc`, which lasts as long as they're used, and is touched
    /// only as fonts are kept (`memory.untouched_in`).
    pub fn init(
        alloc: std.mem.Allocator,
        stand_in: ?stand_in_faces.Faces,
    ) error{OutOfMemory}!Fonts {
        const kept_memory = try memory.untouched_in(alloc, u8, kept_bytes);
        return init_in(kept_memory, try .init(alloc), stand_in);
    }

    /// Fonts kept in `kept_memory`, which must hold their table, and their letters in
    /// `letters`.
    pub fn init_in(
        kept_memory: []u8,
        letters: letters_mod.Letters,
        stand_in: ?stand_in_faces.Faces,
    ) error{OutOfMemory}!Fonts {
        assert(kept_memory.len <= kept_bytes);
        var fonts: Fonts = .{
            .kept = .init(kept_memory),
            .map = .empty,
            .fonts_from = 0,
            .stand_in = stand_in,
            .letters = letters,
        };
        try fonts.map.ensureTotalCapacity(fonts.kept.allocator(), kept_fonts_max);
        fonts.fonts_from = @intCast(fonts.kept.end_index);
        assert(fonts.map.count() == 0);
        assert(fonts.fonts_from <= kept_memory.len);
        return fonts;
    }

    /// Before each page: when the last filled what's kept, all of it is let go of.
    pub fn start_page(fonts: *Fonts) void {
        assert(fonts.kept.end_index >= fonts.fonts_from);
        if (!fonts.full) return;
        fonts.map.clearRetainingCapacity();
        fonts.kept.end_index = fonts.fonts_from;
        fonts.letters.empty();
        fonts.full = false;
        assert(fonts.map.count() == 0);
    }

    /// What's kept, in bytes: the table and the fonts read since last let go of.
    pub fn used(fonts: *const Fonts) u64 {
        assert(fonts.kept.end_index <= kept_bytes);
        return fonts.kept.end_index;
    }

    /// The font `named` gives, as a page's resources name it (pdf/walk.zig): kept, or read in
    /// `work`, the page's memory. One with no number, or no room, lasts the page.
    pub fn get(
        fonts: *Fonts,
        doc: *Document,
        work: std.mem.Allocator,
        named: Object,
    ) pdf_document.Error!?*Font {
        assert(fonts.kept.end_index >= fonts.fonts_from);
        if (named == .ref) {
            if (fonts.map.get(named.ref.num)) |kept_font| return kept_font;
        }
        const dict = try doc.dict_of(named) orelse return null;
        const text = try text_font.Font.of(doc, work, dict);
        const available = if (fonts.stand_in) |*faces| faces else null;
        const program = try glyphs.Program.of(doc, work, dict, &text, available);
        if (program.outlines == .stand_in) fonts.stand_in_drawn = true;
        if (named == .ref) {
            if (fonts.keep(named.ref.num, text, program)) |kept_font| return kept_font;
        }
        const page_font = try Font.made(work, text, program, .page);
        return page_font;
    }

    /// The font `text` and `program` read copied into the kept memory under `num`; null
    /// when there's no room or the table is full, which lets all go before the next page.
    fn keep(fonts: *Fonts, num: u32, text: text_font.Font, program: glyphs.Program) ?*Font {
        assert(!fonts.map.contains(num));
        if (fonts.full) return null;
        if (fonts.map.count() == kept_fonts_max) {
            fonts.full = true;
            return null;
        }
        const kept = fonts.kept.allocator();
        const copy_text = text.copy(kept) catch return fonts.filled();
        const copy_program = program.copy(kept) catch return fonts.filled();
        const kept_font = Font.made(kept, copy_text, copy_program, .kept) catch
            return fonts.filled();
        fonts.map.putAssumeCapacityNoClobber(num, kept_font);
        assert(fonts.map.count() <= kept_fonts_max);
        return kept_font;
    }

    /// The kept memory ran out: no more kept until all is let go of before the next
    /// page.
    fn filled(fonts: *Fonts) ?*Font {
        fonts.full = true;
        return null;
    }

    /// Glyph `glyph`'s outline in `font`, read in the page's memory `work` the first time and
    /// kept with the font: nothing for one of more than `painter_mod.outline_points_max` points.
    fn outline(
        fonts: *Fonts,
        font: *Font,
        work: std.mem.Allocator,
        glyph: u32,
    ) error{OutOfMemory}![]const Vertex {
        if (glyph >= font.glyph_count) return &.{};
        if (font.outlines.get(glyph)) |known| return known;
        const read = try font.program.outline(work, glyph, painter_mod.outline_points_max);
        assert(read.len <= painter_mod.outline_points_max);
        switch (font.lifetime) {
            .page => try font.outlines.put(work, glyph, read),
            .kept => {
                if (fonts.full) return read;
                const kept = fonts.kept.allocator();
                const copied = kept.dupe(Vertex, read) catch return fonts.outline_unkept(read);
                font.outlines.put(kept, glyph, copied) catch return fonts.outline_unkept(read);
                assert(copied.len == read.len);
                return copied;
            },
        }
        return read;
    }

    /// The kept memory ran out keeping an outline: `read` drawn as it is, and read again until
    /// all is let go of before the next page.
    fn outline_unkept(fonts: *Fonts, read: []const Vertex) []const Vertex {
        fonts.full = true;
        return read;
    }
};

/// What a glyph is set with: its font, the text's rendering mode, the transformation to the
/// device, and the graphics state it's painted in.
pub const Setting = struct {
    font: *Font,
    mode: u8,
    ctm: Matrix,
    paint: *const painter_mod.Paint,
};

/// What a text rendering mode (9.3.6, table 106) does with a glyph: fills it, strokes
/// it, both or neither, and adds it to the clip, as the modes from 4 do.
const Uses = struct {
    fills: bool,
    strokes: bool,
    clips: bool,

    fn of(mode: u8) Uses {
        assert(mode <= text_state.mode_invisible_clip);
        const drawn = mode % text_state.mode_clip_from;
        const uses: Uses = .{
            .fills = drawn == text_state.mode_fill or drawn == text_state.mode_fill_stroke,
            .strokes = drawn == text_state.mode_stroke or drawn == text_state.mode_fill_stroke,
            .clips = mode >= text_state.mode_clip_from,
        };
        if (drawn == text_state.mode_invisible) assert(!uses.fills);
        if (drawn == text_state.mode_invisible) assert(!uses.strokes);
        return uses;
    }
};

/// Draws glyph `placed` as `set` says: from its letter when it's upright and not stroked, or
/// traced where it's set. A Type 3 glyph is handed back for the walk to run in any mode.
pub fn draw(
    painter: *Painter,
    fonts: *Fonts,
    set: Setting,
    placed: text_state.Placed,
) pdf_document.Error!?walk.GlyphDescription {
    const font = set.font;
    switch (font.program.outlines) {
        .procs => |*procs| {
            const glyph = font.program.glyph(placed.glyph, &font.text) orelse return null;
            return described(painter, procs, glyph);
        },
        .sfnt, .cff, .type1, .stand_in, .none => {},
    }
    const uses: Uses = .of(set.mode);
    const invisible = !uses.fills and !uses.strokes and !uses.clips;
    if (invisible) return null;
    if (uses.clips) try painter.text_clip_begin();
    if (painter.budget.left == 0) return null;
    const glyph = font.program.glyph(placed.glyph, &font.text) orelse return null;
    const matrix = font.program.glyph_matrix(glyph).then(placed.through(set.ctm).trm);
    const upright = matrix.b == 0 and matrix.c == 0;
    if (upright and !uses.strokes) {
        if (try letter(painter, fonts, set, glyph, matrix)) return null;
    }
    const outline = try fonts.outline(font, painter.work, glyph);
    if (outline.len == 0) return null;
    var dashes: [path_mod.dash_max]f32 = undefined;
    const stroke = painter_mod.stroke_of(set.paint, set.ctm, &dashes);
    const reach = if (uses.strokes) stroke_reach(stroke) else 0;
    if (!painter.reaches(widened(box_of(outline, matrix), reach))) return null;
    trace(painter.glyph_path, painter.budget, outline, matrix);
    if (uses.fills) painter.paint_glyph(set.paint);
    if (uses.strokes) painter.stroke(painter.glyph_path, stroke, set.paint);
    if (uses.clips) painter.clip_glyph();
    painter.glyph_path.clear();
    return null;
}

/// Type 3 glyph `glyph` of `procs`: its description, which the walk runs; null when the page's
/// time is spent, or the font has no such glyph.
fn described(
    painter: *const Painter,
    procs: *const glyphs.Procs,
    glyph: u32,
) ?walk.GlyphDescription {
    assert(glyph <= procs.char_procs.entries.len);
    assert(painter.budget.left <= page_work.page_work_max);
    if (painter.budget.left == 0) return null;
    return procs.description(glyph);
}

/// Glyph `glyph` set by `matrix` painted from its letter, drawn the first time it's set at its
/// size and quarter-pixel place. False for one no letter is made of: too large, or too far off.
fn letter(
    painter: *Painter,
    fonts: *Fonts,
    set: Setting,
    glyph: u32,
    matrix: Matrix,
) error{OutOfMemory}!bool {
    assert(matrix.b == 0);
    assert(matrix.c == 0);
    const place = letters_mod.Place.of(matrix) orelse return false;
    const letters = &fonts.letters;
    const font = set.font;
    const key = place.key(font, glyph, matrix);
    if (font.lifetime == .kept) {
        if (letters.get(key)) |kept| {
            put_letter(painter, set, kept, place);
            return true;
        }
    }
    const outline = try fonts.outline(font, painter.work, glyph);
    const snapped = place.snapped(matrix);
    const box = box_of(outline, snapped);
    const width: u32 = @intCast(box[2] - box[0]);
    const height: u32 = @intCast(box[3] - box[1]);
    const shape_raster = painter.raster;
    if (@as(u64, width) * height > letters_mod.letter_bytes_max) return false;
    const fits_raster = width <= shape_raster.width and height <= shape_raster.height;
    if (!fits_raster) return false;
    const to_corner: Matrix = .{
        .e = -@as(f32, @floatFromInt(box[0])),
        .f = -@as(f32, @floatFromInt(box[1])),
    };
    trace(painter.glyph_path, painter.budget, outline, snapped.then(to_corner));
    const made = painter.letter_made();
    painter.glyph_path.clear();
    const shape = switch (made) {
        .made => |shape| shape,
        .spent => return true,
        .too_many => return false,
    };
    const size = width * height;
    if (!painter.budget.spend(size * raster.AreaWork.stored.whole)) return true;
    const bytes = switch (font.lifetime) {
        .kept => letters.keep(key, width, height, box[0], box[1]),
        .page => letters.scratch[0..size],
    };
    @memset(bytes, 0);
    var capture: raster.Capture = .{ .bytes = bytes, .width = width };
    shape_raster.draw(shape, .nonzero, .stored, &capture);
    assert(shape.over == null);
    const coverage: letters_mod.Coverage = .{
        .bytes = bytes,
        .width = width,
        .height = height,
        .x = box[0],
        .y = box[1],
    };
    put_letter(painter, set, coverage, place);
    return true;
}

/// A letter's coverage put where `place` sets it, painted and added to text's clip as its
/// mode asks, each charged for each of its pixels: nothing past the page's budget.
fn put_letter(
    painter: *Painter,
    set: Setting,
    coverage: letters_mod.Coverage,
    place: letters_mod.Place,
) void {
    assert(coverage.bytes.len == coverage.width * coverage.height);
    const uses: Uses = .of(set.mode);
    assert(uses.fills or uses.clips);
    const x = place.x + coverage.x;
    const y = place.y + coverage.y;
    const filling = if (uses.fills) painter.letter_work(set.paint) else 0;
    const clipping = if (uses.clips) raster.AreaWork.stored.whole else 0;
    const putting = coverage.bytes.len * (@as(u64, filling) + clipping);
    if (!painter.budget.spend(putting)) return;
    if (uses.fills) painter.paint_letter(set.paint, coverage, x, y);
    if (uses.clips) painter.clip_letter(coverage, x, y);
}

/// The whole pixels `outline` through `matrix` may touch, its control points' too, as the least
/// and one past the most x and y, held within twice `letters_mod.reach`, beyond any page.
fn box_of(outline: []const Vertex, matrix: Matrix) [4]i32 {
    if (outline.len == 0) return @splat(0);
    const inf = std.math.inf(f32);
    var box = [4]f32{ inf, inf, -inf, -inf };
    for (outline) |vertex| {
        const points = [_]raster.Point{
            at(matrix, vertex.x, vertex.y),
            at(matrix, vertex.cx, vertex.cy),
            at(matrix, vertex.cx1, vertex.cy1),
        };
        const used: u32 = switch (vertex.kind) {
            .move, .line => 1,
            .curve => 2,
            .cubic => 3,
        };
        for (points[0..used]) |point| {
            box = .{
                raster.least(box[0], point.x), raster.least(box[1], point.y),
                raster.most(box[2], point.x),  raster.most(box[3], point.y),
            };
        }
    }
    const limit = letters_mod.reach * 2;
    var whole = [4]i32{
        floor_within(box[0], limit),
        floor_within(box[1], limit),
        -floor_within(-box[2], limit),
        -floor_within(-box[3], limit),
    };
    whole[2] = @max(whole[2], whole[0]);
    whole[3] = @max(whole[3], whole[1]);
    assert(whole[0] <= whole[2]);
    assert(whole[1] <= whole[3]);
    return whole;
}

/// How far past a path's points its stroke `stroke` may reach on the device, in whole
/// pixels (path.zig `Stroke.reach`), rounded up.
fn stroke_reach(stroke: path_mod.Stroke) i32 {
    assert(stroke.width >= 1);
    const reach = @ceil(stroke.reach());
    const held = raster.least(reach, letters_mod.reach);
    assert(held >= 1);
    return @intFromFloat(held);
}

/// `box` with `reach` more on every side.
fn widened(box: [4]i32, reach: i32) [4]i32 {
    assert(reach >= 0);
    assert(box[0] <= box[2]);
    return .{ box[0] - reach, box[1] - reach, box[2] + reach, box[3] + reach };
}

/// `@floor(value)` held from `-limit` to `limit`, a whole number, worked out by a conversion
/// and a compare: on the device `@floor` is a call into its C library.
fn floor_within(value: f32, comptime limit: f32) i32 {
    comptime assert(limit == @trunc(limit));
    comptime assert(limit < std.math.maxInt(i32));
    const held = raster.most(-limit, raster.least(value, limit));
    const toward_zero: i32 = @intFromFloat(held);
    return toward_zero - @intFromBool(@as(f32, @floatFromInt(toward_zero)) > held);
}

/// A glyph's outline as a path through `matrix` into `glyph_path`, its curves' cutting charged
/// to `budget`, every contour closed as a font's are, so a stroke joins it at its start.
pub fn trace(
    glyph_path: *path_mod.Path,
    budget: *Budget,
    outline: []const Vertex,
    matrix: Matrix,
) void {
    assert(glyph_path.points.items.len == 0);
    assert(outline.len <= painter_mod.outline_points_max);
    var segmented = false;
    for (outline) |vertex| {
        const to = at(matrix, vertex.x, vertex.y);
        if (vertex.kind == .move and segmented) glyph_path.close();
        segmented = vertex.kind != .move;
        switch (vertex.kind) {
            .move => glyph_path.move_to(to),
            .line => glyph_path.line_to(to),
            .curve => glyph_path.quad_to(budget, at(matrix, vertex.cx, vertex.cy), to),
            .cubic => glyph_path.curve_to(
                budget,
                at(matrix, vertex.cx, vertex.cy),
                at(matrix, vertex.cx1, vertex.cy1),
                to,
            ),
        }
    }
    if (segmented) glyph_path.close();
    assert(glyph_path.contours.items.len <= outline.len);
    assert(glyph_path.contours.items.len <= painter_mod.outline_points_max);
}

fn at(matrix: Matrix, x: i16, y: i16) raster.Point {
    const point = matrix.apply(@floatFromInt(x), @floatFromInt(y));
    return .{ .x = point[0], .y = point[1] };
}

test "each rendering mode fills, strokes and clips as table 106 has it" {
    const want = [_][3]bool{
        .{ true, false, false },  .{ false, true, false }, .{ true, true, false },
        .{ false, false, false }, .{ true, false, true },  .{ false, true, true },
        .{ true, true, true },    .{ false, false, true },
    };
    for (want, 0..) |row, mode| {
        const uses: Uses = .of(@intCast(mode));
        try std.testing.expectEqual(row, [3]bool{ uses.fills, uses.strokes, uses.clips });
    }
}

test "an outlined glyph's contours are stroked closed, joined at their start, a move drawn none" {
    const alloc = std.testing.allocator;
    const side: u32 = 40;
    var shape_raster = try raster.Raster.init(alloc, side, side);
    defer shape_raster.deinit(alloc);
    var glyph_path: path_mod.Path = try .init(alloc, .{ .points = 64, .contours = 8 });
    defer glyph_path.deinit(alloc);
    const outline = [_]Vertex{
        .{ .kind = .move, .x = 10, .y = 10 },
        .{ .kind = .line, .x = 30, .y = 10 },
        .{ .kind = .line, .x = 30, .y = 30 },
        .{ .kind = .line, .x = 10, .y = 30 },
        .{ .kind = .line, .x = 10, .y = 10 },
        .{ .kind = .move, .x = 2, .y = 2 },
    };
    var tracing: Budget = .unlimited;
    trace(&glyph_path, &tracing, &outline, .{});
    var pixels: [side * side]u8 = undefined;
    for ([_]path_mod.Cap{ .butt, .round }) |cap| {
        const room = try alloc.alloc(raster.Edge, 1 << 10);
        defer alloc.free(room);
        var budget: Budget = .unlimited;
        var shape: raster.Shape = .init(room, side, side, &budget);
        path_mod.stroke(&glyph_path, .{ .width = 6, .cap = cap, .join = .miter }, &shape);
        @memset(&pixels, 0);
        var sink: raster.Capture = .{ .bytes = &pixels, .width = side };
        shape_raster.draw(&shape, .nonzero, .blended, &sink);
        const start_corner = pixels[8 * side + 8];
        const far_corner = pixels[31 * side + 31];
        const at_move = pixels[2 * side + 2];
        try std.testing.expectEqual(@as(u8, 255), start_corner);
        try std.testing.expectEqual(@as(u8, 255), far_corner);
        try std.testing.expectEqual(@as(u8, 0), at_move);
    }
}

test "a letter is kept only as it's drawn whole, whatever is left of the page's time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const side = 64;
    var pixels: [side * side]u8 = @splat(raster.byte_full);
    var lent: painter_mod.Raster = try .init(alloc, side, side);
    var fonts: Fonts = try .init(alloc, null);
    const face = stand_in_faces.face(.sans, .{ .bold = false, .italic = false });
    const program: glyphs.Program = .{ .outlines = .{ .stand_in = face.* }, .composite = false };
    const text: text_font.Font = .{ .kind = .{ .simple = .{
        .chars = @splat(0),
        .widths = @splat(0),
    } } };
    const font: *Font = try .made(alloc, text, program, .kept);
    const paint: painter_mod.Paint = .{
        .clip = .{ .x0 = 0, .y0 = 0, .x1 = side, .y1 = side },
    };
    const set: Setting = .{
        .font = font,
        .mode = text_state.mode_fill,
        .ctm = .{},
        .paint = &paint,
    };
    const glyph = truetype.glyph_index(face, 'O');
    const size = @as(f32, side / 2) / @as(f32, @floatFromInt(truetype.units_per_em(face)));
    const matrix: Matrix = .{ .a = size, .d = -size, .e = 8, .f = side - 8 };
    var unkept: u32 = 0;
    for (0..32) |power| {
        var budget: Budget = .{ .left = @as(u64, 1) << @intCast(power) };
        var masks: painter_mod.Masks = .{};
        var painter: Painter = try .init(.{
            .page = .{ .buf = &pixels, .width = side, .height = side, .stride = side },
            .raster = &lent.raster,
            .rooms = &lent.rooms,
            .masks = &masks,
            .work = alloc,
            .decoders = .{ .parent = alloc, .limit = workspace.bytes_max },
            .budget = &budget,
        });
        _ = try letter(&painter, &fonts, set, glyph, matrix);
        if (fonts.letters.map.count() > 0) break;
        unkept += 1;
    }
    try std.testing.expect(unkept > 0);
    const place = letters_mod.Place.of(matrix).?;
    const kept = fonts.letters.get(place.key(font, glyph, matrix)).?;
    try std.testing.expect(std.mem.indexOfScalar(u8, kept.bytes, raster.coverage_full) != null);
}
