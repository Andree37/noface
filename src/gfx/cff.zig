//! CFF outlines (Adobe Technical Notes #5176 and #5177), the kind OpenType fonts (.otf)
//! keep their glyphs in: a port of stb_truetype's reader, drawing as it drew, hints ignored,
//! every read inside the font; and what a bare one, as a PDF embeds it, says of its glyphs:
//! each one's name or CID (its charset), and each code's glyph (its encoding).
const std = @import("std");
const assert = std.debug.assert;
const Vertex = @import("outline.zig").Vertex;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const sfnt = @import("sfnt.zig");
const standard_strings = @import("cff_strings.zig").names;

/// A stretch of the font: where a reader is in it. Reading past its end gives zeros.
pub const Buffer = struct {
    data: []const u8 = &.{},
    cursor: u32 = 0,

    fn size(buffer: *const Buffer) u32 {
        assert(buffer.data.len <= std.math.maxInt(u32));
        assert(buffer.cursor <= buffer.data.len);
        return @intCast(buffer.data.len);
    }

    pub fn get8(buffer: *Buffer) u8 {
        assert(buffer.cursor <= buffer.data.len);
        if (buffer.cursor >= buffer.data.len) return 0;
        const byte = buffer.data[buffer.cursor];
        buffer.cursor += 1;
        assert(buffer.cursor <= buffer.data.len);
        return byte;
    }

    fn peek8(buffer: *const Buffer) u8 {
        assert(buffer.cursor <= buffer.data.len);
        assert(buffer.data.len <= std.math.maxInt(u32));
        if (buffer.cursor >= buffer.data.len) return 0;
        return buffer.data[buffer.cursor];
    }

    /// Moves to `offset`, or to the end when it lies outside.
    fn seek(buffer: *Buffer, offset: i64) void {
        assert(buffer.data.len <= std.math.maxInt(u32));
        const inside = offset >= 0 and offset <= buffer.data.len;
        buffer.cursor = if (inside) @intCast(offset) else buffer.size();
        assert(buffer.cursor <= buffer.data.len);
    }

    pub fn skip(buffer: *Buffer, count: i64) void {
        assert(buffer.cursor <= buffer.data.len);
        buffer.seek(@as(i64, buffer.cursor) + count);
        assert(buffer.cursor <= buffer.data.len);
    }

    /// A big-endian number of `bytes_count` bytes, 1 to 4 (0 for any other count).
    pub fn get(buffer: *Buffer, bytes_count: u32) u32 {
        assert(buffer.cursor <= buffer.data.len);
        if (bytes_count < 1 or bytes_count > 4) return 0;
        var value: u32 = 0;
        for (0..bytes_count) |_| value = value << 8 | buffer.get8();
        assert(bytes_count == 4 or value >> @intCast(8 * bytes_count) == 0);
        return value;
    }

    /// The part of the buffer from `offset`, `length` long: empty if it doesn't fit.
    fn range(buffer: *const Buffer, offset: i64, length: i64) Buffer {
        assert(buffer.data.len <= std.math.maxInt(u32));
        if (offset < 0 or length < 0 or offset > buffer.data.len) return .{};
        if (length > @as(i64, @intCast(buffer.data.len)) - offset) return .{};
        const start: u32 = @intCast(offset);
        const part: Buffer = .{ .data = buffer.data[start..][0..@intCast(length)] };
        assert(part.data.len == length);
        return part;
    }
};

/// Reads an INDEX at the cursor, and returns all of it (count, offsets and data).
fn get_index(buffer: *Buffer) Buffer {
    assert(buffer.cursor <= buffer.data.len);
    const start = buffer.cursor;
    const count = buffer.get(2);
    if (count > 0) {
        const offset_size = buffer.get8();
        buffer.skip(@as(i64, offset_size) * count);
        buffer.skip(@as(i64, buffer.get(offset_size)) - 1);
    }
    assert(buffer.cursor >= start);
    return buffer.range(start, buffer.cursor - start);
}

/// An integer operand of a dictionary or charstring: a 32-bit pattern, which may stand for a
/// negative number. A Type 1 charstring's from 32 to 254 are the same (Type 1, 6.2).
pub fn read_int(buffer: *Buffer) u32 {
    assert(buffer.cursor <= buffer.data.len);
    const code: i32 = buffer.get8();
    if (code >= 32 and code <= 246) return @bitCast(code - 139);
    if (code >= 247 and code <= 250) {
        return @bitCast((code - 247) * 256 + @as(i32, buffer.get8()) + 108);
    }
    if (code >= 251 and code <= 254) {
        return @bitCast(-(code - 251) * 256 - @as(i32, buffer.get8()) - 108);
    }
    if (code == 28) return buffer.get(2);
    if (code == 29) return buffer.get(4);
    const none_for_a_reserved_byte = 0;
    return none_for_a_reserved_byte;
}

/// The longest real number read, in characters: past any a real font's matrix needs.
const real_chars_max = 32;
/// The byte a real number starts with (5176, table 3), the nibble that ends it, and those
/// that aren't its digits', its point's or its exponent's (table 5).
const real_first = 30;
const real_end = 0xf;
const real_minus = 0xe;
const real_reserved = 0xd;
const real_exponent_minus = 0xc;

/// A number operand, whole or real (5176, table 5); 0 for one that says none.
fn read_number(buffer: *Buffer) f32 {
    assert(buffer.cursor <= buffer.data.len);
    if (buffer.peek8() != real_first) return @floatFromInt(@as(i32, @bitCast(read_int(buffer))));
    buffer.skip(1);
    var text: [real_chars_max]u8 = undefined;
    var len: u32 = 0;
    const spelled = "0123456789.E";
    for (0..real_chars_max / 2) |_| {
        const byte = buffer.get8();
        for ([2]u8{ byte >> 4, byte & 0xf }) |nibble| {
            if (nibble == real_end) return std.fmt.parseFloat(f32, text[0..len]) catch 0;
            if (len + 2 > text.len) return 0;
            switch (nibble) {
                real_exponent_minus => {
                    text[len..][0..2].* = "E-".*;
                    len += 2;
                },
                real_reserved => return 0,
                real_minus => {
                    text[len] = '-';
                    len += 1;
                },
                else => {
                    text[len] = spelled[nibble];
                    len += 1;
                },
            }
        }
    }
    assert(len <= text.len);
    const too_long_to_be_a_fonts = 0;
    return too_long_to_be_a_fonts;
}

fn skip_operand(buffer: *Buffer) void {
    const code = buffer.peek8();
    assert(code >= operands_from);
    if (code != real_first) {
        _ = read_int(buffer);
        return;
    }
    buffer.skip(1);
    while (buffer.cursor < buffer.data.len) {
        const byte = buffer.get8();
        if (byte & 0xf == real_end or byte >> 4 == real_end) break;
    }
    assert(buffer.cursor <= buffer.data.len);
}

/// The first byte of an operand in a dictionary (5176, table 3): one below is an operator's,
/// `escape` starting one of two bytes, held as its second byte over `escaped_from`.
const operands_from = 28;
const escape = 12;
const escaped_from = 0x100;

/// The operands of the dictionary entry `key`, or none.
fn dict_get(buffer: *Buffer, key: u32) Buffer {
    assert(key <= escaped_from + std.math.maxInt(u8));
    buffer.seek(0);
    while (buffer.cursor < buffer.data.len) {
        const start = buffer.cursor;
        while (buffer.peek8() >= operands_from) skip_operand(buffer);
        const end = buffer.cursor;
        var operator: u32 = buffer.get8();
        if (operator == escape) operator = @as(u32, buffer.get8()) | escaped_from;
        if (operator == key) return buffer.range(start, end - start);
    }
    assert(buffer.cursor == buffer.data.len);
    return buffer.range(0, 0);
}

/// Up to `out.len` integer operands of the entry `key`; those it lacks are left be.
fn dict_get_ints(buffer: *Buffer, key: u32, out: []u32) void {
    assert(out.len >= 1);
    assert(out.len <= 2);
    var operands = dict_get(buffer, key);
    for (out) |*value| {
        if (operands.cursor >= operands.data.len) break;
        value.* = read_int(&operands);
    }
}

fn index_count(buffer: *Buffer) u32 {
    buffer.seek(0);
    assert(buffer.cursor == 0);
    const count = buffer.get(2);
    assert(count <= std.math.maxInt(u16));
    return count;
}

