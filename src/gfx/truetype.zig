//! TrueType and OpenType fonts: their tables, which glyph a character is, its advance and
//! kerning, and its outline (quadratic or CFF's cubic curves) drawn by the raster PDF pages
//! use. A port of the parts of stb_truetype noface used: text sets as it did. Every read
//! stays inside the file: a damaged font gives zeros, missing glyphs and blank bitmaps.
const std = @import("std");
const assert = std.debug.assert;
const Budget = @import("work_budget.zig").Budget;
const unicode = @import("../text/unicode.zig");
const cff = @import("cff.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const outline = @import("outline.zig");
const raster = @import("raster.zig");
const mac_glyph_names = @import("mac_glyph_names.zig");
const Vertex = outline.Vertex;
const sfnt = @import("sfnt.zig");
const byte_at = sfnt.byte_at;
const ushort = sfnt.ushort;
const short = sfnt.short;
const ulong = sfnt.ulong;
const tag_at = sfnt.tag_at;
const first_font_offset = sfnt.first_font_offset;
const find_table = sfnt.find_table;

pub const Error = error{OutOfMemory};

/// How deep a composite glyph may be made of composite glyphs: real fonts nest one or two,
/// and one that loops is damaged.
const composite_depth_max = 8;
/// The most points a simple glyph can have: its last point's number is 16 bits.
const glyph_points_max = 1 << 16;
/// The most contours: their count is a signed 16 bits, below 0 for a composite.
const glyph_contours_max = std.math.maxInt(i16);
/// A bitmap wider or taller than this is a damaged glyph, drawn as nothing.
const bitmap_side_max = 1 << 14;

comptime {
    assert(composite_depth_max >= 2);
    assert(glyph_points_max == 65536);
    assert(glyph_vertices_most >= glyph_points_max + 2 * glyph_contours_max);
    const box_side_most = 2 * bitmap_side_max;
    assert(box_side_most <= std.math.maxInt(i32));
}

/// A glyph's number in its font: below the font's count of glyphs, which its maxp table
/// keeps in 16 bits, so every glyph a font has is one.
pub const Glyph = u16;
/// As many glyphs as a font can have: every number a `Glyph` holds, 65535 among them.
const glyphs_max: u32 = std.math.maxInt(Glyph) + 1;
/// Where the maxp table keeps its count of glyphs, after its version.
const maxp_glyph_count_at = 4;

/// A font's count of glyphs: its maxp table's, or as many as a font can have without
/// one.
fn glyph_count_of(data: []const u8, maxp: ?u32) u32 {
    const table = maxp orelse return glyphs_max;
    const count: u32 = ushort(data, @as(i64, table) + maxp_glyph_count_at);
    assert(count < glyphs_max);
    return count;
}

/// A font, as stb_truetype's `stbtt_fontinfo` held it: where its tables are.
pub const Info = struct {
    data: []const u8,
    start: u32,
    /// Its glyphs, 0 up to this: the maxp table's count, else as many as can be
    /// (`glyph_count_of`).
    glyph_count: u32,
    head: u32,
    hhea: u32,
    hmtx: u32,
    /// The kerning tables the font has: GPOS is read when it has both.
    kern: ?u32,
    gpos: ?u32,
    index_map: u32,
    outlines: Outlines,
};

/// Where the glyphs' outlines are: TrueType's glyf table, found through loca, or CFF's.
const Outlines = union(enum) {
    truetype: Glyf,
    cff: cff.Font,
};

const Glyf = struct {
    glyf: u32,
    loca: u32,
    loc_format: LocaFormat,
};

/// Where head's indexToLocFormat is (OpenType, 'head').
const head_index_to_loc_format_at = 50;
/// How loca keeps its offsets (OpenType, 'loca'): halved in 16 bits, or whole in 32.
const LocaFormat = enum(u16) { short = 0, long = 1 };
const loca_short_bytes = 2;
const loca_long_bytes = 4;

/// Reads a font (the first, in a collection). Null for one stb_truetype turned down.
pub fn init(data: []const u8) ?Info {
    if (data.len > std.math.maxInt(u32)) return null;
    const start = first_font_offset(data) orelse return null;
    const cmap = find_table(data, start, "cmap") orelse return null;
    const head = find_table(data, start, "head") orelse return null;
    const glyph_count = glyph_count_of(data, find_table(data, start, "maxp"));
    const draws_no_character = glyph_count == 0;
    if (draws_no_character) return null;
    const info: Info = .{
        .data = data,
        .start = start,
        .glyph_count = glyph_count,
        .head = head,
        .hhea = find_table(data, start, "hhea") orelse return null,
        .hmtx = find_table(data, start, "hmtx") orelse return null,
        .kern = find_table(data, start, "kern"),
        .gpos = find_table(data, start, "GPOS"),
        .index_map = find_index_map(data, cmap),
        .outlines = find_outlines(data, start, head, glyph_count) orelse return null,
    };
    if (info.index_map == 0) return null;
    const metrics = vertical_metrics(&info);
    const has_a_height_to_be_sized_by = metrics.ascent - metrics.descent > 0;
    if (!has_a_height_to_be_sized_by) return null;
    return info;
}

/// `info` as read from `data`, a copy of the bytes it was read from: its tables where they
/// were, so nothing is read again.
pub fn moved_to(info: Info, data: []const u8) Info {
    assert(data.len == info.data.len);
    var moved = info;
    moved.data = data;
    moved.outlines = switch (info.outlines) {
        .truetype => info.outlines,
        .cff => |f| .{ .cff = cff.moved_to(f, info.data, data) },
    };
    assert(std.meta.activeTag(moved.outlines) == std.meta.activeTag(info.outlines));
    return moved;
}

/// A font as a PDF embeds it, often a subset with no Unicode map and no metrics: only its
/// outlines and `head` are needed, and null is for one without. `find_map` finds its maps.
pub fn init_embedded(data: []const u8) ?Info {
    if (data.len > std.math.maxInt(u32)) return null;
    const start = first_font_offset(data) orelse return null;
    const head = find_table(data, start, "head") orelse return null;
    const glyph_count = glyph_count_of(data, find_table(data, start, "maxp"));
    const cmap = find_table(data, start, "cmap");
    return .{
        .data = data,
        .start = start,
        .glyph_count = glyph_count,
        .head = head,
        .hhea = find_table(data, start, "hhea") orelse 0,
        .hmtx = find_table(data, start, "hmtx") orelse 0,
        .kern = null,
        .gpos = null,
        .index_map = if (cmap) |c| find_index_map(data, c) else 0,
        .outlines = find_outlines(data, start, head, glyph_count) orelse return null,
    };
}

/// The character map for `platform` and `encoding` (3 0 a symbol font's, 1 0 Mac Roman,
/// 3 1 Unicode), as an offset for `glyph_index_in`; null when the font has none.
pub fn find_map(info: *const Info, platform: u16, encoding: u16) ?u32 {
    const cmap = find_table(info.data, info.start, "cmap") orelse return null;
    const tables = ushort(info.data, @as(i64, cmap) + 2);
    for (0..tables) |i| {
        const record = @as(i64, cmap) + 4 + 8 * @as(i64, @intCast(i));
        if (ushort(info.data, record) != platform) continue;
        if (ushort(info.data, record + 2) != encoding) continue;
        const map = cmap +% ulong(info.data, record + 4);
        return if (map == 0) null else map;
    }
    return null;
}

/// The font's Unicode character map: Microsoft's, else the first of the Unicode platform's,
/// whatever its version; null for none.
pub fn find_unicode_map(info: *const Info) ?u32 {
    if (find_map(info, platform_microsoft, microsoft_basic_plane)) |map| return map;
    const cmap = find_table(info.data, info.start, "cmap") orelse return null;
    const tables = ushort(info.data, @as(i64, cmap) + 2);
    for (0..tables) |i| {
        const record = @as(i64, cmap) + 4 + 8 * @as(i64, @intCast(i));
        if (ushort(info.data, record) != platform_unicode) continue;
        const map = cmap +% ulong(info.data, record + 4);
        if (map != 0) return map;
    }
    return null;
}

/// The platforms a character map may be for, and Microsoft's Unicode encodings (OpenType,
/// 'cmap'). Every encoding of the Unicode platform is Unicode.
const platform_unicode = 0;
const platform_microsoft = 3;
const microsoft_basic_plane = 1;
const microsoft_every_plane = 10;

/// The post table's versions in 16.16 (Apple TrueType Reference Manual, 'post'): Mac's
/// standard names in order, or each by number, a standard one or its own. 3 names none.
const post_names_standard = 0x00010000;
const post_names_numbered = 0x00020000;
/// Where a format 2 table's glyph count is, past its header.
const post_header_size = 32;

/// Each glyph's name as the post table gives it, the font's bytes or Mac's standard names,
/// in a list from `alloc`, by glyph number: "" for a glyph, or a whole table, without.
pub fn glyph_names(alloc: std.mem.Allocator, info: *const Info) Error![]const []const u8 {
    assert(info.glyph_count <= glyphs_max);
    const names = try alloc.alloc([]const u8, info.glyph_count);
    @memset(names, "");
    const post = find_table(info.data, info.start, "post") orelse return names;
    switch (ulong(info.data, post)) {
        post_names_standard => {
            const count = @min(names.len, mac_glyph_names.names.len);
            @memcpy(names[0..count], mac_glyph_names.names[0..count]);
        },
        post_names_numbered => {
            const own = try own_names(alloc, info.data, @as(i64, post) + post_header_size);
            numbered_names(info.data, @as(i64, post) + post_header_size, own, names);
        },
        else => {},
    }
    assert(names.len == info.glyph_count);
    return names;
}

/// A format 2 post table's own names (at `at`, its glyph count), read into `alloc`: the
/// Pascal strings after its glyphs' numbers, at most a name a glyph.
fn own_names(alloc: std.mem.Allocator, data: []const u8, at: i64) Error![]const []const u8 {
    assert(data.len <= std.math.maxInt(u32));
    const glyph_numbers = ushort(data, at);
    const own = try alloc.alloc([]const u8, glyph_numbers);
    var count: u32 = 0;
    var string = at + 2 + 2 * @as(i64, glyph_numbers);
    for (own) |*name| {
        if (string >= data.len) break;
        const start: u32 = @intCast(string);
        const len = @min(data[start], data.len - start - 1);
        name.* = data[start + 1 ..][0..len];
        count += 1;
        string += 1 + @as(i64, data[start]);
    }
    assert(count <= own.len);
    return own[0..count];
}

/// A format 2 post table's names (at `at`, its glyph count) into `names`: each glyph's number
/// below 258 a standard name, and past that one of its `own`, or none past those.
fn numbered_names(data: []const u8, at: i64, own: []const []const u8, names: [][]const u8) void {
    assert(names.len <= glyphs_max);
    assert(own.len <= glyphs_max);
    const standard = mac_glyph_names.names.len;
    const count = @min(names.len, ushort(data, at));
    for (names[0..count], 0..) |*name, glyph| {
        const number = ushort(data, at + 2 + 2 * @as(i64, @intCast(glyph)));
        if (number < standard) {
            name.* = mac_glyph_names.names[number];
        } else if (number - standard < own.len) {
            name.* = own[number - standard];
        }
    }
}

/// How many font units make an em: what a glyph's outline is scaled by.
pub fn units_per_em(info: *const Info) u16 {
    assert(info.head != 0);
    const units = ushort(info.data, @as(i64, info.head) + 18);
    return if (units == 0) 1000 else units;
}

/// The font's outlines: TrueType's when it has a glyf table, else CFF's. Null for a font
/// with neither, or whose glyphs can't be found in glyf: no loca, or one of no format.
fn find_outlines(data: []const u8, start: u32, head: u32, glyph_count: u32) ?Outlines {
    if (find_table(data, start, "glyf")) |glyf| {
        const loca = sfnt.table_at(data, start, "loca") orelse return null;
        const is_missing = loca.offset == 0;
        if (is_missing) return null;
        return .{ .truetype = .{
            .glyf = glyf,
            .loca = loca.offset,
            .loc_format = loca_format(data, head, loca.length, glyph_count) orelse return null,
        } };
    }
    const table = find_table(data, start, "CFF ") orelse return null;
    return .{ .cff = cff.init(data, table) orelse return null };
}

/// The format of a loca of `length` bytes: the one head names, or, for a damaged head that
/// names none, the widest whose offsets, one a glyph and one past the last, fit it.
fn loca_format(data: []const u8, head: u32, length: u32, glyph_count: u32) ?LocaFormat {
    assert(glyph_count <= glyphs_max);
    assert(head != 0);
    const named = ushort(data, @as(i64, head) + head_index_to_loc_format_at);
    if (std.enums.fromInt(LocaFormat, named)) |format| return format;
    const offsets = @as(u64, glyph_count) + 1;
    if (offsets * loca_long_bytes <= length) return .long;
    if (offsets * loca_short_bytes <= length) return .short;
    return null;
}

/// The character map to use: the last Unicode one, as stb_truetype chose.
fn find_index_map(data: []const u8, cmap: u32) u32 {
    assert(cmap != 0);
    const tables = ushort(data, @as(i64, cmap) + 2);
    var index_map: u32 = 0;
    for (0..tables) |i| {
        const record = @as(i64, cmap) + 4 + 8 * @as(i64, @intCast(i));
        const platform = ushort(data, record);
        const encoding = ushort(data, record + 2);
        const for_unicode = switch (platform) {
            platform_unicode => true,
            platform_microsoft => encoding == microsoft_basic_plane or
                encoding == microsoft_every_plane,
            else => false,
        };
        if (for_unicode) index_map = cmap +% ulong(data, record + 4);
    }
    return index_map;
}

/// The glyph for a character, 0 for none.
pub fn glyph_index(info: *const Info, code_point: u32) Glyph {
    assert(code_point <= unicode.code_point_max);
    assert(info.index_map != 0);
    return glyph_index_in(info, info.index_map, code_point);
}

/// The glyph for `code_point`, or for a code in a map that isn't Unicode's, in the map at
/// `map_at`; 0 for none, or for one past the font's last, as a damaged font's map names.
pub fn glyph_index_in(info: *const Info, map_at: u32, code_point: u32) Glyph {
    assert(map_at != 0);
    assert(info.glyph_count <= glyphs_max);
    const glyph = mapped_glyph(info, map_at, code_point);
    if (glyph >= info.glyph_count) return 0;
    return @intCast(glyph);
}

/// What the map at `map_at` says `code_point`'s glyph is, as the font gives it: 0 in a map
/// of a format stb_truetype didn't read, as 2 is.
fn mapped_glyph(info: *const Info, map_at: u32, code_point: u32) u32 {
    assert(map_at != 0);
    if (code_point > unicode.code_point_max) return 0;
    const data = info.data;
    const map: i64 = map_at;
    const format = ushort(data, map);
    switch (format) {
        0 => {
            const bytes: i64 = ushort(data, map + 2);
            if (code_point < bytes - 6) return byte_at(data, map + 6 + code_point);
            return 0;
        },
        6 => {
            const first: u32 = ushort(data, map + 6);
            const count: u32 = ushort(data, map + 8);
            if (code_point >= first and code_point < first + count) {
                return ushort(data, map + 10 + (code_point - first) * 2);
            }
            return 0;
        },
        4 => return glyph_index_segments(data, map, code_point),
        12, 13 => return glyph_index_groups(data, map, code_point, format),
        else => return 0,
    }
}

/// The most halvings a search of a format 4 map's segments takes: its count of 16 bits
/// needs 16, and one more ends it.
const segments_search_steps = 17;
comptime {
    assert(std.math.maxInt(u16) >> (segments_search_steps - 1) == 0);
}

/// The middle of the range from `left` to `right`: inside it, so a search that goes on to
/// either side of it has less to look through each turn.
inline fn middle_of(left: i64, right: i64) i64 {
    const middle = (left + right) >> 1;
    assert(middle >= left);
    assert(middle <= right);
    return middle;
}

/// Format 4, the usual map for the Basic Multilingual Plane: the first of its segments, in
/// order, that ends at or past the character, by halves; the table's own hints aren't read.
fn glyph_index_segments(data: []const u8, map: i64, code_point: u32) u32 {
    assert(map >= 0);
    if (code_point > 0xffff) return 0;
    const segment_count: i64 = ushort(data, map + 6) >> 1;
    const end_count = map + 14;
    var low: i64 = 0;
    var high: i64 = segment_count;
    for (0..segments_search_steps) |_| {
        if (low >= high) break;
        const middle = middle_of(low, high);
        if (ushort(data, end_count + 2 * middle) < code_point) low = middle + 1 else high = middle;
    }
    assert(low == high);
    if (low >= segment_count) return 0;
    const item = low;
    const start = ushort(data, map + 14 + segment_count * 2 + 2 + 2 * item);
    const last = ushort(data, end_count + 2 * item);
    if (code_point < start or code_point > last) return 0;
    const offset_at = map + 14 + segment_count * 6 + 2 + 2 * item;
    const offset = ushort(data, offset_at);
    if (offset == 0) {
        const delta = short(data, map + 14 + segment_count * 4 + 2 + 2 * item);
        return @as(u16, @truncate(code_point +% @as(u32, @bitCast(@as(i32, delta)))));
    }
    assert(code_point >= start);
    return ushort(data, offset_at + offset + (code_point - start) * 2);
}

/// Formats 12 and 13: a binary search of groups of characters, for any plane.
fn glyph_index_groups(data: []const u8, map: i64, code_point: u32, format: u16) u32 {
    assert(format == 12 or format == 13);
    const groups: i32 = @bitCast(ulong(data, map + 12));
    var low: i64 = 0;
    var high: i64 = groups;
    while (low < high) {
        const middle = middle_of(low, high);
        assert(middle < high);
        const group = map + 16 + middle * 12;
        const start_char = ulong(data, group);
        const end_char = ulong(data, group + 4);
        if (code_point < start_char) {
            high = middle;
        } else if (code_point > end_char) {
            low = middle + 1;
        } else {
            const start_glyph = ulong(data, group + 8);
            if (format == 12) return start_glyph +% code_point -% start_char;
            return start_glyph;
        }
    }
    return 0;
}

const VerticalMetrics = struct { ascent: i32, descent: i32, line_gap: i32 };

pub fn vertical_metrics(info: *const Info) VerticalMetrics {
    assert(info.hhea != 0);
    const hhea: i64 = info.hhea;
    const metrics: VerticalMetrics = .{
        .ascent = short(info.data, hhea + 4),
        .descent = short(info.data, hhea + 6),
        .line_gap = short(info.data, hhea + 8),
    };
    return metrics;
}

/// The scale that makes the font's ascent less its descent `height` pixels tall.
pub fn scale_for_pixel_height(info: *const Info, height: f32) f32 {
    assert(height > 0);
    const metrics = vertical_metrics(info);
    const font_height = metrics.ascent - metrics.descent;
    assert(font_height > 0);
    assert(font_height <= std.math.maxInt(u16));
    return height / @as(f32, @floatFromInt(font_height));
}

/// A glyph's advance (unsigned, as `hmtx` keeps it: never back) and left side bearing.
const HorizontalMetrics = struct { advance: u16, left_side_bearing: i32 };

pub fn horizontal_metrics(info: *const Info, glyph: Glyph) HorizontalMetrics {
    assert(info.hmtx != 0);
    const long_metrics: i64 = ushort(info.data, @as(i64, info.hhea) + 34);
    const hmtx: i64 = info.hmtx;
    const g: i64 = glyph;
    if (g < long_metrics) {
        return .{
            .advance = ushort(info.data, hmtx + 4 * g),
            .left_side_bearing = short(info.data, hmtx + 4 * g + 2),
        };
    }
    const shares_the_last_advance = g >= long_metrics;
    assert(shares_the_last_advance);
    return .{
        .advance = ushort(info.data, hmtx + 4 * (long_metrics - 1)),
        .left_side_bearing = short(info.data, hmtx + 4 * long_metrics + 2 * (g - long_metrics)),
    };
}

/// How much closer (negative) or further apart two glyphs sit than their advances
/// say: from the GPOS table if the font has one, else from its kern table.
pub fn kern_advance(info: *const Info, first: Glyph, second: Glyph) i32 {
    assert(info.data.len > 0);
    if (info.gpos) |gpos| return gpos_advance(info.data, gpos, first, second);
    if (info.kern) |kern| return kern_table_advance(info.data, kern, first, second);
    return 0;
}

/// The kern table at `offset`: its first subtable, if horizontal format 0, by binary
/// search.
fn kern_table_advance(data: []const u8, offset: u32, first: u32, second: u32) i32 {
    assert(offset != 0);
    const kern: i64 = offset;
    if (ushort(data, kern + 2) < 1) return 0;
    if (ushort(data, kern + 8) != 1) return 0;
    var left: i64 = 0;
    var right: i64 = @as(i64, ushort(data, kern + 10)) - 1;
    const needle = (first << 16) | (second & 0xffff);
    while (left <= right) {
        const middle = middle_of(left, right);
        const straw = ulong(data, kern + 18 + middle * 6);
        if (needle < straw) {
            right = middle - 1;
        } else if (needle > straw) {
            left = middle + 1;
        } else {
            return short(data, kern + 22 + middle * 6);
        }
    }
    return 0;
}

/// The single substitutions by which a face writes the Han script's glyphs as one language
/// does (OpenType, GSUB, 'locl'), each region's forms its own: subtables in lookup order.
pub const Localized = struct {
    /// Each subtable's offset in the face's data, and the lookup it's of.
    subtables: [localized_subtables_max]u32 = undefined,
    lookups: [localized_subtables_max]u32 = undefined,
    count: u32 = 0,

    pub const none: Localized = .{};
};

/// The most subtables of a language's 'locl' lookups kept: past any face's handful
/// (Noto Sans CJK's are two lookups of one subtable each).
const localized_subtables_max = 16;
/// The GSUB lookups read: single substitution, and the extension that holds one.
const lookup_single = 1;
const lookup_extension = 7;
/// The script and feature looked for.
const script_han = "hani";
const feature_localized = "locl";

/// The 'locl' substitutions of face `info` for language system `language` (an OpenType
/// language tag, as `JAN `) of the Han script: none for a face or language without them.
pub fn localized_of(info: *const Info, language: *const [4]u8) Localized {
    const data = info.data;
    const gsub: i64 = find_table(data, info.start, "GSUB") orelse return .none;
    const major_version = ushort(data, gsub);
    if (major_version != 1) return .none;
    const scripts = gsub + ushort(data, gsub + 4);
    const features = gsub + ushort(data, gsub + 6);
    const lookups = gsub + ushort(data, gsub + 8);
    const script = record_named(data, scripts, scripts, script_han) orelse return .none;
    const languages = script + 2;
    const system = record_named(data, languages, script, language) orelse return .none;
    var indices: [localized_subtables_max]u16 = undefined;
    const count = localized_lookups(data, system, features, &indices);
    const in_the_lists_order = std.sort.asc(u16);
    std.mem.sort(u16, indices[0..count], {}, in_the_lists_order);
    var localized: Localized = .{};
    for (indices[0..count]) |index| {
        const lookup = lookups + ushort(data, lookups + 2 + 2 * @as(i64, index));
        localized_subtables(data, lookup, index, &localized);
    }
    return localized;
}

/// The table a list at `list` (a count, then records of a tag and a 16-bit offset from
/// `base`) names `tag`; null for none.
fn record_named(data: []const u8, list: i64, base: i64, tag: *const [4]u8) ?i64 {
    assert(list >= base);
    const count = ushort(data, list);
    for (0..count) |i| {
        const record = list + 2 + 6 * @as(i64, @intCast(i));
        if (tag_at(data, record, tag)) return base + ushort(data, record + 4);
    }
    return null;
}

/// The lookups language system `system`'s 'locl' features name (its feature indices
/// into the feature list at `features`), into `indices`, as many as it holds: how many.
fn localized_lookups(
    data: []const u8,
    system: i64,
    features: i64,
    indices: *[localized_subtables_max]u16,
) u32 {
    assert(system >= 0);
    var count: u32 = 0;
    const feature_count = ushort(data, system + 4);
    for (0..feature_count) |i| {
        const index = ushort(data, system + 6 + 2 * @as(i64, @intCast(i)));
        const record = features + 2 + 6 * @as(i64, index);
        if (!tag_at(data, record, feature_localized)) continue;
        const feature = features + ushort(data, record + 4);
        for (0..ushort(data, feature + 2)) |k| {
            if (count == indices.len) return count;
            indices[count] = ushort(data, feature + 4 + 2 * @as(i64, @intCast(k)));
            count += 1;
        }
    }
    assert(count <= indices.len);
    return count;
}

/// Lookup `index`'s single substitution subtables, at `lookup`, added to `localized`
/// while it has room; any other kind of lookup adds none.
fn localized_subtables(data: []const u8, lookup: i64, index: u32, localized: *Localized) void {
    assert(localized.count <= localized_subtables_max);
    const kind = ushort(data, lookup);
    for (0..ushort(data, lookup + 4)) |i| {
        if (localized.count == localized_subtables_max) return;
        var subtable = lookup + ushort(data, lookup + 6 + 2 * @as(i64, @intCast(i)));
        if (kind == lookup_extension) {
            if (ushort(data, subtable + 2) != lookup_single) continue;
            subtable += ulong(data, subtable + 4);
        } else if (kind != lookup_single) return;
        if (subtable < 0 or subtable > std.math.maxInt(u32)) continue;
        localized.subtables[localized.count] = @intCast(subtable);
        localized.lookups[localized.count] = index;
        localized.count += 1;
    }
}

/// Glyph `glyph` of face `info` through `localized`: each lookup in turn, the first of its
/// subtables that covers the glyph giving its substitute, by a delta or from a list.
pub fn localized_glyph(info: *const Info, localized: *const Localized, glyph: Glyph) Glyph {
    assert(localized.count <= localized_subtables_max);
    const data = info.data;
    var substituted = glyph;
    var substituted_by: ?u32 = null;
    const count = localized.count;
    for (localized.subtables[0..count], localized.lookups[0..count]) |at, lookup| {
        if (substituted_by == lookup) continue;
        const subtable: i64 = at;
        const coverage = subtable + ushort(data, subtable + 2);
        const covered = coverage_index(data, coverage, substituted) orelse continue;
        switch (ushort(data, subtable)) {
            1 => {
                const delta = short(data, subtable + 4);
                substituted +%= @bitCast(delta);
            },
            2 => {
                if (covered >= ushort(data, subtable + 4)) continue;
                substituted = ushort(data, subtable + 6 + 2 * @as(i64, covered));
            },
            else => continue,
        }
        substituted_by = lookup;
    }
    return if (substituted < info.glyph_count) substituted else glyph;
}

/// Where `glyph` is in a coverage table, or null if it isn't.
fn coverage_index(data: []const u8, table: i64, glyph: u32) ?u32 {
    assert(table >= 0);
    const format = ushort(data, table);
    const count: i64 = ushort(data, table + 2);
    var left: i64 = 0;
    var right: i64 = count - 1;
    while (left <= right) {
        const middle = middle_of(left, right);
        switch (format) {
            1 => {
                const straw = ushort(data, table + 4 + 2 * middle);
                if (glyph < straw) {
                    right = middle - 1;
                } else if (glyph > straw) {
                    left = middle + 1;
                } else {
                    return @intCast(middle);
                }
            },
            2 => {
                const record = table + 4 + 6 * middle;
                const range_start = ushort(data, record);
                const range_end = ushort(data, record + 2);
                if (glyph < range_start) {
                    right = middle - 1;
                } else if (glyph > range_end) {
                    left = middle + 1;
                } else {
                    return @as(u32, ushort(data, record + 4)) +% glyph -% range_start;
                }
            },
            else => return null,
        }
    }
    return null;
}

/// A glyph's class in a class definition table: 0 when it has none, null for a
/// format stb_truetype didn't read.
fn glyph_class(data: []const u8, table: i64, glyph: u32) ?u32 {
    assert(table >= 0);
    const format = ushort(data, table);
    if (format == 1) {
        const start: u32 = ushort(data, table + 2);
        const count: u32 = ushort(data, table + 4);
        if (glyph >= start and glyph < start + count) {
            return ushort(data, table + 6 + 2 * @as(i64, glyph - start));
        }
        return 0;
    }
    if (format != 2) return null;
    var left: i64 = 0;
    var right: i64 = @as(i64, ushort(data, table + 2)) - 1;
    while (left <= right) {
        const middle = middle_of(left, right);
        const record = table + 4 + 6 * middle;
        if (glyph < ushort(data, record)) {
            right = middle - 1;
        } else if (glyph > ushort(data, record + 2)) {
            left = middle + 1;
        } else {
            return ushort(data, record + 4);
        }
    }
    return 0;
}

/// GPOS's lookup type for pair adjustment, and the value format of an x advance alone.
const lookup_pair = 2;
const value_x_advance = 4;

/// Pair adjustments from the GPOS table: its type 2 lookups, in formats 1 (pairs) and
/// 2 (classes), when they adjust only the first glyph's advance.
fn gpos_advance(data: []const u8, offset: u32, first: u32, second: u32) i32 {
    assert(offset != 0);
    const gpos: i64 = offset;
    if (ushort(data, gpos) != 1 or ushort(data, gpos + 2) != 0) return 0;
    const lookup_list = gpos + ushort(data, gpos + 8);
    const lookup_count = ushort(data, lookup_list);
    for (0..lookup_count) |i| {
        const lookup = lookup_list + ushort(data, lookup_list + 2 + 2 * @as(i64, @intCast(i)));
        if (ushort(data, lookup) != lookup_pair) continue;
        const subtable_count = ushort(data, lookup + 4);
        for (0..subtable_count) |s| {
            const table = lookup + ushort(data, lookup + 6 + 2 * @as(i64, @intCast(s)));
            const result = pair_adjustment(data, table, first, second);
            switch (result) {
                .next => {},
                .found => |value| return value,
            }
        }
    }
    return 0;
}

const PairResult = union(enum) { next, found: i32 };

fn pair_adjustment(data: []const u8, table: i64, first: u32, second: u32) PairResult {
    assert(table >= 0);
    assert(data.len <= std.math.maxInt(u32));
    const format = ushort(data, table);
    const coverage = coverage_index(data, table + ushort(data, table + 2), first) orelse {
        return .next;
    };
    const adjusts_the_first_advance_alone =
        ushort(data, table + 4) == value_x_advance and ushort(data, table + 6) == 0;
    if (!adjusts_the_first_advance_alone) return .{ .found = 0 };
    switch (format) {
        1 => return pair_by_glyph(data, table, coverage, second),
        2 => return pair_by_class(data, table, first, second),
        else => return .{ .found = 0 },
    }
}

fn pair_by_glyph(data: []const u8, table: i64, coverage: u32, second: u32) PairResult {
    assert(table >= 0);
    const pair_set_count = ushort(data, table + 8);
    const pair_set = table + ushort(data, table + 10 + 2 * @as(i64, coverage));
    if (coverage >= pair_set_count) return .{ .found = 0 };
    var left: i64 = 0;
    var right: i64 = @as(i64, ushort(data, pair_set)) - 1;
    while (left <= right) {
        const middle = middle_of(left, right);
        const pair = pair_set + 2 + 4 * middle;
        const straw = ushort(data, pair);
        if (second < straw) {
            right = middle - 1;
        } else if (second > straw) {
            left = middle + 1;
        } else {
            return .{ .found = short(data, pair + 2) };
        }
    }
    return .next;
}

/// The kerning of a pair by its glyphs' classes: none for a class out of the table's range.
fn pair_by_class(data: []const u8, table: i64, first: u32, second: u32) PairResult {
    assert(table >= 0);
    const first_class = glyph_class(data, table + ushort(data, table + 8), first);
    const second_class = glyph_class(data, table + ushort(data, table + 10), second);
    const class1_count = ushort(data, table + 12);
    const class2_count = ushort(data, table + 14);
    const class1 = first_class orelse return .{ .found = 0 };
    const class2 = second_class orelse return .{ .found = 0 };
    if (class1 >= class1_count or class2 >= class2_count) return .{ .found = 0 };
    const records = table + 16 + 2 * (@as(i64, class1) * class2_count);
    return .{ .found = short(data, records + 2 * @as(i64, class2)) };
}

/// Where a TrueType glyph's outline is, or null for an empty or missing one.
fn glyf_offset(info: *const Info, tables: *const Glyf, glyph: u32) ?i64 {
    assert(tables.glyf != 0);
    assert(tables.loca != 0);
    if (glyph >= info.glyph_count) return null;
    const loca: i64 = tables.loca;
    const glyf: i64 = tables.glyf;
    const g: i64 = glyph;
    var g1: i64 = undefined;
    var g2: i64 = undefined;
    if (tables.loc_format == .short) {
        const at = loca + g * loca_short_bytes;
        g1 = glyf + @as(i64, ushort(info.data, at)) * 2;
        g2 = glyf + @as(i64, ushort(info.data, at + loca_short_bytes)) * 2;
    } else {
        const at = loca + g * loca_long_bytes;
        g1 = glyf + ulong(info.data, at);
        g2 = glyf + ulong(info.data, at + loca_long_bytes);
    }
    assert(g1 >= 0);
    return if (g1 == g2) null else g1;
}

const GlyphBox = struct {
    x0: i32 = 0,
    y0: i32 = 0,
    x1: i32 = 0,
    y1: i32 = 0,

    const of_a_space: GlyphBox = .{};
};

/// A glyph's bounds in font units: TrueType's from its header, CFF's by drawing it.
fn glyph_box(info: *const Info, glyph: u32) GlyphBox {
    switch (info.outlines) {
        .cff => |*font| {
            var c: cff.Context = .{ .out = .{ .bounds = null } };
            if (!cff.run(font, glyph, &c)) return .{};
            const box = c.out.bounds orelse return .of_a_space;
            return .{ .x0 = box.min_x, .y0 = box.min_y, .x1 = box.max_x, .y1 = box.max_y };
        },
        .truetype => |*tables| {
            const g = glyf_offset(info, tables, glyph) orelse return .{};
            assert(g >= 0);
            return .{
                .x0 = short(info.data, g + 2),
                .y0 = short(info.data, g + 4),
                .x1 = short(info.data, g + 6),
                .y1 = short(info.data, g + 8),
            };
        },
    }
}

/// The most vertices a glyph is read with when its reader has no limit of its own: a simple
/// glyph's most, one for each point and two for each contour.
const glyph_vertices_most: u32 = 3 * glyph_points_max;
/// The most points a vertex is made from: a curve's, off it and on it.
const points_a_vertex_most: u64 = 2;

/// A glyph's outline, allocated from `alloc` for the caller. Empty for a glyph with none, a
/// damaged one, or one of more than `vertices_max` vertices, refused before its points.
pub fn glyph_shape(
    info: *const Info,
    alloc: std.mem.Allocator,
    glyph: Glyph,
    vertices_max: u32,
) Error![]Vertex {
    assert(vertices_max > 0);
    switch (info.outlines) {
        .cff => |*font| {
            var counting: cff.Context = .{ .out = .{ .bounds = null } };
            if (!cff.run(font, glyph, &counting)) return &.{};
            if (counting.vertex_count > vertices_max) return &.{};
            const vertices = try alloc.alloc(Vertex, counting.vertex_count);
            errdefer alloc.free(vertices);
            var drawing: cff.Context = .{ .out = .{ .vertices = vertices } };
            if (!cff.run(font, glyph, &drawing)) {
                alloc.free(vertices);
                return &.{};
            }
            assert(drawing.vertex_count == counting.vertex_count);
            return vertices;
        },
        .truetype => |*tables| {
            var drawn: Drawn = .{};
            defer drawn.points.deinit(alloc);
            errdefer drawn.vertices.deinit(alloc);
            try glyph_shape_truetype(info, tables, alloc, glyph, vertices_max, &drawn);
            assert(drawn.vertices.items.len <= vertices_max);
            return drawn.vertices.toOwnedSlice(alloc);
        },
    }
}

/// An outline being read: its vertices, and the points they were made from, numbered in the
/// order they're read, which a composite's components may be placed by.
const Drawn = struct {
    vertices: std.ArrayList(Vertex) = .empty,
    points: std.ArrayList([2]i16) = .empty,
    /// How many points were read, those let go of since among them.
    points_read: u64 = 0,

    /// How many vertices and points were read before a place in it.
    const Mark = struct { vertices: u32, points: u32 };

    fn mark(drawn: *const Drawn) Mark {
        return .{
            .vertices = @intCast(drawn.vertices.items.len),
            .points = @intCast(drawn.points.items.len),
        };
    }

    /// What was read after `kept` let go of.
    fn rewind(drawn: *Drawn, kept: Mark) void {
        assert(kept.points <= drawn.points.items.len);
        drawn.vertices.shrinkRetainingCapacity(kept.vertices);
        drawn.points.shrinkRetainingCapacity(kept.points);
    }

    /// Point `number` of those read from `first` to `end`; null for none such.
    fn point(drawn: *const Drawn, first: u32, end: u32, number: u32) ?[2]i16 {
        assert(first <= end);
        assert(end <= drawn.points.items.len);
        return if (number < end - first) drawn.points.items[first + number] else null;
    }
};

/// A component of a composite glyph (OpenType, 'glyf'): its glyph, its scale as xscale,
/// scale01, scale10 and yscale, and where it goes.
const Component = struct {
    glyph: u32,
    scale: [4]f32,
    placing: Placing,

    /// Moved by an offset; or its own point of a number put on the composite's of another.
    const Placing = union(enum) {
        offset: [2]f32,
        matched: struct { composite: u16, own: u16 },
    };
};

/// A composite glyph being read: where its next component is, what was read before it, and
/// the component in hand, with what was read before that.
const Frame = struct {
    at: i64,
    more: bool,
    before: Drawn.Mark,
    component: Component = undefined,
    before_component: Drawn.Mark = undefined,

    /// The component in hand, read whole, scaled and moved where it goes: left out where it's
    /// placed by a point there isn't.
    fn place(frame: *const Frame, drawn: *Drawn) void {
        const from = frame.before_component;
        assert(frame.before.points <= from.points);
        const end = drawn.mark();
        const scale = frame.component.scale;
        const offset = switch (frame.component.placing) {
            .offset => |offset| offset,
            .matched => |numbers| offset: {
                const to = drawn.point(frame.before.points, from.points, numbers.composite) orelse
                    return drawn.rewind(from);
                const own = drawn.point(from.points, end.points, numbers.own) orelse
                    return drawn.rewind(from);
                const scaled = transformed(scale, own);
                break :offset .{
                    @as(f32, @floatFromInt(to[0])) - scaled[0],
                    @as(f32, @floatFromInt(to[1])) - scaled[1],
                };
            },
        };
        for (drawn.vertices.items[from.vertices..]) |*v| {
            v.x, v.y = placed_at(scale, offset, .{ v.x, v.y });
            v.cx, v.cy = placed_at(scale, offset, .{ v.cx, v.cy });
        }
        for (drawn.points.items[from.points..]) |*point| {
            point.* = placed_at(scale, offset, point.*);
        }
    }
};

/// Where a component's `scale` and `offset` take `point` (OpenType, 'glyf'), to the nearest
/// unit.
fn placed_at(scale: [4]f32, offset: [2]f32, point: [2]i16) [2]i16 {
    const x, const y = transformed(scale, point);
    return .{ to_short(@round(x + offset[0])), to_short(@round(y + offset[1])) };
}

/// Where a component's `scale` takes `point` (OpenType, 'glyf').
fn transformed(scale: [4]f32, point: [2]i16) [2]f32 {
    const x: f32 = @floatFromInt(point[0]);
    const y: f32 = @floatFromInt(point[1]);
    return .{ scale[0] * x + scale[2] * y, scale[1] * x + scale[3] * y };
}

/// A TrueType glyph's outline, simple or composite, or none past `vertices_max` vertices or the
/// points those take.
fn glyph_shape_truetype(
    info: *const Info,
    tables: *const Glyf,
    alloc: std.mem.Allocator,
    glyph: u32,
    vertices_max: u32,
    drawn: *Drawn,
) Error!void {
    const nothing = drawn.mark();
    assert(nothing.vertices == 0);
    const g = glyf_offset(info, tables, glyph) orelse return;
    const contours = short(info.data, g);
    if (contours > 0) {
        switch (try simple_glyph(info.data, alloc, g, vertices_max, drawn)) {
            .read => {},
            .too_many => drawn.rewind(nothing),
        }
        return;
    }
    if (contours == 0) return;
    var frames: [composite_depth_max]Frame = undefined;
    frames[0] = .{ .at = g + 10, .more = true, .before = nothing };
    var depth: u32 = 1;
    const component_bytes_least = 4;
    const components_most = info.data.len / component_bytes_least;
    const composites_finished_most = composite_depth_max;
    for (0..components_most + composites_finished_most) |_| {
        const frame = &frames[depth - 1];
        if (!frame.more) {
            depth -= 1;
            if (depth == 0) break;
            frames[depth - 1].place(drawn);
            continue;
        }
        frame.component = read_component(info.data, frame);
        frame.before_component = drawn.mark();
        const child = glyf_offset(info, tables, frame.component.glyph) orelse continue;
        const child_contours = short(info.data, child);
        if (child_contours < 0 and depth < composite_depth_max) {
            const before = frame.before_component;
            frames[depth] = .{ .at = child + 10, .more = true, .before = before };
            depth += 1;
        } else if (child_contours > 0) {
            switch (try simple_glyph(info.data, alloc, child, vertices_max, drawn)) {
                .read => frame.place(drawn),
                .too_many => return drawn.rewind(nothing),
            }
        }
    }
    const uses_its_components_over_and_over = depth > 0;
    if (uses_its_components_over_and_over) return drawn.rewind(nothing);
    assert(frames[0].at > g);
}

/// A component's flags (OpenType, 'glyf').
const component_words = 1 << 0;
const component_offsets = 1 << 1;
const component_scale = 1 << 3;
const component_more = 1 << 5;
const component_scale_x_y = 1 << 6;
const component_two_by_two = 1 << 7;
const component_offset_scaled = 1 << 11;
const component_offset_unscaled = 1 << 12;

/// The component whose record is at `frame.at`, which goes to the next one's.
fn read_component(data: []const u8, frame: *Frame) Component {
    assert(frame.more);
    const flags: u16 = ushort(data, frame.at);
    const arguments_at = frame.at + 4;
    const arguments_bytes: u8 = if (flags & component_words != 0) 4 else 2;
    var scale: [4]f32 = .{ 1, 0, 0, 1 };
    const component_end =
        read_component_scale(data, flags, arguments_at + arguments_bytes, &scale);
    const component: Component = .{
        .glyph = ushort(data, frame.at + 2),
        .scale = scale,
        .placing = read_placing(data, flags, arguments_at, scale),
    };
    frame.more = flags & component_more != 0;
    frame.at = component_end;
    assert(frame.at > arguments_at);
    return component;
}

/// Where a component's two arguments at `at` put it (OpenType, 'glyf'): the numbers of two
/// points, unsigned, or an offset, signed, of the composite's units or the component's own.
fn read_placing(data: []const u8, flags: u16, at: i64, scale: [4]f32) Component.Placing {
    assert(at > 0);
    const words = flags & component_words != 0;
    if (flags & component_offsets == 0) return .{ .matched = .{
        .composite = if (words) ushort(data, at) else byte_at(data, at),
        .own = if (words) ushort(data, at + 2) else byte_at(data, at + 1),
    } };
    const right: i16 = if (words) short(data, at) else @as(i8, @bitCast(byte_at(data, at)));
    const up: i16 = if (words) short(data, at + 2) else @as(i8, @bitCast(byte_at(data, at + 1)));
    const units_said = flags & (component_offset_scaled | component_offset_unscaled);
    const own_units = units_said == component_offset_scaled;
    const no_scale = [4]f32{ 1, 0, 0, 1 };
    return .{ .offset = transformed(if (own_units) scale else no_scale, .{ right, up }) };
}

fn read_component_scale(data: []const u8, flags: u16, start: i64, scale: *[4]f32) i64 {
    assert(start >= 0);
    var at = start;
    if (flags & component_scale != 0) {
        scale[0] = f2dot14(data, at);
        scale[3] = scale[0];
        at += 2;
    } else if (flags & component_scale_x_y != 0) {
        scale[0] = f2dot14(data, at);
        scale[3] = f2dot14(data, at + 2);
        at += 4;
    } else if (flags & component_two_by_two != 0) {
        for (0..4) |i| scale[i] = f2dot14(data, at + 2 * @as(i64, @intCast(i)));
        at += 8;
    }
    assert(at >= start);
    return at;
}

fn f2dot14(data: []const u8, at: i64) f32 {
    assert(at >= 0);
    const value: f32 = @floatFromInt(short(data, at));
    return value / 16384.0;
}

/// A coordinate to 16 bits, toward zero as C converts, wrapping as C's short did.
fn to_short(value: f32) i16 {
    const whole = cff.to_int(value);
    assert(@abs(@as(f64, @floatFromInt(whole))) <= @abs(@as(f64, value)) or std.math.isNan(value));
    return @truncate(whole);
}

/// The points of a simple glyph, read into arrays.
const Points = struct { flags: []const u8, xs: []const i16, ys: []const i16 };

/// Whether a simple glyph's outline was read, or refused for more vertices than asked.
const Simple = enum { read, too_many };

/// A simple glyph's points, on and off the curve, made moves, lines and quadratic curves at
/// the end of `drawn`: none once those could pass `vertices_max`, or the points read all it takes.
fn simple_glyph(
    data: []const u8,
    alloc: std.mem.Allocator,
    g: i64,
    vertices_max: u32,
    drawn: *Drawn,
) Error!Simple {
    const contours: u32 = @intCast(short(data, g));
    assert(contours > 0);
    assert(g >= 0);
    const end_points = g + 10;
    const after_ends = end_points + @as(i64, contours) * 2;
    const point_count = @as(u32, ushort(data, after_ends - 2)) + 1;
    assert(point_count <= glyph_points_max);
    const vertices_most = point_count + 2 * contours;
    const list = &drawn.vertices;
    if (@as(u64, list.items.len) + vertices_most > vertices_max) return .too_many;
    drawn.points_read += point_count;
    if (drawn.points_read > points_a_vertex_most * vertices_max) return .too_many;
    const flags = try alloc.alloc(u8, point_count);
    defer alloc.free(flags);
    const coordinates = try alloc.alloc(i16, point_count * 2);
    defer alloc.free(coordinates);
    const xs = coordinates[0..point_count];
    const ys = coordinates[point_count..];
    const instruction_bytes = ushort(data, after_ends);
    var at = after_ends + 2 + instruction_bytes;
    at = read_flags(data, at, flags);
    at = read_coordinates(data, at, flags, xs, .{ .short = 2, .same_or_positive = 16 });
    _ = read_coordinates(data, at, flags, ys, .{ .short = 4, .same_or_positive = 32 });
    try list.ensureUnusedCapacity(alloc, vertices_most);
    const points: Points = .{ .flags = flags, .xs = xs, .ys = ys };
    const made = points_to_vertices(data, end_points, &points, list.unusedCapacitySlice());
    assert(made <= vertices_most);
    list.items.len += made;
    assert(list.items.len <= vertices_max);
    try drawn.points.ensureUnusedCapacity(alloc, point_count);
    for (xs, ys) |x, y| drawn.points.appendAssumeCapacity(.{ x, y });
    return .read;
}

/// Each point's flags: a repeat flag lets one byte stand for a run of points.
fn read_flags(data: []const u8, start: i64, flags: []u8) i64 {
    assert(flags.len > 0);
    var at = start;
    var repeat: u8 = 0;
    var current: u8 = 0;
    for (flags) |*flag| {
        if (repeat == 0) {
            current = byte_at(data, at);
            at += 1;
            if (current & 8 != 0) {
                repeat = byte_at(data, at);
                at += 1;
            }
        } else {
            repeat -= 1;
        }
        flag.* = current;
    }
    assert(at >= start);
    return at;
}

/// Which flag bits say a coordinate is one byte, and its sign or that it repeats.
const CoordinateBits = struct { short: u8, same_or_positive: u8 };

/// One axis of the points: each a change from the one before, of one byte, two, or
/// none. Kept to 16 bits, as stb_truetype kept them.
fn read_coordinates(
    data: []const u8,
    start: i64,
    flags: []const u8,
    values: []i16,
    bits: CoordinateBits,
) i64 {
    assert(flags.len == values.len);
    assert(bits.short != bits.same_or_positive);
    var at = start;
    var running: i32 = 0;
    for (flags, values) |flag, *out| {
        if (flag & bits.short != 0) {
            const delta: i32 = byte_at(data, at);
            at += 1;
            running +%= if (flag & bits.same_or_positive != 0) delta else -delta;
        } else if (flag & bits.same_or_positive == 0) {
            running +%= short(data, at);
            at += 2;
        }
        out.* = @truncate(running);
    }
    assert(at >= start);
    return at;
}

/// The state of `points_to_vertices` as it walks a glyph's points.
const Walk = struct {
    made: u32 = 0,
    was_off: bool = false,
    start_off: bool = false,
    sx: i32 = 0,
    sy: i32 = 0,
    cx: i32 = 0,
    cy: i32 = 0,
    scx: i32 = 0,
    scy: i32 = 0,

    /// Adds a vertex; one past the room a whole glyph's need, as a damaged one's, is lost.
    fn add(walk: *Walk, out: []Vertex, kind: Vertex.Kind, xy: [4]i32) void {
        assert(walk.made <= out.len);
        if (walk.made >= out.len) return;
        out[walk.made] = .{
            .kind = kind,
            .x = @truncate(xy[0]),
            .y = @truncate(xy[1]),
            .cx = @truncate(xy[2]),
            .cy = @truncate(xy[3]),
        };
        walk.made += 1;
        assert(walk.made <= out.len);
    }

    /// Back to the contour's start, by a line or, from off the curve, a curve.
    fn close(walk: *Walk, out: []Vertex) void {
        assert(walk.made <= out.len);
        const made_before = walk.made;
        defer assert(walk.made <= made_before + 2);
        if (walk.start_off) {
            if (walk.was_off) {
                const mx = (walk.cx + walk.scx) >> 1;
                const my = (walk.cy + walk.scy) >> 1;
                walk.add(out, .curve, .{ mx, my, walk.cx, walk.cy });
            }
            walk.add(out, .curve, .{ walk.sx, walk.sy, walk.scx, walk.scy });
        } else if (walk.was_off) {
            walk.add(out, .curve, .{ walk.sx, walk.sy, walk.cx, walk.cy });
        } else {
            walk.add(out, .line, .{ walk.sx, walk.sy, 0, 0 });
        }
    }
};

/// Turns points on and off the curve into moves, lines and curves, two off it in a row with
/// one on it halfway between them. Returns how many vertices it made.
fn points_to_vertices(data: []const u8, end_points: i64, points: *const Points, out: []Vertex) u32 {
    const n: u32 = @intCast(points.flags.len);
    assert(n > 0);
    var walk: Walk = .{};
    var next_move: u32 = 0;
    var contour: i64 = 0;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const on = points.flags[i] & 1 != 0;
        const x: i32 = points.xs[i];
        const y: i32 = points.ys[i];
        if (next_move == i) {
            if (i != 0) walk.close(out);
            i = start_contour(&walk, points, i, out);
            next_move = @as(u32, ushort(data, end_points + contour * 2)) + 1;
            contour += 1;
        } else if (!on) {
            if (walk.was_off) {
                const middle = [4]i32{ (walk.cx + x) >> 1, (walk.cy + y) >> 1, walk.cx, walk.cy };
                walk.add(out, .curve, middle);
            }
            walk.cx = x;
            walk.cy = y;
            walk.was_off = true;
        } else {
            if (walk.was_off) {
                walk.add(out, .curve, .{ x, y, walk.cx, walk.cy });
            } else {
                walk.add(out, .line, .{ x, y, 0, 0 });
            }
            walk.was_off = false;
        }
    }
    walk.close(out);
    assert(walk.made <= out.len);
    return walk.made;
}

