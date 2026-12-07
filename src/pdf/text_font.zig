//! What a font's codes in a page's strings mean as text (ISO 32000-1, 9.10): the Unicode
//! characters each stands for and how wide it is, for search, words, the dictionary and
//! highlights. A `ToUnicode` map wins when the font has one; else a simple font's
//! encoding (its base, with `/Differences` read through the Adobe Glyph List). A
//! composite font's codes are split by its CMap (cmap.zig), which gives each its CID,
//! the glyph and the width it has. Drawing the glyphs is the renderer's; this is only
//! what they say and where they sit.
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const document = @import("document.zig");
const test_files = @import("test_files.zig");
const encodings = @import("encodings.zig");
const glyph_list = @import("glyph_list.zig");
const hex = @import("hex.zig");
const utf16 = @import("utf16.zig");
const cmap_mod = @import("cmap.zig");
const standard_widths = @import("standard_widths.zig");
const ranges_mod = @import("ranges.zig");
const matrix_mod = @import("matrix.zig");
const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;
const Lexer = lexer.Lexer;
const Matrix = matrix_mod.Matrix;

/// The most characters one code stands for: a ligature's letters.
pub const chars_max = 4;
/// The width a glyph is given when its font says none: half an em.
const width_unknown = 500;
/// The width of a code a simple font's `/Widths` doesn't cover when its descriptor gives
/// no `/MissingWidth` (9.8.1, table 122).
const missing_width_default = 0;
/// Widths are in thousandths of a unit of text space (9.2.4).
const thousandths = 1000;
/// A Type 3 font's glyph space when it gives none that can be read: the thousandth of
/// a unit of text space other fonts' glyphs are in (9.6.5, table 112).
const font_matrix_default: Matrix = .{ .a = 0.001, .d = 0.001 };

/// A `ToUnicode` map: code to characters.
const Map = std.AutoHashMapUnmanaged(u32, Chars);

pub const Chars = struct {
    len: u8 = 0,
    code_points: [chars_max]u21 = undefined,

    pub fn slice(chars: *const Chars) []const u21 {
        assert(chars.len <= chars_max);
        return chars.code_points[0..chars.len];
    }

    fn one(code_point: u21) Chars {
        var chars: Chars = .{ .len = 1 };
        chars.code_points[0] = code_point;
        return chars;
    }
};

/// One code read from a string: what it says, its width in thousandths of the font
/// size, and whether it is the single-byte space, which word spacing (`Tw`) widens.
pub const Glyph = struct {
    code: u32,
    /// The glyph the code selects in a composite font's program: its CID, by the
    /// font's CMap. A simple font's code selects its glyph itself: the code again.
    cid: u32,
    chars: Chars,
    width: f32,
    space: bool,
};

