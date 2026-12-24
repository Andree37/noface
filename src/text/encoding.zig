//! The encodings text from the web is read in, as the WHATWG Encoding Standard has
//! them: UTF-8, in which noface reads all text, and windows-1252, which the labels
//! "iso-8859-1", "latin1" and "us-ascii" name too (Encoding 4.2), read into UTF-8. A
//! page or a list that names any other is read as UTF-8, its bytes that aren't left
//! for whoever writes them to replace.
const std = @import("std");
const assert = std.debug.assert;
const unicode = @import("unicode.zig");

pub const Encoding = enum { utf_8, windows_1252 };

/// The labels of each encoding read here (Encoding 4.2, "Names and labels").
const utf_8_labels = [_][]const u8{
    "unicode-1-1-utf-8", "unicode11utf8", "unicode20utf8", "utf-8", "utf8", "x-unicode20utf8",
};
const windows_1252_labels = [_][]const u8{
    "ansi_x3.4-1968", "ascii",           "cp1252",     "cp819",     "csisolatin1",
    "ibm819",         "iso-8859-1",      "iso-ir-100", "iso8859-1", "iso88591",
    "iso_8859-1",     "iso_8859-1:1987", "l1",         "latin1",    "us-ascii",
    "windows-1252",   "x-cp1252",
};
/// What a label is trimmed of first: ASCII whitespace (Encoding 4.2, "get an encoding",
/// and Infra's ASCII whitespace: tab, line feed, form feed, carriage return, space).
const label_whitespace = "\t\n\x0c\r ";
const byte_order_mark = "\xef\xbb\xbf";

/// The bytes windows-1252 reads as characters other than their own code points, 0x80
/// to 0x9F (Encoding 9, index-windows-1252.txt, WHATWG's, CC BY 4.0: listed in
/// THIRD_PARTY_NOTICES.md); 0x81, 0x8D, 0x8F, 0x90 and 0x9D are their own there too.
const windows_1252_high = [32]u21{
    0x20ac, 0x0081, 0x201a, 0x0192, 0x201e, 0x2026, 0x2020, 0x2021,
    0x02c6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008d, 0x017d, 0x008f,
    0x0090, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014,
    0x02dc, 0x2122, 0x0161, 0x203a, 0x0153, 0x009d, 0x017e, 0x0178,
};
const windows_1252_high_start = 0x80;

/// The most bytes one windows-1252 byte takes in UTF-8: the characters of 0x80 to
/// 0x9F take three (U+20AC, €), as every one below U+10000 does at most (RFC 3629, 3).
const utf8_bytes_per_byte_max = 3;
const utf8_three_bytes_end = 0x10000;

comptime {
    for (windows_1252_high) |code_point| {
        assert(code_point >= windows_1252_high_start);
        assert(code_point < utf8_three_bytes_end);
    }
}

/// The encoding `label` names (Encoding 4.2, "get an encoding"), as its whitespace
/// trimmed and its case ignored: null for none read here.
pub fn labelled(label: []const u8) ?Encoding {
    const name = std.mem.trim(u8, label, label_whitespace);
    assert(name.len <= label.len);
    for (utf_8_labels) |known| if (std.ascii.eqlIgnoreCase(name, known)) return .utf_8;
    for (windows_1252_labels) |known| {
        if (std.ascii.eqlIgnoreCase(name, known)) return .windows_1252;
    }
    return null;
}

/// The encoding `bytes` are read in: UTF-8 when they start with its byte order mark,
/// which wins over what they say (Encoding 6, "decode", its BOM sniff); else the one
/// `declared`, the label they give themselves, names, when it's one read here; else
/// UTF-8.
pub fn of(bytes: []const u8, declared: ?[]const u8) Encoding {
    if (std.mem.startsWith(u8, bytes, byte_order_mark)) return .utf_8;
    const label = declared orelse return .utf_8;
    return labelled(label) orelse .utf_8;
}

/// The character windows-1252 reads `byte` as (Encoding 9, its single-byte decoder):
/// ASCII and 0xA0 to 0xFF as their own code points, 0x80 to 0x9F as the index has them.
pub fn windows_1252_character(byte: u8) u21 {
    const high = byte >= windows_1252_high_start and
        byte < windows_1252_high_start + windows_1252_high.len;
    const code_point: u21 = if (high) windows_1252_high[byte - windows_1252_high_start] else byte;
    assert(code_point >= byte);
    assert(!high or code_point >= windows_1252_high_start);
    return code_point;
}

