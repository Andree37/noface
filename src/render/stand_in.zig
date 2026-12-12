//! The faces a PDF font's text is drawn in when the font isn't embedded, or is of a
//! kind noface doesn't draw: sans, serif and monospaced, each regular, bold, italic and
//! bold italic, one chosen for each font by its name and its descriptor (ISO 32000-1,
//! 9.6.2.2 and 9.8.2). They are Liberation 2.1.5's, whose letters are as wide as
//! Helvetica's, Times' and Courier's (Arial's, Times New Roman's and Courier New's), so
//! text set for those fills the room it was set in. Each is cut to the characters PDF
//! text is written in: WGL4 (Latin, Greek, Cyrillic and the signs Windows' fonts
//! share), and the Symbol font's Greek and math where the face has them. They are under
//! the SIL Open Font License 1.1 (stand_in/LICENSE.txt), renamed "Noface Stand-in", as
//! it asks of a changed font. They only draw a glyph's shape: where it goes, and how
//! far the next one is, are the PDF's (pdf/text_font.zig's widths).
//!
//! A font of Chinese, Japanese or Korean text is drawn in a face of its own, which has
//! their characters: Noto Sans CJK JP Regular (Google's and Adobe's, SIL Open Font
//! License 1.1, stand_in/cjk/LICENSE.txt), whose 65535 glyphs draw every collection's
//! characters in one sans face. At 16 MB it isn't carried in the program but beside it,
//! read in place as its glyphs are drawn (`Faces`); without its file those characters
//! are left out.
//!
//! A font of dingbats, the standard ZapfDingbats (9.6.2.2) or one named for it, is drawn
//! in a face of symbols: Noto Sans Symbols 2 Regular (Google's, SIL Open Font License
//! 1.1, stand_in/symbols/LICENSE.txt), whose glyphs draw Unicode's dingbats, arrows,
//! card suits and other signs. It is carried beside the program as the CJK face is, and
//! read the same way; without its file those fonts' glyphs are left out. It hasn't
//! every dingbat: ZapfDingbats' circled digits, its three arrows and its crosses from
//! U+271D on are in none of these faces, and are left out too.
const std = @import("std");
const assert = std.debug.assert;
const truetype = @import("../gfx/truetype.zig");
const cjk = @import("../pdf/cjk.zig");
const encodings = @import("../pdf/encodings.zig");
const text_font = @import("../pdf/text_font.zig");
const Family = text_font.Family;
const Style = text_font.Style;

/// Each family's files: regular, bold, italic, bold italic.
const files = [3][4][]const u8{
    .{
        @embedFile("stand_in/StandInSans-Regular.ttf"),
        @embedFile("stand_in/StandInSans-Bold.ttf"),
        @embedFile("stand_in/StandInSans-Italic.ttf"),
        @embedFile("stand_in/StandInSans-BoldItalic.ttf"),
    },
    .{
        @embedFile("stand_in/StandInSerif-Regular.ttf"),
        @embedFile("stand_in/StandInSerif-Bold.ttf"),
        @embedFile("stand_in/StandInSerif-Italic.ttf"),
        @embedFile("stand_in/StandInSerif-BoldItalic.ttf"),
    },
    .{
        @embedFile("stand_in/StandInMono-Regular.ttf"),
        @embedFile("stand_in/StandInMono-Bold.ttf"),
        @embedFile("stand_in/StandInMono-Italic.ttf"),
        @embedFile("stand_in/StandInMono-BoldItalic.ttf"),
    },
};

/// Every face, read as the program is built: the files are noface's own, so each one
/// reads, or the build fails.
pub const faces: [3][4]truetype.Info = read: {
    @setEvalBranchQuota(1 << 20);
    var read: [3][4]truetype.Info = undefined;
    for (files, &read) |family_files, *family_faces| {
        for (family_files, family_faces) |data, *face_read| {
            face_read.* = truetype.init(data) orelse @compileError("a stand-in face won't read");
        }
    }
    break :read read;
};

/// The face for `family` in `style`.
pub fn face(family: Family, style: Style) *const truetype.Info {
    const index = @as(u32, @intFromBool(style.bold)) | @as(u32, @intFromBool(style.italic)) << 1;
    assert(index < 4);
    const chosen = &faces[@backingInt(family)][index];
    assert(chosen.index_map != 0); // Each has a Unicode map, its characters found by it
    return chosen;
}

/// The faces fonts with no program noface draws are drawn in: the ones above, in the
/// program, and the CJK face and the symbols face, each read from its file when it was
/// found (null without it). Each file is mapped, never read whole: only the parts of it
/// a page's glyphs are found and drawn from are read in, and the system lets them go as
/// it needs.
pub const Faces = struct {
    cjk: ?truetype.Info = null,
    symbols: ?truetype.Info = null,
};