pub const Font = struct {
    kind: Kind,
    to_unicode: Map = .empty,
    /// The font names an identity CMap (`/Identity-H` or `-V`) for its `ToUnicode`,
    /// where a stream belongs: its codes, two bytes each, are read as the UTF-16
    /// characters they spell, as writers giving that name mean.
    identity_text: bool = false,

    /// A simple font, its codes one byte each, or a composite one, its codes as its CMap
    /// splits them (9.6, 9.7).
    pub const Kind = union(enum) {
        simple: Simple,
        composite: Composite,
    };

    pub const Simple = struct {
        /// Each code's character, its encoding's.
        chars: [simple_codes]u21,
        /// Each code's width.
        widths: [simple_codes]f32,
    };

    pub const Composite = struct {
        cmap: cmap_mod.Cmap,
        widths: CidWidths,
    };

    /// The font `dict` describes, its maps read from `doc` into `work`, the page's
    /// memory (`copy` keeps it past the page). A map that can't be read (its stream
    /// damaged, its filter unknown) is passed over: the font kept without it, as its
    /// glyphs are still drawn, its codes read as the font says without the map.
    pub fn of(doc: *Document, work: std.mem.Allocator, dict: Dict) error{OutOfMemory}!Font {
        assert(doc.pages.len > 0 or doc.table.entries.len > 0); // An open document's
        const subtype_object: Object = dict.get("Subtype") orelse .null;
        const subtype = subtype_object.as_name() orelse "";
        var font: Font = .{ .kind = if (std.mem.eql(u8, subtype, "Type0")) .{
            .composite = .{
                .cmap = try encoding_cmap(doc, work, dict),
                .widths = try CidWidths.read(doc, work, dict),
            },
        } else .{ .simple = try read_simple(doc, dict) } };
        assert(font.to_unicode.count() == 0);
        const named = try doc.deref(dict.get("ToUnicode") orelse .null);
        font.identity_text = font.kind == .composite and identity_named(named);
        const data = try optional_stream(doc, work, dict.get("ToUnicode")) orelse return font;
        try read_cmap(work, data, &font.to_unicode);
        assert(font.to_unicode.count() <= map_codes_max);
        return font;
    }

    /// The font with all it points to copied into `alloc`, so it outlasts the page's
    /// memory it was read into: its character map, and a composite font's CMap and
    /// widths.
    pub fn copy(font: *const Font, alloc: std.mem.Allocator) error{OutOfMemory}!Font {
        var kept = font.*;
        switch (font.kind) {
            .simple => {},
            .composite => |composite| kept.kind = .{ .composite = .{
                .cmap = try composite.cmap.copy(alloc),
                .widths = try composite.widths.copy(alloc),
            } },
        }
        kept.to_unicode = try font.to_unicode.clone(alloc);
        assert(kept.to_unicode.count() == font.to_unicode.count());
        assert(std.meta.activeTag(kept.kind) == std.meta.activeTag(font.kind));
        return kept;
    }

    /// The glyphs of `string` in turn: a byte a code for a simple font, as its CMap
    /// splits them for a composite one.
    pub fn glyphs(font: *const Font, string: []const u8) Glyphs {
        assert(string.len <= lexer.file_size_max);
        return .{ .font = font, .string = string };
    }

    /// The characters code `code` stands for by the font's `ToUnicode` map, or as the
    /// UTF-16 character it is under an identity one; null for none.
    pub fn mapped(font: *const Font, code: u32) ?Chars {
        if (font.to_unicode.get(code)) |chars| return chars;
        if (!font.identity_text) return null;
        assert(font.kind == .composite); // Only a composite font's codes are UTF-16's
        if (code > 0xffff or code == 0 or utf16.is_surrogate(@intCast(code))) return null;
        return Chars.one(@intCast(code));
    }

    /// Code `code`, `len` bytes long, as a glyph: its characters by the `ToUnicode` map,
    /// else a simple font's encoding (a composite font's codes say nothing without one).
    fn glyph(font: *const Font, code: u32, len: u8) Glyph {
        assert(len >= 1);
        assert(len <= cmap_mod.code_bytes_max);
        const text = font.mapped(code);
        return switch (font.kind) {
            .simple => |simple| .{
                .code = code,
                .cid = code,
                .chars = text orelse
                    if (simple.chars[code] != 0) Chars.one(simple.chars[code]) else .{},
                .width = simple.widths[code],
                .space = code == ' ',
            },
            .composite => |composite| composite: {
                const cid = composite.cmap.cid(code);
                break :composite .{
                    .code = code,
                    .cid = cid,
                    .chars = text orelse .{},
                    .width = composite.widths.of(cid),
                    // Word spacing widens a one-byte 32 alone, in any font (9.3.3)
                    .space = len == 1 and code == ' ',
                };
            },
        };
    }
};

pub const Glyphs = struct {
    font: *const Font,
    string: []const u8,
    at: u32 = 0,

    pub fn next(glyphs: *Glyphs) ?Glyph {
        assert(glyphs.at <= glyphs.string.len);
        const rest = glyphs.string[glyphs.at..];
        const code: cmap_mod.Code = switch (glyphs.font.kind) {
            .simple => if (rest.len > 0) .{ .value = rest[0], .len = 1 } else return null,
            .composite => |composite| composite.cmap.next(rest) orelse return null,
        };
        glyphs.at += code.len;
        assert(glyphs.at <= glyphs.string.len);
        return glyphs.font.glyph(code.value, code.len);
    }
};

/// The most a font's CMap stream may hold once unpacked: past any real font's.
const cmap_size_max = 1 << 24;

/// A composite font's `/Encoding`: `Identity-H` or `-V` by name, or an embedded CMap.
/// A predefined CJK CMap by name is read as the identity (cmap.zig).
fn encoding_cmap(
    doc: *Document,
    work: std.mem.Allocator,
    dict: Dict,
) error{OutOfMemory}!cmap_mod.Cmap {
    // A name: the identity, or one noface can't read
    const data = try optional_stream(doc, work, dict.get("Encoding")) orelse return .identity;
    assert(data.len <= cmap_size_max);
    const cmap = try cmap_mod.read(work, data);
    assert(cmap.spaces_count > 0); // The identity's when it names none
    return cmap;
}

/// Whether `given` names an identity CMap (9.7.5.2): `Identity-H` or `Identity-V`.
fn identity_named(given: Object) bool {
    const name = given.as_name() orelse return false;
    assert(name.len <= lexer.file_size_max);
    return std.mem.eql(u8, name, "Identity-H") or std.mem.eql(u8, name, "Identity-V");
}

