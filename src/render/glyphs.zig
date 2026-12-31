//! A PDF font's glyphs (ISO 32000-1, 9.6.6 and 9.7.4): its embedded font program, or a face
//! standing in for it (stand_in.zig), and each code's glyph in it, by the rules a font of
//! each kind follows. A Type 3 font's glyphs are content streams (9.6.5), which the page's
//! walk runs (pdf/walk.zig).
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_object = @import("../pdf/object.zig");
const lexer = @import("../pdf/lexer.zig");
const test_files = @import("../pdf/test_files.zig");
const text_font = @import("../pdf/text_font.zig");
const walk = @import("../pdf/walk.zig");
const truetype = @import("../gfx/truetype.zig");
const cff = @import("../gfx/cff.zig");
const cff_strings = @import("../gfx/cff_strings.zig");
const type1 = @import("../gfx/type1.zig");
const mac_glyph_names = @import("../gfx/mac_glyph_names.zig");
const encodings = @import("../pdf/encodings.zig");
const cjk_tables = @import("../pdf/cjk_tables.zig");
const stand_in_faces = @import("stand_in.zig");
const Vertex = @import("../gfx/outline.zig").Vertex;
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;
const Matrix = @import("../pdf/matrix.zig").Matrix;

/// The most a font program may hold once unpacked.
const program_size_max = 16 << 20;
/// FontDescriptor flag 3: the font's glyphs aren't the standard Latin set (9.8.2).
const flag_symbolic = 1 << 2;

const Outlines = union(enum) {
    /// TrueType, or OpenType with CFF outlines.
    sfnt: truetype.Info,
    /// A bare CFF font.
    cff: cff.Font,
    type1: type1.Font,
    /// The stand-in face chosen for a font with no program noface draws: its glyphs
    /// found by the characters the codes stand for. noface's own, never copied.
    stand_in: truetype.Info,
    /// A Type 3 font's glyph descriptions, run by the walk rather than traced.
    procs: Procs,
    none,
};

/// A Type 3 font's glyphs (9.6.5): its `/CharProcs`, its glyph space and its own resources,
/// all the document's own. A glyph is one past the place of its entry, 0 being none.
pub const Procs = struct {
    char_procs: Dict,
    matrix: Matrix,
    resources: ?Dict,

    /// Glyph `glyph`'s description, for the walk to run; null for an entry that names
    /// no stream.
    pub fn description(procs: *const Procs, glyph: u32) ?walk.GlyphDescription {
        assert(glyph > 0);
        assert(glyph <= procs.char_procs.entries.len);
        const given = procs.char_procs.entries[glyph - 1].value;
        if (given != .ref) return null;
        return .{ .ref = given.ref, .matrix = procs.matrix, .resources = procs.resources };
    }
};