/// What a font says of itself, that a face is chosen by: its name, descriptor and
/// whether its widths differ (pdf/text_font.zig `Described`), and the Chinese, Japanese
/// or Korean collection its CIDs are of (`Composite.ordering`), null for another.
pub const Described = struct {
    font: text_font.Described,
    ordering: ?cjk.Ordering = null,

    /// The Chinese, Japanese or Korean text the font is of, by its collection, else by
    /// its name: one of the CJK typefaces' (`cjk_names`), or a name written in a CJK
    /// encoding, any byte of it past ASCII (a Japanese typeface named in Shift-JIS),
    /// taken as Japanese. Null for another.
    // Assertions: it reads a font's name, the file's, whatever it holds.
    pub fn cjk_text(described: *const Described) ?cjk.Ordering {
        if (described.ordering) |ordering| return ordering;
        var compact_bytes: [name_compact_max]u8 = undefined;
        const name = compact(described.font.name, &compact_bytes);
        assert(name.len <= name_compact_max);
        for (cjk_names) |typeface| {
            if (std.mem.indexOf(u8, name, typeface[0]) != null) return typeface[1];
        }
        for (described.font.name) |byte| {
            if (byte > ascii_max) return .japan1;
        }
        return null;
    }
};

/// The OpenType language system (its tag) text of collection `ordering` is written in,
/// whose forms of the CJK face's ideographs it's drawn in (gfx/truetype.zig
/// `Localized`): Simplified and Traditional Chinese, Japanese, Korean.
// Assertions: a lookup, every answer valid.
pub fn language(ordering: cjk.Ordering) *const [4]u8 {
    return switch (ordering) {
        .gb1 => "ZHS ",
        .cns1 => "ZHT ",
        .japan1 => "JAN ",
        .korea1 => "KOR ",
    };
}

/// The most of a font's name looked at for a CJK typeface's: past any's.
const name_compact_max = 64;
const ascii_max = 0x7f;

/// `name` without its spaces, dashes and underscores, as much as `out` holds: "MS
/// PGothic", "MS-PGothic" and "MSPGothic" alike.
fn compact(name: []const u8, out: *[name_compact_max]u8) []const u8 {
    var length: u32 = 0;
    for (name) |byte| {
        if (byte == ' ' or byte == '-' or byte == '_') continue;
        if (length == out.len) break;
        out[length] = byte;
        length += 1;
    }
    assert(length <= out.len);
    assert(length <= name.len);
    return out[0..length];
}

/// Parts of the names of the CJK typefaces PDFs are set in without embedding them,
/// spaces and dashes left out, and the text each is of: Windows', the Mac's, Adobe's
/// own (the standard's CJK fonts, Acrobat's), and those free ones often named.
const cjk_names = [_]struct { []const u8, cjk.Ordering }{
    .{ "Mincho", .japan1 },     .{ "MSGothic", .japan1 },  .{ "MSPGothic", .japan1 },
    .{ "MSUIGothic", .japan1 }, .{ "Ryumin", .japan1 },    .{ "GothicBBB", .japan1 },
    .{ "Kozuka", .japan1 },     .{ "KozMin", .japan1 },    .{ "KozGo", .japan1 },
    .{ "Heisei", .japan1 },     .{ "Hiragino", .japan1 },  .{ "HiraKaku", .japan1 },
    .{ "HiraMin", .japan1 },    .{ "YuGothic", .japan1 },  .{ "Meiryo", .japan1 },
    .{ "Osaka", .japan1 },      .{ "IPAGothic", .japan1 }, .{ "IPAexGothic", .japan1 },
    .{ "SimSun", .gb1 },        .{ "SimHei", .gb1 },       .{ "KaiTi", .gb1 },
    .{ "FangSong", .gb1 },      .{ "STSong", .gb1 },       .{ "STHeiti", .gb1 },
    .{ "STKaiti", .gb1 },       .{ "STFangsong", .gb1 },   .{ "YaHei", .gb1 },
    .{ "AdobeSong", .gb1 },     .{ "AdobeHeiti", .gb1 },   .{ "AdobeKaiti", .gb1 },
    .{ "MingLiU", .cns1 },      .{ "MSung", .cns1 },       .{ "MHei", .cns1 },
    .{ "DFKai", .cns1 },        .{ "JhengHei", .cns1 },    .{ "AdobeMing", .cns1 },
    .{ "BiauKai", .cns1 },      .{ "Batang", .korea1 },    .{ "Gulim", .korea1 },
    .{ "Dotum", .korea1 },      .{ "Gungsuh", .korea1 },   .{ "HYSMyeongJo", .korea1 },
    .{ "HYGoThic", .korea1 },   .{ "Malgun", .korea1 },    .{ "AdobeMyungjo", .korea1 },
    .{ "Nanum", .korea1 },
};

comptime {
    for (cjk_names) |typeface| assert(typeface[0].len <= name_compact_max);
}

