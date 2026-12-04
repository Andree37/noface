//! What a bare CFF font (Adobe Technical Note 5176) says of its glyphs beyond their
//! outlines, which gfx/cff.zig draws: how many there are, each one's name or CID (its
//! charset), and, for a font with an encoding of its own, which glyph each code is.
//! A PDF's simple CFF font finds its glyphs by name; a CID-keyed one by CID.
const std = @import("std");
const assert = std.debug.assert;
const strings = @import("cff_strings.zig");

/// The most glyphs a CFF font has: its glyph count is 16 bits.
pub const glyphs_max = 65536;

/// An INDEX (5176, 5): its items' count and where they are.
const Index = struct {
    count: u32 = 0,
    off_size: u32 = 0,
    offsets_at: u32 = 0,
    data_at: u32 = 0, // Where the items' bytes start, less one, as offsets count from 1
    end: u32 = 0,

    /// Item `i`'s bytes, or nothing for one past the font's end.
    fn item(x: Index, font: []const u8, i: u32) []const u8 {
        if (i >= x.count) return "";
        // An INDEX with items has an offset size of 1 to 4, as `index_at` made it
        assert(x.off_size >= 1);
        assert(x.off_size <= 4);
        const start = offset(font, x.offsets_at + i * x.off_size, x.off_size);
        const finish = offset(font, x.offsets_at + (i + 1) * x.off_size, x.off_size);
        const a = @as(u64, x.data_at) + start;
        const b = @as(u64, x.data_at) + finish;
        if (start == 0 or a > b or b > font.len) return "";
        assert(a <= b);
        return font[@intCast(a)..@intCast(b)];
    }
};

pub const Info = struct {
    glyphs: u32,
    charset_at: u32, // 0, 1 and 2 are the predefined charsets
    encoding_at: u32, // 0 and 1 are the predefined encodings
    cid: bool, // CID-keyed: its charset gives CIDs, not names
    strings: Index,
};

/// The font's top DICT read: its glyph count, charset, encoding, and whether it's
/// CID-keyed. Null for data that isn't a CFF font.
pub fn info(font: []const u8) ?Info {
    if (font.len < 4 or font.len > std.math.maxInt(u32)) return null;
    const header_size = font[2];
    const names = index_at(font, header_size) orelse return null;
    const top = index_at(font, names.end) orelse return null;
    const strs = index_at(font, top.end) orelse return null;
    // Each INDEX ends past where it starts, so the next one is read further on
    assert(top.end > names.end);
    assert(strs.end > top.end);
    var d: Dict = .{};
    d.read(top.item(font, 0));
    const charstrings_at = d.get(17) orelse return null;
    const charstrings = index_at(font, charstrings_at) orelse return null;
    if (charstrings.count == 0) return null;
    const out: Info = .{
        .glyphs = charstrings.count,
        .charset_at = d.get(15) orelse 0,
        .encoding_at = d.get(16) orelse 0,
        .cid = d.get(0x0c00 | 30) != null,
        .strings = strs,
    };
    assert(out.glyphs <= glyphs_max);
    return out;
}

/// Each glyph's SID (or, CID-keyed, its CID), by glyph index; glyph 0 is `.notdef`.
pub fn charset(alloc: std.mem.Allocator, font: []const u8, i: Info) error{OutOfMemory}![]u16 {
    assert(i.glyphs > 0);
    assert(i.glyphs <= glyphs_max);
    const sids = try alloc.alloc(u16, i.glyphs);
    @memset(sids, 0);
    if (i.charset_at <= 2) {
        // The predefined ISOAdobe charset: glyph i is SID i (Expert ones are rare in PDFs)
        for (sids, 0..) |*s, g| s.* = if (g < strings.names.len) @intCast(g) else 0;
        return sids;
    }
    if (i.charset_at >= font.len) return sids;
    const format = font[i.charset_at];
    var at: u32 = i.charset_at + 1;
    var g: u32 = 1;
    // Each turn names a glyph or a range of them: no more turns than glyphs
    for (0..i.glyphs) |_| {
        if (g >= i.glyphs or at + 2 > font.len) break;
        const first = u16_at(font, at);
        if (format == 0) {
            sids[g] = first;
            g += 1;
            at += 2;
            continue;
        }
        const left: u32 = if (format == 1) byte_at(font, at + 2) else u16_at(font, at + 2);
        at += if (format == 1) 3 else 4;
        for (0..left + 1) |k| {
            if (g >= i.glyphs) break;
            sids[g] = @truncate(first + k);
            g += 1;
        }
    }
    assert(sids.len == i.glyphs);
    return sids;
}