/// Starts a contour at point `i`, or for one off the curve at the next point, or halfway to
/// one also off; past the last point, zeros stand for it. Returns the last point used.
fn start_contour(walk: *Walk, points: *const Points, i: u32, out: []Vertex) u32 {
    const n: u32 = @intCast(points.flags.len);
    assert(i < n);
    const x: i32 = points.xs[i];
    const y: i32 = points.ys[i];
    var last = i;
    walk.start_off = points.flags[i] & 1 == 0;
    if (walk.start_off) {
        walk.scx = x;
        walk.scy = y;
        const has_next = i + 1 < n;
        const next_on = has_next and points.flags[i + 1] & 1 != 0;
        const nx: i32 = if (has_next) points.xs[i + 1] else 0;
        const ny: i32 = if (has_next) points.ys[i + 1] else 0;
        if (!next_on) {
            walk.sx = (x + nx) >> 1;
            walk.sy = (y + ny) >> 1;
        } else {
            walk.sx = nx;
            walk.sy = ny;
            last = i + 1;
        }
    } else {
        walk.sx = x;
        walk.sy = y;
    }
    walk.add(out, .move, .{ walk.sx, walk.sy, 0, 0 });
    walk.was_off = false;
    assert(last <= i + 1);
    return last;
}

/// A glyph's bitmap: coverage, a byte a pixel, row after row, or null for a glyph that
/// draws nothing. `x_offset` and `y_offset` place its top left from the pen.
pub const Bitmap = struct {
    pixels: ?[]u8,
    width: i32,
    height: i32,
    x_offset: i32,
    y_offset: i32,
};

