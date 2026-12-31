//! What a font's codes in a page's strings mean as text (ISO 32000-1, 9.10): the Unicode
//! characters each stands for and how wide it is. A `ToUnicode` map wins when the font has
//! one; else a simple font's encoding, or the CID a composite font's CMap (cmap.zig) gives.
//! Drawing the glyphs is the renderer's; this is only what they say and where they sit.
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
const cjk = @import("cjk.zig");
const cjk_tables = @import("cjk_tables.zig");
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
/// The width of a code a simple font's `/Widths` doesn't cover when its descriptor gives
/// no `/MissingWidth` (9.8.1, table 122).
const missing_width_default = 0;
/// Widths are in thousandths of a unit of text space (9.2.4).
const thousandths = @import("text_state.zig").thousandths;
/// Glyph space to text space for a font that gives none that can be drawn through
/// (9.2.4; 9.6.5, table 112).
pub const glyph_space_default: Matrix = .{ .a = 0.001, .d = 0.001 };

/// A `ToUnicode` map: code to characters.
pub const Map = std.AutoHashMapUnmanaged(u32, Chars);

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

/// Which way a font's glyphs are set: its CMap's for a composite font, across for any
/// other (9.7.4.3).
pub const Writing = cmap_mod.Writing;

/// How a glyph moves the text on (9.7.4.3), in thousandths of the font size.
pub const Metrics = struct {
    writing: Writing,
    /// Its displacement along the way it's set: its width across, below 0 down.
    advance: f32,
    /// Its position vector, from the origin its program draws it at to the one it's set
    /// from: none across.
    origin: [2]f32,
};

/// One code read from a string: what it says and how it moves the text on.
pub const Glyph = struct {
    code: u32,
    /// The glyph the code selects in a composite font's program: its CID, by the
    /// font's CMap. A simple font's code selects its glyph itself: the code again.
    cid: u32,
    chars: Chars,
    metrics: Metrics,
    /// Whether it's a one-byte 32, which word spacing (`Tw`) widens in any font (9.3.3).
    space: bool,
};

pub const Font = struct {
    kind: Kind,
    to_unicode: Map = .empty,
    /// The font names an identity CMap for its `ToUnicode`, where a stream belongs: its
    /// two-byte codes are the UTF-16 characters they spell.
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

    /// A composite font: its CMap, and its descendant's metrics by CID (9.7.4.3).
    pub const Composite = struct {
        cmap: cmap_mod.Cmap,
        /// The Chinese, Japanese or Korean collection its CIDs are of; null for another.
        ordering: ?cjk.Ordering = null,
        /// `/W`, and `/DW` for a CID it doesn't give.
        widths: CidMetrics(1) = .{},
        width_default: f32 = width_default,
        /// `/W2`: vertical displacements and position vectors.
        verticals: CidMetrics(3) = .{},
        /// `/DW2`: the position vector's height and the vertical displacement; its
        /// width is half the glyph's own.
        vertical_default: [2]f32 = vertical_default,

        /// How the glyph `cid` selects moves the text on, the way the CMap sets it.
        fn metrics(composite: *const Composite, cid: u32) Metrics {
            const given_width = composite.widths.of(cid);
            const width = if (given_width) |given| given[0] else composite.width_default;
            const set: Metrics = switch (composite.cmap.writing) {
                .horizontal => .{ .writing = .horizontal, .advance = width, .origin = @splat(0) },
                .vertical => vertical: {
                    const given = composite.verticals.of(cid) orelse [3]f32{
                        composite.vertical_default[1],
                        width / 2,
                        composite.vertical_default[0],
                    };
                    const origin: [2]f32 = .{ given[1], given[2] };
                    const advance = given[0];
                    break :vertical .{ .writing = .vertical, .advance = advance, .origin = origin };
                },
            };
            assert(set.writing == composite.cmap.writing);
            if (set.writing == .horizontal) assert(set.advance == width);
            return set;
        }
    };

    /// Which way the font's glyphs are set.
    pub fn writing(font: *const Font) Writing {
        return switch (font.kind) {
            .simple => .horizontal,
            .composite => |*composite| composite.cmap.writing,
        };
    }

    /// The font `dict` describes, its maps read from `doc` into `work`, the page's
    /// memory (`copy` keeps it past the page): without a map that can't be read.
    pub fn of(doc: *Document, work: std.mem.Allocator, dict: Dict) error{OutOfMemory}!Font {
        assert(doc.is_open());
        const subtype_object: Object = dict.get("Subtype") orelse .null;
        const subtype = subtype_object.as_name() orelse "";
        var font: Font = .{ .kind = if (std.mem.eql(u8, subtype, "Type0")) .{
            .composite = try read_composite(doc, work, dict),
        } else .{ .simple = try read_simple(doc, dict) } };
        assert(font.to_unicode.count() == 0);
        const named = try doc.deref(dict.get("ToUnicode") orelse .null);
        font.identity_text = font.kind == .composite and identity_named(named);
        const data = try optional_stream(doc, work, dict.get("ToUnicode")) orelse return font;
        const selects = switch (font.kind) {
            .simple => &cmap_mod.Cmap.identity,
            .composite => |*composite| &composite.cmap,
        };
        try read_cmap(work, data, &font.to_unicode, selects);
        assert(font.to_unicode.count() <= map_codes_max);
        return font;
    }

    /// The font with all it points to copied into `alloc`, so it outlasts the page's
    /// memory it was read into.
    pub fn copy(font: *const Font, alloc: std.mem.Allocator) error{OutOfMemory}!Font {
        var kept = font.*;
        switch (font.kind) {
            .simple => {},
            .composite => |composite| kept.kind = .{ .composite = .{
                .cmap = try composite.cmap.copy(alloc),
                .ordering = composite.ordering,
                .widths = try composite.widths.copy(alloc),
                .width_default = composite.width_default,
                .verticals = try composite.verticals.copy(alloc),
                .vertical_default = composite.vertical_default,
            } },
        }
        kept.to_unicode = try font.to_unicode.clone(alloc);
        assert(kept.to_unicode.count() == font.to_unicode.count());
        assert(std.meta.activeTag(kept.kind) == std.meta.activeTag(font.kind));
        return kept;
    }

    /// Whether the widths the font gives its glyphs differ, those it gives none (0)
    /// left out: it isn't fixed-pitch then, whatever its descriptor's flag says (9.8.2).
    pub fn widths_vary(font: *const Font) bool {
        return switch (font.kind) {
            .simple => |*simple| differ(&simple.widths),
            .composite => |*composite| differ(@ptrCast(composite.widths.values)),
        };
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
        assert(font.kind == .composite);
        if (code > utf16.unit_max or code == 0 or utf16.is_surrogate(@intCast(code))) return null;
        return Chars.one(@intCast(code));
    }

    /// Code `code`, `len` bytes long, as a glyph: its characters by the `ToUnicode` map,
    /// else its simple font's encoding or its composite font's collection (9.10.2).
    fn glyph(font: *const Font, code: u32, len: u8) Glyph {
        assert(len >= 1);
        assert(len <= cmap_mod.code_bytes_max);
        const text = font.mapped(code);
        return switch (font.kind) {
            .simple => |*simple| .{
                .code = code,
                .cid = code,
                .chars = text orelse
                    if (simple.chars[code] != 0) Chars.one(simple.chars[code]) else .{},
                .metrics = .{
                    .writing = .horizontal,
                    .advance = simple.widths[code],
                    .origin = @splat(0),
                },
                .space = code == ' ',
            },
            .composite => |*composite| composite: {
                const cid = composite.cmap.cid(code);
                break :composite .{
                    .code = code,
                    .cid = cid,
                    .chars = text orelse collection_chars(composite.ordering, cid),
                    .metrics = composite.metrics(cid),
                    .space = len == 1 and code == ' ',
                };
            },
        };
    }
};

/// Whether two of `widths` that aren't 0 differ.
fn differ(widths: []const f32) bool {
    var first: f32 = 0;
    for (widths) |width| {
        if (width == 0) continue;
        if (first == 0) first = width;
        if (width != first) return true;
    }
    assert(first == 0 or widths.len > 0);
    return false;
}