/// The glyph name a SID stands for: a standard string, or one of the font's own.
pub fn name(font: []const u8, i: Info, sid: u16) []const u8 {
    if (sid < strings.names.len) return strings.names[sid];
    return i.strings.item(font, sid - @as(u32, strings.names.len));
}

/// A font's own encoding (5176, 12): each code's glyph, or null for a predefined one.
pub fn encoding(font: []const u8, i: Info) ?[256]u16 {
    if (i.encoding_at <= 1 or i.encoding_at >= font.len) return null;
    var out: [256]u16 = @splat(0);
    const format = font[i.encoding_at] & 0x7f; // The high bit marks supplements, not read
    var at = i.encoding_at + 1;
    if (at >= font.len) return out;
    const count = font[at];
    at += 1;
    var g: u16 = 1;
    for (0..count) |_| {
        if (format == 0) {
            if (at >= font.len) break;
            out[font[at]] = g;
            g += 1;
            at += 1;
        } else {
            if (at + 2 > font.len) break;
            const first = font[at];
            const left = font[at + 1];
            at += 2;
            for (0..@as(u32, left) + 1) |k| {
                const code = @as(u32, first) + @as(u32, @intCast(k));
                if (code > 255) break;
                out[code] = g;
                g += 1;
            }
        }
    }
    assert(g >= 1);
    // Each code read names one glyph past `.notdef`: no more than 256 a turn
    assert(g <= 1 + @as(u32, count) * 256);
    return out;
}

/// A top DICT's operators and their first operand (5176, 4): enough for the offsets
/// read here.
const Dict = struct {
    keys: [32]u16 = undefined,
    values: [32]u32 = undefined,
    count: u32 = 0,

    fn get(d: *const Dict, key: u16) ?u32 {
        for (d.keys[0..d.count], d.values[0..d.count]) |k, v| {
            if (k == key) return v;
        }
        return null;
    }

    fn read(d: *Dict, bytes: []const u8) void {
        // An item of a font, which `info` keeps to 32 bits
        assert(bytes.len <= std.math.maxInt(u32));
        var operand: i64 = 0;
        var i: u32 = 0;
        while (i < bytes.len) {
            const b0 = bytes[i];
            if (b0 <= 21) {
                var key: u16 = b0;
                i += 1;
                if (b0 == 12) {
                    if (i >= bytes.len) return;
                    key = 0x0c00 | @as(u16, bytes[i]);
                    i += 1;
                }
                if (d.count < d.keys.len and operand >= 0 and operand <= std.math.maxInt(u32)) {
                    d.keys[d.count] = key;
                    d.values[d.count] = @intCast(operand);
                    d.count += 1;
                }
                continue;
            }
            const n = number(bytes, i) orelse return;
            operand = n.value;
            i += n.size;
        }
        assert(d.count <= d.keys.len);
    }
};