/// A glyph that draws nothing, at the pen.
const no_bitmap: Bitmap = .{
    .pixels = null,
    .width = 0,
    .height = 0,
    .x_offset = 0,
    .y_offset = 0,
};

/// Draws glyph `glyph` at `scale`, its pixels allocated from `alloc` for the caller, in a
/// bitmap holding every line of its outline, whatever box the font gives it.
pub fn glyph_bitmap(
    info: *const Info,
    alloc: std.mem.Allocator,
    scale: f32,
    glyph: Glyph,
) Error!Bitmap {
    assert(scale > 0);
    assert(std.math.isFinite(scale));
    const vertices = try glyph_shape(info, alloc, glyph, glyph_vertices_most);
    defer alloc.free(vertices);
    const flat = try outline.flatten(alloc, vertices, scale);
    defer flat.free(alloc);
    var bitmap = outline_box(flat.points);
    const has_no_pixels = bitmap.width <= 0 or bitmap.height <= 0;
    if (has_no_pixels) return bitmap;
    bitmap.pixels = try draw_outline(alloc, &flat, &bitmap);
    return bitmap;
}

/// The bitmap holding every point of a glyph's lines, placed from the pen in whole pixels:
/// none for no lines, or for a damaged glyph's reaching past `bitmap_side_max`.
fn outline_box(points: []const raster.Point) Bitmap {
    if (points.len == 0) return no_bitmap;
    const inf = std.math.inf(f32);
    var least: raster.Point = .{ .x = inf, .y = inf };
    var most: raster.Point = .{ .x = -inf, .y = -inf };
    for (points) |at| {
        least = .{ .x = @min(least.x, at.x), .y = @min(least.y, at.y) };
        most = .{ .x = @max(most.x, at.x), .y = @max(most.y, at.y) };
    }
    const x0 = pixel_side(@floor(least.x)) orelse return no_bitmap;
    const y0 = pixel_side(@floor(least.y)) orelse return no_bitmap;
    const x1 = pixel_side(@ceil(most.x)) orelse return no_bitmap;
    const y1 = pixel_side(@ceil(most.y)) orelse return no_bitmap;
    const width = x1 - x0;
    const height = y1 - y0;
    if (width > bitmap_side_max or height > bitmap_side_max) return no_bitmap;
    assert(width >= 0);
    assert(height >= 0);
    return .{ .pixels = null, .width = width, .height = height, .x_offset = x0, .y_offset = y0 };
}