/// `bytes`, in `encoding`, as UTF-8 of `bytes_max` bytes at most: the bytes themselves
/// when they're UTF-8 already, else decoded into `alloc`; either way, read for no longer
/// than both `bytes` and `alloc`'s memory live. Text longer than that is refused before
/// any memory is taken for it.
pub fn utf8(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    encoding: Encoding,
    bytes_max: u32,
) error{ OutOfMemory, TooLarge }![]const u8 {
    if (bytes.len > bytes_max) return error.TooLarge;
    const text = switch (encoding) {
        .utf_8 => bytes,
        .windows_1252 => try utf8_of_windows_1252(alloc, bytes, bytes_max),
    };
    assert(text.len <= bytes_max);
    assert(text.len >= bytes.len);
    return text;
}

/// `bytes`, in windows-1252, into `alloc` as UTF-8 of `bytes_max` bytes at most:
/// measured first, so the memory taken is what the text takes, and none past the most.
fn utf8_of_windows_1252(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    bytes_max: u32,
) error{ OutOfMemory, TooLarge }![]u8 {
    assert(bytes.len <= bytes_max);
    var buffer: [unicode.character_bytes_max]u8 = undefined;
    var length: u64 = 0;
    for (bytes) |byte| length += utf8_of_byte(byte, &buffer).len;
    if (length > bytes_max) return error.TooLarge;
    const out = try alloc.alloc(u8, @intCast(length));
    var at: u32 = 0;
    for (bytes) |byte| {
        const character = utf8_of_byte(byte, &buffer);
        @memcpy(out[at..][0..character.len], character);
        at += @intCast(character.len);
    }
    assert(at == length);
    assert(length <= bytes.len * utf8_bytes_per_byte_max);
    return out;
}

/// The character windows-1252 reads `byte` as, in UTF-8, in `buffer`.
fn utf8_of_byte(byte: u8, buffer: *[unicode.character_bytes_max]u8) []const u8 {
    // Every code point of the index is a character, which always encodes
    const character = unicode.encode(windows_1252_character(byte), buffer).?;
    assert(character.len > 0);
    assert(character.len <= utf8_bytes_per_byte_max);
    return character;
}

test "labels name their encodings, trimmed and in any case (Encoding 4.2)" {
    try std.testing.expectEqual(Encoding.windows_1252, labelled(" ISO-8859-1\t").?);
    try std.testing.expectEqual(Encoding.windows_1252, labelled("Latin1").?);
    try std.testing.expectEqual(Encoding.windows_1252, labelled("windows-1252").?);
    try std.testing.expectEqual(Encoding.utf_8, labelled("UTF8").?);
    try std.testing.expectEqual(null, labelled("shift_jis"));
    try std.testing.expectEqual(null, labelled("iso-8859-1x"));
}

test "a byte order mark wins over a label; an unknown label reads as UTF-8" {
    try std.testing.expectEqual(Encoding.utf_8, of("\xef\xbb\xbfcaf\xc3\xa9", "latin1"));
    try std.testing.expectEqual(Encoding.windows_1252, of("caf\xe9", "latin1"));
    try std.testing.expectEqual(Encoding.utf_8, of("caf\xe9", "koi8-r"));
    try std.testing.expectEqual(Encoding.utf_8, of("caf\xe9", null));
}

test "windows-1252 reads into UTF-8, its 0x80 to 0x9F by the index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const read = try utf8(alloc, "caf\xe9 \x80 \x93q\x94 \x81 \xff", .windows_1252, 64);
    try std.testing.expectEqualStrings("caf\u{e9} \u{20ac} \u{201c}q\u{201d} \u{81} \u{ff}", read);
    // UTF-8 is its own bytes, read where they are
    const own = "caf\u{e9}";
    try std.testing.expectEqual(own.ptr, (try utf8(alloc, own, .utf_8, own.len)).ptr);
    // Past the most, as fetched or as read into UTF-8, is refused
    try std.testing.expectError(error.TooLarge, utf8(alloc, own, .utf_8, own.len - 1));
    try std.testing.expectError(error.TooLarge, utf8(alloc, "\x80\x80", .windows_1252, 5));
    try std.testing.expectEqual(6, (try utf8(alloc, "\x80\x80", .windows_1252, 6)).len);
}