/// Item `i` of an INDEX, or nothing if it has no such item.
fn index_get(index: Buffer, i: u32) Buffer {
    var buffer = index;
    buffer.seek(0);
    const count = buffer.get(2);
    const offset_size = buffer.get8();
    if (i >= count or offset_size < 1 or offset_size > 4) return .{};
    buffer.skip(@as(i64, i) * offset_size);
    const start: i64 = buffer.get(offset_size);
    const end: i64 = buffer.get(offset_size);
    const data_start = 2 + (@as(i64, count) + 1) * offset_size;
    assert(data_start >= 3);
    const item = buffer.range(data_start + start, end - start);
    assert(item.data.len <= index.data.len);
    return item;
}

/// The local subroutines a font dictionary's private dictionary points to.
fn get_subrs(cff: Buffer, font_dict: Buffer) Buffer {
    assert(cff.data.len <= std.math.maxInt(u32));
    var dict = font_dict;
    var private: [2]u32 = .{ 0, 0 };
    dict_get_ints(&dict, operator_private, &private);
    if (private[0] == 0 or private[1] == 0) return .{};
    var whole = cff;
    var private_dict = whole.range(private[1], private[0]);
    var subrs_offset = [1]u32{0};
    dict_get_ints(&private_dict, operator_subrs, &subrs_offset);
    if (subrs_offset[0] == 0) return .{};
    whole.seek(@as(i64, private[1]) + subrs_offset[0]);
    const subrs = get_index(&whole);
    assert(subrs.data.len <= cff.data.len);
    return subrs;
}

/// What a CFF font's glyphs are drawn from.
pub const Font = struct {
    /// The CFF table, to the end of the file, as stb_truetype read it.
    cff: Buffer = .{},
    charstrings: Buffer = .{},
    global_subrs: Buffer = .{},
    subrs: Buffer = .{},
    /// The top dictionary and the strings INDEX, which name its glyphs.
    top_dict: Buffer = .{},
    strings: Buffer = .{},
    font_dicts: Buffer = .{},
    fd_select: Buffer = .{},
};

/// `font`, read from `from`, as read from `to`, a copy of those bytes: each part where
/// it was, so nothing is read again.
pub fn moved_to(font: Font, from: []const u8, to: []const u8) Font {
    assert(from.len == to.len);
    var moved: Font = undefined;
    const info = @typeInfo(Font).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        const is_a_stretch_of_the_font = field_type == Buffer;
        comptime assert(is_a_stretch_of_the_font);
        @field(moved, name) = buffer_moved(@field(font, name), from, to);
    }
    assert(moved.cff.data.len == font.cff.data.len);
    return moved;
}

/// Part `buffer` of `from` as the same part of `to`.
fn buffer_moved(buffer: Buffer, from: []const u8, to: []const u8) Buffer {
    if (buffer.data.len == 0) return .{};
    const at: u32 = @intCast(buffer.data.ptr - from.ptr);
    assert(at + buffer.data.len <= from.len);
    const moved: Buffer = .{ .data = to[at..][0..buffer.data.len], .cursor = buffer.cursor };
    assert(moved.cursor <= moved.data.len);
    return moved;
}

/// Reads the CFF table at `table` of `data`. Null for one stb_truetype turned down.
pub fn init(data: []const u8, table: u32) ?Font {
    assert(data.len <= std.math.maxInt(u32));
    if (table >= data.len) return null;
    var font: Font = .{ .cff = .{ .data = data[table..] } };
    var buffer = font.cff;
    buffer.skip(2);
    const header_bytes = buffer.get8();
    buffer.seek(header_bytes);
    const names = get_index(&buffer);
    assert(names.data.len <= font.cff.data.len);
    const top_dict_index = get_index(&buffer);
    var top_dict = index_get(top_dict_index, 0);
    font.strings = get_index(&buffer);
    font.global_subrs = get_index(&buffer);
    var charstrings = [1]u32{0};
    var charstring_type = [1]u32{charstrings_of_type_2};
    var fd_array = [1]u32{0};
    var fd_select = [1]u32{0};
    dict_get_ints(&top_dict, operator_charstrings, &charstrings);
    dict_get_ints(&top_dict, operator_charstring_type, &charstring_type);
    dict_get_ints(&top_dict, operator_fd_array, &fd_array);
    dict_get_ints(&top_dict, operator_fd_select, &fd_select);
    font.subrs = get_subrs(buffer, top_dict);
    font.top_dict = top_dict;
    if (charstring_type[0] != charstrings_of_type_2) return null;
    if (charstrings[0] == 0) return null;
    const picks_a_dictionary_a_glyph = fd_array[0] != 0;
    if (picks_a_dictionary_a_glyph) {
        if (fd_select[0] == 0) return null;
        buffer.seek(fd_array[0]);
        font.font_dicts = get_index(&buffer);
        font.fd_select = buffer.range(fd_select[0], @as(i64, buffer.size()) - fd_select[0]);
    }
    buffer.seek(charstrings[0]);
    font.charstrings = get_index(&buffer);
    assert(font.cff.data.len > 0);
    return font;
}

/// The most glyphs a CFF font has: its glyph count is 16 bits.
pub const glyphs_max = 1 << 16;
/// Dictionary operators (5176, tables 9, 10 and 23): where the parts the glyphs are drawn
/// from are, the charset and encoding, and the one a CID-keyed font starts with.
const operator_charstrings = 17;
const operator_charstring_type = escaped_from | 6;
const operator_private = 18;
const operator_subrs = 19;
const operator_fd_array = escaped_from | 36;
const operator_fd_select = escaped_from | 37;
const operator_charset = 15;
const operator_encoding = 16;
const operator_ros = escaped_from | 30;
const operator_font_matrix = escaped_from | 7;
const charstrings_of_type_2 = 2;
/// Offsets below these name the predefined charsets and encodings (5176, 13 and 12).
const charsets_predefined = 3;
const encodings_predefined = 2;
/// An encoding's format byte: its format in the low bits, the high one marking
/// supplements, more codes given glyphs after its own (`encoding_supplements`).
const encoding_format_mask = 0x7f;
const encoding_has_supplements = 0x80;
/// A code a simple font's encoding gives a glyph: a byte.
const codes = 256;

/// What a font says of its glyphs beyond their outlines (5176, 13 and 12).
pub const Glyphs = struct {
    count: u32,
    /// Below `charsets_predefined`: a predefined charset.
    charset_at: u32,
    /// Below `encodings_predefined`: a predefined encoding.
    encoding_at: u32,
    /// CID-keyed: its charset gives CIDs, not names.
    cid: bool,
};

/// What `font`'s top dictionary says of its glyphs.
pub fn glyphs_of(font: *const Font) Glyphs {
    var top = font.top_dict;
    var charset_at = [1]u32{0};
    var encoding_at = [1]u32{0};
    dict_get_ints(&top, operator_charset, &charset_at);
    dict_get_ints(&top, operator_encoding, &encoding_at);
    var charstrings = font.charstrings;
    const glyphs: Glyphs = .{
        .count = index_count(&charstrings),
        .charset_at = charset_at[0],
        .encoding_at = encoding_at[0],
        .cid = dict_get(&top, operator_ros).data.len > 0,
    };
    assert(glyphs.count <= glyphs_max);
    assert(font.cff.data.len > 0);
    return glyphs;
}

/// A FontMatrix (5176, table 9): from font units to text space, [a b c d e f].
pub const FontMatrix = [6]f32;

/// The FontMatrix the top dictionary gives: null for none, whose default is
/// [0.001 0 0 0.001 0 0], or one of fewer than six numbers.
pub fn top_matrix(font: *const Font) ?FontMatrix {
    assert(font.cff.data.len > 0);
    assert(font.top_dict.data.len <= font.cff.data.len);
    var top = font.top_dict;
    return matrix_in(&top);
}

/// Whether `font` is CID-keyed (5176, 18): its glyphs drawn by the font dictionaries its
/// FDSelect picks.
pub fn cid_keyed(font: *const Font) bool {
    assert(font.cff.data.len > 0);
    return font.fd_select.data.len > 0;
}

/// How many font dictionaries CID-keyed `font` has that its FDSelect can pick, which
/// picks one by a byte (5176, 19): `font_dicts_max` at most.
pub fn font_dicts_count(font: *const Font) u32 {
    assert(cid_keyed(font));
    var font_dicts = font.font_dicts;
    const count = @min(index_count(&font_dicts), font_dicts_max);
    assert(count <= font_dicts_max);
    return count;
}