/// The character CID `cid` of collection `ordering` stands for: none for none, or for
/// a font of no Chinese, Japanese or Korean collection.
fn collection_chars(ordering: ?cjk.Ordering, cid: u32) Chars {
    const collection = ordering orelse return .{};
    const char = cjk_tables.char(collection, cid);
    if (char == 0) return .{};
    assert(char <= code_point_max);
    return Chars.one(char);
}

pub const Glyphs = struct {
    font: *const Font,
    string: []const u8,
    at: u32 = 0,

    pub fn next(glyphs: *Glyphs) ?Glyph {
        assert(glyphs.at <= glyphs.string.len);
        const rest = glyphs.string[glyphs.at..];
        const code: cmap_mod.Code = switch (glyphs.font.kind) {
            .simple => if (rest.len > 0) .{ .value = rest[0], .len = 1 } else return null,
            .composite => |*composite| composite.cmap.next(rest) orelse return null,
        };
        glyphs.at += code.len;
        assert(glyphs.at <= glyphs.string.len);
        return glyphs.font.glyph(code.value, code.len);
    }
};

/// The most a font's CMap stream may hold once unpacked: past any real font's.
const cmap_size_max = 1 << 24;

/// The end of a predefined CMap's name that sets its glyphs down, as `Identity-V` and
/// each vertical CJK CMap is named (9.7.5.2, table 118).
const vertical_name_end = "-V";

/// A composite font's `/Encoding`: an embedded CMap, a predefined CJK one by name
/// (cjk_tables.zig), or for any other name the identity, set down when the name says so.
fn encoding_cmap(
    doc: *Document,
    work: std.mem.Allocator,
    dict: Dict,
) error{OutOfMemory}!cmap_mod.Cmap {
    const data = try optional_stream(doc, work, dict.get("Encoding")) orelse {
        const name = (try doc.deref(dict.get("Encoding") orelse .null)).as_name() orelse "";
        if (cjk_tables.table(name)) |table| return .of_table(table);
        var named: cmap_mod.Cmap = .identity;
        if (std.mem.endsWith(u8, name, vertical_name_end)) named.writing = .vertical;
        return named;
    };
    assert(data.len <= cmap_size_max);
    const cmap = try cmap_mod.read(work, data);
    assert(cmap.spaces_count > 0);
    return cmap;
}

/// A composite font's CMap, its descendant's metrics (9.7.4.3), and its collection: its
/// predefined CMap's, else its descendant's (9.10.2, step b).
fn read_composite(
    doc: *Document,
    work: std.mem.Allocator,
    dict: Dict,
) error{OutOfMemory}!Font.Composite {
    var composite: Font.Composite = .{ .cmap = try encoding_cmap(doc, work, dict) };
    switch (composite.cmap.cids) {
        .table => |*table| composite.ordering = table.ordering,
        .identity, .ranges => {},
    }
    const descendant = try descendant_of(doc, dict) orelse return composite;
    composite.ordering = composite.ordering orelse try system_ordering(doc, descendant);
    const dw = try doc.deref(descendant.get("DW") orelse .null);
    if (dw.number()) |given| composite.width_default = @floatCast(given);
    const dw2 = try doc.deref(descendant.get("DW2") orelse .null);
    if (dw2 == .array and dw2.array.len == composite.vertical_default.len) {
        for (&composite.vertical_default, dw2.array) |*value, item| {
            value.* = @floatCast((try doc.deref(item)).number() orelse value.*);
        }
    }
    const widths = try doc.deref(descendant.get("W") orelse .null);
    composite.widths = try read_cid_metrics(1, doc, work, widths, .{composite.width_default});
    const verticals = try doc.deref(descendant.get("W2") orelse .null);
    const defaults = composite.vertical_default;
    const fallback: [3]f32 = .{ defaults[1], 0, defaults[0] };
    composite.verticals = try read_cid_metrics(3, doc, work, verticals, fallback);
    assert(composite.cmap.spaces_count > 0);
    assert(composite.widths.runs.len <= 2 * ranges_mod.ranges_max);
    return composite;
}

/// Composite font `dict`'s descendant, the CIDFont its `/DescendantFonts` array holds
/// (9.7.6.1); null for none, as a simple font has.
pub fn descendant_of(doc: *Document, dict: Dict) error{OutOfMemory}!?Dict {
    const kids = try doc.deref(dict.get("DescendantFonts") orelse return null);
    if (kids != .array or kids.array.len == 0) return null;
    return doc.dict_of(kids.array[0]);
}

/// The Chinese, Japanese or Korean collection CIDFont `descendant`'s `/CIDSystemInfo`
/// names (9.7.3); null for another, or none.
fn system_ordering(doc: *Document, descendant: Dict) error{OutOfMemory}!?cjk.Ordering {
    const system = try doc.dict_of(descendant.get("CIDSystemInfo")) orelse return null;
    const registry = try doc.deref(system.get("Registry") orelse .null);
    if (registry != .string) return null;
    const ordering = try ordering_of(doc, descendant) orelse return null;
    return cjk.Ordering.named(registry.string, ordering);
}

/// The character collection CIDFont `descendant`'s `/CIDSystemInfo` names by its
/// `/Ordering` (9.7.3, table 116); null for none given as a string.
pub fn ordering_of(doc: *Document, descendant: Dict) error{OutOfMemory}!?[]const u8 {
    const system = try doc.dict_of(descendant.get("CIDSystemInfo")) orelse return null;
    const ordering = try doc.deref(system.get("Ordering") orelse .null);
    return if (ordering == .string) ordering.string else null;
}

/// Whether `given` names an identity CMap (9.7.5.2): `Identity-H` or `Identity-V`.
fn identity_named(given: Object) bool {
    const name = given.as_name() orelse return false;
    assert(name.len <= lexer.file_size_max);
    return std.mem.eql(u8, name, "Identity-H") or std.mem.eql(u8, name, "Identity-V");
}

/// The stream `given` refers to, a font's optional map, unpacked into `work`; null for
/// none, or for one that can't be read or is larger than `cmap_size_max`.
fn optional_stream(
    doc: *Document,
    work: std.mem.Allocator,
    given: ?Object,
) error{OutOfMemory}!?[]const u8 {
    assert(doc.is_open());
    const map_object = given orelse return null;
    if (map_object != .ref) return null;
    const unpacked = try doc.stream_bytes(work, map_object.ref, cmap_size_max) orelse return null;
    if (unpacked.bytes.len > cmap_size_max) {
        const unfiltered = unpacked.read == 0;
        assert(unfiltered);
        return null;
    }
    return unpacked.bytes;
}

/// A simple font's code: one byte (9.6.6), so 256 of them.
const simple_codes = 256;
const simple_code_bounds: lexer.Bounds = .{ .min = 0, .max = simple_codes - 1 };

/// A simple font's characters, its encoding's, and its widths: its `/Widths`, else its
/// `own_widths` for a code between `/FirstChar` and `/LastChar`, or for all with no list.
fn read_simple(doc: *Document, dict: Dict) error{OutOfMemory}!Font.Simple {
    var simple: Font.Simple = .{
        .chars = (try Encoding.of(doc, dict)).chars(),
        .widths = undefined,
    };
    const own = try own_widths(doc, dict);
    for (&simple.widths, simple.chars) |*width, char| width.* = standard_width(own, char);
    const first_object = try doc.deref(dict.get("FirstChar") orelse .null);
    const list = try doc.deref(dict.get("Widths") orelse .null);
    if (list != .array) return simple;
    const first = first_object.int_in(u32, simple_code_bounds) orelse return simple;
    assert(first < simple_codes);
    const count: u32 = @intCast(@min(list.array.len, simple_codes - first));
    const last_object = try doc.deref(dict.get("LastChar") orelse .null);
    const last_listed = first + @max(count, 1) - 1;
    const last = @max(first, last_object.int_in(u32, simple_code_bounds) orelse last_listed);
    const widths_space = try type3_matrix(doc, dict) orelse glyph_space_default;
    const to_thousandths = widths_space.a * thousandths;
    const missing = try missing_width(doc, dict) orelse missing_width_default;
    for (&simple.widths, 0..) |*width, code| {
        const covered = first <= code and code <= last;
        if (!covered) width.* = missing * to_thousandths;
    }
    for (list.array[0..count], first..) |item, code| {
        const width = (try doc.deref(item)).number() orelse continue;
        simple.widths[code] = @as(f32, @floatCast(width)) * to_thousandths;
    }
    assert(first + count <= simple_codes);
    assert(last < simple_codes);
    return simple;
}

