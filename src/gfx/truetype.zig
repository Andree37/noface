//! TrueType and OpenType fonts: their tables, which glyph a character is, how wide it
//! is, how far apart two glyphs sit, and the glyph's outline (TrueType's quadratic
//! curves, or CFF's cubic ones) drawn into a bitmap by the raster a PDF's pages are
//! drawn with (raster.zig).
//!
//! A port of the parts of stb_truetype noface used, so that text sets exactly as it
//! did. Every read of the font stays inside the file: a damaged font
//! gives zeros, missing glyphs and blank bitmaps, never a crash.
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

pub const Error = error{OutOfMemory};

/// A composite glyph may be made of composite glyphs this deep, and no deeper: real
/// fonts nest one or two; a font that loops is damaged.
const composite_depth_max = 8;
/// The most points a simple glyph can have: its last point's number is 16 bits.
const glyph_points_max = 1 << 16;
/// A bitmap wider or taller than this is a damaged glyph, drawn as nothing.
const bitmap_side_max = 1 << 14;

comptime {
    assert(composite_depth_max >= 2);
    assert(glyph_points_max == 65536);
    // Its count of points and contours, each of 16 bits, make no more
    assert(glyph_vertices_most >= glyph_points_max + 2 * glyph_points_max);
}

// Reading big-endian numbers anywhere in the font, as zeros outside it.

/// Offsets are worked out in 64 bits, so no sum of a font's 32-bit offsets wraps.
fn byte_at(data: []const u8, at: i64) u8 {
    assert(data.len <= std.math.maxInt(u32));
    if (at < 0 or at >= data.len) return 0;
    return data[@intCast(at)];
}

fn ushort(data: []const u8, at: i64) u16 {
    assert(data.len <= std.math.maxInt(u32));
    if (at < 0 or at + 2 > data.len) return 0;
    return std.mem.readInt(u16, data[@intCast(at)..][0..2], .big);
}

fn short(data: []const u8, at: i64) i16 {
    return @bitCast(ushort(data, at));
}

fn ulong(data: []const u8, at: i64) u32 {
    assert(data.len <= std.math.maxInt(u32));
    if (at < 0 or at + 4 > data.len) return 0;
    return std.mem.readInt(u32, data[@intCast(at)..][0..4], .big);
}

fn tag_at(data: []const u8, at: i64, tag: *const [4]u8) bool {
    return ulong(data, at) == std.mem.readInt(u32, tag, .big);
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
    /// `loca_short` for loca's offsets as halved 16-bit ones, `loca_long` for 32-bit
    /// ones (`loca_format`).
    loc_format: u16,
};

/// The head table's indexToLocFormat (OpenType, 'head'): where it is, and its formats.
const head_index_to_loc_format_at = 50;
const loca_short = 0;
const loca_long = 1;
/// The bytes of an offset in each format.
const loca_short_bytes = 2;
const loca_long_bytes = 4;

/// A font's table directory: version, table count and search hints, then a record a
/// table: its tag, checksum, offset and length.
pub const table_directory_size = 12;
const table_record_size = 16;
/// Where a table's offset and length are in its record.
const record_offset_at = 8;
const record_length_at = 12;

comptime {
    assert(table_directory_size >= 4 + 2); // The version and the table count read from it
    assert(table_record_size == 4 * 4);
    assert(record_length_at + 4 == table_record_size);
}

/// Whether `data` holds a font (the first, in a collection) whose every table lies
/// within it, by the same rules `init` reads it by: what's checked before a font file
/// is offered at all.
pub fn tables_inside(data: []const u8) bool {
    if (data.len < table_directory_size) return false;
    // Offsets in a font are 32 bits: a larger file isn't a font
    if (data.len > std.math.maxInt(u32)) return false;
    const at = first_font_offset(data) orelse return false;
    if (at > data.len - table_directory_size) return false;
    if (!is_font(data[at..])) return false; // A collection's first is a font too
    const tables = std.mem.readInt(u16, data[at + 4 ..][0..2], .big);
    if (tables == 0) return false;
    const records_size = @as(u32, tables) * table_record_size;
    if (@as(u64, at) + table_directory_size + records_size > data.len) return false;
    const records = data[at + table_directory_size ..][0..records_size];
    for (0..tables) |i| {
        const record = records[i * table_record_size ..][0..table_record_size];
        const offset = std.mem.readInt(u32, record[record_offset_at..][0..4], .big);
        const length = std.mem.readInt(u32, record[record_length_at..][0..4], .big);
        if (@as(u64, offset) + length > data.len) return false;
    }
    assert(records.len == records_size);
    return true;
}

/// Whether a font's version says it's one: TrueType, OpenType, or Apple's.
fn is_font(data: []const u8) bool {
    assert(data.len <= std.math.maxInt(u32));
    comptime assert(std.mem.readInt(u32, "OTTO", .big) == 0x4f54544f);
    return tag_at(data, 0, "1\x00\x00\x00") or tag_at(data, 0, "typ1") or
        tag_at(data, 0, "OTTO") or tag_at(data, 0, "\x00\x01\x00\x00") or
        tag_at(data, 0, "true");
}

/// Where the first font starts: the file's start, or a collection's first.
// Assertions: it reads a font, outside data: what isn't one gives null.
fn first_font_offset(data: []const u8) ?u32 {
    assert(data.len <= std.math.maxInt(u32));
    if (is_font(data)) return 0;
    if (!tag_at(data, 0, "ttcf")) return null;
    const version = ulong(data, 4);
    if (version != 0x00010000 and version != 0x00020000) return null;
    const count: i32 = @bitCast(ulong(data, 8));
    if (count <= 0) return null;
    return ulong(data, 12);
}

