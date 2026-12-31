//! What a PDF says of itself for the library (ISO 32000-1, 14.3.3): its title and author
//! from the document information dictionary, as UTF-8. Text strings there are UTF-16BE
//! after a byte order mark, UTF-8 after its own (PDF 2.0), or PDFDocEncoding.
const std = @import("std");
const assert = std.debug.assert;
const document = @import("document.zig");
const test_files = @import("test_files.zig");
const encodings = @import("encodings.zig");
const utf16 = @import("utf16.zig");
const unicode = @import("../text/unicode.zig");
const Object = @import("object.zig").Object;
const Document = document.Document;

pub const About = struct {
    title: []const u8 = "",
    author: []const u8 = "",
    /// It needs a password to open, and to read its title and author (7.6.4.3).
    locked: bool = false,
};

/// The PDF's title and author, in `alloc`, each at most `bytes_max` bytes of whole
/// characters; null for data that isn't a PDF, or one damaged past reading its table.
pub fn about(alloc: std.mem.Allocator, data: []const u8, bytes_max: u32) error{OutOfMemory}!?About {
    assert(bytes_max > 0);
    if (!document.sniff(data)) return null;
    assert(data.len > 0);
    var doc = Document.open_objects(alloc, data, "") catch |err| switch (err) {
        error.NeedsPassword => return .{ .locked = true },
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed, error.Unsupported, error.TooLarge => return null,
    };
    const info = try doc.dict_of(doc.table.trailer.get("Info")) orelse return .{};
    const out: About = .{
        .title = try text_of(alloc, &doc, info.get("Title"), bytes_max),
        .author = try text_of(alloc, &doc, info.get("Author"), bytes_max),
    };
    assert(out.title.len <= bytes_max);
    assert(out.author.len <= bytes_max);
    return out;
}

/// A text string entry as UTF-8, trimmed, at most `bytes_max` bytes; empty for none or
/// one that isn't a string. The document is one opened for its objects alone.
fn text_of(
    alloc: std.mem.Allocator,
    doc: *Document,
    given: ?Object,
    bytes_max: u32,
) error{OutOfMemory}![]const u8 {
    assert(bytes_max > 0);
    assert(doc.pages.len == 0);
    const value = try doc.deref(given orelse return "");
    if (value != .string) return "";
    const text = try text_string(alloc, value.string, bytes_max);
    return std.mem.trim(u8, text, " \t\r\n\x00");
}

/// A text string's bytes as UTF-8 (7.9.2.2), as many whole characters as fit in
/// `bytes_max` bytes. UTF-8 that isn't valid is none.
pub fn text_string(
    alloc: std.mem.Allocator,
    string: []const u8,
    bytes_max: u32,
) error{OutOfMemory}![]const u8 {
    assert(bytes_max > 0);
    var out: Utf8 = try .init(alloc, bytes_max);
    if (std.mem.startsWith(u8, string, utf8_mark)) {
        const rest = string[utf8_mark.len..];
        if (!std.unicode.utf8ValidateSlice(rest)) return "";
        var code_points = std.unicode.Utf8View.initUnchecked(rest).iterator();
        while (code_points.nextCodepoint()) |code_point| if (!out.append(code_point)) break;
    } else if (std.mem.startsWith(u8, string, utf16_mark)) {
        var decoder: utf16.Decoder = .{ .bytes = string[utf16_mark.len..] };
        while (decoder.next()) |code_point| if (!out.append(code_point)) break;
    } else {
        for (string) |byte| if (!out.append(encodings.pdf_doc[byte])) break;
    }
    assert(out.list.items.len <= bytes_max);
    return out.list.items;
}

/// The byte order marks a text string's encoding is told by.
const utf8_mark = "\xEF\xBB\xBF";
const utf16_mark = "\xFE\xFF";

/// What opens and closes a text string's language escape, a language code between
/// (7.9.2.2.1).
const language_escape = 0x1B;

/// UTF-8 written into room for `bytes_max` bytes, a whole character at a time.
const Utf8 = struct {
    list: std.ArrayList(u8),
    bytes_max: u32,
    in_language_escape: bool = false,

    fn init(alloc: std.mem.Allocator, bytes_max: u32) error{OutOfMemory}!Utf8 {
        assert(bytes_max > 0);
        const utf8: Utf8 = .{
            .list = try .initCapacity(alloc, bytes_max),
            .bytes_max = bytes_max,
        };
        assert(utf8.list.capacity >= bytes_max);
        return utf8;
    }

    /// `code_point` written when it fits, or passed over when it says nothing (0, half a
    /// surrogate pair, a language escape): false once one doesn't fit, the text ending.
    fn append(utf8: *Utf8, code_point: u21) bool {
        assert(code_point <= unicode.code_point_max);
        assert(utf8.list.items.len <= utf8.bytes_max);
        if (code_point == language_escape) utf8.in_language_escape = !utf8.in_language_escape;
        if (code_point == language_escape or utf8.in_language_escape) return true;
        if (code_point == 0 or utf16.is_surrogate(code_point)) return true;
        var out: [unicode.character_bytes_max]u8 = undefined;
        const encoded = unicode.encode(code_point, &out).?;
        if (utf8.list.items.len + encoded.len > utf8.bytes_max) return false;
        utf8.list.appendSliceAssumeCapacity(encoded);
        assert(utf8.list.items.len <= utf8.bytes_max);
        return true;
    }
};