/// The stream `given` refers to, a font's optional map, unpacked into `work`; null for
/// none, or for one that can't be read, which is passed over.
fn optional_stream(
    doc: *Document,
    work: std.mem.Allocator,
    given: ?Object,
) error{OutOfMemory}!?[]const u8 {
    const map_object = given orelse return null;
    if (map_object != .ref) return null; // A map is a stream, which only a reference can be
    const stream = try doc.stream(work, map_object.ref) orelse return null;
    assert(stream.num == map_object.ref.num); // Its key the table's, as `stream` gives it
    const decoded = doc.decoded(work, stream, cmap_size_max) catch |err| {
        try document.pass_over(err);
        return null; // Damaged, or of a filter noface can't undo
    };
    if (decoded.undecoded != null) return null; // A picture codec's bytes are no map
    assert(decoded.bytes.len <= cmap_size_max);
    return decoded.bytes;
}

/// A simple font's code: one byte (9.6.6), so 256 of them.
const simple_codes = 256;
const simple_code_bounds: lexer.Bounds = .{ .min = 0, .max = simple_codes - 1 };

/// A simple font's characters, its encoding's (`Encoding`), and its widths: its
/// `/Widths` from `/FirstChar`, or a standard font's own by character when it gives
/// none.
fn read_simple(doc: *Document, dict: Dict) error{OutOfMemory}!Font.Simple {
    var simple: Font.Simple = .{
        .chars = (try Encoding.of(doc, dict)).chars(),
        .widths = @splat(width_unknown),
    };
    const first_object = try doc.deref(dict.get("FirstChar") orelse .null);
    const list = try doc.deref(dict.get("Widths") orelse .null);
    if (first_object != .integer or list != .array) {
        // None given: a standard font's own, by each code's character
        const base_font = try doc.deref(dict.get("BaseFont") orelse .null);
        if (standard(base_font.as_name() orelse "")) |font| {
            for (&simple.widths, simple.chars) |*width, char| width.* = standard_width(font, char);
        }
        return simple;
    }
    const first = first_object.int_in(u32, simple_code_bounds) orelse return simple;
    // A Type 3 font's widths are in its glyph space (9.6.5), the others' in thousandths
    const glyph_space = try type3_matrix(doc, dict) orelse font_matrix_default;
    const scale = glyph_space.a * thousandths;
    // A code the list doesn't cover is as wide as `/MissingWidth` says, 0 when it says
    // none (9.6.2.1, table 122), not half an em: the font gives its widths
    const missing = try missing_width(doc, dict) orelse missing_width_default;
    simple.widths = @splat(missing * scale);
    assert(first < simple_codes);
    const count = @min(list.array.len, simple_codes - first);
    for (list.array[0..count], first..) |item, code| {
        const width = (try doc.deref(item)).number() orelse continue;
        simple.widths[code] = @as(f32, @floatCast(width)) * scale;
    }
    assert(first + count <= simple_codes);
    return simple;
}

