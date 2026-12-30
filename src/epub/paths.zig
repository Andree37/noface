//! What an href in an EPUB names: a file in its archive, from the folder of the file it's
//! written in, and maybe an element in that file.
const std = @import("std");
const assert = std.debug.assert;
const zip = @import("zip.zig");
const xml = @import("../base/xml.zig");

/// Joins an href, as an attribute has it, onto a folder, resolving "..", and drops any
/// "#fragment". Its entities are decoded first ("Q&amp;A.xhtml" is "Q&A.xhtml"), and
/// one starting with "/" is from the archive's root, whatever the folder.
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

/// `path`'s parts joined onto `dir`'s, each "." dropped, each ".." taking the part
/// before it away, and each URL-decoded: the archive's path of a link that names it
/// from `dir`, as both `resolve` and `found_by_0_2` take it.
fn join(alloc: std.mem.Allocator, dir: []const u8, path: []const u8) ![]const u8 {
    assert(std.mem.indexOfScalar(u8, path, '#') == null); // Without its fragment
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
    // Every part is a whole, non-empty piece of `dir` or `path`
    assert(parts.items.len <= dir.len + path.len);
    return std.mem.join(alloc, "/", parts.items);
}

/// Whether noface 0.2.0 found what `href` names: it joined an href without decoding
/// its entities, and from the folder even when it starts with "/", so it missed what
/// such a link names, and numbered the book without it (`Paragraph.skipped_by_0_2`).
pub fn found_by_0_2(
    alloc: std.mem.Allocator,
    files: []const zip.Entry,
    dir: []const u8,
    href: []const u8,
) !bool {
    assert(files.len <= std.math.maxInt(u16)); // An archive's count of files is 16 bits
    // Never decoded, and from `dir` even when it starts with "/"
    return zip.find(files, try join(alloc, dir, without_fragment(href))) != null;
}

/// "%20" and friends, as hrefs are URL-encoded.
pub fn unescape(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    // A part of an href, from a file inside the book's zip
    assert(text.len <= zip.size_max);
    if (std.mem.indexOfScalar(u8, text, '%') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var index: u32 = 0;
    while (index < text.len) : (index += 1) {
        if (text[index] == '%' and index + 2 < text.len) {
            if (std.fmt.parseInt(u8, text[index + 1 .. index + 3], 16)) |byte| {
                try out.append(alloc, byte);
                index += 2;
                continue;
            } else |_| {} // Ignored: a '%' without two hex digits after it is kept as it is
        }
        try out.append(alloc, text[index]);
    }
    // Each escape is three bytes for one, and anything else is kept as it is
    assert(out.items.len > 0);
    assert(out.items.len <= text.len);
    return out.items;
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

test "what 0.2.0 couldn't find is told: links with entities or from the root it missed" {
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
    // It looked for "OEBPS/OEBPS/ch1.xhtml" and "OEBPS/Q&amp;A.xhtml": neither there
    try std.testing.expect(!try found_by_0_2(alloc, &files, "OEBPS", "/OEBPS/ch1.xhtml"));
    try std.testing.expect(!try found_by_0_2(alloc, &files, "OEBPS", "Q&amp;A.xhtml"));
}
