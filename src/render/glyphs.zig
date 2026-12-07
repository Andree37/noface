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
const cff_strings = @import("../gfx/cff_strings.zig");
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

    /// The program for font `dict`, whose text `read_font` already read; `stand_in` the face
    /// drawn when the font has none noface draws.
    pub fn of(
        doc: *Document,
        work: std.mem.Allocator,
        dict: Dict,
        read_font: *const text_font.Font,
        stand_in: ?truetype.Info,
    ) pdf_document.Error!Program {
        const descendant = try descendant_of(doc, dict);
        const holder = descendant orelse dict;
        const descriptor = try doc.dict_of(holder.get("FontDescriptor"));
        const composite = read_font.kind == .composite;
        var font_program: Program = .{ .outlines = .none, .em = 1000, .composite = composite };
        if (descriptor) |font_descriptor| {
            font_program.outlines = try embedded(doc, work, font_descriptor);
        }
        if (font_program.outlines == .none) {
            const face = stand_in orelse return font_program;
            font_program.outlines = .{ .stand_in = face };
        }
        font_program.em = switch (font_program.outlines) {
            .sfnt, .stand_in => |*info| @floatFromInt(truetype.units_per_em(info)),
            .cff => |*font| cff.units_per_em(font),
            .none => 1000,
        };
        const symbolic = if (descriptor) |font_descriptor|
            flags(doc, font_descriptor) & flag_symbolic != 0
        else
            false;
        switch (read_font.kind) {
            .composite => {
                font_program.cid_to_gid = try cid_map(doc, work, holder, font_program.outlines);
            },
            .simple => |*simple| {
                const encoding = try text_font.Encoding.of(doc, dict);
                try font_program.simple_map(work, simple, &encoding, symbolic);
            },
        }
        assert(font_program.em > 0);
        assert(font_program.composite == composite);
        return font_program;
    }

    /// The program with its bytes and maps copied into `alloc`, so it outlasts the
    /// page's memory it was unpacked into, what was read of them moved onto the copy.
    /// A stand-in face is the caller's, never copied.
    pub fn copy(font_program: *const Program, alloc: std.mem.Allocator) error{OutOfMemory}!Program {
        var kept = font_program.*;
        if (font_program.cid_to_gid) |map| kept.cid_to_gid = try alloc.dupe(u16, map);
        switch (font_program.outlines) {
            .sfnt => |info| kept.outlines = .{
                .sfnt = truetype.moved_to(info, try alloc.dupe(u8, info.data)),
            },
            .cff => |font| kept.outlines = .{
                .cff = cff.moved_to(font, font.cff.data, try alloc.dupe(u8, font.cff.data)),
            },
            .stand_in, .none => {},
        }
        assert(std.meta.activeTag(kept.outlines) == std.meta.activeTag(font_program.outlines));
        assert(kept.em == font_program.em);
        return kept;
    }

    /// The glyph for `text_glyph`: by a simple font's code, a composite font's CID; 0
    /// (`.notdef`, drawn as nothing) for none.
    // Assertions: a lookup in the maps `of` made; `outline` bounds the glyph it gives.
    pub fn glyph(
        font_program: *const Program,
        text_glyph: text_font.Glyph,
        read_font: *const text_font.Font,
    ) u32 {
        if (font_program.outlines == .stand_in) {
            return stand_in_glyph(&font_program.outlines.stand_in, text_glyph.code, read_font);
        }
        if (!font_program.composite) return font_program.by_code[text_glyph.code & 0xff];
        const map = font_program.cid_to_gid orelse return text_glyph.cid;
        return if (text_glyph.cid < map.len) map[text_glyph.cid] else 0;
    }

    /// Glyph `glyph_index`'s outline in font units, allocated from `alloc`.
    pub fn outline(
        font_program: *const Program,
        alloc: std.mem.Allocator,
        glyph_index: u32,
        vertices_max: u32,
    ) error{OutOfMemory}![]Vertex {
        // A glyph the font hasn't: nothing drawn
        if (glyph_index >= font_program.glyph_count()) return &.{};
        assert(font_program.outlines != .none); // Which has none
        assert(glyph_index < cff.glyphs_max);
        return switch (font_program.outlines) {
            .sfnt, .stand_in => |*info| truetype.glyph_shape(
                info,
                alloc,
                @intCast(glyph_index),
                vertices_max,
            ),
            .cff => |*font| cff_shape(font, alloc, glyph_index, vertices_max),
            .none => unreachable, // Of no glyphs, as just checked
        };
    }

    /// How many glyphs the program has: those past them have no outline.
    pub fn glyph_count(font_program: *const Program) u32 {
        const count = switch (font_program.outlines) {
            .sfnt, .stand_in => |*info| info.glyph_count,
            .cff => |*font| cff.glyphs_of(font).count,
            .none => 0,
        };
        assert(count <= cff.glyphs_max); // Counted in 16 bits by every kind
        if (font_program.outlines == .none) assert(count == 0);
        return count;
    }

    /// A simple font's code to glyph (9.6.6.4): a symbolic TrueType font's (3, 0) map,
    /// else its Unicode map by each code's character, else its Mac map; a CFF font's
    /// own encoding, else its glyphs by name.
    fn simple_map(
        font_program: *Program,
        alloc: std.mem.Allocator,
        simple: *const text_font.Font.Simple,
        encoding: *const text_font.Encoding,
        symbolic: bool,
    ) error{OutOfMemory}!void {
        assert(!font_program.composite);
        switch (font_program.outlines) {
            .sfnt => |*info| for (&font_program.by_code, 0..) |*glyph_slot, code| {
                glyph_slot.* = sfnt_glyph(info, @intCast(code), simple.chars[code], symbolic);
            },
            .cff => |*font| try cff_map(font_program, alloc, font, encoding, symbolic),
            .stand_in, .none => {}, // Found by character, or none
        }
        assert(font_program.by_code.len == 256);
    }
};

