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
const text_state = @import("text_state.zig");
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

pub const Matrix = text_state.Matrix;

/// One character placed on the page: its box in page units, y up.
pub const Char = struct {
    code_point: u21,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    size: f32, // Its height on the page, the font size as drawn
};

const Graphics = struct {
    ctm: Matrix = .{},
    text: text_state.State = .{},
};

/// The page's characters in the order the content stream draws them.
pub fn chars(doc: *Document, page: document.Page) document.Error![]const Char {
    var collector: Collector = .{ .alloc = doc.work };
    var fonts: FontCache = .{};
    const contents = try page_contents(doc, page);
    try walk(doc, &collector, &fonts, contents, page.resources, .{});
    return collector.list.items;
}

/// A page's characters, collected as its glyphs are placed, in the order its content
/// places them, invisible ones too: by `chars`, and by the renderer as it draws the
/// page (render/text_draw.zig), each through this alone, so the two agree to the bit
/// and a highlight saved by its characters' places in one is found in the other.
pub const Collector = struct {
    alloc: std.mem.Allocator,
    list: std.ArrayList(Char) = .empty,

    /// Glyph `placed`'s characters, `ctm` taking its user space to the page's own
    /// units: the current transformation of a reading that starts at none.
    pub fn add(c: *Collector, placed: text_state.Placed, ctm: Matrix) error{OutOfMemory}!void {
        const count = c.list.items.len;
        const t = placed.through(ctm);
        try place(c.alloc, &c.list, placed.glyph, t.trm, t.end);
        assert(c.list.items.len >= count);
        assert(c.list.items.len - count <= text_font.chars_max);
    }
};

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
        try joined.appendSlice(doc.work, d.bytes);
        try joined.append(doc.work, '\n'); // Streams join between tokens, never inside one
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
        const f = try doc.work.create(text_font.Font);
        f.* = try text_font.Font.of(doc, dict);
        assert(f.widths.simple.len == 256);
        if (ref == .ref) try cache.map.put(doc.work, ref.ref.num, f);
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
    machine: text_state.Machine = .{},
};