pub const Program = struct {
    outlines: Outlines,
    /// A simple font's glyph for each code.
    by_code: [256]u32 = @splat(0),
    /// A composite font's CID to glyph: null for the identity.
    cid_to_gid: ?[]const u16 = null,
    composite: bool,
    /// A composite font's CIDs are, through its `/CIDToGIDMap`, glyph numbers of a
    /// TrueType program in the standard Macintosh order (`cids_are_glyphs`).
    cids_are_glyphs: bool = false,
    /// A stand-in face's glyphs in the forms of the region a font of CJK text writes
    /// (truetype.zig `Localized`): none for any other.
    localized: truetype.Localized = .none,
    /// The space glyphs are drawn from to text space (`glyph_matrix`), worked out once as the
    /// program is read.
    matrix: Matrix = text_font.glyph_space_default,
    /// A CID-keyed CFF font's matrix for each font dictionary its FDSelect can pick
    /// (`cff_matrices`), worked out once as the program is read: null for any other font.
    font_dict_matrices: ?[]const Matrix = null,

    /// The program for font `dict`, whose text `read_font` already read; for one with
    /// none noface draws, a face of those `stand_in` gives, else none.
    pub fn of(
        doc: *Document,
        work: std.mem.Allocator,
        dict: Dict,
        read_font: *const text_font.Font,
        stand_in: ?*const stand_in_faces.Faces,
    ) pdf_document.Error!Program {
        const descendant = try text_font.descendant_of(doc, dict);
        const holder = descendant orelse dict;
        const descriptor = try doc.dict_of(holder.get("FontDescriptor"));
        const composite = read_font.kind == .composite;
        var font_program: Program = .{ .outlines = .none, .composite = composite };
        if (try procs_of(doc, dict)) |procs| {
            font_program.outlines = .{ .procs = procs };
        } else if (descriptor) |font_descriptor| {
            font_program.outlines = try embedded(doc, work, font_descriptor);
        }
        if (font_program.outlines == .none) {
            const available = stand_in orelse return font_program;
            const described = try described_by(doc, holder, descriptor, read_font);
            const chosen = stand_in_faces.choose(&described, available);
            font_program.outlines = .{ .stand_in = chosen.* };
            if (described.cjk_text()) |text| {
                const language = stand_in_faces.language(text);
                font_program.localized = truetype.localized_of(chosen, language);
            }
        }
        const symbolic = if (descriptor) |font_descriptor|
            try text_font.flags_of(doc, font_descriptor) & flag_symbolic != 0
        else
            false;
        switch (read_font.kind) {
            .composite => {
                font_program.cid_to_gid = try cid_map(doc, work, holder, font_program.outlines);
                font_program.cids_are_glyphs = try cids_are_glyphs(doc, holder);
            },
            .simple => {
                const encoding = try text_font.Encoding.of(doc, dict);
                try font_program.simple_map(work, read_font, &encoding, symbolic);
            },
        }
        assert(font_program.composite == composite);
        if (font_program.outlines == .none) assert(stand_in == null);
        font_program.matrix = font_program.program_matrix();
        font_program.font_dict_matrices = switch (font_program.outlines) {
            .cff => |*font| if (cff.cid_keyed(font))
                try cff_matrices(work, font, font_program.matrix)
            else
                null,
            .sfnt, .stand_in, .type1, .procs, .none => null,
        };
        return font_program;
    }

    /// The program with its bytes and maps copied into `alloc`, what was read of them moved
    /// onto the copy. A stand-in face is the caller's, never copied.
    pub fn copy(font_program: *const Program, alloc: std.mem.Allocator) error{OutOfMemory}!Program {
        var kept = font_program.*;
        if (font_program.cid_to_gid) |map| kept.cid_to_gid = try alloc.dupe(u16, map);
        if (font_program.font_dict_matrices) |matrices| {
            kept.font_dict_matrices = try alloc.dupe(Matrix, matrices);
        }
        switch (font_program.outlines) {
            .sfnt => |info| kept.outlines = .{
                .sfnt = truetype.moved_to(info, try alloc.dupe(u8, info.data)),
            },
            .cff => |font| kept.outlines = .{
                .cff = cff.moved_to(font, font.cff.data, try alloc.dupe(u8, font.cff.data)),
            },
            .type1 => |*font| kept.outlines = .{ .type1 = try type1.copied(font, alloc) },
            .stand_in, .procs, .none => {},
        }
        assert(std.meta.activeTag(kept.outlines) == std.meta.activeTag(font_program.outlines));
        assert(kept.composite == font_program.composite);
        return kept;
    }

    /// Glyph `glyph_index`'s space to text space: a FontMatrix (Adobe Type 1 Font Format, 5.3;
    /// 5176, 9 and 18) or an em's units, thousandths for a program giving neither (9.2.4).
    pub fn glyph_matrix(font_program: *const Program, glyph_index: u32) Matrix {
        const top = font_program.matrix;
        const matrix = if (font_program.font_dict_matrices) |matrices|
            cff_glyph_matrix(&font_program.outlines.cff, matrices, glyph_index, top)
        else
            top;
        assert(matrix.scale() > 0);
        assert(std.math.isFinite(matrix.scale()));
        return matrix;
    }

    /// The program's own space to text space, that of all its glyphs but a CID-keyed CFF
    /// font's: its em, or its FontMatrix.
    fn program_matrix(font_program: *const Program) Matrix {
        const matrix = switch (font_program.outlines) {
            .sfnt, .stand_in => |*info| em_matrix(truetype.units_per_em(info)),
            .cff => |*font| text_font.glyph_space(matrix_of(cff.top_matrix(font))),
            .type1 => |*font| text_font.glyph_space(matrix_of(font.matrix)),
            .procs, .none => text_font.glyph_space_default,
        };
        assert(matrix.scale() > 0);
        assert(std.math.isFinite(matrix.scale()));
        return matrix;
    }

    /// The glyph drawn for `text_glyph`, by a simple font's code or a composite font's CID: a
    /// font's own `.notdef`, 0, for one it hasn't (9.6.6.4, 9.7.6.3), and null for none.
    pub fn glyph(
        font_program: *const Program,
        text_glyph: text_font.Glyph,
        read_font: *const text_font.Font,
    ) ?u32 {
        const found = font_program.glyph_mapped(text_glyph, read_font);
        return switch (font_program.outlines) {
            .sfnt, .cff, .type1 => found,
            .stand_in, .procs, .none => if (found == 0) null else found,
        };
    }

    /// The glyph the font's maps give `text_glyph`, 0 for none.
    fn glyph_mapped(
        font_program: *const Program,
        text_glyph: text_font.Glyph,
        read_font: *const text_font.Font,
    ) u32 {
        if (!font_program.composite) return font_program.by_code[text_glyph.code & 0xff];
        if (font_program.outlines == .stand_in) {
            const char = stand_in_cid_char(font_program, text_glyph, read_font);
            if (char == 0) return 0;
            return font_program.stand_in_glyph(char);
        }
        const map = font_program.cid_to_gid orelse return text_glyph.cid;
        return if (text_glyph.cid < map.len) map[text_glyph.cid] else 0;
    }

    /// Character `char`'s glyph in the stand-in face, in the form of its font's
    /// region (`localized`); 0 for one the face hasn't.
    fn stand_in_glyph(font_program: *const Program, char: u21) u32 {
        assert(font_program.outlines == .stand_in);
        assert(char != 0);
        const face = &font_program.outlines.stand_in;
        const found = truetype.glyph_index(face, char);
        return truetype.localized_glyph(face, &font_program.localized, found);
    }

    /// Glyph `glyph_index`'s outline in font units, allocated from `alloc`.
    pub fn outline(
        font_program: *const Program,
        alloc: std.mem.Allocator,
        glyph_index: u32,
        vertices_max: u32,
    ) error{OutOfMemory}![]Vertex {
        if (glyph_index >= font_program.glyph_count()) return &.{};
        assert(font_program.outlines != .none);
        assert(glyph_index < cff.glyphs_max);
        return switch (font_program.outlines) {
            .sfnt, .stand_in => |*info| truetype.glyph_shape(
                info,
                alloc,
                @intCast(glyph_index),
                vertices_max,
            ),
            .cff => |*font| charstring_shape(
                cff.Font,
                cff.run,
                font,
                alloc,
                glyph_index,
                vertices_max,
            ),
            .type1 => |*font| charstring_shape(
                type1.Font,
                type1.run,
                font,
                alloc,
                glyph_index,
                vertices_max,
            ),
            .procs, .none => unreachable,
        };
    }

    /// How many glyphs the program has: those past them have no outline.
    pub fn glyph_count(font_program: *const Program) u32 {
        const count = switch (font_program.outlines) {
            .sfnt, .stand_in => |*info| info.glyph_count,
            .cff => |*font| cff.glyphs_of(font).count,
            .type1 => |*font| type1.glyph_count(font),
            .procs => |*procs| @min(procs.char_procs.entries.len + 1, cff.glyphs_max),
            .none => 0,
        };
        assert(count <= cff.glyphs_max);
        if (font_program.outlines == .none) assert(count == 0);
        return count;
    }

    /// Gives each of a simple font's codes its glyph: by a TrueType font's maps, the names of
    /// a CFF, Type 1 or Type 3 font's glyphs, or the character a stand-in face draws for it.
    fn simple_map(
        font_program: *Program,
        alloc: std.mem.Allocator,
        read_font: *const text_font.Font,
        encoding: *const text_font.Encoding,
        symbolic: bool,
    ) error{OutOfMemory}!void {
        assert(!font_program.composite);
        assert(read_font.kind == .simple);
        switch (font_program.outlines) {
            .sfnt => |*info| {
                const maps = try SfntMaps.of(alloc, info);
                for (&font_program.by_code, 0..) |*slot, code| {
                    const wanted = Wanted.of(read_font, encoding, symbolic, @intCast(code));
                    slot.* = maps.glyph(&wanted);
                }
            },
            .cff => |*font| try cff_map(font_program, alloc, font, encoding, symbolic),
            .type1 => |*font| try type1_map(font_program, alloc, font, encoding),
            .stand_in => for (&font_program.by_code, 0..) |*slot, code| {
                const wanted = Wanted.of(read_font, encoding, symbolic, @intCast(code));
                const char = wanted.char_drawn(read_font.kind.simple.chars[code]);
                slot.* = if (char == 0) 0 else font_program.stand_in_glyph(char);
            },
            .procs => |*procs| {
                for (&font_program.by_code, encoding.differences) |*slot, name| {
                    slot.* = if (name) |named| procs_glyph(procs, named) else 0;
                }
            },
            .none => {},
        }
        assert(font_program.by_code.len == 256);
    }
};