/// The FontMatrix of CID-keyed `font`'s font dictionary `index` (5176, 18), which its reader
/// concatenates with the top one's; null for a dictionary without one, or none such.
pub fn font_dict_matrix(font: *const Font, index: u32) ?FontMatrix {
    assert(cid_keyed(font));
    assert(index < font_dicts_max);
    var font_dict = index_get(font.font_dicts, index);
    assert(font_dict.data.len <= font.cff.data.len);
    return matrix_in(&font_dict);
}

/// The FontMatrix dictionary `dict` gives: null for none, or one of fewer than six
/// numbers.
fn matrix_in(dict: *Buffer) ?FontMatrix {
    var operands = dict_get(dict, operator_font_matrix);
    if (operands.data.len == 0) return null;
    var matrix: FontMatrix = undefined;
    for (&matrix) |*number| {
        if (operands.cursor >= operands.data.len) return null;
        number.* = read_number(&operands);
    }
    assert(operands.cursor <= operands.data.len);
    assert(dict.cursor <= dict.data.len);
    return matrix;
}

/// Each glyph's SID (or, CID-keyed, its CID), by glyph index; glyph 0 is `.notdef`,
/// and a glyph the charset doesn't reach is 0.
pub fn charset(
    alloc: std.mem.Allocator,
    font: *const Font,
    glyphs: Glyphs,
) error{OutOfMemory}![]u16 {
    assert(glyphs.count <= glyphs_max);
    const sids = try alloc.alloc(u16, glyphs.count);
    @memset(sids, 0);
    var walk: CharsetWalk = .init(font, glyphs);
    for (0..glyphs.count) |_| {
        const named = walk.next() orelse break;
        sids[named.glyph] = named.sid;
    }
    assert(sids.len == glyphs.count);
    return sids;
}

/// The glyph the charset gives SID `sid`, 0 (`.notdef`) for none.
fn glyph_of_sid(font: *const Font, glyphs: Glyphs, sid: u16) u32 {
    assert(glyphs.count <= glyphs_max);
    var walk: CharsetWalk = .init(font, glyphs);
    for (0..glyphs.count) |_| {
        const named = walk.next() orelse return 0;
        assert(named.glyph < glyphs.count);
        if (named.sid == sid) return named.glyph;
    }
    return 0;
}

/// A charset read a glyph at a time (5176, 13): each glyph past `.notdef` with its SID or
/// CID, from runs of them, the font's own or a predefined charset's.
const CharsetWalk = struct {
    buffer: Buffer,
    glyphs_count: u32,
    format: u8,
    glyph: u32 = 1,
    /// The SID the next glyph of the run being read takes, and how many it has left.
    sid: u32 = 0,
    left: u32 = 0,

    const Named = struct { glyph: u32, sid: u16 };

    fn init(font: *const Font, glyphs: Glyphs) CharsetWalk {
        assert(glyphs.count <= glyphs_max);
        const own = glyphs.charset_at >= charsets_predefined;
        var buffer: Buffer = font.cff;
        if (own) {
            buffer.seek(glyphs.charset_at);
        } else {
            buffer = .{ .data = if (glyphs.cid) &every_cid else predefined[glyphs.charset_at] };
        }
        const format = buffer.get8();
        const walk: CharsetWalk = .{
            .buffer = buffer,
            .glyphs_count = glyphs.count,
            .format = format,
        };
        assert(walk.buffer.cursor <= walk.buffer.data.len);
        return walk;
    }

    /// The next glyph and its SID; null past the last glyph, or the charset's end.
    fn next(walk: *CharsetWalk) ?Named {
        assert(walk.glyph >= 1);
        if (walk.glyph >= walk.glyphs_count) return null;
        if (walk.left == 0) {
            if (walk.buffer.cursor + 2 > walk.buffer.data.len) return null;
            walk.sid = walk.buffer.get(2);
            const more: u32 = switch (walk.format) {
                0 => 0,
                1 => walk.buffer.get8(),
                else => walk.buffer.get(2),
            };
            walk.left = more + 1;
        }
        const named: Named = .{ .glyph = walk.glyph, .sid = @truncate(walk.sid) };
        walk.glyph += 1;
        walk.sid += 1;
        walk.left -= 1;
        assert(walk.glyph <= walk.glyphs_count);
        return named;
    }
};

/// The predefined charsets by their number (5176, 13 and appendix C), each written as a
/// font's own of format 1: the first SID of each run, and how many more follow it.
const predefined = [charsets_predefined][]const u8{
    predefined_charset(&.{.{ 1, 228 }}),
    predefined_charset(&.{
        .{ 1, 1 },     .{ 229, 238 }, .{ 13, 15 },   .{ 99, 99 },   .{ 239, 248 }, .{ 27, 28 },
        .{ 249, 266 }, .{ 109, 110 }, .{ 267, 318 }, .{ 158, 158 }, .{ 155, 155 }, .{ 163, 163 },
        .{ 319, 326 }, .{ 150, 150 }, .{ 164, 164 }, .{ 169, 169 }, .{ 327, 378 },
    }),
    predefined_charset(&.{
        .{ 1, 1 },     .{ 231, 232 }, .{ 235, 238 }, .{ 13, 15 },   .{ 99, 99 },   .{ 239, 248 },
        .{ 27, 28 },   .{ 249, 251 }, .{ 253, 266 }, .{ 109, 110 }, .{ 267, 270 }, .{ 272, 272 },
        .{ 300, 302 }, .{ 305, 305 }, .{ 314, 315 }, .{ 158, 158 }, .{ 155, 155 }, .{ 163, 163 },
        .{ 320, 326 }, .{ 150, 150 }, .{ 164, 164 }, .{ 169, 169 }, .{ 327, 346 },
    }),
};

/// The charset of a complete CID-keyed font, each glyph's CID its own number (5176, 18),
/// written as a font's own of format 2: what one that names a predefined charset has.
const every_cid = [_]u8{ 2, 0, 1, 0xff, 0xfe };

/// A charset of format 1 (5176, 13) of `runs`, each its first SID and its last.
fn predefined_charset(comptime runs: []const [2]u16) []const u8 {
    comptime {
        var bytes: []const u8 = &.{1};
        for (runs) |run_of| {
            const first, const last = run_of;
            assert(first <= last);
            assert(last < standard_strings.len);
            bytes = bytes ++ .{ first >> 8, first & 0xff, last - first };
        }
        return bytes;
    }
}

/// CFF's Standard encoding (5176, appendix B): each code's SID, 0 for a code it leaves
/// out. It runs through the standard strings in order, a run of codes at a time.
pub const standard_encoding: [codes]u16 = standard: {
    const Run = struct { code: u16, sid: u16, count: u16 };
    const runs = [_]Run{
        .{ .code = 32, .sid = 1, .count = 95 },
        .{ .code = 161, .sid = 96, .count = 15 },
        .{ .code = 177, .sid = 111, .count = 4 },
        .{ .code = 182, .sid = 115, .count = 4 },
        .{ .code = 186, .sid = 119, .count = 4 },
        .{ .code = 191, .sid = 123, .count = 1 },
        .{ .code = 193, .sid = 124, .count = 8 },
        .{ .code = 202, .sid = 132, .count = 2 },
        .{ .code = 205, .sid = 134, .count = 4 },
        .{ .code = 225, .sid = 138, .count = 1 },
        .{ .code = 227, .sid = 139, .count = 1 },
        .{ .code = 232, .sid = 140, .count = 4 },
        .{ .code = 241, .sid = 144, .count = 1 },
        .{ .code = 245, .sid = 145, .count = 1 },
        .{ .code = 248, .sid = 146, .count = 4 },
    };
    var table: [codes]u16 = @splat(0);
    for (runs) |run_of| {
        for (0..run_of.count) |k| table[run_of.code + k] = run_of.sid + k;
    }
    assert(table[255] == 0);
    break :standard table;
};