/// The content `stream` with `resources`, forms inside it read in turn on a stack of
/// fixed depth.
fn walk(
    doc: *Document,
    collector: *Collector,
    fonts: *FontCache,
    stream: []const u8,
    resources: Dict,
    gs: Graphics,
) document.Error!void {
    var frames: [forms_depth_max]Frame = undefined;
    frames[0] = .{ .reader = .init(stream), .resources = resources, .gs = gs };
    var depth: u32 = 1;
    assert(collector.list.items.len <= std.math.maxInt(u32));
    // Each turn reads one operator of the top stream; a stream has fewer than its bytes
    for (0..content_size_max) |_| {
        if (depth == 0) return;
        const f = &frames[depth - 1];
        const op = try f.reader.next(doc.work) orelse {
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
        try operate(doc, collector, fonts, f, op);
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
    collector: *Collector,
    fonts: *FontCache,
    f: *Frame,
    op: content.Op,
) document.Error!void {
    const n = op.name;
    const o = op.operands;
    assert(n.len > 0);
    assert(o.len <= content.operands_max);
    if (eq(n, "q")) {
        if (f.depth < saved_max) f.saved[f.depth] = f.gs;
        f.depth += 1;
    } else if (eq(n, "Q")) {
        if (f.depth == 0) return; // A Q with no q before it: nothing to restore
        f.depth -= 1;
        if (f.depth < saved_max) f.gs = f.saved[f.depth];
    } else if (eq(n, "cm")) {
        if (Matrix.of(o)) |m| f.gs.ctm = m.then(f.gs.ctm);
    } else if (eq(n, "Tf") and o.len == 2) {
        f.gs.text.font = try fonts.get(doc, f.resources, o[0].as_name() orelse "");
        f.gs.text.size = @floatCast(o[1].number() orelse 0);
    } else {
        var sink: Placer = .{ .collector = collector, .ctm = f.gs.ctm };
        _ = try f.machine.apply(&f.gs.text, op, &sink);
    }
}

/// Puts each glyph placed as its characters, through the current transformation.
const Placer = struct {
    collector: *Collector,
    ctm: Matrix,

    pub fn glyph(p: *Placer, placed: text_state.Placed) !void {
        try p.collector.add(placed, p.ctm);
    }
};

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
    var joiner: Joiner = .{};
    assert(page_chars.len <= std.math.maxInt(u32));
    for (page_chars) |c| {
        const joined = joiner.next(c) orelse continue;
        try out.appendSlice(alloc, joined.gap);
        try out.appendSlice(alloc, joined.char());
    }
    assert(out.items.len == joiner.bytes);
    return out.items;
}

/// A word of a page's text: its bytes in what `page_text` makes of the same characters,
/// and the box round its characters, in the page's units, y up.
pub const Word = struct {
    start: u32,
    end: u32,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    /// A word starting with `c`, its bytes from `start` to `end`.
    fn of(c: Char, start: u32, end: u32) Word {
        assert(start < end);
        return .{ .start = start, .end = end, .x0 = c.x0, .y0 = c.y0, .x1 = c.x1, .y1 = c.y1 };
    }

    /// The word gone on to `c`, its bytes now ending at `end`.
    fn grow(w: *Word, c: Char, end: u32) void {
        assert(end > w.end);
        w.end = end;
        w.x0 = @min(w.x0, c.x0);
        w.y0 = @min(w.y0, c.y0);
        w.x1 = @max(w.x1, c.x1);
        w.y1 = @max(w.y1, c.y1);
        assert(w.start < w.end);
    }
};

/// The words of `page_chars` as `page_text` joins them, into `out`: as many as it
/// holds, those past it left out. Says how many.
pub fn words(page_chars: []const Char, out: []Word) u32 {
    assert(page_chars.len <= std.math.maxInt(u32));
    var joiner: Joiner = .{};
    var count: u32 = 0;
    var open: ?Word = null; // The word being read, until a gap or a space ends it
    for (page_chars) |c| {
        const joined = joiner.next(c) orelse continue;
        const ends = joined.gap.len > 0 or is_space(c.code_point);
        if (ends) {
            if (open) |w| count = put(out, count, w);
            open = null;
        }
        if (is_space(c.code_point)) continue;
        if (open) |*w| {
            w.grow(c, joiner.bytes);
        } else {
            open = .of(c, joiner.bytes - @as(u32, joined.len), joiner.bytes);
        }
    }
    if (open) |w| count = put(out, count, w);
    assert(count <= out.len);
    return count;
}

/// `out` with `w` put at `count`, when there's room: the count after.
fn put(out: []Word, count: u32, w: Word) u32 {
    assert(count <= out.len);
    assert(w.start < w.end);
    if (count == out.len) return count;
    out[count] = w;
    return count + 1;
}

fn is_space(cp: u21) bool {
    return cp == ' ' or cp == '\t' or cp == 0xA0;
}

/// Joins a page's characters one at a time as its text: what goes before each, and
/// its bytes, the text's length kept as it grows.
const Joiner = struct {
    previous: ?Char = null,
    bytes: u32 = 0,

    const Joined = struct {
        gap: []const u8,
        buf: [4]u8,
        len: u3,

        fn char(j: *const Joined) []const u8 {
            return j.buf[0..j.len];
        }
    };

    /// What `c` adds to the text, or null for a character that can't be written.
    fn next(j: *Joiner, c: Char) ?Joined {
        assert(j.bytes <= std.math.maxInt(u32) - 8); // Room for a gap and a character
        var joined: Joined = .{ .gap = "", .buf = undefined, .len = 0 };
        joined.len = std.unicode.utf8Encode(c.code_point, &joined.buf) catch return null;
        assert(joined.len >= 1);
        if (j.previous) |p| joined.gap = separator(p, c);
        j.previous = c;
        j.bytes += @intCast(joined.gap.len + joined.len);
        return joined;
    }
};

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
    // A Q with no q before it restores nothing, as a careless file has it
    const lines = "Q BT /F1 12 Tf 72 700 Td (Hello) Tj ( world) Tj 0 -14 Td " ++
        "[(Ke) -20 (rned) -1000 (gap)] TJ T* ET q 1 0 0 1 300 300 cm /X1 Do Q";
    const text = try text_of(alloc, lines);
    try std.testing.expectEqualStrings("Hello world\nKerned gap\nform", text);
}

test "a page's words are where its text has them, each boxed round its characters" {
    const at = struct {
        fn char(cp: u21, x: f32, y: f32) Char {
            return .{ .code_point = cp, .x0 = x, .y0 = y, .x1 = x + 6, .y1 = y + 10, .size = 10 };
        }
    }.char;
    // "ab cd" on a line, a space drawn between them, then "ef" a line under
    const page = [_]Char{
        at('a', 0, 100),  at('b', 6, 100), at(' ', 12, 100), at('c', 18, 100),
        at('d', 24, 100), at('e', 0, 80),  at('f', 6, 80),
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const joined = try page_text(arena.allocator(), &page);
    var out: [8]Word = undefined;
    const count = words(&page, &out);
    try std.testing.expectEqual(@as(u32, 3), count);
    const want = [_][]const u8{ "ab", "cd", "ef" };
    for (out[0..count], want) |w, text| {
        try std.testing.expectEqualStrings(text, joined[w.start..w.end]);
    }
    try std.testing.expectEqual(@as(f32, 30), out[1].x1);
    try std.testing.expectEqual(@as(f32, 80), out[2].y0);
    // Past the room given, the rest are left out
    try std.testing.expectEqual(@as(u32, 1), words(&page, out[0..1]));
}
