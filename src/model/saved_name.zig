//! The name a book noface saves is given from its title, and the folder a source's books
//! are saved in (article_download.zig, source_lines.zig `Store.folder_of`): one rule for
//! both, so a folder kept by name is the one its books were saved in.
const std = @import("std");
const assert = std.debug.assert;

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

/// `title` as a file's name, into `buffer`: what a file system's name can't hold, or a
/// reader wouldn't want in one, made spaces, runs of them one, cut on a character to
/// fit, never starting with a dot (a hidden file's, which the library's walk passes
/// over); `fallback` for a title with nothing left. A name it gives, given again, is the
/// same name.
pub fn of(buffer: *[bytes_max]u8, title: []const u8) []const u8 {
    var length: u32 = 0;
    var space = true; // None at the start
    for (title) |byte| {
        const kept = byte >= 0x80 or std.ascii.isAlphanumeric(byte) or
            std.mem.indexOfScalar(u8, " -_,.'()&!", byte) != null;
        const c: u8 = if (kept and byte != ' ') byte else ' ';
        if (c == ' ' and space) continue;
        if (c == '.' and length == 0) continue; // A hidden file's start: the walk skips it
        if (length == buffer.len) break;
        buffer[length] = c;
        length += 1;
        space = c == ' ';
    }
    // Never ending on half a character, a space or a dot (a hidden file's)
    var lead = length; // Where the last character starts
    while (lead > 0 and (buffer[lead - 1] & 0xc0) == 0x80) lead -= 1;
    if (lead > 0) {
        const wanted = std.unicode.utf8ByteSequenceLength(buffer[lead - 1]) catch 1;
        if (length - (lead - 1) < wanted) length = lead - 1;
    }
    while (length > 0 and (buffer[length - 1] == ' ' or buffer[length - 1] == '.')) length -= 1;
    // Nothing a file name keeps: the name any article has, in `buffer` as every name is
    if (length == 0) {
        @memcpy(buffer[0..fallback.len], fallback); // Fits, as asserted at compile time
        return buffer[0..fallback.len];
    }
    assert(length <= buffer.len);
    assert(std.mem.indexOfScalar(u8, buffer[0..length], '/') == null); // One name
    return buffer[0..length];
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