/// CFF's Expert encoding (5176, appendix B): each code's SID, 0 for a code it leaves
/// out. Generated from the note's table.
const expert_encoding: [codes]u16 = .{
    0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
    0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
    1,   229, 230, 0,   231, 232, 233, 234, 235, 236, 237, 238, 13,  14,  15,  99,
    239, 240, 241, 242, 243, 244, 245, 246, 247, 248, 27,  28,  249, 250, 251, 252,
    0,   253, 254, 255, 256, 257, 0,   0,   0,   258, 0,   0,   259, 260, 261, 262,
    0,   0,   263, 264, 265, 0,   266, 109, 110, 267, 268, 269, 0,   270, 271, 272,
    273, 274, 275, 276, 277, 278, 279, 280, 281, 282, 283, 284, 285, 286, 287, 288,
    289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 0,
    0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
    0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
    0,   304, 305, 306, 0,   0,   307, 308, 309, 310, 311, 0,   312, 0,   0,   313,
    0,   0,   314, 315, 0,   0,   316, 317, 318, 0,   0,   0,   158, 155, 163, 319,
    320, 321, 322, 323, 324, 325, 0,   0,   326, 150, 164, 169, 327, 328, 329, 330,
    331, 332, 333, 334, 335, 336, 337, 338, 339, 340, 341, 342, 343, 344, 345, 346,
    347, 348, 349, 350, 351, 352, 353, 354, 355, 356, 357, 358, 359, 360, 361, 362,
    363, 364, 365, 366, 367, 368, 369, 370, 371, 372, 373, 374, 375, 376, 377, 378,
};

/// A predefined encoding's SIDs by code (5176, 12): offset 0 Standard, 1 Expert. Null
/// for a font with an encoding of its own (`encoding`).
const encoding_standard = 0;
const encoding_expert = 1;
pub fn predefined_encoding(glyphs: Glyphs) ?*const [codes]u16 {
    comptime assert(encodings_predefined == encoding_expert + 1);
    assert(glyphs.count <= glyphs_max);
    return switch (glyphs.encoding_at) {
        encoding_standard => &standard_encoding,
        encoding_expert => &expert_encoding,
        else => null,
    };
}

/// The glyph name a SID stands for: a standard string, or one of the font's own.
pub fn glyph_name(font: *const Font, sid: u16) []const u8 {
    if (sid < standard_strings.len) return standard_strings[sid];
    const own = index_get(font.strings, sid - @as(u32, standard_strings.len));
    assert(own.data.len <= font.cff.data.len);
    return own.data;
}

/// A font's own encoding (5176, 12): each code's glyph, or null for a predefined one.
pub fn encoding(font: *const Font, glyphs: Glyphs) ?[codes]u16 {
    if (glyphs.encoding_at < encodings_predefined) return null;
    if (glyphs.encoding_at >= font.cff.data.len) return null;
    var out: [codes]u16 = @splat(0);
    assert(glyphs.count <= glyphs_max);
    var buffer = font.cff;
    buffer.seek(glyphs.encoding_at);
    const format_byte = buffer.get8();
    const format = format_byte & encoding_format_mask;
    if (buffer.cursor >= buffer.data.len) return out;
    const count = buffer.get8();
    var glyph: u16 = 1;
    for (0..count) |_| {
        if (format == 0) {
            if (buffer.cursor >= buffer.data.len) break;
            out[buffer.get8()] = glyph;
            glyph += 1;
            continue;
        }
        if (buffer.cursor + 2 > buffer.data.len) break;
        const first = buffer.get8();
        const left = buffer.get8();
        for (0..@as(u32, left) + 1) |k| {
            const code = @as(u32, first) + @as(u32, @intCast(k));
            if (code >= codes) break;
            out[code] = glyph;
            glyph += 1;
        }
    }
    const glyphs_named_most = @as(u32, count) * codes;
    assert(glyph <= 1 + glyphs_named_most);
    if (format_byte & encoding_has_supplements != 0) {
        encoding_supplements(font, glyphs, &buffer, &out);
    }
    return out;
}

/// An encoding's supplements, read from `buffer`'s cursor into `out` (5176, 12): their count,
/// then each a code and its glyph's SID, `.notdef` for one the charset hasn't.
fn encoding_supplements(font: *const Font, glyphs: Glyphs, buffer: *Buffer, out: *[codes]u16) void {
    assert(glyphs.count <= glyphs_max);
    assert(buffer.cursor <= buffer.data.len);
    const count = buffer.get8();
    for (0..count) |_| {
        const code_and_sid_bytes = 3;
        if (buffer.cursor + code_and_sid_bytes > buffer.data.len) break;
        const code = buffer.get8();
        const sid: u16 = @intCast(buffer.get(2));
        out[code] = @intCast(glyph_of_sid(font, glyphs, sid));
    }
}

/// A subroutine by its biased number (5177, 4.7); one out of range is none.
fn get_subr(index: Buffer, number: i32) Buffer {
    var buffer = index;
    const count = index_count(&buffer);
    const bias: i32 = if (count >= 33900) 32768 else if (count >= 1240) 1131 else 107;
    assert(bias > 0);
    const unbiased = @as(i64, number) + bias;
    if (unbiased < 0 or unbiased >= count) return .{};
    return index_get(index, @intCast(unbiased));
}

/// A CID font's local subroutines for one glyph, from the dictionary it selects.
fn cid_glyph_subrs(font: *const Font, glyph: u32) Buffer {
    assert(font.fd_select.data.len > 0);
    const font_dict = font_dict_of(font, glyph) orelse return .{};
    assert(font_dict.data.len <= font.cff.data.len);
    return get_subrs(font.cff, font_dict);
}

/// The font dictionary CID-keyed `font` draws glyph `glyph` by, as its FDSelect picks
/// (5176, 19); null for one it picks none for.
fn font_dict_of(font: *const Font, glyph: u32) ?Buffer {
    assert(font.fd_select.data.len > 0);
    const chosen = font_dict_index(font, glyph) orelse return null;
    assert(chosen < font_dicts_max);
    return index_get(font.font_dicts, chosen);
}

/// FDSelect picks a font dictionary by a byte (5176, 19), so a font has no more it can
/// pick.
pub const font_dicts_max = 1 << 8;
/// FDSelect format 3 (5176, 19): its format byte and its ranges' count, then each range's
/// first glyph and font dictionary, then the glyph past the last range.
const fd_ranges_at = 3;
const fd_range_first_bytes = 2;
const fd_range_bytes = fd_range_first_bytes + 1;
/// The halvings that find a glyph's range among format 3's, at most as many as a font
/// has glyphs: one more than it takes to halve them to one.
const fd_halvings_max = std.math.log2_int(u32, glyphs_max) + 1;

/// The font dictionary CID-keyed `font`'s FDSelect picks for glyph `glyph` (5176, 19), by its
/// byte (format 0) or its range (format 3). Null for a glyph it picks none for.
pub fn font_dict_index(font: *const Font, glyph: u32) ?u32 {
    assert(cid_keyed(font));
    var fd_select = font.fd_select;
    fd_select.seek(0);
    const format = fd_select.get8();
    if (format == 0) {
        fd_select.skip(glyph);
        return fd_select.get8();
    }
    if (format != 3) return null;
    const ranges = fd_select.get(2);
    var low: u32 = 0;
    var high: u32 = ranges;
    for (0..fd_halvings_max) |_| {
        if (low == high) break;
        const middle = low + (high - low) / 2;
        if (fd_range_first(font, middle) <= glyph) low = middle + 1 else high = middle;
    } else unreachable;
    assert(low == high);
    assert(low <= ranges);
    const ranges_starting_at_or_before = low;
    if (ranges_starting_at_or_before == 0) return null;
    const last = ranges_starting_at_or_before - 1;
    const past_the_last_range = glyph >= fd_range_first(font, last + 1);
    if (past_the_last_range) return null;
    var fd = font.fd_select;
    fd.seek(fd_ranges_at + @as(i64, last) * fd_range_bytes + fd_range_first_bytes);
    return fd.get8();
}

/// The first glyph of FDSelect format 3's range `range`, the sentinel for one past them.
fn fd_range_first(font: *const Font, range: u32) u32 {
    assert(range <= std.math.maxInt(u16) + 1);
    var fd_select = font.fd_select;
    fd_select.seek(fd_ranges_at + @as(i64, range) * fd_range_bytes);
    const first = fd_select.get(fd_range_first_bytes);
    assert(first <= std.math.maxInt(u16));
    return first;
}

