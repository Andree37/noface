//! The name a book noface saves is given from its title, and the folder a source's books
//! are saved in (article_download.zig, source_lines.zig `Store.folder_of`): one rule for
//! both, so a folder kept by name is the one its books were saved in.
const std = @import("std");
const assert = std.debug.assert;
const unicode = @import("../text/unicode.zig");

/// The longest name a saved book's file or folder is given, its title's: a reading
/// list's folder in the Articles folder (catalog.zig `OneList`) among them.
pub const bytes_max = 96;

/// The most a name is numbered to, after it, to tell the files of one title in one
/// folder apart (article_download.zig `free_name`).
pub const numbers_max = std.math.maxInt(u16);
/// The longest extension a saved book's file has: an EPUB's, or a PDF's.
pub const extension_bytes_max = "epub".len;
/// The longest name a saved book's file is given: its title's, a space and its number,
/// a dot and its extension.
pub const file_bytes_max = bytes_max + std.fmt.count(" {d}", .{numbers_max}) + ".".len +
    extension_bytes_max;

/// The name given a title with nothing a name keeps: the name any article has.
const fallback = "Article";

comptime {
    assert(fallback.len < bytes_max);
}

/// `title` as a file's name, into `buffer`: UTF-8 always, a byte of the title that isn't
/// text (a Latin-1 é) made a space, as is what a file system's name can't hold or a
/// reader wouldn't want in one; runs of spaces made one; whole characters kept while
/// they fit; never starting or ending with a space or a dot (a hidden file's start, which
/// the library's walk passes over); `fallback` for a title with nothing left. Every
/// character it keeps it keeps again, and nothing it trims is left to trim, so a name it
/// gives, given again, is the same name (`is_name`).
pub fn of(buffer: *[bytes_max]u8, title: []const u8) []const u8 {
    var length: u32 = 0;
    var at: u32 = 0;
    while (at < title.len) {
        // A byte that isn't text stands for a character not kept: a space, as one is
        const character = unicode.character_at(title, at);
        const len = if (character) |found| found.len else 1;
        const kept = if (character) |found| keeps(found.cp) else false;
        const c: []const u8 = if (kept) title[at..][0..len] else " ";
        at += len;
        const spaced = length == 0 or buffer[length - 1] == ' ';
        if (c[0] == ' ' and spaced) continue; // None at the start, nor two together
        if (c[0] == '.' and length == 0) continue; // A hidden file's start: the walk skips it
        if (length + c.len > buffer.len) break; // Cut on a character
        @memcpy(buffer[length..][0..c.len], c);
        length += @intCast(c.len);
        assert(length <= buffer.len);
    }
    // Never ending on a space or a dot
    while (length > 0 and (buffer[length - 1] == ' ' or buffer[length - 1] == '.')) length -= 1;
    // Nothing a file name keeps: the name any article has, in `buffer` as every name is
    if (length == 0) {
        @memcpy(buffer[0..fallback.len], fallback); // Fits, as asserted at compile time
        length = fallback.len;
    }
    const name = buffer[0..length];
    assert(is_name(name));
    return name;
}

/// Whether a name keeps the character `cp`: any past ASCII, and of ASCII's, letters,
/// digits, and the marks a title is written with that a file system's name holds.
fn keeps(cp: u21) bool {
    assert(cp <= unicode.code_point_max);
    if (cp >= unicode.ascii_end) return true;
    const byte: u8 = @intCast(cp);
    return std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, " -_,.'()&!", byte) != null;
}

/// Whether `name` is one `of` gives: UTF-8 of characters a name keeps, no two spaces
/// together, starting and ending with neither a space nor a dot, and fitting.
// Assertions: it is the check itself, which `of` asserts, read over any bytes
fn is_name(name: []const u8) bool {
    if (name.len == 0 or name.len > bytes_max) return false;
    if (!unicode.is_utf8(name)) return false;
    for ([_]u8{ name[0], name[name.len - 1] }) |end| {
        if (end == ' ' or end == '.') return false;
    }
    if (std.mem.indexOf(u8, name, "  ") != null) return false;
    var characters: unicode.Characters = .{ .text = name };
    while (characters.next()) |character| {
        if (!keeps(character.cp)) return false;
    }
    return true;
}

test "a title is made a file's name a file system holds" {
    var buffer: [bytes_max]u8 = undefined;
    try std.testing.expectEqualStrings("Why async Rust", of(&buffer, "Why async Rust?"));
    try std.testing.expectEqualStrings("a b c", of(&buffer, "a/b:c"));
    try std.testing.expectEqualStrings("Article", of(&buffer, "...///"));
    try std.testing.expectEqualStrings("NET Blog", of(&buffer, ".NET Blog"));
    try std.testing.expectEqualStrings("Caf\u{e9}", of(&buffer, "Caf\u{e9}"));
    var many: [bytes_max + 20]u8 = undefined;
    @memset(&many, 'y');
    try std.testing.expectEqual(@as(usize, bytes_max), of(&buffer, &many).len);
}

test "a name given, given again, is the same name, whatever the title's bytes" {
    var first: [bytes_max]u8 = undefined;
    var second: [bytes_max]u8 = undefined;
    // Half a character before a space and a dot; a title in Latin-1, its é the byte E9;
    // a character cut at the end: each named as text, and the same name again
    var long: [bytes_max + 1]u8 = undefined;
    @memset(long[0 .. bytes_max - 1], 'y');
    @memcpy(long[bytes_max - 1 ..], "\u{e9}");
    const titles = [_][]const u8{ "A\xc3 .", "Caf\xe9?", "\xff.\xfe a", &long, "a . . ." };
    for (titles) |title| {
        const once = of(&first, title);
        try std.testing.expect(std.unicode.utf8ValidateSlice(once));
        try std.testing.expectEqualStrings(once, of(&second, once));
    }
    try std.testing.expectEqualStrings("A", of(&first, "A\xc3 ."));
    try std.testing.expectEqualStrings("Caf", of(&first, "Caf\xe9?"));
    try std.testing.expectEqual(@as(usize, bytes_max - 1), of(&first, &long).len);
}