/// A composite font's widths (9.7.4.3): its runs of CIDs from `/W`, made disjoint and
/// sorted (ranges.zig), each found by halves, and the default `/DW` for a CID none gives.
const CidWidths = struct {
    runs: []const Run = &.{},
    widths: []const f32 = &.{},
    default: f32 = 1000,

    /// CIDs `first` to `last`: one width each from `widths[at..]` (`c [w1 w2 ...]`), or
    /// the one at `at` for all (`first last w`).
    const Run = struct {
        first: u32,
        last: u32,
        at: u32,
        each: bool,

        /// Its CIDs from `first` to `last`, with their widths (ranges.zig).
        pub fn part(run: Run, first: u32, last: u32) Run {
            assert(run.first <= first);
            assert(last <= run.last);
            const at = if (run.each) run.at + (first - run.first) else run.at;
            return .{ .first = first, .last = last, .at = at, .each = run.each };
        }
    };

    fn of(cid_widths: *const CidWidths, cid: u32) f32 {
        // The runs starting at or before it, the last of them the one that may hold it
        const before = std.sort.partitionPoint(Run, cid_widths.runs, cid, starts_by);
        assert(before <= cid_widths.runs.len);
        if (before == 0) return cid_widths.default;
        const run = cid_widths.runs[before - 1];
        assert(run.first <= cid);
        if (cid > run.last) return cid_widths.default;
        return cid_widths.widths[if (run.each) run.at + (cid - run.first) else run.at];
    }

    fn copy(cid_widths: *const CidWidths, alloc: std.mem.Allocator) error{OutOfMemory}!CidWidths {
        const kept: CidWidths = .{
            .runs = try alloc.dupe(Run, cid_widths.runs),
            .widths = try alloc.dupe(f32, cid_widths.widths),
            .default = cid_widths.default,
        };
        assert(kept.runs.len == cid_widths.runs.len);
        assert(kept.widths.len == cid_widths.widths.len);
        return kept;
    }

    /// `/W` and `/DW` of the font's descendant, read into `work`: its first
    /// `ranges.ranges_max` runs, where they overlap each CID the last's.
    fn read(doc: *Document, work: std.mem.Allocator, dict: Dict) error{OutOfMemory}!CidWidths {
        var cid_widths: CidWidths = .{};
        const kids = try doc.deref(dict.get("DescendantFonts") orelse return cid_widths);
        if (kids != .array or kids.array.len == 0) return cid_widths;
        const descendant = try doc.dict_of(kids.array[0]) orelse return cid_widths;
        const dw = try doc.deref(descendant.get("DW") orelse .null);
        if (dw.number()) |given| cid_widths.default = @floatCast(given);
        const list = try doc.deref(descendant.get("W") orelse return cid_widths);
        if (list != .array) return cid_widths;
        var runs: std.ArrayList(Run) = .empty;
        var widths: std.ArrayList(f32) = .empty;
        var index: u32 = 0;
        // Each turn takes two or three of its items
        for (0..list.array.len) |_| {
            if (index + 1 >= list.array.len) break;
            if (runs.items.len == ranges_mod.ranges_max) break;
            const first = (try doc.deref(list.array[index])).number() orelse break;
            const second = try doc.deref(list.array[index + 1]);
            if (second == .array) {
                index += 2;
                const first_cid = cid_of(first) orelse continue;
                if (second.array.len == 0) continue;
                const at: u32 = @intCast(widths.items.len);
                for (second.array) |item| {
                    const width = (try doc.deref(item)).number() orelse cid_widths.default;
                    try widths.append(work, @floatCast(width));
                }
                const count = @min(second.array.len, cid_max + 1 - first_cid);
                const last: u32 = first_cid + @as(u32, @intCast(count)) - 1;
                try runs.append(work, .{
                    .first = first_cid,
                    .last = last,
                    .at = at,
                    .each = true,
                });
            } else {
                if (index + 2 >= list.array.len) break;
                const last = second.number() orelse break;
                const width = (try doc.deref(list.array[index + 2])).number() orelse break;
                index += 3;
                const low = cid_of(first) orelse 0;
                const high = cid_of(last) orelse 0;
                if (high < low) continue; // A range of none
                const at: u32 = @intCast(widths.items.len);
                try widths.append(work, @floatCast(width));
                try runs.append(work, .{ .first = low, .last = high, .at = at, .each = false });
            }
        }
        for (runs.items) |run| assert(run.at < widths.items.len);
        cid_widths.runs = try ranges_mod.disjoint(Run, work, runs.items);
        cid_widths.widths = widths.items;
        assert(cid_widths.runs.len <= 2 * runs.items.len);
        return cid_widths;
    }
};

/// Whether `run` starts at or before `cid`: true for a sorted list's first ones.
fn starts_by(cid: u32, run: CidWidths.Run) bool {
    return run.first <= cid;
}

/// The highest CID there is (9.7.4.1).
const cid_max = 0xffff;
/// The highest Unicode character.
const code_point_max = 0x10ffff;

/// The standard font a base font name is, its subset tag (`ABCDEF+`) left off.
fn standard(base_font: []const u8) ?*const standard_widths.Font {
    const name = without_subset_tag(base_font);
    assert(name.len <= base_font.len);
    for (&standard_widths.fonts) |*font| {
        assert(font.name.len > 0);
        if (std.mem.eql(u8, font.name, name)) return font;
    }
    return null;
}

/// A standard font's width for `char`, its default for one it has none for.
fn standard_width(font: *const standard_widths.Font, char: u21) f32 {
    const Width = standard_widths.Width;
    assert(font.widths.len > 0);
    assert(font.default > 0 or font.widths.len > 0);
    const found = std.sort.binarySearch(Width, font.widths, char, struct {
        fn order(code_point: u21, width: Width) std.math.Order {
            return std.math.order(code_point, width.code_point);
        }
    }.order);
    return @floatFromInt(if (found) |index| font.widths[index].width else font.default);
}

/// A number the file gives as a CID: a whole one from 0 to `cid_max`, else none.
fn cid_of(number: f64) ?u32 {
    if (!(number >= 0 and number <= cid_max)) return null;
    return @intFromFloat(number);
}

fn missing_width(doc: *Document, dict: Dict) error{OutOfMemory}!?f32 {
    const descriptor = try doc.dict_of(dict.get("FontDescriptor")) orelse return null;
    const missing = (try doc.deref(descriptor.get("MissingWidth") orelse return null)).number();
    return if (missing) |width| @floatCast(width) else null;
}

