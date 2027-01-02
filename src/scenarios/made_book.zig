//! Books a scenario makes itself, for `World.custom_epub`: odd ones (tiny, empty, only
//! pictures, deep or wide contents, chapters sharing a file), each an EPUB 3 of the
//! chapters and the contents it's given.
const std = @import("std");
const assert = std.debug.assert;
const zip_write = @import("../epub/zip_write.zig");

/// A picture each book holds, at "p.jpg", for a chapter to show (`picture`).
const picture_bytes = @embedFile("../testdata/pictures/gray.jpg");
/// A chapter's paragraph of that picture alone.
pub const picture = "<p><img src=\"p.jpg\" alt=\"\"/></p>";
/// Contents of one entry, the first chapter.
pub const one_entry = "<li><a href=\"c0.xhtml\">One</a></li>";
/// A book of one short paragraph, a page of it on any screen, in `alloc`.
pub fn one_paragraph(alloc: std.mem.Allocator) ![]const u8 {
    return epub(alloc, &.{"<p>Hi.</p>"}, one_entry);
}

/// A paragraph of a few lines, for a chapter many pages long.
pub const long_paragraph = "<p>" ++ sentence ++ sentence ++ sentence ++ sentence ++ "</p>";
const sentence = "The reader walks by the river in the evening and the garden is quiet. ";

/// A chapter with every mark a book's tags ask for beside its text, or off its line:
/// powers and indices, lists in lists, quotations, a formula, and text it hides.
pub const text_marks = "<p>Water is H<sub>2</sub>O, and a square mile is 1 mi<sup>2</sup>, " ++
    "or 640 acres.<sup>a</sup></p><p>They said, <q>Read the sign, <q>Keep off</q></q>, " ++
    "and <b>w</b>ent.</p><p>Three things to pack:</p>" ++
    "<ol><li>A coat, for the wind that comes off the river as soon as the sun goes down.</li>" ++
    "<li>Food:<ul><li>bread</li><li hidden=\"\">a hidden cake</li><li>apples</li></ul></li>" ++
    "<li>A map</li></ol><ol start=\"99\" type=\"i\"><li>Ninety-nine</li><li>A hundred</li>" ++
    "</ol><p style=\"display: none\">Never shown.</p>" ++
    "<p>So <math><mi>y</mi> <mo>=</mo> <mfrac><mrow><mi>a</mi> <mo>+</mo> <mi>b</mi></mrow>" ++
    "<mn>2</mn></mfrac> <mo>\u{d7}</mo> <msup><mi>x</mi><mn>3</mn></msup></math>.</p>";

/// The style sheet every chapter links, by classes only `styled` has.
const sheet = ".head { text-align: center; font-weight: normal; font-variant: small-caps }" ++
    " .lead { font-variant: small-caps } .slanted, .letter cite { font-style: italic }" ++
    " .strong { font-weight: 700 } .upright { font-style: normal }" ++
    " .letter { margin: 1em 2em; font-size: 80% } .signed { text-align: right }" ++
    " .verse { margin-left: 3em; font-style: italic } .big { font-size: 1.5em }" ++
    " .gone { display: none } ul.plain { list-style: none; padding-left: 0 }" ++
    " q.bare { quotes: none }";

/// A chapter set by that sheet in every way it's followed: letters small, slanted, bold and
/// upright, blocks set in and to the right, marks left out, and text hidden.
pub const styled = "<h1 class=\"head\">The Letter from Ulm</h1>" ++
    "<p><span class=\"lead\">The post came early</span>, and with it a <span " ++
    "class=\"slanted\">very <span class=\"upright\">long</span> letter</span>, sealed " ++
    "<span class=\"strong\">twice</span>.<span class=\"gone\"> Never shown.</span></p>" ++
    "<div class=\"letter\"><p>Dear friend, the river has frozen as far as the bridge, and " ++
    "we walk to the market over the ice.</p><p class=\"signed\">Your brother</p></div>" ++
    long_paragraph ++
    "<p class=\"verse\">The garden sleeps in white,<br/>the river keeps the light.</p>" ++
    "<p class=\"big\">A larger line.</p>" ++
    "<ul class=\"plain\"><li>bread</li><li>apples</li></ul>" ++
    "<p>They wrote <q class=\"bare\">come soon</q>, and no more.</p>";

/// A chapter of a table with a header and cells over several columns, and one in a list.
pub const tables = "<h1>The Weather</h1><p>What each month was like by the river.</p>" ++
    "<table><thead><tr><th>Month</th><th>Days of rain</th><th>What the gardener wrote</th>" ++
    "</tr></thead><tbody><tr><td>January</td><td style=\"text-align: right\">11</td>" ++
    "<td>Ice as far as the bridge, and nothing to do but mend the gate.</td></tr>" ++
    "<tr><td>February</td><td style=\"text-align: right\">9</td><td>Snowdrops.</td></tr>" ++
    "<tr><td>March</td><td colspan=\"2\">No notes were kept, the gardener being away all " ++
    "month with his brother.</td></tr></tbody></table><p>And what to sow:</p>" ++
    "<ul><li>early<table><tr><td>peas</td><td>in rows</td></tr><tr><td>beans</td>" ++
    "<td>along the wall</td></tr></table></li></ul><p>The rest can wait.</p>";

