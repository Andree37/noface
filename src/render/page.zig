//! A PDF page drawn in grays (ISO 32000-1, 8): its content walked with the graphics
//! state (pdf/walk.zig, as its text is read), each command the walk reads painted
//! through the painter (painter.zig): paths filled and stroked through the raster,
//! clipped by rectangles or masks, colours of any space taken as the gray an e-ink
//! panel shows, and pictures sampled through their transform (picture.zig). Text is
//! drawn by text_draw.zig; what this can't draw yet is passed over, never a crash.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_object = @import("../pdf/object.zig");
const text_state = @import("../pdf/text_state.zig");
const walk = @import("../pdf/walk.zig");
const pdf_text = @import("../pdf/text.zig");
const truetype = @import("../gfx/truetype.zig");
const text_draw = @import("text_draw.zig");
const letters = @import("letters.zig");
const Page = @import("../gfx/page.zig").Page;
const raster = @import("raster.zig");
const path_mod = @import("path.zig");
const color = @import("color.zig");
const picture = @import("picture.zig");
const painter_mod = @import("painter.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;
pub const Matrix = @import("../pdf/matrix.zig").Matrix;
pub const Raster = raster.Raster;
pub const Fonts = text_draw.Fonts;
const Point = raster.Point;
const Painter = painter_mod.Painter;
const Paint = painter_mod.Paint;
const Clip = painter_mod.Clip;

pub const Error = pdf_document.Error;

/// The rows of the band a raster made to draw a reader's pages holds (raster.zig): as
/// tall as the largest letter kept (letters.zig), drawn at the raster's top, so each
/// is filled in one band. A page's taller shapes are filled in more bands, each pixel
/// the same as in one band of the whole screen, which took several times the memory.
pub const raster_rows: u32 = letters.letter_side_max;

/// The graphics state as a page is drawn: the walk's (pdf/walk.zig), in fonts that keep
/// their glyphs' outlines as they're first drawn, and how it paints.
pub const State = walk.Graphics(text_draw.Font, Paint);

/// Draws page `page_index` of `doc` into `target`, the page's units turned into the
/// target's pixels by `device` (the reader's fit, zoom and rotation), on white. Text
/// is drawn in `fonts`, those not yet kept read into the page's memory, `work`.
/// Shapes are filled in `r`, which must hold a row of the target's width, and is left
/// empty again for the next draw. The page's characters are put in `collector`, when
/// given, by the walk `pdf_text.chars` reads them by: all of them once it returns,
/// some of them when it fails.
pub fn draw(
    doc: *Document,
    work: std.mem.Allocator,
    page_index: u32,
    target: Page,
    device: Matrix,
    fonts: *text_draw.Fonts,
    shape_raster: *raster.Raster,
    collector: ?*walk.Collector,
) Error!void {
    assert(page_index < doc.pages.len);
    assert(target.holds_rows());
    // What fonts this page reads but can't keep live in its memory, alone
    fonts.start_page();
    for (0..target.height) |y| @memset(target.buf[y * target.stride ..][0..target.width], 255);
    shape_raster.resize(target.width, target.height);
    // Every shape drawn whole, as `Raster.draw` draws them: empty for the next draw
    defer assert(shape_raster.between_shapes());
    var drawing: Drawing = .{
        .doc = doc,
        .painter = .init(target, shape_raster, work),
        .fonts = fonts,
    };
    const page = doc.pages[page_index];
    const whole: Clip = .{ .x0 = 0, .y0 = 0, .x1 = target.width, .y1 = target.height };
    const stream = try walk.page_contents(doc, work, page);
    const graphics: State = .{ .ctm = device, .paint = .{ .clip = whole } };
    try walk.walk(doc, work, &drawing, collector, stream, page.resources, graphics);
}

/// The walk's sink (pdf/walk.zig) as a page is drawn: its fonts, and what it paints
/// through.
const Drawing = struct {
    doc: *Document,
    painter: Painter,
    /// The fonts lent by whoever draws, kept from page to page.
    fonts: *text_draw.Fonts,
    /// The fonts this page reads that aren't kept, in its memory: each read once a page.
    page_fonts: std.AutoHashMapUnmanaged(FontName, *text_draw.Font) = .empty,

    /// How a page's resources name a font: by reference, or by the address of the
    /// dictionary given in place, which the page reads once.
    const FontName = union(enum) { ref: u32, dict: usize }; // usize: an address

    /// The font `named` gives, read the first time it's asked for: kept, or this page's.
    pub fn font(d: *Drawing, named: Object) Error!?*text_draw.Font {
        const name: FontName = switch (named) {
            .ref => |r| .{ .ref = r.num },
            .dict => |dict| .{ .dict = @intFromPtr(dict.entries.ptr) },
            .null, .boolean, .integer, .real, .name, .string, .array => return null, // No font
        };
        if (d.page_fonts.get(name)) |f| return f;
        const f = try d.fonts.get(d.doc, d.painter.work, named) orelse return null;
        switch (f.lifetime) {
            .kept => {},
            .page => try d.page_fonts.putNoClobber(d.painter.work, name, f),
        }
        assert(f.program.em > 0);
        return f;
    }

    /// A glyph placed, drawn in its font; nothing with no font set.
    pub fn glyph(d: *Drawing, graphics: *const State, placed: text_state.Placed) Error!void {
        const set_in = graphics.font orelse return;
        assert(graphics.text.mode <= 7);
        assert(set_in.program.em > 0); // As its program is read
        const set: text_draw.Setting = .{
            .font = set_in,
            .mode = graphics.text.mode,
            .ctm = graphics.ctm,
            .paint = &graphics.paint,
        };
        try text_draw.draw(&d.painter, d.fonts, set, placed);
    }

    /// What the content asks drawn or set, each command whole.
    pub fn command(d: *Drawing, graphics: *State, resources: Dict, c: walk.Command) Error!void {
        const painter = &d.painter;
        const state = &graphics.paint;
        const ctm = graphics.ctm;
        assert(painter.raster.between_shapes()); // The raster is left empty after each shape
        switch (c) {
            .move_to => |at| try painter.path.move_to(painter.work, in_device(ctm, at)),
            .line_to => |at| try painter.path.line_to(painter.work, in_device(ctm, at)),
            .curve_to => |curve| try curve_to(painter, ctm, curve),
            .rectangle => |rect| try rectangle(painter, ctm, rect),
            .close => painter.path.close(),
            .clip => |rule| painter.pending_clip = rule_of(rule),
            .painting => |painting| try paint(painter, state, ctm, painting),
            .line_width => |width| state.line_width = width,
            .line_cap => |cap| state.cap = cap_of(cap),
            .line_join => |join| state.join = join_of(join),
            .miter_limit => |limit| state.miter_limit = limit,
            .dash => |dash| set_dash(state, dash.lengths, dash.phase),
            .graphics_state => |name| try ext_state(d.doc, state, resources, name),
            .color => |set| set_color(state, set),
            .color_space => |set| try set_color_space(d, state, resources, set.target, set.name),
            .image => |s| try picture.draw_image(painter, d.doc, ctm, state, resources, s),
            .inline_image => |i| try picture.draw_inline(painter, d.doc, ctm, state, resources, i),
        }
        assert(painter.raster.between_shapes());
    }
};

/// A point of user space as the device's: through the current transformation.
fn in_device(ctm: Matrix, at: walk.Point) Point {
    const device_point = ctm.apply(at.x, at.y);
    return .{ .x = device_point[0], .y = device_point[1] };
}

/// The raster's fill rule for a rule the content names.
fn rule_of(rule: walk.Rule) raster.Rule {
    return switch (rule) {
        .nonzero => .nonzero,
        .even_odd => .even_odd,
    };
}

/// `c`, `v` and `y` (8.5.2.2): `v`'s first control point the current point, where the
/// path is; a curve with no start begins one at its end.
fn curve_to(painter: *Painter, ctm: Matrix, curve: walk.Curve) error{OutOfMemory}!void {
    const second = in_device(ctm, curve.control_second);
    const to = in_device(ctm, curve.to);
    const current = painter.path.current orelse second;
    const first = if (curve.control_first) |at| in_device(ctm, at) else current;
    try painter.path.curve_to(painter.work, first, second, to);
}

/// `re`: a closed subpath of the rectangle's corners in turn, through the transform,
/// kept as a rectangle by the path.
fn rectangle(painter: *Painter, ctm: Matrix, rect: walk.Rectangle) error{OutOfMemory}!void {
    const count = painter.path.contours.items.len;
    try painter.path.rectangle(painter.work, .{
        in_device(ctm, .{ .x = rect.x, .y = rect.y }),
        in_device(ctm, .{ .x = rect.x + rect.width, .y = rect.y }),
        in_device(ctm, .{ .x = rect.x + rect.width, .y = rect.y + rect.height }),
        in_device(ctm, .{ .x = rect.x, .y = rect.y + rect.height }),
    });
    assert(painter.path.current != null); // Closed back to its corner
    assert(painter.path.contours.items.len == count + 1);
}

/// The painting operators (8.5.3): fill, stroke, both, or neither; then any clip the
/// path asked for, and the path is done.
fn paint(
    painter: *Painter,
    state: *Paint,
    ctm: Matrix,
    painting: walk.Painting,
) error{OutOfMemory}!void {
    if (painting.close) painter.path.close();
    if (painting.fill) |rule| {
        try painter.fill(rule_of(rule), state.fill, state.fill_alpha, state.clip);
    }
    if (painting.stroke) {
        var dashes: [path_mod.dash_max]f32 = undefined;
        const style = stroke_of(state, ctm, &dashes);
        try painter.stroke(style, state.stroke, state.stroke_alpha, state.clip);
    }
    if (painter.pending_clip) |rule| state.clip = try painter.clip_to(state.clip, rule);
    painter.pending_clip = null;
    painter.path.clear();
    assert(painter.path.contours.items.len == 0);
    assert(painter.raster.between_shapes());
}

/// The stroke's style in pixels: the line width through the transform's scale, a
/// hairline (width 0, or thinner than a pixel) drawn a pixel wide. Its dashes are put
/// in the caller's `dashes`, which it borrows.
fn stroke_of(
    state: *const Paint,
    ctm: Matrix,
    dashes: *[path_mod.dash_max]f32,
) path_mod.Stroke {
    const scale = @sqrt(@abs(ctm.a * ctm.d - ctm.b * ctm.c));
    for (dashes[0..state.dash_count], state.dashes[0..state.dash_count]) |*d, src| {
        d.* = src * scale;
    }
    const width = state.line_width * scale;
    assert(state.dash_count <= path_mod.dash_max);
    const stroke: path_mod.Stroke = .{
        .width = if (width >= 1) width else 1,
        .cap = state.cap,
        .join = state.join,
        .miter_limit = state.miter_limit,
        .dashes = dashes[0..state.dash_count],
        .phase = state.dash_phase * scale,
    };
    assert(stroke.width >= 1); // A hairline is a pixel wide
    return stroke;
}

/// A colour set (8.6.8): its space a device space the operator names, or the target's
/// own, and the gray its components make in it.
fn set_color(state: *Paint, set: walk.Color) void {
    const space = switch (set.target) {
        .fill => &state.fill_space,
        .stroke => &state.stroke_space,
    };
    const gray = switch (set.target) {
        .fill => &state.fill,
        .stroke => &state.stroke,
    };
    if (set.space) |named| space.* = switch (named) {
        .gray => .gray,
        .rgb => .rgb,
        .cmyk => .cmyk,
    };
    gray.* = color.of(space.*, set.components);
    if (set.space != null) assert(space.* != .indexed); // A device space, named
    assert(space.components() <= color.components_max);
}

/// `cs` and `CS` (8.6.8): the space the resources name, or a device space by name, its
/// initial colour with it.
fn set_color_space(
    d: *Drawing,
    state: *Paint,
    resources: Dict,
    target: walk.Target,
    name: Object,
) Error!void {
    const space = try color.named(d.doc, d.painter.work, resources, name);
    assert(space.components() >= 1);
    assert(space.components() <= color.components_max);
    switch (target) {
        .fill => {
            state.fill_space = space;
            state.fill = color.initial(space);
        },
        .stroke => {
            state.stroke_space = space;
            state.stroke = color.initial(space);
        },
    }
}

fn set_dash(state: *Paint, array: Object, phase: f32) void {
    state.dash_count = 0;
    state.dash_phase = phase;
    if (array != .array or array.array.len > path_mod.dash_max) return;
    for (array.array) |d| {
        assert(state.dash_count < path_mod.dash_max);
        state.dashes[state.dash_count] = @floatCast(d.number() orelse 0);
        state.dash_count += 1;
    }
    assert(state.dash_count <= path_mod.dash_max);
}

/// An `ExtGState` (8.4.5): its line style and its constant opacities.
// Assertions: it only reads the file's own dictionary; set_dash checks the dashes.
fn ext_state(doc: *Document, state: *Paint, resources: Dict, name: []const u8) Error!void {
    const states = try doc.dict_of(resources.get("ExtGState")) orelse return;
    const d = try doc.dict_of(states.get(name)) orelse return;
    if (d.get("LW")) |v| {
        const width = (try doc.deref(v)).number() orelse painter_mod.line_width_default;
        state.line_width = @floatCast(@max(width, 0));
    }
    if (d.get("LC")) |v| state.cap = cap_of((try doc.deref(v)).number() orelse 0);
    if (d.get("LJ")) |v| state.join = join_of((try doc.deref(v)).number() orelse 0);
    if (d.get("CA")) |v| state.stroke_alpha = opacity(try doc.deref(v));
    if (d.get("ca")) |v| state.fill_alpha = opacity(try doc.deref(v));
    if (d.get("D")) |v| {
        const dash = try doc.deref(v);
        if (dash == .array and dash.array.len == 2) {
            set_dash(state, dash.array[0], @floatCast(dash.array[1].number() orelse 0));
        }
    }
}

fn opacity(o: Object) f32 {
    const v = o.number() orelse return 1;
    return @floatCast(std.math.clamp(v, 0, 1));
}

/// A line cap's number (8.4.3.3): 1 round, 2 square, any other butt.
fn cap_of(v: f64) path_mod.Cap {
    if (v == 1) return .round;
    if (v == 2) return .square;
    return .butt;
}

/// A line join's number (8.4.3.4): 1 round, 2 bevel, any other miter.
fn join_of(v: f64) path_mod.Join {
    if (v == 1) return .round;
    if (v == 2) return .bevel;
    return .miter;
}

/// A page of the test PDFs drawn into pixels, `size` square at one pixel a unit.
fn test_draw(alloc: std.mem.Allocator, page_content: []const u8, size: u32) ![]u8 {
    assert(size > 0);
    const stream = try std.fmt.allocPrint(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{
        page_content.len, page_content,
    });
    const pdf = try pdf_document.test_pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 40 40] /Contents 4 0 R " ++
            "/Resources << /XObject << /Im 5 0 R >> /ColorSpace << /Self 6 0 R >> >> >>",
        stream,
        "<< /Type /XObject /Subtype /Image /Width 2 /Height 1 /BitsPerComponent 8 " ++
            "/ColorSpace /DeviceGray /Length 2 >>\nstream\n\x00\xff\nendstream",
        "[/Indexed 6 0 R 255 <00>]",
    });
    var doc = try Document.open(alloc, pdf, "");
    const pixels = try alloc.alloc(u8, size * size);
    const target: Page = .{ .buf = pixels, .width = size, .height = size, .stride = size };
    // The page's units to pixels: y flipped, as a page's y runs up and the screen's down
    const scale: f32 = @as(f32, @floatFromInt(size)) / 40;
    const to_device: Matrix = .{ .a = scale, .d = -scale, .f = @floatFromInt(size) };
    var r = try Raster.init(alloc, size, size);
    var fonts = try Fonts.init(alloc, null);
    try draw(&doc, alloc, 0, target, to_device, &fonts, &r, null);
    assert(pixels.len == @as(u64, size) * size);
    return pixels;
}