/// Where a charstring draws to: counting vertices and their bounds (none until the
/// first point), or writing them.
pub const Context = struct {
    out: union(enum) { bounds: ?Box, vertices: []Vertex },
    first_x: f32 = 0,
    first_y: f32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    vertex_count: u32 = 0,

    pub const Box = struct { min_x: i32, max_x: i32, min_y: i32, max_y: i32 };

    /// The box grown to take in (x, y): one of just that point, for the first.
    fn take_in(box: ?Box, x: i32, y: i32) Box {
        const current = box orelse return .{ .min_x = x, .max_x = x, .min_y = y, .max_y = y };
        const grown: Box = .{
            .min_x = @min(current.min_x, x),
            .max_x = @max(current.max_x, x),
            .min_y = @min(current.min_y, y),
            .max_y = @max(current.max_y, y),
        };
        assert(grown.min_x <= grown.max_x);
        assert(grown.min_y <= grown.max_y);
        return grown;
    }

    fn vertex(context: *Context, kind: Vertex.Kind, points: [3][2]i32) void {
        assert(context.vertex_count < std.math.maxInt(u32));
        switch (context.out) {
            .bounds => |*box| {
                box.* = take_in(box.*, points[0][0], points[0][1]);
                if (kind == .cubic) {
                    box.* = take_in(box.*, points[1][0], points[1][1]);
                    box.* = take_in(box.*, points[2][0], points[2][1]);
                }
            },
            .vertices => |vertices| if (context.vertex_count < vertices.len) {
                vertices[context.vertex_count] = .{
                    .kind = kind,
                    .x = @truncate(points[0][0]),
                    .y = @truncate(points[0][1]),
                    .cx = @truncate(points[1][0]),
                    .cy = @truncate(points[1][1]),
                    .cx1 = @truncate(points[2][0]),
                    .cy1 = @truncate(points[2][1]),
                };
            },
        }
        context.vertex_count += 1;
        assert(context.vertex_count > 0);
    }

    pub fn close_shape(context: *Context) void {
        assert(context.vertex_count <= std.math.maxInt(u32) - 1);
        const before = context.vertex_count;
        if (context.first_x != context.x or context.first_y != context.y) {
            const start: [2]i32 = .{ to_int(context.first_x), to_int(context.first_y) };
            context.vertex(.line, .{ start, .{ 0, 0 }, .{ 0, 0 } });
        }
        const closing_lines_most = 1;
        assert(context.vertex_count - before <= closing_lines_most);
    }

    /// The point put at (x, y), a charstring's start, with no shape open to close.
    pub fn start_at(context: *Context, x: f32, y: f32) void {
        const before = context.vertex_count;
        context.x = x;
        context.y = y;
        context.first_x = x;
        context.first_y = y;
        assert(context.vertex_count == before);
    }

    /// The current point put at (x, y), drawing nothing and leaving the shape open, as a Type
    /// 1 charstring's `setcurrentpoint` puts it after a flex (Type 1, 6.4).
    pub fn put_point(context: *Context, x: f32, y: f32) void {
        context.x = x;
        context.y = y;
    }

    pub fn move_to(context: *Context, dx: f32, dy: f32) void {
        const before = context.vertex_count;
        context.close_shape();
        context.x += dx;
        context.y += dy;
        context.first_x = context.x;
        context.first_y = context.y;
        context.vertex(.move, .{ .{ to_int(context.x), to_int(context.y) }, .{ 0, 0 }, .{ 0, 0 } });
        const moves = 1;
        const closing_lines_most = 1;
        assert(context.vertex_count - before >= moves);
        assert(context.vertex_count - before <= moves + closing_lines_most);
    }

    pub fn line_to(context: *Context, dx: f32, dy: f32) void {
        context.x += dx;
        context.y += dy;
        context.vertex(.line, .{ .{ to_int(context.x), to_int(context.y) }, .{ 0, 0 }, .{ 0, 0 } });
        assert(context.vertex_count > 0);
    }

    pub fn curve_to(context: *Context, deltas: [6]f32) void {
        const before = context.vertex_count;
        assert(before < std.math.maxInt(u32));
        const cx1 = context.x + deltas[0];
        const cy1 = context.y + deltas[1];
        const cx2 = cx1 + deltas[2];
        const cy2 = cy1 + deltas[3];
        context.x = cx2 + deltas[4];
        context.y = cy2 + deltas[5];
        context.vertex(.cubic, .{
            .{ to_int(context.x), to_int(context.y) },
            .{ to_int(cx1), to_int(cy1) },
            .{ to_int(cx2), to_int(cy2) },
        });
        assert(context.vertex_count == before + 1);
    }
};

/// A coordinate to whole units, toward zero as C converts, held to 32 bits: NaN is 0.
/// The TrueType reader converts its coordinates through it too.
pub fn to_int(x: f32) i32 {
    if (!(x > -2147483648.0)) return if (x < 0) std.math.minInt(i32) else 0;
    if (!(x < 2147483648.0)) return std.math.maxInt(i32);
    const result: i32 = @intFromFloat(x);
    assert(@abs(@as(f32, @floatFromInt(result))) <= @abs(x) + 1);
    assert(result == 0 or (result < 0) == (x < 0));
    return result;
}

/// The most operators one glyph may run, subroutines and all: more is a damaged font
/// looping through its subroutines.
const operators_max = 1 << 20;
const stack_max = 48;
const subr_depth_max = 10;
/// Type 2 charstring operators (5177, appendix A), `escape` starting the flexes'.
const operators = struct {
    const hstem = 1;
    const vstem = 3;
    const vmoveto = 4;
    const rlineto = 5;
    const hlineto = 6;
    const vlineto = 7;
    const rrcurveto = 8;
    const callsubr = 10;
    const @"return" = 11;
    const endchar = 14;
    const hstemhm = 18;
    const hintmask = 19;
    const cntrmask = 20;
    const rmoveto = 21;
    const hmoveto = 22;
    const vstemhm = 23;
    const rcurveline = 24;
    const rlinecurve = 25;
    const vvcurveto = 26;
    const hhcurveto = 27;
    const callgsubr = 29;
    const vhcurveto = 30;
    const hvcurveto = 31;
};
const flexes = struct {
    const hflex = 34;
    const flex = 35;
    const hflex1 = 36;
    const flex1 = 37;
};
/// The first bytes of a charstring's numbers (5177, 3.2): 16 bits, one of its own from 32 up,
/// and 16.16 fixed point.
const number_16_bits = 28;
const numbers_from = 32;
const number_fixed = 255;

/// The interpreter's state: the operand stack and where it's reading.
const Machine = struct {
    stack: [stack_max]f32 = undefined,
    sp: u32 = 0,
    in_header: bool = true,
    mask_bits: u32 = 0,
    has_subrs: bool = false,
    subrs: Buffer,
    /// Where it's reading: the glyph's, or a subroutine's.
    charstring: Buffer,
    returns: [subr_depth_max]Buffer = undefined,
    depth: u32 = 0,
    /// What an `endchar` with four more operands asks for: an accented glyph.
    accent: ?Accent = null,
};

/// An accented glyph as `endchar` gives it (5177, appendix C): a base and an accent glyph by
/// their Standard encoding codes, the accent moved by (dx, dy) from the base's origin.
const Accent = struct { dx: f32, dy: f32, base: u8, accent: u8 };

/// What one operator did: carry on (clearing the stack or not), end the glyph, or
/// fail (a damaged charstring, which stb_truetype drew nothing for).
const Step = enum { clear, keep, done, failed };

/// How a charstring ended: drawn, drawn as an accented glyph still to be drawn, or
/// damaged.
const Ending = union(enum) { done, accented: Accent, failed };

/// Runs glyph `glyph`'s charstring into `context`, and for an accented glyph its base
/// and accent glyphs'. False for a damaged one.
pub fn run(font: *const Font, glyph: u32, context: *Context) bool {
    const accented = switch (run_charstring(font, glyph, context)) {
        .done => return true,
        .failed => return false,
        .accented => |accent| accent,
    };
    const glyphs = glyphs_of(font);
    const base = glyph_of_sid(font, glyphs, standard_encoding[accented.base]);
    const accent = glyph_of_sid(font, glyphs, standard_encoding[accented.accent]);
    const has_both_parts = base != 0 and accent != 0;
    if (!has_both_parts) return false;
    assert(base < glyphs.count);
    assert(accent < glyphs.count);
    context.start_at(0, 0);
    if (run_charstring(font, base, context) == .failed) return false;
    context.start_at(accented.dx, accented.dy);
    return run_charstring(font, accent, context) != .failed;
}