/// A TrueType font's glyph space: `units` to an em.
fn em_matrix(units: u16) Matrix {
    assert(units > 0);
    const em = 1 / @as(f32, @floatFromInt(units));
    assert(em <= 1);
    return .{ .a = em, .d = em };
}

/// A CID-keyed CFF font's matrix for each font dictionary its FDSelect can pick (5176, 9 and
/// 18): the dictionary's own, through the top dictionary's given one, or `top`.
fn cff_matrices(
    alloc: std.mem.Allocator,
    font: *const cff.Font,
    top: Matrix,
) error{OutOfMemory}![]const Matrix {
    assert(cff.cid_keyed(font));
    assert(top.scale() > 0);
    const top_given = matrix_of(cff.top_matrix(font));
    const matrices = try alloc.alloc(Matrix, cff.font_dicts_count(font));
    for (matrices, 0..) |*matrix, index| {
        const own = matrix_of(cff.font_dict_matrix(font, @intCast(index)));
        matrix.* = if (own) |own_given|
            text_font.glyph_space(if (top_given) |given| own_given.then(given) else own_given)
        else
            top;
    }
    assert(matrices.len <= cff.font_dicts_max);
    return matrices;
}

/// The matrix of glyph `glyph` of CID-keyed CFF font `font`: its font dictionary's, among
/// `matrices` (`cff_matrices`), or `top` where the font gives it none.
fn cff_glyph_matrix(
    font: *const cff.Font,
    matrices: []const Matrix,
    glyph: u32,
    top: Matrix,
) Matrix {
    assert(cff.cid_keyed(font));
    assert(matrices.len <= cff.font_dicts_max);
    const index = cff.font_dict_index(font, glyph) orelse return top;
    return if (index < matrices.len) matrices[index] else top;
}