/// The metrics a simple font's codes take where it gives no widths: a standard font's own
/// (9.6.2.2), else those of the standard font of its kind (`Described.standard_like`).
fn own_widths(doc: *Document, dict: Dict) error{OutOfMemory}!*const standard_widths.Font {
    const descriptor = try doc.dict_of(dict.get("FontDescriptor"));
    const described: Described = try .of(doc, dict, descriptor);
    const own = standard(described.name) orelse described.standard_like();
    assert(own.widths.len > 0);
    return own;
}

/// The width a composite font's glyph has when neither `/W` nor `/DW` gives one
/// (9.7.4.3, table 117).
const width_default = 1000;
/// `/DW2`'s default (9.7.4.3, table 117): the position vector's height and the vertical
/// displacement, a glyph set down an em below the last, its origin 880 above its own.
const vertical_default: [2]f32 = .{ 880, -1000 };

/// CIDs `first` to `last`, and where their metrics are in `values`.
const CidRun = struct {
    first: u32,
    last: u32,
    at: u32,
    /// Whether each has its own from `at` on (`c [m1 m2 ...]`), or all the one there
    /// (`first last m`).
    each: bool,

    /// Its CIDs from `first` to `last`, with their metrics (ranges.zig).
    pub fn part(run: CidRun, first: u32, last: u32) CidRun {
        assert(run.first <= first);
        assert(last <= run.last);
        const at = if (run.each) run.at + (first - run.first) else run.at;
        return .{ .first = first, .last = last, .at = at, .each = run.each };
    }
};

/// A composite font's metrics by CID (9.7.4.3), `count` numbers each: a width (`/W`),
/// or a vertical displacement and position vector (`/W2`).
fn CidMetrics(comptime count: u32) type {
    comptime assert(count > 0);
    return struct {
        /// Disjoint and sorted (ranges.zig).
        runs: []const CidRun = &.{},
        values: []const Metric = &.{},

        const Table = @This();
        pub const Metric = [count]f32;

        /// The metric the font gives CID `cid`; null for one it gives none.
        fn of(table: *const Table, cid: u32) ?Metric {
            const run = ranges_mod.find(CidRun, table.runs, cid) orelse return null;
            assert(run.first <= cid);
            assert(cid <= run.last);
            return table.values[if (run.each) run.at + (cid - run.first) else run.at];
        }

        fn copy(table: *const Table, alloc: std.mem.Allocator) error{OutOfMemory}!Table {
            const kept: Table = .{
                .runs = try alloc.dupe(CidRun, table.runs),
                .values = try alloc.dupe(Metric, table.values),
            };
            assert(kept.runs.len == table.runs.len);
            assert(kept.values.len == table.values.len);
            return kept;
        }
    };
}

/// The CID metrics, `count` numbers each, that array `list` gives (`/W` or `/W2`), read
/// into `work`: its first `ranges.ranges_max` runs, where they overlap each CID the last's.
fn read_cid_metrics(
    comptime count: u32,
    doc: *Document,
    work: std.mem.Allocator,
    list: Object,
    fallback: [count]f32,
) error{OutOfMemory}!CidMetrics(count) {
    if (list != .array) return .{};
    const items = list.array;
    var runs: std.ArrayList(CidRun) = .empty;
    var values: std.ArrayList([count]f32) = .empty;
    var index: u32 = 0;
    while (index + 1 < items.len and runs.items.len < ranges_mod.ranges_max) {
        const first = (try doc.deref(items[index])).number() orelse break;
        const second = try doc.deref(items[index + 1]);
        if (second == .array) {
            index += 2;
            const first_cid = cid_of(first) orelse continue;
            const array = second.array;
            const run = try read_each(count, doc, work, &values, first_cid, array, fallback);
            try runs.append(work, run orelse continue);
        } else {
            if (index + 1 + count >= items.len) break;
            const last = second.number() orelse break;
            const numbers = items[index + 2 ..][0..count];
            const metric = try metric_numbers(count, doc, numbers) orelse break;
            index += 2 + count;
            const low = cid_of(first) orelse 0;
            const high = cid_of(last) orelse 0;
            if (high < low) continue;
            const at: u32 = @intCast(values.items.len);
            try values.append(work, metric);
            try runs.append(work, .{ .first = low, .last = high, .at = at, .each = false });
        }
    }
    for (runs.items) |run| assert(run.at < values.items.len);
    const kept: CidMetrics(count) = .{
        .runs = try ranges_mod.disjoint(CidRun, work, runs.items),
        .values = values.items,
    };
    assert(kept.runs.len <= 2 * runs.items.len);
    return kept;
}

/// The run of CIDs from `first_cid` that `array` gives a metric each, those
/// metrics added to `values`; null for an array of none.
fn read_each(
    comptime count: u32,
    doc: *Document,
    work: std.mem.Allocator,
    values: *std.ArrayList([count]f32),
    first_cid: u32,
    array: []const Object,
    fallback: [count]f32,
) error{OutOfMemory}!?CidRun {
    assert(first_cid <= cid_max);
    const given: u32 = @intCast(array.len / count);
    if (given == 0) return null;
    const at: u32 = @intCast(values.items.len);
    for (0..given) |entry| {
        const numbers = array[entry * count ..][0..count];
        try values.append(work, try metric_of(count, doc, numbers, fallback));
    }
    const each = @min(given, cid_max + 1 - first_cid);
    const last = first_cid + each - 1;
    const run: CidRun = .{ .first = first_cid, .last = last, .at = at, .each = true };
    assert(values.items.len == at + given);
    assert(run.last <= cid_max);
    return run;
}

/// A run's metric from `numbers`, each that isn't a number `fallback`'s.
fn metric_of(
    comptime count: u32,
    doc: *Document,
    numbers: []const Object,
    fallback: [count]f32,
) error{OutOfMemory}![count]f32 {
    assert(numbers.len == count);
    var metric: [count]f32 = undefined;
    for (&metric, numbers, fallback) |*value, item, otherwise| {
        value.* = @floatCast((try doc.deref(item)).number() orelse otherwise);
    }
    return metric;
}

