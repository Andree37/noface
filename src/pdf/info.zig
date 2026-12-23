//! What a PDF says of itself for the library (ISO 32000-1, 14.3.3): its title and author
//! from the document information dictionary, as UTF-8. Text strings there are UTF-16BE
//! after a byte order mark, UTF-8 after its own (PDF 2.0), or PDFDocEncoding. An
//! encrypted document that asks for a password is listed by its file name until it's
//! opened. Only its table and trailer are read for it, never its pages.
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
    /// It needs a password to open: the empty one opens neither of its locks
    /// (7.6.4.3), so what it says of itself can't be read, and it has no title or author.
    locked: bool = false,
};

/// The PDF's title and author, in `alloc`, each at most `bytes_max` bytes of whole
/// characters, as much as its caller keeps; empty ones when it has none, they can't be
/// read, or it needs a password first (`About.locked`). Null for data that isn't a PDF,
/// or one damaged past reading its table.
pub fn about(alloc: std.mem.Allocator, data: []const u8, bytes_max: u32) error{OutOfMemory}!?About {
    assert(bytes_max > 0);
    if (!document.sniff(data)) return null;
    assert(data.len > 0); // `%PDF-` or `startxref` at least
    var doc = Document.open_objects(alloc, data, "") catch |err| switch (err) {
        error.NeedsPassword => return .{ .locked = true }, // Listed by its file name
        error.OutOfMemory => return error.OutOfMemory,
        // Damaged past reading: not a book noface can open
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
/// one that isn't a string.
fn text_of(
    alloc: std.mem.Allocator,
    doc: *Document,
    given: ?Object,
    bytes_max: u32,
) error{OutOfMemory}![]const u8 {
    assert(bytes_max > 0);
    assert(doc.pages.len == 0); // Opened for its objects alone
    const value = try doc.deref(given orelse return "");
    if (value != .string) return "";
    const text = try text_string(alloc, value.string, bytes_max);
    return std.mem.trim(u8, text, " \t\r\n\x00");
}

/// A text string's bytes as UTF-8 (7.9.2.2), its characters taken while they fit in
/// `bytes_max` bytes: so cut only between characters, whatever their encoding made
/// of them. UTF-8 that isn't valid is none.
pub fn text_string(
    alloc: std.mem.Allocator,
    string: []const u8,
    bytes_max: u32,
) error{OutOfMemory}![]const u8 {
    assert(bytes_max > 0);
    var out: Utf8 = try .init(alloc, bytes_max);
    if (std.mem.startsWith(u8, string, "\xEF\xBB\xBF")) {
        const rest = string[3..];
        if (!std.unicode.utf8ValidateSlice(rest)) return "";
        var code_points = std.unicode.Utf8View.initUnchecked(rest).iterator();
        while (code_points.nextCodepoint()) |code_point| if (!out.append(code_point)) break;
    } else if (std.mem.startsWith(u8, string, "\xFE\xFF")) {
        var decoder: utf16.Decoder = .{ .bytes = string[2..] };
        // Each turn reads two bytes or more
        for (0..string.len) |_| {
            const code_point = decoder.next() orelse break;
            if (!out.append(code_point)) break;
        }
    } else {
        for (string) |byte| if (!out.append(encodings.pdf_doc[byte])) break;
    }
    assert(out.list.items.len <= bytes_max);
    return out.list.items;
}

/// What opens and closes a text string's language escape (7.9.2.2.1): U+001B, a
/// language code, then U+001B again. PDFDocEncoding has no character for it.
const language_escape = 0x1B;

/// UTF-8 written into room for `bytes_max` bytes, a whole character at a time.
const Utf8 = struct {
    list: std.ArrayList(u8),
    bytes_max: u32,
    /// Inside a language escape, whose characters aren't the text's
    in_escape: bool = false,

    fn init(alloc: std.mem.Allocator, bytes_max: u32) error{OutOfMemory}!Utf8 {
        assert(bytes_max > 0);
        const utf8: Utf8 = .{
            .list = try .initCapacity(alloc, bytes_max),
            .bytes_max = bytes_max,
        };
        assert(utf8.list.capacity >= bytes_max);
        return utf8;
    }

    /// `code_point` written when it fits: false once it doesn't, the text ending there. A
    /// character that says nothing (0, half a surrogate pair, a language escape and what
    /// it holds) is passed over.
    fn append(utf8: *Utf8, code_point: u21) bool {
        assert(code_point <= unicode.code_point_max);
        assert(utf8.list.items.len <= utf8.bytes_max);
        if (code_point == language_escape) utf8.in_escape = !utf8.in_escape;
        if (code_point == language_escape or utf8.in_escape) return true;
        if (code_point == 0 or utf16.is_surrogate(code_point)) return true;
        var out: [4]u8 = undefined;
        const encoded = unicode.encode(code_point, &out).?; // Surrogates were passed over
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

test "a text string's language escape is no part of its text" {
    // 7.9.2.2.1: in a UTF-16BE text string, U+001B, a language code and U+001B again
    // mark the language of what follows, and are not shown
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const marked = "\xFE\xFF\x00\x1B\x00e\x00n\x00\x1B\x00H\x00i";
    try std.testing.expectEqualStrings("Hi", try text_string(alloc, marked, test_bytes_max));
}

test "a long title is cut between characters, as long as is kept and no longer" {
    // Six hundred bullets, each three bytes as UTF-8: once, a title was read from a
    // kilobyte of the string and asserted at most three times the most kept, which
    // these broke, so the library's build stopped at every start
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var title: std.ArrayList(u8) = .empty;
    for (0..600) |_| try title.appendSlice(alloc, "80"); // PDFDocEncoding's bullet
    const info = try std.fmt.allocPrint(alloc, "<< /Title <{s}> >>", .{title.items});
    const pdf = try std.mem.replaceOwned(u8, alloc, try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page >>",
        info,
    }), "/Root 1 0 R", "/Root 1 0 R /Info 4 0 R");
    const found = (try about(alloc, pdf, test_bytes_max)).?;
    try std.testing.expectEqual(test_bytes_max / 3 * 3, found.title.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(found.title));
    // UTF-8 after its mark, six hundred two-byte letters: whole ones kept, where once
    // the string was cut mid-letter, found not UTF-8, and the title lost
    var accents: std.ArrayList(u8) = .empty;
    try accents.appendSlice(alloc, "\xEF\xBB\xBF");
    for (0..600) |_| try accents.appendSlice(alloc, "\u{e9}");
    const cut = try text_string(alloc, accents.items, test_bytes_max);
    try std.testing.expectEqual(test_bytes_max, cut.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "a PDF's title and author, a locked one's none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const max = test_bytes_max;
    const plain = (try about(alloc, @embedFile("testdata/plain.pdf"), max)).?;
    try std.testing.expectEqualStrings("Secret Title", plain.title);
    try std.testing.expect(!plain.locked);
    // Locked by its owner alone: the empty password opens it, and it's read
    const owner_only = (try about(alloc, @embedFile("testdata/aes_256_owner.pdf"), max)).?;
    try std.testing.expectEqualStrings("Secret Title", owner_only.title);
    try std.testing.expect(!owner_only.locked);
    const locked = (try about(alloc, @embedFile("testdata/aes_256_user.pdf"), max)).?;
    try std.testing.expectEqualStrings("", locked.title);
    try std.testing.expect(locked.locked);
    try std.testing.expect(try about(alloc, "not a pdf", max) == null);
}

test "a damaged file whose trailer is its table stream's dictionary keeps its title and lock" {
    // 7.5.8.2: a file with a cross-reference stream has no `trailer` keyword, its
    // stream's dictionary its trailer. Its `startxref` damaged, the scan for objects
    // (xref.zig `recover`) finds a trailer only after `trailer`, and else makes one of
    // the catalog alone: `/Info`, `/ID` and `/Encrypt` lost.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const max = test_bytes_max;
    const plain = try test_stream_trailer(alloc, @embedFile("testdata/plain.pdf"));
    try std.testing.expectEqualStrings("Secret Title", (try about(alloc, plain, max)).?.title);
    const locked = try test_stream_trailer(alloc, @embedFile("testdata/aes_256_user.pdf"));
    try std.testing.expect((try about(alloc, locked, max)).?.locked);
}

/// `file`, a classic table's, with its table and trailer given instead as an empty
/// table stream holding the trailer's entries, and `startxref` pointing at nothing.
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
