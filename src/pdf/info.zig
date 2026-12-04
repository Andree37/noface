//! What a PDF says of itself for the library (ISO 32000-1, 14.3.3): its title and author
//! from the document information dictionary, as UTF-8. Text strings there are UTF-16BE
//! after a byte order mark, UTF-8 after its own (PDF 2.0), or PDFDocEncoding. An
//! encrypted document that asks for a password is listed by its file name until it's
//! opened.
const std = @import("std");
const assert = std.debug.assert;
const document = @import("document.zig");
const encodings = @import("encodings.zig");
const Object = @import("object.zig").Object;
const Document = document.Document;

/// The longest title or author kept: past it, the rest isn't shown in a library anyway.
pub const text_bytes_max = 512;

pub const About = struct {
    title: []const u8 = "",
    author: []const u8 = "",
};

/// The PDF's title and author, in `alloc`; empty ones when it has none, can't be read,
/// or needs a password first. Null for data that isn't a PDF.
pub fn about(alloc: std.mem.Allocator, data: []const u8) ?About {
    if (!document.sniff(data)) return null;
    assert(data.len > 0); // `%PDF-` at least
    var doc = Document.open(alloc, data, "") catch |err| switch (err) {
        error.NeedsPassword => return .{}, // Listed by its file name until it's opened
        error.OutOfMemory => return null,
        else => return null, // Damaged past reading: not a book noface can open
    };
    const info = (doc.dict_of(doc.table.trailer.get("Info")) catch return .{}) orelse return .{};
    const out: About = .{
        .title = text_of(alloc, &doc, info.get("Title")),
        .author = text_of(alloc, &doc, info.get("Author")),
    };
    assert(out.title.len <= text_bytes_max * 3);
    return out;
}

/// A text string entry as UTF-8, trimmed; empty for none or one that isn't a string.
fn text_of(alloc: std.mem.Allocator, doc: *Document, o: ?Object) []const u8 {
    const v = doc.deref(o orelse return "") catch return "";
    if (v != .string) return "";
    const text = text_string(alloc, v.string) catch return "";
    return std.mem.trim(u8, text, " \t\r\n\x00");
}

/// A text string's bytes as UTF-8 (7.9.2.2).
pub fn text_string(alloc: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    const bytes = s[0..@min(s.len, text_bytes_max * 2)];
    assert(bytes.len <= text_bytes_max * 2);
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) {
        const rest = bytes[3..];
        return if (std.unicode.utf8ValidateSlice(rest)) rest else "";
    }
    var out: std.ArrayList(u8) = .empty;
    if (std.mem.startsWith(u8, bytes, "\xFE\xFF")) {
        var i: u32 = 2;
        while (i + 1 < bytes.len) : (i += 2) {
            var cp: u21 = @as(u21, bytes[i]) << 8 | bytes[i + 1];
            if (cp >= 0xd800 and cp <= 0xdbff and i + 3 < bytes.len) {
                const low = @as(u21, bytes[i + 2]) << 8 | bytes[i + 3];
                if (low >= 0xdc00 and low <= 0xdfff) {
                    cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00);
                    i += 2;
                }
            }
            try append(alloc, &out, cp);
        }
    } else {
        for (bytes) |b| try append(alloc, &out, encodings.pdf_doc[b]);
    }
    assert(out.items.len <= bytes.len * 4);
    return out.items;
}

fn append(alloc: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    if (cp == 0 or (cp >= 0xd800 and cp <= 0xdfff)) return; // Nothing, or half a pair
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return;
    try out.appendSlice(alloc, buf[0..n]);
}

test "text strings in each encoding come out as UTF-8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqualStrings("Caf\u{e9}", try text_string(alloc, "Caf\xe9"));
    try std.testing.expectEqualStrings("\u{2014}", try text_string(alloc, "\x84"));
    const utf16 = "\xFE\xFF\x00D\x00\xFC\xD8\x3D\xDE\x00";
    try std.testing.expectEqualStrings("D\u{fc}\u{1F600}", try text_string(alloc, utf16));
    try std.testing.expectEqualStrings("ok", try text_string(alloc, "\xEF\xBB\xBFok"));
}

test "a PDF's title and author, a locked one's none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const plain = about(alloc, @embedFile("testdata/plain.pdf")).?;
    try std.testing.expectEqualStrings("Secret Title", plain.title);
    const owner_only = about(alloc, @embedFile("testdata/aes_256_owner.pdf")).?;
    try std.testing.expectEqualStrings("Secret Title", owner_only.title);
    const locked = about(alloc, @embedFile("testdata/aes_256_user.pdf")).?;
    try std.testing.expectEqualStrings("", locked.title);
    try std.testing.expect(about(alloc, "not a pdf") == null);
}
