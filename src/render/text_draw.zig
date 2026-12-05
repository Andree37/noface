//! A page's text drawn (ISO 32000-1, 9.4 and 9.6): each font looked up once, each glyph
//! placed by the text state (pdf/text_state.zig, as text extraction places it) and its
//! outline filled through that placement in the fill colour. Invisible text (mode 3,
//! a scan's OCR layer) is read but never drawn; stroked text is filled, as thin text
//! reads best on e-ink that way.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_content = @import("../pdf/content.zig");
const pdf_object = @import("../pdf/object.zig");
const text_font = @import("../pdf/text_font.zig");
const text_state = @import("../pdf/text_state.zig");
const truetype = @import("../gfx/truetype.zig");
const Vertex = @import("../gfx/outline.zig").Vertex;
const Page = @import("../gfx/page.zig").Page;
const glyphs = @import("glyphs.zig");
const page_mod = @import("page.zig");
const raster = @import("raster.zig");
const letters_mod = @import("letters.zig");
const memory = @import("../base/memory.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;
const Matrix = text_state.Matrix;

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

    /// Fonts kept in `kept_bytes` taken from `alloc`, which lasts as long as they're used.
    /// Their letters in `letters_mod.letters_bytes` more. Handed out from the start as
    /// fonts are kept, so only what's used becomes memory (`memory.untouched_in`).
    pub fn init(alloc: std.mem.Allocator, stand_in: ?truetype.Info) error{OutOfMemory}!Fonts {
        const kept_memory = try memory.untouched_in(alloc, u8, kept_bytes);
        return init_in(kept_memory, try .init(alloc), stand_in);
    }

    /// Fonts kept in `kept_memory`, which must hold their table, and their letters in
    /// `letters`.
    fn init_in(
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

    /// The font a resource name gives, read the first time it's asked for.
    pub fn get(
        fonts: *Fonts,
        doc: *Document,
        resources: Dict,
        name: []const u8,
    ) pdf_document.Error!?*Font {
        assert(name.len <= std.math.maxInt(u32));
        const dict_of_fonts = try doc.dict_of(resources.get("Font")) orelse return null;
        const ref = dict_of_fonts.get(name) orelse return null;
        if (ref == .ref) {
            if (fonts.map.get(ref.ref.num)) |f| return f;
        }
        const dict = try doc.dict_of(ref) orelse return null;
        // Read in the page's memory, where its program is unpacked, then kept
        const text = try text_font.Font.of(doc, dict);
        const read: Font = .{
            .text = text,
            .program = try glyphs.Program.of(doc, dict, &text, fonts.stand_in),
            .kept = false,
        };
        // A font given in place, with no number to find it by, is read for each use
        if (ref != .ref) return try made_in(doc.work, read);
        if (fonts.map.count() == kept_fonts_max) fonts.full = true;
        const kept: ?*Font = if (fonts.full) null else fonts.keep(read) catch null;
        // Out of kept memory: what's read since lives in the page's, let go of before the next
        if (kept == null) fonts.full = true;
        const f = kept orelse try made_in(doc.work, read);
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

/// A text operator: `Tf` sets the font, the rest go through the text state and draw
/// what they show. False for any other operator.
pub fn operate(
    pt: *page_mod.Painter,
    gs: *page_mod.State,
    machine: *text_state.Machine,
    resources: Dict,
    op: pdf_content.Op,
) pdf_document.Error!bool {
    assert(op.name.len > 0);
    if (std.mem.eql(u8, op.name, "Tf")) {
        if (op.operands.len != 2) return true;
        const f = try pt.fonts.get(pt.doc, resources, op.operands[0].as_name() orelse "");
        gs.text.font = if (f) |font| &font.text else null;
        gs.font = f;
        gs.text.size = @floatCast(op.operands[1].number() orelse 0);
        // The text state's font and the font drawn are set together, or not at all
        assert((gs.font == null) == (gs.text.font == null));
        return true;
    }
    var drawer: Drawer = .{ .pt = pt, .gs = gs };
    return machine.apply(&gs.text, op, gs.ctm, &drawer);
}

/// Draws each glyph the text state places.
const Drawer = struct {
    pt: *page_mod.Painter,
    gs: *page_mod.State,

    pub fn glyph(d: *Drawer, placed: text_state.Placed) pdf_document.Error!void {
        const font = d.gs.font orelse return;
        const mode = d.gs.text.mode;
        if (mode == 3 or mode == 7) return; // Invisible: read, never drawn
        assert(mode <= 7);
        const g = font.program.glyph(placed.glyph.code, &font.text);
        if (g == 0) return; // `.notdef`, or a glyph the font hasn't: nothing drawn
        assert(font.program.em > 0); // As `glyphs.Program.of` makes it
        const em = 1 / font.program.em;
        const m = (Matrix{ .a = em, .d = em }).then(placed.trm);
        // Upright, as body text is: drawn once at its size and quarter-pixel place
        if (m.b == 0 and m.c == 0) {
            if (try d.letter(font, g, m)) return;
        }
        const outline = try d.pt.fonts.outline(font, d.pt.doc.work, g);
        if (outline.len == 0) return;
        try d.fill(outline, m);
        d.pt.paint_glyph(d.gs);
    }

    /// Fills the raster with `outline` traced through `m`, and leaves the path empty.
    fn fill(d: *Drawer, outline: []const Vertex, m: Matrix) error{OutOfMemory}!void {
        // Each glyph's path is cleared once filled, so the next starts empty
        assert(d.pt.glyph_path.points.items.len == 0);
        try trace(d.pt, outline, m);
        d.pt.glyph_path.fill(d.pt.r);
        d.pt.glyph_path.clear();
        assert(d.pt.glyph_path.points.items.len == 0);
    }

    /// Glyph `g` set by `m` painted from its letter, drawn the first time it's set at
    /// its size and quarter-pixel place: false for one too large to keep or too far
    /// off the page, traced and filled where it's set instead. A font read in the
    /// page's memory has its letters drawn in the letters' scratch, never kept, as its
    /// address may be another font's next page; they're drawn the same either way.
    fn letter(d: *Drawer, font: *Font, g: u32, m: Matrix) error{OutOfMemory}!bool {
        assert(m.b == 0);
        assert(m.c == 0);
        const place = letters_mod.Place.of(m) orelse return false;
        const letters = &d.pt.fonts.letters;
        const key = place.key(font, g, m);
        if (font.kept) {
            if (letters.get(key)) |c| {
                d.pt.paint_letter(d.gs, c, place.x + c.x, place.y + c.y);
                return true;
            }
        }
        const outline = try d.pt.fonts.outline(font, d.pt.doc.work, g);
        const snapped = place.snapped(m);
        const box = box_of(outline, snapped);
        const width: u32 = @intCast(box[2] - box[0]);
        const height: u32 = @intCast(box[3] - box[1]);
        const r = d.pt.r;
        if (@as(u64, width) * height > letters_mod.letter_bytes_max) return false;
        if (width > r.width or height > r.height) return false; // A page smaller than it
        const bytes = if (font.kept)
            letters.keep(key, width, height, box[0], box[1])
        else
            letters.scratch[0 .. width * height];
        @memset(bytes, 0);
        // Drawn with its top left corner at the raster's, where its whole box fits
        const moved: Matrix = .{
            .e = -@as(f32, @floatFromInt(box[0])),
            .f = -@as(f32, @floatFromInt(box[1])),
        };
        try d.fill(outline, snapped.then(moved));
        var capture: letters_mod.Capture = .{ .bytes = bytes, .width = width };
        r.finish(.nonzero, &capture);
        const c: letters_mod.Coverage = .{
            .bytes = bytes,
            .width = width,
            .height = height,
            .x = box[0],
            .y = box[1],
        };
        d.pt.paint_letter(d.gs, c, place.x + c.x, place.y + c.y);
        return true;
    }
};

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

/// A glyph's outline as a path through `m`, its quadratic curves made cubic.
fn trace(pt: *page_mod.Painter, outline: []const Vertex, m: Matrix) error{OutOfMemory}!void {
    const p = &pt.glyph_path;
    const a = pt.alloc;
    assert(p.points.items.len == 0);
    for (outline) |v| {
        const to = at(m, v.x, v.y);
        switch (v.kind) {
            .move => try p.move_to(a, to),
            .line => try p.line_to(a, to),
            .curve => {
                const q = at(m, v.cx, v.cy);
                const from = p.current orelse to;
                try p.curve_to(a, two_thirds(from, q), two_thirds(to, q), to);
            },
            .cubic => try p.curve_to(a, at(m, v.cx, v.cy), at(m, v.cx1, v.cy1), to),
        }
    }
    assert(p.points.items.len <= outline.len * 64 + outline.len);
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

/// The ink in `pixels` (size square): how many pixels aren't white.
fn ink(pixels: []const u8) u32 {
    var n: u32 = 0;
    for (pixels) |p| n += @intFromBool(p < 200);
    return n;
}

/// A one-page PDF writing "HH" at 40 units in font `font`, with `objects` after it.
fn text_page(
    alloc: std.mem.Allocator,
    mode: u8,
    font: []const u8,
    objects: []const []const u8,
) ![]u8 {
    assert(mode <= 7);
    assert(font.len > 0);
    const show = "BT /F1 40 Tf {d} Tr 5 10 Td (HH) Tj ET";
    const content = try std.fmt.allocPrint(alloc, show, .{mode});
    const stream_format = "<< /Length {d} >>\nstream\n{s}\nendstream";
    const stream = try std.fmt.allocPrint(alloc, stream_format, .{ content.len, content });
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> >> >>",
        stream,
        font,
    });
    try bodies.appendSlice(alloc, objects);
    return pdf_document.test_pdf(alloc, bodies.items);
}

fn drawn(alloc: std.mem.Allocator, pdf: []const u8, stand_in: ?truetype.Info) ![]u8 {
    var fonts = try Fonts.init(alloc, stand_in);
    return drawn_with(alloc, pdf, &fonts);
}

fn drawn_with(alloc: std.mem.Allocator, pdf: []const u8, fonts: *Fonts) ![]u8 {
    var doc = try Document.open(alloc, pdf, "");
    const pixels = try alloc.alloc(u8, 100 * 60);
    const target: Page = .{ .buf = pixels, .width = 100, .height = 60, .stride = 100 };
    var r = try page_mod.Raster.init(alloc, target.width, target.height);
    try page_mod.draw(&doc, alloc, 0, target, .{ .d = -1, .f = 60 }, fonts, &r);
    assert(r.reach() == null); // Left empty, as the next draw needs it
    return pixels;
}

test "text is drawn from its embedded TrueType font, or the stand-in face, invisible text not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const stream_format = "<< /Length {d} >>\nstream\n{s}\nendstream";
    const program = try std.fmt.allocPrint(alloc, stream_format, .{ ttf.len, ttf });
    const embedded_font = "<< /Type /Font /Subtype /TrueType /BaseFont /Go " ++
        "/FirstChar 72 /LastChar 72 /Widths [700] /Encoding /WinAnsiEncoding " ++
        "/FontDescriptor 6 0 R >>";
    const descriptor = "<< /Type /FontDescriptor /FontName /Go /Flags 32 /FontFile2 7 0 R >>";
    const with_font = try text_page(alloc, 0, embedded_font, &.{ descriptor, program });
    const embedded_ink = ink(try drawn(alloc, with_font, null));
    try std.testing.expect(embedded_ink > 100); // Two big letters' worth
    const plain_font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica " ++
        "/Encoding /WinAnsiEncoding >>";
    const without = try text_page(alloc, 0, plain_font, &.{});
    try std.testing.expectEqual(@as(u32, 0), ink(try drawn(alloc, without, null)));
    const face = truetype.init(ttf).?;
    try std.testing.expect(ink(try drawn(alloc, without, face)) > 100);
    const invisible = try text_page(alloc, 3, embedded_font, &.{ descriptor, program });
    try std.testing.expectEqual(@as(u32, 0), ink(try drawn(alloc, invisible, null)));
}

test "fonts are kept from page to page, and let go of whole when their memory fills" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const stream_format = "<< /Length {d} >>\nstream\n{s}\nendstream";
    const program = try std.fmt.allocPrint(alloc, stream_format, .{ ttf.len, ttf });
    const embedded_font = "<< /Type /Font /Subtype /TrueType /BaseFont /Go " ++
        "/FirstChar 72 /LastChar 72 /Widths [700] /Encoding /WinAnsiEncoding " ++
        "/FontDescriptor 6 0 R >>";
    const descriptor = "<< /Type /FontDescriptor /FontName /Go /Flags 32 /FontFile2 7 0 R >>";
    const pdf = try text_page(alloc, 0, embedded_font, &.{ descriptor, program });
    // Drawn twice with room to keep the font: the second time from what was kept
    var roomy = try Fonts.init(alloc, null);
    const first = try drawn_with(alloc, pdf, &roomy);
    const kept = roomy.used();
    try std.testing.expect(kept > roomy.fonts_from + ttf.len); // The program, copied
    try std.testing.expectEqualSlices(u8, first, try drawn_with(alloc, pdf, &roomy));
    try std.testing.expectEqual(kept, roomy.used()); // Nothing read again
    // Room for the table alone: each page reads the font in its own memory, the same
    const table_only = try alloc.alloc(u8, roomy.fonts_from + @alignOf(u64)); // And alignment
    var cramped = try Fonts.init_in(table_only, try .init(alloc), null);
    try std.testing.expectEqualSlices(u8, first, try drawn_with(alloc, pdf, &cramped));
    try std.testing.expect(cramped.full);
    try std.testing.expectEqualSlices(u8, first, try drawn_with(alloc, pdf, &cramped));
}
