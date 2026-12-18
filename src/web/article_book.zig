//! An article read from the web (web/article.zig) made into an EPUB 3 book (EPUB 3.3),
//! kept on the drive and read like any other: its text one chapter headed by its title
//! and byline, its pictures beside it, and where it came from in its metadata.
const std = @import("std");
const assert = std.debug.assert;
const zip_write = @import("../epub/zip_write.zig");
const epub = @import("../epub/epub.zig");
const memory = @import("../base/memory.zig");
const article_mod = @import("article.zig");
const Article = article_mod.Article;

/// What a book file is named by, its media type, as EPUB's OCF says it comes first and
/// stored (OCF 3.3, 4.2.4).
const mimetype = "application/epub+zip";

const container =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
    \\<rootfiles>
    \\<rootfile full-path="content.opf" media-type="application/oebps-package+xml"/>
    \\</rootfiles>
    \\</container>
;

const nav =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
    \\<head><title>Contents</title></head>
    \\<body><nav epub:type="toc">
    \\<ol><li><a href="article.xhtml">Article</a></li></ol>
    \\</nav></body>
    \\</html>
;

/// A picture's media type, as its bytes say (the core media types, EPUB 3.3, 3.2): null
/// for none of them, which is left out.
// Assertions: it reads a picture's bytes, outside data, any of which are valid.
pub fn media_type(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return "image/jpeg";
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a")) {
        return "image/gif";
    }
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and
        std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    const head = bytes[0..@min(bytes.len, svg_sniff_bytes)];
    if (std.mem.indexOf(u8, head, "<svg") != null) return "image/svg+xml";
    return null;
}

/// How far into a file an SVG's root is looked for: past an XML declaration, a comment
/// and a doctype.
const svg_sniff_bytes = 1024;

/// `article`, fetched from `address` at `modified` (an ISO 8601 date and time, as EPUB's
/// `dcterms:modified` wants it), made into an EPUB in `alloc`, with `pictures`, each
/// the bytes of the article's picture of its place, or null for one that couldn't be
/// fetched.
pub fn made(
    alloc: std.mem.Allocator,
    article: Article,
    pictures: []const ?[]const u8,
    address: []const u8,
    modified: []const u8,
) ![]u8 {
    assert(pictures.len == article.pictures.len);
    assert(modified.len > 0);
    var archive: zip_write.Archive = .{};
    const opf = try package(alloc, article, pictures, address, modified);
    try add_file(&archive, alloc, "mimetype", mimetype);
    try add_file(&archive, alloc, "META-INF/container.xml", container);
    try add_file(&archive, alloc, "content.opf", opf);
    try add_file(&archive, alloc, "nav.xhtml", nav);
    try add_file(&archive, alloc, "article.xhtml", try chapter(alloc, article));
    for (pictures, 0..) |picture, index| {
        const bytes = picture orelse continue;
        if (media_type(bytes) == null) continue;
        var name_buffer: [article_mod.picture_name_bytes_max]u8 = undefined;
        const name = article_mod.picture_name(&name_buffer, @intCast(index));
        try add_file(&archive, alloc, name, bytes);
    }
    const book = try archive.finish(alloc);
    assert(std.mem.indexOf(u8, book[0..@min(book.len, 64)], mimetype) != null); // First
    return book;
}

/// `contents` stored in the book as `name`.
fn add_file(
    archive: *zip_write.Archive,
    alloc: std.mem.Allocator,
    name: []const u8,
    contents: []const u8,
) !void {
    assert(name.len > 0);
    const count = archive.count;
    try archive.add(alloc, .{
        .name = name,
        .contents = contents,
        .method = .store,
        .data = contents,
        .mode = zip_write.mode_file | 0o644,
        .time = 0,
        .sizes_after = false,
    });
    assert(archive.count == count + 1);
}