fn pixel_at(pixels: []const u8, size: u32, x: u32, y: u32) u8 {
    return pixels[y * size + x];
}

test "a page's fills, strokes, clip and picture land where its content puts them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A gray square, a black line across, then a picture clipped to its left half
    const content = "0.5 g 0 0 20 20 re f 0 G 2 w 0 30 m 40 30 l S " ++
        "q 20 20 10 10 re W n 20 0 0 10 20 20 cm /Im Do Q";
    const pixels = try test_draw(alloc, content, 40);
    try std.testing.expectEqual(@as(u8, 128), pixel_at(pixels, 40, 5, 35)); // The square, y flipped
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 25, 35)); // Beside it, white
    try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 40, 10, 10)); // On the line
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 10, 5)); // Above it
    // The picture's black half, then its white half clipped away
    try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 40, 25, 15));
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 35, 15));
}

test "a page filling in an indexed space built on itself draws, refused, not read forever" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Once, setting the colour read the space inside itself until the stack ran out
    const pixels = try test_draw(arena.allocator(), "/Self cs 0 sc 0 0 20 20 re f", 40);
    try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 40, 5, 35)); // As gray, black
}

test "a bowtie clips to its two triangles, never to the box its corners sit on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Once, any four points on a box's corners were taken for the box: the bowtie
    // clipped nothing away
    const content = "0 0 m 10 10 l 10 0 l 0 10 l h W n 0 g 0 0 10 10 re f";
    const pixels = try test_draw(arena.allocator(), content, 40);
    try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 40, 1, 34)); // Its left triangle
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 5, 38)); // Between the two
}