/// A point of a glyph's lines, in pixels from the pen, in its bitmap `box`, from its
/// top left: within it, as the box holds every point (`outline_box`).
fn in_box(at: raster.Point, box: *const Bitmap) raster.Point {
    const placed: raster.Point = .{
        .x = at.x - @as(f32, @floatFromInt(box.x_offset)),
        .y = at.y - @as(f32, @floatFromInt(box.y_offset)),
    };
    assert(placed.x >= 0);
    assert(placed.x <= @as(f32, @floatFromInt(box.width)));
    assert(placed.y >= 0);
    assert(placed.y <= @as(f32, @floatFromInt(box.height)));
    return placed;
}

/// A glyph's lines, `flat`, filled by the nonzero rule into the pixels of `box`, allocated
/// from `alloc`: none clipped, and drawn whole, on no page's time.
fn draw_outline(
    alloc: std.mem.Allocator,
    flat: *const outline.Flat,
    box: *const Bitmap,
) Error![]u8 {
    assert(box.width > 0);
    assert(box.height > 0);
    const width: u32 = @intCast(box.width);
    const height: u32 = @intCast(box.height);
    const pixels = try alloc.alloc(u8, width * height);
    errdefer alloc.free(pixels);
    @memset(pixels, 0);
    const lines_most = flat.points.len;
    const room = try alloc.alloc(raster.Edge, lines_most);
    defer alloc.free(room);
    var budget: Budget = .unlimited;
    var shape: raster.Shape = .init(room, width, height, &budget);
    var start: u32 = 0;
    for (flat.contour_lengths) |length| {
        const contour = flat.points[start..][0..length];
        start += length;
        if (length == 0) continue;
        var previous = contour[length - 1];
        for (contour) |point| {
            shape.line(in_box(previous, box), in_box(point, box));
            previous = point;
        }
    }
    const cell_bytes = @sizeOf(f32);
    const band_rows = div_ceil(u32, height, cell_bytes);
    const row_bytes_most_past_the_bitmap = cell_bytes - 1;
    assert(band_rows * cell_bytes <= height + row_bytes_most_past_the_bitmap);
    var cells: raster.Raster = try .init(alloc, width, band_rows);
    defer cells.deinit(alloc);
    cells.resize(width, height);
    var capture: raster.Capture = .{ .bytes = pixels, .width = width };
    cells.draw(&shape, .nonzero, .stored, &capture);
    const every_line_was_held = shape.over == null;
    assert(every_line_was_held);
    assert(cells.between_shapes());
    return pixels;
}