/// A simple font's encoding as its dictionary gives it (9.6.6.1): the base encoding it
/// names, if any, and the glyph names its `/Differences` put over that. With no base
/// named, a font program's own encoding is its base: the standard Symbol font's its
/// own (annex D.5), and Standard as the characters of any other's.
/// The names are the document's, lasting while it's open.
pub const Encoding = struct {
    base: ?Base = null,
    differences: [simple_codes]?[]const u8 = @splat(null),
    /// The characters of the font's own encoding, which no base named stands for.
    own: Own = .standard,

    /// The base encodings a font may name (annex D) whose characters are known.
    /// MacExpertEncoding names an expert set's glyphs, which no table here gives: read
    /// as none named, as an unknown name is.
    pub const Base = enum { standard, win_ansi, mac_roman };

    /// A font's own encoding, as far as it's known without its program: the standard
    /// Symbol font's (9.6.2.2), else taken for Standard.
    pub const Own = enum { standard, symbol };

    /// The encoding of simple font `dict`: its `/Encoding` name, or its dictionary's
    /// `/BaseEncoding` and `/Differences`; and its own, by its `/BaseFont`.
    pub fn of(doc: *Document, dict: Dict) error{OutOfMemory}!Encoding {
        assert(doc.pages.len > 0 or doc.table.entries.len > 0); // An open document's
        var encoding: Encoding = .{};
        const base_font = try doc.deref(dict.get("BaseFont") orelse .null);
        const font_name = without_subset_tag(base_font.as_name() orelse "");
        if (std.mem.eql(u8, font_name, "Symbol")) encoding.own = .symbol;
        const given = try doc.deref(dict.get("Encoding") orelse return encoding);
        const base_name: ?[]const u8 = switch (given) {
            .name => |name| name,
            .dict => |d| if (d.get("BaseEncoding")) |named| named.as_name() else null,
            .null, .boolean, .integer, .real, .string, .array, .ref => null,
        };
        if (base_name) |name| encoding.base = base_named(name);
        if (given != .dict) return encoding;
        const differences = try doc.deref(given.dict.get("Differences") orelse return encoding);
        if (differences != .array) return encoding;
        // The next code a name is given to: one past the codes for a number that's none
        // of them, whose names are then passed over, so no count from any number overflows
        var code: u32 = 0;
        for (differences.array) |item| {
            const value = try doc.deref(item);
            switch (value) {
                .integer => code = value.int_in(u32, simple_code_bounds) orelse simple_codes,
                .name => |name| {
                    if (code < simple_codes) encoding.differences[code] = name;
                    code = @min(code + 1, simple_codes);
                },
                .null, .boolean, .real, .string, .array, .dict, .ref => {},
            }
        }
        assert(code <= simple_codes);
        return encoding;
    }

    /// The characters of the base encoding named, the font's own when none is.
    pub fn base_chars(encoding: *const Encoding) [simple_codes]u21 {
        const named = encoding.base orelse return switch (encoding.own) {
            .standard => encodings.standard,
            .symbol => encodings.symbol,
        };
        const table = switch (named) {
            .standard => encodings.standard,
            .win_ansi => encodings.win_ansi,
            .mac_roman => encodings.mac_roman,
        };
        assert(table[' '] == ' ');
        assert(table['A'] == 'A'); // Each base encoding keeps ASCII's letters
        return table;
    }

    /// Each code's character: its base's, or its difference's name read through the
    /// Adobe Glyph List.
    pub fn chars(encoding: *const Encoding) [simple_codes]u21 {
        var table = encoding.base_chars();
        for (&table, encoding.differences) |*char, name| {
            if (name) |given| char.* = from_glyph_name(given);
        }
        // Every encoding has the space: only a difference names another glyph there
        assert(table[' '] == ' ' or encoding.differences[' '] != null);
        // As do the encodings of Latin letters
        assert(encoding.own == .symbol or table['A'] == 'A' or encoding.differences['A'] != null);
        return table;
    }
};

/// A font name with its subset tag (`ABCDEF+`, 9.6.4) left off.
pub fn without_subset_tag(name: []const u8) []const u8 {
    const plus = std.mem.indexOfScalar(u8, name, '+') orelse return name;
    assert(plus < name.len);
    return name[plus + 1 ..];
}

/// A Type 3 font's `/FontMatrix`, from its glyph space to text space (9.6.5): the
/// default's for one that can't be read, null for a font of any other kind.
// Assertions: it reads the file's own dictionary, whatever it holds.
pub fn type3_matrix(doc: *Document, dict: Dict) error{OutOfMemory}!?Matrix {
    const subtype: Object = try doc.deref(dict.get("Subtype") orelse .null);
    if (!std.mem.eql(u8, subtype.as_name() orelse "", "Type3")) return null;
    const given = try doc.deref(dict.get("FontMatrix") orelse .null);
    if (given != .array) return font_matrix_default;
    const read = Matrix.of(given.array) orelse return font_matrix_default;
    // One that squashes the plane flat draws nothing anyone could see, nor any width
    return if (read.inverted() == null) font_matrix_default else read;
}