/// A range's metric from `numbers`; null when one isn't a number.
fn metric_numbers(
    comptime count: u32,
    doc: *Document,
    numbers: []const Object,
) error{OutOfMemory}!?[count]f32 {
    assert(numbers.len == count);
    var metric: [count]f32 = undefined;
    for (&metric, numbers) |*value, item| {
        value.* = @floatCast((try doc.deref(item)).number() orelse return null);
    }
    return metric;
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

/// The characters annex D's encodings give a code of their own that is typographically
/// another's, whose metrics alone a standard font gives (D.2, notes to table D.2).
const typeset_as = [_][2]u21{ .{ non_breaking_space, ' ' }, .{ soft_hyphen, '-' } };
const non_breaking_space = 0x00A0;
const soft_hyphen = 0x00AD;

/// A standard font's width for `char`, as the glyph it's set in (`typeset_as`), its
/// default for one it has none for.
fn standard_width(font: *const standard_widths.Font, char: u21) f32 {
    const Width = standard_widths.Width;
    assert(font.widths.len > 0);
    var set_as = char;
    for (typeset_as) |pair| {
        if (pair[0] == char) set_as = pair[1];
    }
    const found = std.sort.binarySearch(Width, font.widths, set_as, struct {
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

/// The kinds of face a font is drawn in when its own program isn't (9.6.2.2, 9.8.2):
/// sans, serif or monospaced, as the standard fonts are Helvetica, Times and Courier.
pub const Family = enum { sans, serif, mono };

/// A face's weight and slant.
pub const Style = struct { bold: bool, italic: bool };

/// What a font says of itself that the kind of face it's drawn in without its program
/// is chosen by.
pub const Described = struct {
    /// Its `/BaseFont`, its subset tag left on or off.
    name: []const u8,
    /// Its descriptor's flags, weight and slant (9.8.2), 0 for one it doesn't give.
    flags: u32 = 0,
    weight: f32 = 0,
    italic_angle: f32 = 0,
    /// `Font.widths_vary`; false while its widths are being read.
    widths_vary: bool = false,

    /// What font `holder` (a simple font, or a composite one's descendant) and its
    /// `descriptor` say: a standard font may be given without one (9.6.2.2).
    pub fn of(doc: *Document, holder: Dict, descriptor: ?Dict) error{OutOfMemory}!Described {
        assert(doc.is_open());
        const base_font = try doc.deref(holder.get("BaseFont") orelse .null);
        var described: Described = .{ .name = base_font.as_name() orelse "" };
        const given = descriptor orelse return described;
        described.flags = try flags_of(doc, given);
        described.weight = try number_in(doc, given, "FontWeight");
        described.italic_angle = try number_in(doc, given, "ItalicAngle");
        assert(@abs(described.weight) <= number_size_max);
        assert(@abs(described.italic_angle) <= number_size_max);
        return described;
    }

    /// Monospaced for a fixed-pitch font whose widths don't differ or a name that says so,
    /// serif for a serif font or a name that says so, else sans.
    pub fn family(described: *const Described) Family {
        const name = described.name;
        const flags = described.flags;
        var chosen: Family = .sans;
        if (flags & flag_serif != 0 or name_holds(name, &serif_names)) chosen = .serif;
        const fixed_pitch = flags & flag_fixed_pitch != 0 and !described.widths_vary;
        if (fixed_pitch or name_holds(name, &mono_names)) chosen = .mono;
        if (chosen == .sans) assert(!fixed_pitch);
        return chosen;
    }

    /// Bold and italic as its flags, weight and slant say, or its name does
    /// (`Helvetica-BoldOblique`, `Arial,Bold`: 9.6.2.2 and 9.6.3).
    pub fn style(described: *const Described) Style {
        const name = described.name;
        const flags = described.flags;
        const chosen: Style = .{
            .bold = flags & flag_force_bold != 0 or described.weight >= weight_bold_min or
                name_holds(name, &bold_names),
            .italic = flags & flag_italic != 0 or described.italic_angle != 0 or
                name_holds(name, &italic_names),
        };
        if (flags & flag_italic != 0) assert(chosen.italic);
        return chosen;
    }

    /// The standard font of its kind (9.6.2.2), as wide as the face it's drawn in without
    /// its program (render/stand_in.zig).
    fn standard_like(described: *const Described) *const standard_widths.Font {
        const kind = described.style();
        const index = @as(u32, @intFromBool(kind.bold)) | @as(u32, @intFromBool(kind.italic)) << 1;
        const font = standard(standard_names[@backingInt(described.family())][index]).?;
        assert(font.widths.len > 0);
        return font;
    }
};

/// The standard fonts (9.6.2.2) of each `Family`: regular, bold, italic, bold italic.
const standard_names = [3][4][]const u8{
    .{ "Helvetica", "Helvetica-Bold", "Helvetica-Oblique", "Helvetica-BoldOblique" },
    .{ "Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic" },
    .{ "Courier", "Courier-Bold", "Courier-Oblique", "Courier-BoldOblique" },
};

comptime {
    @setEvalBranchQuota(1 << 16);
    for (standard_names) |names| {
        for (names) |name| assert(standard(name) != null);
    }
}

/// The descriptor's flags (9.8.2, table 123), each its bit's value.
const flag_fixed_pitch = 1 << 0;
const flag_serif = 1 << 1;
const flag_italic = 1 << 6;
const flag_force_bold = 1 << 18;
/// The lightest weight that's bold (9.8.1, `/FontWeight`: 700 bold, 400 normal), and
/// semibold's, 600, with it.
const weight_bold_min = 600;

/// The parts of a font's name that say what it is: the standard fonts' own (9.6.2.2)
/// and those of the fonts set in their place (Courier New, Times New Roman).
const mono_names = [_][]const u8{ "Courier", "Mono" };
const serif_names = [_][]const u8{ "Times", "Symbol" };
const bold_names = [_][]const u8{ "Bold", "Black", "Heavy", "Semibold", "Demi" };
const italic_names = [_][]const u8{ "Italic", "Oblique" };

/// Whether font name `name`, as `name_compact` makes it, holds any of `parts`.
pub fn name_holds(name: []const u8, parts: []const []const u8) bool {
    assert(parts.len > 0);
    var compact_bytes: [name_compact_max]u8 = undefined;
    const compact = name_compact(name, &compact_bytes);
    for (parts) |part| {
        assert(part.len > 0);
        if (std.mem.indexOf(u8, compact, part) != null) return true;
    }
    return false;
}

/// A font descriptor's flags (9.8.2), 0 for none or one no flags can be.
pub fn flags_of(doc: *Document, descriptor: Dict) error{OutOfMemory}!u32 {
    const flags_object = descriptor.get("Flags") orelse return 0;
    const value = (try doc.deref(flags_object)).number() orelse return 0;
    if (!(value >= 0 and value <= std.math.maxInt(u32))) return 0;
    return @intFromFloat(value);
}

/// The number `dict` gives `key`, 0 for none, or one of no sensible size.
fn number_in(doc: *Document, dict: Dict, key: []const u8) error{OutOfMemory}!f32 {
    assert(key.len > 0);
    const value = (try doc.deref(dict.get(key) orelse .null)).number() orelse return 0;
    if (!(@abs(value) <= number_size_max)) return 0;
    return @floatCast(value);
}

/// Past any weight (1000 at most) or slant (90 degrees) a font may give.
const number_size_max = 1000;

/// A simple font's encoding as its dictionary gives it (9.6.6.1).
pub const Encoding = struct {
    /// The base encoding it names; null for none, or one not in `Base`.
    base: ?Base = null,
    /// The glyph names its `/Differences` put over that, the document's own bytes.
    differences: [simple_codes]?[]const u8 = @splat(null),
    /// The font program's own encoding, its base when it names none.
    own: Own = .standard,

    /// The base encodings a font may name (annex D) whose characters are known: not
    /// MacExpertEncoding, an expert set's glyphs.
    pub const Base = enum {
        standard,
        win_ansi,
        mac_roman,

        /// Each code's character.
        pub fn table(base: Base) encodings.Table {
            const given = switch (base) {
                .standard => encodings.standard,
                .win_ansi => encodings.win_ansi,
                .mac_roman => encodings.mac_roman,
            };
            assert(given[' '] == ' ');
            assert(given['A'] == 'A');
            return given;
        }
    };

    /// A font's own encoding, as far as it's known by its name: Standard for any but the
    /// standard Symbol and ZapfDingbats fonts (annex D.5, D.6) and Microsoft's symbol fonts.
    pub const Own = enum {
        standard,
        symbol,
        zapf_dingbats,
        webdings,
        wingdings,
        wingdings_2,
        wingdings_3,

        /// The names Microsoft's symbol fonts' begin with (`Wingdings-Regular`,
        /// `Wingdings 2,Bold`), as `name_compact` makes them, one that begins another after it.
        const microsoft = [_]struct { []const u8, Own }{
            .{ "Wingdings2", .wingdings_2 },
            .{ "Wingdings3", .wingdings_3 },
            .{ "Wingdings", .wingdings },
            .{ "Webdings", .webdings },
        };

        /// The own encoding of the font named `name` (its `/BaseFont`).
        fn named(name: []const u8) Own {
            const untagged = without_subset_tag(name);
            if (std.mem.eql(u8, untagged, "Symbol")) return .symbol;
            if (std.mem.eql(u8, untagged, "ZapfDingbats")) return .zapf_dingbats;
            var compact_bytes: [name_compact_max]u8 = undefined;
            const compact = name_compact(name, &compact_bytes);
            for (microsoft) |font| {
                if (std.mem.startsWith(u8, compact, font[0])) return font[1];
            }
            return .standard;
        }

        /// Whether the font's every glyph is a sign, none of a base encoding's characters,
        /// so a base named for it says nothing of what its codes stand for.
        fn only_signs(own: Own) bool {
            return switch (own) {
                .standard, .symbol, .zapf_dingbats => false,
                .webdings, .wingdings, .wingdings_2, .wingdings_3 => true,
            };
        }

        fn table(own: Own) encodings.Table {
            return switch (own) {
                .standard => encodings.standard,
                .symbol => encodings.symbol,
                .zapf_dingbats => encodings.zapf_dingbats,
                .webdings => encodings.webdings,
                .wingdings => encodings.wingdings,
                .wingdings_2 => encodings.wingdings_2,
                .wingdings_3 => encodings.wingdings_3,
            };
        }
    };

    /// The encoding of simple font `dict`: its `/Encoding` name, or its dictionary's
    /// `/BaseEncoding` and `/Differences`; and its own, by its `/BaseFont`.
    pub fn of(doc: *Document, dict: Dict) error{OutOfMemory}!Encoding {
        assert(doc.is_open());
        var encoding: Encoding = .{};
        const base_font = try doc.deref(dict.get("BaseFont") orelse .null);
        encoding.own = .named(base_font.as_name() orelse "");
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
        const past_every_code = simple_codes;
        var code: u32 = 0;
        for (differences.array) |item| {
            const value = try doc.deref(item);
            switch (value) {
                .integer => code = value.int_in(u32, simple_code_bounds) orelse past_every_code,
                .name => |name| {
                    if (code < past_every_code) encoding.differences[code] = name;
                    code = @min(code + 1, past_every_code);
                },
                .null, .boolean, .real, .string, .array, .dict, .ref => {},
            }
        }
        assert(code <= past_every_code);
        return encoding;
    }

    /// Each code's character: its difference's, else its base encoding's or the font's own.
    /// A ZapfDingbats font's differences are read through its own glyph list first.
    pub fn chars(encoding: *const Encoding) [simple_codes]u21 {
        const base = if (encoding.own.only_signs()) null else encoding.base;
        var table = if (base) |named| named.table() else encoding.own.table();
        for (&table, encoding.differences) |*char, name| {
            const given = name orelse continue;
            const dingbat = if (encoding.own == .zapf_dingbats) dingbat_listed(given) else null;
            char.* = dingbat orelse from_glyph_name(given);
        }
        if (encoding.differences[' '] == null) assert(table[' '] == ' ');
        const latin = encoding.own == .standard or base != null;
        if (latin and encoding.differences['A'] == null) assert(table['A'] == 'A');
        return table;
    }
};

/// A font name with its subset tag (`ABCDEF+`, 9.6.4) left off.
pub fn without_subset_tag(name: []const u8) []const u8 {
    const plus = std.mem.indexOfScalar(u8, name, '+') orelse return name;
    assert(plus < name.len);
    return name[plus + 1 ..];
}

/// The longest name a PDF writes (annex C.2, table C.1).
pub const name_compact_max = 127;

/// Font name `name` as its family and style are matched by (9.6.2.2, 9.6.3): without its
/// subset tag, spaces, hyphens and underscores, as much of it as `out` holds.
pub fn name_compact(name: []const u8, out: *[name_compact_max]u8) []const u8 {
    const untagged = without_subset_tag(name);
    var length: u32 = 0;
    for (untagged) |byte| {
        if (byte == ' ' or byte == '-' or byte == '_') continue;
        if (length == out.len) break;
        out[length] = byte;
        length += 1;
    }
    assert(length <= out.len);
    assert(length <= untagged.len);
    return out[0..length];
}

/// A Type 3 font's `/FontMatrix`, from its glyph space to text space (9.6.5), as
/// `glyph_space` takes it; null for a font of any other kind.
pub fn type3_matrix(doc: *Document, dict: Dict) error{OutOfMemory}!?Matrix {
    const subtype: Object = try doc.deref(dict.get("Subtype") orelse .null);
    if (!std.mem.eql(u8, subtype.as_name() orelse "", "Type3")) return null;
    const given = try doc.deref(dict.get("FontMatrix") orelse .null);
    if (given != .array) return glyph_space_default;
    return glyph_space(Matrix.of(given.array));
}

/// `given`, a font's matrix from its glyph space to text space (a Type 3 font's
/// `/FontMatrix`, or its program's own), or the default for one glyphs can't be drawn by.
pub fn glyph_space(given: ?Matrix) Matrix {
    const matrix = given orelse return glyph_space_default;
    const numbers = [_]f32{ matrix.a, matrix.b, matrix.c, matrix.d, matrix.e, matrix.f };
    for (numbers) |number| {
        if (!std.math.isFinite(number)) return glyph_space_default;
    }
    if (!std.math.isFinite(matrix.determinant())) return glyph_space_default;
    const squashed_flat = matrix.inverted() == null;
    if (squashed_flat) return glyph_space_default;
    return matrix;
}

fn base_named(name: []const u8) ?Encoding.Base {
    if (std.mem.eql(u8, name, "StandardEncoding")) return .standard;
    if (std.mem.eql(u8, name, "WinAnsiEncoding")) return .win_ansi;
    if (std.mem.eql(u8, name, "MacRomanEncoding")) return .mac_roman;
    return null;
}

/// The character a glyph name stands for, a variant's (`a.sc`) its plain one's: by the
/// Adobe Glyph List, or as `uniXXXX` and `uXXXX[XX]` spell it; 0 for a name of none.
pub fn from_glyph_name(name: []const u8) u21 {
    const variant_at = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    const plain = if (variant_at > 0) name[0..variant_at] else name;
    assert(plain.len <= name.len);
    if (listed(plain)) |code| return code;
    if (std.mem.startsWith(u8, plain, "uni") and plain.len == "uniXXXX".len) {
        return hex_code(plain["uni".len..]);
    }
    if (plain.len < "uXXXX".len or plain.len > "uXXXXXX".len) return 0;
    return if (plain[0] == 'u') hex_code(plain["u".len..]) else 0;
}

/// The character the Adobe Glyph List gives `name`.
fn listed(name: []const u8) ?u21 {
    const list = &glyph_list.entries;
    const found = std.sort.binarySearch(glyph_list.Entry, list, name, order_name);
    return if (found) |index| list[index].code else null;
}

/// The character the ITC Zapf Dingbats Glyph List gives `name`.
fn dingbat_listed(name: []const u8) ?u21 {
    const list = &glyph_list.dingbats_entries;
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

/// A `ToUnicode` CMap's `bfchar` and `bfrange` entries into `map` (9.10.3), and those of
/// an encoding's operators (`put_cid_ranges`) that aren't the font's own, `selects`.
pub fn read_cmap(
    alloc: std.mem.Allocator,
    data: []const u8,
    map: *Map,
    selects: *const cmap_mod.Cmap,
) error{OutOfMemory}!void {
    assert(data.len <= lexer.file_size_max);
    assert(selects.spaces_count > 0);
    var writer: MapWriter = .{ .alloc = alloc, .map = map };
    _ = try cmap_mod.scan(data, &writer);
    if (!encoding_again(writer.cid_ranges.items, selects)) try put_cid_ranges(&writer);
    assert(writer.written <= map_writes_max);
    assert(writer.cid_ranges.items.len <= ranges_mod.ranges_max);
}

/// Whether `ranges`, a `ToUnicode` map's `cidchar` and `cidrange` entries, are the font's
/// own encoding `selects` written again, which says nothing of what its codes are.
fn encoding_again(ranges: []const cmap_mod.CidRange, selects: *const cmap_mod.Cmap) bool {
    assert(ranges.len <= ranges_mod.ranges_max);
    if (ranges.len == 0) return false;
    var checked: u32 = 0;
    for (ranges) |cid_range| {
        assert(cid_range.first <= cid_range.last);
        const count = @min(cid_range.last - cid_range.first, map_writes_max - checked);
        for (0..count + 1) |i| {
            const code = cid_range.first + @as(u32, @intCast(i));
            if (selects.cid(code) != cid_range.cid +| (code - cid_range.first)) return false;
        }
        checked += count;
        const as_many_as_are_ever_written = checked == map_writes_max;
        if (as_many_as_are_ever_written) break;
    }
    return true;
}

/// The `cidchar` and `cidrange` entries (9.7.5.3) a `ToUnicode` map was written with put in
/// the map: each code the character its number gives, no turn for a number of none.
fn put_cid_ranges(writer: *MapWriter) error{OutOfMemory}!void {
    const ranges = writer.cid_ranges.items;
    assert(ranges.len <= ranges_mod.ranges_max);
    for (ranges) |cid_range| {
        assert(cid_range.first <= cid_range.last);
        const number_last = @as(u64, cid_range.cid) + (cid_range.last - cid_range.first);
        for (char_numbers) |span| {
            const from = @max(cid_range.cid, span[0]);
            const to = @min(number_last, span[1]);
            if (from > to) continue;
            for (@intCast(from)..@intCast(to + 1)) |number| {
                if (writer.full()) return;
                const code = cid_range.first + @as(u32, @intCast(number - cid_range.cid));
                try writer.put(code, Chars.one(@intCast(number)));
            }
        }
    }
    assert(writer.written <= map_writes_max);
}

/// The numbers that are characters, in two spans: past 0, which stands for none, up
/// to the surrogates, and past them to the last (Unicode 3.9).
const char_numbers = [_][2]u32{
    .{ 1, utf16.surrogate_first - 1 },
    .{ utf16.surrogate_last + 1, code_point_max },
};

/// The most codes a whole `ToUnicode` map is read for: as many as the glyphs a font
/// selects.
const map_codes_max = cid_max + 1;
/// The most times it's written, a code given again counted each time.
const map_writes_max = 4 * map_codes_max;

/// Writes a `ToUnicode` map's codes, `map_codes_max` of them at most, `map_writes_max`
/// times at most.
const MapWriter = struct {
    alloc: std.mem.Allocator,
    map: *Map,
    written: u32 = 0,
    /// The map's `cidchar` and `cidrange` entries, the first `ranges.ranges_max`: put in
    /// the map once all are read (`put_cid_ranges`).
    cid_ranges: std.ArrayList(cmap_mod.CidRange) = .empty,

    pub fn full(writer: *const MapWriter) bool {
        assert(writer.written <= map_writes_max);
        assert(writer.map.count() <= map_codes_max);
        return writer.written == map_writes_max or writer.map.count() == map_codes_max;
    }

    /// An entry of the map, as `cmap.scan` hands it: its characters put in the map, or an
    /// encoding's CIDs kept in `cid_ranges`.
    pub fn entry(
        writer: *MapWriter,
        section: cmap_mod.Section,
        held: []const lexer.Token,
        tokens: *Lexer,
    ) error{OutOfMemory}!void {
        assert(held.len <= section.entry_tokens());
        assert(!writer.full());
        switch (section) {
            .bf_char => try put_char(writer, held[0], held[1]),
            .bf_range => {
                const destinations_next_in_tokens = held.len == 2;
                if (destinations_next_in_tokens) {
                    try range_array(writer, tokens, held[0], held[1]);
                } else {
                    try range(writer, held[0..3].*);
                }
            },
            .cid_range => try writer.cid_range(cmap_mod.range_of(held[0], held[1], held[2])),
            .cid_char => try writer.cid_range(cmap_mod.range_of(held[0], held[0], held[1])),
            .codespace => {},
            .none => unreachable,
        }
    }

    /// A `cidchar` or `cidrange` entry, `given` (null for one that isn't read), kept
    /// while there's room.
    fn cid_range(writer: *MapWriter, given: ?cmap_mod.CidRange) error{OutOfMemory}!void {
        const entry_range = given orelse return;
        assert(entry_range.first <= entry_range.last);
        if (writer.cid_ranges.items.len == ranges_mod.ranges_max) return;
        try writer.cid_ranges.append(writer.alloc, entry_range);
    }

    /// `code`'s characters put in the map, while it has room.
    fn put(writer: *MapWriter, code: u32, chars: Chars) error{OutOfMemory}!void {
        assert(chars.len <= chars_max);
        if (writer.full()) return;
        try writer.map.put(writer.alloc, code, chars);
        writer.written += 1;
        assert(writer.map.count() <= writer.written);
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
    const surrogate_pair_bytes = 4;
    var bytes: [chars_max * surrogate_pair_bytes]u8 = undefined;
    const length = hex.decode(&bytes, token.hex) orelse return null;
    if (length == 1) {
        const latin_1 = bytes[0];
        return Chars.one(latin_1);
    }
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
    const codes = @min(high - low, map_writes_max) + 1;
    for (0..codes) |i| {
        if (writer.full()) return;
        try writer.put(low + @as(u32, @intCast(i)), chars);
        const last = &chars.code_points[chars.len - 1];
        if (last.* < code_point_max) last.* += 1;
    }
}

/// `<low> <high> [<d1> <d2> ...]`: each code its own characters, while the map has room.
fn range_array(
    writer: *MapWriter,
    tokens: *Lexer,
    low_token: lexer.Token,
    high_token: lexer.Token,
) !void {
    const low = code_of(low_token) orelse return;
    const high = code_of(high_token) orelse return;
    var code: u64 = low;
    while (tokens.next() catch return) |token| {
        if (token == .array_close) return;
        if (code <= high) {
            if (chars_of(token)) |chars| try writer.put(@intCast(code), chars);
        }
        code += 1;
        assert(tokens.at <= tokens.data.len);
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
    try read_cmap(alloc, cmap, &map, &cmap_mod.Cmap.identity);
    try std.testing.expectEqual(@as(u21, ' '), map.get(3).?.slice()[0]);
    try std.testing.expectEqual(@as(u21, 0x1F600), map.get(0x11).?.slice()[0]);
    try std.testing.expectEqual(@as(u21, 'C'), map.get(0x26).?.slice()[0]);
    try std.testing.expectEqualSlices(u21, &.{ 'f', 'l' }, map.get(0x50).?.slice());
    try std.testing.expectEqual(@as(u21, 0xE9), map.get(0x51).?.slice()[0]);
    try std.testing.expect(map.get(0x27) == null);
}

test "a ToUnicode map written as CID ranges gives their numbers; the font's own, nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var map: Map = .empty;
    const moved = "begincmap 1 begincodespacerange <0003> <0ce6> endcodespacerange " ++
        "2 begincidrange <0003> <0003> 32 <0024> <0026> 65 endcidrange " ++
        "1 begincidchar <0044> 233 endcidchar endcmap";
    try read_cmap(alloc, moved, &map, &cmap_mod.Cmap.identity);
    try std.testing.expectEqual(@as(u21, ' '), map.get(3).?.slice()[0]);
    try std.testing.expectEqual(@as(u21, 'C'), map.get(0x26).?.slice()[0]);
    try std.testing.expectEqual(@as(u21, 0xE9), map.get(0x44).?.slice()[0]);
    try std.testing.expectEqual(@as(u32, 5), map.count());
    var identity: Map = .empty;
    const same = "begincmap 2 begincidrange <0000> <00ff> 0 <0100> <01ff> 256 endcidrange";
    try read_cmap(alloc, same, &identity, &cmap_mod.Cmap.identity);
    try std.testing.expectEqual(@as(u32, 0), identity.count());
    const encoding = try cmap_mod.read(alloc, moved);
    var again: Map = .empty;
    try read_cmap(alloc, moved, &again, &encoding);
    try std.testing.expectEqual(@as(u32, 0), again.count());
}

test "a ToUnicode map's CID ranges that write nothing take no turns from the ranges after" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var data: std.ArrayList(u8) = .empty;
    try data.appendSlice(alloc, "begincmap");
    const section_entries_max = 100;
    const past_unicode = std.fmt.comptimePrint(" <0> <3ffff> {d}", .{code_point_max + 1});
    for (0..ranges_mod.ranges_max / section_entries_max - 1) |_| {
        try data.print(alloc, " {d} begincidrange", .{section_entries_max});
        for (0..section_entries_max) |_| try data.appendSlice(alloc, past_unicode);
        try data.appendSlice(alloc, " endcidrange");
    }
    try data.appendSlice(alloc, " 1 begincidrange <41> <42> 65 endcidrange endcmap");
    var map: Map = .empty;
    try read_cmap(alloc, data.items, &map, &cmap_mod.Cmap.identity);
    try std.testing.expectEqual(@as(u32, 2), map.count());
    try std.testing.expectEqual(@as(u21, 'B'), map.get(0x42).?.slice()[0]);
}

test "a font's widths vary when two it gives differ, the 0s it gives none left out" {
    var simple: Font.Simple = .{ .chars = @splat(0), .widths = @splat(0) };
    simple.widths['a'] = 600;
    simple.widths['b'] = 600;
    const fixed: Font = .{ .kind = .{ .simple = simple } };
    try std.testing.expect(!fixed.widths_vary());
    simple.widths['c'] = 278;
    const proportional: Font = .{ .kind = .{ .simple = simple } };
    try std.testing.expect(proportional.widths_vary());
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
    try std.testing.expectEqual(@as(f32, 700), first.metrics.advance);
    try std.testing.expectEqual(@as(u21, 0xFB01), glyphs.next().?.chars.slice()[0]);
    try std.testing.expect(glyphs.next().?.space);
    try std.testing.expectEqual(@as(u21, 0x20AC), glyphs.next().?.chars.slice()[0]);
    try std.testing.expect(glyphs.next() == null);
    const encoding = try Encoding.of(&doc, (try doc.dict_of(fonts.get("F1"))).?);
    try std.testing.expectEqual(Encoding.Base.win_ansi, encoding.base.?);
    try std.testing.expectEqualStrings("fi", encoding.differences[66].?);
    try std.testing.expectEqualStrings("Euro", encoding.differences[128].?);
    try std.testing.expect(encoding.differences[65] == null);
}

test "a /Differences number that's no code gives its names to none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
        "<< /Type /Font /Subtype /Type1 /Encoding << /Differences " ++
            "[-1 /a 9223372036854775807 /b /c 255 /d /e 65 /f] >> >>",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    const dict = (try doc.dict_of(.{ .ref = .{ .num = 3, .gen = 0 } })).?;
    const encoding = try Encoding.of(&doc, dict);
    try std.testing.expectEqualStrings("d", encoding.differences[255].?);
    try std.testing.expectEqualStrings("f", encoding.differences[65].?);
    var given: u32 = 0;
    for (encoding.differences) |name| given += @intFromBool(name != null);
    try std.testing.expectEqual(2, given);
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
    const chars = own.chars();
    const no_character = 0;
    try std.testing.expectEqual(@as(u21, no_character), chars['a']);
    try std.testing.expectEqual(@as(u21, 'a'), chars['b']);
    try std.testing.expectEqual(Encoding.Own.standard.table()['c'], chars['c']);
    const expert = try Encoding.of(&doc, (try doc.dict_of(fonts.get("F2"))).?);
    try std.testing.expect(expert.base == null);
}

test "the standard Symbol font's codes are its own encoding's Greek and signs, or its base's" {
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
    const alpha: u21 = 0x3B1;
    const theta: u21 = 0x3B8;
    try std.testing.expectEqual(alpha, glyphs.next().?.chars.slice()[0]);
    try std.testing.expectEqual(theta, glyphs.next().?.chars.slice()[0]);
    const named = try Font.of(&doc, alloc, (try doc.dict_of(fonts.get("F2"))).?);
    try std.testing.expectEqual(@as(u21, 'a'), named.kind.simple.chars['a']);
}

test "the standard ZapfDingbats font's codes are its own encoding's dingbats, its names too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 4 0 R /F2 5 0 R >> >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /ZapfDingbats >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /ZapfDingbats " ++
            "/Encoding << /Differences [1 /a109 /a112] >> >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const fonts = (try doc.dict_of(doc.pages[0].resources.get("Font"))).?;
    const own = try Font.of(&doc, alloc, (try doc.dict_of(fonts.get("F1"))).?);
    var glyphs = own.glyphs("\x34\xab ");
    const check: u21 = 0x2714;
    const spade: u21 = 0x2660;
    const club: u21 = 0x2663;
    const spade_width: f32 = 626;
    try std.testing.expectEqual(check, glyphs.next().?.chars.slice()[0]);
    const second = glyphs.next().?;
    try std.testing.expectEqual(spade, second.chars.slice()[0]);
    try std.testing.expectEqual(spade_width, second.metrics.advance);
    try std.testing.expect(glyphs.next().?.space);
    const named = try Font.of(&doc, alloc, (try doc.dict_of(fonts.get("F2"))).?);
    try std.testing.expectEqual(spade, named.kind.simple.chars[1]);
    try std.testing.expectEqual(club, named.kind.simple.chars[2]);
}

test "Microsoft's symbol fonts' codes are their own signs, whatever base their file names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const box = 0x1F78E;
    const box_checked = 0x1F5F9;
    const box_ticked = 0x2611;
    const check = 0x2713;
    const check_heavy = 0x2714;
    const arrow = 0x1F852;
    const registered = 0xAE;
    const fonts = [_]struct { []const u8, u8, u21 }{
        .{ "/Wingdings-Regular /Encoding /MacRomanEncoding", 0xA8, box },
        .{ "/Wingdings-Regular /Encoding /MacRomanEncoding", 0xFE, box_checked },
        .{ "/ABCDEF+Wingdings,Bold /Encoding /WinAnsiEncoding", 0xFC, check },
        .{ "/Wingdings#202", 0x52, box_ticked },
        .{ "/Wingdings3", 0x67, arrow },
        .{ "/Webdings", 0x61, check_heavy },
        .{ "/Wingdings /Encoding << /Differences [1 /a] >>", 1, 'a' },
        .{ "/Helvetica /Encoding /MacRomanEncoding", 0xA8, registered },
    };
    for (fonts) |font| {
        const pdf = try test_files.pdf(alloc, &.{
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 4 0 R >> >> >>",
            try std.fmt.allocPrint(
                alloc,
                "<< /Type /Font /Subtype /TrueType /BaseFont {s} >>",
                .{font[0]},
            ),
        });
        var doc = try Document.open(alloc, pdf, "");
        const listed_fonts = (try doc.dict_of(doc.pages[0].resources.get("Font"))).?;
        const dict = (try doc.dict_of(listed_fonts.get("F1"))).?;
        const read = try Font.of(&doc, alloc, dict);
        try std.testing.expectEqual(font[2], read.kind.simple.chars[font[1]]);
        const names_mac_roman = std.mem.indexOf(u8, font[0], "RomanEncoding") != null;
        const encoding = try Encoding.of(&doc, dict);
        if (names_mac_roman) try std.testing.expectEqual(Encoding.Base.mac_roman, encoding.base.?);
        try std.testing.expectEqual(@as(u21, ' '), read.kind.simple.chars[' ']);
    }
}

test "a Type 3 font's widths are in its glyph space, a code they don't cover none wide" {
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
    const fifty_hundredths = 0.5 * thousandths;
    try std.testing.expectEqual(@as(f32, fifty_hundredths), glyphs.next().?.metrics.advance);
    try std.testing.expectEqual(@as(f32, 0), glyphs.next().?.metrics.advance);
    const names = (try Encoding.of(&doc, dict)).differences;
    try std.testing.expectEqualStrings("square", names['a'].?);
    try std.testing.expectEqualStrings("eacute", names['b'].?);
    try std.testing.expect(names['c'] == null);
    try std.testing.expectEqual(@as(u21, 0xE9), font.kind.simple.chars['b']);
    const matrix = (try type3_matrix(&doc, dict)).?;
    try std.testing.expectEqual(@as(f32, 0.01), matrix.a);
}

test "a font's name is matched however its words are spelled apart" {
    var bytes: [name_compact_max]u8 = undefined;
    const name = name_compact("ABCDEF+Times New_Roman-Bold,Italic", &bytes);
    try std.testing.expectEqualStrings("TimesNewRomanBold,Italic", name);
    try std.testing.expect(std.mem.startsWith(u8, name, "TimesNewRoman"));
    try std.testing.expect(name_holds("Arial,Semi Bold", &bold_names));
    try std.testing.expect(!name_holds("ABCDEF+Calibri", &bold_names));
    const long: [2 * name_compact_max]u8 = @splat('a');
    try std.testing.expectEqual(name_compact_max, name_compact(&long, &bytes).len);
}

test "a font's matrix is taken when glyphs can be drawn through it, else thousandths" {
    const turned: Matrix = .{ .a = 0, .b = 0.002, .c = -0.002, .d = 0, .e = 5 };
    try std.testing.expectEqual(turned, glyph_space(turned));
    const large: Matrix = .{ .a = 10, .d = 10 };
    try std.testing.expectEqual(large, glyph_space(large));
    const flat: Matrix = .{ .a = 0.001, .b = 0.001, .c = 0.001, .d = 0.001 };
    try std.testing.expectEqual(glyph_space_default, glyph_space(flat));
    const endless: Matrix = .{ .a = 0.001, .d = 0.001, .e = std.math.inf(f32) };
    try std.testing.expectEqual(glyph_space_default, glyph_space(endless));
    const area_past_any_f32: Matrix = .{ .a = 1e30, .d = 1e30 };
    try std.testing.expectEqual(glyph_space_default, glyph_space(area_past_any_f32));
    try std.testing.expectEqual(glyph_space_default, glyph_space(null));
}

test "a composite font's codes are split by its own CMap, each width by its CID" {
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
    try std.testing.expectEqual(@as(f32, 700), first.metrics.advance);
    try std.testing.expectEqual(@as(f32, 710), glyphs.next().?.metrics.advance);
    try std.testing.expect(glyphs.next().?.space);
    try std.testing.expect(glyphs.next() == null);
    const composite = &font.kind.composite;
    const default: f32 = 1000;
    const want = [_]struct { u32, f32 }{
        .{ 2, 200 }, .{ 7, 300 }, .{ 35, 710 }, .{ 4, default }, .{ 99, default },
    };
    for (want) |cid_and_width| {
        const set = composite.metrics(cid_and_width[0]);
        try std.testing.expectEqual(cid_and_width[1], set.advance);
        try std.testing.expectEqual(Writing.horizontal, set.writing);
        try std.testing.expectEqual([2]f32{ 0, 0 }, set.origin);
    }
}

test "a predefined CJK CMap splits codes as Adobe's does, each CID its collection's character" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /Font /Subtype /Type0 /Encoding /90ms-RKSJ-V /DescendantFonts [5 0 R] >>",
        "<< /Type /Font /Subtype /CIDFontType0 /BaseFont /Ryumin-Light " ++
            "/CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 2 >> " ++
            "/W [231 [500]] >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const sjis = try Font.of(&doc, alloc, (try doc.dict_of(.{ .ref = .{ .num = 4, .gen = 0 } })).?);
    try std.testing.expectEqual(Writing.vertical, sjis.writing());
    try std.testing.expectEqual(cjk.Ordering.japan1, sjis.kind.composite.ordering.?);
    const half_width_space: u21 = 0x2002;
    var glyphs = sjis.glyphs(" \x82\xa0");
    const space = glyphs.next().?;
    try std.testing.expectEqual(@as(u32, 231), space.cid);
    try std.testing.expectEqual(half_width_space, space.chars.slice()[0]);
    try std.testing.expect(space.space);
    const hiragana = glyphs.next().?;
    try std.testing.expectEqual(@as(u32, 0x82a0), hiragana.code);
    try std.testing.expectEqual('あ', hiragana.chars.slice()[0]);
    try std.testing.expect(glyphs.next() == null);
}

test "a font of the identity CMap has its descendant's collection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
        "<< /Type /Font /Subtype /Type0 /Encoding /Identity-H /DescendantFonts [4 0 R] >>",
        "<< /Type /Font /Subtype /CIDFontType2 " ++
            "/CIDSystemInfo << /Registry (Adobe) /Ordering (Korea1) /Supplement 2 >> >>",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    const dict = (try doc.dict_of(.{ .ref = .{ .num = 3, .gen = 0 } })).?;
    const korean = try Font.of(&doc, alloc, dict);
    var cid: [2]u8 = undefined;
    std.mem.writeInt(u16, &cid, 1086, .big);
    var glyphs = korean.glyphs(&cid);
    try std.testing.expectEqual('가', glyphs.next().?.chars.slice()[0]);
}