/// A font program's numbers [a b c d e f] as a matrix; null for none.
fn matrix_of(numbers: ?[6]f32) ?Matrix {
    const given = numbers orelse return null;
    return .{
        .a = given[0],
        .b = given[1],
        .c = given[2],
        .d = given[3],
        .e = given[4],
        .f = given[5],
    };
}

/// The character a composite font's CID is drawn as in the stand-in face: the one its CJK
/// collection names (9.7.3), its `ToUnicode` one, or its glyph's (`cids_are_glyphs`); 0 for none.
fn stand_in_cid_char(
    font_program: *const Program,
    text_glyph: text_font.Glyph,
    read_font: *const text_font.Font,
) u21 {
    assert(font_program.composite);
    assert(font_program.outlines == .stand_in);
    if (read_font.kind.composite.ordering) |ordering| {
        const named = cjk_tables.char(ordering, text_glyph.cid);
        if (named != 0) return named;
    }
    const text = text_char(read_font, text_glyph.code);
    if (text != 0) return text;
    if (!font_program.cids_are_glyphs) return 0;
    var glyph_number = text_glyph.cid;
    if (font_program.cid_to_gid) |map| {
        glyph_number = if (glyph_number < map.len) map[glyph_number] else 0;
    }
    if (glyph_number >= mac_glyph_names.names.len) return 0;
    return text_font.from_glyph_name(mac_glyph_names.names[glyph_number]);
}

/// Type 3 font `dict`'s glyphs, null for a font of any other kind, or one with no
/// `/CharProcs` to draw (9.6.5, table 112).
fn procs_of(doc: *Document, dict: Dict) error{OutOfMemory}!?Procs {
    assert(doc.is_open());
    const matrix = try text_font.type3_matrix(doc, dict) orelse return null;
    assert(matrix.inverted() != null);
    const char_procs = try doc.dict_of(dict.get("CharProcs")) orelse return null;
    return .{
        .char_procs = char_procs,
        .matrix = matrix,
        .resources = try doc.dict_of(dict.get("Resources")),
    };
}

/// The glyph `name` names in `procs`: one past the place of its entry in
/// `/CharProcs`, 0 for none.
fn procs_glyph(procs: *const Procs, name: []const u8) u32 {
    const entries = procs.char_procs.entries;
    const count = @min(entries.len, cff.glyphs_max - 1);
    assert(count < cff.glyphs_max);
    assert(count <= entries.len);
    for (entries[0..count], 1..) |entry, glyph| {
        if (std.mem.eql(u8, entry.key, name)) return @intCast(glyph);
    }
    return 0;
}

/// Whether composite font `descendant`'s CIDs number the glyphs of a TrueType program (9.7.4.2)
/// in the standard Macintosh order: a `CIDFontType2` of no CJK collection, of a family known to.
fn cids_are_glyphs(doc: *Document, descendant: Dict) pdf_document.Error!bool {
    assert(doc.is_open());
    const subtype = try doc.deref(descendant.get("Subtype") orelse .null);
    if (!std.mem.eql(u8, subtype.as_name() orelse "", "CIDFontType2")) return false;
    const ordering = try text_font.ordering_of(doc, descendant) orelse return false;
    if (!std.mem.eql(u8, ordering, "Identity")) return false;
    const base_font = try doc.deref(descendant.get("BaseFont") orelse .null);
    var compact_bytes: [text_font.name_compact_max]u8 = undefined;
    const name = text_font.name_compact(base_font.as_name() orelse "", &compact_bytes);
    assert(name.len <= compact_bytes.len);
    for (mac_ordered_families) |family| {
        if (std.mem.startsWith(u8, name, family)) return true;
    }
    return false;
}

