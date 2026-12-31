//! The faces a PDF font's text is drawn in when noface draws no program of its own (ISO
//! 32000-1, 9.6.2.2 and 9.8.2), one chosen for each font by its name and its descriptor.
//! They only draw a glyph's shape: where it goes is the PDF's own (pdf/text_font.zig).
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

/// Every face, read as the program is built.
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
    assert(chosen.index_map != 0);
    return chosen;
}

/// The faces beside those in the program, each read from its file when it was found. The file
/// is mapped, so only the parts a page's glyphs are drawn from are read in.
pub const Faces = struct {
    cjk: ?truetype.Info = null,
    symbols: ?truetype.Info = null,
};

/// What a font says of itself that a face is chosen by (pdf/text_font.zig `Described`), and
/// the Chinese, Japanese or Korean collection its CIDs are of, null for another.
pub const Described = struct {
    font: text_font.Described,
    ordering: ?cjk.Ordering = null,

    /// The Chinese, Japanese or Korean text the font is of, by its collection or its name
    /// (`cjk_names`), one written past ASCII taken as Japanese (Shift-JIS). Null for another.
    pub fn cjk_text(described: *const Described) ?cjk.Ordering {
        if (described.ordering) |ordering| return ordering;
        var compact_bytes: [text_font.name_compact_max]u8 = undefined;
        const name = text_font.name_compact(described.font.name, &compact_bytes);
        assert(name.len <= described.font.name.len);
        for (cjk_names) |typeface| {
            if (std.mem.indexOf(u8, name, typeface[0]) != null) return typeface[1];
        }
        for (described.font.name) |byte| {
            if (byte > ascii_max) return .japan1;
        }
        return null;
    }
};

/// The OpenType language system (its tag) text of collection `ordering` is written in, whose
/// forms of the CJK face's ideographs it's drawn in (gfx/truetype.zig `Localized`).
pub fn language(ordering: cjk.Ordering) *const [4]u8 {
    return switch (ordering) {
        .gb1 => "ZHS ",
        .cns1 => "ZHT ",
        .japan1 => "JAN ",
        .korea1 => "KOR ",
    };
}

const ascii_max = 0x7f;

/// Parts of the names of the CJK typefaces PDFs are set in without embedding them, as
/// `text_font.name_compact` writes them, and the text each is of.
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
    for (cjk_names) |typeface| assert(typeface[0].len <= text_font.name_compact_max);
}

/// The face for the font `described`, of those `available`: the CJK face for CJK text, the
/// symbols face for a font of dingbats, or the one of its family and style.
pub fn choose(described: *const Described, available: *const Faces) *const truetype.Info {
    if (available.cjk) |*cjk_face| {
        assert(cjk_face.glyph_count > 0);
        if (described.cjk_text() != null) return cjk_face;
    }
    if (available.symbols) |*symbols_face| {
        assert(symbols_face.glyph_count > 0);
        if (text_font.name_holds(described.font.name, &dingbats_names)) return symbols_face;
    }
    const chosen = face(described.font.family(), described.font.style());
    assert(chosen.glyph_count > 0);
    return chosen;
}

/// The parts of the names of the fonts of dingbats: those of the standard ZapfDingbats
/// font's copies, and of Microsoft's symbol fonts, whose signs Unicode has too.
const dingbats_names = [_][]const u8{ "Dingbats", "Wingdings", "Webdings" };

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
    const any_face = faces[1][0];
    const with_symbols: Faces = .{ .symbols = any_face };
    const dingbats: Described = .{ .font = .{ .name = "ZapfDingbats" } };
    try std.testing.expectEqual(&with_symbols.symbols.?, choose(&dingbats, &with_symbols));
    const signs: Described = .{ .font = .{ .name = "ABCDEF+Wingdings-Regular" } };
    try std.testing.expectEqual(&with_symbols.symbols.?, choose(&signs, &with_symbols));
    const sans = face(.sans, .{ .bold = false, .italic = false });
    try std.testing.expectEqual(sans, choose(&dingbats, &.{}));
    const letters: Described = .{ .font = .{ .name = "Helvetica" } };
    try std.testing.expectEqual(sans, choose(&letters, &with_symbols));
}

test "the symbols face draws ZapfDingbats' card suits, checks, crosses, stars and shapes" {
    const codes = [_]u8{ 0xa8, 0xa9, 0xaa, 0xab, 0x33, 0x34, 0x37, 0x38, 0x48, 0xa4, 0x6c, 0x6e };
    try expect_drawn_by_symbols(&encodings.zapf_dingbats, &codes);
}

test "the symbols face draws the Wingdings a form or a list is set in" {
    const discs_squares_and_boxes = [_]u8{ 0x6C, 0x6E, 0x6F, 0x71, 0x76, 0xA7, 0xA8 };
    const arrows_crosses_and_checks = [_]u8{ 0xD8, 0xE0, 0xFB, 0xFC, 0xFD, 0xFE };
    try expect_drawn_by_symbols(&encodings.wingdings, &discs_squares_and_boxes);
    try expect_drawn_by_symbols(&encodings.wingdings, &arrows_crosses_and_checks);
}

/// Each of `codes` a character of `encoding`, which the symbols face packed beside the
/// program has a glyph for.
fn expect_drawn_by_symbols(encoding: []const u21, codes: []const u8) !void {
    const symbols = truetype.init(@embedFile("stand_in/symbols/NotoSansSymbols2-Regular.ttf")).?;
    for (codes) |code| {
        const char = encoding[code];
        try std.testing.expect(char != 0);
        try std.testing.expect(truetype.glyph_index(&symbols, char) != 0);
    }
}

test "a font of CJK text is drawn in the CJK face, when there is one" {
    const any_face = faces[0][0];
    const with_cjk: Faces = .{ .cjk = any_face };
    const by_collection: Described = .{
        .font = .{ .name = "ABCDEF+Arial" },
        .ordering = .korea1,
    };
    try std.testing.expectEqual(&with_cjk.cjk.?, choose(&by_collection, &with_cjk));
    const sans = face(.sans, .{ .bold = false, .italic = false });
    try std.testing.expectEqual(sans, choose(&by_collection, &.{}));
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