fn base_named(name: []const u8) ?Encoding.Base {
    if (std.mem.eql(u8, name, "StandardEncoding")) return .standard;
    if (std.mem.eql(u8, name, "WinAnsiEncoding")) return .win_ansi;
    if (std.mem.eql(u8, name, "MacRomanEncoding")) return .mac_roman;
    return null;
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
    return if (found) |index| list[index].code else null;
}

fn order_name(name: []const u8, entry: glyph_list.Entry) std.math.Order {
    return std.mem.order(u8, name, entry.name);
}

fn hex_code(digits: []const u8) u21 {
    const value = hex.value(digits) orelse return 0;
    if (value > code_point_max or utf16.is_surrogate(@intCast(value))) return 0;
    return @intCast(value);
}

/// A `ToUnicode` CMap's `bfchar` and `bfrange` entries into `map` (9.10.3): codes to
/// the UTF-16BE characters they stand for.
fn read_cmap(alloc: std.mem.Allocator, data: []const u8, map: *Map) error{OutOfMemory}!void {
    assert(data.len <= lexer.file_size_max);
    var writer: MapWriter = .{ .alloc = alloc, .map = map };
    var tokens = Lexer.init(data, 0);
    var mode: enum { none, char, range } = .none;
    var held: [3]lexer.Token = undefined;
    var count: u32 = 0;
    for (0..data.len) |_| {
        if (writer.full()) return;
        const token = (tokens.next() catch return) orelse return;
        if (token == .keyword) {
            const keyword = token.keyword;
            if (std.mem.eql(u8, keyword, "beginbfchar")) mode = .char;
            if (std.mem.eql(u8, keyword, "beginbfrange")) mode = .range;
            if (std.mem.startsWith(u8, keyword, "end")) mode = .none;
            count = 0;
            continue;
        }
        if (mode == .none) continue;
        if (mode == .range and token == .array_open) {
            if (count == 2) try range_array(&writer, &tokens, held[0], held[1]);
            count = 0;
            continue;
        }
        assert(count < held.len);
        held[count] = token;
        count += 1;
        const needed: u32 = if (mode == .char) 2 else 3;
        if (count < needed) continue;
        count = 0;
        if (mode == .char) try put_char(&writer, held[0], held[1]) else try range(&writer, held);
    }
}

/// The most codes a whole `ToUnicode` map is read for: a font selects 65536 glyphs at
/// most (a CID's most, `cid_max`), the map's memory a few megabytes then. And the most
/// times it's written, codes given again counted each time: so no map of a few bytes
/// (a range of every code, repeated) asks for millions of either.
const map_codes_max = cid_max + 1;
const map_writes_max = 4 * map_codes_max;

/// Writes a `ToUnicode` map's codes, `map_codes_max` of them at most, `map_writes_max`
/// times at most.
const MapWriter = struct {
    alloc: std.mem.Allocator,
    map: *Map,
    written: u32 = 0,

    fn full(writer: *const MapWriter) bool {
        assert(writer.written <= map_writes_max);
        assert(writer.map.count() <= map_codes_max);
        return writer.written == map_writes_max or writer.map.count() == map_codes_max;
    }

    /// `code`'s characters put in the map, unless it's full.
    fn put(writer: *MapWriter, code: u32, chars: Chars) error{OutOfMemory}!void {
        assert(chars.len <= chars_max);
        if (writer.full()) return;
        try writer.map.put(writer.alloc, code, chars);
        writer.written += 1;
    }
};

/// A CMap's code: its hex digits as one number.
fn code_of(token: lexer.Token) ?u32 {
    if (token != .hex) return null;
    assert(token.hex.len <= lexer.file_size_max);
    return hex.value(token.hex);
}

/// A CMap's characters: its hex digits' bytes as UTF-16BE, a single byte as Latin-1.
fn chars_of(token: lexer.Token) ?Chars {
    if (token != .hex) return null;
    assert(token.hex.len <= lexer.file_size_max);
    // Two bytes a unit, two units a character at most
    var bytes: [chars_max * 4]u8 = undefined;
    const length = hex.decode(&bytes, token.hex) orelse return null;
    if (length == 1) return Chars.one(bytes[0]); // One byte: Latin-1
    var out: Chars = .{};
    var decoder: utf16.Decoder = .{ .bytes = bytes[0..length] };
    for (0..chars_max) |_| {
        const code_point = decoder.next() orelse break;
        out.code_points[out.len] = code_point;
        out.len += 1;
    }
    assert(out.len <= chars_max);
    return out;
}