test "a font set down advances by its vertical metrics, its origin moved by their vector" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /Font /Subtype /Type0 /Encoding /Identity-V /DescendantFonts [5 0 R] >>",
        "<< /Type /Font /Subtype /CIDFontType2 /DW 800 /W [1 [600]] " ++
            "/W2 [2 [-900 300 700] 3 4 -500 250 600] >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const font = try Font.of(&doc, alloc, (try doc.dict_of(.{ .ref = .{ .num = 4, .gen = 0 } })).?);
    try std.testing.expectEqual(Writing.vertical, font.writing());
    const composite = &font.kind.composite;
    const no_vertical_given = composite.metrics(1);
    try std.testing.expectEqual(vertical_default[1], no_vertical_given.advance);
    try std.testing.expectEqual([2]f32{ 600 / 2, vertical_default[0] }, no_vertical_given.origin);
    const nothing_given = composite.metrics(9);
    try std.testing.expectEqual([2]f32{ 800 / 2, vertical_default[0] }, nothing_given.origin);
    const by_list = composite.metrics(2);
    try std.testing.expectEqual(@as(f32, -900), by_list.advance);
    try std.testing.expectEqual([2]f32{ 300, 700 }, by_list.origin);
    for ([_]u32{ 3, 4 }) |cid| {
        const by_range = composite.metrics(cid);
        try std.testing.expectEqual(@as(f32, -500), by_range.advance);
        try std.testing.expectEqual([2]f32{ 250, 600 }, by_range.origin);
    }
}

