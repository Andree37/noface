//! A page's text drawn (ISO 32000-1, 9.4 and 9.6): each font looked up once, each glyph
//! placed by the text state (pdf/text_state.zig, as text extraction places it) and its
//! outline filled through that placement in the fill colour. Invisible text (mode 3,
//! a scan's OCR layer) is read but never drawn; stroked text is filled, as thin text
//! reads best on e-ink that way.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_object = @import("../pdf/object.zig");
const text_font = @import("../pdf/text_font.zig");
const text_state = @import("../pdf/text_state.zig");
const truetype = @import("../gfx/truetype.zig");
const Vertex = @import("../gfx/outline.zig").Vertex;
const glyphs = @import("glyphs.zig");
const painter_mod = @import("painter.zig");
const path_mod = @import("path.zig");
const raster = @import("raster.zig");
const letters_mod = @import("letters.zig");
const memory = @import("../base/memory.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Matrix = @import("../pdf/matrix.zig").Matrix;
const Painter = painter_mod.Painter;

/// The memory a document's fonts are kept in while it's open: their programs and the
/// outlines of the glyphs drawn. 1118 KB kept at most over every page of a 219-page
/// book set in 36 fonts, measured, with room for books set in more. Past it, all kept
/// is let go of before the next page and read again as pages need it.
pub const kept_bytes: u32 = 2 << 20;
/// The most fonts kept at once: their table is made once, at its full size, in the
/// kept memory. A page setting more reads the rest each time it sets them.
const kept_fonts_max = 256;

/// A font as both its text and its glyphs.
pub const Font = struct {
    text: text_font.Font,
    program: glyphs.Program,
    /// Each glyph's outline as first drawn: a page sets its few dozen letters thousands
    /// of times, and a book the same ones on every page; each is read once.
    outlines: std.AutoHashMapUnmanaged(u32, []const Vertex) = .empty,
    /// In the fonts' kept memory, its outlines too; else in the page's, let go of with it.
    kept: bool,
};

/// The fonts a document's pages are drawn in, each read once and kept, with its glyphs'
/// outlines and its letters as drawn, from page to page in memory of their own, outside
/// any page's: a book sets the same few fonts on every page. Made for one document,
/// whose object numbers name them, and let go of with the memory it's made in when
/// that closes.
pub const Fonts = struct {
    /// Fonts read in a page's memory and copied here, up to `kept_bytes`.
    kept: std.heap.FixedBufferAllocator,
    /// Each font by its object's number, the table in `kept` for good.
    map: std.AutoHashMapUnmanaged(u32, *Font),
    /// Where the fonts start in `kept`, past their table.
    fonts_from: u32,
    /// The face drawn for fonts with no program noface draws.
    stand_in: ?truetype.Info,
    /// The letters drawn in the fonts kept, by the fonts' addresses: let go of with
    /// them.
    letters: letters_mod.Letters,
    /// The kept memory ran out, or the table filled: what this page reads since is in
    /// its own memory, so all is let go of before the next page.
    full: bool = false,
    /// Whether a font read since these were made was drawn in the stand-in face: pages
    /// measured with them then depend on which face that is (reader/fixed_store.zig).
    /// Never cleared, as a kept font is read once and drawn on later pages unread.
    stand_in_drawn: bool = false,

    /// Fonts kept in `kept_bytes` taken from `alloc`, which lasts as long as they're used.
    /// Their letters in `letters_mod.letters_bytes` more. Handed out from the start as
    /// fonts are kept, so only what's used becomes memory (`memory.untouched_in`).
    pub fn init(alloc: std.mem.Allocator, stand_in: ?truetype.Info) error{OutOfMemory}!Fonts {
        const kept_memory = try memory.untouched_in(alloc, u8, kept_bytes);
        return init_in(kept_memory, try .init(alloc), stand_in);
    }

    /// Fonts kept in `kept_memory`, which must hold their table, and their letters in
    /// `letters`.
    pub fn init_in(
        kept_memory: []u8,
        letters: letters_mod.Letters,
        stand_in: ?truetype.Info,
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

    /// Before each page: when the last filled what's kept, all of it is let go of, as
    /// what was read after lived in that page's memory, now emptied.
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

    /// The font `ref` gives, as a page's resources name it (pdf/walk.zig), read the first
    /// time it's asked for into `work`, the page's memory, then kept when there's room.
    pub fn get(
        fonts: *Fonts,
        doc: *Document,
        work: std.mem.Allocator,
        ref: Object,
    ) pdf_document.Error!?*Font {
        assert(fonts.kept.end_index >= fonts.fonts_from);
        if (ref == .ref) {
            if (fonts.map.get(ref.ref.num)) |f| return f;
        }
        const dict = try doc.dict_of(ref) orelse return null;
        // Read in the page's memory, where its program is unpacked, then kept
        const text = try text_font.Font.of(doc, work, dict);
        const read: Font = .{
            .text = text,
            .program = try glyphs.Program.of(doc, work, dict, &text, fonts.stand_in),
            .kept = false,
        };
        if (read.program.stand_in) fonts.stand_in_drawn = true;
        // A font given in place, with no number to find it by, is read for each use
        if (ref != .ref) return try made_in(work, read);
        if (fonts.map.count() == kept_fonts_max) fonts.full = true;
        const kept: ?*Font = if (fonts.full) null else fonts.keep(read) catch null;
        // Out of kept memory: what's read since lives in the page's, let go of before the next
        if (kept == null) fonts.full = true;
        const f = kept orelse try made_in(work, read);
        // Found again on this page however it was read: one read in its memory is let
        // go of before the next, as `full` says
        const num = ref.ref.num;
        if (fonts.map.count() < kept_fonts_max) fonts.map.putAssumeCapacityNoClobber(num, f);
        assert(f.kept or fonts.full);
        assert(f.program.em > 0);
        return f;
    }

    /// Font `read` copied into the kept memory.
    fn keep(fonts: *Fonts, read: Font) error{OutOfMemory}!*Font {
        assert(!fonts.full);
        assert(!read.kept);
        const kept = fonts.kept.allocator();
        const f = try kept.create(Font);
        f.* = .{
            .text = try read.text.copy(kept),
            .program = try read.program.copy(kept),
            .kept = true,
        };
        return f;
    }

    /// Glyph `g`'s outline in font `f`, read in the page's memory `work` the first time
    /// and kept with the font.
    fn outline(
        fonts: *Fonts,
        f: *Font,
        work: std.mem.Allocator,
        g: u32,
    ) error{OutOfMemory}![]const Vertex {
        assert(g != 0); // `.notdef` is never drawn
        if (f.outlines.get(g)) |o| return o;
        const read = try f.program.outline(work, g);
        if (!f.kept) {
            try f.outlines.put(work, g, read);
            return read;
        }
        // A kept font's outlines stay in the kept memory; once it's full, they're read
        // for each glyph until the next page
        if (fonts.full) return read;
        const kept = fonts.kept.allocator();
        const copied = kept.dupe(Vertex, read) catch {
            fonts.full = true;
            return read;
        };
        f.outlines.put(kept, g, copied) catch {
            fonts.full = true;
            return read;
        };
        assert(copied.len == read.len);
        return copied;
    }
};

/// Font `read` in `alloc`, the page's memory, let go of with it.
fn made_in(alloc: std.mem.Allocator, read: Font) error{OutOfMemory}!*Font {
    assert(!read.kept);
    const f = try alloc.create(Font);
    f.* = read;
    return f;
}

/// Text rendering modes (9.3.6) that draw nothing: invisible, and invisible but adding
/// to the clip. A scan's OCR layer is set so: read, never drawn.
const mode_invisible = 3;
const mode_invisible_clip = 7;

/// What a glyph is set with: its font, the text's rendering mode, the transformation to
/// the device, and the fill it's painted in.
pub const Setting = struct {
    font: *Font,
    mode: u8,
    ctm: Matrix,
    paint: *const painter_mod.Paint,
};

/// Draws glyph `placed`, which the walk placed (pdf/walk.zig), as `set` says, through
/// `painter`, its font's outlines and letters kept in `fonts`: from its letter when it's
/// upright, else traced and filled where it's set.
pub fn draw(
    painter: *Painter,
    fonts: *Fonts,
    set: Setting,
    placed: text_state.Placed,
) pdf_document.Error!void {
    if (set.mode == mode_invisible or set.mode == mode_invisible_clip) return;
    assert(set.mode <= mode_invisible_clip);
    const font = set.font;
    const g = font.program.glyph(placed.glyph, &font.text);
    if (g == 0) return; // `.notdef`, or a glyph the font hasn't: nothing drawn
    assert(font.program.em > 0); // As `glyphs.Program.of` makes it
    const em = 1 / font.program.em;
    const m = (Matrix{ .a = em, .d = em }).then(placed.through(set.ctm).trm);
    // Upright, as body text is: drawn once at its size and quarter-pixel place
    if (m.b == 0 and m.c == 0) {
        if (try letter(painter, fonts, set, g, m)) return;
    }
    const outline = try fonts.outline(font, painter.work, g);
    if (outline.len == 0) return;
    try trace(&painter.glyph_path, painter.work, outline, m);
    try painter.paint_glyph(set.paint);
}

/// Glyph `g` set by `m` painted from its letter, drawn the first time it's set at its
/// size and quarter-pixel place: false for one too large to keep or too far off the
/// page, traced and filled where it's set instead. A font read in the page's memory has
/// its letters drawn in the letters' scratch, never kept, as its address may be another
/// font's next page; they're drawn the same either way.
fn letter(
    painter: *Painter,
    fonts: *Fonts,
    set: Setting,
    g: u32,
    m: Matrix,
) error{OutOfMemory}!bool {
    assert(m.b == 0);
    assert(m.c == 0);
    const place = letters_mod.Place.of(m) orelse return false;
    const letters = &fonts.letters;
    const font = set.font;
    const key = place.key(font, g, m);
    if (font.kept) {
        if (letters.get(key)) |c| {
            painter.paint_letter(set.paint, c, place.x + c.x, place.y + c.y);
            return true;
        }
    }
    const outline = try fonts.outline(font, painter.work, g);
    const snapped = place.snapped(m);
    const box = box_of(outline, snapped);
    const width: u32 = @intCast(box[2] - box[0]);
    const height: u32 = @intCast(box[3] - box[1]);
    const r = painter.raster;
    if (@as(u64, width) * height > letters_mod.letter_bytes_max) return false;
    if (width > r.width or height > r.height) return false; // A page smaller than it
    // Drawn with its top left corner at the raster's, where its whole box fits.
    // Traced and its edges made before it's kept: either may run out of memory, and a
    // letter kept must be drawn at once, or it's painted blank on every page after
    const moved: Matrix = .{
        .e = -@as(f32, @floatFromInt(box[0])),
        .f = -@as(f32, @floatFromInt(box[1])),
    };
    try trace(&painter.glyph_path, painter.work, outline, snapped.then(moved));
    const shape = try painter.glyph_shape();
    const bytes = if (font.kept)
        letters.keep(key, width, height, box[0], box[1])
    else
        letters.scratch[0 .. width * height];
    @memset(bytes, 0);
    var capture: letters_mod.Capture = .{ .bytes = bytes, .width = width };
    r.draw(shape, .nonzero, &capture);
    const c: letters_mod.Coverage = .{
        .bytes = bytes,
        .width = width,
        .height = height,
        .x = box[0],
        .y = box[1],
    };
    painter.paint_letter(set.paint, c, place.x + c.x, place.y + c.y);
    return true;
}

/// The whole pixels `outline` through `m` may touch, its control points' too, as the
/// least and one past the most x and y; none for no outline. Bounded, as a letter
/// placed within `letters_mod.reach` of the origin and no larger than a page is.
fn box_of(outline: []const Vertex, m: Matrix) [4]i32 {
    if (outline.len == 0) return @splat(0);
    const inf = std.math.inf(f32);
    var box = [4]f32{ inf, inf, -inf, -inf };
    for (outline) |v| {
        const points = [_]raster.Point{
            at(m, v.x, v.y), at(m, v.cx, v.cy), at(m, v.cx1, v.cy1),
        };
        const used: u32 = switch (v.kind) {
            .move, .line => 1,
            .curve => 2,
            .cubic => 3,
        };
        for (points[0..used]) |p| {
            box = .{
                @min(box[0], p.x), @min(box[1], p.y),
                @max(box[2], p.x), @max(box[3], p.y),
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
    for (&whole, clamped) |*w, v| w.* = @intFromFloat(v);
    whole[2] = @max(whole[2], whole[0]);
    whole[3] = @max(whole[3], whole[1]);
    assert(whole[0] <= whole[2]);
    assert(whole[1] <= whole[3]);
    return whole;
}

/// A glyph's outline as a path through `m`, its quadratic curves made cubic, into
/// `glyph_path`, which the glyph is drawn from and cleared after, in `work`.
fn trace(
    glyph_path: *path_mod.Path,
    work: std.mem.Allocator,
    outline: []const Vertex,
    m: Matrix,
) error{OutOfMemory}!void {
    assert(glyph_path.points.items.len == 0);
    for (outline) |v| {
        const to = at(m, v.x, v.y);
        switch (v.kind) {
            .move => try glyph_path.move_to(work, to),
            .line => try glyph_path.line_to(work, to),
            .curve => {
                const q = at(m, v.cx, v.cy);
                const from = glyph_path.current orelse to;
                try glyph_path.curve_to(work, two_thirds(from, q), two_thirds(to, q), to);
            },
            .cubic => try glyph_path.curve_to(work, at(m, v.cx, v.cy), at(m, v.cx1, v.cy1), to),
        }
    }
    // Each vertex a point, or a curve's lines at most
    assert(glyph_path.points.items.len <= outline.len * path_mod.curve_segments_max);
}

/// Two thirds of the way from `p` to `q`: a quadratic curve's control point as one of
/// the cubic's that draws the same curve.
fn two_thirds(p: raster.Point, q: raster.Point) raster.Point {
    return .{ .x = p.x + 2.0 / 3.0 * (q.x - p.x), .y = p.y + 2.0 / 3.0 * (q.y - p.y) };
}

fn at(m: Matrix, x: i16, y: i16) raster.Point {
    const p = m.apply(@floatFromInt(x), @floatFromInt(y));
    return .{ .x = p[0], .y = p[1] };
}