/// Windows' core TrueType fonts, by the names `text_font.name_compact` writes, known to number
/// their first 258 glyphs in the standard Macintosh order (Apple's 'post' table, format 1).
const mac_ordered_families = [_][]const u8{
    "Arial", "TimesNewRoman", "CourierNew", "Verdana", "CenturyGothic",
};

/// The first character a code stands for as text, by its font's `ToUnicode` map; 0
/// for none.
fn text_char(read_font: *const text_font.Font, code: u32) u21 {
    const chars = read_font.mapped(code) orelse return 0;
    if (chars.len == 0) return 0;
    assert(chars.len <= text_font.chars_max);
    return chars.code_points[0];
}

/// What a simple font's code is looked up by: the code, the character its glyph name stands
/// for, the name its `/Differences` give it, and its `ToUnicode` character, 0 or null for none.
const Wanted = struct {
    code: u8,
    char: u21,
    name: ?[]const u8,
    text: u21,

    /// Code `code` of simple font `read_font`. A symbolic font's glyph names are read only
    /// where its dictionary gives them (9.6.6.4).
    fn of(
        read_font: *const text_font.Font,
        encoding: *const text_font.Encoding,
        symbolic: bool,
        code: u8,
    ) Wanted {
        assert(read_font.kind == .simple);
        const named = !symbolic or encoding.base != null or encoding.differences[code] != null;
        const wanted: Wanted = .{
            .code = code,
            .char = if (named) read_font.kind.simple.chars[code] else 0,
            .name = encoding.differences[code],
            .text = text_char(read_font, code),
        };
        assert(named or wanted.char == 0);
        return wanted;
    }

    /// The character a stand-in face draws for it: its name's, its `ToUnicode` one, or
    /// `standard`, what the code is in the standard encoding.
    fn char_drawn(wanted: *const Wanted, standard: u21) u21 {
        if (wanted.char != 0) return wanted.char;
        return if (wanted.text != 0) wanted.text else standard;
    }
};

/// A simple TrueType font's maps (9.6.6.4): its Unicode one (3 1, or 0 x), its symbol
/// one (3 0), its Mac Roman one (1 0), and its glyphs' names (the post table's).
const SfntMaps = struct {
    info: *const truetype.Info,
    unicode: ?u32,
    symbol: ?u32,
    mac: ?u32,
    names: GlyphNames,

    fn of(alloc: std.mem.Allocator, info: *const truetype.Info) !SfntMaps {
        assert(info.glyph_count <= cff.glyphs_max);
        const maps: SfntMaps = .{
            .info = info,
            .unicode = truetype.find_unicode_map(info),
            .symbol = truetype.find_map(info, 3, 0),
            .mac = truetype.find_map(info, 1, 0),
            .names = try .of(alloc, try truetype.glyph_names(alloc, info)),
        };
        assert(maps.names.by_name.count() <= info.glyph_count);
        return maps;
    }

    /// The glyph for `wanted`: by its name's character, its code in a symbol font's map, its
    /// name, its `ToUnicode` character (9.6.6.4), or its code alone (`glyph_of_code`).
    fn glyph(maps: *const SfntMaps, wanted: *const Wanted) u32 {
        assert(maps.info.glyph_count <= cff.glyphs_max);
        const info = maps.info;
        const code: u32 = wanted.code;
        if (wanted.char != 0) {
            if (in(info, maps.unicode, wanted.char)) |found| return found;
            if (in(info, maps.mac, mac_roman_code(wanted.char))) |found| return found;
        }
        if (in(info, maps.symbol, symbol_codes | code)) |found| return found;
        if (in(info, maps.symbol, code)) |found| return found;
        if (wanted.name) |name| {
            const found = maps.names.named(name);
            if (found != 0) return found;
        }
        const by_char = maps.names.of_char(wanted.char);
        if (by_char != 0) return by_char;
        if (in(info, maps.unicode, wanted.text)) |found| return found;
        return maps.glyph_of_code(code);
    }

    /// The glyph of a code none of the ways of 9.6.6.4 maps: the one the Mac or the Unicode
    /// map gives the code itself, or the glyph it numbers, as subsets made for a PDF need.
    fn glyph_of_code(maps: *const SfntMaps, code: u32) u32 {
        const info = maps.info;
        if (in(info, maps.mac, code)) |found| return found;
        if (in(info, maps.unicode, code)) |found| return found;
        return if (code < info.glyph_count) code else 0;
    }
};

/// Where a symbol font's (3 0) map puts its codes: in Unicode's private use area,
/// 0xF000 and the code (9.6.6.4).
const symbol_codes = 0xF000;