test "a standard font with no widths given takes its own, by character" {
    const helvetica = standard("ABCDEF+Helvetica").?;
    try std.testing.expectEqual(@as(f32, 278), standard_width(helvetica, ' '));
    try std.testing.expectEqual(@as(f32, 722), standard_width(helvetica, 'H'));
    try std.testing.expectEqual(@as(f32, 600), standard_width(standard("Courier").?, 'i'));
    try std.testing.expect(standard("NotAFont") == null);
}

test "a font's kind is found by a descriptor's flags, weight and slant, or by its name" {
    const serif_italic: Described = .{ .name = "Minion", .flags = flag_serif | flag_italic };
    try std.testing.expectEqual(Family.serif, serif_italic.family());
    try std.testing.expectEqual(Style{ .bold = false, .italic = true }, serif_italic.style());
    const heavy: Described = .{ .name = "Gill", .weight = 700, .italic_angle = -12 };
    try std.testing.expectEqual(Family.sans, heavy.family());
    try std.testing.expectEqual(Style{ .bold = true, .italic = true }, heavy.style());
    const fixed: Described = .{ .name = "Letter", .flags = flag_fixed_pitch | flag_force_bold };
    try std.testing.expectEqual(Family.mono, fixed.family());
    try std.testing.expectEqual(Style{ .bold = true, .italic = false }, fixed.style());
    const named_only: Described = .{ .name = "ABCDEF+Arial,Bold" };
    try std.testing.expectEqualStrings("Helvetica-Bold", named_only.standard_like().name);
}

