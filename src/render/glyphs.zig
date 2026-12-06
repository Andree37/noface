//! A PDF font's glyphs as outlines (ISO 32000-1, 9.6.6 and 9.7.4): its embedded font
//! program found (TrueType, bare CFF or OpenType), and each code's glyph in it, by the
//! rules a font of each kind follows. A font with no program noface draws (a Type 1, or
//! one not embedded) is drawn in the stand-in face the caller gives, by its characters.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_object = @import("../pdf/object.zig");
const text_font = @import("../pdf/text_font.zig");
const truetype = @import("../gfx/truetype.zig");
const cff = @import("../gfx/cff.zig");
const Vertex = @import("../gfx/outline.zig").Vertex;
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;

/// The most a font program may hold once unpacked.
const program_size_max = 16 << 20;
/// FontDescriptor flag 3: the font's glyphs aren't the standard Latin set (9.8.2).
const flag_symbolic = 1 << 2;

pub const Outlines = union(enum) {
    sfnt: truetype.Info, // TrueType, or OpenType with CFF outlines
    cff: cff.Font, // A bare CFF font
    /// The face the caller gives, for a font with no program noface draws: its glyphs
    /// found by the characters the codes stand for. The caller's, never copied.
    stand_in: truetype.Info,
    none,
};

pub const Program = struct {
    outlines: Outlines,
    /// Font units to an em: a glyph's outline is scaled by its inverse.
    em: f32,
    /// A simple font's glyph for each code.
    by_code: [256]u32 = @splat(0),
    /// A composite font's CID to glyph: null for the identity.
    cid_to_gid: ?[]const u16 = null,
    composite: bool,

    /// The program for font `dict`, whose text `tf` already read; `stand_in` the face
    /// drawn when the font has none noface draws.
    pub fn of(
        doc: *Document,
        work: std.mem.Allocator,
        dict: Dict,
        tf: *const text_font.Font,
        stand_in: ?truetype.Info,
    ) pdf_document.Error!Program {
        const descendant = try descendant_of(doc, dict);
        const holder = descendant orelse dict;
        const descriptor = try doc.dict_of(holder.get("FontDescriptor"));
        const composite = tf.kind == .composite;
        var p: Program = .{ .outlines = .none, .em = 1000, .composite = composite };
        if (descriptor) |d| p.outlines = try embedded(doc, work, d);
        if (p.outlines == .none) {
            const face = stand_in orelse return p;
            p.outlines = .{ .stand_in = face };
        }
        p.em = switch (p.outlines) {
            .sfnt, .stand_in => |*i| @floatFromInt(truetype.units_per_em(i)),
            .cff, .none => 1000,
        };
        const symbolic = if (descriptor) |d| flags(doc, d) & flag_symbolic != 0 else false;
        switch (tf.kind) {
            .composite => p.cid_to_gid = try cid_map(doc, work, holder, p.outlines),
            .simple => |*s| try p.simple_map(work, s, symbolic),
        }
        assert(p.em > 0);
        assert(p.composite == composite);
        return p;
    }

    /// The program with its bytes and maps copied into `alloc`, so it outlasts the
    /// page's memory it was unpacked into, what was read of them moved onto the copy.
    /// A stand-in face is the caller's, never copied.
    pub fn copy(p: *const Program, alloc: std.mem.Allocator) error{OutOfMemory}!Program {
        var kept = p.*;
        if (p.cid_to_gid) |map| kept.cid_to_gid = try alloc.dupe(u16, map);
        switch (p.outlines) {
            .sfnt => |i| kept.outlines = .{
                .sfnt = truetype.moved_to(i, try alloc.dupe(u8, i.data)),
            },
            .cff => |f| kept.outlines = .{
                .cff = cff.moved_to(f, f.cff.data, try alloc.dupe(u8, f.cff.data)),
            },
            .stand_in, .none => {},
        }
        assert(std.meta.activeTag(kept.outlines) == std.meta.activeTag(p.outlines));
        assert(kept.em == p.em);
        return kept;
    }

    /// The glyph for `g`: by a simple font's code, a composite font's CID; 0
    /// (`.notdef`, drawn as nothing) for none.
    pub fn glyph(p: *const Program, g: text_font.Glyph, tf: *const text_font.Font) u32 {
        if (p.outlines == .stand_in) return stand_in_glyph(&p.outlines.stand_in, g.code, tf);
        if (!p.composite) return p.by_code[g.code & 0xff];
        const map = p.cid_to_gid orelse return g.cid;
        return if (g.cid < map.len) map[g.cid] else 0;
    }

    /// Glyph `g`'s outline in font units, allocated from `alloc`.
    pub fn outline(
        p: *const Program,
        alloc: std.mem.Allocator,
        g: u32,
    ) error{OutOfMemory}![]Vertex {
        if (g >= p.glyph_count()) return &.{}; // A glyph the font hasn't: nothing drawn
        assert(p.outlines != .none); // Which has none
        assert(g < cff.glyphs_max);
        return switch (p.outlines) {
            .sfnt, .stand_in => |*i| truetype.glyph_shape(i, alloc, @intCast(g)),
            .cff => |*f| cff_shape(f, alloc, g),
            .none => unreachable, // Of no glyphs, as just checked
        };
    }

    /// How many glyphs the program has: those past them have no outline.
    pub fn glyph_count(p: *const Program) u32 {
        const count = switch (p.outlines) {
            .sfnt, .stand_in => |*i| i.glyph_count,
            .cff => |*f| cff.glyphs_of(f).count,
            .none => 0,
        };
        assert(count <= cff.glyphs_max); // Counted in 16 bits by every kind
        if (p.outlines == .none) assert(count == 0);
        return count;
    }

    /// A simple font's code to glyph (9.6.6.4): a symbolic TrueType font's (3, 0) map,
    /// else its Unicode map by each code's character, else its Mac map; a CFF font's
    /// own encoding, else its glyphs by name.
    fn simple_map(
        p: *Program,
        alloc: std.mem.Allocator,
        tf: *const text_font.Font.Simple,
        symbolic: bool,
    ) error{OutOfMemory}!void {
        assert(!p.composite);
        switch (p.outlines) {
            .sfnt => |*i| for (&p.by_code, 0..) |*g, code| {
                g.* = sfnt_glyph(i, @intCast(code), tf.chars[code], symbolic);
            },
            .cff => |*f| try cff_map(p, alloc, f, tf),
            .stand_in, .none => {}, // Found by character, or none
        }
        assert(p.by_code.len == 256);
    }
};