/// The glyph the map at `map` gives `code_point`; null for no map, or no glyph.
fn in(info: *const truetype.Info, map: ?u32, code_point: u32) ?u32 {
    const at = map orelse return null;
    if (code_point == 0) return null;
    const found = truetype.glyph_index_in(info, at, code_point);
    return if (found == 0) null else found;
}

/// The code of `char` in Mac OS's Roman encoding, a Mac map's own (9.6.6.4), 0 for a
/// character it has none for.
fn mac_roman_code(char: u21) u8 {
    assert(encodings.mac_os_roman['A'] == 'A');
    for (encodings.mac_os_roman, 0..) |mac_char, code| {
        if (mac_char == char) return @intCast(code);
    }
    return 0;
}

/// Gives each code of a bare CFF font its glyph (9.6.6.2) by its name in the charset
/// (`named_map`), over the program's own encoding, or Standard for a nonsymbolic font (9.8.2).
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
    const names = try GlyphNames.of(alloc, try cff_glyph_names(alloc, font, sids));
    var base: [simple_codes]u32 = @splat(0);
    if (!symbolic) {
        for (&base, cff.standard_encoding) |*slot, sid| {
            slot.* = names.named(cff_strings.names[sid]);
        }
    } else if (cff.encoding(font, glyph_set)) |own| {
        for (&base, own) |*slot, own_glyph| slot.* = own_glyph;
    } else if (cff.predefined_encoding(glyph_set)) |predefined| {
        for (&base, predefined) |*slot, sid| slot.* = names.named(cff_strings.names[sid]);
    }
    named_map(&font_program.by_code, &names, encoding, &base);
    assert(sids.len == glyph_set.count);
}

/// Gives each code of a Type 1 font its glyph (9.6.6.2) by its name in `/CharStrings`
/// (`named_map`), over the program's own encoding (9.6.6.1, table 114).
fn type1_map(
    font_program: *Program,
    alloc: std.mem.Allocator,
    font: *const type1.Font,
    encoding: *const text_font.Encoding,
) error{OutOfMemory}!void {
    assert(!font_program.composite);
    const glyph_names = try alloc.alloc([]const u8, type1.glyph_count(font));
    for (glyph_names, 0..) |*name, glyph| name.* = type1.glyph_name(font, @intCast(glyph));
    const names = try GlyphNames.of(alloc, glyph_names);
    var own_names: [type1.codes][]const u8 = undefined;
    type1.encoding(font, &own_names);
    var base: [simple_codes]u32 = undefined;
    for (&base, own_names) |*slot, name| slot.* = names.named(name);
    named_map(&font_program.by_code, &names, encoding, &base);
    assert(glyph_names.len == type1.glyph_count(font));
}

/// The codes a simple font's encoding gives glyphs: a byte's.
const simple_codes = 256;

/// Gives each code its glyph by name (9.6.6.1, 9.6.6.2): the names of the base encoding the
/// font's dictionary gives, or `base`'s glyphs, then those of its `/Differences` over them.
fn named_map(
    by_code: *[simple_codes]u32,
    names: *const GlyphNames,
    encoding: *const text_font.Encoding,
    base: *const [simple_codes]u32,
) void {
    if (encoding.base) |named| {
        for (by_code, named.table(), cff.standard_encoding) |*slot, char, sid| {
            slot.* = switch (named) {
                .standard => names.named(cff_strings.names[sid]),
                .win_ansi, .mac_roman => names.of_char(char),
            };
        }
    } else by_code.* = base.*;
    for (by_code, encoding.differences) |*slot, difference| {
        if (difference) |name| slot.* = names.named(name);
    }
    assert(cff.standard_encoding.len == simple_codes);
    assert(encoding.differences.len == simple_codes);
}

/// A bare CFF font's glyph names: each glyph's SID's, "" for one the charset doesn't
/// name.
fn cff_glyph_names(
    alloc: std.mem.Allocator,
    font: *const cff.Font,
    sids: []const u16,
) error{OutOfMemory}![]const []const u8 {
    assert(sids.len <= cff.glyphs_max);
    const names = try alloc.alloc([]const u8, sids.len);
    for (names, sids) |*name, sid| name.* = if (sid == 0) "" else cff.glyph_name(font, sid);
    assert(names.len == sids.len);
    return names;
}