/// Runs one charstring into `context`, from wherever its point was put.
fn run_charstring(font: *const Font, glyph: u32, context: *Context) Ending {
    var machine: Machine = .{
        .subrs = font.subrs,
        .charstring = index_get(font.charstrings, glyph),
    };
    assert(machine.sp == 0);
    for (0..operators_max) |_| {
        const ended_without_endchar =
            machine.charstring.cursor >= machine.charstring.data.len;
        if (ended_without_endchar) return .failed;
        const step = run_operator(font, glyph, context, &machine);
        switch (step) {
            .clear => machine.sp = 0,
            .keep => {},
            .done => return if (machine.accent) |accent| .{ .accented = accent } else .done,
            .failed => return .failed,
        }
        assert(machine.sp <= stack_max);
    }
    return .failed;
}

fn run_operator(font: *const Font, glyph: u32, context: *Context, machine: *Machine) Step {
    assert(machine.sp <= stack_max);
    assert(machine.depth <= subr_depth_max);

    const code = machine.charstring.get8();
    switch (code) {
        operators.hintmask, operators.cntrmask => {
            const implicit_vstems = if (machine.in_header) machine.sp / 2 else 0;
            machine.mask_bits += implicit_vstems;
            machine.in_header = false;
            const mask_bytes = div_ceil(u64, machine.mask_bits, 8);
            machine.charstring.skip(@intCast(mask_bytes));
            return .clear;
        },
        operators.hstem, operators.vstem, operators.hstemhm, operators.vstemhm => {
            const stems = machine.sp / 2;
            machine.mask_bits += stems;
            return .clear;
        },
        operators.rmoveto,
        operators.vmoveto,
        operators.hmoveto,
        => return move_operator(context, machine, code),
        operators.rlineto,
        operators.hlineto,
        operators.vlineto,
        operators.rcurveline,
        operators.rlinecurve,
        => return line_operator(context, machine, code),
        operators.rrcurveto,
        operators.vvcurveto,
        operators.hhcurveto,
        operators.vhcurveto,
        operators.hvcurveto,
        => return curve_operator(context, machine, code),
        operators.callsubr,
        operators.callgsubr,
        => return call_operator(font, glyph, machine, code),
        operators.@"return" => {
            if (machine.depth == 0) return .failed;
            machine.depth -= 1;
            machine.charstring = machine.returns[machine.depth];
            return .keep;
        },
        operators.endchar => {
            context.close_shape();
            machine.accent = accent_of(machine.stack[0..machine.sp]);
            return .done;
        },
        escape => return flex_operator(context, machine),
        else => return push_number(machine, code),
    }
}

/// The accented glyph `endchar`'s operands ask for: its last four, the two codes Standard
/// encoding's; null for an `endchar` of fewer, or of codes outside a byte.
fn accent_of(operands: []const f32) ?Accent {
    assert(operands.len <= stack_max);
    if (operands.len < 4) return null;
    const last = operands[operands.len - 4 ..][0..4];
    const base = to_int(last[2]);
    const accent = to_int(last[3]);
    if (base < 0 or base >= codes) return null;
    if (accent < 0 or accent >= codes) return null;
    return .{ .dx = last[0], .dy = last[1], .base = @intCast(base), .accent = @intCast(accent) };
}

fn push_number(machine: *Machine, code: u8) Step {
    assert(machine.charstring.cursor >= 1);
    const is_number = code >= numbers_from or code == number_16_bits;
    if (!is_number) return .failed;
    var value: f32 = undefined;
    if (code == number_fixed) {
        const fixed: i32 = @bitCast(machine.charstring.get(4));
        const one = 1 << 16;
        value = @as(f32, @floatFromInt(fixed)) / one;
    } else {
        machine.charstring.skip(-1);
        const number: i16 = @bitCast(@as(u16, @truncate(read_int(&machine.charstring))));
        value = @floatFromInt(number);
    }
    if (machine.sp >= stack_max) return .failed;
    machine.stack[machine.sp] = value;
    machine.sp += 1;
    assert(machine.sp <= stack_max);
    return .keep;
}

fn move_operator(context: *Context, machine: *Machine, code: u8) Step {
    const by_both = code == operators.rmoveto;
    assert(by_both or code == operators.vmoveto or code == operators.hmoveto);
    machine.in_header = false;
    const operands = machine.stack[0..machine.sp];
    switch (code) {
        operators.rmoveto => {
            if (operands.len < 2) return .failed;
            context.move_to(operands[operands.len - 2], operands[operands.len - 1]);
        },
        operators.vmoveto => {
            if (operands.len < 1) return .failed;
            context.move_to(0, operands[operands.len - 1]);
        },
        else => {
            if (operands.len < 1) return .failed;
            context.move_to(operands[operands.len - 1], 0);
        },
    }
    assert(!machine.in_header);
    return .clear;
}

/// A line operator (5177, 4.1): the whole lines its operands give, any past the last drawing
/// nothing more, as fonts end a run of curves with an operator of none.
fn line_operator(context: *Context, machine: *Machine, code: u8) Step {
    const operands = machine.stack[0..machine.sp];
    assert(operands.len <= stack_max);
    var i: u32 = 0;
    switch (code) {
        operators.rlineto => {
            while (i + 1 < operands.len) : (i += 2) context.line_to(operands[i], operands[i + 1]);
        },
        operators.hlineto, operators.vlineto => {
            var across = code == operators.hlineto;
            while (i < operands.len) : (i += 1) {
                if (across) context.line_to(operands[i], 0) else context.line_to(0, operands[i]);
                across = !across;
            }
        },
        operators.rcurveline => {
            const a_curve_and_a_line = 6 + 2;
            if (operands.len < a_curve_and_a_line) return .clear;
            while (i + 5 < operands.len - 2) : (i += 6) context.curve_to(operands[i..][0..6].*);
            if (i + 1 >= operands.len) return .failed;
            context.line_to(operands[i], operands[i + 1]);
        },
        else => {
            assert(code == operators.rlinecurve);
            const a_line_and_a_curve = 2 + 6;
            if (operands.len < a_line_and_a_curve) return .clear;
            while (i + 1 < operands.len - 6) : (i += 2) {
                context.line_to(operands[i], operands[i + 1]);
            }
            if (i + 5 >= operands.len) return .failed;
            context.curve_to(operands[i..][0..6].*);
        },
    }
    assert(i <= operands.len);
    return .clear;
}

/// A curve operator (5177, 4.1): the whole curves its operands give, as `line_operator`
/// draws its lines.
fn curve_operator(context: *Context, machine: *Machine, code: u8) Step {
    const operands = machine.stack[0..machine.sp];
    assert(operands.len <= stack_max);
    var i: u32 = 0;
    switch (code) {
        operators.rrcurveto => {
            while (i + 5 < operands.len) : (i += 6) context.curve_to(operands[i..][0..6].*);
        },
        operators.vhcurveto, operators.hvcurveto => {
            var vertical = code == operators.vhcurveto;
            while (i + 3 < operands.len) : (i += 4) {
                const last: f32 = if (operands.len - i == 5) operands[i + 4] else 0;
                if (vertical) {
                    const at = operands[i..][0..4];
                    context.curve_to(.{ 0, at[0], at[1], at[2], at[3], last });
                } else {
                    const at = operands[i..][0..4];
                    context.curve_to(.{ at[0], 0, at[1], at[2], last, at[3] });
                }
                vertical = !vertical;
            }
        },
        else => {
            const starts_and_ends_level = code == operators.hhcurveto;
            assert(starts_and_ends_level or code == operators.vvcurveto);
            var first: f32 = 0;
            if (operands.len & 1 != 0) {
                first = operands[0];
                i = 1;
            }
            while (i + 3 < operands.len) : (i += 4) {
                if (starts_and_ends_level) {
                    const at = operands[i..][0..4];
                    context.curve_to(.{ at[0], first, at[1], at[2], at[3], 0 });
                } else {
                    const at = operands[i..][0..4];
                    context.curve_to(.{ first, at[0], at[1], at[2], 0, at[3] });
                }
                first = 0;
            }
        },
    }
    assert(i <= operands.len);
    return .clear;
}