/// A DICT operand at `i` and its size in bytes; a real reads as 0 (no offset is one).
fn number(bytes: []const u8, i: u32) ?struct { value: i64, size: u32 } {
    assert(i < bytes.len);
    const b0 = bytes[i];
    const rest = bytes.len - i;
    if (b0 >= 32 and b0 <= 246) return .{ .value = @as(i64, b0) - 139, .size = 1 };
    if (b0 >= 247 and b0 <= 250 and rest >= 2) {
        return .{ .value = (@as(i64, b0) - 247) * 256 + bytes[i + 1] + 108, .size = 2 };
    }
    if (b0 >= 251 and b0 <= 254 and rest >= 2) {
        return .{ .value = -(@as(i64, b0) - 251) * 256 - bytes[i + 1] - 108, .size = 2 };
    }
    if (b0 == 28 and rest >= 3) {
        const bits = @as(u16, bytes[i + 1]) << 8 | bytes[i + 2];
        return .{ .value = @as(i16, @bitCast(bits)), .size = 3 };
    }
    if (b0 == 29 and rest >= 5) {
        const v = std.mem.readInt(i32, bytes[i + 1 ..][0..4], .big);
        return .{ .value = v, .size = 5 };
    }
    if (b0 == 30) {
        // A real: its nibbles up to the end mark (0xf in either half)
        var k: u32 = i + 1;
        while (k < bytes.len) : (k += 1) {
            if (bytes[k] & 0x0f == 0x0f or bytes[k] >> 4 == 0x0f) break;
        }
        assert(k > i);
        return .{ .value = 0, .size = k - i + 1 };
    }
    return null;
}

/// The INDEX at `at`, or null for one that doesn't fit the font.
fn index_at(font: []const u8, at: u32) ?Index {
    if (@as(u64, at) + 2 > font.len) return null;
    const count = u16_at(font, at);
    if (count == 0) return .{ .end = at + 2 };
    if (@as(u64, at) + 3 > font.len) return null;
    const off_size = font[at + 2];
    if (off_size < 1 or off_size > 4) return null;
    const offsets_at = at + 3;
    const offsets_end = @as(u64, offsets_at) + (@as(u64, count) + 1) * off_size;
    if (offsets_end > font.len) return null;
    const last = offset(font, @intCast(offsets_end - off_size), off_size);
    const end = offsets_end - 1 + last;
    if (end > font.len) return null;
    const out: Index = .{
        .count = count,
        .off_size = off_size,
        .offsets_at = offsets_at,
        .data_at = @intCast(offsets_end - 1),
        .end = @intCast(end),
    };
    // The offsets come first, then the items' bytes, which end the INDEX
    assert(out.data_at > out.offsets_at);
    assert(out.end >= out.data_at);
    return out;
}

fn offset(font: []const u8, at: u32, size: u32) u32 {
    assert(size >= 1);
    assert(size <= 4);
    var v: u32 = 0;
    for (0..size) |k| v = v << 8 | byte_at(font, at + @as(u32, @intCast(k)));
    return v;
}

fn byte_at(font: []const u8, at: u32) u8 {
    return if (at < font.len) font[at] else 0;
}

fn u16_at(font: []const u8, at: u32) u16 {
    return @as(u16, byte_at(font, at)) << 8 | byte_at(font, at + 1);
}

test "random data is refused or read without a crash" {
    var prng = std.Random.DefaultPrng.init(0x636666);
    var bytes: [256]u8 = undefined;
    for (0..3000) |_| {
        prng.random().bytes(&bytes);
        bytes[0] = 1;
        bytes[2] = 4;
        const i = info(&bytes) orelse continue;
        const sids = try charset(std.testing.allocator, &bytes, i);
        defer std.testing.allocator.free(sids);
        for (sids) |s| _ = name(&bytes, i, s);
        _ = encoding(&bytes, i);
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
    const font = cff_table(@embedFile("../testdata/fonts/GoCubic.otf"));
    const i = info(font).?;
    try std.testing.expectEqual(@as(u32, 13), i.glyphs);
    try std.testing.expect(!i.cid);
    const sids = try charset(std.testing.allocator, font, i);
    defer std.testing.allocator.free(sids);
    try std.testing.expectEqualStrings(".notdef", name(font, i, sids[0]));
    try std.testing.expectEqualStrings("comma", name(font, i, sids[1]));
    try std.testing.expectEqualStrings("A", name(font, i, sids[3]));
    try std.testing.expect(encoding(font, i) == null); // The standard one
}
