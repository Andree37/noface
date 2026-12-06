//! What a font's codes in a page's strings mean as text (ISO 32000-1, 9.10): the Unicode
//! characters each stands for and how wide it is, for search, words, the dictionary and
//! highlights. A `ToUnicode` map wins when the font has one; else a simple font's
//! encoding (its base, with `/Differences` read through the Adobe Glyph List), and a
//! composite font's codes as two bytes each (`Identity-H`). Drawing the glyphs is the
//! renderer's; this is only what they say and where they sit.
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const document = @import("document.zig");
const encodings = @import("encodings.zig");
const glyph_list = @import("glyph_list.zig");
const standard_widths = @import("standard_widths.zig");
const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;
const Lexer = lexer.Lexer;

/// The most characters one code stands for: a ligature's letters.
pub const chars_max = 4;
/// The most codes a `ToUnicode` range is read out to: past any real font's, a bound.
const range_codes_max = 1 << 16;
/// The width a glyph is given when its font says none: half an em.
const width_unknown = 500;

/// A `ToUnicode` map: code to characters.
const Map = std.AutoHashMapUnmanaged(u32, Chars);

pub const Chars = struct {
    len: u8 = 0,
    code_points: [chars_max]u21 = undefined,

    pub fn slice(c: *const Chars) []const u21 {
        assert(c.len <= chars_max);
        return c.code_points[0..c.len];
    }

    fn one(cp: u21) Chars {
        var c: Chars = .{ .len = 1 };
        c.code_points[0] = cp;
        return c;
    }
};

/// One code read from a string: what it says, its width in thousandths of the font
/// size, and whether it is the single-byte space, which word spacing (`Tw`) widens.
pub const Glyph = struct {
    code: u32,
    chars: Chars,
    width: f32,
    space: bool,
};

pub const Font = struct {
    composite: bool,
    /// A simple font's code to character, its encoding's.
    simple: [256]u21 = @splat(0),
    widths: Widths = .{},
    to_unicode: Map = .empty,

    /// The font `dict` describes, its maps read from `doc` into `work`, the page's
    /// memory (`copy` keeps it past the page).
    pub fn of(doc: *Document, work: std.mem.Allocator, dict: Dict) document.Error!Font {
        const subtype_object: Object = dict.get("Subtype") orelse .null;
        const subtype = subtype_object.as_name() orelse "";
        var f: Font = .{ .composite = std.mem.eql(u8, subtype, "Type0") };
        assert(f.to_unicode.count() == 0);
        if (f.composite) {
            try f.widths.read_cid(doc, work, dict);
        } else {
            f.simple = try simple_encoding(doc, dict);
            try f.widths.read_simple(doc, dict, &f.simple);
        }
        if (dict.get("ToUnicode")) |t| {
            if (t == .ref) {
                if (try doc.stream(work, t.ref)) |s| {
                    const data = (try doc.decoded(work, s, 1 << 24)).bytes;
                    try read_cmap(work, data, &f.to_unicode);
                }
            }
        }
        assert(f.widths.simple.len == 256);
        return f;
    }

    /// The font with all it points to copied into `alloc`, so it outlasts the page's
    /// memory it was read into: its character map, and a composite font's widths.
    pub fn copy(f: *const Font, alloc: std.mem.Allocator) error{OutOfMemory}!Font {
        var kept = f.*;
        kept.widths.cid_ranges = try alloc.dupe(CidWidth, f.widths.cid_ranges);
        kept.to_unicode = try f.to_unicode.clone(alloc);
        assert(kept.to_unicode.count() == f.to_unicode.count());
        assert(kept.widths.cid_ranges.len == f.widths.cid_ranges.len);
        return kept;
    }

    /// The glyphs of string `s` in turn: one byte a code for a simple font, two for a
    /// composite one (`Identity-H`, by far the most used; other CMaps read the same way
    /// until they're needed).
    pub fn glyphs(f: *const Font, s: []const u8) Glyphs {
        assert(s.len <= lexer.file_size_max);
        return .{ .font = f, .s = s };
    }

    fn glyph(f: *const Font, code: u32) Glyph {
        if (!f.composite) assert(code <= 0xff);
        if (f.composite) assert(code <= 0xffff);
        const chars = f.to_unicode.get(code) orelse if (f.composite)
            Chars{} // A composite font without a map: its codes say nothing as text
        else if (f.simple[@intCast(code)] != 0) Chars.one(f.simple[@intCast(code)]) else Chars{};
        assert(chars.len <= chars_max);
        return .{
            .code = code,
            .chars = chars,
            .width = f.widths.of(code, f.composite),
            .space = !f.composite and code == ' ',
        };
    }
};