/// The package document (EPUB 3.3, 5): the article's title, author (its site when none
/// is said), language, address and date, and its chapter, contents and pictures.
fn package(
    alloc: std.mem.Allocator,
    article: Article,
    pictures: []const ?[]const u8,
    address: []const u8,
    modified: []const u8,
) ![]const u8 {
    assert(pictures.len == article.pictures.len);
    assert(address.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\
    );
    try element(&out, alloc, "dc:identifier id=\"id\"", "dc:identifier", address);
    try element(&out, alloc, "dc:title", "dc:title", article.title);
    const creator = if (article.author.len > 0) article.author else article.site;
    try element(&out, alloc, "dc:creator", "dc:creator", creator);
    // Undetermined, where the page names none (BCP 47's "und")
    const language = if (article.language.len > 0) article.language else "und";
    try element(&out, alloc, "dc:language", "dc:language", language);
    try element(&out, alloc, "dc:source", "dc:source", address);
    try element(&out, alloc, "meta property=\"dcterms:modified\"", "meta", modified);
    try out.appendSlice(alloc,
        \\</metadata>
        \\<manifest>
        \\<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        \\<item id="article" href="article.xhtml" media-type="application/xhtml+xml"/>
        \\
    );
    for (pictures, 0..) |picture, index| {
        const bytes = picture orelse continue;
        const media = media_type(bytes) orelse continue;
        var name_buffer: [article_mod.picture_name_bytes_max]u8 = undefined;
        const name = article_mod.picture_name(&name_buffer, @intCast(index));
        try out.print(alloc, "<item id=\"picture{d}\" href=\"{s}\" media-type=\"{s}\"/>\n", .{
            index, name, media,
        });
    }
    try out.appendSlice(alloc,
        \\</manifest>
        \\<spine><itemref idref="article"/></spine>
        \\</package>
        \\
    );
    return out.items;
}

/// `<open>text</close>`, the text escaped, on a line of its own.
fn element(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    open: []const u8,
    close: []const u8,
    text: []const u8,
) !void {
    assert(open.len >= close.len); // The opening tag, its attributes with it
    assert(std.mem.startsWith(u8, open, close));
    try out.print(alloc, "<{s}>", .{open});
    try escape(out, alloc, text);
    try out.print(alloc, "</{s}>\n", .{close});
}

fn escape(out: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8) !void {
    const before = out.items.len;
    for (text) |byte| switch (byte) {
        '&' => try out.appendSlice(alloc, "&amp;"),
        '<' => try out.appendSlice(alloc, "&lt;"),
        '>' => try out.appendSlice(alloc, "&gt;"),
        '"' => try out.appendSlice(alloc, "&quot;"),
        else => try out.append(alloc, byte),
    };
    assert(out.items.len - before >= text.len); // Each byte kept or written longer
}

/// The article's chapter: its title, a byline (its author and site), and its body.
fn chapter(alloc: std.mem.Allocator, article: Article) ![]const u8 {
    assert(article.title.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<html xmlns="http://www.w3.org/1999/xhtml"><head><title>
    );
    try escape(&out, alloc, article.title);
    try out.appendSlice(alloc, "</title></head>\n<body>\n<h1>");
    try escape(&out, alloc, article.title);
    try out.appendSlice(alloc, "</h1>\n<p><em>");
    if (article.author.len > 0) {
        try escape(&out, alloc, article.author);
        try out.appendSlice(alloc, " \u{b7} ");
    }
    try escape(&out, alloc, article.site);
    try out.appendSlice(alloc, "</em></p>\n");
    try out.appendSlice(alloc, article.body);
    try out.appendSlice(alloc, "\n</body></html>\n");
    assert(out.items.len > article.body.len);
    return out.items;
}

test "an article's book opens as an EPUB, its title, author, text and pictures read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const article: Article = .{
        .title = "Pins & needles",
        .author = "A Writer",
        .site = "site.org",
        .language = "en",
        .body = "<p>The article's own text, kept as written.</p>" ++
            "<img src=\"pictures/0\" alt=\"\"/><img src=\"pictures/1\" alt=\"\"/>",
        .pictures = &.{ "https://site.org/a.png", "https://site.org/b.png" },
    };
    // A PNG's signature for the first; the second couldn't be fetched
    const pictures = [_]?[]const u8{ "\x89PNG\r\n\x1a\nrest", null };
    const book = try made(alloc, article, &pictures, "https://site.org/x", "2026-12-18T00:00:00Z");
    const about = try epub.info(alloc, book, false);
    try std.testing.expectEqualStrings("Pins & needles", about.title);
    try std.testing.expectEqualStrings("A Writer", about.author);
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const read = try epub.parse(alloc, &scratch, book);
    var text: std.ArrayList(u8) = .empty;
    for (read.paragraphs) |paragraph| try text.appendSlice(alloc, paragraph.text);
    try std.testing.expect(std.mem.indexOf(u8, text.items, "The article's own text") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.items, "site.org") != null);
}

test "a picture's kind is told by its bytes" {
    try std.testing.expectEqualStrings("image/jpeg", media_type("\xff\xd8\xff\xe0").?);
    try std.testing.expectEqualStrings("image/webp", media_type("RIFF\x00\x00\x00\x00WEBPVP8 ").?);
    try std.testing.expectEqualStrings("image/svg+xml", media_type("<?xml?><svg/>").?);
    try std.testing.expectEqual(null, media_type("<html>"));
}
