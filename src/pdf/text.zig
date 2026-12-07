//! A page's text and where each character sits (ISO 32000-1, 9.4): its content walked
//! (walk.zig) as the renderer walks it, each glyph's characters placed through the text
//! and current transformation matrices, and the page's characters joined into text with
//! spaces and line ends where the gaps between them fall. Boxes are in the page's own
//! units, y up, as the content stream gives them; the reader turns them into screen
//! places. Pictures, paths and colour are the renderer's and are passed over here.
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");
const document = @import("document.zig");
const text_font = @import("text_font.zig");
const text_state = @import("text_state.zig");
const walk = @import("walk.zig");
const matrix = @import("matrix.zig");
const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;

/// A gap wider than this share of the font size between two characters on a line is a
/// space between words.
const space_gap = 0.25;
/// A baseline moved by more than this share of the font size starts a new line.
const line_gap = 0.5;

pub const Matrix = matrix.Matrix;
pub const Char = walk.Char;
/// A page's characters as its content places them: by `chars`, and by the renderer as
/// it draws the page, each through the one walk (walk.zig), so the two agree to the bit.
pub const Collector = walk.Collector;

/// The page's characters in the order the content stream draws them, read in `work`.
pub fn chars(
    doc: *Document,
    work: std.mem.Allocator,
    page: document.Page,
) document.Error![]const Char {
    assert(doc.pages.len > 0);
    var collector: Collector = .{ .alloc = work };
    try collect(doc, work, page, &collector);
    assert(collector.list.items.len <= std.math.maxInt(u32));
    return collector.list.items;
}

/// The page's characters put in `collector`, as `chars` reads them: all of them once it
/// returns, some of them when it fails, and the bytes walked for them counted either
/// way.
pub fn collect(
    doc: *Document,
    work: std.mem.Allocator,
    page: document.Page,
    collector: *Collector,
) document.Error!void {
    assert(doc.pages.len > 0);
    assert(collector.list.items.len == 0);
    var reading: Reading = .{ .doc = doc, .work = work };
    const contents = try walk.page_contents(doc, work, page);
    try walk.walk(doc, work, &reading, collector, contents, page.resources, Reading.start);
}

/// The walk's sink for a page's text: it reads the fonts' text and draws nothing, the
/// characters collected by the walk itself.
const Reading = struct {
    doc: *Document,
    /// The page's memory, its fonts read into it.
    work: std.mem.Allocator,
    /// Each font the page names, made once, by reference or in place alike.
    fonts: std.AutoHashMapUnmanaged(walk.FontName, *Font) = .empty,

    /// A font as text is read in: its text's alone.
    const Font = struct { text: text_font.Font };
    /// Nothing is painted, so no state of its own beside the walk's.
    const State = walk.Graphics(Font, void);
    /// A page's state as its text is read: in its own units, through a device that
    /// leaves them as they are.
    const start: State = .{ .ctm = .{}, .paint = {} };

    /// The font `named` gives, made the first time it's named: once a page, however
    /// many `Tf`s name it, as each made would be kept in the page's memory.
    pub fn font(r: *Reading, named: Object) document.Error!?*Font {
        assert(r.fonts.count() <= std.math.maxInt(u32));
        const name = walk.FontName.of(named) orelse return null;
        if (r.fonts.get(name)) |f| return f;
        const dict = try r.doc.dict_of(named) orelse return null;
        const f = try r.work.create(Font);
        f.* = .{ .text = try text_font.Font.of(r.doc, r.work, dict) };
        assert(!r.fonts.contains(name)); // Made once, else found above
        try r.fonts.putNoClobber(r.work, name, f);
        return f;
    }

    /// The walk has collected the glyph's characters, all that's read of it.
    pub fn glyph(_: *Reading, _: *const State, _: text_state.Placed) document.Error!void {}

    /// Paths, colours and pictures are the renderer's: passed over.
    pub fn command(_: *Reading, _: *State, _: Dict, _: walk.Command) document.Error!void {}
};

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
    return page_text(alloc, try chars(&doc, alloc, doc.pages[0]));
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

/// The text of a page showing `abc` in font `font`, with `extra` as object 6.
fn text_in_font(alloc: std.mem.Allocator, font: []const u8, extra: []const u8) ![]const u8 {
    assert(font.len > 0);
    assert(extra.len > 0);
    const show = "BT /F1 12 Tf (abc) Tj ET";
    const pdf = try document.test_pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try std.fmt.allocPrint(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{
            show.len, show,
        }),
        font,
        extra,
    });
    var doc = try Document.open(alloc, pdf, "");
    return page_text(alloc, try chars(&doc, alloc, doc.pages[0]));
}

test "a font's numbers of any size, and a font of nothing, are read without a crash" {
    // `/Differences` from most of an i64 once overflowed as each name counted it up, and
    // a font of an empty dictionary tripped an assertion it had `/Subtype`: each as the
    // book opened
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fonts = [_][]const u8{
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding " ++
            "<< /Differences [9223372036854775807 /a /b -9223372036854775807 /c] >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar " ++
            "9223372036854775807 /Widths [1 2 3] >>",
        "<< >>",
    };
    for (fonts) |font| {
        try std.testing.expectEqualStrings("abc", try text_in_font(alloc, font, "null"));
    }
}

test "a font's map that can't be read is passed over, the font read without it" {
    // A `ToUnicode` stream of a filter noface hasn't: once the whole page's text was lost
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 6 0 R >>";
    const bogus = "<< /Filter /Bogus /Length 2 >>\nstream\nxx\nendstream";
    try std.testing.expectEqualStrings("abc", try text_in_font(alloc, font, bogus));
}

test "a ToUnicode map of every code over and over is read to its most, not for each" {
    // Two hundred ranges of every two-byte code: once thirteen million writes for each
    // page, the book's opening hours long; now as many as one map holds
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var map: std.ArrayList(u8) = .empty;
    try map.appendSlice(alloc, "beginbfrange ");
    for (0..200) |i| try map.print(alloc, "<{X:0>2}0000> <{X:0>2}FFFF> <0041>\n", .{ i, i });
    try map.appendSlice(alloc, "endbfrange");
    const stream = try std.fmt.allocPrint(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{
        map.items.len, map.items,
    });
    const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 6 0 R >>";
    const text = try text_in_font(alloc, font, stream);
    try std.testing.expectEqual(3, try std.unicode.utf8CountCodepoints(text)); // One each
    var doc = try Document.open(alloc, try document.test_pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "null",
        font,
        stream,
    }), "");
    const dict = (try doc.dict_of(.{ .ref = .{ .num = 5, .gen = 0 } })).?;
    const read = try text_font.Font.of(&doc, alloc, dict);
    try std.testing.expect(read.to_unicode.count() <= 1 << 16);
}