pub const Glyphs = struct {
    font: *const Font,
    s: []const u8,
    at: u32 = 0,

    pub fn next(g: *Glyphs) ?Glyph {
        const size: u32 = if (g.font.composite) 2 else 1;
        assert(g.at <= g.s.len);
        if (g.at + size > g.s.len) return null;
        var code: u32 = 0;
        for (g.s[g.at..][0..size]) |b| code = code << 8 | b;
        g.at += size;
        assert(g.at <= g.s.len);
        return g.font.glyph(code);
    }
};

/// A font's widths: a simple font's by code, a composite font's ranges (`/W`) and its
/// default (`/DW`).
const Widths = struct {
    simple: [256]f32 = @splat(width_unknown),
    cid_ranges: []const CidWidth = &.{},
    cid_default: f32 = 1000,

    fn of(w: *const Widths, code: u32, composite: bool) f32 {
        if (!composite) return w.simple[@intCast(code & 0xff)];
        for (w.cid_ranges) |r| {
            if (code >= r.first and code <= r.last) return r.width;
        }
        return w.cid_default;
    }

    fn read_simple(
        w: *Widths,
        doc: *Document,
        dict: Dict,
        chars: *const [256]u21,
    ) document.Error!void {
        assert(w.cid_ranges.len == 0); // A simple font's widths are by code alone
        const first = try doc.deref(dict.get("FirstChar") orelse .null);
        const list = try doc.deref(dict.get("Widths") orelse .null);
        if (first != .integer or list != .array) {
            // None given: a standard font's own, by each code's character
            const base_font = try doc.deref(dict.get("BaseFont") orelse .null);
            if (standard(base_font.as_name() orelse "")) |font| {
                for (&w.simple, chars) |*width, char| width.* = standard_width(font, char);
            }
            return;
        }
        if (first.integer < 0 or first.integer > 255) return;
        if (try missing_width(doc, dict)) |m| w.simple = @splat(m);
        for (list.array, 0..) |item, i| {
            const code = @as(u64, @intCast(first.integer)) + i;
            if (code > 255) break;
            const v = (try doc.deref(item)).number() orelse continue;
            w.simple[@intCast(code)] = @floatCast(v);
        }
        assert(w.simple.len == 256);
    }

    /// `/W` (9.7.4.3): `c [w1 w2 ...]` gives widths from `c` on; `first last w` one
    /// width for the range.
    fn read_cid(
        w: *Widths,
        doc: *Document,
        work: std.mem.Allocator,
        dict: Dict,
    ) document.Error!void {
        assert(w.cid_ranges.len == 0); // Read once, as the font is made
        const kids = try doc.deref(dict.get("DescendantFonts") orelse return);
        if (kids != .array or kids.array.len == 0) return;
        const descendant = try doc.dict_of(kids.array[0]) orelse return;
        const dw = try doc.deref(descendant.get("DW") orelse .null);
        if (dw.number()) |d| w.cid_default = @floatCast(d);
        const list = try doc.deref(descendant.get("W") orelse return);
        if (list != .array) return;
        var ranges: std.ArrayList(CidWidth) = .empty;
        var i: u32 = 0;
        while (i + 1 < list.array.len) {
            const first = (try doc.deref(list.array[i])).number() orelse return;
            const second = try doc.deref(list.array[i + 1]);
            if (second == .array) {
                for (second.array, 0..) |item, k| {
                    const width = (try doc.deref(item)).number() orelse continue;
                    const c = cid(first + @as(f64, @floatFromInt(k))) orelse continue;
                    const one: CidWidth = .{ .first = c, .last = c, .width = @floatCast(width) };
                    try ranges.append(work, one);
                }
                i += 2;
            } else {
                if (i + 2 >= list.array.len) break;
                const last = second.number() orelse return;
                const width = (try doc.deref(list.array[i + 2])).number() orelse return;
                try ranges.append(work, .{
                    .first = cid(first) orelse 0,
                    .last = cid(last) orelse 0,
                    .width = @floatCast(width),
                });
                i += 3;
            }
        }
        w.cid_ranges = ranges.items;
        assert(i <= list.array.len + 1);
    }
};

