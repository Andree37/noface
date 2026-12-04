//! A page's text and where each character sits (ISO 32000-1, 9.4): its content stream
//! read with the graphics and text state, each glyph placed through the text and
//! current transformation matrices, and the page's characters joined into text with
//! spaces and line ends where the gaps between them fall. Boxes are in the page's own
//! units, y up, as the content stream gives them; the reader turns them into screen
//! places. Pictures, paths and colour are the renderer's and are passed over here.
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");
const content = @import("content.zig");
const document = @import("document.zig");
const text_font = @import("text_font.zig");
const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;

/// Forms drawn inside forms this deep at most: deeper ones are passed over.
const forms_depth_max = 8;
/// Graphics states saved (`q`) at once, at most; past it a `q` saves nothing.
const saved_max = 64;
/// The most a page's content stream may hold once unpacked.
const content_size_max = 32 << 20;
/// A gap wider than this share of the font size between two characters on a line is a
/// space between words.
const space_gap = 0.25;
/// A baseline moved by more than this share of the font size starts a new line.
const line_gap = 0.5;

/// A 2D affine matrix [a b c d e f] (8.3.4): x' = a x + c y + e, y' = b x + d y + f.
pub const Matrix = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f32 = 0,
    f: f32 = 0,

    /// `m` then `n`: a point through `m` first.
    // Assertions: arithmetic on the file's own numbers, which may be anything finite.
    pub fn then(m: Matrix, n: Matrix) Matrix {
        return .{
            .a = m.a * n.a + m.b * n.c,
            .b = m.a * n.b + m.b * n.d,
            .c = m.c * n.a + m.d * n.c,
            .d = m.c * n.b + m.d * n.d,
            .e = m.e * n.a + m.f * n.c + n.e,
            .f = m.e * n.b + m.f * n.d + n.f,
        };
    }

    pub fn apply(m: Matrix, x: f32, y: f32) [2]f32 {
        return .{ m.a * x + m.c * y + m.e, m.b * x + m.d * y + m.f };
    }

    fn of(o: []const Object) ?Matrix {
        if (o.len != 6) return null;
        var v: [6]f32 = undefined;
        for (o, &v) |item, *out| out.* = @floatCast(item.number() orelse return null);
        return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
    }
};

/// One character placed on the page: its box in page units, y up.
pub const Char = struct {
    code_point: u21,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    size: f32, // Its height on the page, the font size as drawn
};

/// What the content stream's text state holds (9.3).
const TextState = struct {
    font: ?*const text_font.Font = null,
    size: f32 = 0,
    char_spacing: f32 = 0, // Tc
    word_spacing: f32 = 0, // Tw
    scale: f32 = 1, // Tz, as a share
    leading: f32 = 0, // TL
    rise: f32 = 0, // Ts
};

const Graphics = struct {
    ctm: Matrix = .{},
    text: TextState = .{},
};

/// The page's characters in the order the content stream draws them.
pub fn chars(doc: *Document, page: document.Page) document.Error![]const Char {
    var out: std.ArrayList(Char) = .empty;
    var fonts: FontCache = .{};
    const contents = try page_contents(doc, page);
    try walk(doc, &out, &fonts, contents, page.resources, .{});
    return out.items;
}

/// The page's content streams, joined: `/Contents` may be one stream or an array.
fn page_contents(doc: *Document, page: document.Page) document.Error![]const u8 {
    const c = page.dict.get("Contents") orelse return "";
    const refs: []const Object = switch (c) {
        .ref => &.{c},
        .array => |a| a,
        else => return "",
    };
    var joined: std.ArrayList(u8) = .empty;
    assert(refs.len <= std.math.maxInt(u32));
    for (refs) |r| {
        if (r != .ref) continue;
        const s = try doc.stream(r.ref) orelse continue;
        const d = doc.decoded(s, content_size_max) catch continue; // A broken part: the rest
        if (d.undecoded != null) continue;
        try joined.appendSlice(doc.alloc, d.bytes);
        try joined.append(doc.alloc, '\n'); // Streams join between tokens, never inside one
        assert(joined.items[joined.items.len - 1] == '\n');
    }
    return joined.items;
}