/// The pixels the font's own box for a glyph touches at `scale`, as stb_truetype rounded
/// them: a capital's height is measured by it, and a glyph that can't be drawn placed.
pub fn glyph_bitmap_box(info: *const Info, scale: f32, glyph: Glyph) Bitmap {
    assert(scale > 0);
    assert(std.math.isFinite(scale));
    return box_in_pixels(glyph_box(info, glyph), scale);
}

/// A glyph's box, in font units up from the baseline, as pixels down from the pen at `scale`:
/// none for a damaged glyph's, reaching past `bitmap_side_max`.
fn box_in_pixels(box: GlyphBox, scale: f32) Bitmap {
    assert(scale > 0);
    const left: f32 = @floatFromInt(box.x0);
    const right: f32 = @floatFromInt(box.x1);
    const top = -@as(f32, @floatFromInt(box.y1));
    const bottom = -@as(f32, @floatFromInt(box.y0));
    const x0 = pixel_side(@floor(left * scale)) orelse return no_bitmap;
    const y0 = pixel_side(@floor(top * scale)) orelse return no_bitmap;
    const x1 = pixel_side(@ceil(right * scale)) orelse return no_bitmap;
    const y1 = pixel_side(@ceil(bottom * scale)) orelse return no_bitmap;
    const width = x1 - x0;
    const height = y1 - y0;
    if (width > bitmap_side_max or height > bitmap_side_max) return no_bitmap;
    return .{ .pixels = null, .width = width, .height = height, .x_offset = x0, .y_offset = y0 };
}

