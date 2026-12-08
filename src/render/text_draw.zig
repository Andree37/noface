//! A page's text drawn (ISO 32000-1, 9.4 and 9.6): each font looked up once, each glyph
//! placed by the text state (pdf/text_state.zig, as text extraction places it) and its
//! outline filled through that placement in the fill colour. Invisible text (mode 3,
//! a scan's OCR layer) is read but never drawn; stroked text is filled, as thin text
//! reads best on e-ink that way. Text in a clipping mode (4 to 7) is gathered for the
//! clip as well, which the text object's end narrows (9.3.6). A Type 3 glyph is drawn
//! by its description, which the walk runs (9.6.5).
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_object = @import("../pdf/object.zig");
const text_font = @import("../pdf/text_font.zig");
const text_state = @import("../pdf/text_state.zig");
const walk = @import("../pdf/walk.zig");
const Vertex = @import("../gfx/outline.zig").Vertex;
const glyphs = @import("glyphs.zig");
const painter_mod = @import("painter.zig");
const path_mod = @import("path.zig");
const raster = @import("../gfx/raster.zig");
const letters_mod = @import("letters.zig");
const page_work = @import("page_work.zig");
const memory = @import("../base/memory.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Matrix = @import("../pdf/matrix.zig").Matrix;
const Painter = painter_mod.Painter;

/// The memory a document's fonts are kept in while it's open: their programs and the
/// outlines of the glyphs drawn. 1077 KB kept at most over every page of a 219-page
/// book set in 36 fonts, measured, with room for books set in more. Past it, all kept
/// is let go of before the next page and read again as pages need it.
pub const kept_bytes: u32 = 2 << 20;
/// The most fonts kept at once: their table is made once, at its full size, in the
/// kept memory. A page setting more keeps the rest in its own memory, read once.
const kept_fonts_max = 256;

/// A font as both its text and its glyphs.
pub const Font = struct {
    text: text_font.Font,
    program: glyphs.Program,
    /// Each glyph's outline as first drawn, by glyph, null for one not read yet: a page
    /// sets its few dozen letters thousands of times, and a book the same ones on every
    /// page; each is read once. A slot for each glyph up to the highest drawn, grown as
    /// it's needed, so a font whose count of glyphs is unknown (no maxp table, taken as
    /// 65535) takes no more than one that gives it.
    outlines: []?[]const Vertex,
    /// The glyphs its program has, read once: past them, none is drawn.
    glyph_count: u32,
    lifetime: Lifetime,

    /// The fewest slots the outlines grow to at once.
    const slots_least = 1 << 6;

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
            .outlines = &.{},
            .glyph_count = program.glyph_count(),
            .lifetime = lifetime,
        };
        assert(font.outlines.len == 0);
        assert(font.program.em > 0); // As `glyphs.Program.of` makes it
        return font;
    }

    /// The outlines' slots grown in `alloc` to hold glyph `glyph`'s: twice as many at
    /// least, as many as the font has at most.
    fn slots_grown(font: *Font, alloc: std.mem.Allocator, glyph: u32) error{OutOfMemory}!void {
        assert(glyph < font.glyph_count);
        if (glyph < font.outlines.len) return;
        const doubled = @max(glyph + 1, font.outlines.len * 2, slots_least);
        const count = @min(font.glyph_count, doubled);
        const slots = try alloc.alloc(?[]const Vertex, count);
        @memcpy(slots[0..font.outlines.len], font.outlines);
        @memset(slots[font.outlines.len..], null);
        font.outlines = slots;
        assert(glyph < font.outlines.len);
    }
};

/// How long a font lasts: kept with the document's fonts, its outlines and letters too,
/// or read in a page's memory, let go of with it, its letters never kept.
pub const Lifetime = enum { kept, page };

