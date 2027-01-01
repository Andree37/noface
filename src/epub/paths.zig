//! What an href in an EPUB names: a file in its archive, from the folder of the file it's
//! written in, and maybe an element in that file.
const std = @import("std");
const assert = std.debug.assert;
const zip = @import("zip.zig");
const xml = @import("../base/xml.zig");

/// The archive's path an href names from a folder, as an attribute has it, its entities
/// decoded and any "#fragment" dropped; one starting with "/" is from the archive's root.
pub fn resolve(alloc: std.mem.Allocator, dir: []const u8, href: []const u8) ![]const u8 {
    const plain = without_fragment(try xml.decoded(alloc, href));
    assert(plain.len <= href.len);
    const from_root = plain.len > 0 and plain[0] == '/';
    return join(alloc, if (from_root) "" else dir, plain);
}

/// `href` up to any "#fragment".
fn without_fragment(href: []const u8) []const u8 {
    const plain = href[0 .. std.mem.indexOfScalar(u8, href, '#') orelse href.len];
    assert(std.mem.indexOfScalar(u8, plain, '#') == null);
    assert(plain.len <= href.len);
    return plain;
}

/// The element an href names after its '#', or null for none: a file's start.
pub fn fragment_of(href: []const u8) ?[]const u8 {
    const hash = std.mem.indexOfScalar(u8, href, '#') orelse return null;
    assert(hash < href.len);
    return href[hash + 1 ..];
}

/// `path`'s parts joined onto `dir`'s, each "." dropped, each ".." taking the part before it
/// away, and each URL-decoded.
fn join(alloc: std.mem.Allocator, dir: []const u8, path: []const u8) ![]const u8 {
    assert(std.mem.indexOfScalar(u8, path, '#') == null);
    var parts: std.ArrayList([]const u8) = .empty;
    var dirs = std.mem.tokenizeScalar(u8, dir, '/');
    while (dirs.next()) |d| try parts.append(alloc, d);
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
        } else if (!std.mem.eql(u8, part, ".")) {
            try parts.append(alloc, try unescape(alloc, part));
        }
    }
    assert(parts.items.len <= dir.len + path.len);
    return std.mem.join(alloc, "/", parts.items);
}

/// Whether noface 0.2.0 found what `href` names, joining it to the folder as written: books
/// are numbered by what it found (`Paragraph.skipped_by_0_2`).
pub fn found_by_0_2(
    alloc: std.mem.Allocator,
    files: []const zip.Entry,
    dir: []const u8,
    href: []const u8,
) !bool {
    assert(files.len <= zip.files_max);
    return zip.find(files, try join(alloc, dir, without_fragment(href))) != null;
}

/// `text`, a part of an href, with its "%20" and friends decoded: itself when it has none,
/// or else in `alloc`.
pub fn unescape(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    assert(text.len <= zip.size_max);
    if (std.mem.indexOfScalar(u8, text, '%') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var index: u32 = 0;
    while (index < text.len) {
        const escaped = escaped_byte(text, index);
        try out.append(alloc, escaped orelse text[index]);
        index += if (escaped == null) 1 else escape_bytes;
    }
    assert(out.items.len > 0);
    assert(out.items.len <= text.len);
    return out.items;
}

/// A byte escaped in an href: '%' and its two hex digits.
const escape_bytes = "%20".len;

/// The byte escaped at `at`, or null: a '%' without two hex digits after it is itself.
fn escaped_byte(text: []const u8, at: u32) ?u8 {
    if (text[at] != '%' or text.len - at < escape_bytes) return null;
    const high = std.fmt.charToDigit(text[at + 1], 16) catch return null;
    const low = std.fmt.charToDigit(text[at + 2], 16) catch return null;
    return high * 16 + low;
}

test "a '%' without two hex digits after it stays as it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "a%20b", "a b" }, .{ "%41", "A" },         .{ "100%", "100%" },
        .{ "5%2", "5%2" },   .{ "%zz%20", "%zz " },   .{ "%+f", "%+f" },
        .{ "%-0", "%-0" },   .{ "%C3%a9", "\u{e9}" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], try unescape(arena.allocator(), case[0]));
    }
}

test "hrefs resolve against their folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const picture_path = try resolve(alloc, "OEBPS/text", "../images/a%20b.jpg#x");
    try std.testing.expectEqualStrings("OEBPS/images/a b.jpg", picture_path);
    try std.testing.expectEqualStrings("c.xhtml", try resolve(alloc, "", "./c.xhtml"));
}

test "an href's entities are decoded, and one from the root ignores the folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const decoded = try resolve(alloc, "OEBPS", "Q&amp;A.xhtml");
    try std.testing.expectEqualStrings("OEBPS/Q&A.xhtml", decoded);
    const from_root = try resolve(alloc, "OEBPS", "/OEBPS/ch1.xhtml");
    try std.testing.expectEqualStrings("OEBPS/ch1.xhtml", from_root);
}

test "0.2.0 missed links with entities or from the root: it looked for them as written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const entry = struct {
        fn named(name: []const u8) zip.Entry {
            return .{ .name = name, .method = .store, .data = "", .size = 0 };
        }
    }.named;
    const files = [_]zip.Entry{ entry("OEBPS/ch1.xhtml"), entry("OEBPS/Q&A.xhtml") };
    try std.testing.expect(try found_by_0_2(alloc, &files, "OEBPS", "ch1.xhtml"));
    try std.testing.expect(!try found_by_0_2(alloc, &files, "OEBPS", "/OEBPS/ch1.xhtml"));
    try std.testing.expect(!try found_by_0_2(alloc, &files, "OEBPS", "Q&amp;A.xhtml"));
}