/// A side of a glyph's box, in whole pixels from the pen; null when it lies further
/// than `bitmap_side_max` (or isn't a number), where no glyph of a working font reaches.
fn pixel_side(whole: f32) ?i32 {
    if (!(@abs(whole) <= bitmap_side_max)) return null;
    return @intFromFloat(whole);
}

/// A TrueType font made in memory for tests: the tables `init` needs, character 'A'
/// mapped to glyph 1, and `glyphs` as the glyf table's glyphs, the first glyph 0.
pub fn test_font(alloc: std.mem.Allocator, glyphs: []const []const u8) ![]u8 {
    assert(glyphs.len > 1);
    assert(glyphs.len < 256);
    const tags = [_]*const [4]u8{ "cmap", "glyf", "head", "hhea", "hmtx", "loca", "maxp" };
    var tables: [tags.len]std.ArrayList(u8) = @splat(.empty);
    defer for (&tables) |*t| t.deinit(alloc);
    const count: u16 = @intCast(glyphs.len);
    const map_at = 12;
    const byte_map_length = 262;
    const byte_map_glyphs_at = map_at + 6;
    var cmap_bytes: [map_at + byte_map_length]u8 = @splat(0);
    std.mem.writeInt(u16, cmap_bytes[2..4], 1, .big);
    std.mem.writeInt(u32, cmap_bytes[8..12], map_at, .big);
    std.mem.writeInt(u16, cmap_bytes[14..16], byte_map_length, .big);
    cmap_bytes[byte_map_glyphs_at + 'A'] = 1;
    try tables[0].appendSlice(alloc, &cmap_bytes);
    var locations: std.ArrayList(u8) = .empty;
    defer locations.deinit(alloc);
    for (glyphs) |g| {
        var offset: [4]u8 = undefined;
        std.mem.writeInt(u32, &offset, @intCast(tables[1].items.len), .big);
        try tables[5].appendSlice(alloc, &offset);
        try tables[1].appendSlice(alloc, g);
    }
    var last: [4]u8 = undefined;
    std.mem.writeInt(u32, &last, @intCast(tables[1].items.len), .big);
    try tables[5].appendSlice(alloc, &last);
    var head: [54]u8 = @splat(0);
    const units_an_em = 1000;
    std.mem.writeInt(u16, head[18..20], units_an_em, .big);
    const long: u16 = @backingInt(LocaFormat.long);
    std.mem.writeInt(u16, head[head_index_to_loc_format_at..][0..2], long, .big);
    try tables[2].appendSlice(alloc, &head);
    var hhea: [36]u8 = @splat(0);
    std.mem.writeInt(i16, hhea[4..6], 800, .big);
    std.mem.writeInt(i16, hhea[6..8], -200, .big);
    std.mem.writeInt(u16, hhea[34..36], count, .big);
    try tables[3].appendSlice(alloc, &hhea);
    for (glyphs) |_| try tables[4].appendSlice(alloc, &.{ 0x01, 0xf4, 0, 0 });
    var maxp: [6]u8 = .{ 0, 0, 0x50, 0, 0, 0 };
    std.mem.writeInt(u16, maxp[4..6], count, .big);
    try tables[6].appendSlice(alloc, &maxp);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var header: [12]u8 = .{ 0, 1, 0, 0, 0, tags.len, 0, 0, 0, 0, 0, 0 };
    try out.appendSlice(alloc, &header);
    var at: u32 = 12 + 16 * tags.len;
    for (tags, tables) |tag, t| {
        var record: [16]u8 = @splat(0);
        @memcpy(record[0..4], tag);
        std.mem.writeInt(u32, record[8..12], at, .big);
        std.mem.writeInt(u32, record[12..16], @intCast(t.items.len), .big);
        try out.appendSlice(alloc, &record);
        at += @intCast(t.items.len);
    }
    for (tables) |t| try out.appendSlice(alloc, t.items);
    assert(out.items.len == at);
    return out.toOwnedSlice(alloc);
}

/// A composite glyph of `count` copies of glyph `component`, each moved a little.
pub fn test_composite(alloc: std.mem.Allocator, component: u16, count: u32) ![]u8 {
    assert(count > 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &.{ 0xff, 0xff, 0, 0, 0, 0, 0, 100, 0, 100 });
    for (0..count) |i| {
        const more: u8 = if (i + 1 < count) component_more else 0;
        const flags = component_offsets | more;
        const glyph: [2]u8 = @bitCast(std.mem.nativeToBig(u16, component));
        const right_and_up = [_]u8{ 1, 1 };
        try out.appendSlice(alloc, &.{ 0, flags, glyph[0], glyph[1] });
        try out.appendSlice(alloc, &right_and_up);
    }
    assert(out.items.len == 10 + 6 * count);
    return out.toOwnedSlice(alloc);
}