const CidWidth = struct { first: u32, last: u32, width: f32 };

/// The standard font a base font name is, its subset tag (`ABCDEF+`) left off.
fn standard(base_font: []const u8) ?*const standard_widths.Font {
    const plus = std.mem.indexOfScalar(u8, base_font, '+');
    const name = if (plus) |p| base_font[p + 1 ..] else base_font;
    assert(name.len <= base_font.len);
    for (&standard_widths.fonts) |*f| {
        assert(f.name.len > 0);
        if (std.mem.eql(u8, f.name, name)) return f;
    }
    return null;
}

/// A standard font's width for `char`, its default for one it has none for.
fn standard_width(font: *const standard_widths.Font, char: u21) f32 {
    const Width = standard_widths.Width;
    assert(font.widths.len > 0);
    assert(font.default > 0 or font.widths.len > 0);
    const found = std.sort.binarySearch(Width, font.widths, char, struct {
        fn order(c: u21, w: Width) std.math.Order {
            return std.math.order(c, w.code_point);
        }
    }.order);
    return @floatFromInt(if (found) |i| font.widths[i].width else font.default);
}

/// A number the file gives as a CID: a whole one from 0 to 65535, else none.
fn cid(x: f64) ?u32 {
    if (!(x >= 0 and x <= 0xffff)) return null;
    return @intFromFloat(x);
}

fn missing_width(doc: *Document, dict: Dict) document.Error!?f32 {
    const descriptor = try doc.dict_of(dict.get("FontDescriptor")) orelse return null;
    const m = (try doc.deref(descriptor.get("MissingWidth") orelse return null)).number();
    return if (m) |v| @floatCast(v) else null;
}

/// A simple font's code to character: its base encoding (named, or Standard), with
/// `/Differences` put over it by glyph name.
fn simple_encoding(doc: *Document, dict: Dict) document.Error![256]u21 {
    var table: [256]u21 = encodings.standard;
    assert(table[' '] == ' ');
    const e = try doc.deref(dict.get("Encoding") orelse return table);
    const base_name: ?[]const u8 = switch (e) {
        .name => |n| n,
        .dict => |d| if (d.get("BaseEncoding")) |b| b.as_name() else null,
        else => null,
    };
    if (base_name) |n| {
        table = base(n);
        assert(table['A'] == 'A'); // Each base encoding keeps ASCII's letters
    }
    if (e != .dict) return table;
    const differences = try doc.deref(e.dict.get("Differences") orelse return table);
    if (differences != .array) return table;
    var code: i64 = 0;
    for (differences.array) |item| {
        const v = try doc.deref(item);
        switch (v) {
            .integer => |i| code = i,
            .name => |n| {
                if (code >= 0 and code <= 255) table[@intCast(code)] = from_glyph_name(n);
                code += 1;
            },
            else => {},
        }
    }
    return table;
}

fn base(name: []const u8) [256]u21 {
    if (std.mem.eql(u8, name, "WinAnsiEncoding")) return encodings.win_ansi;
    if (std.mem.eql(u8, name, "MacRomanEncoding")) return encodings.mac_roman;
    return encodings.standard;
}

/// The character a glyph name stands for: by the Adobe Glyph List, or as `uniXXXX`
/// and `uXXXX[XX]` spell it; 0 for a name that says nothing (`g42`, `.notdef`).
pub fn from_glyph_name(name: []const u8) u21 {
    // A suffix after a dot names a variant of the same character: `a.sc`, `one.oldstyle`
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    const stem = if (dot > 0) name[0..dot] else name;
    assert(stem.len <= name.len);
    assert(dot <= name.len);
    if (listed(stem)) |code| return code;
    if (std.mem.startsWith(u8, stem, "uni") and stem.len == 7) return hex_code(stem[3..]);
    if (stem.len >= 5 and stem.len <= 7 and stem[0] == 'u') return hex_code(stem[1..]);
    return 0;
}

/// The character the Adobe Glyph List gives `name`.
fn listed(name: []const u8) ?u21 {
    const list = &glyph_list.entries;
    const found = std.sort.binarySearch(glyph_list.Entry, list, name, order_name);
    return if (found) |i| list[i].code else null;
}

fn order_name(name: []const u8, e: glyph_list.Entry) std.math.Order {
    return std.mem.order(u8, name, e.name);
}