/// A font's glyphs by name, and by the character each name stands for (the Adobe Glyph
/// List's): the first glyph of each.
const GlyphNames = struct {
    by_name: std.StringHashMapUnmanaged(u16) = .empty,
    by_char: std.AutoHashMapUnmanaged(u21, u16) = .empty,

    /// From each glyph's name, "" for a glyph of none.
    fn of(alloc: std.mem.Allocator, glyph_names: []const []const u8) !GlyphNames {
        assert(glyph_names.len <= cff.glyphs_max);
        var names: GlyphNames = .{};
        const count: u32 = @intCast(glyph_names.len);
        try names.by_name.ensureTotalCapacity(alloc, count);
        try names.by_char.ensureTotalCapacity(alloc, count);
        const past_notdef = @min(1, glyph_names.len);
        for (glyph_names[past_notdef..], 1..) |name, glyph| {
            if (name.len == 0) continue;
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
    fn named(names: *const GlyphNames, name: []const u8) u32 {
        if (names.by_name.get(name)) |glyph| return glyph;
        return names.of_char(text_font.from_glyph_name(name));
    }

    /// The first glyph whose name stands for `char`; 0 for none.
    fn of_char(names: *const GlyphNames, char: u21) u32 {
        if (char == 0) return 0;
        return names.by_char.get(char) orelse 0;
    }
};

/// A composite font's CID to glyph: its `/CIDToGIDMap` stream, or a CID-keyed CFF font's
/// charset inverted; null for the identity.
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
        .sfnt, .stand_in => {
            const map_object = descendant.get("CIDToGIDMap") orelse return null;
            const identity = map_object != .ref;
            if (identity) return null;
            const map_stream = try doc.stream(work, map_object.ref) orelse return null;
            const map_decoded = doc.decoded(work, map_stream, 2 * cff.glyphs_max) catch |err| {
                try pdf_document.pass_over(err);
                return null;
            };
            const bytes = map_decoded.bytes;
            const map = try work.alloc(u16, bytes.len / 2);
            assert(map.len * 2 <= bytes.len);
            for (map, 0..) |*glyph_slot, k| {
                glyph_slot.* = std.mem.readInt(u16, bytes[k * 2 ..][0..2], .big);
            }
            return map;
        },
        .type1, .procs, .none => return null,
    }
}

/// The font's embedded program (9.9): `FontFile2` TrueType, `FontFile3` CFF or OpenType,
/// `FontFile` Type 1.
fn embedded(doc: *Document, work: std.mem.Allocator, descriptor: Dict) pdf_document.Error!Outlines {
    assert(doc.is_open());
    if (try program(doc, work, descriptor, "FontFile2")) |bytes| {
        if (truetype.init_embedded(bytes)) |info| return .{ .sfnt = info };
    }
    if (try program(doc, work, descriptor, "FontFile3")) |bytes| {
        if (truetype.init_embedded(bytes)) |info| return .{ .sfnt = info };
        if (cff.init(bytes, 0)) |font| return .{ .cff = font };
    }
    if (try program(doc, work, descriptor, "FontFile")) |bytes| {
        if (try type1.init(work, bytes)) |font| return .{ .type1 = font };
    }
    return .none;
}

fn program(
    doc: *Document,
    work: std.mem.Allocator,
    descriptor: Dict,
    key: []const u8,
) pdf_document.Error!?[]const u8 {
    assert(doc.is_open());
    assert(key.len > 0);
    const ref = descriptor.get(key) orelse return null;
    if (ref != .ref) return null;
    const unpacked = try doc.stream_bytes(work, ref.ref, program_size_max) orelse return null;
    return unpacked.bytes;
}

/// What font `holder` (a simple font, or a composite one's descendant) says of itself that a
/// stand-in face is chosen by, its widths and collection as `read_font` read them.
fn described_by(
    doc: *Document,
    holder: Dict,
    descriptor: ?Dict,
    read_font: *const text_font.Font,
) pdf_document.Error!stand_in_faces.Described {
    var font: text_font.Described = try .of(doc, holder, descriptor);
    font.widths_vary = read_font.widths_vary();
    const described: stand_in_faces.Described = .{
        .font = font,
        .ordering = switch (read_font.kind) {
            .composite => |*composite| composite.ordering,
            .simple => null,
        },
    };
    assert(described.font.name.len <= lexer.file_size_max);
    if (read_font.kind == .simple) assert(described.ordering == null);
    return described;
}

/// A glyph's outline in a font of charstrings, each run by `run`: counted then drawn. None
/// for one of more than `vertices_max` vertices, or damaged.
fn charstring_shape(
    comptime Charstrings: type,
    comptime run: fn (*const Charstrings, u32, *cff.Context) bool,
    font: *const Charstrings,
    alloc: std.mem.Allocator,
    glyph_index: u32,
    vertices_max: u32,
) error{OutOfMemory}![]Vertex {
    var counting: cff.Context = .{ .out = .{ .bounds = null } };
    if (!run(font, glyph_index, &counting)) return &.{};
    if (counting.vertex_count > vertices_max) return &.{};
    const vertices = try alloc.alloc(Vertex, counting.vertex_count);
    var drawing: cff.Context = .{ .out = .{ .vertices = vertices } };
    if (!run(font, glyph_index, &drawing)) return &.{};
    assert(drawing.vertex_count <= vertices.len);
    assert(drawing.vertex_count == counting.vertex_count);
    return vertices;
}