// Assertions: past its code, it reads the font's own maps, data from outside the code.
fn sfnt_glyph(info: *const truetype.Info, code: u32, char: u21, symbolic: bool) u32 {
    assert(code <= 0xff);
    const symbol_map = truetype.find_map(info, 3, 0);
    const unicode_map = truetype.find_map(info, 3, 1) orelse truetype.find_map(info, 0, 3);
    const mac_map = truetype.find_map(info, 1, 0);
    if (!symbolic and char != 0) {
        if (unicode_map) |map| {
            const found_glyph = truetype.glyph_index_in(info, map, char);
            if (found_glyph != 0) return found_glyph;
        }
    }
    if (symbol_map) |map| {
        const found_glyph = truetype.glyph_index_in(info, map, 0xF000 | code);
        if (found_glyph != 0) return found_glyph;
        const plain = truetype.glyph_index_in(info, map, code);
        if (plain != 0) return plain;
    }
    if (mac_map) |map| return truetype.glyph_index_in(info, map, code);
    return if (code < info.glyph_count) code else 0; // No map: codes are glyphs, as subsets have it
}

/// A bare CFF font's code to glyph (9.6.6.2): its base encoding's glyph names, each
/// found in its charset, then the names its `/Differences` give over them. The base is
/// the one the font's dictionary names; else, for a symbolic font, the program's own
/// encoding, and Standard for a nonsymbolic one, whose glyphs are the standard Latin
/// set (9.8.2) that encoding names.
fn cff_map(
    font_program: *Program,
    alloc: std.mem.Allocator,
    font: *const cff.Font,
    encoding: *const text_font.Encoding,
    symbolic: bool,
) error{OutOfMemory}!void {
    assert(!font_program.composite);
    const glyph_set = cff.glyphs_of(font);
    const sids = try cff.charset(alloc, font, glyph_set);
    const names = try CffNames.of(alloc, font, sids);
    const by_code = &font_program.by_code;
    if (encoding.base) |named| {
        // Standard's names are CFF's standard strings; the others' known by character
        for (by_code, encoding.base_chars(), cff.standard_encoding) |*slot, char, sid| {
            slot.* = switch (named) {
                .standard => names.named(cff_strings.names[sid]),
                .win_ansi, .mac_roman => names.of_char(char),
            };
        }
    } else if (!symbolic) {
        for (by_code, cff.standard_encoding) |*slot, sid| {
            slot.* = names.named(cff_strings.names[sid]);
        }
    } else if (cff.encoding(font, glyph_set)) |own| {
        for (by_code, own) |*slot, own_glyph| slot.* = own_glyph;
    } else if (cff.predefined_encoding(glyph_set)) |predefined| {
        for (by_code, predefined) |*slot, sid| slot.* = names.named(cff_strings.names[sid]);
    } // Else its own, past its end: a damaged font's codes have no glyphs
    for (by_code, encoding.differences) |*slot, difference| {
        if (difference) |name| slot.* = names.named(name);
    }
    assert(sids.len == glyph_set.count);
    assert(by_code.len == 256);
}