fn call_operator(font: *const Font, glyph: u32, machine: *Machine, code: u8) Step {
    const local = code == operators.callsubr;
    assert(local or code == operators.callgsubr);
    assert(machine.depth <= subr_depth_max);
    if (local and !machine.has_subrs) {
        if (font.fd_select.data.len > 0) machine.subrs = cid_glyph_subrs(font, glyph);
        machine.has_subrs = true;
    }
    if (machine.sp < 1) return .failed;
    machine.sp -= 1;
    const number = to_int(machine.stack[machine.sp]);
    if (machine.depth >= subr_depth_max) return .failed;
    machine.returns[machine.depth] = machine.charstring;
    machine.depth += 1;
    machine.charstring = get_subr(if (local) machine.subrs else font.global_subrs, number);
    if (machine.charstring.data.len == 0) return .failed;
    machine.charstring.cursor = 0;
    assert(machine.depth >= 1);
    return .keep;
}

/// The flex operators, after the escape byte. Their depth is ignored: always curves.
fn flex_operator(context: *Context, machine: *Machine) Step {
    const flex_kind = machine.charstring.get8();
    const operands = machine.stack[0..machine.sp];
    assert(operands.len <= stack_max);
    switch (flex_kind) {
        flexes.hflex => {
            if (operands.len < 7) return .failed;
            context.curve_to(.{ operands[0], 0, operands[1], operands[2], operands[3], 0 });
            context.curve_to(.{ operands[4], 0, operands[5], -operands[2], operands[6], 0 });
        },
        flexes.flex => {
            if (operands.len < 13) return .failed;
            context.curve_to(operands[0..6].*);
            context.curve_to(operands[6..12].*);
        },
        flexes.hflex1 => {
            if (operands.len < 9) return .failed;
            const at = operands[0..9];
            context.curve_to(.{ at[0], at[1], at[2], at[3], at[4], 0 });
            context.curve_to(.{ at[5], 0, at[6], at[7], at[8], -(at[1] + at[3] + at[7]) });
        },
        flexes.flex1 => {
            if (operands.len < 11) return .failed;
            const dx = operands[0] + operands[2] + operands[4] + operands[6] + operands[8];
            const dy = operands[1] + operands[3] + operands[5] + operands[7] + operands[9];
            var dx6 = operands[10];
            var dy6 = operands[10];
            if (@abs(dx) > @abs(dy)) dy6 = -dy else dx6 = -dx;
            context.curve_to(operands[0..6].*);
            context.curve_to(.{ operands[6], operands[7], operands[8], operands[9], dx6, dy6 });
        },
        else => return .failed,
    }
    assert(context.vertex_count >= 2);
    return .clear;
}

test "random data is refused or read for its glyphs without a crash" {
    var prng = std.Random.DefaultPrng.init(0x636666);
    var bytes: [256]u8 = undefined;
    for (0..3000) |_| {
        prng.random().bytes(&bytes);
        bytes[0] = 1;
        bytes[2] = 4;
        const font = init(&bytes, 0) orelse continue;
        const glyphs = glyphs_of(&font);
        const sids = try charset(std.testing.allocator, &font, glyphs);
        defer std.testing.allocator.free(sids);
        for (sids) |sid| _ = glyph_name(&font, sid);
        _ = encoding(&font, glyphs);
    }
}

/// The bare CFF table of an OpenType font, as a PDF embeds one.
fn cff_table(otf: []const u8) []const u8 {
    const table = sfnt.table_at(otf, 0, "CFF ").?;
    return otf[table.offset..][0..table.length];
}

test "a font's charset names its glyphs, by standard strings and its own" {
    const font = init(cff_table(@embedFile("../testdata/fonts/GoCubic.otf")), 0).?;
    const glyphs = glyphs_of(&font);
    try std.testing.expectEqual(@as(u32, 13), glyphs.count);
    try std.testing.expect(!glyphs.cid);
    const sids = try charset(std.testing.allocator, &font, glyphs);
    defer std.testing.allocator.free(sids);
    try std.testing.expectEqualStrings(".notdef", glyph_name(&font, sids[0]));
    try std.testing.expectEqualStrings("comma", glyph_name(&font, sids[1]));
    try std.testing.expectEqualStrings("A", glyph_name(&font, sids[3]));
    const own_encoding = encoding(&font, glyphs);
    try std.testing.expect(own_encoding == null);
    try std.testing.expectEqual(&standard_encoding, predefined_encoding(glyphs).?);
}

test "each predefined charset names a font's glyphs in its own order, .notdef past its last" {
    const font = init(cff_table(@embedFile("../testdata/fonts/GoCubic.otf")), 0).?;
    var glyphs = glyphs_of(&font);
    const charsets = [charsets_predefined]struct { count: u32, last: []const u8, zero: u16 }{
        .{ .count = 229, .last = "zcaron", .zero = 17 },
        .{ .count = 166, .last = "Ydieresissmall", .zero = 0 },
        .{ .count = 87, .last = "commainferior", .zero = 0 },
    };
    const names_past_any_charset = 2;
    for (charsets, 0..) |expected, number| {
        glyphs.charset_at = @intCast(number);
        glyphs.count = standard_strings.len + names_past_any_charset;
        const sids = try charset(std.testing.allocator, &font, glyphs);
        defer std.testing.allocator.free(sids);
        try std.testing.expectEqualStrings("space", glyph_name(&font, sids[1]));
        const last = glyph_name(&font, sids[expected.count - 1]);
        try std.testing.expectEqualStrings(expected.last, last);
        for (sids[expected.count..]) |sid| try std.testing.expectEqual(@as(u16, 0), sid);
        var seen: std.StaticBitSet(standard_strings.len) = .empty;
        for (sids[1..expected.count]) |sid| {
            try std.testing.expect(!seen.isSet(sid));
            seen.set(sid);
        }
        const zero_sid = 17;
        const zero_at = glyph_of_sid(&font, glyphs, zero_sid);
        try std.testing.expectEqual(expected.zero, zero_at);
        const zero_oldstyle_sid = 239;
        const has_old_style = glyph_of_sid(&font, glyphs, zero_oldstyle_sid) != 0;
        try std.testing.expectEqual(expected.zero == 0, has_old_style);
    }
}

test "a CID-keyed font without a charset of its own has each glyph's CID its number" {
    const font = init(cff_table(@embedFile("../testdata/fonts/GoCubic.otf")), 0).?;
    var glyphs = glyphs_of(&font);
    glyphs.cid = true;
    glyphs.count = glyphs_max;
    for (0..charsets_predefined) |number| {
        glyphs.charset_at = @intCast(number);
        const cids = try charset(std.testing.allocator, &font, glyphs);
        defer std.testing.allocator.free(cids);
        for (cids, 0..) |cid, glyph| try std.testing.expectEqual(glyph, cid);
    }
}

test "a glyph is found by its SID, and .notdef for one no glyph has" {
    const font = init(cff_table(@embedFile("../testdata/fonts/GoCubic.otf")), 0).?;
    const glyphs = glyphs_of(&font);
    const sids = try charset(std.testing.allocator, &font, glyphs);
    defer std.testing.allocator.free(sids);
    try std.testing.expectEqual(@as(u32, 3), glyph_of_sid(&font, glyphs, sids[3]));
    try std.testing.expectEqual(@as(u32, 0), glyph_of_sid(&font, glyphs, 390));
}

test "a font made from a TrueType one gives its FontMatrix in 2048ths" {
    const font = init(cff_table(@embedFile("../testdata/fonts/GoCubic.otf")), 0).?;
    const matrix = top_matrix(&font).?;
    try std.testing.expectApproxEqRel(@as(f32, 1.0 / 2048.0), matrix[0], 1e-6);
    try std.testing.expectApproxEqRel(@as(f32, 1.0 / 2048.0), matrix[3], 1e-6);
    try std.testing.expect(!cid_keyed(&font));
}

test "an encoding's supplements give codes glyphs by SID, past its own codes" {
    const table = cff_table(@embedFile("../testdata/fonts/GoCubic.otf"));
    const sids_font = init(table, 0).?;
    const sids = try charset(std.testing.allocator, &sids_font, glyphs_of(&sids_font));
    defer std.testing.allocator.free(sids);
    const own_of_b_alone = [_]u8{ encoding_has_supplements, 1, 'B', 2 };
    const sid_no_glyph_has = [_]u8{ 0x01, 0x80 };
    const supplements = [_]u8{ 'A', 0, @intCast(sids[3]), 'C' } ++ sid_no_glyph_has;
    const parts = [_][]const u8{ table, &own_of_b_alone, &supplements };
    const data = try std.mem.concat(std.testing.allocator, u8, &parts);
    defer std.testing.allocator.free(data);
    const font = init(data, 0).?;
    var glyphs = glyphs_of(&font);
    glyphs.encoding_at = @intCast(table.len);
    const codes_glyphs = encoding(&font, glyphs).?;
    try std.testing.expectEqual(@as(u16, 1), codes_glyphs['B']);
    try std.testing.expectEqual(@as(u16, 3), codes_glyphs['A']);
    try std.testing.expectEqual(@as(u16, 0), codes_glyphs['C']);
    try std.testing.expectEqual(@as(u16, 0), codes_glyphs['D']);
}