/// A drawing with words in it, a chapter of its own: labels beside and in its shapes, the
/// lowest set first and along a slope, and room with none.
pub const labelled_drawing = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"600\" " ++
    "height=\"400\">" ++
    "<text font-size=\"30\" transform=\"translate(60 230) rotate(-12)\">evening walk</text>" ++
    "<text x=\"30\" y=\"70\" font-size=\"40\">River and garden</text>" ++
    "<path d=\"M30 300C150 220 250 380 380 290S520 260 570 300\" fill=\"none\" " ++
    "stroke=\"black\" stroke-width=\"6\"/><rect x=\"360\" y=\"110\" width=\"200\" " ++
    "height=\"90\" fill=\"#ddd\" stroke=\"black\"/><text x=\"460\" y=\"165\" " ++
    "font-size=\"30\" text-anchor=\"middle\">quiet house</text>" ++
    "</svg>";

/// An EPUB of `chapters`, each a body's inner XHTML, as c0.xhtml, c1.xhtml and on, a picture
/// at "p.jpg", and `sheet`, in `alloc`. `nav` is the inner of its contents' top <ol>.
// EPUB 3.3, 7.4
pub fn epub(alloc: std.mem.Allocator, chapters: []const []const u8, nav: []const u8) ![]const u8 {
    // EPUB 3.3, 5.7
    assert(chapters.len > 0);
    var manifest: std.ArrayList(u8) = .empty;
    var spine: std.ArrayList(u8) = .empty;
    var files: std.ArrayList([2][]const u8) = .empty;
    for (chapters, 0..) |body, i| {
        const item = "<item id=\"c{d}\" href=\"c{d}.xhtml\" " ++
            "media-type=\"application/xhtml+xml\"/>";
        try manifest.print(alloc, item, .{ i, i });
        try spine.print(alloc, "<itemref idref=\"c{d}\"/>", .{i});
        const name = try std.fmt.allocPrint(alloc, "OEBPS/c{d}.xhtml", .{i});
        const page = "<?xml version=\"1.0\" encoding=\"utf-8\"?>" ++
            "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>c</title>" ++
            "<link rel=\"stylesheet\" type=\"text/css\" href=\"book.css\"/></head>" ++
            "<body>{s}</body></html>";
        const xhtml = try std.fmt.allocPrint(alloc, page, .{body});
        try files.append(alloc, .{ name, xhtml });
    }
    const opf = try std.fmt.allocPrint(alloc,
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\<dc:identifier id="id">made</dc:identifier><dc:title>Made</dc:title>
        \\<dc:creator>t</dc:creator><dc:language>en</dc:language></metadata>
        \\<manifest>
        \\<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        \\<item id="sheet" href="book.css" media-type="text/css"/>
        \\{s}<item id="pic" href="p.jpg" media-type="image/jpeg"/></manifest>
        \\<spine>{s}</spine></package>
    , .{ manifest.items, spine.items });
    const nav_page = "<?xml version=\"1.0\" encoding=\"utf-8\"?>" ++
        "<html xmlns=\"http://www.w3.org/1999/xhtml\" " ++
        "xmlns:epub=\"http://www.idpf.org/2007/ops\">" ++
        "<head><title>Contents</title></head><body><nav epub:type=\"toc\"><ol>{s}</ol></nav>" ++
        "</body></html>";
    const nav_doc = try std.fmt.allocPrint(alloc, nav_page, .{nav});
    const container = "<?xml version=\"1.0\"?><container version=\"1.0\" " ++
        "xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles>" ++
        "<rootfile full-path=\"OEBPS/content.opf\" " ++
        "media-type=\"application/oebps-package+xml\"/>" ++
        "</rootfiles></container>";
    // OCF 3.3, 4.2.4
    const head = [_][2][]const u8{
        .{ "mimetype", "application/epub+zip" },
        .{ "META-INF/container.xml", container },
        .{ "OEBPS/content.opf", opf },
        .{ "OEBPS/nav.xhtml", nav_doc },
        .{ "OEBPS/book.css", sheet },
        .{ "OEBPS/p.jpg", picture_bytes },
    };
    var archive: zip_write.Archive = .{};
    for ([_][]const [2][]const u8{ &head, files.items }) |list| for (list) |part| {
        try archive.add(alloc, .{
            .name = part[0],
            .contents = part[1],
            .method = .store,
            .data = part[1],
            .mode = zip_write.mode_file | 0o644,
            .time = 0,
            .sizes_after = false,
        });
    };
    assert(archive.count == head.len + chapters.len);
    return archive.finish(alloc);
}