/// The offset of table `tag`, or null if the font has none. Offset 0, where the font
/// itself starts, is no table: stb_truetype took it as none, and so does this.
fn find_table(data: []const u8, start: u32, tag: *const [4]u8) ?u32 {
    const record = find_record(data, start, tag) orelse return null;
    const offset = ulong(data, record + record_offset_at);
    return if (offset == 0) null else offset;
}

/// Where table `tag` lies in font `data` (the first, in a collection), as its directory
/// gives it. Null for a font without one, or one running past the data.
pub const Table = struct { offset: u32, length: u32 };

pub fn table_in(data: []const u8, tag: *const [4]u8) ?Table {
    if (data.len > std.math.maxInt(u32)) return null;
    const start = first_font_offset(data) orelse return null;
    const record = find_record(data, start, tag) orelse return null;
    const table: Table = .{
        .offset = ulong(data, record + record_offset_at),
        .length = ulong(data, record + record_length_at),
    };
    if (@as(u64, table.offset) + table.length > data.len) return null;
    assert(table.offset <= data.len);
    assert(table.length <= data.len);
    return table;
}

/// Where table `tag`'s record is in the font's directory: its tag, checksum, offset and
/// length. Null for a font without one.
// Assertions: it reads a font's directory, outside data: a table it lacks is null.
fn find_record(data: []const u8, start: u32, tag: *const [4]u8) ?i64 {
    const tables = ushort(data, @as(i64, start) + 4);
    const directory = @as(i64, start) + table_directory_size;
    for (0..tables) |i| {
        const record = directory + table_record_size * @as(i64, @intCast(i));
        if (tag_at(data, record, tag)) return record;
    }
    return null;
}

/// Reads a font (the first, in a collection). Null for one stb_truetype turned down.
// Assertions: it reads a font, outside data: what it can't use gives null.
pub fn init(data: []const u8) ?Info {
    if (data.len > std.math.maxInt(u32)) return null;
    const start = first_font_offset(data) orelse return null;
    const cmap = find_table(data, start, "cmap") orelse return null;
    const head = find_table(data, start, "head") orelse return null;
    const glyph_count = glyph_count_of(data, find_table(data, start, "maxp"));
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
    // A font sized by its ascent less its descent needs that to be a height: one whose
    // descent is at or above its ascent can't be scaled to any size
    const metrics = vertical_metrics(&info);
    if (metrics.ascent - metrics.descent <= 0) return null;
    return info;
}

/// A font as a PDF embeds it: often a subset with no Unicode map and no metrics, so only
/// its outlines and `head` are needed. Its maps, if any, are found by `find_map`. Null
/// for one without outlines. The book and screen fonts are read by `init`, unchanged.
/// `info` as read from `data`, a copy of the bytes it was read from: its tables where
/// they were, so nothing is read again.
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

// Assertions: it reads a font, outside data: what it can't use gives null.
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

/// The font's Unicode character map: Microsoft's (3 1), else the first of platform 0,
/// Unicode's own, whatever its version (0 1 is Unicode 1.1, 0 3 the BMP); null for
/// none.
pub fn find_unicode_map(info: *const Info) ?u32 {
    if (find_map(info, 3, 1)) |map| return map;
    const cmap = find_table(info.data, info.start, "cmap") orelse return null;
    const tables = ushort(info.data, @as(i64, cmap) + 2);
    for (0..tables) |i| {
        const record = @as(i64, cmap) + 4 + 8 * @as(i64, @intCast(i));
        if (ushort(info.data, record) != 0) continue;
        const map = cmap +% ulong(info.data, record + 4);
        if (map != 0) return map;
    }
    return null;
}

/// The post table's formats (Apple TrueType Reference Manual, 'post'), as its version
/// in 16.16: 1 names the glyphs Mac's standard names in order, 2 names each by number,
/// a standard name or one of its own; 3 names none.
const post_names_standard = 0x00010000;
const post_names_numbered = 0x00020000;
/// Where a format 2 table's glyph count is, past its header.
const post_header_size = 32;

/// Each glyph's name as the post table gives it, by glyph number, read into `alloc`:
/// "" for a glyph it names none, all of them for a table without names (format 3), or
/// no table. The names are the font's bytes, or Mac's standard ones.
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
        else => {}, // Format 3, or one of no names that's kept
    }
    assert(names.len == info.glyph_count);
    return names;
}

/// A format 2 post table's own names (at `at`, its glyph count): the Pascal strings
/// after its glyphs' numbers, read into `alloc`, as many as there are, at most a name
/// a glyph number.
fn own_names(alloc: std.mem.Allocator, data: []const u8, at: i64) Error![]const []const u8 {
    assert(data.len <= std.math.maxInt(u32));
    const own = try alloc.alloc([]const u8, ushort(data, at)); // A name a glyph, at most
    var count: u32 = 0;
    var string = at + 2 + 2 * @as(i64, ushort(data, at));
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

/// A format 2 post table's names (at `at`, its glyph count) into `names`: each glyph's
/// number below 258 a standard name, and past that one of its `own`.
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
        } // Else past its strings: a damaged table's, named none
    }
}

/// How many font units make an em: what a glyph's outline is scaled by.
pub fn units_per_em(info: *const Info) u16 {
    assert(info.head != 0);
    const units = ushort(info.data, @as(i64, info.head) + 18);
    return if (units == 0) 1000 else units;
}