test "a composite is read up to the vertices asked for, and past them is none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const triangle = try test_triangle(alloc, .{ 0, 0, 100, 100 }, 0);
    const two = try test_composite(alloc, 1, 2);
    const info = init(try test_font(alloc, &.{ "", triangle, two })).?;
    const triangle_vertices = 4;
    const triangle_vertices_most = 3 + 2 * 1;
    const asked = triangle_vertices + triangle_vertices_most;
    const both = try glyph_shape(&info, alloc, 2, asked);
    try std.testing.expectEqual(2 * triangle_vertices, both.len);
    const none = try glyph_shape(&info, alloc, 2, asked - 1);
    try std.testing.expectEqual(0, none.len);
}

test "a glyph's components are read up to the points its vertices take, those left out too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const more = component_more;
    const first = test_component(component_offsets | more, 1, .{ 0, 0 });
    const on_a_point_there_is_not = test_component(more, 1, .{ 99, 0 });
    const left_out: [1000][first.len]u8 = @splat(on_a_point_there_is_not);
    const last = test_component(component_offsets, 1, .{ 0, 0 });
    const info = init(try test_font(alloc, &.{
        "",
        try test_triangle(alloc, .{ 0, 0, 100, 100 }, 0),
        try std.mem.concat(alloc, u8, &.{
            &test_composite_head, &first, std.mem.sliceAsBytes(&left_out), &last,
        }),
    })).?;
    const triangle_points = 3;
    const triangle_vertices = 4;
    const all_read = (left_out.len + 2) * triangle_points;
    const both = try glyph_shape(&info, alloc, 2, all_read / points_a_vertex_most);
    try std.testing.expectEqual(2 * triangle_vertices, both.len);
    const none = try glyph_shape(&info, alloc, 2, all_read / points_a_vertex_most - 1);
    try std.testing.expectEqual(0, none.len);
    var drawn: Drawn = .{};
    const asked = 100;
    try glyph_shape_truetype(&info, &info.outlines.truetype, alloc, 2, asked, &drawn);
    try std.testing.expect(drawn.points_read <= asked * points_a_vertex_most + triangle_points);
}

/// A test's component record of glyph `glyph`, half its size, `arguments` a byte each.
fn test_component(flags: u16, glyph: u8, arguments: [2]u8) [8]u8 {
    const half = [_]u8{ 0x20, 0x00 };
    const all: [2]u8 = @bitCast(std.mem.nativeToBig(u16, flags | component_scale));
    return all ++ [_]u8{ 0, glyph } ++ arguments ++ half;
}

/// What starts a test's composite glyph: no contours of its own, and its box.
const test_composite_head = [_]u8{ 0xff, 0xff } ++ @as([8]u8, @splat(0));

test "a component is scaled once, its offset in the composite's units or, asked, in its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const right_40_up_20 = .{ 40, 20 };
    const placed = test_component(component_offsets, 1, right_40_up_20);
    const in_its_own = component_offsets | component_offset_scaled;
    const placed_scaled = test_component(in_its_own, 1, right_40_up_20);
    const in_both = in_its_own | component_offset_unscaled;
    const placed_in_both = test_component(in_both, 1, right_40_up_20);
    const info = init(try test_font(alloc, &.{
        "",
        try test_triangle(alloc, .{ 0, 0, 100, 100 }, 0),
        &(test_composite_head ++ placed),
        &(test_composite_head ++ placed_scaled),
        &(test_composite_head ++ placed_in_both),
    })).?;
    const corners = [_][2]i16{ .{ 40, 20 }, .{ 20, 10 }, .{ 40, 20 } };
    for ([_]Glyph{ 2, 3, 4 }, corners) |glyph, corner| {
        const half = try glyph_shape(&info, alloc, glyph, glyph_vertices_most);
        try expect_half_triangle(corner, half);
    }
}

test "an offset in a turned component's units is turned with it" {
    const quarter_turn_left = [4]f32{ 0, 1, -1, 0 };
    const right_40_up_20 = [_]u8{ 40, 20 };
    const in_its_own = component_offsets | component_offset_scaled;
    const data = [_]u8{0} ++ right_40_up_20;
    const turned = read_placing(&data, in_its_own, 1, quarter_turn_left);
    try std.testing.expectEqual([2]f32{ -20, 40 }, turned.offset);
    const in_the_composites = read_placing(&data, component_offsets, 1, quarter_turn_left);
    try std.testing.expectEqual([2]f32{ 40, 20 }, in_the_composites.offset);
}

test "a component's point is put on the composite's exactly, wherever its scale takes it" {
    const half = [4]f32{ 0.5, 0, 0, 0.5 };
    var points = [_][2]i16{ .{ 100, 0 }, .{ -101, -101 } };
    var drawn: Drawn = .{ .points = .initBuffer(&points) };
    drawn.points.items.len = points.len;
    const frame: Frame = .{
        .at = 0,
        .more = false,
        .before = .{ .vertices = 0, .points = 0 },
        .component = .{
            .glyph = 1,
            .scale = half,
            .placing = .{ .matched = .{ .composite = 0, .own = 0 } },
        },
        .before_component = .{ .vertices = 0, .points = 1 },
    };
    frame.place(&drawn);
    try std.testing.expectEqual([2]i16{ 100, 0 }, points[1]);
}

/// `vertices` are a test's triangle at half its size, its first corner at `corner`.
fn expect_half_triangle(corner: [2]i16, vertices: []const Vertex) !void {
    const x, const y = corner;
    const corners = [_][2]i16{ .{ x, y }, .{ x + 50, y }, .{ x + 25, y + 50 }, .{ x, y } };
    try std.testing.expectEqual(corners.len, vertices.len);
    for (corners, vertices) |expected, vertex| {
        try std.testing.expectEqual(expected, [2]i16{ vertex.x, vertex.y });
    }
}

test "a component placed by points has its own put on the composite's, or is left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const more = component_more;
    const first = test_component(component_offsets | more, 1, .{ 0, 0 });
    const its_first_on_the_top = test_component(0, 1, .{ 2, 0 });
    const on_a_point_there_is_not = test_component(0, 1, .{ 3, 0 });
    const by_a_point_it_has_not = test_component(0, 1, .{ 0, 3 });
    const its_last_on_the_right = test_component(0, 2, .{ 1, 5 });
    const info = init(try test_font(alloc, &.{
        "",
        try test_triangle(alloc, .{ 0, 0, 100, 100 }, 0),
        &(test_composite_head ++ first ++ its_first_on_the_top),
        &(test_composite_head ++ first ++ on_a_point_there_is_not),
        &(test_composite_head ++ first ++ by_a_point_it_has_not),
        &(test_composite_head ++ first ++ its_last_on_the_right),
    })).?;
    const triangle_vertices = 4;
    const both = try glyph_shape(&info, alloc, 2, glyph_vertices_most);
    try expect_half_triangle(.{ 0, 0 }, both[0..triangle_vertices]);
    try expect_half_triangle(.{ 25, 50 }, both[triangle_vertices..]);
    for ([_]Glyph{ 3, 4 }) |glyph| {
        const one = try glyph_shape(&info, alloc, glyph, glyph_vertices_most);
        try expect_half_triangle(.{ 0, 0 }, one);
    }
    const nested = try glyph_shape(&info, alloc, 5, glyph_vertices_most);
    try std.testing.expectEqual(3 * triangle_vertices, nested.len);
    const last_point = nested[nested.len - 2];
    try std.testing.expectEqual([2]i16{ 50, 0 }, [2]i16{ last_point.x, last_point.y });
}

test "a contour of one point off the curve starts halfway to zero" {
    var out: [2]Vertex = undefined;
    var walk: Walk = .{};
    const lone: Points = .{ .flags = &.{0}, .xs = &.{10}, .ys = &.{20} };
    try std.testing.expectEqual(@as(u32, 0), start_contour(&walk, &lone, 0, &out));
    try std.testing.expectEqual(@as(i16, 5), out[0].x);
    try std.testing.expectEqual(@as(i16, 10), out[0].y);
}

test "a box as low as a CFF outline can wander has no pixels" {
    const lowest: GlyphBox = .{ .y0 = std.math.minInt(i32), .y1 = std.math.minInt(i32) };
    try std.testing.expectEqual(no_bitmap, box_in_pixels(lowest, 1));
}

test "a font whose descent is at its ascent is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const data = try test_font(arena.allocator(), &.{ "", "" });
    const hhea = data[find_table(data, 0, "hhea").?..];
    @memcpy(hhea[6..8], hhea[4..6]);
    try std.testing.expect(init(data) == null);
}

test "composites that nest or repeat past the font's size draw nothing, never crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const triangle = try test_triangle(alloc, .{ 0, 0, 100, 100 }, 0);
    const triangles_drawn = 40 * 22 * 28;
    const nested = try test_font(alloc, &.{
        "",
        triangle,
        try test_composite(alloc, 1, 40),
        try test_composite(alloc, 2, 22),
        try test_composite(alloc, 3, 28),
    });
    try std.testing.expect(triangles_drawn > nested.len);
    const itself_twice = try test_composite(alloc, 2, 2);
    const looping = try test_font(alloc, &.{ "", triangle, itself_twice });
    for ([_][]const u8{ nested, looping }, [_]Glyph{ 4, 2 }) |data, glyph| {
        const info = init(data) orelse return error.TestUnexpectedResult;
        const simple = try glyph_shape(&info, alloc, 1, glyph_vertices_most);
        try std.testing.expect(simple.len > 0);
        const shape = try glyph_shape(&info, alloc, glyph, glyph_vertices_most);
        try std.testing.expectEqual(@as(usize, 0), shape.len);
        const bitmap = try glyph_bitmap(&info, alloc, 0.1, glyph);
        if (bitmap.pixels) |pixels| for (pixels) |p| try std.testing.expectEqual(0, p);
    }
}

/// A test glyph: one contour, the font's box `box` for it, and a triangle's points: `x`
/// units from the pen, 100 on, then 50 back and 100 up.
fn test_triangle(alloc: std.mem.Allocator, box: [4]i16, x: i16) ![]const u8 {
    assert(box[0] <= box[2]);
    assert(box[1] <= box[3]);
    var bytes: std.ArrayList(u8) = .empty;
    const one_contour = [_]u8{ 0, 1 };
    try bytes.appendSlice(alloc, &one_contour);
    for (box) |side| {
        const big: [2]u8 = @bitCast(std.mem.nativeToBig(i16, side));
        try bytes.appendSlice(alloc, &big);
    }
    const last_point = [_]u8{ 0, 2 };
    const no_instructions = [_]u8{ 0, 0 };
    const all_on_the_curve = [_]u8{ 1, 1, 1 };
    try bytes.appendSlice(alloc, &(last_point ++ no_instructions ++ all_on_the_curve));
    const first: [2]u8 = @bitCast(std.mem.nativeToBig(i16, x));
    try bytes.appendSlice(alloc, &first);
    const on_and_back = [_]u8{ 0, 100, 0xff, 0xce };
    const up_at_the_last = [_]u8{ 0, 0, 0, 0, 0, 100 };
    try bytes.appendSlice(alloc, &(on_and_back ++ up_at_the_last));
    return bytes.items;
}