/// The fonts a page names, made once each.
const FontCache = struct {
    map: std.AutoHashMapUnmanaged(u32, *text_font.Font) = .empty,

    fn get(
        cache: *FontCache,
        doc: *Document,
        resources: Dict,
        name: []const u8,
    ) document.Error!?*const text_font.Font {
        assert(name.len <= std.math.maxInt(u32));
        const fonts = try doc.dict_of(resources.get("Font")) orelse return null;
        const ref = fonts.get(name) orelse return null;
        if (ref == .ref) {
            if (cache.map.get(ref.ref.num)) |f| return f;
        }
        const dict = try doc.dict_of(ref) orelse return null;
        const f = try doc.alloc.create(text_font.Font);
        f.* = try text_font.Font.of(doc, dict);
        assert(f.widths.simple.len == 256);
        if (ref == .ref) try cache.map.put(doc.alloc, ref.ref.num, f);
        return f;
    }
};

/// A content stream being read: its operators, resources and the state saved by `q`.
const Frame = struct {
    reader: content.Reader,
    resources: Dict,
    gs: Graphics,
    saved: [saved_max]Graphics = undefined,
    depth: u32 = 0,
    tm: Matrix = .{}, // The text matrix and the line's start (Tlm)
    tlm: Matrix = .{},
};

/// The content `stream` with `resources`, forms inside it read in turn on a stack of
/// fixed depth.
fn walk(
    doc: *Document,
    out: *std.ArrayList(Char),
    fonts: *FontCache,
    stream: []const u8,
    resources: Dict,
    gs: Graphics,
) document.Error!void {
    var frames: [forms_depth_max]Frame = undefined;
    frames[0] = .{ .reader = .init(stream), .resources = resources, .gs = gs };
    var depth: u32 = 1;
    assert(out.items.len <= std.math.maxInt(u32));
    // Each turn reads one operator of the top stream; a stream has fewer than its bytes
    for (0..content_size_max) |_| {
        if (depth == 0) return;
        const f = &frames[depth - 1];
        const op = try f.reader.next(doc.alloc) orelse {
            depth -= 1;
            continue;
        };
        assert(depth <= forms_depth_max);
        if (std.mem.eql(u8, op.name, "Do") and depth < forms_depth_max) {
            if (try form(doc, f, op)) |next| {
                frames[depth] = next;
                depth += 1;
            }
            continue;
        }
        try operate(doc, out, fonts, f, op);
    }
}

/// The form `Do` names, as a frame to read with its own resources and matrix; null for
/// a picture or anything else.
fn form(doc: *Document, f: *Frame, op: content.Op) document.Error!?Frame {
    assert(std.mem.eql(u8, op.name, "Do"));
    if (op.operands.len != 1) return null;
    const name = op.operands[0].as_name() orelse return null;
    const xobjects = try doc.dict_of(f.resources.get("XObject")) orelse return null;
    const ref = xobjects.get(name) orelse return null;
    if (ref != .ref) return null;
    const s = try doc.stream(ref.ref) orelse return null;
    const subtype = (s.dict.get("Subtype") orelse return null).as_name() orelse return null;
    if (!std.mem.eql(u8, subtype, "Form")) return null;
    const d = doc.decoded(s, content_size_max) catch return null;
    var gs = f.gs;
    if (s.dict.get("Matrix")) |m| {
        const v = try doc.deref(m);
        const fm: ?Matrix = if (v == .array) Matrix.of(v.array) else null;
        if (fm) |matrix| gs.ctm = matrix.then(gs.ctm);
    }
    const resources = try doc.dict_of(s.dict.get("Resources")) orelse f.resources;
    assert(d.bytes.len <= content_size_max or d.undecoded != null);
    return .{ .reader = .init(d.bytes), .resources = resources, .gs = gs };
}