/// The fonts a document's pages are drawn in, each read once and kept, with its glyphs'
/// outlines and its letters as drawn, from page to page in memory of their own, outside
/// any page's: a book sets the same few fonts on every page. Made for one document,
/// whose object numbers name them, and let go of with the memory it's made in when
/// that closes.
pub const Fonts = struct {
    /// Fonts read in a page's memory and copied here, up to `kept_bytes`.
    kept: std.heap.FixedBufferAllocator,
    /// Each font kept by its object's number, the table in `kept` for good.
    map: std.AutoHashMapUnmanaged(u32, *Font),
    /// Where the fonts start in `kept`, past their table.
    fonts_from: u32,
    /// Whether fonts with no program noface draws are drawn in a stand-in face
    /// (stand_in.zig), or not at all.
    stand_in: bool,
    /// The letters drawn in the fonts kept, by the fonts' addresses: let go of with
    /// them.
    letters: letters_mod.Letters,
    /// The kept memory ran out, or the table filled: all is let go of before the next
    /// page, so the fonts it then sets can be kept.
    full: bool = false,
    /// Whether a font read since these were made was drawn in the stand-in face: pages
    /// measured with them then depend on which face that is (reader/fixed_store.zig).
    /// Never cleared, as a kept font is read once and drawn on later pages unread.
    stand_in_drawn: bool = false,

    /// Fonts kept in `kept_bytes` taken from `alloc`, which lasts as long as they're used.
    /// Their letters in `letters_mod.letters_bytes` more. Handed out from the start as
    /// fonts are kept, so only what's used becomes memory (`memory.untouched_in`).
    pub fn init(alloc: std.mem.Allocator, stand_in: bool) error{OutOfMemory}!Fonts {
        const kept_memory = try memory.untouched_in(alloc, u8, kept_bytes);
        return init_in(kept_memory, try .init(alloc), stand_in);
    }

    /// Fonts kept in `kept_memory`, which must hold their table, and their letters in
    /// `letters`.
    pub fn init_in(
        kept_memory: []u8,
        letters: letters_mod.Letters,
        stand_in: bool,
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

    /// Before each page: when the last filled what's kept, all of it is let go of, so
    /// the fonts this page sets are kept anew.
    pub fn start_page(fonts: *Fonts) void {
        assert(fonts.kept.end_index >= fonts.fonts_from);
        if (!fonts.full) return;
        fonts.map.clearRetainingCapacity();
        fonts.kept.end_index = fonts.fonts_from;
        // Named by the fonts' addresses, which the next fonts read may take
        fonts.letters.empty();
        fonts.full = false;
        assert(fonts.map.count() == 0);
    }

    /// What's kept, in bytes: the table and the fonts read since last let go of.
    pub fn used(fonts: *const Fonts) u64 {
        assert(fonts.kept.end_index <= kept_bytes);
        return fonts.kept.end_index;
    }

    /// The font `named` gives, as a page's resources name it (pdf/walk.zig): kept, or
    /// read into `work`, the page's memory, and kept when there's room. One given in
    /// place, with no number to find it by, or past what's kept, lasts the page: the
    /// page's own fonts (page.zig) find it again.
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
        // Read in the page's memory, where its program is unpacked, then kept
        const text = try text_font.Font.of(doc, work, dict);
        const program = try glyphs.Program.of(doc, work, dict, &text, fonts.stand_in);
        if (program.outlines == .stand_in) fonts.stand_in_drawn = true;
        if (named == .ref) {
            if (fonts.keep(named.ref.num, text, program)) |kept_font| return kept_font;
        }
        const page_font = try Font.made(work, text, program, .page);
        assert(page_font.program.em > 0);
        return page_font;
    }

    /// The font `text` and `program` read copied into the kept memory under `num`; null
    /// when there's no room or the table is full, which lets all go before the next page.
    fn keep(fonts: *Fonts, num: u32, text: text_font.Font, program: glyphs.Program) ?*Font {
        assert(!fonts.map.contains(num)); // Kept once, else found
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

    /// Glyph `glyph`'s outline in `font`, read in the page's memory `work` the first
    /// time and kept with the font: none for one of more than `outline_points_max`
    /// points, a damaged font's, kept as none so it's never read or traced again.
    fn outline(
        fonts: *Fonts,
        font: *Font,
        work: std.mem.Allocator,
        glyph: u32,
    ) error{OutOfMemory}![]const Vertex {
        assert(glyph != 0); // `.notdef` is never drawn
        if (glyph >= font.glyph_count) return &.{}; // One the font hasn't
        if (glyph < font.outlines.len) {
            if (font.outlines[glyph]) |known| return known;
        }
        // One of more points is refused as it's read, before its points are
        const read = try font.program.outline(work, glyph, outline_points_max);
        assert(read.len <= outline_points_max);
        switch (font.lifetime) {
            .page => {
                try font.slots_grown(work, glyph);
                font.outlines[glyph] = read;
            },
            .kept => {
                // A kept font's outlines stay in the kept memory; once it's full,
                // they're read for each glyph until the next page
                if (fonts.full) return read;
                const kept = fonts.kept.allocator();
                const copied = kept.dupe(Vertex, read) catch return fonts.outline_unkept(read);
                font.slots_grown(kept, glyph) catch return fonts.outline_unkept(read);
                font.outlines[glyph] = copied;
                assert(copied.len == read.len);
                return copied;
            },
        }
        return read;
    }

    /// The kept memory ran out keeping an outline: `read` drawn as it is, read again
    /// until all is let go of before the next page.
    fn outline_unkept(fonts: *Fonts, read: []const Vertex) []const Vertex {
        fonts.full = true;
        return read;
    }
};

/// The most points a glyph's outline may have, as its path holds them all
/// (painter.zig). Past it, a damaged font's: drawn as none.
pub const outline_points_max = painter_mod.outline_points_max;

/// What a glyph is set with: its font, the text's rendering mode, the transformation to
/// the device, and the fill it's painted in.
pub const Setting = struct {
    font: *Font,
    mode: u8,
    ctm: Matrix,
    paint: *const painter_mod.Paint,
};

/// What a text rendering mode (9.3.6) does with a glyph: fills it, as every mode that
/// draws it does here, and adds it to the clip, as the modes from 4 do.
const Uses = struct {
    fills: bool,
    clips: bool,

    fn of(mode: u8) Uses {
        assert(mode <= text_state.mode_invisible_clip);
        const drawn = mode % text_state.mode_clip_from;
        return .{
            .fills = drawn != text_state.mode_invisible,
            .clips = mode >= text_state.mode_clip_from,
        };
    }
};

/// Draws glyph `placed`, which the walk placed (pdf/walk.zig), as `set` says, through
/// `painter`, its font's outlines and letters kept in `fonts`: from its letter when it's
/// upright, else traced and filled where it's set; and adds it to text's clip when its
/// mode clips. A Type 3 glyph's description is handed back instead, for the walk to
/// run whatever the mode: it says itself how the glyph is painted, and the mode has no
/// effect on it (9.3.6), as CoreGraphics draws one too.
pub fn draw(
    painter: *Painter,
    fonts: *Fonts,
    set: Setting,
    placed: text_state.Placed,
) pdf_document.Error!?walk.GlyphDescription {
    const font = set.font;
    switch (font.program.outlines) {
        .procs => |*procs| {
            return described(painter, procs, font.program.glyph(placed.glyph, &font.text));
        },
        .sfnt, .cff, .type1, .stand_in, .none => {},
    }
    const uses: Uses = .of(set.mode);
    if (!uses.fills and !uses.clips) return null; // Invisible: a scan's OCR layer
    // Set in a clipping mode, the text object clips, to nothing if no glyph covers
    if (uses.clips) try painter.text_clip_begin();
    if (painter.budget.left == 0) return null; // The page's time spent: nothing more drawn
    const glyph = font.program.glyph(placed.glyph, &font.text);
    if (glyph == 0) return null; // `.notdef`, or a glyph the font hasn't: nothing drawn
    assert(font.program.em > 0); // As `glyphs.Program.of` makes it
    const em = 1 / font.program.em;
    const matrix = (Matrix{ .a = em, .d = em }).then(placed.through(set.ctm).trm);
    // Upright, as body text is: drawn once at its size and quarter-pixel place
    if (matrix.b == 0 and matrix.c == 0) {
        if (try letter(painter, fonts, set, glyph, matrix)) return null;
    }
    const outline = try fonts.outline(font, painter.work, glyph);
    if (outline.len == 0) return null;
    trace(painter.glyph_path, outline, matrix);
    if (uses.fills) painter.paint_glyph(set.paint);
    if (uses.clips) painter.clip_glyph();
    painter.glyph_path.clear();
    return null;
}

/// Type 3 glyph `glyph` of `procs`: its description, which the walk runs, its drawing
/// charged to the page's work like any; none when the page's time is spent, or the
/// font has no such glyph.
fn described(
    painter: *const Painter,
    procs: *const glyphs.Procs,
    glyph: u32,
) ?walk.GlyphDescription {
    assert(glyph <= procs.char_procs.entries.len);
    assert(painter.budget.left <= page_work.page_work_max);
    if (painter.budget.left == 0) return null; // The page's time spent: nothing more drawn
    if (glyph == 0) return null; // `.notdef`, or a code its encoding names no glyph for
    return procs.description(glyph);
}

/// Glyph `glyph` set by `matrix` painted from its letter, drawn the first time it's set at
/// its size and quarter-pixel place, and added to text's clip when its mode clips: false
/// for one too large to keep, too far off the page or of more edges than a shape holds,
/// traced and filled where it's set instead. A font read in the page's memory has its
/// letters drawn in the letters' scratch, never kept, as its address may be another
/// font's next page; they're drawn the same either way.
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
    // A page smaller than it
    if (width > shape_raster.width or height > shape_raster.height) return false;
    // Drawn with its top left corner at the raster's, where its whole box fits. Traced
    // and its edges made before it's kept: either may run out of memory or of the
    // page's budget, and a letter kept undrawn would be painted blank on every page
    // after. Its work is charged before it's kept, all of it
    const moved: Matrix = .{
        .e = -@as(f32, @floatFromInt(box[0])),
        .f = -@as(f32, @floatFromInt(box[1])),
    };
    trace(painter.glyph_path, outline, snapped.then(moved));
    const made = painter.letter_made();
    painter.glyph_path.clear();
    const shape = switch (made) {
        .made => |shape| shape,
        .spent => return true, // The page's time spent
        .too_many => return false,
    };
    const size = width * height;
    // Drawing it is a piece of work for each of its pixels, putting it more (`put_letter`)
    if (!painter.budget.spend(size)) return true; // The page's time spent
    const bytes = switch (font.lifetime) {
        .kept => letters.keep(key, width, height, box[0], box[1]),
        .page => letters.scratch[0..size],
    };
    @memset(bytes, 0);
    var capture: raster.Capture = .{ .bytes = bytes, .width = width };
    shape_raster.draw(shape, .nonzero, .stored, &capture);
    assert(shape.over == null); // Drawn whole, as `Raster.draw` draws a shape made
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

/// A letter's coverage put where `place` sets it: painted when its mode fills, added to
/// text's clip when it clips. Each is a piece of work for each of its pixels, past the
/// page's budget passed over.
fn put_letter(
    painter: *Painter,
    set: Setting,
    coverage: letters_mod.Coverage,
    place: letters_mod.Place,
) void {
    assert(coverage.bytes.len == coverage.width * coverage.height);
    const uses: Uses = .of(set.mode);
    assert(uses.fills or uses.clips); // Drawn somewhere
    const x = place.x + coverage.x;
    const y = place.y + coverage.y;
    const uses_count = @as(u64, @intFromBool(uses.fills)) + @intFromBool(uses.clips);
    if (!painter.budget.spend(coverage.bytes.len * uses_count)) return; // Time spent
    if (uses.fills) painter.paint_letter(set.paint, coverage, x, y);
    if (uses.clips) painter.clip_letter(coverage, x, y);
}

/// The whole pixels `outline` through `matrix` may touch, its control points' too, as the
/// least and one past the most x and y; none for no outline. Bounded, as a letter
/// placed within `letters_mod.reach` of the origin and no larger than a page is.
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
                @min(box[0], point.x), @min(box[1], point.y),
                @max(box[2], point.x), @max(box[3], point.y),
            };
        }
    }
    const limit = letters_mod.reach * 2;
    const clamped = [4]f32{
        std.math.clamp(@floor(box[0]), -limit, limit),
        std.math.clamp(@floor(box[1]), -limit, limit),
        std.math.clamp(@ceil(box[2]), -limit, limit),
        std.math.clamp(@ceil(box[3]), -limit, limit),
    };
    var whole: [4]i32 = undefined;
    for (&whole, clamped) |*whole_edge, edge| whole_edge.* = @intFromFloat(edge);
    whole[2] = @max(whole[2], whole[0]);
    whole[3] = @max(whole[3], whole[1]);
    assert(whole[0] <= whole[2]);
    assert(whole[1] <= whole[3]);
    return whole;
}