test "a page of thousands of lines dashed a thousandth of a unit draws in bounded time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Once, each line was cut into up to 4096 dashes for each band of the page, a draw
    // taking seconds, and past those the pattern went wrong. Its dashes now pass the
    // most edges a shape holds in milliseconds, and that shape alone is passed over
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "[0.001 0.001] 0 d 0.1 w ");
    const lines = 3000;
    for (0..lines) |i| try content.print(alloc, "0 {d} m 40 {d} l ", .{ i % 40, i * 7 % 40 });
    try content.appendSlice(alloc, "S 0 g 0 0 10 10 re f");
    const pixels = try test_draw(alloc, content.items, 40);
    // The lines passed over, the square after them drawn
    try std.testing.expectEqual(@as(u8, 255), pixel_at(pixels, 40, 20, 20));
    try std.testing.expectEqual(@as(u8, 0), pixel_at(pixels, 40, 5, 35));
}

test "random content draws safely" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x706167);
    const inline_picture = "BI /W 1 /H 1 /BPC 8 /CS /G ID \x80 EI";
    const words = [_][]const u8{
        "q",  "Q",  "1",              "0",  "-5",           "100", "0.5", "re",
        "m",  "l",  "c",              "h",  "f",            "S",   "B*",  "W",
        "n",  "cm", "g",              "rg", "k",            "w",   "d",   "[2 1]",
        "J",  "j",  "/Im",            "Do", inline_picture, "v",   "y",   "/Self",
        "cs", "sc", "1 0 0 1 3 4 cm", "s",  "b*",           "W*",
    };
    for (0..200) |_| {
        var content: std.ArrayList(u8) = .empty;
        for (0..40) |_| {
            try content.appendSlice(alloc, words[prng.random().uintLessThan(usize, words.len)]);
            try content.append(alloc, ' ');
        }
        _ = try test_draw(alloc, content.items, 16);
    }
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
    assert(doc.pages.len == 1); // As `text_page` makes it
    const pixels = try alloc.alloc(u8, 100 * 60);
    const target: Page = .{ .buf = pixels, .width = 100, .height = 60, .stride = 100 };
    var r = try Raster.init(alloc, target.width, target.height);
    try draw(&doc, alloc, 0, target, .{ .d = -1, .f = 60 }, fonts, &r, null);
    assert(r.between_shapes()); // Left empty, as the next draw needs it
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
    var no_face = try Fonts.init(alloc, null);
    try std.testing.expectEqual(@as(u32, 0), ink(try drawn_with(alloc, without, &no_face)));
    try std.testing.expect(!no_face.stand_in_drawn); // None given, none drawn
    const face = truetype.init(ttf).?;
    var own = try Fonts.init(alloc, face);
    try std.testing.expect(ink(try drawn_with(alloc, with_font, &own)) > 100);
    try std.testing.expect(!own.stand_in_drawn); // Its own program drawn
    var standing = try Fonts.init(alloc, face);
    try std.testing.expect(ink(try drawn_with(alloc, without, &standing)) > 100);
    try std.testing.expect(standing.stand_in_drawn);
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