/// The face for the font `described`, of those `available`: the CJK face for a font of
/// Chinese, Japanese or Korean text when there is one (its Latin letters too: they're
/// its own, set as the font sets them); the symbols face for a font of dingbats, by its
/// name (`dingbats_names`), when there is one; else the one of its family and style
/// (pdf/text_font.zig `Described`), whose letters are as wide as the standard font's of
/// that kind it's measured by when it gives no widths.
pub fn choose(described: *const Described, available: *const Faces) *const truetype.Info {
    if (available.cjk) |*cjk_face| {
        assert(cjk_face.glyph_count > 0); // Read as a font, or not given
        if (described.cjk_text() != null) return cjk_face;
    }
    if (available.symbols) |*symbols_face| {
        assert(symbols_face.glyph_count > 0); // Read as a font, or not given
        if (text_font.name_holds(described.font.name, &dingbats_names)) return symbols_face;
    }
    const chosen = face(described.font.family(), described.font.style());
    assert(chosen.glyph_count > 0);
    return chosen;
}

/// The part of the standard ZapfDingbats font's name its copies' names share
/// (`ITC Zapf Dingbats`, `ZapfDingbatsITC`).
const dingbats_names = [_][]const u8{"Dingbats"};

test "a face is chosen by the standard fonts' names, with no descriptor" {
    try std.testing.expectEqual(face(.serif, .{ .bold = false, .italic = false }), choose(&.{
        .font = .{ .name = "Times-Roman" },
    }, &.{}));
    try std.testing.expectEqual(face(.sans, .{ .bold = true, .italic = true }), choose(&.{
        .font = .{ .name = "Helvetica-BoldOblique" },
    }, &.{}));
    try std.testing.expectEqual(face(.mono, .{ .bold = false, .italic = true }), choose(&.{
        .font = .{ .name = "Courier-Oblique" },
    }, &.{}));
    try std.testing.expectEqual(face(.sans, .{ .bold = true, .italic = false }), choose(&.{
        .font = .{ .name = "ABCDEF+Arial,Bold" },
    }, &.{}));
}

test "a font of dingbats is drawn in the symbols face, when there is one" {
    // Any face stands for it here: which is chosen is all that's looked at
    const with_symbols: Faces = .{ .symbols = faces[1][0] };
    const dingbats: Described = .{ .font = .{ .name = "ZapfDingbats" } };
    try std.testing.expectEqual(&with_symbols.symbols.?, choose(&dingbats, &with_symbols));
    const sans = face(.sans, .{ .bold = false, .italic = false });
    try std.testing.expectEqual(sans, choose(&dingbats, &.{})); // None: as before it
    const letters: Described = .{ .font = .{ .name = "Helvetica" } };
    try std.testing.expectEqual(sans, choose(&letters, &with_symbols));
}

test "the symbols face draws ZapfDingbats' card suits, checks, crosses, stars and shapes" {
    // Carried beside the program, not in it: read here from where the build packs it
    const data = @embedFile("stand_in/symbols/NotoSansSymbols2-Regular.ttf");
    const symbols = truetype.init(data).?;
    // By their codes in the font's own encoding (annex D.6)
    const codes = [_]u8{ 0xa8, 0xa9, 0xaa, 0xab, 0x33, 0x34, 0x37, 0x38, 0x48, 0xa4, 0x6c, 0x6e };
    for (codes) |code| {
        const char = encodings.zapf_dingbats[code];
        assert(char != 0); // Each a glyph of the font
        try std.testing.expect(truetype.glyph_index(&symbols, char) != 0);
    }
}

test "a font of CJK text is drawn in the CJK face, when there is one" {
    // Any face stands for it here: which is chosen is all that's looked at
    const with_cjk: Faces = .{ .cjk = faces[0][0] };
    const by_collection: Described = .{
        .font = .{ .name = "ABCDEF+Arial" },
        .ordering = .korea1,
    };
    try std.testing.expectEqual(&with_cjk.cjk.?, choose(&by_collection, &with_cjk));
    const sans = face(.sans, .{ .bold = false, .italic = false });
    try std.testing.expectEqual(sans, choose(&by_collection, &.{})); // None: as before it
    const names = [_]struct { []const u8, ?cjk.Ordering }{
        .{ "MS-PMincho", .japan1 },         .{ "MS PGothic,Bold", .japan1 },
        .{ "SimSun", .gb1 },                .{ "PMingLiU", .cns1 },
        .{ "HYSMyeongJo-Medium", .korea1 }, .{ "\x82\x6c\x82\x72\x20\x96\xbe\x92\xa9", .japan1 },
        .{ "Century Gothic", null },        .{ "Arial", null },
    };
    for (names) |typeface| {
        const described: Described = .{ .font = .{ .name = typeface[0] } };
        try std.testing.expectEqual(typeface[1], described.cjk_text());
    }
}

test "every face draws the Latin, Greek and Cyrillic text it stands in for" {
    for (faces) |family_faces| {
        for (&family_faces) |*each| {
            for ([_]u21{ 'A', 'z', 0xE9, 0x20AC, 0x3B1, 0x416, 0x2264 }) |char| {
                try std.testing.expect(truetype.glyph_index(each, char) != 0);
            }
        }
    }
}
