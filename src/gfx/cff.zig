//! CFF outlines, the kind OpenType fonts (.otf) keep their glyphs in: the font's
//! indexes and dictionaries, and the Type 2 charstrings each glyph is drawn by; and
//! what a bare CFF font, as a PDF embeds one, says of its glyphs beyond their outlines:
//! each one's name or CID (its charset), and which glyph each code is (its encoding).
//!
//! A port of stb_truetype's reader, so glyphs come out exactly as it drew them,
//! except that every read stays inside the font: a damaged font draws blank glyphs,
//! never past its end. Hinting is ignored, as stb_truetype ignored it.
const std = @import("std");
const assert = std.debug.assert;
const Vertex = @import("outline.zig").Vertex;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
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

    fn get8(buffer: *Buffer) u8 {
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

    fn skip(buffer: *Buffer, count: i64) void {
        assert(buffer.cursor <= buffer.data.len);
        buffer.seek(@as(i64, buffer.cursor) + count);
        assert(buffer.cursor <= buffer.data.len);
    }

    /// A big-endian number of `bytes_count` bytes, 1 to 4 (0 for any other count).
    fn get(buffer: *Buffer, bytes_count: u32) u32 {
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

/// An integer operand of a dictionary or charstring, as the C code read it: a
/// 32-bit pattern, which may stand for a negative number.
// Assertions: it reads a font, outside data: every byte reads as some number.
fn read_int(buffer: *Buffer) u32 {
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
    // A reserved byte: no number
    return 0;
}

fn skip_operand(buffer: *Buffer) void {
    const code = buffer.peek8();
    assert(code >= 28);
    if (code != 30) {
        _ = read_int(buffer);
        return;
    }
    // A real number: nibbles up to one that ends it
    buffer.skip(1);
    while (buffer.cursor < buffer.data.len) {
        const byte = buffer.get8();
        if (byte & 0xf == 0xf or byte >> 4 == 0xf) break;
    }
    assert(buffer.cursor <= buffer.data.len);
}

/// The operands of the dictionary entry `key`, or none.
fn dict_get(buffer: *Buffer, key: u32) Buffer {
    // Operators are a byte, or 12 and a byte
    assert(key <= 0x1ff);
    buffer.seek(0);
    // Each entry takes at least its operator's byte
    while (buffer.cursor < buffer.data.len) {
        const start = buffer.cursor;
        // Each operand takes at least a byte; past the end, `peek8` gives 0
        while (buffer.peek8() >= 28) skip_operand(buffer);
        const end = buffer.cursor;
        var operator: u32 = buffer.get8();
        if (operator == 12) operator = @as(u32, buffer.get8()) | 0x100;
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
    dict_get_ints(&dict, 18, &private);
    if (private[0] == 0 or private[1] == 0) return .{};
    var whole = cff;
    var private_dict = whole.range(private[1], private[0]);
    var subrs_offset = [1]u32{0};
    dict_get_ints(&private_dict, 19, &subrs_offset);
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
        comptime assert(field_type == Buffer); // Each part a stretch of the font's bytes
        @field(moved, name) = buffer_moved(@field(font, name), from, to);
    }
    assert(moved.cff.data.len == font.cff.data.len);
    return moved;
}

/// Part `buffer` of `from` as the same part of `to`.
fn buffer_moved(buffer: Buffer, from: []const u8, to: []const u8) Buffer {
    if (buffer.data.len == 0) return .{};
    // usize: an address, which the part's place in the font is the distance from
    const at: usize = @intFromPtr(buffer.data.ptr) - @intFromPtr(from.ptr);
    assert(at + buffer.data.len <= from.len); // A part of the font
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
    buffer.seek(buffer.get8()); // The header's size
    _ = get_index(&buffer); // Names
    const top_dict_index = get_index(&buffer);
    var top_dict = index_get(top_dict_index, 0);
    font.strings = get_index(&buffer);
    font.global_subrs = get_index(&buffer);
    var charstrings = [1]u32{0};
    var charstring_type = [1]u32{2};
    var fd_array = [1]u32{0};
    var fd_select = [1]u32{0};
    dict_get_ints(&top_dict, 17, &charstrings);
    dict_get_ints(&top_dict, 0x100 | 6, &charstring_type);
    dict_get_ints(&top_dict, 0x100 | 36, &fd_array);
    dict_get_ints(&top_dict, 0x100 | 37, &fd_select);
    font.subrs = get_subrs(buffer, top_dict);
    font.top_dict = top_dict;
    // Type 2 charstrings only
    if (charstring_type[0] != 2) return null;
    if (charstrings[0] == 0) return null;
    if (fd_array[0] != 0) {
        // A CID font: each glyph picks its font dictionary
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
/// Top dictionary operators (5176, table 9): the charset's and the encoding's offsets,
/// and the one a CID-keyed font starts with.
const operator_charset = 15;
const operator_encoding = 16;
const operator_ros = 0x100 | 30;
/// Offsets below these name the predefined charsets and encodings (5176, 13 and 12).
const charsets_predefined = 3;
const encodings_predefined = 2;
/// An encoding's format byte: its format in the low bits, the high one marking
/// supplements, which aren't read.
const encoding_format_mask = 0x7f;
/// A code a simple font's encoding gives a glyph: a byte.
const codes = 256;

/// What a font says of its glyphs beyond their outlines (5176, 13 and 12).
pub const Glyphs = struct {
    count: u32,
    charset_at: u32, // Below `charsets_predefined`: a predefined charset
    encoding_at: u32, // Below `encodings_predefined`: a predefined encoding
    cid: bool, // CID-keyed: its charset gives CIDs, not names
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
    if (glyphs.charset_at < charsets_predefined) {
        // The predefined ISOAdobe charset: glyph i is SID i (Expert ones are rare in PDFs)
        for (sids, 0..) |*sid, i| sid.* = if (i < standard_strings.len) @intCast(i) else 0;
        return sids;
    }
    var buffer = font.cff;
    buffer.seek(glyphs.charset_at);
    const format = buffer.get8();
    var glyph: u32 = 1;
    // Each turn names a glyph or a range of them: no more turns than glyphs
    for (0..glyphs.count) |_| {
        if (glyph >= glyphs.count or buffer.cursor + 2 > buffer.data.len) break;
        const first = buffer.get(2);
        const left: u32 = switch (format) {
            0 => 0,
            1 => buffer.get8(),
            else => buffer.get(2),
        };
        for (0..left + 1) |k| {
            if (glyph >= glyphs.count) break;
            sids[glyph] = @truncate(first + k);
            glyph += 1;
        }
    }
    assert(sids.len == glyphs.count);
    return sids;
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
    const format = buffer.get8() & encoding_format_mask;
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
    // Each code read names one glyph past `.notdef`: no more than a byte's codes a turn
    assert(glyph <= 1 + @as(u32, count) * codes);
    return out;
}

/// A subroutine by its biased number.
// Assertions: the number comes from the font, outside data: one out of range is none.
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
    var fd_select = font.fd_select;
    fd_select.seek(0);
    const format = fd_select.get8();
    var selector: ?u32 = null;
    if (format == 0) {
        fd_select.skip(glyph);
        selector = fd_select.get8();
    } else if (format == 3) {
        const ranges = fd_select.get(2);
        var start = fd_select.get(2);
        for (0..ranges) |_| {
            const value = fd_select.get8();
            const end = fd_select.get(2);
            if (glyph >= start and glyph < end) {
                selector = value;
                break;
            }
            start = end;
        }
    }
    assert(fd_select.cursor <= fd_select.data.len);
    const chosen = selector orelse return .{};
    return get_subrs(font.cff, index_get(font.font_dicts, chosen));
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

    fn close_shape(context: *Context) void {
        assert(context.vertex_count <= std.math.maxInt(u32) - 1);
        const before = context.vertex_count;
        if (context.first_x != context.x or context.first_y != context.y) {
            const start: [2]i32 = .{ to_int(context.first_x), to_int(context.first_y) };
            context.vertex(.line, .{ start, .{ 0, 0 }, .{ 0, 0 } });
        }
        assert(context.vertex_count - before <= 1); // A line back to the start, at most
    }

    fn move_to(context: *Context, dx: f32, dy: f32) void {
        const before = context.vertex_count;
        context.close_shape();
        context.x += dx;
        context.y += dy;
        context.first_x = context.x;
        context.first_y = context.y;
        context.vertex(.move, .{ .{ to_int(context.x), to_int(context.y) }, .{ 0, 0 }, .{ 0, 0 } });
        // The move, after the last shape's closing line if it needed one
        assert(context.vertex_count - before >= 1);
        assert(context.vertex_count - before <= 2);
    }

    fn line_to(context: *Context, dx: f32, dy: f32) void {
        context.x += dx;
        context.y += dy;
        context.vertex(.line, .{ .{ to_int(context.x), to_int(context.y) }, .{ 0, 0 }, .{ 0, 0 } });
        assert(context.vertex_count > 0);
    }

    fn curve_to(context: *Context, deltas: [6]f32) void {
        const before = context.vertex_count;
        assert(before < std.math.maxInt(u32)); // Room to count one more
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
        assert(context.vertex_count == before + 1); // One curve, its two control points in it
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

/// The interpreter's state: the operand stack and where it's reading.
const Machine = struct {
    stack: [stack_max]f32 = undefined,
    sp: u32 = 0,
    in_header: bool = true,
    mask_bits: u32 = 0,
    has_subrs: bool = false,
    subrs: Buffer,
    charstring: Buffer, // Where it's reading: the glyph's, or a subroutine's
    returns: [subr_depth_max]Buffer = undefined,
    depth: u32 = 0,
};

/// What one operator did: carry on (clearing the stack or not), end the glyph, or
/// fail (a damaged charstring, which stb_truetype drew nothing for).
const Step = enum { clear, keep, done, failed };

/// Runs glyph `glyph`'s charstring into `context`. False for a damaged one.
pub fn run(font: *const Font, glyph: u32, context: *Context) bool {
    var machine: Machine = .{
        .subrs = font.subrs,
        .charstring = index_get(font.charstrings, glyph),
    };
    assert(machine.sp == 0);
    for (0..operators_max) |_| {
        if (machine.charstring.cursor >= machine.charstring.data.len) return false; // No endchar
        const step = run_operator(font, glyph, context, &machine);
        switch (step) {
            .clear => machine.sp = 0,
            .keep => {},
            .done => return true,
            .failed => return false,
        }
        assert(machine.sp <= stack_max);
    }
    return false;
}

fn run_operator(font: *const Font, glyph: u32, context: *Context, machine: *Machine) Step {
    assert(machine.sp <= stack_max);
    assert(machine.depth <= subr_depth_max);

    const code = machine.charstring.get8();
    switch (code) {
        0x13, 0x14 => {
            // Hintmask and cntrmask: an implicit vstem first, then the mask's bytes
            if (machine.in_header) machine.mask_bits += machine.sp / 2;
            machine.in_header = false;
            machine.charstring.skip(@intCast(div_ceil(u64, machine.mask_bits, 8)));
            return .clear;
        },
        0x01, 0x03, 0x12, 0x17 => {
            machine.mask_bits += machine.sp / 2; // Stems: each pair is one more mask bit
            return .clear;
        },
        0x15, 0x04, 0x16 => return move_operator(context, machine, code),
        0x05, 0x06, 0x07, 0x18, 0x19 => return line_operator(context, machine, code),
        0x08, 0x1a, 0x1b, 0x1e, 0x1f => return curve_operator(context, machine, code),
        0x0a, 0x1d => return call_operator(font, glyph, machine, code),
        0x0b => {
            if (machine.depth == 0) return .failed;
            machine.depth -= 1;
            machine.charstring = machine.returns[machine.depth];
            return .keep;
        },
        0x0e => {
            context.close_shape();
            return .done;
        },
        0x0c => return flex_operator(context, machine),
        else => return push_number(machine, code),
    }
}

fn push_number(machine: *Machine, code: u8) Step {
    assert(machine.charstring.cursor >= 1);
    if (code != 255 and code != 28 and code < 32) return .failed; // Reserved
    var value: f32 = undefined;
    if (code == 255) {
        // 16.16 fixed point
        const fixed: i32 = @bitCast(machine.charstring.get(4));
        value = @as(f32, @floatFromInt(fixed)) / 0x10000;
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
    assert(code == 0x15 or code == 0x04 or code == 0x16);
    machine.in_header = false;
    const operands = machine.stack[0..machine.sp];
    switch (code) {
        0x15 => {
            if (operands.len < 2) return .failed;
            context.move_to(operands[operands.len - 2], operands[operands.len - 1]);
        },
        0x04 => {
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

fn line_operator(context: *Context, machine: *Machine, code: u8) Step {
    const operands = machine.stack[0..machine.sp];
    assert(operands.len <= stack_max);
    var i: u32 = 0;
    switch (code) {
        0x05 => {
            if (operands.len < 2) return .failed;
            while (i + 1 < operands.len) : (i += 2) context.line_to(operands[i], operands[i + 1]);
        },
        0x06, 0x07 => {
            // Lines that turn by a right angle each time, starting across or down
            if (operands.len < 1) return .failed;
            var across = code == 0x06;
            while (i < operands.len) : (i += 1) {
                if (across) context.line_to(operands[i], 0) else context.line_to(0, operands[i]);
                across = !across;
            }
        },
        0x18 => {
            // Curves, then a line
            if (operands.len < 8) return .failed;
            while (i + 5 < operands.len - 2) : (i += 6) context.curve_to(operands[i..][0..6].*);
            if (i + 1 >= operands.len) return .failed;
            context.line_to(operands[i], operands[i + 1]);
        },
        else => {
            // Lines, then a curve
            assert(code == 0x19);
            if (operands.len < 8) return .failed;
            while (i + 1 < operands.len - 6) : (i += 2) {
                context.line_to(operands[i], operands[i + 1]);
            }
            if (i + 5 >= operands.len) return .failed;
            context.curve_to(operands[i..][0..6].*);
        },
    }
    return .clear;
}

fn curve_operator(context: *Context, machine: *Machine, code: u8) Step {
    const operands = machine.stack[0..machine.sp];
    assert(operands.len <= stack_max);
    var i: u32 = 0;
    switch (code) {
        0x08 => {
            if (operands.len < 6) return .failed;
            while (i + 5 < operands.len) : (i += 6) context.curve_to(operands[i..][0..6].*);
        },
        0x1e, 0x1f => {
            // Curves whose ends turn by a right angle each time
            if (operands.len < 4) return .failed;
            var vertical = code == 0x1e;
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
            // Curves that start and end level (hhcurveto) or upright (vvcurveto)
            assert(code == 0x1a or code == 0x1b);
            if (operands.len < 4) return .failed;
            var first: f32 = 0;
            if (operands.len & 1 != 0) {
                first = operands[0];
                i = 1;
            }
            while (i + 3 < operands.len) : (i += 4) {
                if (code == 0x1b) {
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
    return .clear;
}

fn call_operator(font: *const Font, glyph: u32, machine: *Machine, code: u8) Step {
    assert(code == 0x0a or code == 0x1d);
    assert(machine.depth <= subr_depth_max);
    if (code == 0x0a and !machine.has_subrs) {
        if (font.fd_select.data.len > 0) machine.subrs = cid_glyph_subrs(font, glyph);
        machine.has_subrs = true;
    }
    if (machine.sp < 1) return .failed;
    machine.sp -= 1;
    const number = to_int(machine.stack[machine.sp]);
    if (machine.depth >= subr_depth_max) return .failed;
    machine.returns[machine.depth] = machine.charstring;
    machine.depth += 1;
    machine.charstring = get_subr(if (code == 0x0a) machine.subrs else font.global_subrs, number);
    if (machine.charstring.data.len == 0) return .failed;
    machine.charstring.cursor = 0;
    return .keep;
}

/// The flex operators, after the escape byte. Their depth is ignored: always curves.
fn flex_operator(context: *Context, machine: *Machine) Step {
    const flex_kind = machine.charstring.get8();
    const operands = machine.stack[0..machine.sp];
    assert(operands.len <= stack_max);
    switch (flex_kind) {
        0x22 => {
            if (operands.len < 7) return .failed;
            context.curve_to(.{ operands[0], 0, operands[1], operands[2], operands[3], 0 });
            context.curve_to(.{ operands[4], 0, operands[5], -operands[2], operands[6], 0 });
        },
        0x23 => {
            if (operands.len < 13) return .failed;
            context.curve_to(operands[0..6].*);
            context.curve_to(operands[6..12].*);
        },
        0x24 => {
            if (operands.len < 9) return .failed;
            const at = operands[0..9];
            context.curve_to(.{ at[0], at[1], at[2], at[3], at[4], 0 });
            context.curve_to(.{ at[5], 0, at[6], at[7], at[8], -(at[1] + at[3] + at[7]) });
        },
        0x25 => {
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
    assert(context.vertex_count > 0);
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
// Assertions: it reads a test font's table directory, data from outside the code.
fn cff_table(otf: []const u8) []const u8 {
    const tables = std.mem.readInt(u16, otf[4..6], .big);
    for (0..tables) |t| {
        const record = otf[12 + t * 16 ..][0..16];
        if (!std.mem.eql(u8, record[0..4], "CFF ")) continue;
        const at = std.mem.readInt(u32, record[8..12], .big);
        const len = std.mem.readInt(u32, record[12..16], .big);
        return otf[at..][0..len];
    }
    return "";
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
    try std.testing.expect(encoding(&font, glyphs) == null); // The standard one
}