/// The font's outlines: TrueType's when it has a glyf table, else CFF's. Null for a
/// font with neither, or with glyf but no loca to find its glyphs by, or a loca of no
/// format (`loca_format`): a damaged font, none of whose glyphs can be found.
// Assertions: it reads a font, outside data: what it can't use gives null.
fn find_outlines(data: []const u8, start: u32, head: u32, glyph_count: u32) ?Outlines {
    if (find_table(data, start, "glyf")) |glyf| {
        const loca = find_record(data, start, "loca") orelse return null;
        const offset = ulong(data, loca + record_offset_at);
        if (offset == 0) return null; // No table, as `find_table` takes it
        return .{ .truetype = .{
            .glyf = glyf,
            .loca = offset,
            .loc_format = loca_format(
                data,
                head,
                ulong(data, loca + record_length_at),
                glyph_count,
            ) orelse return null,
        } };
    }
    const table = find_table(data, start, "CFF ") orelse return null;
    return .{ .cff = cff.init(data, table) orelse return null };
}

/// The format of a font's loca, whose `length` bytes hold an offset for each of its
/// `glyph_count` glyphs and one past the last (OpenType, 'loca'): the one head's
/// indexToLocFormat names. A damaged head naming neither, the one those offsets fit
/// loca's own length in, 32-bit before 16-bit. Null for a loca too short for either.
fn loca_format(data: []const u8, head: u32, length: u32, glyph_count: u32) ?u16 {
    assert(glyph_count <= glyphs_max);
    assert(head != 0);
    const named = ushort(data, @as(i64, head) + head_index_to_loc_format_at);
    if (named == loca_short or named == loca_long) return named;
    const offsets = @as(u64, glyph_count) + 1;
    if (offsets * loca_long_bytes <= length) return loca_long;
    if (offsets * loca_short_bytes <= length) return loca_short;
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
        const microsoft_unicode = platform == 3 and (encoding == 1 or encoding == 10);
        // Platform 0 is Unicode, whatever the encoding
        if (microsoft_unicode or platform == 0) index_map = cmap +% ulong(data, record + 4);
    }
    return index_map;
}

/// The glyph for a character, 0 for none.
pub fn glyph_index(info: *const Info, code_point: u32) Glyph {
    assert(code_point <= unicode.code_point_max);
    assert(info.index_map != 0);
    return glyph_index_in(info, info.index_map, code_point);
}

/// The glyph for `code_point` in the map at `map_at` (`find_map`, or the font's own),
/// 0 for none: a code, for a map that isn't Unicode's. A map naming a glyph past the
/// font's last, as only a damaged font's does, names none.
pub fn glyph_index_in(info: *const Info, map_at: u32, code_point: u32) Glyph {
    assert(map_at != 0);
    assert(info.glyph_count <= glyphs_max);
    const glyph = mapped_glyph(info, map_at, code_point);
    if (glyph >= info.glyph_count) return 0;
    return @intCast(glyph);
}

/// What the map at `map_at` says `code_point`'s glyph is, as the font gives it.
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
        // High-byte mappings (format 2) and the rest: no glyph, as stb_truetype had it
        else => return 0,
    }
}

/// The most halvings a search of a format 4 map's segments takes: its count of 16 bits
/// needs 16, and one more ends it.
const segments_search_steps = 17;