/// One operator's effect on the state, and the characters a text-showing one places.
fn operate(
    doc: *Document,
    out: *std.ArrayList(Char),
    fonts: *FontCache,
    f: *Frame,
    op: content.Op,
) document.Error!void {
    const n = op.name;
    const o = op.operands;
    const t = &f.gs.text;
    assert(n.len > 0);
    assert(o.len <= content.operands_max);
    if (eq(n, "q")) {
        if (f.depth < saved_max) f.saved[f.depth] = f.gs;
        f.depth += 1;
    } else if (eq(n, "Q")) {
        if (f.depth > 0) f.depth -= 1;
        if (f.depth < saved_max) f.gs = f.saved[f.depth];
    } else if (eq(n, "cm")) {
        if (Matrix.of(o)) |m| f.gs.ctm = m.then(f.gs.ctm);
    } else if (eq(n, "BT")) {
        f.tm = .{};
        f.tlm = .{};
    } else if (eq(n, "Tf") and o.len == 2) {
        t.font = try fonts.get(doc, f.resources, o[0].as_name() orelse "");
        t.size = @floatCast(o[1].number() orelse 0);
    } else if (eq(n, "Tc") and o.len == 1) {
        t.char_spacing = @floatCast(o[0].number() orelse 0);
    } else if (eq(n, "Tw") and o.len == 1) {
        t.word_spacing = @floatCast(o[0].number() orelse 0);
    } else if (eq(n, "Tz") and o.len == 1) {
        t.scale = @floatCast((o[0].number() orelse 100) / 100);
    } else if (eq(n, "TL") and o.len == 1) {
        t.leading = @floatCast(o[0].number() orelse 0);
    } else if (eq(n, "Ts") and o.len == 1) {
        t.rise = @floatCast(o[0].number() orelse 0);
    } else try move_or_show(doc.alloc, out, f, op);
}

/// The text-positioning and text-showing operators (9.4.2, 9.4.3).
fn move_or_show(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(Char),
    f: *Frame,
    op: content.Op,
) document.Error!void {
    const n = op.name;
    const o = op.operands;
    assert(n.len > 0);
    assert(o.len <= content.operands_max);
    if ((eq(n, "Td") or eq(n, "TD")) and o.len == 2) {
        const tx: f32 = @floatCast(o[0].number() orelse 0);
        const ty: f32 = @floatCast(o[1].number() orelse 0);
        if (eq(n, "TD")) f.gs.text.leading = -ty;
        f.tlm = (Matrix{ .e = tx, .f = ty }).then(f.tlm);
        f.tm = f.tlm;
    } else if (eq(n, "Tm")) {
        if (Matrix.of(o)) |m| {
            f.tlm = m;
            f.tm = m;
        }
    } else if (eq(n, "T*")) {
        next_line(f);
    } else if (eq(n, "Tj") and o.len == 1) {
        try show(alloc, out, f, o[0]);
    } else if (eq(n, "'") and o.len == 1) {
        next_line(f);
        try show(alloc, out, f, o[0]);
    } else if (eq(n, "\"") and o.len == 3) {
        f.gs.text.word_spacing = @floatCast(o[0].number() orelse 0);
        f.gs.text.char_spacing = @floatCast(o[1].number() orelse 0);
        next_line(f);
        try show(alloc, out, f, o[2]);
    } else if (eq(n, "TJ") and o.len == 1 and o[0] == .array) {
        for (o[0].array) |item| {
            if (item.number()) |adjust| {
                const t = f.gs.text;
                const tx: f32 = @floatCast(-adjust / 1000 * t.size * t.scale);
                f.tm = (Matrix{ .e = tx }).then(f.tm);
            } else try show(alloc, out, f, item);
        }
    }
}

fn next_line(f: *Frame) void {
    f.tlm = (Matrix{ .f = -f.gs.text.leading }).then(f.tlm);
    f.tm = f.tlm;
}