// Assertions: past its code, it reads the font's own maps, data from outside the code.
fn sfnt_glyph(i: *const truetype.Info, code: u32, char: u21, symbolic: bool) u32 {
    assert(code <= 0xff);
    const symbol_map = truetype.find_map(i, 3, 0);
    const unicode_map = truetype.find_map(i, 3, 1) orelse truetype.find_map(i, 0, 3);
    const mac_map = truetype.find_map(i, 1, 0);
    if (!symbolic and char != 0) {
        if (unicode_map) |m| {
            const g = truetype.glyph_index_in(i, m, char);
            if (g != 0) return g;
        }
    }
    if (symbol_map) |m| {
        const g = truetype.glyph_index_in(i, m, 0xF000 | code);
        if (g != 0) return g;
        const plain = truetype.glyph_index_in(i, m, code);
        if (plain != 0) return plain;
    }
    if (mac_map) |m| return truetype.glyph_index_in(i, m, code);
    return if (code < i.glyph_count) code else 0; // No map: codes are glyphs, as subsets have it
}

/// A bare CFF font's code to glyph: its own encoding when it has one, else each glyph
/// by the character its name stands for.
fn cff_map(
    p: *Program,
    alloc: std.mem.Allocator,
    f: *const cff.Font,
    tf: *const text_font.Font.Simple,
) error{OutOfMemory}!void {
    assert(!p.composite);
    const i = cff.glyphs_of(f);
    if (cff.encoding(f, i)) |own| {
        for (&p.by_code, own) |*g, o| g.* = o;
        return;
    }
    const sids = try cff.charset(alloc, f, i);
    for (sids, 0..) |sid, g| {
        const char = text_font.from_glyph_name(cff.glyph_name(f, sid));
        if (char == 0) continue;
        for (&p.by_code, tf.chars) |*slot, wanted| {
            if (wanted == char and slot.* == 0) slot.* = @intCast(g);
        }
    }
    assert(sids.len == i.count);
}