/// Format 4: a binary search of segments, the usual map for the Basic Multilingual Plane.
fn glyph_index_segments(data: []const u8, map: i64, code_point: u32) u32 {
    assert(map >= 0);
    if (code_point > 0xffff) return 0;
    const segment_count: i64 = ushort(data, map + 6) >> 1;
    const end_count = map + 14;
    // The first segment ending at or past it, by halves of the sorted ends: the search
    // hints the table also gives aren't read, as a damaged font's mislead
    var low: i64 = 0;
    var high: i64 = segment_count;
    for (0..segments_search_steps) |_| {
        if (low >= high) break;
        const middle = low + ((high - low) >> 1);
        if (ushort(data, end_count + 2 * middle) < code_point) low = middle + 1 else high = middle;
    }
    assert(low == high); // A count of 16 bits halved 17 times is always found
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
    // Halves the range each turn
    while (low < high) {
        const middle = low + ((high - low) >> 1);
        assert(middle >= low); // Inside the range, so it shrinks each turn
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
    // `init` turned down every font without a height, so the scale is above zero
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
    // Past the long metrics, glyphs share the last advance
    assert(g >= long_metrics);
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
    // Halves the range each turn
    while (left <= right) {
        const middle = (left + right) >> 1;
        assert(middle >= left); // Inside the range, so it shrinks each turn
        assert(middle <= right);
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

/// A face's glyphs as a language writes them (OpenType, GSUB, feature 'locl'): the
/// single substitutions (lookup type 1, or one an extension, type 7, holds) its 'locl'
/// feature makes for a language of the Han script ('hani'), each lookup's subtables in
/// the lookup list's order, found once by `localized_of` and applied to each glyph by
/// `localized_glyph`. A face of Chinese, Japanese and Korean ideographs draws each in
/// one region's form; text of another region takes its own region's through these.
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

/// The 'locl' substitutions of face `info` for language system `language` (an
/// OpenType language tag, as `JAN `) of the Han script: none for a face or language
/// without them.
// Assertions: it reads a font's tables, outside data: what it can't find is none.
pub fn localized_of(info: *const Info, language: *const [4]u8) Localized {
    const data = info.data;
    const gsub: i64 = find_table(data, info.start, "GSUB") orelse return .none;
    if (ushort(data, gsub) != 1) return .none; // Version 1.x
    const scripts = gsub + ushort(data, gsub + 4);
    const features = gsub + ushort(data, gsub + 6);
    const lookups = gsub + ushort(data, gsub + 8);
    const script = record_named(data, scripts, scripts, script_han) orelse return .none;
    // The language's own system: past the script's default offset, its records
    const system = record_named(data, script + 2, script, language) orelse return .none;
    var indices: [localized_subtables_max]u16 = undefined;
    const count = localized_lookups(data, system, features, &indices);
    std.mem.sort(u16, indices[0..count], {}, std.sort.asc(u16)); // The list's order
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

/// Glyph `glyph` of face `info` through `localized`: each lookup in turn, the first of
/// its subtables that covers the glyph giving its substitute (format 1, by a delta;
/// format 2, from a list).
pub fn localized_glyph(info: *const Info, localized: *const Localized, glyph: Glyph) Glyph {
    assert(localized.count <= localized_subtables_max);
    const data = info.data;
    var substituted = glyph;
    var done_lookup: ?u32 = null; // The lookup that substituted last: its rest passed over
    const count = localized.count;
    for (localized.subtables[0..count], localized.lookups[0..count]) |at, lookup| {
        if (done_lookup == lookup) continue;
        const subtable: i64 = at;
        const coverage = subtable + ushort(data, subtable + 2);
        const covered = coverage_index(data, coverage, substituted) orelse continue;
        switch (ushort(data, subtable)) {
            // Its delta added, modulo 65536
            1 => substituted +%= @bitCast(short(data, subtable + 4)),
            2 => {
                if (covered >= ushort(data, subtable + 4)) continue;
                substituted = ushort(data, subtable + 6 + 2 * @as(i64, covered));
            },
            else => continue,
        }
        done_lookup = lookup;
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
    // Halves the range each turn
    while (left <= right) {
        const middle = (left + right) >> 1;
        assert(middle >= left); // Inside the range, so it shrinks each turn
        assert(middle <= right);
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
    // Halves the range each turn
    while (left <= right) {
        const middle = (left + right) >> 1;
        assert(middle >= left); // Inside the range, so it shrinks each turn
        assert(middle <= right);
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
        if (ushort(data, lookup) != 2) continue; // Not pair adjustment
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
    // Only an x advance on the first glyph, and nothing on the second, is read: for
    // any other, stb_truetype gave no kerning and looked no further
    if (ushort(data, table + 4) != 4 or ushort(data, table + 6) != 0) return .{ .found = 0 };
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
    // Halves the range each turn
    while (left <= right) {
        const middle = (left + right) >> 1;
        assert(middle >= left); // Inside the range, so it shrinks each turn
        assert(middle <= right);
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

// Assertions: it reads a font, outside data: a class out of range gives no kerning.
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

// Outlines.

/// Where a TrueType glyph's outline is, or null for an empty or missing one.
fn glyf_offset(info: *const Info, tables: *const Glyf, glyph: u32) ?i64 {
    assert(tables.glyf != 0);
    assert(tables.loca != 0);
    if (glyph >= info.glyph_count) return null;
    assert(tables.loc_format <= loca_long); // Another is refused as the font is read
    const loca: i64 = tables.loca;
    const glyf: i64 = tables.glyf;
    const g: i64 = glyph;
    var g1: i64 = undefined;
    var g2: i64 = undefined;
    if (tables.loc_format == loca_short) {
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

const GlyphBox = struct { x0: i32 = 0, y0: i32 = 0, x1: i32 = 0, y1: i32 = 0 };

/// A glyph's bounds in font units: TrueType's from its header, CFF's by drawing it.
fn glyph_box(info: *const Info, glyph: u32) GlyphBox {
    switch (info.outlines) {
        .cff => |*font| {
            var c: cff.Context = .{ .out = .{ .bounds = null } };
            if (!cff.run(font, glyph, &c)) return .{};
            const box = c.out.bounds orelse return .{}; // A glyph with no outline: a space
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

/// The most vertices a glyph is read with when its reader has no limit of its own: a
/// simple glyph's most, a vertex for each of its points and two for each contour, as
/// many as it has points.
const glyph_vertices_most: u32 = 3 * glyph_points_max;

/// A glyph's outline, allocated from `alloc` (the caller frees it). Empty for a glyph
/// with none, a damaged one, or one of more than `vertices_max` vertices, which is
/// refused as it's read, before its points are: a damaged font's huge outline costs
/// nothing.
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
            // Both runs read the same charstring
            assert(drawing.vertex_count == counting.vertex_count);
            return vertices;
        },
        .truetype => |*tables| {
            var list: std.ArrayList(Vertex) = .empty;
            errdefer list.deinit(alloc);
            try glyph_shape_truetype(info, tables, alloc, glyph, vertices_max, &list);
            assert(list.items.len <= vertices_max);
            return list.toOwnedSlice(alloc);
        },
    }
}

/// A composite glyph being read: where its next component is, and the transform of
/// the component in hand.
const Frame = struct {
    at: i64,
    more: bool,
    matrix: [6]f32 = .{ 1, 0, 0, 1, 0, 0 },
    m: f32 = 1,
    n: f32 = 1,
};

/// A TrueType glyph's outline, simple or composite, of `vertices_max` vertices at most:
/// one of more is none, refused from each simple glyph's count of points before they're
/// read, a composite's as soon as its components so far pass it. Components are read in
/// order, depth first, and each simple one is moved by every transform it sits under,
/// the innermost first, as stb_truetype's recursion did.
fn glyph_shape_truetype(
    info: *const Info,
    tables: *const Glyf,
    alloc: std.mem.Allocator,
    glyph: u32,
    vertices_max: u32,
    list: *std.ArrayList(Vertex),
) Error!void {
    assert(list.items.len == 0);
    const g = glyf_offset(info, tables, glyph) orelse return;
    const contours = short(info.data, g);
    if (contours > 0) {
        switch (try simple_glyph(info.data, alloc, g, vertices_max, list)) {
            .read => {},
            .too_many => list.clearAndFree(alloc),
        }
        return;
    }
    if (contours == 0) return;
    var frames: [composite_depth_max]Frame = undefined;
    frames[0] = .{ .at = g + 10, .more = true };
    var depth: u32 = 1;
    // Each turn reads a component, or finishes a composite: bounded by the font's
    // bytes, as each component takes at least four
    for (0..info.data.len / 4 + composite_depth_max) |_| {
        if (depth == 0) break;
        const frame = &frames[depth - 1];
        if (!frame.more) {
            depth -= 1;
            continue;
        }
        const component = read_component(info.data, frame);
        const child = glyf_offset(info, tables, component) orelse continue;
        const child_contours = short(info.data, child);
        if (child_contours < 0 and depth < composite_depth_max) {
            frames[depth] = .{ .at = child + 10, .more = true };
            depth += 1;
        } else if (child_contours > 0) {
            const first: u32 = @intCast(list.items.len);
            switch (try simple_glyph(info.data, alloc, child, vertices_max, list)) {
                .read => {},
                .too_many => {
                    list.clearAndFree(alloc); // Its components past the limit: none
                    return;
                },
            }
            for (0..depth) |level| transform(list.items[first..], &frames[depth - 1 - level]);
        }
    }
    // Still inside a composite after more steps than the font has components: it uses
    // its components over and over (nested many times, or naming itself), as no real
    // font does. A damaged glyph, drawn as nothing.
    if (depth > 0) {
        list.clearAndFree(alloc);
        return;
    }
    assert(depth == 0);
    assert(frames[0].at > g);
}

/// Reads a component record at `frame.at`: its transform into `frame`. Returns the
/// component's glyph.
fn read_component(data: []const u8, frame: *Frame) u32 {
    assert(frame.more);
    const flags: u16 = ushort(data, frame.at);
    const glyph: u32 = ushort(data, frame.at + 2);
    var at = frame.at + 4;
    frame.matrix = .{ 1, 0, 0, 1, 0, 0 };
    if (flags & 2 != 0) {
        // Offsets, as words or as bytes
        if (flags & 1 != 0) {
            frame.matrix[4] = @floatFromInt(short(data, at));
            frame.matrix[5] = @floatFromInt(short(data, at + 2));
            at += 4;
        } else {
            frame.matrix[4] = @floatFromInt(@as(i8, @bitCast(byte_at(data, at))));
            frame.matrix[5] = @floatFromInt(@as(i8, @bitCast(byte_at(data, at + 1))));
            at += 2;
        }
    } else {
        // Points to match up, which stb_truetype couldn't read: no offset, and its
        // arguments skipped
        at += if (flags & 1 != 0) 4 else 2;
    }
    at = read_component_scale(data, flags, at, &frame.matrix);
    const mtx = frame.matrix;
    frame.m = @floatCast(@sqrt(@as(f64, mtx[0] * mtx[0] + mtx[1] * mtx[1])));
    frame.n = @floatCast(@sqrt(@as(f64, mtx[2] * mtx[2] + mtx[3] * mtx[3])));
    frame.more = flags & (1 << 5) != 0;
    frame.at = at;
    assert(frame.at > 0);
    return glyph;
}

fn read_component_scale(data: []const u8, flags: u16, start: i64, matrix: *[6]f32) i64 {
    assert(start >= 0);
    var at = start;
    if (flags & (1 << 3) != 0) {
        matrix[0] = f2dot14(data, at);
        matrix[3] = matrix[0];
        at += 2;
    } else if (flags & (1 << 6) != 0) {
        matrix[0] = f2dot14(data, at);
        matrix[3] = f2dot14(data, at + 2);
        at += 4;
    } else if (flags & (1 << 7) != 0) {
        for (0..4) |i| matrix[i] = f2dot14(data, at + 2 * @as(i64, @intCast(i)));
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

/// Moves a component's vertices by its transform, scaled as stb_truetype scaled it.
fn transform(vertices: []Vertex, frame: *const Frame) void {
    const mtx = frame.matrix;
    assert(!std.math.isNan(frame.m));
    for (vertices) |*v| {
        const x: f32 = @floatFromInt(v.x);
        const y: f32 = @floatFromInt(v.y);
        v.x = to_short(frame.m * (mtx[0] * x + mtx[2] * y + mtx[4]));
        v.y = to_short(frame.n * (mtx[1] * x + mtx[3] * y + mtx[5]));
        const cx: f32 = @floatFromInt(v.cx);
        const cy: f32 = @floatFromInt(v.cy);
        v.cx = to_short(frame.m * (mtx[0] * cx + mtx[2] * cy + mtx[4]));
        v.cy = to_short(frame.n * (mtx[1] * cx + mtx[3] * cy + mtx[5]));
    }
    assert(vertices.len <= std.math.maxInt(u32));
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

/// A simple glyph's outline: its points, on and off the curve, into moves, lines and
/// quadratic curves, appended to `list`; refused, nothing read or added, when the most
/// it could make would take `list` past `vertices_max`.
fn simple_glyph(
    data: []const u8,
    alloc: std.mem.Allocator,
    g: i64,
    vertices_max: u32,
    list: *std.ArrayList(Vertex),
) Error!Simple {
    const contours: u32 = @intCast(short(data, g));
    assert(contours > 0);
    assert(g >= 0);
    const end_points = g + 10;
    const after_ends = end_points + @as(i64, contours) * 2;
    const point_count = @as(u32, ushort(data, after_ends - 2)) + 1;
    assert(point_count <= glyph_points_max);
    // As many vertices as stb_truetype made room for: no glyph makes more
    const room = point_count + 2 * contours;
    if (@as(u64, list.items.len) + room > vertices_max) return .too_many;
    const flags = try alloc.alloc(u8, point_count);
    defer alloc.free(flags);
    const coordinates = try alloc.alloc(i16, point_count * 2);
    defer alloc.free(coordinates);
    const xs = coordinates[0..point_count];
    const ys = coordinates[point_count..];
    var at = after_ends + 2 + ushort(data, after_ends); // Past the instructions
    at = read_flags(data, at, flags);
    at = read_coordinates(data, at, flags, xs, .{ .short = 2, .same_or_positive = 16 });
    _ = read_coordinates(data, at, flags, ys, .{ .short = 4, .same_or_positive = 32 });
    try list.ensureUnusedCapacity(alloc, room);
    const points: Points = .{ .flags = flags, .xs = xs, .ys = ys };
    const made = points_to_vertices(data, end_points, &points, list.unusedCapacitySlice());
    assert(made <= room);
    list.items.len += made;
    assert(list.items.len <= vertices_max);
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
    // The running sum is 32 bits; only what's kept is cut to 16
    var value: i32 = 0;
    for (flags, values) |flag, *out| {
        if (flag & bits.short != 0) {
            const delta: i32 = byte_at(data, at);
            at += 1;
            value +%= if (flag & bits.same_or_positive != 0) delta else -delta;
        } else if (flag & bits.same_or_positive == 0) {
            value +%= short(data, at);
            at += 2;
        }
        out.* = @truncate(value);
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

    fn add(walk: *Walk, out: []Vertex, kind: Vertex.Kind, xy: [4]i32) void {
        assert(walk.made <= out.len);
        // Room was made for every vertex a glyph can make; a damaged one loses the rest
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

/// Turns points on and off the curve into moves, lines and curves: two points off
/// the curve in a row have one on it, halfway, between them. Returns how many
/// vertices it made.
fn points_to_vertices(data: []const u8, end_points: i64, points: *const Points, out: []Vertex) u32 {
    const n: u32 = @intCast(points.flags.len);
    assert(n > 0);
    var walk: Walk = .{};
    var next_move: u32 = 0;
    var contour: i64 = 0;
    var i: u32 = 0;
    // Each turn takes a point, or two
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

/// Starts a contour at point `i`. One off the curve starts it from the point on the
/// curve next to it, or halfway to the next, also off. Returns the last point used.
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
        // Past the last point, stb_truetype read beyond its array: here, zeros
        const next_on = i + 1 < n and points.flags[i + 1] & 1 != 0;
        const nx: i32 = if (i + 1 < n) points.xs[i + 1] else 0;
        const ny: i32 = if (i + 1 < n) points.ys[i + 1] else 0;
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

/// Draws glyph `glyph` at `scale`, its pixels allocated from `alloc` for the caller:
/// its outline cut into lines (outline.zig `flatten`) and filled by the raster
/// (raster.zig) in a bitmap holding every line, whatever box the font gives the glyph,
/// so no part of it is cut off.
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
    // A box with no pixels draws nothing
    if (bitmap.width <= 0 or bitmap.height <= 0) return bitmap;
    bitmap.pixels = try draw_outline(alloc, &flat, &bitmap);
    return bitmap;
}

/// The bitmap holding every point of a glyph's lines, in pixels from the pen: the whole
/// pixels they reach, its top left from the pen. None, at the pen, for no lines, or for
/// lines reaching further than `bitmap_side_max` pixels from the pen or a box wider or
/// taller than that (a damaged glyph's), so placing it can't overflow a page's numbers.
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
    // Each side within reach of the pen, so neither difference can overflow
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

/// A glyph's lines, `flat`, filled by the nonzero rule into the pixels of `box`,
/// allocated from `alloc`: its shape made of every line, none clipped, and drawn whole,
/// as no budget is charged for it.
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
    // A line each point at most: each contour's points, its last back to its first
    const room = try alloc.alloc(raster.Edge, flat.points.len);
    defer alloc.free(room);
    // A font's glyph is drawn on no page's time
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
    // A band a quarter of its rows: its cells, a float each, take about the bytes its
    // bitmap does, so a glyph drawn fits the memory its bitmap and outline were given
    const band_rows = div_ceil(u32, height, @sizeOf(f32));
    var cells: raster.Raster = try .init(alloc, width, band_rows);
    defer cells.deinit(alloc);
    cells.resize(width, height);
    var capture: raster.Capture = .{ .bytes = pixels, .width = width };
    cells.draw(&shape, .nonzero, .stored, &capture);
    assert(shape.over == null); // Its room held every line, and no budget ran out
    assert(cells.between_shapes());
    return pixels;
}

/// The pixels the font's own box for a glyph touches at `scale`, read from its header
/// without its outline, as stb_truetype rounded them: what a capital's height is
/// measured by (font.zig), and a glyph's place when it can't be drawn. A glyph drawn is
/// placed by its outline's box (`glyph_bitmap`), the same for a font whose boxes hold
/// their outlines. A box reaching further than `bitmap_side_max` pixels from the pen,
/// or wider or taller than that, is a damaged glyph's (a CFF outline can wander far
/// past the 16-bit points it's drawn with): it has no pixels and sits at the pen, so
/// placing it can't overflow a page's numbers.
pub fn glyph_bitmap_box(info: *const Info, scale: f32, glyph: Glyph) Bitmap {
    assert(scale > 0);
    assert(std.math.isFinite(scale));
    const box = glyph_box(info, glyph);
    // Negated as floats: a CFF box's side may be the smallest i32, which has no negative
    const x0 = pixel_side(@floor(@as(f32, @floatFromInt(box.x0)) * scale)) orelse return no_bitmap;
    const y0 = pixel_side(@floor(-@as(f32, @floatFromInt(box.y1)) * scale)) orelse return no_bitmap;
    const x1 = pixel_side(@ceil(@as(f32, @floatFromInt(box.x1)) * scale)) orelse return no_bitmap;
    const y1 = pixel_side(@ceil(-@as(f32, @floatFromInt(box.y0)) * scale)) orelse return no_bitmap;
    // Each side within reach of the pen, so neither difference can overflow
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
    // The character map: one Unicode subtable of format 0, a glyph for each byte
    var cmap_bytes: [12 + 262]u8 = @splat(0);
    std.mem.writeInt(u16, cmap_bytes[2..4], 1, .big);
    std.mem.writeInt(u32, cmap_bytes[8..12], 12, .big);
    std.mem.writeInt(u16, cmap_bytes[14..16], 262, .big);
    cmap_bytes[18 + 'A'] = 1;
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
    std.mem.writeInt(u16, head[18..20], 1000, .big); // Units per em
    std.mem.writeInt(u16, head[50..52], 1, .big); // Long offsets in loca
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
        // Offsets as bytes (2), and more after this one (0x20) but for the last
        const more: u8 = if (i + 1 < count) 0x20 else 0;
        const glyph: [2]u8 = @bitCast(std.mem.nativeToBig(u16, component));
        try out.appendSlice(alloc, &.{ 0, 0x02 | more, glyph[0], glyph[1], 1, 1 });
    }
    assert(out.items.len == 10 + 6 * count);
    return out.toOwnedSlice(alloc);
}

test "composites that nest or repeat past the font's size draw nothing, never crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A triangle: one contour of three points on the curve, as words
    const triangle = [_]u8{
        0, 1, 0, 0, 0, 0, 0, 100, 0, 100, // One contour, its box
        0, 2, 0, 0, 1, 1, 1, // Its last point, no instructions, three flags
        0, 0, 0, 100, 0xff, 0xce, // x: 0, then 100 on, then 50 back
        0, 0, 0, 0, 0, 100, // y: 0, 0, then 100 up
    };
    // 40 triangles, 22 of those, 28 of those: far more steps than bytes
    const nested = try test_font(alloc, &.{
        "",
        &triangle,
        try test_composite(alloc, 1, 40),
        try test_composite(alloc, 2, 22),
        try test_composite(alloc, 3, 28),
    });
    // Itself, twice, as deep as a composite may nest
    const looping = try test_font(alloc, &.{ "", &triangle, try test_composite(alloc, 2, 2) });
    for ([_][]const u8{ nested, looping }, [_]Glyph{ 4, 2 }) |data, glyph| {
        const info = init(data) orelse return error.TestUnexpectedResult;
        // The triangle itself draws
        const simple = try glyph_shape(&info, alloc, 1, glyph_vertices_most);
        try std.testing.expect(simple.len > 0);
        const shape = try glyph_shape(&info, alloc, glyph, glyph_vertices_most);
        try std.testing.expectEqual(@as(usize, 0), shape.len);
        const bitmap = try glyph_bitmap(&info, alloc, 0.1, glyph);
        if (bitmap.pixels) |pixels| for (pixels) |p| try std.testing.expectEqual(0, p);
    }
}

/// A test glyph: one contour, the font's box `box` for it, and a triangle's points, its
/// first `x` units from the pen, 100 wide and 100 tall.
fn test_triangle(alloc: std.mem.Allocator, box: [4]i16, x: i16) ![]const u8 {
    assert(box[0] <= box[2]);
    assert(box[1] <= box[3]);
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(alloc, &.{ 0, 1 });
    for (box) |side| {
        const big: [2]u8 = @bitCast(std.mem.nativeToBig(i16, side));
        try bytes.appendSlice(alloc, &big);
    }
    // Its last point, no instructions, three flags; then x: `x`, 100 on, 50 back
    try bytes.appendSlice(alloc, &.{ 0, 2, 0, 0, 1, 1, 1 });
    const first: [2]u8 = @bitCast(std.mem.nativeToBig(i16, x));
    try bytes.appendSlice(alloc, &first);
    // Then y: 0, 0, then 100 up
    try bytes.appendSlice(alloc, &.{ 0, 100, 0xff, 0xce, 0, 0, 0, 0, 0, 100 });
    return bytes.items;
}

test "a glyph's bitmap holds its whole outline, whatever box the font gives it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const glyphs = [_][]const u8{
        "",
        try test_triangle(alloc, .{ 0, 0, 100, 100 }, 0), // The triangle's own box
        try test_triangle(alloc, .{ 20, 20, 30, 30 }, 0), // A box too small for it
        try test_triangle(alloc, .{ 20000, 0, 20001, 1 }, 0), // A box past the pen
        try test_triangle(alloc, .{ -10000, 0, 10000, 100 }, 0), // Wider than any glyph
        try test_triangle(alloc, .{ 20000, 0, 20100, 100 }, 20000), // Itself past the pen
    };
    const info = init(try test_font(alloc, &glyphs)) orelse return error.TestUnexpectedResult;
    // The test font's ascent less descent is 1000 units: one unit a pixel
    const scale = scale_for_pixel_height(&info, 1000);
    try std.testing.expectEqual(@as(f32, 1), scale);
    const own = try glyph_bitmap(&info, alloc, scale, 1);
    for ([_]Glyph{ 1, 2, 3, 4 }) |glyph| {
        const drawn = try glyph_bitmap(&info, alloc, scale, glyph);
        try std.testing.expectEqual(@as(i32, 100), drawn.width);
        try std.testing.expectEqual(@as(i32, 100), drawn.height);
        try std.testing.expectEqual(@as(i32, -100), drawn.y_offset);
        // Half of its 100 by 100 box covered, nothing of it cut off
        var covered: u64 = 0;
        for (drawn.pixels.?) |pixel| covered += pixel;
        const area: f64 = @floatFromInt(covered);
        try std.testing.expectApproxEqRel(@as(f64, 5000 * 255), area, 0.01);
        try std.testing.expectEqualSlices(u8, own.pixels.?, drawn.pixels.?);
    }
    // A box the font gives far from the pen, or wider than any glyph, is none, at the
    // pen; an outline far from it draws nothing
    for ([_]Glyph{ 3, 4 }) |glyph| {
        try std.testing.expectEqual(no_bitmap, glyph_bitmap_box(&info, scale, glyph));
    }
    try std.testing.expectEqual(no_bitmap, try glyph_bitmap(&info, alloc, scale, 5));
}

test "a map naming a glyph past the font's last names none" {
    // A format 6 map from 'A': 'A' to glyph 5, 'B' to glyph 500, of a font of 10
    const map_at = 4;
    const map = [_]u16{ 6, 14, 0, 'A', 2, 5, 500 };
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
    // Segments 'A'-'C' to glyphs 1-3 and the closing 0xFFFF, the hints wrong on purpose
    const map_at = 4;
    const map = [_]u16{
        4, 40, 0, 4, 20, 3, 65534, // Format, length, language, 2 x segments, hints
        'C', 0xFFFF, 0, 'A', 0xFFFF, // Ends, the pad, starts
        @bitCast(@as(i16, 1 - 'A')), 1, 0, 0, // Deltas, offsets
    };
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
    // Three 32-bit offsets: the two glyphs' and one past the last
    const loca = find_record(data, 0, "loca").?;
    const length: u32 = @intCast(loca + 12);
    try std.testing.expectEqual(@as(u32, 3 * loca_long_bytes), ulong(data, length));
    const read = init_embedded(data).?;
    try std.testing.expectEqual(@as(u16, loca_long), read.outlines.truetype.loc_format);
    // Too short for three 32-bit offsets, three 16-bit ones fit
    std.mem.writeInt(u32, data[length..][0..4], 3 * loca_short_bytes, .big);
    const halved = init_embedded(data).?;
    try std.testing.expectEqual(@as(u16, loca_short), halved.outlines.truetype.loc_format);
    // Too short for either: no glyph can be found, and the font is refused
    std.mem.writeInt(u32, data[length..][0..4], 3 * loca_short_bytes - 1, .big);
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
    // A GSUB table alone: Simplified Chinese's 'locl' lookup turns glyph 5 into 9
    const gsub = 28; // Past the directory and its one record
    var data: [gsub + 76]u8 = @splat(0);
    const words = [_][2]u32{
        .{ 4, 1 }, .{ 12, 1 }, // The directory: one table
        .{ gsub + 0, 1 }, .{ gsub + 4, 10 }, // Version 1, scripts at 10
        .{ gsub + 6, 36 }, .{ gsub + 8, 50 }, // Features at 36, lookups at 50
        .{ gsub + 10, 1 }, .{ gsub + 16, 8 }, // One script, 'hani', at 18
        .{ gsub + 20, 1 }, .{ gsub + 26, 10 }, // One language, 'ZHS ', at 28
        .{ gsub + 30, 0xffff }, .{ gsub + 32, 1 }, // Its one feature, 0
        .{ gsub + 36, 1 }, .{ gsub + 42, 8 }, // One feature, 'locl', at 44
        .{ gsub + 46, 1 }, .{ gsub + 50, 1 }, // Its one lookup, 0; one lookup
        .{ gsub + 52, 4 }, .{ gsub + 54, lookup_single }, // At 54, a single one
        .{ gsub + 58, 1 }, .{ gsub + 60, 8 }, // Its one subtable, at 62
        .{ gsub + 62, 2 }, .{ gsub + 64, 8 }, // Format 2, coverage at 70
        .{ gsub + 66, 1 }, .{ gsub + 68, 9 }, // One substitute: 9
        .{ gsub + 70, 1 }, .{ gsub + 72, 1 }, // Coverage of format 1: one glyph
        .{ gsub + 74, 5 }, // Glyph 5
    };
    for (words) |word| std.mem.writeInt(u16, data[word[0]..][0..2], @intCast(word[1]), .big);
    @memcpy(data[12..16], "GSUB");
    std.mem.writeInt(u32, data[20..24], gsub, .big);
    @memcpy(data[gsub + 12 ..][0..4], "hani");
    @memcpy(data[gsub + 22 ..][0..4], "ZHS ");
    @memcpy(data[gsub + 38 ..][0..4], "locl");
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
        .outlines = .{ .truetype = .{ .glyf = 0, .loca = 0, .loc_format = loca_short } },
    };
    const chinese = localized_of(&info, "ZHS ");
    try std.testing.expectEqual(@as(u32, 1), chinese.count);
    try std.testing.expectEqual(@as(Glyph, 9), localized_glyph(&info, &chinese, 5));
    try std.testing.expectEqual(@as(Glyph, 6), localized_glyph(&info, &chinese, 6)); // Not covered
    const korean = localized_of(&info, "KOR "); // A language the face has no forms for
    try std.testing.expectEqual(@as(u32, 0), korean.count);
    try std.testing.expectEqual(@as(Glyph, 5), localized_glyph(&info, &korean, 5));
}