test "a code is found in a Unicode map it's given in, and is its glyph's number with no map" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const data = try truetype.test_font(alloc, &.{ "", "", "" });
    const info = truetype.init_embedded(data).?;
    const maps = try SfntMaps.of(alloc, &info);
    const symbolic: Wanted = .{ .code = 'A', .char = 0, .name = null, .text = 0 };
    try std.testing.expect(symbolic.code >= info.glyph_count);
    try std.testing.expectEqual(@as(u32, 1), maps.glyph(&symbolic));
    const unmapped: Wanted = .{ .code = 2, .char = 0, .name = null, .text = 0 };
    try std.testing.expectEqual(@as(u32, 2), maps.glyph(&unmapped));
}

test "a font's name in an object stream may be longer than the file it was unpacked from" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    var unpacked: std.ArrayList(u8) = .empty;
    try unpacked.appendSlice(alloc, "<< /Type /Font /Subtype /TrueType /BaseFont /");
    try unpacked.appendNTimes(alloc, 'A', pdf.len * 2);
    try unpacked.appendSlice(alloc, " >>");
    var tokens = lexer.Lexer.init(unpacked.items, 0);
    const holder = (try pdf_object.parse(alloc, &tokens)).dict;
    const font: text_font.Font = .{ .kind = .{ .simple = .{
        .chars = @splat(0),
        .widths = @splat(0),
    } } };
    const described = try described_by(&doc, holder, null, &font);
    try std.testing.expectEqual(pdf.len * 2, described.font.name.len);
}

test "a code an embedded font has no glyph for draws its `.notdef`, a stand-in face's none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const data = try truetype.test_font(alloc, &.{ "", "", "" });
    const info = truetype.init_embedded(data).?;
    const simple: text_font.Font = .{ .kind = .{ .simple = .{
        .chars = @splat(0),
        .widths = @splat(0),
    } } };
    var by_code: [simple_codes]u32 = @splat(0);
    by_code['A'] = 1;
    var set = simple.glyphs("AB");
    const mapped = set.next().?;
    const unmapped = set.next().?;
    const embedded_font: Program = .{
        .outlines = .{ .sfnt = info },
        .composite = false,
        .by_code = by_code,
    };
    try std.testing.expectEqual(@as(?u32, 1), embedded_font.glyph(mapped, &simple));
    try std.testing.expectEqual(@as(?u32, 0), embedded_font.glyph(unmapped, &simple));
    var stand_in_font = embedded_font;
    stand_in_font.outlines = .{ .stand_in = info };
    try std.testing.expectEqual(@as(?u32, 1), stand_in_font.glyph(mapped, &simple));
    try std.testing.expectEqual(@as(?u32, null), stand_in_font.glyph(unmapped, &simple));
}

test "code 333 is the currency sign in annex D and the euro in a Mac map (table 115)" {
    try std.testing.expectEqual(@as(u21, 0x00A4), encodings.mac_roman[0o333]);
    try std.testing.expectEqual(@as(u8, 0o333), mac_roman_code(0x20AC));
    try std.testing.expectEqual(@as(u8, 0), mac_roman_code(0x00A4));
}

test "CIDs number glyphs in the Macintosh order in a family known to, and no other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    const Case = struct { ordering: []const u8, family: []const u8, mac_ordered: bool };
    const cases = [_]Case{
        .{ .ordering = "Identity", .family = "ArialMT", .mac_ordered = true },
        .{ .ordering = "Identity", .family = "ABCDEF+Arial-Black", .mac_ordered = true },
        .{ .ordering = "Identity", .family = "TimesNewRomanPSMT", .mac_ordered = true },
        .{ .ordering = "Identity", .family = "CourierNewPSMT", .mac_ordered = true },
        .{ .ordering = "Identity", .family = "Verdana", .mac_ordered = true },
        .{ .ordering = "Identity", .family = "CenturyGothic", .mac_ordered = true },
        .{ .ordering = "Identity", .family = "Calibri", .mac_ordered = false },
        .{ .ordering = "Japan1", .family = "ArialMT", .mac_ordered = false },
    };
    for (cases) |case| {
        const text = try std.fmt.allocPrint(
            alloc,
            "<< /Subtype /CIDFontType2 /BaseFont /{s} /CIDSystemInfo << /Ordering ({s}) >> >>",
            .{ case.family, case.ordering },
        );
        var tokens = lexer.Lexer.init(text, 0);
        const descendant = (try pdf_object.parse(alloc, &tokens)).dict;
        try std.testing.expectEqual(case.mac_ordered, try cids_are_glyphs(&doc, descendant));
    }
}