/// A composite font's CID to glyph: its `/CIDToGIDMap` stream for TrueType, its charset
/// inverted for a CID-keyed CFF font, the identity otherwise.
fn cid_map(
    doc: *Document,
    work: std.mem.Allocator,
    descendant: Dict,
    outlines: Outlines,
) pdf_document.Error!?[]const u16 {
    switch (outlines) {
        .cff => |*f| {
            const i = cff.glyphs_of(f);
            if (!i.cid) return null;
            const cids = try cff.charset(work, f, i);
            const map = try work.alloc(u16, cff.glyphs_max);
            @memset(map, 0);
            assert(cids.len <= map.len);
            for (cids, 0..) |cid, g| map[cid] = @intCast(g);
            return map;
        },
        .sfnt => {
            const m = descendant.get("CIDToGIDMap") orelse return null;
            if (m != .ref) return null; // `/Identity`
            const s = try doc.stream(work, m.ref) orelse return null;
            const bytes = (try doc.decoded(work, s, 2 * cff.glyphs_max)).bytes;
            const map = try work.alloc(u16, bytes.len / 2);
            assert(map.len * 2 <= bytes.len);
            for (map, 0..) |*g, k| g.* = std.mem.readInt(u16, bytes[k * 2 ..][0..2], .big);
            return map;
        },
        .stand_in, .none => return null, // Found by character, or none
    }
}

/// The stand-in face's glyph for the character `code` stands for.
fn stand_in_glyph(i: *const truetype.Info, code: u32, tf: *const text_font.Font) u32 {
    assert(i.data.len > 0);
    assert(i.glyph_count > 0);
    if (i.index_map == 0) return 0;
    const chars = tf.to_unicode.get(code) orelse {
        const char = switch (tf.kind) {
            .simple => |*s| s.chars[code & 0xff],
            .composite => return 0, // Its codes say nothing as text without a map
        };
        if (char == 0) return 0;
        return truetype.glyph_index(i, char);
    };
    if (chars.len == 0) return 0;
    return truetype.glyph_index(i, chars.code_points[0]);
}

/// The font's embedded program: `FontFile2` TrueType, `FontFile3` CFF or OpenType.
/// `FontFile` (Type 1) is drawn later; until then the stand-in face draws it.
// Assertions: it finds the font's program in the file, data from outside the code.
fn embedded(doc: *Document, work: std.mem.Allocator, d: Dict) pdf_document.Error!Outlines {
    if (try program(doc, work, d, "FontFile2")) |bytes| {
        if (truetype.init_embedded(bytes)) |i| return .{ .sfnt = i };
    }
    if (try program(doc, work, d, "FontFile3")) |bytes| {
        if (truetype.init_embedded(bytes)) |i| return .{ .sfnt = i }; // OpenType
        if (cff.init(bytes, 0)) |f| return .{ .cff = f };
    }
    return .none;
}

// Assertions: it reads a stream of the file, data from outside the code.
fn program(
    doc: *Document,
    work: std.mem.Allocator,
    d: Dict,
    key: []const u8,
) pdf_document.Error!?[]const u8 {
    const ref = d.get(key) orelse return null;
    if (ref != .ref) return null;
    const s = try doc.stream(work, ref.ref) orelse return null;
    const decoded = doc.decoded(work, s, program_size_max) catch return null;
    if (decoded.undecoded != null) return null;
    return decoded.bytes;
}

fn descendant_of(doc: *Document, dict: Dict) pdf_document.Error!?Dict {
    const kids = try doc.deref(dict.get("DescendantFonts") orelse return null);
    if (kids != .array or kids.array.len == 0) return null;
    return doc.dict_of(kids.array[0]);
}

fn flags(doc: *Document, d: Dict) u32 {
    const v = (doc.deref(d.get("Flags") orelse return 0) catch return 0).number() orelse return 0;
    if (!(v >= 0 and v <= std.math.maxInt(u32))) return 0;
    return @intFromFloat(v);
}

/// A CFF glyph's outline, counted then drawn, as gfx/truetype.zig reads one.
fn cff_shape(
    f: *const cff.Font,
    alloc: std.mem.Allocator,
    g: u32,
) error{OutOfMemory}![]Vertex {
    var counting: cff.Context = .{ .out = .{ .bounds = null } };
    if (!cff.run(f, g, &counting)) return &.{};
    const vertices = try alloc.alloc(Vertex, counting.vertex_count);
    var drawing: cff.Context = .{ .out = .{ .vertices = vertices } };
    if (!cff.run(f, g, &drawing)) return &.{};
    assert(drawing.vertex_count <= vertices.len);
    assert(drawing.vertex_count == counting.vertex_count);
    return vertices;
}