/// A bare CFF font's glyphs by name, and by the character each name stands for (the
/// Adobe Glyph List's): the first glyph of each.
const CffNames = struct {
    by_name: std.StringHashMapUnmanaged(u16) = .empty,
    by_char: std.AutoHashMapUnmanaged(u21, u16) = .empty,

    fn of(alloc: std.mem.Allocator, font: *const cff.Font, sids: []const u16) !CffNames {
        assert(sids.len <= cff.glyphs_max);
        var names: CffNames = .{};
        const count: u32 = @intCast(sids.len);
        try names.by_name.ensureTotalCapacity(alloc, count);
        try names.by_char.ensureTotalCapacity(alloc, count);
        // Glyph 0 is `.notdef`, never a code's, as is a glyph the charset doesn't name
        for (sids[@min(1, sids.len)..], 1..) |sid, glyph| {
            if (sid == 0) continue;
            const name = cff.glyph_name(font, sid);
            const at_name = names.by_name.getOrPutAssumeCapacity(name);
            if (!at_name.found_existing) at_name.value_ptr.* = @intCast(glyph);
            const char = text_font.from_glyph_name(name);
            if (char == 0) continue;
            const at_char = names.by_char.getOrPutAssumeCapacity(char);
            if (!at_char.found_existing) at_char.value_ptr.* = @intCast(glyph);
        }
        assert(names.by_name.count() <= count);
        assert(names.by_char.count() <= names.by_name.count());
        return names;
    }

    /// The glyph named `name`, else the first whose name stands for the same character;
    /// 0 for none.
    fn named(names: *const CffNames, name: []const u8) u32 {
        if (names.by_name.get(name)) |glyph| return glyph;
        return names.of_char(text_font.from_glyph_name(name)); // `.notdef`'s is none
    }

    /// The first glyph whose name stands for `char`; 0 for none.
    fn of_char(names: *const CffNames, char: u21) u32 {
        if (char == 0) return 0;
        return names.by_char.get(char) orelse 0;
    }
};

/// A composite font's CID to glyph: its `/CIDToGIDMap` stream for TrueType, its charset
/// inverted for a CID-keyed CFF font, the identity otherwise.
fn cid_map(
    doc: *Document,
    work: std.mem.Allocator,
    descendant: Dict,
    outlines: Outlines,
) pdf_document.Error!?[]const u16 {
    switch (outlines) {
        .cff => |*font| {
            const glyph_set = cff.glyphs_of(font);
            if (!glyph_set.cid) return null;
            const cids = try cff.charset(work, font, glyph_set);
            const map = try work.alloc(u16, cff.glyphs_max);
            @memset(map, 0);
            assert(cids.len <= map.len);
            for (cids, 0..) |cid, glyph_index| map[cid] = @intCast(glyph_index);
            return map;
        },
        .sfnt => {
            const map_object = descendant.get("CIDToGIDMap") orelse return null;
            if (map_object != .ref) return null; // `/Identity`
            const map_stream = try doc.stream(work, map_object.ref) orelse return null;
            const map_decoded = doc.decoded(work, map_stream, 2 * cff.glyphs_max) catch |err| {
                try pdf_document.pass_over(err);
                return null; // Damaged: no map, as with none given
            };
            const bytes = map_decoded.bytes;
            const map = try work.alloc(u16, bytes.len / 2);
            assert(map.len * 2 <= bytes.len);
            for (map, 0..) |*glyph_slot, k| {
                glyph_slot.* = std.mem.readInt(u16, bytes[k * 2 ..][0..2], .big);
            }
            return map;
        },
        .stand_in, .none => return null, // Found by character, or none
    }
}