test "the predefined encodings name their codes' glyphs by standard string" {
    try std.testing.expectEqualStrings("A", standard_strings[standard_encoding['A']]);
    try std.testing.expectEqualStrings("Lslash", standard_strings[standard_encoding[0xE8]]);
    try std.testing.expectEqualStrings("germandbls", standard_strings[standard_encoding[0xFB]]);
    try std.testing.expectEqualStrings(".notdef", standard_strings[standard_encoding[0x80]]);
    try std.testing.expectEqualStrings("Asmall", standard_strings[expert_encoding['a']]);
    try std.testing.expectEqualStrings("ff", standard_strings[expert_encoding['V']]);
}

test "a real number operand is read by its nibbles, and a damaged one as none" {
    const reals = [_]struct { bytes: []const u8, value: f32 }{
        .{ .bytes = &.{ 30, 0x0a, 0x00, 0x1f }, .value = 0.001 },
        .{ .bytes = &.{ 30, 0xe2, 0xa5, 0xc3, 0xff }, .value = -2.5e-3 },
        .{ .bytes = &.{ 30, 0x1b, 0x3f }, .value = 1e3 },
        .{ .bytes = &.{139 + 7}, .value = 7 },
    };
    const damaged = [_][]const u8{
        &.{ 30, 0x1d, 0xff },
        &.{ 30, 0x11, 0x11 },
    };
    for (reals) |real| {
        var buffer: Buffer = .{ .data = real.bytes };
        try std.testing.expectApproxEqRel(real.value, read_number(&buffer), 1e-6);
    }
    for (damaged) |bytes| {
        var buffer: Buffer = .{ .data = bytes };
        try std.testing.expectEqual(@as(f32, 0), read_number(&buffer));
    }
}

test "a drawing operator draws the whole segments its operands give, none for too few" {
    const line_operators = [_]u8{
        operators.rlineto,    operators.hlineto,    operators.vlineto,
        operators.rcurveline, operators.rlinecurve,
    };
    for (line_operators, [_]u32{ 2, 1, 1, 8, 8 }) |code, for_one_segment| {
        try test_whole_segments(line_operator, code, for_one_segment);
    }
    const curve_operators = [_]u8{
        operators.rrcurveto, operators.vvcurveto, operators.hhcurveto,
        operators.vhcurveto, operators.hvcurveto,
    };
    for (curve_operators, [_]u32{ 6, 4, 4, 4, 4 }) |code, for_one_segment| {
        try test_whole_segments(curve_operator, code, for_one_segment);
    }
}

fn test_whole_segments(
    draw: fn (*Context, *Machine, u8) Step,
    code: u8,
    for_one_segment: u32,
) !void {
    const one = for_one_segment;
    for ([_]u32{ 0, one - 1, one, one + 1 }) |given| {
        var machine: Machine = .{ .subrs = .{}, .charstring = .{} };
        @memset(machine.stack[0..given], 10);
        machine.sp = given;
        var context: Context = .{ .out = .{ .bounds = null } };
        try std.testing.expectEqual(Step.clear, draw(&context, &machine, code));
        try std.testing.expectEqual(given >= one, context.vertex_count > 0);
    }
}

test "endchar's last four operands ask for an accented glyph by Standard codes" {
    const accent = accent_of(&.{ 120, 25, 'u', 0xC8 }).?;
    try std.testing.expectEqual(@as(f32, 120), accent.dx);
    try std.testing.expectEqual(@as(u8, 'u'), accent.base);
    const accent_name = standard_strings[standard_encoding[accent.accent]];
    try std.testing.expectEqualStrings("dieresis", accent_name);
    const with_a_width_before = accent_of(&.{ 500, 120, 25, 'u', 0xC8 });
    try std.testing.expectEqual(accent, with_a_width_before.?);
    try std.testing.expect(accent_of(&.{ 25, 'u', 0xC8 }) == null);
    const past_a_byte = 300;
    try std.testing.expect(accent_of(&.{ 120, 25, 'u', past_a_byte }) == null);
}

test "a CID-keyed font's FDSelect picks each glyph's font dictionary, by range or by byte" {
    const format_3 = 3;
    const three_ranges = [_]u8{ 0, 3 };
    const from_0_dictionary_0 = [_]u8{ 0, 0, 0 };
    const from_10_none = [_]u8{ 0, 10, 2 };
    const from_10_dictionary_1 = [_]u8{ 0, 10, 1 };
    const to_30 = [_]u8{ 0, 30 };
    const ranges = [_]u8{format_3} ++ three_ranges ++ from_0_dictionary_0 ++ from_10_none ++
        from_10_dictionary_1 ++ to_30;
    const matrix_twice_the_size = [_]u8{ 141, 139, 139, 141, 139, 139, 12, 7 };
    const no_matrix = [_]u8{ 139, 17 };
    const dicts = [_]u8{ 0, 2, 1, 1, 9, 11 } ++ matrix_twice_the_size ++ no_matrix;
    const whole: [64]u8 = @splat(0);
    var font: Font = .{
        .cff = .{ .data = &whole },
        .fd_select = .{ .data = &ranges },
        .font_dicts = .{ .data = &dicts },
    };
    try std.testing.expect(cid_keyed(&font));
    try std.testing.expectEqual(@as(?u32, 0), font_dict_index(&font, 0));
    try std.testing.expectEqual(@as(?u32, 0), font_dict_index(&font, 9));
    try std.testing.expectEqual(@as(?u32, 1), font_dict_index(&font, 10));
    try std.testing.expectEqual(@as(?u32, 1), font_dict_index(&font, 29));
    try std.testing.expectEqual(@as(?u32, null), font_dict_index(&font, 30));
    try std.testing.expectEqual(@as(u32, 2), font_dicts_count(&font));
    const matrix = font_dict_matrix(&font, 0).?;
    try std.testing.expectEqual(@as(f32, 2), matrix[0]);
    try std.testing.expectEqual(@as(f32, 2), matrix[3]);
    try std.testing.expect(font_dict_matrix(&font, 1) == null);
    const past_its_dictionaries = 2;
    try std.testing.expect(font_dict_matrix(&font, past_its_dictionaries) == null);
    const format_0 = 0;
    const a_byte_a_glyph = [_]u8{ format_0, 1, 0, 1 };
    font.fd_select = .{ .data = &a_byte_a_glyph };
    try std.testing.expectEqual(@as(?u32, 1), font_dict_index(&font, 0));
    try std.testing.expectEqual(@as(?u32, 0), font_dict_index(&font, 1));
    try std.testing.expectEqual(@as(?u32, 1), font_dict_index(&font, 2));
    try std.testing.expectEqual(@as(?u32, 0), font_dict_index(&font, 1000));
}

test "an FDSelect of the most ranges finds each glyph's in a bounded number of halvings" {
    const ranges_count = std.math.maxInt(u16);
    var ranges: [fd_ranges_at + ranges_count * fd_range_bytes + fd_range_first_bytes]u8 =
        undefined;
    ranges[0] = 3;
    std.mem.writeInt(u16, ranges[1..3], ranges_count, .big);
    for (0..ranges_count + 1) |range| {
        const at = fd_ranges_at + range * fd_range_bytes;
        std.mem.writeInt(u16, ranges[at..][0..2], @intCast(range), .big);
        if (range < ranges_count) ranges[at + fd_range_first_bytes] = @truncate(range);
    }
    const whole: [1]u8 = .{0};
    const font: Font = .{ .cff = .{ .data = &whole }, .fd_select = .{ .data = &ranges } };
    for (0..ranges_count) |glyph| {
        const index = font_dict_index(&font, @intCast(glyph));
        try std.testing.expectEqual(@as(?u32, @as(u8, @truncate(glyph))), index);
    }
    try std.testing.expectEqual(@as(?u32, null), font_dict_index(&font, ranges_count));
}