test "a font that can't be kept is read once a page however often the page sets it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const stream_format = "<< /Length {d} >>\nstream\n{s}\nendstream";
    const program = try std.fmt.allocPrint(alloc, stream_format, .{ ttf.len, ttf });
    const font = "<< /Type /Font /Subtype /TrueType /BaseFont /Go /FirstChar 72 " ++
        "/LastChar 72 /Widths [700] /Encoding /WinAnsiEncoding /FontDescriptor 5 0 R >>";
    const descriptor = "<< /Type /FontDescriptor /FontName /Go /Flags 32 /FontFile2 6 0 R >>";
    // Once, past the kept fonts' table, each `Tf` read and unpacked the font again
    var work_used: [2]u64 = undefined;
    for (&work_used, [_]u32{ 1, 40 }) |*used, sets| {
        var content: std.ArrayList(u8) = .empty;
        for (0..sets) |_| try content.appendSlice(alloc, "BT /F1 40 Tf 5 10 Td (H) Tj ET ");
        const pdf = try pdf_document.test_pdf(alloc, &.{
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 60] /Contents 7 0 R " ++
                "/Resources << /Font << /F1 4 0 R >> >> >>",
            font,
            descriptor,
            program,
            try std.fmt.allocPrint(alloc, stream_format, .{ content.items.len, content.items }),
        });
        var doc = try Document.open(alloc, pdf, "");
        // Room for the fonts' table alone: each font this page's
        const roomy = try Fonts.init(alloc, null);
        const table_only = try alloc.alloc(u8, roomy.fonts_from + @alignOf(u64));
        var fonts = try Fonts.init_in(table_only, try .init(alloc), null);
        const pixels = try alloc.alloc(u8, 100 * 60);
        const target: Page = .{ .buf = pixels, .width = 100, .height = 60, .stride = 100 };
        var r = try Raster.init(alloc, target.width, target.height);
        const work_memory = try alloc.alloc(u8, 4 << 20);
        var work = std.heap.FixedBufferAllocator.init(work_memory);
        try draw(&doc, work.allocator(), 0, target, .{ .d = -1, .f = 60 }, &fonts, &r, null);
        try std.testing.expect(fonts.full); // Not kept
        used.* = work.end_index;
    }
    // Forty sets of it take a few operands more than one, never forty fonts' programs
    try std.testing.expect(work_used[1] < work_used[0] + ttf.len);
}

