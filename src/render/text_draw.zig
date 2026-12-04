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
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;
const Matrix = text_state.Matrix;

/// A font as both its text and its glyphs, made once a page.
pub const Font = struct {
    text: text_font.Font,
    program: glyphs.Program,
};

pub const Fonts = struct {
    map: std.AutoHashMapUnmanaged(u32, *Font) = .empty,
    /// The face drawn for fonts with no program noface draws.
    stand_in: ?truetype.Info,

    /// The font a resource name gives, read the first time it's asked for.
    pub fn get(
        fonts: *Fonts,
        doc: *Document,
        resources: Dict,
        name: []const u8,
    ) pdf_document.Error!?*const Font {
        assert(name.len <= std.math.maxInt(u32));
        const dict_of_fonts = try doc.dict_of(resources.get("Font")) orelse return null;
        const ref = dict_of_fonts.get(name) orelse return null;
        if (ref == .ref) {
            if (fonts.map.get(ref.ref.num)) |f| return f;
        }
        const dict = try doc.dict_of(ref) orelse return null;
        const f = try doc.alloc.create(Font);
        f.text = try text_font.Font.of(doc, dict);
        f.program = try glyphs.Program.of(doc, dict, &f.text, fonts.stand_in);
        if (ref == .ref) try fonts.map.put(doc.alloc, ref.ref.num, f);
        assert(f.program.em > 0);
        return f;
    }
};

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
        const outline = try font.program.outline(d.pt.alloc, g);
        if (outline.len == 0) return;
        assert(font.program.em > 0); // As `glyphs.Program.of` makes it
        // Each glyph's path is cleared once filled, so the next starts empty
        assert(d.pt.glyph_path.points.items.len == 0);
        const em = 1 / font.program.em;
        const m = (Matrix{ .a = em, .d = em }).then(placed.trm);
        try trace(d.pt, outline, m);
        d.pt.glyph_path.fill(&d.pt.r);
        d.pt.paint_glyph(d.gs);
        d.pt.glyph_path.clear();
    }
};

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
    var doc = try Document.open(alloc, pdf, "");
    const pixels = try alloc.alloc(u8, 100 * 60);
    const target: Page = .{ .buf = pixels, .width = 100, .height = 60, .stride = 100 };
    try page_mod.draw(&doc, alloc, 0, target, .{ .d = -1, .f = 60 }, stand_in);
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