test "a glyph's bitmap holds its whole outline, whatever box the font gives it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const its_own: [4]i16 = .{ 0, 0, 100, 100 };
    const too_small: [4]i16 = .{ 20, 20, 30, 30 };
    const past_the_pens_reach: [4]i16 = .{ 20000, 0, 20001, 1 };
    const wider_than_any_glyph: [4]i16 = .{ -10000, 0, 10000, 100 };
    const glyphs = [_][]const u8{
        "",
        try test_triangle(alloc, its_own, 0),
        try test_triangle(alloc, too_small, 0),
        try test_triangle(alloc, past_the_pens_reach, 0),
        try test_triangle(alloc, wider_than_any_glyph, 0),
        try test_triangle(alloc, .{ 20000, 0, 20100, 100 }, 20000),
    };
    const info = init(try test_font(alloc, &glyphs)) orelse return error.TestUnexpectedResult;
    const ascent_less_descent = 1000;
    const scale = scale_for_pixel_height(&info, ascent_less_descent);
    try std.testing.expectEqual(@as(f32, 1), scale);
    const own = try glyph_bitmap(&info, alloc, scale, 1);
    for ([_]Glyph{ 1, 2, 3, 4 }) |glyph| {
        const drawn = try glyph_bitmap(&info, alloc, scale, glyph);
        try std.testing.expectEqual(@as(i32, 100), drawn.width);
        try std.testing.expectEqual(@as(i32, 100), drawn.height);
        try std.testing.expectEqual(@as(i32, -100), drawn.y_offset);
        var covered: u64 = 0;
        for (drawn.pixels.?) |pixel| covered += pixel;
        const area: f64 = @floatFromInt(covered);
        const half_the_box: f64 = 100 * 100 * 255 / 2;
        try std.testing.expectApproxEqRel(half_the_box, area, 0.01);
        try std.testing.expectEqualSlices(u8, own.pixels.?, drawn.pixels.?);
    }
    for ([_]Glyph{ 3, 4 }) |glyph| {
        try std.testing.expectEqual(no_bitmap, glyph_bitmap_box(&info, scale, glyph));
    }
    const drawn_past_the_pens_reach = try glyph_bitmap(&info, alloc, scale, 5);
    try std.testing.expectEqual(no_bitmap, drawn_past_the_pens_reach);
}

test "a map naming a glyph past the font's last names none" {
    const map_at = 4;
    const format_6 = [_]u16{ 6, 14, 0 };
    const from_a_two = [_]u16{ 'A', 2 };
    const map = format_6 ++ from_a_two ++ [_]u16{ 5, 500 };
    var data: [map_at + map.len * 2]u8 = @splat(0);
    for (map, 0..) |value, index| {
        std.mem.writeInt(u16, data[map_at + 2 * index ..][0..2], value, .big);
    }
    var info: Info = undefined;
    info.data = &data;
    info.glyph_count = 10;
    try std.testing.expectEqual(@as(Glyph, 5), glyph_index_in(&info, map_at, 'A'));
    try std.testing.expectEqual(@as(Glyph, 0), glyph_index_in(&info, map_at, 'B'));
    try std.testing.expectEqual(@as(Glyph, 0), glyph_index_in(&info, map_at, 'C'));
    info.glyph_count = 501;
    try std.testing.expectEqual(@as(Glyph, 500), glyph_index_in(&info, map_at, 'B'));
}

test "a font whose maxp table counts no glyphs is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const data = try test_font(arena.allocator(), &.{ "", "" });
    try std.testing.expect(init(data) != null);
    const maxp = find_table(data, 0, "maxp").?;
    std.mem.writeInt(u16, data[maxp + maxp_glyph_count_at ..][0..2], 0, .big);
    try std.testing.expect(init(data) == null);
}

test "a font without a maxp table may have every glyph a Glyph names, the last too" {
    const count = glyph_count_of("", null);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(Glyph)) + 1, count);
    const map_at = 4;
    const map = [_]u16{ 6, 14, 0, 'A', 1, std.math.maxInt(Glyph) };
    var data: [map_at + map.len * 2]u8 = @splat(0);
    for (map, 0..) |value, index| {
        std.mem.writeInt(u16, data[map_at + 2 * index ..][0..2], value, .big);
    }
    var info: Info = undefined;
    info.data = &data;
    info.glyph_count = count;
    const last = glyph_index_in(&info, map_at, 'A');
    try std.testing.expectEqual(@as(Glyph, std.math.maxInt(Glyph)), last);
}

test "a format 4 map finds its segments by their ends, whatever search hints it gives" {
    const map_at = 4;
    const format_4 = [_]u16{ 4, 40, 0 };
    const two_segments_doubled = [_]u16{4};
    const wrong_hints = [_]u16{ 20, 3, 65534 };
    const ends = [_]u16{ 'C', 0xFFFF };
    const pad = [_]u16{0};
    const starts = [_]u16{ 'A', 0xFFFF };
    const deltas = [_]u16{ @bitCast(@as(i16, 1 - 'A')), 1 };
    const offsets = [_]u16{ 0, 0 };
    const map = format_4 ++ two_segments_doubled ++ wrong_hints ++ ends ++ pad ++ starts ++
        deltas ++ offsets;
    var data: [map_at + map.len * 2]u8 = @splat(0);
    for (map, 0..) |value, index| {
        std.mem.writeInt(u16, data[map_at + 2 * index ..][0..2], value, .big);
    }
    var info: Info = undefined;
    info.data = &data;
    info.glyph_count = 10;
    try std.testing.expectEqual(@as(Glyph, 1), glyph_index_in(&info, map_at, 'A'));
    try std.testing.expectEqual(@as(Glyph, 3), glyph_index_in(&info, map_at, 'C'));
    try std.testing.expectEqual(@as(Glyph, 0), glyph_index_in(&info, map_at, 'D'));
    try std.testing.expectEqual(@as(Glyph, 0), glyph_index_in(&info, map_at, '@'));
}

test "a font whose head names no loca format has it read by loca's length" {
    const alloc = std.testing.allocator;
    const data = try test_font(alloc, &.{ "", "" });
    defer alloc.free(data);
    const head = find_table(data, 0, "head").?;
    std.mem.writeInt(u16, data[head + head_index_to_loc_format_at ..][0..2], 256, .big);
    const loca = sfnt.find_record(data, 0, "loca").?;
    const length: u32 = @intCast(loca + sfnt.record_length_at);
    const offsets = 2 + 1;
    try std.testing.expectEqual(@as(u32, offsets * loca_long_bytes), ulong(data, length));
    const read = init_embedded(data).?;
    try std.testing.expectEqual(LocaFormat.long, read.outlines.truetype.loc_format);
    const fits_short_ones = offsets * loca_short_bytes;
    std.mem.writeInt(u32, data[length..][0..4], fits_short_ones, .big);
    const halved = init_embedded(data).?;
    try std.testing.expectEqual(LocaFormat.short, halved.outlines.truetype.loc_format);
    const fits_neither = fits_short_ones - 1;
    std.mem.writeInt(u32, data[length..][0..4], fits_neither, .big);
    try std.testing.expect(init_embedded(data) == null);
}

test "a font's glyphs are named by its post table, and its Unicode map is found" {
    const go = @embedFile("../testdata/fonts/Go-Regular.ttf");
    const info = init(go).?;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try glyph_names(arena.allocator(), &info);
    try std.testing.expectEqual(info.glyph_count, @as(u32, @intCast(names.len)));
    try std.testing.expectEqualStrings(".notdef", names[0]);
    try std.testing.expectEqualStrings("A", names[glyph_index(&info, 'A')]);
    try std.testing.expectEqualStrings("adieresis", names[glyph_index(&info, 0xE4)]);
    try std.testing.expect(find_unicode_map(&info) != null);
}

test "a language's 'locl' substitutions give its forms of the Han script's glyphs" {
    const version_1 = [_]u16{ 1, 0 };
    const lists_at = [_]u16{ 10, 36, 50 };
    const scripts = [_]u16{1} ++ tag_words("hani") ++ [_]u16{8};
    const languages = [_]u16{ 0, 1 } ++ tag_words("ZHS ") ++ [_]u16{10};
    const first_feature_alone = [_]u16{ 0, 0xffff, 1, 0 };
    const features = [_]u16{1} ++ tag_words("locl") ++ [_]u16{8};
    const first_lookup_alone = [_]u16{ 0, 1, 0 };
    const lookups = [_]u16{ 1, 4 };
    const lookup_of_one_subtable = [_]u16{ lookup_single, 0, 1, 8 };
    const from_a_list_of_glyph_9 = [_]u16{ 2, 8, 1, 9 };
    const covers_glyph_5 = [_]u16{ 1, 1, 5 };
    const table = version_1 ++ lists_at ++ scripts ++ languages ++ first_feature_alone ++
        features ++ first_lookup_alone ++ lookups ++ lookup_of_one_subtable ++
        from_a_list_of_glyph_9 ++ covers_glyph_5;
    const directory_bytes = 12 + 16;
    var data: [directory_bytes + 2 * table.len]u8 = @splat(0);
    for (table, 0..) |word, i| {
        std.mem.writeInt(u16, data[directory_bytes + 2 * i ..][0..2], word, .big);
    }
    std.mem.writeInt(u16, data[4..6], 1, .big);
    @memcpy(data[12..16], "GSUB");
    std.mem.writeInt(u32, data[20..24], directory_bytes, .big);
    const info: Info = .{
        .data = &data,
        .start = 0,
        .glyph_count = 16,
        .head = 0,
        .hhea = 0,
        .hmtx = 0,
        .kern = null,
        .gpos = null,
        .index_map = 0,
        .outlines = .{ .truetype = .{ .glyf = 0, .loca = 0, .loc_format = .short } },
    };
    const chinese = localized_of(&info, "ZHS ");
    try std.testing.expectEqual(@as(u32, 1), chinese.count);
    try std.testing.expectEqual(@as(Glyph, 9), localized_glyph(&info, &chinese, 5));
    const not_covered = 6;
    const kept = localized_glyph(&info, &chinese, not_covered);
    try std.testing.expectEqual(@as(Glyph, not_covered), kept);
    const without_forms_here = "KOR ";
    const korean = localized_of(&info, without_forms_here);
    try std.testing.expectEqual(@as(u32, 0), korean.count);
    try std.testing.expectEqual(@as(Glyph, 5), localized_glyph(&info, &korean, 5));
}

fn tag_words(comptime tag: *const [4]u8) [2]u16 {
    return .{ std.mem.readInt(u16, tag[0..2], .big), std.mem.readInt(u16, tag[2..4], .big) };
}