test "a page that runs out of memory partway keeps no letter it didn't draw" {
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
    const want = try drawn(alloc, pdf, null);
    var doc = try Document.open(alloc, pdf, "");
    const pixels = try alloc.alloc(u8, 100 * 60);
    const target: Page = .{ .buf = pixels, .width = 100, .height = 60, .stride = 100 };
    const device: Matrix = .{ .d = -1, .f = 60 };
    var r = try Raster.init(alloc, target.width, target.height);
    // The page's memory runs out at each of its requests in turn, its font kept and
    // its letters drawn anew each time: once, a letter was kept before it was traced,
    // and when tracing ran out it stayed kept blank, missing from every page after
    var fonts = try Fonts.init(alloc, null);
    try draw(&doc, alloc, 0, target, device, &fonts, &r, null);
    var failures: u32 = 0;
    for (0..1 << 12) |fail_index| {
        fonts.letters.empty();
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const work = failing.allocator();
        draw(&doc, work, 0, target, device, &fonts, &r, null) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            failures += 1;
            try draw(&doc, alloc, 0, target, device, &fonts, &r, null);
            try std.testing.expectEqualSlices(u8, want, pixels);
            continue;
        };
        break; // Drawn whole: every request it makes was met
    } else return error.NeverDrawn;
    try std.testing.expect(failures > 0);
}

