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
/// The longest name a saved book's file is given, with its number and its extension.
pub const file_bytes_max = bytes_max + std.fmt.count(" {d}", .{numbers_max}) + ".".len +
    extension_bytes_max;

/// The name given a title with nothing a name keeps: the name any article has.
const fallback = "Article";

comptime {
    assert(fallback.len < bytes_max);
}

/// `title` as a file's name, into `buffer`: whole characters `keeps` keeps, while they fit,
/// spaces for the rest, `fallback` for none. A name it gives, given again, is the same.
pub fn of(buffer: *[bytes_max]u8, title: []const u8) []const u8 {
    var length: u32 = 0;
    var at: u32 = 0;
    while (at < title.len) {
        const character = unicode.character_at(title, at);
        const len = if (character) |found| found.len else 1;
        const kept = if (character) |found| keeps(found.cp) else false;
        const c: []const u8 = if (kept) title[at..][0..len] else " ";
        at += len;
        const at_start = length == 0;
        const after_space = !at_start and buffer[length - 1] == ' ';
        if (c[0] == ' ' and (at_start or after_space)) continue;
        const would_be_hidden = at_start and c[0] == '.';
        if (would_be_hidden) continue;
        if (length + c.len > buffer.len) break;
        @memcpy(buffer[length..][0..c.len], c);
        length += @intCast(c.len);
        assert(length <= buffer.len);
    }
    while (length > 0 and trimmed_from_end(buffer[length - 1])) length -= 1;
    if (length == 0) {
        @memcpy(buffer[0..fallback.len], fallback);
        length = fallback.len;
    }
    const name = buffer[0..length];
    assert(is_name(name));
    return name;
}

/// Whether `byte` ends no name.
fn trimmed_from_end(byte: u8) bool {
    return byte == ' ' or byte == '.';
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
    const half_a_character = "A\xc3 .";
    const latin_1 = "Caf\xe9?";
    const cut_on_a_character = @as([bytes_max - 1]u8, @splat('y')) ++ "\u{e9}";
    const titles = [_][]const u8{
        half_a_character, latin_1, "\xff.\xfe a", cut_on_a_character, "a . . .",
    };
    for (titles) |title| {
        const once = of(&first, title);
        try std.testing.expect(std.unicode.utf8ValidateSlice(once));
        try std.testing.expectEqualStrings(once, of(&second, once));
    }
    try std.testing.expectEqualStrings("A", of(&first, half_a_character));
    try std.testing.expectEqualStrings("Caf", of(&first, latin_1));
    try std.testing.expectEqual(@as(usize, bytes_max - 1), of(&first, cut_on_a_character).len);
}