/// The longest title the tests keep, as the library's index keeps.
const test_bytes_max = 256;

test "text strings in each encoding come out as UTF-8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const max = test_bytes_max;
    try std.testing.expectEqualStrings("Caf\u{e9}", try text_string(alloc, "Caf\xe9", max));
    try std.testing.expectEqualStrings("\u{2014}", try text_string(alloc, "\x84", max));
    const wide = "\xFE\xFF\x00D\x00\xFC\xD8\x3D\xDE\x00";
    try std.testing.expectEqualStrings("D\u{fc}\u{1F600}", try text_string(alloc, wide, max));
    try std.testing.expectEqualStrings("ok", try text_string(alloc, "\xEF\xBB\xBFok", max));
}

test "a text string of invalid UTF-8 is none, a 0 and half a surrogate pair are left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const invalid = "\xEF\xBB\xBFok\xff";
    try std.testing.expectEqualStrings("", try text_string(alloc, invalid, test_bytes_max));
    const halved = "\xFE\xFF\x00a\x00\x00\xD8\x00\x00b";
    try std.testing.expectEqualStrings("ab", try text_string(alloc, halved, test_bytes_max));
}

// ISO 32000-1, 7.9.2.2.1
test "a text string's language escape is no part of its text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const marked = "\xFE\xFF\x00\x1B\x00e\x00n\x00\x1B\x00H\x00i";
    try std.testing.expectEqualStrings("Hi", try text_string(alloc, marked, test_bytes_max));
}

test "a long title of characters three bytes each as UTF-8 is cut between characters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bullet_code = 0x80;
    try std.testing.expectEqual('•', encodings.pdf_doc[bullet_code]);
    const bullets: [600]u8 = @splat(bullet_code);
    const info = try std.fmt.allocPrint(alloc, "<< /Title <{x}> >>", .{&bullets});
    const pdf = try std.mem.replaceOwned(u8, alloc, try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page >>",
        info,
    }), "/Root 1 0 R", "/Root 1 0 R /Info 4 0 R");
    const found = (try about(alloc, pdf, test_bytes_max)).?;
    try std.testing.expectEqual(test_bytes_max / "•".len * "•".len, found.title.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(found.title));
}

test "a long title in UTF-8 is cut between characters, never lost as invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const accents: [600]["é".len]u8 = @splat("é".*);
    const title = "\xEF\xBB\xBF" ++ comptime std.mem.sliceAsBytes(&accents);
    const cut = try text_string(alloc, title, test_bytes_max);
    try std.testing.expectEqual(test_bytes_max, cut.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "a PDF locked by its owner alone is read as a plain one, one locked to its reader isn't" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const max = test_bytes_max;
    const plain = (try about(alloc, @embedFile("testdata/plain.pdf"), max)).?;
    try std.testing.expectEqualStrings("Secret Title", plain.title);
    try std.testing.expect(!plain.locked);
    const owner_only = (try about(alloc, @embedFile("testdata/aes_256_owner.pdf"), max)).?;
    try std.testing.expectEqualStrings("Secret Title", owner_only.title);
    try std.testing.expect(!owner_only.locked);
    const locked = (try about(alloc, @embedFile("testdata/aes_256_user.pdf"), max)).?;
    try std.testing.expectEqualStrings("", locked.title);
    try std.testing.expect(locked.locked);
    try std.testing.expect(try about(alloc, "not a pdf", max) == null);
}

// ISO 32000-1, 7.5.8.2
test "a file with a table stream, its `startxref` damaged, keeps its title and lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const max = test_bytes_max;
    const plain = try test_stream_trailer(alloc, @embedFile("testdata/plain.pdf"));
    try std.testing.expectEqualStrings("Secret Title", (try about(alloc, plain, max)).?.title);
    const locked = try test_stream_trailer(alloc, @embedFile("testdata/aes_256_user.pdf"));
    try std.testing.expect((try about(alloc, locked, max)).?.locked);
}

/// `file`, its classic table and trailer made an empty table stream that holds the
/// trailer's entries, and `startxref` pointing at nothing.
fn test_stream_trailer(alloc: std.mem.Allocator, file: []const u8) ![]const u8 {
    const table_at = std.mem.lastIndexOf(u8, file, "\nxref\n").? + 1;
    const trailer_at = std.mem.lastIndexOf(u8, file, "trailer").?;
    const open = std.mem.indexOfPos(u8, file, trailer_at, "<<").? + "<<".len;
    const close = std.mem.lastIndexOf(u8, file, ">>").?;
    assert(table_at < trailer_at);
    assert(open <= close);
    return std.fmt.allocPrint(alloc, "{s}50 0 obj\n<< /Type /XRef {s} /W [1 4 1] " ++
        "/Length 0 >>\nstream\n\nendstream\nendobj\nstartxref\n1\n%%EOF\n", .{
        file[0..table_at], file[open..close],
    });
}