const TestPdf = struct { data: []const u8, password: []const u8 };

/// Every PDF the tests read, each with a password that opens it ("user" for those
/// locked to open, none for the rest).
const test_pdfs = [_]TestPdf{
    .{ .data = @embedFile("../pdf/testdata/plain.pdf"), .password = "" },
    .{ .data = @embedFile("../testdata/pages.pdf"), .password = "" },
    .{ .data = @embedFile("../testdata/locked.pdf"), .password = "user" },
    .{ .data = @embedFile("../pdf/testdata/rc4_40_owner.pdf"), .password = "" },
    .{ .data = @embedFile("../pdf/testdata/rc4_40_user.pdf"), .password = "user" },
    .{ .data = @embedFile("../pdf/testdata/rc4_128_owner.pdf"), .password = "" },
    .{ .data = @embedFile("../pdf/testdata/rc4_128_user.pdf"), .password = "user" },
    .{ .data = @embedFile("../pdf/testdata/aes_128_owner.pdf"), .password = "" },
    .{ .data = @embedFile("../pdf/testdata/aes_128_user.pdf"), .password = "user" },
    .{ .data = @embedFile("../pdf/testdata/aes_256_owner.pdf"), .password = "" },
    .{ .data = @embedFile("../pdf/testdata/aes_256_user.pdf"), .password = "user" },
};

