//! What a PDF says of itself for the library (ISO 32000-1, 14.3.3): its title and author
//! from the document information dictionary, as UTF-8. Text strings there are UTF-16BE
//! after a byte order mark, UTF-8 after its own (PDF 2.0), or PDFDocEncoding. An
//! encrypted document that asks for a password is listed by its file name until it's
//! opened. Only its table and trailer are read for it, never its pages.
const std = @import("std");
const assert = std.debug.assert;
const document = @import("document.zig");
const encodings = @import("encodings.zig");
const Object = @import("object.zig").Object;
const Document = document.Document;

pub const About = struct {
    title: []const u8 = "",
    author: []const u8 = "",
};

/// The PDF's title and author, in `alloc`, each at most `bytes_max` bytes of whole
/// characters, as much as its caller keeps; empty ones when it has none, they can't be
/// read, or it needs a password first. Null for data that isn't a PDF.
pub fn about(alloc: std.mem.Allocator, data: []const u8, bytes_max: u32) error{OutOfMemory}!?About {
    assert(bytes_max > 0);
    if (!document.sniff(data)) return null;
    assert(data.len > 0); // `%PDF-` at least
    var doc = Document.open_objects(alloc, data, "") catch |err| switch (err) {
        error.NeedsPassword => return .{}, // Listed by its file name until it's opened
        error.OutOfMemory => return error.OutOfMemory,
        // Damaged past reading: not a book noface can open
        error.Malformed, error.Unsupported, error.TooLarge => return null,
    };
    const info = doc.dict_of(doc.table.trailer.get("Info")) catch |err| {
        try document.pass_over(err);
        return .{};
    } orelse return .{};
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
    o: ?Object,
    bytes_max: u32,
) error{OutOfMemory}![]const u8 {
    assert(bytes_max > 0);
    assert(doc.pages.len == 0); // Opened for its objects alone
    const v = doc.deref(o orelse return "") catch |err| {
        try document.pass_over(err);
        return "";
    };
    if (v != .string) return "";
    const text = try text_string(alloc, v.string, bytes_max);
    return std.mem.trim(u8, text, " \t\r\n\x00");
}

/// A text string's bytes as UTF-8 (7.9.2.2), its characters taken while they fit in
/// `bytes_max` bytes: so cut only between characters, whatever their encoding made
/// of them. UTF-8 that isn't valid is none.
pub fn text_string(
    alloc: std.mem.Allocator,
    s: []const u8,
    bytes_max: u32,
) error{OutOfMemory}![]const u8 {
    assert(bytes_max > 0);
    var out: Utf8 = try .init(alloc, bytes_max);
    if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) {
        const rest = s[3..];
        if (!std.unicode.utf8ValidateSlice(rest)) return "";
        var it = std.unicode.Utf8View.initUnchecked(rest).iterator();
        while (it.nextCodepoint()) |cp| if (!out.append(cp)) break;
    } else if (std.mem.startsWith(u8, s, "\xFE\xFF")) {
        var i: u32 = 2;
        while (i + 1 < s.len) : (i += 2) {
            var cp: u21 = @as(u21, s[i]) << 8 | s[i + 1];
            if (cp >= 0xd800 and cp <= 0xdbff and i + 3 < s.len) {
                const low = @as(u21, s[i + 2]) << 8 | s[i + 3];
                if (low >= 0xdc00 and low <= 0xdfff) {
                    cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00);
                    i += 2;
                }
            }
            if (!out.append(cp)) break;
        }
    } else {
        for (s) |b| if (!out.append(encodings.pdf_doc[b])) break;
    }
    assert(out.list.items.len <= bytes_max);
    return out.list.items;
}

/// UTF-8 written into room for `bytes_max` bytes, a whole character at a time.
const Utf8 = struct {
    list: std.ArrayList(u8),
    bytes_max: u32,

    fn init(alloc: std.mem.Allocator, bytes_max: u32) error{OutOfMemory}!Utf8 {
        assert(bytes_max > 0);
        const u: Utf8 = .{ .list = try .initCapacity(alloc, bytes_max), .bytes_max = bytes_max };
        assert(u.list.capacity >= bytes_max);
        return u;
    }

    /// `cp` written when it fits: false once it doesn't, the text ending there. A
    /// character that says nothing (0, half a surrogate pair) is passed over.
    fn append(u: *Utf8, cp: u21) bool {
        if (cp == 0 or (cp >= 0xd800 and cp <= 0xdfff)) return true;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return true;
        if (u.list.items.len + n > u.bytes_max) return false;
        u.list.appendSliceAssumeCapacity(buf[0..n]);
        assert(u.list.items.len <= u.bytes_max);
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
    const utf16 = "\xFE\xFF\x00D\x00\xFC\xD8\x3D\xDE\x00";
    try std.testing.expectEqualStrings("D\u{fc}\u{1F600}", try text_string(alloc, utf16, max));
    try std.testing.expectEqualStrings("ok", try text_string(alloc, "\xEF\xBB\xBFok", max));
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
    const pdf = try std.mem.replaceOwned(u8, alloc, try document.test_pdf(alloc, &.{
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
    const owner_only = (try about(alloc, @embedFile("testdata/aes_256_owner.pdf"), max)).?;
    try std.testing.expectEqualStrings("Secret Title", owner_only.title);
    const locked = (try about(alloc, @embedFile("testdata/aes_256_user.pdf"), max)).?;
    try std.testing.expectEqualStrings("", locked.title);
    try std.testing.expect(try about(alloc, "not a pdf", max) == null);
}