fn hex_code(digits: []const u8) u21 {
    const v = std.fmt.parseInt(u32, digits, 16) catch return 0;
    if (v > 0x10ffff or (v >= 0xd800 and v <= 0xdfff)) return 0;
    return @intCast(v);
}

/// A `ToUnicode` CMap's `bfchar` and `bfrange` entries into `map` (9.10.3): codes to
/// the UTF-16BE characters they stand for.
fn read_cmap(alloc: std.mem.Allocator, data: []const u8, map: *Map) document.Error!void {
    assert(data.len <= lexer.file_size_max);
    var l = Lexer.init(data, 0);
    var mode: enum { none, char, range } = .none;
    var held: [3]lexer.Token = undefined;
    var count: u32 = 0;
    for (0..data.len) |_| {
        const token = (l.next() catch return) orelse return;
        if (token == .keyword) {
            const k = token.keyword;
            if (std.mem.eql(u8, k, "beginbfchar")) mode = .char;
            if (std.mem.eql(u8, k, "beginbfrange")) mode = .range;
            if (std.mem.startsWith(u8, k, "end")) mode = .none;
            count = 0;
            continue;
        }
        if (mode == .none) continue;
        if (mode == .range and token == .array_open) {
            if (count == 2) try range_array(alloc, &l, held[0], held[1], map);
            count = 0;
            continue;
        }
        assert(count < held.len);
        held[count] = token;
        count += 1;
        const needed: u32 = if (mode == .char) 2 else 3;
        if (count < needed) continue;
        count = 0;
        if (mode == .char) try put(alloc, map, held[0], held[1]) else try range(alloc, map, held);
    }
}

fn code_of(t: lexer.Token) ?u32 {
    if (t != .hex) return null;
    assert(t.hex.len <= lexer.file_size_max);
    var v: u32 = 0;
    var digits: u32 = 0;
    for (t.hex) |c| {
        const d = std.fmt.charToDigit(c, 16) catch continue;
        if (digits == 8) return null;
        assert(d < 16);
        v = v << 4 | d;
        digits += 1;
    }
    return v;
}

/// UTF-16BE hex digits as characters, surrogate pairs joined.
fn chars_of(t: lexer.Token) ?Chars {
    if (t != .hex) return null;
    assert(t.hex.len <= lexer.file_size_max);
    var units: [chars_max * 2]u16 = undefined;
    var n: u32 = 0;
    var unit: u32 = 0;
    var digits: u32 = 0;
    for (t.hex) |c| {
        const d = std.fmt.charToDigit(c, 16) catch continue;
        unit = unit << 4 | d;
        digits += 1;
        if (digits == 4) {
            if (n == units.len) break;
            units[n] = @intCast(unit);
            n += 1;
            unit = 0;
            digits = 0;
        }
    }
    if (digits == 2 and n == 0) return Chars.one(@intCast(unit)); // One byte: Latin-1
    var out: Chars = .{};
    assert(n <= units.len);
    var i: u32 = 0;
    while (i < n and out.len < chars_max) {
        const hi = units[i];
        if (hi >= 0xd800 and hi <= 0xdbff and i + 1 < n) {
            const lo = units[i + 1];
            const high: u32 = @as(u32, hi) - 0xd800;
            const low: u32 = lo -% 0xdc00 & 0x3ff;
            out.code_points[out.len] = @intCast(0x10000 + (high << 10) + low);
            i += 2;
        } else {
            out.code_points[out.len] = hi;
            i += 1;
        }
        out.len += 1;
    }
    return out;
}

fn put(alloc: std.mem.Allocator, map: *Map, src: lexer.Token, dst: lexer.Token) !void {
    const code = code_of(src) orelse return;
    const chars = chars_of(dst) orelse return;
    try map.put(alloc, code, chars);
}

/// `<lo> <hi> <dst>`: each code from `lo` the characters of `dst`, its last one counted up.
fn range(alloc: std.mem.Allocator, map: *Map, t: [3]lexer.Token) !void {
    const lo = code_of(t[0]) orelse return;
    const hi = code_of(t[1]) orelse return;
    var chars = chars_of(t[2]) orelse return;
    if (hi < lo or hi - lo >= range_codes_max or chars.len == 0) return;
    assert(chars.len <= chars_max);
    for (0..hi - lo + 1) |i| {
        assert(lo + i <= hi);
        try map.put(alloc, lo + @as(u32, @intCast(i)), chars);
        const last = &chars.code_points[chars.len - 1];
        if (last.* < 0x10ffff) last.* += 1;
    }
}