/// A string's glyphs placed in turn, the text matrix moved past each.
fn show(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(Char),
    f: *Frame,
    s: Object,
) document.Error!void {
    if (s != .string) return;
    const t = f.gs.text;
    const font = t.font orelse return; // Text with no font set draws nothing
    assert(out.items.len <= std.math.maxInt(u32));
    var glyphs = font.glyphs(s.string);
    for (0..s.string.len) |_| {
        const g = glyphs.next() orelse break;
        const size: Matrix = .{ .a = t.size * t.scale, .d = t.size, .f = t.rise };
        const trm = size.then(f.tm).then(f.gs.ctm);
        const advance = (g.width / 1000 * t.size + t.char_spacing +
            if (g.space) t.word_spacing else 0) * t.scale;
        assert(g.chars.len <= text_font.chars_max);
        const end = (Matrix{ .e = advance }).then(f.tm).then(f.gs.ctm);
        try place(alloc, out, g, trm, end);
        f.tm = (Matrix{ .e = advance }).then(f.tm);
    }
}

/// The glyph's characters, its box from its origin to its advance, from a little below
/// the baseline to the font's height above it.
fn place(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(Char),
    g: text_font.Glyph,
    trm: Matrix,
    end: Matrix,
) !void {
    const height = @sqrt(trm.c * trm.c + trm.d * trm.d);
    if (!(height > 0)) return; // Drawn at no size, or at none a number gives: nothing to read
    const x0 = trm.e;
    const x1 = end.e;
    const y = trm.f;
    const n = g.chars.len;
    assert(n <= text_font.chars_max);
    assert(height > 0); // As checked above, NaN included
    for (g.chars.slice(), 0..) |cp, i| {
        // A ligature's letters share its box, each a slice of it
        const share = (x1 - x0) / @as(f32, @floatFromInt(n));
        const left = x0 + share * @as(f32, @floatFromInt(i));
        try out.append(alloc, .{
            .code_point = cp,
            .x0 = @min(left, left + share),
            .x1 = @max(left, left + share),
            .y0 = y - height * 0.2,
            .y1 = y + height * 0.8,
            .size = height,
        });
    }
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The page's text from its characters: a space where the gap to the next character
/// on the line is wider than a word's, a line end where the baseline moves, as the
/// content stream's order gives them.
pub fn page_text(alloc: std.mem.Allocator, page_chars: []const Char) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var previous: ?Char = null;
    assert(page_chars.len <= std.math.maxInt(u32));
    for (page_chars) |c| {
        if (previous) |p| try out.appendSlice(alloc, separator(p, c));
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c.code_point, &buf) catch continue;
        assert(n >= 1);
        try out.appendSlice(alloc, buf[0..n]);
        previous = c;
    }
    return out.items;
}

/// What goes between two characters drawn one after the other: a line end when the
/// baseline moved, a space for a word's gap, else nothing (one already drawn counts).
fn separator(a: Char, b: Char) []const u8 {
    const size = @max(a.size, b.size);
    assert(a.size >= 0);
    assert(b.size >= 0);
    if (size == 0) return "";
    if (@abs(b.y0 - a.y0) > size * line_gap) return "\n";
    if (a.code_point == ' ' or b.code_point == ' ') return "";
    if (b.x0 - a.x1 > size * space_gap) return " ";
    if (b.x1 < a.x0) return " "; // Moved back on the same line: a new run of words
    return "";
}

fn text_of(alloc: std.mem.Allocator, page_content: []const u8) ![]const u8 {
    assert(page_content.len > 0);
    const stream = try std.fmt.allocPrint(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{
        page_content.len, page_content,
    });
    const pdf = try document.test_pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> /XObject << /X1 6 0 R >> >> >>",
        stream,
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 100 100] /Length 33 >>\nstream\n" ++
            "BT /F1 10 Tf 0 0 Td (form) Tj ET\nendstream",
    });
    var doc = try Document.open(alloc, pdf, "");
    assert(doc.pages.len == 1);
    return page_text(alloc, try chars(&doc, doc.pages[0]));
}

test "a page's text comes out in words and lines, with kerning and forms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const lines = "BT /F1 12 Tf 72 700 Td (Hello) Tj ( world) Tj 0 -14 Td " ++
        "[(Ke) -20 (rned) -1000 (gap)] TJ T* ET q 1 0 0 1 300 300 cm /X1 Do Q";
    const text = try text_of(alloc, lines);
    try std.testing.expectEqualStrings("Hello world\nKerned gap\nform", text);
}