/// The stand-in face's glyph for the character `code` stands for.
fn stand_in_glyph(info: *const truetype.Info, code: u32, read_font: *const text_font.Font) u32 {
    assert(info.data.len > 0);
    assert(info.glyph_count > 0);
    if (info.index_map == 0) return 0;
    const chars = read_font.to_unicode.get(code) orelse {
        const char = switch (read_font.kind) {
            .simple => |*simple| simple.chars[code & 0xff],
            .composite => return 0, // Its codes say nothing as text without a map
        };
        if (char == 0) return 0;
        return truetype.glyph_index(info, char);
    };
    if (chars.len == 0) return 0;
    return truetype.glyph_index(info, chars.code_points[0]);
}

/// The font's embedded program: `FontFile2` TrueType, `FontFile3` CFF or OpenType.
/// `FontFile` (Type 1) is drawn later; until then the stand-in face draws it.
// Assertions: it finds the font's program in the file, data from outside the code.
fn embedded(doc: *Document, work: std.mem.Allocator, descriptor: Dict) pdf_document.Error!Outlines {
    if (try program(doc, work, descriptor, "FontFile2")) |bytes| {
        if (truetype.init_embedded(bytes)) |info| return .{ .sfnt = info };
    }
    if (try program(doc, work, descriptor, "FontFile3")) |bytes| {
        if (truetype.init_embedded(bytes)) |info| return .{ .sfnt = info }; // OpenType
        if (cff.init(bytes, 0)) |font| return .{ .cff = font };
    }
    return .none;
}

// Assertions: it reads a stream of the file, data from outside the code.
fn program(
    doc: *Document,
    work: std.mem.Allocator,
    descriptor: Dict,
    key: []const u8,
) pdf_document.Error!?[]const u8 {
    const ref = descriptor.get(key) orelse return null;
    if (ref != .ref) return null;
    const font_stream = try doc.stream(work, ref.ref) orelse return null;
    const decoded = doc.decoded(work, font_stream, program_size_max) catch return null;
    if (decoded.undecoded != null) return null;
    return decoded.bytes;
}

fn descendant_of(doc: *Document, dict: Dict) pdf_document.Error!?Dict {
    const kids = try doc.deref(dict.get("DescendantFonts") orelse return null);
    if (kids != .array or kids.array.len == 0) return null;
    return doc.dict_of(kids.array[0]);
}

fn flags(doc: *Document, descriptor: Dict) u32 {
    const flags_object = descriptor.get("Flags") orelse return 0;
    const value = (doc.deref(flags_object) catch return 0).number() orelse return 0;
    if (!(value >= 0 and value <= std.math.maxInt(u32))) return 0;
    return @intFromFloat(value);
}

/// A CFF glyph's outline, counted then drawn, as gfx/truetype.zig reads one.
fn cff_shape(
    font: *const cff.Font,
    alloc: std.mem.Allocator,
    glyph_index: u32,
    vertices_max: u32,
) error{OutOfMemory}![]Vertex {
    var counting: cff.Context = .{ .out = .{ .bounds = null } };
    if (!cff.run(font, glyph_index, &counting)) return &.{};
    if (counting.vertex_count > vertices_max) return &.{}; // Refused before it's read
    const vertices = try alloc.alloc(Vertex, counting.vertex_count);
    var drawing: cff.Context = .{ .out = .{ .vertices = vertices } };
    if (!cff.run(font, glyph_index, &drawing)) return &.{};
    assert(drawing.vertex_count <= vertices.len);
    assert(drawing.vertex_count == counting.vertex_count);
    return vertices;
}