/// `<lo> <hi> [<d1> <d2> ...]`: each code its own characters.
// Assertions: it reads the map's words, which are the file's and never asserted.
fn range_array(
    alloc: std.mem.Allocator,
    l: *Lexer,
    lo_t: lexer.Token,
    hi_t: lexer.Token,
    map: *Map,
) !void {
    const lo = code_of(lo_t) orelse return;
    const hi = code_of(hi_t) orelse return;
    assert(l.at <= l.data.len);
    var code = lo;
    for (0..range_codes_max) |_| {
        const t = (l.next() catch return) orelse return;
        if (t == .array_close) return;
        if (code <= hi) {
            if (chars_of(t)) |c| try map.put(alloc, code, c);
        }
        code +%= 1;
    }
}

test "glyph names read through the list, with variants and uni names" {
    try std.testing.expectEqual(@as(u21, 'A'), from_glyph_name("A"));
    try std.testing.expectEqual(@as(u21, 0xFB01), from_glyph_name("fi"));
    try std.testing.expectEqual(@as(u21, 0x201C), from_glyph_name("quotedblleft"));
    try std.testing.expectEqual(@as(u21, 'a'), from_glyph_name("a.sc"));
    try std.testing.expectEqual(@as(u21, 0x0416), from_glyph_name("uni0416"));
    try std.testing.expectEqual(@as(u21, 0x1F600), from_glyph_name("u1F600"));
    try std.testing.expectEqual(@as(u21, 0), from_glyph_name("g42"));
    try std.testing.expectEqual(@as(u21, 0), from_glyph_name(".notdef"));
}

test "a ToUnicode map's chars, ranges and arrays, surrogates joined" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var map: Map = .empty;
    const cmap = "begincmap 2 beginbfchar <0003> <0020> <0011> <D83DDE00> endbfchar " ++
        "1 beginbfrange <0024> <0026> <0041> endbfrange " ++
        "1 beginbfrange <0050> <0051> [<0066006C> <00E9>] endbfrange endcmap";
    try read_cmap(alloc, cmap, &map);
    try std.testing.expectEqual(@as(u21, ' '), map.get(3).?.slice()[0]);
    try std.testing.expectEqual(@as(u21, 0x1F600), map.get(0x11).?.slice()[0]);
    try std.testing.expectEqual(@as(u21, 'C'), map.get(0x26).?.slice()[0]);
    try std.testing.expectEqualSlices(u21, &.{ 'f', 'l' }, map.get(0x50).?.slice());
    try std.testing.expectEqual(@as(u21, 0xE9), map.get(0x51).?.slice()[0]);
    try std.testing.expect(map.get(0x27) == null);
}

test "a simple font's encoding with differences, and its widths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try document.test_pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 4 0 R >> >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman /FirstChar 65 " ++
            "/Widths [700 650] /Encoding << /BaseEncoding /WinAnsiEncoding " ++
            "/Differences [66 /fi 128 /Euro] >> >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const fonts = (try doc.dict_of(doc.pages[0].resources.get("Font"))).?;
    const font = try Font.of(&doc, alloc, (try doc.dict_of(fonts.get("F1"))).?);
    var g = font.glyphs("AB \x80");
    const a = g.next().?;
    try std.testing.expectEqual(@as(u21, 'A'), a.chars.slice()[0]);
    try std.testing.expectEqual(@as(f32, 700), a.width);
    try std.testing.expectEqual(@as(u21, 0xFB01), g.next().?.chars.slice()[0]);
    try std.testing.expect(g.next().?.space);
    try std.testing.expectEqual(@as(u21, 0x20AC), g.next().?.chars.slice()[0]);
    try std.testing.expect(g.next() == null);
}

test "a standard font with no widths given takes its own, by character" {
    const helvetica = standard("ABCDEF+Helvetica").?;
    try std.testing.expectEqual(@as(f32, 278), standard_width(helvetica, ' '));
    try std.testing.expectEqual(@as(f32, 722), standard_width(helvetica, 'H'));
    try std.testing.expectEqual(@as(f32, 600), standard_width(standard("Courier").?, 'i'));
    try std.testing.expect(standard("NotAFont") == null);
}