test "the characters collected as a page is drawn are the page's text's, to the bit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ttf = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const face = truetype.init(ttf).?;
    // Drawn small and large, turned and moved, as a device may place a page: what's
    // collected is in the page's own units whatever the device
    const devices = [_]Matrix{
        .{ .a = 0.5, .d = -0.5, .f = 400 },
        .{ .a = 0, .b = 1.3, .c = 1.3, .d = 0, .e = -7.25, .f = 3.5 },
    };
    // And a page drawing text through the state a page's text is read with: saved and
    // restored, moved by `cm`, set in forms with their own matrix, kerned, scaled,
    // raised, invisible, with no font and with a font no program draws
    const show = "BT /F1 12 Tf 72 700 Td (Hello) Tj 3 Tr ( hidden) Tj 0 Tr ET " ++
        "q 0.5 0.2 -0.2 0.5 100 300 cm BT /F1 9 Tf 150 Tz 2 Ts 1 2 Td " ++
        "[(Ke) -120 (rned) 400 (gap)] TJ 14 TL T* (next) ' ET /X1 Do Q " ++
        "BT /F9 10 Tf (no font) Tj ET q 1 0 0 1 10 10 cm /X1 Do Q";
    const stream_format = "<< /Length {d} >>\nstream\n{s}\nendstream";
    const stream = try std.fmt.allocPrint(alloc, stream_format, .{ show.len, show });
    const form = "BT /F1 10 Tf 0 0 Td (form) Tj ET";
    const form_object = try std.fmt.allocPrint(alloc, "<< /Type /XObject /Subtype /Form " ++
        "/BBox [0 0 100 100] /Matrix [0 1 -1 0 30 40] /Length {d} >>\nstream\n{s}\nendstream", .{
        form.len, form,
    });
    const state_page = try pdf_document.test_pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> /XObject << /X1 6 0 R >> >> >>",
        stream,
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>",
        form_object,
    });
    var pdfs: [test_pdfs.len + 1]TestPdf = undefined;
    @memcpy(pdfs[0..test_pdfs.len], &test_pdfs);
    pdfs[test_pdfs.len] = .{ .data = state_page, .password = "" };
    var counted: u64 = 0;
    for (pdfs) |t| {
        var doc = try Document.open(alloc, t.data, t.password);
        const pixels = try alloc.alloc(u8, 300 * 400);
        const target: Page = .{ .buf = pixels, .width = 300, .height = 400, .stride = 300 };
        const plain = try alloc.alloc(u8, pixels.len);
        const plain_target: Page = .{ .buf = plain, .width = 300, .height = 400, .stride = 300 };
        var r = try Raster.init(alloc, target.width, raster_rows);
        var fonts = try Fonts.init(alloc, face);
        for (doc.pages, 0..) |p, i| {
            const want = try pdf_text.chars(&doc, alloc, p);
            counted += want.len;
            for (devices) |device| {
                var collector: pdf_text.Collector = .{ .alloc = alloc };
                try draw(&doc, alloc, @intCast(i), target, device, &fonts, &r, &collector);
                // Collecting takes nothing from the drawing: the same pixels without it
                const index: u32 = @intCast(i);
                try draw(&doc, alloc, index, plain_target, device, &fonts, &r, null);
                try std.testing.expectEqualSlices(u8, pixels, plain);
                // To the bit: the same characters, in the same order, at the same places,
                // as both are made by the same steps on the same numbers
                const got = collector.list.items;
                try std.testing.expectEqual(want.len, got.len);
                for (want, got) |w, g| {
                    try std.testing.expectEqual(w.code_point, g.code_point);
                    const want_box = [5]f32{ w.x0, w.y0, w.x1, w.y1, w.size };
                    const got_box = [5]f32{ g.x0, g.y0, g.x1, g.y1, g.size };
                    for (want_box, got_box) |a, b| {
                        try std.testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
                    }
                }
            }
        }
    }
    try std.testing.expect(counted > 0);
}