/// A glyph's outline as a path through `matrix`, its quadratic curves made cubic, into
/// `glyph_path`, which the glyph is drawn from and cleared after.
pub fn trace(glyph_path: *path_mod.Path, outline: []const Vertex, matrix: Matrix) void {
    assert(glyph_path.points.items.len == 0);
    assert(outline.len <= outline_points_max); // Its path holds every point it makes
    for (outline) |vertex| {
        const to = at(matrix, vertex.x, vertex.y);
        switch (vertex.kind) {
            .move => glyph_path.move_to(to),
            .line => glyph_path.line_to(to),
            .curve => {
                const control = at(matrix, vertex.cx, vertex.cy);
                const from = glyph_path.current orelse to;
                glyph_path.curve_to(
                    two_thirds(from, control),
                    two_thirds(to, control),
                    to,
                );
            },
            .cubic => glyph_path.curve_to(
                at(matrix, vertex.cx, vertex.cy),
                at(matrix, vertex.cx1, vertex.cy1),
                to,
            ),
        }
    }
    // Each vertex a point, or a curve's lines at most
    assert(glyph_path.points.items.len <= outline.len * path_mod.curve_segments_max);
    assert(!glyph_path.over);
}

/// Two thirds of the way from `start` to `end`: a quadratic curve's control point as one of
/// the cubic's that draws the same curve.
fn two_thirds(start: raster.Point, end: raster.Point) raster.Point {
    return .{
        .x = start.x + 2.0 / 3.0 * (end.x - start.x),
        .y = start.y + 2.0 / 3.0 * (end.y - start.y),
    };
}

fn at(matrix: Matrix, x: i16, y: i16) raster.Point {
    const point = matrix.apply(@floatFromInt(x), @floatFromInt(y));
    return .{ .x = point[0], .y = point[1] };
}