fn put_char(writer: *MapWriter, source: lexer.Token, destination: lexer.Token) !void {
    const code = code_of(source) orelse return;
    const chars = chars_of(destination) orelse return;
    try writer.put(code, chars);
}

/// `<low> <high> <destination>`: each code from `low` the characters of `destination`, its
/// last one counted up, while the map has room.
fn range(writer: *MapWriter, entry: [3]lexer.Token) !void {
    const low = code_of(entry[0]) orelse return;
    const high = code_of(entry[1]) orelse return;
    var chars = chars_of(entry[2]) orelse return;
    if (high < low or chars.len == 0) return;
    assert(writer.written <= map_writes_max);
    assert(chars.len <= chars_max);
    // Each turn but the last writes a code: no more turns than the map has room for
    for (0..map_writes_max + 1) |i| {
        if (writer.full()) return;
        const code = low + @as(u32, @intCast(i));
        try writer.put(code, chars);
        if (code == high) return;
        const last = &chars.code_points[chars.len - 1];
        if (last.* < code_point_max) last.* += 1;
    }
}

/// `<low> <high> [<d1> <d2> ...]`: each code its own characters, while the map has room.
// Assertions: it reads the map's words, which are the file's and never asserted.
fn range_array(
    writer: *MapWriter,
    tokens: *Lexer,
    low_token: lexer.Token,
    high_token: lexer.Token,
) !void {
    const low = code_of(low_token) orelse return;
    const high = code_of(high_token) orelse return;
    var code: u64 = low;
    // Each turn takes a token, and the stream has no more tokens than bytes
    for (0..tokens.data.len - tokens.at + 1) |_| {
        const token = (tokens.next() catch return) orelse return;
        if (token == .array_close) return;
        if (code <= high) {
            if (chars_of(token)) |chars| try writer.put(@intCast(code), chars);
        }
        code += 1;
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
    const pdf = try test_files.pdf(alloc, &.{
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
    var glyphs = font.glyphs("AB \x80");
    const first = glyphs.next().?;
    try std.testing.expectEqual(@as(u21, 'A'), first.chars.slice()[0]);
    try std.testing.expectEqual(@as(f32, 700), first.width);
    try std.testing.expectEqual(@as(u21, 0xFB01), glyphs.next().?.chars.slice()[0]);
    try std.testing.expect(glyphs.next().?.space);
    try std.testing.expectEqual(@as(u21, 0x20AC), glyphs.next().?.chars.slice()[0]);
    try std.testing.expect(glyphs.next() == null);
    // Its encoding as named: the base, and each difference's glyph name as given
    const encoding = try Encoding.of(&doc, (try doc.dict_of(fonts.get("F1"))).?);
    try std.testing.expectEqual(Encoding.Base.win_ansi, encoding.base.?);
    try std.testing.expectEqualStrings("fi", encoding.differences[66].?);
    try std.testing.expectEqualStrings("Euro", encoding.differences[128].?);
    try std.testing.expect(encoding.differences[65] == null);
}

test "a font naming no base encoding, or one with no known table, leaves its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 4 0 R /F2 5 0 R >> >> >>",
        "<< /Type /Font /Subtype /Type1 /Encoding << /Differences [97 /g3 /a.sc] >> >>",
        "<< /Type /Font /Subtype /Type1 /Encoding /MacExpertEncoding >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const fonts = (try doc.dict_of(doc.pages[0].resources.get("Font"))).?;
    const own = try Encoding.of(&doc, (try doc.dict_of(fonts.get("F1"))).?);
    try std.testing.expect(own.base == null);
    try std.testing.expectEqualStrings("g3", own.differences['a'].?);
    // As text, a name that says nothing is no character; a variant is its letter's
    const chars = own.chars();
    try std.testing.expectEqual(@as(u21, 0), chars['a']);
    try std.testing.expectEqual(@as(u21, 'a'), chars['b']);
    try std.testing.expectEqual(@as(u21, 'c'), chars['c']); // Standard's, under none
    const expert = try Encoding.of(&doc, (try doc.dict_of(fonts.get("F2"))).?);
    try std.testing.expect(expert.base == null);
}

test "the standard Symbol font's codes are its own encoding's Greek and signs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 4 0 R /F2 5 0 R >> >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+Symbol >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Symbol /Encoding /WinAnsiEncoding >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const fonts = (try doc.dict_of(doc.pages[0].resources.get("Font"))).?;
    const font = try Font.of(&doc, alloc, (try doc.dict_of(fonts.get("F1"))).?);
    var glyphs = font.glyphs("aq");
    try std.testing.expectEqual(@as(u21, 0x3B1), glyphs.next().?.chars.slice()[0]); // Alpha
    try std.testing.expectEqual(@as(u21, 0x3B8), glyphs.next().?.chars.slice()[0]); // Theta
    // A base encoding named is the font's, whatever its own
    const named = try Font.of(&doc, alloc, (try doc.dict_of(fonts.get("F2"))).?);
    try std.testing.expectEqual(@as(u21, 'a'), named.kind.simple.chars['a']);
}

test "a Type 3 font's widths are in its glyph space, a code they don't cover none wide" {
    // Its widths were taken as thousandths whatever its matrix, and a code past them as
    // half an em: a space it gives no width set its words half an em apart
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 4 0 R >> >> >>",
        "<< /Type /Font /Subtype /Type3 /FontMatrix [0.01 0 0 0.01 0 0] /FirstChar 97 " ++
            "/Widths [50] /CharProcs << /square 5 0 R >> " ++
            "/Encoding << /Differences [97 /square /eacute] >> >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const fonts = (try doc.dict_of(doc.pages[0].resources.get("Font"))).?;
    const dict = (try doc.dict_of(fonts.get("F1"))).?;
    const font = try Font.of(&doc, alloc, dict);
    var glyphs = font.glyphs("a b");
    try std.testing.expectEqual(@as(f32, 500), glyphs.next().?.width); // 50 of a hundredth
    try std.testing.expectEqual(@as(f32, 0), glyphs.next().?.width);
    // Its codes read by the names its encoding gives, as any simple font's
    const names = (try Encoding.of(&doc, dict)).differences;
    try std.testing.expectEqualStrings("square", names['a'].?);
    try std.testing.expectEqualStrings("eacute", names['b'].?);
    try std.testing.expect(names['c'] == null);
    try std.testing.expectEqual(@as(u21, 0xE9), font.kind.simple.chars['b']);
    const matrix = (try type3_matrix(&doc, dict)).?;
    try std.testing.expectEqual(@as(f32, 0.01), matrix.a);
}

test "a composite font's codes are split by its own CMap, each width by its CID" {
    // A CMap of one-byte codes: once every composite font was read two bytes a code, so
    // "AB" was one glyph, code 0x4142, and said nothing
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const encoding = "begincmap 1 begincodespacerange <00> <ff> endcodespacerange " ++
        "1 begincidrange <20> <7e> 1 endcidrange endcmap";
    const to_unicode = "begincmap 1 beginbfrange <41> <42> <0041> endbfrange endcmap";
    const stream = "<< /Length {d} >>\nstream\n{s}\nendstream";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /Font /Subtype /Type0 /Encoding 5 0 R /ToUnicode 6 0 R " ++
            "/DescendantFonts [7 0 R] >>",
        try std.fmt.allocPrint(alloc, stream, .{ encoding.len, encoding }),
        try std.fmt.allocPrint(alloc, stream, .{ to_unicode.len, to_unicode }),
        "<< /Type /Font /Subtype /CIDFontType2 /DW 1000 " ++
            "/W [1 [100 200] 5 9 300 34 [700 710]] >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const font = try Font.of(&doc, alloc, (try doc.dict_of(.{ .ref = .{ .num = 4, .gen = 0 } })).?);
    var glyphs = font.glyphs("AB ");
    const first = glyphs.next().?;
    try std.testing.expectEqual(@as(u21, 'A'), first.chars.slice()[0]);
    try std.testing.expectEqual(@as(u32, 'A' - 0x20 + 1), first.cid);
    try std.testing.expectEqual(@as(f32, 700), first.width);
    try std.testing.expectEqual(@as(f32, 710), glyphs.next().?.width);
    const space = glyphs.next().?;
    try std.testing.expect(space.space); // A one-byte 32: word spacing widens it
    try std.testing.expect(glyphs.next() == null);
    // Each run found by its CID, a CID no run gives the default
    const widths = font.kind.composite.widths;
    const want = [_][2]f32{ .{ 2, 200 }, .{ 7, 300 }, .{ 4, 1000 }, .{ 35, 710 }, .{ 99, 1000 } };
    for (want) |pair| try std.testing.expectEqual(pair[1], widths.of(@intFromFloat(pair[0])));
}

test "a standard font with no widths given takes its own, by character" {
    const helvetica = standard("ABCDEF+Helvetica").?;
    try std.testing.expectEqual(@as(f32, 278), standard_width(helvetica, ' '));
    try std.testing.expectEqual(@as(f32, 722), standard_width(helvetica, 'H'));
    try std.testing.expectEqual(@as(f32, 600), standard_width(standard("Courier").?, 'i'));
    try std.testing.expect(standard("NotAFont") == null);
}