test "a font called fixed-pitch whose widths differ isn't drawn monospaced" {
    const flags = flag_fixed_pitch | flag_force_bold;
    const belied: Described = .{ .name = "Times", .flags = flags, .widths_vary = true };
    try std.testing.expectEqual(Family.serif, belied.family());
}

test "a font giving no widths, or too few, is as wide as its own metrics, not half an em each" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
        "<< /Type /Font /Subtype /TrueType /BaseFont /Tahoma /FirstChar 32 /LastChar 255 >>",
        "<< /Type /Font /Subtype /TrueType /BaseFont /Tahoma /FirstChar 72 /LastChar 105 " ++
            "/Widths [700] /Encoding /WinAnsiEncoding >>",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    const helvetica = standard("Helvetica").?;
    const none_dict = (try doc.dict_of(.{ .ref = .{ .num = 3, .gen = 0 } })).?;
    const none = try Font.of(&doc, alloc, none_dict);
    try std.testing.expectEqual(standard_width(helvetica, 'l'), none.kind.simple.widths['l']);
    try std.testing.expectEqual(standard_width(helvetica, 'W'), none.kind.simple.widths['W']);
    const short_dict = (try doc.dict_of(.{ .ref = .{ .num = 4, .gen = 0 } })).?;
    const short = try Font.of(&doc, alloc, short_dict);
    const widths = short.kind.simple.widths;
    const left_out = 'i';
    const past_last_char = 'j';
    try std.testing.expectEqual(@as(f32, 700), widths['H']);
    try std.testing.expectEqual(standard_width(helvetica, left_out), widths[left_out]);
    try std.testing.expectEqual(@as(f32, missing_width_default), widths[past_last_char]);
}

test "a standard font's non-breaking space and soft hyphen are as wide as its space and hyphen" {
    for (&standard_widths.fonts) |*font| {
        const space = standard_width(font, ' ');
        const hyphen = standard_width(font, '-');
        try std.testing.expectEqual(space, standard_width(font, non_breaking_space));
        try std.testing.expectEqual(hyphen, standard_width(font, soft_hyphen));
    }
    const win_ansi = encodings.win_ansi;
    try std.testing.expectEqual(@as(u21, non_breaking_space), win_ansi[0o240]);
    try std.testing.expectEqual(@as(u21, soft_hyphen), win_ansi[0o255]);
}
