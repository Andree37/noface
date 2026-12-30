//! EPUB books, read into the same model.Book as Kindle books: paragraphs with their
//! look, bold and italic runs, pictures, links between them, and the contents.
//! Only what a reader needs from the markup is kept: headings, emphasis, lists,
//! quotations and formulas, by their tags and the book's style sheets (styles.zig). An
//! SVG is a picture, whether it's a file the markup or the spine names or written into a
//! chapter's markup, with the pictures it names read for it (`Builder.with_parts`);
//! render/svg.zig draws it.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const notes = @import("../model/notes.zig");
const catalog = @import("../model/catalog.zig");
const zip = @import("zip.zig");
const xml = @import("../base/xml.zig");
const list_marker = @import("../text/list_marker.zig");
const quotes = @import("../text/quotes.zig");
const cuts = @import("cuts.zig");
const styles_mod = @import("styles.zig");
const lists = @import("lists.zig");
const math = @import("math.zig");
const picture = @import("picture.zig");
const zip_write = @import("zip_write.zig");
const memory = @import("../base/memory.zig");
const inflate = @import("../base/inflate.zig");

/// What the library shows, read without opening the whole book.
pub const Info = struct {
    title: []const u8,
    author: []const u8,
    cover: ?[]const u8 = null,
    /// It names an item as its cover, read (`cover`) or not: whether that's a picture
    /// is found only as it's read.
    names_cover: bool = false,
    series: ?catalog.Series = null,
};

/// The package document: metadata, every file it lists, and the reading order.
const Package = struct {
    dir: []const u8, // Folder of the package file; hrefs are relative to it
    title: []const u8 = "",
    author: []const u8 = "",
    items: []Item,
    spine: []const []const u8, // Item ids, in reading order
    toc_ncx: ?[]const u8 = null, // EPUB 2 contents, an item id
    cover_id: ?[]const u8 = null,
    // From Calibre's metadata, which most EPUBs carry: an empty name is none
    series_name: []const u8 = "",
    series_index: f32 = 0,

    /// Each item's index by its path in the archive, for what the book's markup names:
    /// made by `list_paths` for a book being read, empty for its information alone.
    by_path: std.StringHashMapUnmanaged(u32) = .empty,

    const Item = struct {
        id: []const u8,
        href: []const u8,
        media: []const u8,
        properties: []const u8,
        /// The id of the item to use in its place where it can't be (EPUB 3.3, 3.5.1
        /// Manifest fallbacks); empty for none.
        fallback: []const u8,
    };

    fn item(p: *const Package, id: []const u8) ?Item {
        for (p.items) |i| {
            if (std.mem.eql(u8, i.id, id)) return i;
        }
        return null;
    }

    /// The item at `path` in the archive, the first listed there; null for a file the
    /// manifest doesn't list.
    fn item_at(p: *const Package, path: []const u8) ?Item {
        const index = p.by_path.get(path) orelse return null;
        assert(index < p.items.len);
        return p.items[index];
    }

    /// Fills `by_path`, each item's href resolved against the package's folder.
    fn list_paths(p: *Package, alloc: std.mem.Allocator) !void {
        assert(p.by_path.count() == 0);
        for (p.items, 0..) |i, index| {
            const slot = try p.by_path.getOrPut(alloc, try resolve(alloc, p.dir, i.href));
            if (!slot.found_existing) slot.value_ptr.* = @intCast(index);
        }
        assert(p.by_path.count() <= p.items.len);
    }

    /// `first`'s manifest fallback chain: the item, then each its `fallback` names.
    fn chain(p: *const Package, first: Item) Chain {
        return .{ .package = p, .first = first, .at = first };
    }
};

/// A manifest fallback chain walked (EPUB 3.3, 3.5.1 Manifest fallbacks), ended at an
/// id the manifest doesn't list, or at the first item met again: "A reading system MUST
/// terminate the fallback chain at the first reference to a manifest item it has
/// already encountered" (EPUB 3.3 Reading Systems, 5.4 Manifest).
const Chain = struct {
    package: *const Package,
    first: Package.Item,
    at: ?Package.Item,
    /// Items given so far: each a different id, so never more than the manifest has.
    taken: u32 = 0,

    fn next(c: *Chain) ?Package.Item {
        const current = c.at orelse return null;
        c.taken += 1;
        assert(c.taken <= c.package.items.len);
        c.at = c.after(current);
        return current;
    }

    /// The item `current`, the last given, falls back to; null at the chain's end.
    fn after(c: *const Chain, current: Package.Item) ?Package.Item {
        assert(c.taken > 0);
        assert(c.taken <= c.package.items.len);
        if (current.fallback.len == 0) return null;
        const following = c.package.item(current.fallback) orelse return null;
        // The chain again from its start, over the items given: none of them twice
        var walked = c.first;
        for (0..c.taken) |_| {
            if (std.mem.eql(u8, walked.id, following.id)) return null;
            walked = c.package.item(walked.fallback) orelse break;
        }
        return following;
    }
};

/// Where links and the contents land, by `anchor_key`: each to its paragraph.
const Anchors = std.AutoHashMapUnmanaged(AnchorKey, u32);

/// A place links and the contents name: a file's start ("c1.xhtml") or an element in it
/// ("c1.xhtml#late"), hashed. A book of many ids keeps a number for each, never a
/// string; two that collide can only send a link to the other's paragraph, as a target
/// that isn't there sends it nowhere.
const AnchorKey = u64;

/// The key of `file`'s start, or of the element `id` names in it: the one way every
/// anchor and every link's target is named, so the two always meet.
// Assertions: it hashes a book's own names, any bytes at all ('#' too, from "%23").
fn anchor_key(file: []const u8, id: ?[]const u8) AnchorKey {
    var h = std.hash.Wyhash.init(0);
    // The file's length first, so where its name ends is never read from its bytes
    h.update(std.mem.asBytes(&@as(u64, file.len)));
    h.update(file);
    if (id) |name| {
        h.update("#");
        h.update(name);
    }
    return h.final();
}

/// How headings are set by their tags, h1 to h4; h5 and h6 as h4. Sizes are a step of
/// `book.size_scales` each.
const heading_styles = [_]Said{
    .{
        .bold = .{ .value = true },
        .size = .{ .root = book.size_scales[4] },
        .alignment = .{ .value = .center },
        .space_before = 10,
        .space_after = 6,
    },
    .{
        .bold = .{ .value = true },
        .size = .{ .root = book.size_scales[3] },
        .space_before = 8,
        .space_after = 4,
    },
    .{
        .bold = .{ .value = true },
        .size = .{ .root = book.size_scales[2] },
        .space_before = 6,
        .space_after = 3,
    },
    .{ .bold = .{ .value = true }, .space_before = 4, .space_after = 2 },
};
const heading_levels = 6;

/// Tags that end a paragraph and start the next, besides the headings.
const block_names = [_][]const u8{
    "p",          "div", "li",      "blockquote", "br",    "tr",
    "dt",         "dd",  "section", "article",    "aside", "figure",
    "figcaption", "hr",  "pre",     "table",      "ul",    "ol",
    "body",
};
const bold_names = [_][]const u8{ "b", "strong" };
const italic_names = [_][]const u8{ "i", "em", "cite" };
/// Tags whose text is set above its line, or under it.
const raised_names = [_][]const u8{"sup"};
const lowered_names = [_][]const u8{"sub"};
/// A formula's other versions of itself (MathML 3, 5.1), for programs: never shown.
const annotation_names = [_][]const u8{ "annotation", "annotation-xml" };
/// Elements that hold nothing, which HTML lets go unclosed: each closes as it opens.
const void_names = [_][]const u8{ "br", "hr", "img", "image", "wbr", "input", "col" };
/// Tags whose text isn't the book's.
const skipped_names = [_][]const u8{ "style", "script", "head" };
const picture_names = [_][]const u8{ "img", "image" };

/// How preformatted text (`<pre>`, code and verse set as written) is laid out: its own
/// lines kept, a size smaller, and ragged, so neither indented nor justified (layout
/// sets only body-size text so), as a browser sets it apart in a fixed-width face.
const preformatted_style: Said = .{
    .size = .{ .root = book.size_scales[book.normal_size - 1] },
    .alignment = .{ .value = .left },
    .space_before = 4,
    .space_after = 4,
};
/// A quotation set apart is in from both margins, as HTML has it (15.3.3: 40 pixels).
const quotation_style: Said = .{
    .margin_left = .{ .root = 2.5 },
    .margin_right = .{ .root = 2.5 },
};
/// The spaces a tab in preformatted text stands for, as editors show code.
const tab_spaces = 4;
/// U+00A0 NO-BREAK SPACE, in UTF-8: a preformatted line's indent, which layout keeps at
/// a line's start, where it lets ordinary spaces go.
const no_break_space = "\u{00a0}";

comptime {
    assert(heading_styles.len <= heading_levels);
    for (heading_styles) |said| {
        assert(said.bold.?.value);
        // A heading is never set smaller than the text around it
        if (said.size) |size| assert(size.root > 1);
    }
    // A line break is a block, which `start_block` keeps in its block's look
    assert(eql_any("br", &block_names));
    // A tag styles text or makes a block, never both: closing it does one thing
    for (bold_names ++ italic_names ++ skipped_names) |name| {
        assert(!eql_any(name, &block_names));
    }
    for (bold_names) |name| {
        assert(!eql_any(name, &italic_names));
    }
}

fn read_file(alloc: std.mem.Allocator, files: []const zip.Entry, name: []const u8) ![]const u8 {
    // An archive's count of files is 16 bits
    assert(files.len <= std.math.maxInt(u16));
    const e = zip.find(files, name) orelse return error.MissingFile;
    const contents = try zip.read(alloc, &e);
    assert(contents.len == e.size);
    return contents;
}

/// A chapter's markup, read in `scratch`. One too large for it is read into the book's
/// own memory instead, as every chapter once was, so no book that opened stops opening.
fn read_chapter(
    alloc: std.mem.Allocator,
    scratch: *memory.Budget,
    files: []const zip.Entry,
    path: []const u8,
) ![]const u8 {
    assert(scratch.region.?.kind == .bump);
    assert(path.len > 0);
    return read_file(scratch.allocator(), files, path) catch |err| switch (err) {
        error.OutOfMemory => read_file(alloc, files, path),
        else => err,
    };
}

/// Joins an href, as an attribute has it, onto a folder, resolving "..", and drops any
/// "#fragment". Its entities are decoded first ("Q&amp;A.xhtml" is "Q&A.xhtml"), and
/// one starting with "/" is from the archive's root, whatever the folder.
fn resolve(alloc: std.mem.Allocator, dir: []const u8, href: []const u8) ![]const u8 {
    const plain = without_fragment(try decode_attribute(alloc, href));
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
fn found_by_0_2(
    alloc: std.mem.Allocator,
    files: []const zip.Entry,
    dir: []const u8,
    href: []const u8,
) !bool {
    // Never decoded, and from `dir` even when it starts with "/"
    return zip.find(files, try join(alloc, dir, without_fragment(href))) != null;
}

/// An attribute's value with its entities decoded, as XML has it.
fn decode_attribute(alloc: std.mem.Allocator, value: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, value, '&') == null) return value; // Nothing to decode
    var out: std.ArrayList(u8) = .empty;
    try xml.decode(&out, alloc, value);
    assert(out.items.len <= value.len); // An entity is longer than its character
    return out.items;
}

/// "%20" and friends, as hrefs are URL-encoded.
fn unescape(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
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

/// ASCII whitespace, as Infra names it: what EPUB 3.3 Reading Systems (5.3, Metadata)
/// strips and collapses in metadata, and what markup's text is laid out with.
const ascii_whitespace = " \t\n\r\x0c";

/// Collapses each run of ASCII whitespace in `text[from..]` to one space, in place: a
/// run at the very start, or after a space already, is dropped. The length now kept.
fn collapse_whitespace(text: []u8, from: u32) u32 {
    assert(from <= text.len);
    var kept = from;
    // What's kept never gets ahead of what's read
    for (text[from..]) |c| {
        if (std.mem.indexOfScalar(u8, ascii_whitespace, c) != null) {
            if (kept == 0 or text[kept - 1] == ' ') continue;
            text[kept] = ' ';
        } else {
            text[kept] = c;
        }
        kept += 1;
    }
    assert(kept <= text.len);
    return kept;
}

/// The text inside `tag`, just read from `t`, up to where it closes: a title, an
/// author or a contents entry's label. Its entities decoded, and its whitespace
/// stripped and collapsed (EPUB 3.3 Reading Systems 5.3); a picture in it stands as its
/// alternative text, its `alt`, else its `title` (EPUB 3.3 Reading Systems 7, for a
/// label). None for a tag that closes itself ("<dc:creator/>").
fn text_of(alloc: std.mem.Allocator, t: *xml.Tokenizer, tag: *const xml.Tag) ![]const u8 {
    if (tag.self_closing) return "";
    const closing = tag.name;
    assert(closing.len > 0);
    var out: std.ArrayList(u8) = .empty;
    while (t.next()) |tok| switch (tok) {
        .text => |s| try xml.decode(&out, alloc, s),
        .close => |name| if (std.mem.eql(u8, name, closing)) break,
        .open => |o| if (eql_any(o.name, &picture_names)) {
            const alternative = xml.attribute(o.attributes, "alt") orelse
                xml.attribute(o.attributes, "title") orelse "";
            try xml.decode(&out, alloc, alternative);
        },
    };
    const kept = collapse_whitespace(out.items, 0);
    const text = std.mem.trimEnd(u8, out.items[0..kept], " ");
    assert(std.mem.indexOf(u8, text, "  ") == null);
    return text;
}

fn read_package(alloc: std.mem.Allocator, files: []const zip.Entry) !Package {
    // A zip without one is no EPUB at all, where one whose package is missing or
    // damaged is an EPUB damaged: the library lists the second by its name
    const container = read_file(alloc, files, "META-INF/container.xml") catch |err|
        switch (err) {
            error.MissingFile => return error.NoContainer,
            else => |other| return other,
        };
    var path: ?[]const u8 = null;
    var t = xml.Tokenizer{ .data = container };
    while (t.next()) |tok| {
        if (tok == .open and std.mem.eql(u8, tok.open.name, "rootfile")) {
            path = xml.attribute(tok.open.attributes, "full-path");
            break;
        }
    }
    const opf_path = try decode_attribute(alloc, path orelse return error.NoPackage);
    const opf = try read_file(alloc, files, opf_path);
    const dir = std.fs.path.dirnamePosix(opf_path) orelse "";
    assert(dir.len <= opf_path.len);
    var p = Package{ .dir = dir, .items = &.{}, .spine = &.{} };
    var items: std.ArrayList(Package.Item) = .empty;
    var spine: std.ArrayList([]const u8) = .empty;
    t = .{ .data = opf };
    while (t.next()) |tok| {
        if (tok != .open) continue;
        const o = tok.open;
        if (std.mem.eql(u8, o.name, "title") and p.title.len == 0) {
            p.title = try text_of(alloc, &t, &o);
        }
        if (std.mem.eql(u8, o.name, "creator") and p.author.len == 0) {
            p.author = try text_of(alloc, &t, &o);
        }
        if (std.mem.eql(u8, o.name, "item")) try items.append(alloc, .{
            .id = xml.attribute(o.attributes, "id") orelse "",
            .href = xml.attribute(o.attributes, "href") orelse "",
            .media = xml.attribute(o.attributes, "media-type") orelse "",
            .properties = xml.attribute(o.attributes, "properties") orelse "",
            .fallback = xml.attribute(o.attributes, "fallback") orelse "",
        });
        if (std.mem.eql(u8, o.name, "itemref")) {
            if (xml.attribute(o.attributes, "idref")) |id| try spine.append(alloc, id);
        }
        if (std.mem.eql(u8, o.name, "spine")) p.toc_ncx = xml.attribute(o.attributes, "toc");
        if (std.mem.eql(u8, o.name, "meta")) try read_package_meta(alloc, &p, &o);
    }
    p.items = items.items;
    p.spine = spine.items;
    if (p.spine.len == 0) return error.NoSpine;
    assert(p.spine.len > 0);
    return p;
}

/// A <meta> naming the cover, or Calibre's series and place in it.
fn read_package_meta(alloc: std.mem.Allocator, p: *Package, meta: *const xml.Tag) !void {
    assert(std.mem.eql(u8, meta.name, "meta"));
    const name = xml.attribute(meta.attributes, "name") orelse "";
    const content = xml.attribute(meta.attributes, "content");
    if (std.mem.eql(u8, name, "cover")) p.cover_id = content;
    // An attribute's entities decoded: "Q&amp;A" is "Q&A"
    if (std.mem.eql(u8, name, "calibre:series")) {
        p.series_name = try decode_attribute(alloc, content orelse "");
    }
    if (std.mem.eql(u8, name, "calibre:series_index")) {
        p.series_index = series_place(content orelse "");
    }
    // Items are gathered aside, and set on the package once it's all read
    assert(p.items.len == 0);
}

/// Calibre's place in a series: a number from 0 to `catalog.max_index`, as a file name's
/// or a hand-set one is. Anything else ("nan", "inf", "-3", a word) counts as none.
fn series_place(text: []const u8) f32 {
    const place = std.fmt.parseFloat(f32, std.mem.trim(u8, text, " ")) catch return 0;
    if (!std.math.isFinite(place)) return 0;
    if (place < 0 or place > catalog.max_index) return 0;
    return place;
}

/// Title, author and, if asked for, the cover, for the library.
pub fn info(alloc: std.mem.Allocator, data: []const u8, with_cover: bool) !Info {
    const files = try zip.entries(alloc, data);
    const p = try read_package(alloc, files);
    assert(p.spine.len > 0);
    const cover = if (with_cover) try info_cover(alloc, files, &p) else null;
    // Copied into `alloc`, as the title and author are: a package stored as it is is
    // read in `data` itself, which the library lets go of before it keeps the series
    const series: ?catalog.Series = if (p.series_name.len > 0)
        .{ .name = try alloc.dupe(u8, p.series_name), .index = p.series_index }
    else
        null;
    const names_cover = cover_item(&p) != null;
    if (cover != null) assert(names_cover); // Read from the item it names
    return .{
        .title = p.title,
        .author = p.author,
        .cover = cover,
        .names_cover = names_cover,
        .series = series,
    };
}

/// The cover's bytes alone, as `info` reads them, made in `alloc` with what's read to
/// find them; null for a book without one.
pub fn cover_of(alloc: std.mem.Allocator, data: []const u8) !?[]const u8 {
    const files = try zip.entries(alloc, data);
    const p = try read_package(alloc, files);
    assert(p.spine.len > 0);
    const found = try info_cover(alloc, files, &p);
    if (found != null) assert(p.items.len > 0); // One of the package's items
    return found;
}

/// The cover's bytes: the item EPUB 3 marks as the cover image, or the one EPUB 2's
/// metadata names. Null when there's none, or it won't read.
fn info_cover(alloc: std.mem.Allocator, files: []const zip.Entry, p: *const Package) !?[]const u8 {
    assert(p.spine.len > 0);
    const i = cover_item(p) orelse return null;
    const path = try resolve(alloc, p.dir, i.href);
    // A cover that won't read means no picture, not no book; one without the room is
    // the caller's to retry without it
    return read_file(alloc, files, path) catch |err| {
        if (err == error.OutOfMemory) return err;
        return null;
    };
}

/// The item EPUB 3 marks as the cover image, or the one EPUB 2's metadata names.
fn cover_item(p: *const Package) ?Package.Item {
    assert(p.spine.len > 0);
    for (p.items) |i| {
        const marked = std.mem.indexOf(u8, i.properties, "cover-image") != null;
        const named = if (p.cover_id) |id| std.mem.eql(u8, i.id, id) else false;
        if (marked or named) return i;
    }
    return null;
}

/// How a heading's tag sets it: null for any other tag.
fn heading_style(name: []const u8) ?Said {
    if (name.len != 2 or name[0] != 'h') return null;
    if (name[1] < '1' or name[1] > '0' + heading_levels) return null;
    const index = @min(name[1] - '1', heading_styles.len - 1);
    assert(index < heading_styles.len);
    return heading_styles[index];
}

/// How an element's tag alone has it set (HTML, 15.3): in a heading, what sets text apart
/// as a block is the heading's own.
// Assertions: a damaged book's tag may have any name, or none.
fn tag_style(name: []const u8, in_heading: bool) Said {
    if (eql_any(name, &bold_names)) return .{ .bold = .{ .value = true } };
    if (eql_any(name, &italic_names)) return .{ .italic = .{ .value = true } };
    if (lists.is_list(name)) return .{ .marks = .{ .value = .tagged } };
    if (std.mem.eql(u8, name, "blockquote")) return quotation_style;
    if (in_heading) return .{};
    if (std.mem.eql(u8, name, "pre")) return preformatted_style;
    return heading_style(name) orelse .{};
}

fn is_block(name: []const u8) bool {
    const block = eql_any(name, &block_names) or heading_style(name) != null;
    // Closing a tag ends a paragraph or a style, never both
    if (block) {
        assert(!eql_any(name, &bold_names));
        assert(!eql_any(name, &italic_names));
    }
    return block;
}

fn eql_any(name: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |l| {
        if (std.mem.eql(u8, name, l)) return true;
    }
    return false;
}

/// Paragraphs as they're made, on shelves that never move, each twice the one before:
/// a list grown on the book's bump region would leave every copy it outgrew behind it.
/// Joined into one slice once the book is read, the shelves then the only bytes left.
const Shelves = struct {
    shelves: [shelves_max][]book.Paragraph = undefined,
    shelf_count: u32 = 0, // Shelves made, the last being filled
    count: u32 = 0, // Paragraphs on them

    const first_shelf = 1024;
    /// As many as a shelf's size fits a u32: some four billion paragraphs, far past what
    /// a book's region holds, which runs out long before `append` says so itself.
    const shelves_max = 22;

    comptime {
        assert(@as(u64, first_shelf) << (shelves_max - 1) <= std.math.maxInt(u32));
        assert(@as(u64, first_shelf) << shelves_max > std.math.maxInt(u32));
    }

    /// The paragraphs every shelf made so far holds.
    fn capacity(s: *const Shelves) u64 {
        assert(s.shelf_count <= shelves_max);
        return first_shelf * ((@as(u64, 1) << @intCast(s.shelf_count)) - 1);
    }

    /// Adds `p` after the others; its index.
    /// The paragraph made `index`th, where it sits on its shelf.
    fn at(s: *Shelves, index: u32) *book.Paragraph {
        assert(index < s.count);
        var first: u32 = 0; // The index the shelf's first paragraph has
        for (s.shelves[0..s.shelf_count], 0..) |shelf, k| {
            assert(shelf.len == @as(u32, first_shelf) << @intCast(k));
            if (index < first + shelf.len) return &shelf[index - first];
            first += @intCast(shelf.len);
        }
        unreachable; // Below `count`: on a shelf made
    }

    fn append(s: *Shelves, alloc: std.mem.Allocator, p: book.Paragraph) !u32 {
        assert(s.count <= s.capacity());
        if (s.count == s.capacity()) {
            if (s.shelf_count == shelves_max) return error.OutOfMemory;
            const size = @as(u32, first_shelf) << @intCast(s.shelf_count);
            s.shelves[s.shelf_count] = try alloc.alloc(book.Paragraph, size);
            s.shelf_count += 1;
        }
        const last = s.shelf_count - 1;
        const on_last = s.count - (first_shelf * ((@as(u32, 1) << @intCast(last)) - 1));
        s.shelves[last][on_last] = p;
        const index = s.count;
        s.count += 1;
        assert(s.count <= s.capacity());
        return index;
    }

    /// Every paragraph, in order, in one slice of exactly their count.
    fn join(s: *const Shelves, alloc: std.mem.Allocator) ![]book.Paragraph {
        const all = try alloc.alloc(book.Paragraph, s.count);
        var done: u32 = 0;
        for (s.shelves[0..s.shelf_count]) |shelf| {
            const take = @min(shelf.len, s.count - done);
            @memcpy(all[done..][0..take], shelf[0..take]);
            done += take;
        }
        assert(done == s.count);
        return all;
    }
};

/// An insert noted as its paragraph is read, and whether the book hides it.
const Shown = struct { insert: book.Insert, hidden: bool };

/// Whether HTML hides what `tag` holds: by its `hidden` (6.1), or a formula's other
/// version of itself.
fn hides(tag: *const xml.Tag) bool {
    if (eql_any(tag.name, &annotation_names)) return true;
    return xml.attribute(tag.attributes, "hidden") != null;
}

/// A link before its target is known: from where, to which anchor.
const PendingLink = struct { paragraph: u32, start: u32, end: u32, target: AnchorKey };

const Said = styles_mod.Said;
const Style = styles_mod.Style;

/// The most elements open inside each other that have styles of their own: one deeper is
/// styled as the last of them.
const open_max = 256;

/// An element open in the body, and its style.
const Open = struct { name: []const u8, block: bool, style: Style };

/// How the text being read is set otherwise than its paragraph's look.
const Setting = struct {
    bold: ?bool = null,
    italic: ?bool = null,
    small_caps: ?bool = null,
    level: book.Level = .base,
};

/// Builds paragraphs from one spine file's body.
const Builder = struct {
    alloc: std.mem.Allocator,
    /// The chapter's scratch, where its markup was read: a link's or picture's path is
    /// worked out there and given back as soon as it's a key or found, so none pile up.
    scratch: *memory.Budget,
    files: []const zip.Entry,
    /// The book's manifest, its paths listed: only what it lists is drawn.
    package: *const Package,
    made: Shelves = .{},
    /// The chapter being read is one 0.2.0 couldn't find, so its paragraphs weren't in
    /// its numbering (`Paragraph.skipped_by_0_2`).
    skipped_by_0_2: bool = false,
    anchors: Anchors = .empty,
    // Anchors that fall partway into a paragraph
    inner_anchors: std.AutoHashMapUnmanaged(AnchorKey, void) = .empty,
    links: std.ArrayList(PendingLink) = .empty,
    text: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(book.Run) = .empty,
    styles: styles_mod.Styles,
    usual: styles_mod.Usual = .{},
    /// The elements open in the body, outermost first, those past `open_max` counted
    /// alone; and the innermost block's style, its paragraphs'.
    open: [open_max]Open = undefined,
    open_count: u32 = 0,
    open_past: u32 = 0,
    block_style: Style = .{},
    setting: Setting = .{},
    /// The least and most size of the paragraph's text so far that's shown.
    size_least: f32 = std.math.floatMax(f32),
    size_most: f32 = 0,
    raised: u32 = 0, // How many tags raising text, and in a formula, its parts
    lowered: u32 = 0,
    run_start: ?u32 = null, // Where the text set as `setting` began, when it's set apart
    // A link not yet closed: where its text starts, and where it goes
    /// A link started: in which paragraph (the one being built), where, and to what.
    link: ?struct { paragraph: u32, start: u32, target: []const u8 } = null,
    section: u32 = 0,
    starts: book.PageStarts = .{}, // Which paragraphs start a page
    /// Headings open (<h1> to <h6>), the blocks inside them theirs.
    heading_depth: u32 = 0,
    file: []const u8 = "",
    dir: []const u8 = "", // The chapter file's folder, for the paths it refers to
    in_body: bool = false,
    /// The chapter's style sheet (`chapter_styles`), once an SVG written into it needs it.
    svg_styles: ?[]const u8 = null,
    skipping: ?[]const u8 = null, // Inside <head>, <style> or <script>: no text
    /// Preformatted elements open (`<pre>`): their text keeps its lines and indents.
    preformatted: u32 = 0,
    /// What the markup shows beside the paragraph's text so far (book.zig `Insert`).
    inserts: std.ArrayList(Shown) = .empty,
    /// Where the paragraph's last character with ink ends, and its last that's shown:
    /// nothing, or only spaces, comes after them.
    inked_end: u32 = 0,
    shown_end: u32 = 0,
    cuts: cuts.Cuts = .{}, // The paragraph's text left out of it as it ends
    /// The element whose contents the book hides: its name, how many of that name are
    /// open from it on, the blocks open inside it, and where in this paragraph's text
    /// what it hides starts.
    hidden: ?struct { name: []const u8, open: u32, blocks: u32, start: u32 } = null,
    lists: lists.Lists = .{}, // Those open
    /// The marker for the first paragraph shown of the item just opened, and how many
    /// lists deep the item is.
    marker: ?struct { marker: list_marker.Marker, depth: u32 } = null,
    quotations: u32 = 0, // How many `<q>` are open
    language: []const u8 = "", // The chapter's, as its `<html>` or `<body>` says
    formula: math.Math = .{},
    // Anchors for the next paragraph: an element's, or a chapter's start. Made when
    // seen, so one carried past its chapter's last paragraph still names that chapter.
    waiting_anchors: std.ArrayList(AnchorKey) = .empty,

    /// The paragraph's text so far, in bytes. Text comes from one chapter file, which
    /// the zip reader keeps under `zip.size_max`, and decoding it only shrinks it.
    fn text_length(b: *const Builder) u32 {
        const length = b.text.items.len;
        assert(length <= zip.size_max);
        return @intCast(length);
    }

    /// Closes the stretch set apart running so far, before the setting changes.
    fn end_run(b: *Builder) !void {
        const start = b.run_start orelse return;
        b.run_start = null;
        const end = b.text_length();
        // Text only grows until `flush`, which ends the run before clearing it
        assert(start <= end);
        if (end == start) return;
        try b.runs.append(b.alloc, .{
            .start = start,
            .end = end,
            .bold = b.setting.bold,
            .italic = b.setting.italic,
            .small_caps = b.setting.small_caps,
            .level = b.setting.level,
        });
    }

    /// Where text stands now. A power inside an index, which one step can't show, is
    /// raised, as the power it is.
    fn level(b: *const Builder) book.Level {
        if (b.raised > 0) return .raised;
        return if (b.lowered > 0) .lowered else .base;
    }

    /// The style of the text being read: the innermost element's.
    fn style(b: *const Builder) *const Style {
        assert(b.open_count <= open_max);
        return if (b.open_count == 0) &b.block_style else &b.open[b.open_count - 1].style;
    }

    /// What's said of the element `tag` opens, by its tag alone `usual`. How far in a list
    /// or its item is set is the layout's, by how deep it is, so its markers have room.
    fn said_of(b: *Builder, tag: *const xml.Tag, usual: *const Said) Said {
        assert(b.in_body);
        var said = b.styles.of(tag, usual);
        if (lists.is_list(tag.name) or std.mem.eql(u8, tag.name, "li")) {
            said.margin_left = null;
            said.padding_left = null;
            assert(is_block(tag.name));
        }
        return said;
    }

    /// Goes into the element `tag` opens, said to be styled as `said`.
    fn enter(b: *Builder, tag: *const xml.Tag, said: *const Said) !void {
        assert(!tag.self_closing);
        if (b.open_count == open_max) {
            b.open_past += 1;
            return;
        }
        const body = std.mem.eql(u8, tag.name, "body");
        const block = is_block(tag.name);
        const styled: Style = if (body) .of_body(said) else .of(b.style(), said);
        // Its text before the block is a paragraph already, in the style round it
        if (block) assert(b.text.items.len == 0);
        b.open[b.open_count] = .{ .name = tag.name, .block = block, .style = styled };
        b.open_count += 1;
        if (block) b.block_style = styled;
        try b.settle_setting();
        assert(b.open_count > 0);
    }

    /// Whether the block being read ends as `name` opens: a paragraph or a list's item
    /// left unclosed, at the next one (HTML, 13.1.2.4).
    fn closes_before(b: *const Builder, name: []const u8) bool {
        if (!std.mem.eql(u8, name, "p") and !std.mem.eql(u8, name, "li")) return false;
        assert(is_block(name));
        if (b.open_past > 0) return false;
        var at = b.open_count;
        while (at > 0) {
            at -= 1;
            if (b.open[at].block) return std.mem.eql(u8, b.open[at].name, name);
        }
        return false;
    }

    /// Comes out of the innermost element open named `name`, and of those left open in
    /// it; a stray closing tag does nothing.
    fn leave(b: *Builder, name: []const u8) !void {
        if (b.open_past > 0) {
            b.open_past -= 1;
            return;
        }
        var at = b.open_count;
        while (at > 0) {
            at -= 1;
            if (std.mem.eql(u8, b.open[at].name, name)) break;
        } else return;
        b.open_count = at;
        b.block_style = .{};
        while (at > 0) {
            at -= 1;
            if (!b.open[at].block) continue;
            b.block_style = b.open[at].style;
            break;
        }
        try b.settle_setting();
        assert(b.open_count < open_max);
        assert(b.open_past == 0);
    }

    /// The text from here on is set as the elements open say: where that's not as it was,
    /// a run ends and another starts.
    fn settle_setting(b: *Builder) !void {
        assert(b.in_body);
        const now = b.style();
        const block = &b.block_style;
        const setting: Setting = .{
            .bold = if (now.bold != block.bold) now.bold else null,
            .italic = if (now.italic != block.italic) now.italic else null,
            .small_caps = if (now.small_caps != block.small_caps) now.small_caps else null,
            .level = b.level(),
        };
        if (std.meta.eql(setting, b.setting)) return;
        try b.end_run();
        assert(b.run_start == null);
        b.setting = setting;
        b.start_run();
        assert(std.meta.eql(b.setting, setting));
    }

    fn start_run(b: *Builder) void {
        // Every run started has ended first
        assert(b.run_start == null);
        if (!std.meta.eql(b.setting, Setting{})) b.run_start = b.text_length();
        if (b.run_start) |start| assert(start == b.text.items.len);
    }

    fn add_text(b: *Builder, raw: []const u8) !void {
        assert(b.in_body);
        assert(b.skipping == null);
        // Decoded onto the paragraph's text, then squeezed where it lies: no copy
        const start = b.text_length();
        try xml.decode(&b.text, b.alloc, raw);
        if (b.preformatted > 0) {
            try b.keep_lines(start);
        } else {
            const written = b.text.items[start..];
            const spaced = written.len > 0 and
                std.mem.indexOfScalar(u8, xml.whitespace, written[0]) != null;
            // Whitespace in markup is layout, not text: runs of it become one space
            b.text.shrinkRetainingCapacity(collapse_whitespace(b.text.items, start));
            if (b.text.items.len > 0) assert(b.text.items[0] != ' ');
            try b.cut_space(start, spaced);
        }
        if (book.is_blank(b.text.items[start..])) return;
        b.inked_end = b.text_length();
        if (b.hidden != null) return;
        b.shown_end = b.inked_end;
        b.size_least = @min(b.size_least, b.style().rem);
        b.size_most = @max(b.size_most, b.style().rem);
    }

    /// Leaves out the white space in the text from `start` that's a formula's markup. One
    /// left out just before it is shown after all when this text was `spaced` from what
    /// came before, its own space having gone into that one, or is an operator's.
    fn cut_space(b: *Builder, start: u32, spaced: bool) !void {
        assert(start <= b.text.items.len);
        const written = b.text.items[start..];
        const space: math.Space = if (b.formula.inside()) b.formula.space_in(written) else .kept;
        const wanted = switch (space) {
            .kept => spaced and b.hidden == null,
            .kept_before => true,
            .dropped => false,
        };
        if (wanted and start > 0 and b.text.items[start - 1] == ' ') b.cuts.give_back(start - 1);
        if (space != .dropped) return;
        for (written, start..) |byte, at| {
            if (byte == ' ') try b.cuts.add(b.alloc, @intCast(at), @intCast(at + 1));
        }
    }

    /// Shows `text` beside the paragraph's, before what comes next or after what came
    /// last (book.zig `Insert`), copied into the book's memory.
    fn insert(b: *Builder, side: book.Side, text: []const u8) !void {
        assert(b.in_body);
        if (text.len == 0) return;
        const at = b.text_length();
        const kept = try b.alloc.dupe(u8, text);
        try b.inserts.append(b.alloc, .{
            .insert = .{ .at = at, .side = side, .text = kept },
            .hidden = b.hidden != null,
        });
        assert(b.inserts.items.len > 0);
    }

    /// Shows `text` after what came last, closing what an insert before it opened. Around
    /// nothing, neither is shown.
    fn insert_closing(b: *Builder, text: []const u8) !void {
        assert(b.in_body);
        if (text.len == 0) return;
        const end = if (b.hidden == null) b.shown_end else b.inked_end;
        // Bounded: each turn takes one away
        while (b.inserts.items.len > 0) {
            const last = b.inserts.items[b.inserts.items.len - 1];
            assert(last.insert.at <= b.text.items.len);
            if (last.insert.at < end) break; // Something to show came after it
            const hidden_inside = last.hidden and b.hidden == null;
            if (!hidden_inside and last.insert.side == .after) break;
            b.inserts.shrinkRetainingCapacity(b.inserts.items.len - 1);
            if (!hidden_inside) return;
        }
        try b.insert(.after, text);
    }

    /// Preformatted text from `start` as written: each of its line breaks one (a
    /// carriage return's too), the line break opening the element dropped (HTML
    /// 13.2.6.4.7), each tab as spaces, and each line's indent made no-break spaces.
    fn keep_lines(b: *Builder, start: u32) !void {
        assert(b.preformatted > 0);
        assert(start <= b.text.items.len);
        const written = try b.alloc.dupe(u8, b.text.items[start..]);
        defer b.alloc.free(written);
        b.text.shrinkRetainingCapacity(start);
        var line_start = start == 0 or b.text.items[start - 1] == '\n';
        for (written, 0..) |byte, at| {
            if (byte == '\r' and at + 1 < written.len and written[at + 1] == '\n') continue;
            if (byte == '\n' or byte == '\r') {
                // The line break right after <pre> is the markup's, not the text's
                if (b.text.items.len > 0) try b.text.append(b.alloc, '\n');
                line_start = true;
                continue;
            }
            const spaces: u32 = if (byte == ' ') 1 else if (byte == '\t') tab_spaces else 0;
            if (spaces == 0) {
                try b.text.append(b.alloc, byte);
                line_start = false;
                continue;
            }
            const space: []const u8 = if (line_start) no_break_space else " ";
            for (0..spaces) |_| try b.text.appendSlice(b.alloc, space);
        }
        assert(b.text.items.len >= start);
    }

    /// Ends the paragraph being built, if it has any text.
    fn flush(b: *Builder) !void {
        try b.end_run();
        if (b.hidden) |*hidden| {
            try b.cuts.add(b.alloc, hidden.start, b.text_length());
            hidden.start = 0; // The next paragraph's is hidden from its start
        }
        _ = b.trim_end();
        if (b.text.items.len > 0) try b.flush_paragraph();
        b.text.clearRetainingCapacity();
        b.runs.clearRetainingCapacity();
        b.inserts.clearRetainingCapacity();
        b.cuts.clear();
        b.inked_end = 0;
        b.shown_end = 0;
        b.size_least = std.math.floatMax(f32);
        b.size_most = 0;
        b.start_run();
        assert(b.text.items.len == 0);
        assert(b.runs.items.len == 0);
    }

    /// Takes the spaces and line breaks off the paragraph's end, which end nothing;
    /// how many.
    fn trim_end(b: *Builder) u32 {
        const before = b.text_length();
        while (b.text.items.len > 0) {
            const last = b.text.items[b.text.items.len - 1];
            if (last != ' ' and last != '\n') break;
            _ = b.text.pop();
        }
        b.trim_ranges();
        const after = b.text_length();
        assert(after <= before);
        return before - after;
    }

    /// Takes the cuts out of the paragraph's text, its runs, links and inserts moved
    /// with what's left; what went, for the paragraph to keep.
    fn take_cuts(b: *Builder) ![]const book.Cut {
        assert(b.shown_end > 0); // Something is left
        if (!b.cuts.settle(b.text.items)) return &.{};
        for (b.runs.items) |*run| b.move_range(&run.start, &run.end);
        var index = b.links.items.len;
        // This paragraph's links are the last ones added
        while (index > 0 and b.links.items[index - 1].paragraph == b.made.count) {
            index -= 1;
            const link = &b.links.items[index];
            b.move_range(&link.start, &link.end);
        }
        for (b.inserts.items) |*shown| shown.insert.at = b.cuts.moved(shown.insert.at);
        b.text.shrinkRetainingCapacity(b.cuts.take(b.text.items));
        // Spaces the last cut leaves at the end aren't its text either: a character each
        const trimmed = b.trim_end();
        assert(b.text.items.len > 0);
        return b.cuts.left_out(b.alloc, b.text_length(), trimmed);
    }

    fn move_range(b: *const Builder, start: *u32, end: *u32) void {
        assert(start.* <= end.*);
        start.* = b.cuts.moved(start.*);
        end.* = b.cuts.moved(end.*);
        assert(start.* <= end.*);
    }

    /// The inserts of the paragraph, its text settled, each against the character it's
    /// shown beside, not a space between them, and in the order they're shown. One beside
    /// none goes, and one the book hides from a paragraph that isn't.
    fn settle_inserts(b: *Builder, hidden: bool) ![]const book.Insert {
        const text = b.text.items;
        assert(text.len > 0);
        const settled = try b.alloc.alloc(book.Insert, b.inserts.items.len);
        var kept: u32 = 0;
        for (b.inserts.items) |*noted| {
            if (noted.hidden and !hidden) continue;
            const shown = noted.insert;
            var at: u32 = @min(shown.at, b.text_length());
            switch (shown.side) {
                .before => while (at < text.len and text[at] == ' ') {
                    at += 1;
                },
                .after => while (at > 0 and text[at - 1] == ' ') {
                    at -= 1;
                },
            }
            if (at == @as(u32, if (shown.side == .before) b.text_length() else 0)) continue;
            settled[kept] = .{ .at = at, .side = shown.side, .text = shown.text };
            kept += 1;
        }
        assert(kept <= settled.len);
        std.sort.block(book.Insert, settled[0..kept], {}, comes_first);
        return settled[0..kept];
    }

    fn comes_first(_: void, a: book.Insert, b: book.Insert) bool {
        if (a.at != b.at) return a.at < b.at;
        return a.side == .after and b.side == .before;
    }

    /// Ends the runs and links of the paragraph being built where its text now ends: a
    /// trailing space they took in was trimmed after they ended. One left over no text
    /// is dropped.
    fn trim_ranges(b: *Builder) void {
        const length = b.text_length();
        const paragraph = b.made.count;
        var runs_kept: u32 = 0;
        for (b.runs.items) |r| {
            if (r.start >= @min(r.end, length)) continue;
            b.runs.items[runs_kept] = r;
            b.runs.items[runs_kept].end = @min(r.end, length);
            runs_kept += 1;
        }
        b.runs.shrinkRetainingCapacity(runs_kept);
        // This paragraph's links are the last ones added
        var index: u32 = @intCast(b.links.items.len);
        for (0..b.links.items.len) |_| {
            if (index == 0) break;
            const l = &b.links.items[index - 1];
            if (l.paragraph != paragraph) break;
            index -= 1;
            l.end = @min(l.end, length);
            if (l.start >= l.end) _ = b.links.orderedRemove(index);
        }
        for (b.runs.items) |r| assert(r.end <= length);
        for (b.links.items[index..]) |l| assert(l.end <= length);
    }

    fn flush_paragraph(b: *Builder) !void {
        assert(b.text.items.len > 0);
        assert(b.text.items[0] != ' ');
        // One the book hides whole keeps its text, as it's still a paragraph (book.zig)
        const hidden = b.shown_end == 0 and b.cuts.items.items.len > 0;
        const left_out = if (b.shown_end > 0) try b.take_cuts() else &.{};
        assert(b.text.items.len > 0);
        const in_heading = b.heading_depth > 0;
        // Its size is its block's, or its words' own where all of them share one
        const one_size = b.size_least == b.size_most;
        var look = b.block_style.look(if (one_size) b.size_most else b.block_style.rem);
        look.heading = in_heading;
        if (!hidden and !in_heading) b.usual.count(&look, b.text_length());
        const index = try b.made.append(b.alloc, .{
            .text = try b.alloc.dupe(u8, b.text.items),
            .look = look,
            .runs = try b.alloc.dupe(book.Run, b.runs.items),
            .inserts = try b.settle_inserts(hidden),
            // An item's marker waits for the first of it that's shown
            .marker = if (hidden) null else b.take_marker(),
            .list_depth = @intCast(@min(b.lists.depth, std.math.maxInt(u8))),
            .cuts = left_out,
            .hidden = hidden,
            .section = b.section,
            // Hidden text starts no page: what's shown after it does
            .page_start = !hidden and b.starts.take(b.made.count, b.text.items, in_heading),
            .skipped_by_0_2 = b.skipped_by_0_2,
        });
        try b.place_anchors(index);
    }

    /// The marker of the list item just opened, for its first paragraph alone.
    fn take_marker(b: *Builder) ?list_marker.Marker {
        const waiting = b.marker orelse return null;
        assert(waiting.depth > 0);
        assert(waiting.depth <= b.lists.depth); // Its list is open
        b.marker = null;
        return waiting.marker;
    }

    fn place_anchors(b: *Builder, index: u32) !void {
        // The paragraph the anchors land on is the one just added
        assert(index + 1 == b.made.count);
        for (b.waiting_anchors.items) |key| {
            const slot = try b.anchors.getOrPut(b.alloc, key);
            if (!slot.found_existing) slot.value_ptr.* = index;
        }
        b.waiting_anchors.clearRetainingCapacity();
        assert(b.waiting_anchors.items.len == 0);
    }

    /// The picture the markup names by `src`: a data URL's, or the file's at `src` from
    /// `dir`, where the manifest lists it.
    fn add_picture(b: *Builder, dir: []const u8, src: []const u8) !void {
        assert(b.in_body);
        assert(b.skipping == null); // A picture in <head> or <script> isn't the book's
        const at = b.scratch.mark();
        defer b.scratch.rewind(at);
        if (std.ascii.startsWithIgnoreCase(src, data_scheme)) {
            const url = try decode_attribute(b.scratch.allocator(), src);
            const image = try data_picture(b.alloc, b.scratch.allocator(), url) orelse return;
            // 0.2.0 drew no data URL's picture
            return b.add_image(try b.with_parts(image, dir), true);
        }
        const path = try resolve(b.scratch.allocator(), dir, src);
        const listed = try b.listed_picture(path) orelse return;
        const folder = std.fs.path.dirnamePosix(listed.path) orelse "";
        const image = try b.with_parts(listed.image, folder);
        // Missed by 0.2.0 with its chapter, or by itself, or an SVG, which it never drew
        const seen_by_0_2 = try found_by_0_2(b.scratch.allocator(), b.files, dir, src);
        try b.add_image(image, b.skipped_by_0_2 or !seen_by_0_2 or image.svg);
    }

    /// A picture the manifest lists, and its path in the archive.
    const Listed = struct { image: book.Image, path: []const u8 };

    /// The picture at `path`: the manifest's item there, or the first of its fallbacks
    /// noface draws (EPUB 3.3 Reading Systems, 5.4 Manifest), with the path it's at.
    /// Null for a file the manifest doesn't list, which isn't the book's to show (the
    /// W3C's test pkg-manifest-unlisted-resource: "The image should not be shown").
    fn listed_picture(b: *Builder, path: []const u8) !?Listed {
        const p = b.package;
        assert(p.by_path.count() <= p.items.len);
        var chain = p.chain(p.item_at(path) orelse return null);
        for (0..p.items.len) |_| {
            const candidate = chain.next() orelse break;
            const candidate_path = try resolve(b.scratch.allocator(), p.dir, candidate.href);
            const image = try drawable(b.scratch.allocator(), b.files, candidate_path) orelse
                continue;
            assert(image.width > 0);
            return .{ .image = image, .path = candidate_path };
        }
        return null;
    }

    /// `image` with its parts when it's an SVG (model/book.zig `Part`): each picture its
    /// `<image>` elements name by `href` (SVG 1.1, 5.7), read as the markup's pictures
    /// are, a data URL's or a file's the manifest lists, a path from `dir`, the SVG's
    /// folder. One it names past `svg_parts_max`, one the book can't read, and all of
    /// them when its markup is past `svg_markup_bytes_max` or won't inflate, aren't read:
    /// it's drawn without them. Its markup is read in the scratch, its parts kept in the
    /// book's memory.
    fn with_parts(b: *Builder, image: book.Image, dir: []const u8) !book.Image {
        if (!image.svg) return image;
        const scratch = b.scratch.allocator();
        const markup = try svg_markup(scratch, &image) orelse return image;
        var parts: std.ArrayList(book.Part) = .empty;
        var t = xml.Tokenizer{ .data = markup };
        // Bounded: each token moves on through the markup
        while (t.next()) |token| {
            const tag = switch (token) {
                .open => |tag| tag,
                .close, .text => continue,
            };
            if (!std.mem.eql(u8, tag.name, "image")) continue;
            const href = xml.attribute(tag.attributes, "href") orelse continue;
            if (part_named(parts.items, href)) continue;
            if (parts.items.len == svg_parts_max) break;
            const part = try b.part_at(dir, href) orelse continue;
            try parts.append(scratch, .{ .href = try b.alloc.dupe(u8, href), .image = part });
        }
        var kept = image;
        kept.parts = try b.alloc.dupe(book.Part, parts.items);
        assert(kept.parts.len <= svg_parts_max);
        return kept;
    }

    /// The picture an SVG's `href` names, from `dir`: a data URL's, or the file's the
    /// manifest lists; its own parts none.
    fn part_at(b: *Builder, dir: []const u8, href: []const u8) !?book.Image {
        const scratch = b.scratch.allocator();
        if (std.ascii.startsWithIgnoreCase(href, data_scheme)) {
            const url = try decode_attribute(scratch, href);
            return data_picture(b.alloc, scratch, url);
        }
        const path = try resolve(scratch, dir, href);
        const listed = try b.listed_picture(path) orelse return null;
        assert(listed.image.parts.len == 0); // Read as a file, never with its own
        return listed.image;
    }

    /// An SVG written into the chapter's markup `xhtml` (HTML's foreign elements, EPUB
    /// 3.3, 6.1.4.2), from `start` to `end`: its markup copied into the book's memory,
    /// its size its root's, its parts from the chapter's folder, its styles the
    /// chapter's. One past `svg_markup_bytes_max` isn't kept.
    fn add_inline_svg(b: *Builder, xhtml: []const u8, start: u32, end: u32) !void {
        const markup = xhtml[start..end];
        assert(std.mem.startsWith(u8, markup, "<"));
        if (markup.len > svg_markup_bytes_max) return;
        const found = picture.of_bytes(markup) orelse return; // Its root never ends
        assert(found.svg);
        const at = b.scratch.mark();
        defer b.scratch.rewind(at);
        var image = found;
        image.data = try b.alloc.dupe(u8, markup);
        if (b.svg_styles == null) b.svg_styles = try b.chapter_styles(xhtml);
        image.styles = b.svg_styles.?;
        image = try b.with_parts(image, b.dir);
        // 0.2.0 drew the pictures inside it as its own: one paragraph where it named any
        try b.add_image(image, b.skipped_by_0_2 or image.parts.len == 0);
    }

    /// The chapter's style sheet, as its SVGs are styled by it (`StyleTexts`): copied
    /// into the book's memory, once a chapter, as the markup goes before a picture is
    /// drawn. What's past `svg_markup_bytes_max` is left out, as an SVG's own would be.
    fn chapter_styles(b: *Builder, xhtml: []const u8) ![]const u8 {
        assert(b.svg_styles == null);
        // Its size first, so it's copied once, straight into the book's memory
        var size: u32 = 0;
        var counted: StyleTexts = .{ .t = .{ .data = xhtml } };
        // Bounded: each text is further through the markup, in both loops
        while (counted.next()) |text| {
            if (text.len > svg_markup_bytes_max - size) break;
            size += @intCast(text.len);
        }
        const styles = try b.alloc.alloc(u8, size);
        var copied: u32 = 0;
        var texts: StyleTexts = .{ .t = .{ .data = xhtml } };
        while (copied < size) {
            const text = texts.next().?; // As counted
            @memcpy(styles[copied..][0..text.len], text);
            copied += @intCast(text.len);
        }
        assert(copied == size);
        return styles;
    }

    /// A paragraph holding `image` alone; `skipped_by_0_2` when 0.2.0 didn't draw it.
    fn add_image(b: *Builder, image: book.Image, skipped_by_0_2: bool) !void {
        assert(image.width > 0);
        try b.flush();
        const hidden = b.hidden != null;
        const index = try b.made.append(b.alloc, .{
            .text = "",
            .image = image,
            .hidden = hidden,
            .section = b.section,
            .page_start = !hidden and b.starts.take(b.made.count, "", b.heading_depth > 0),
            .skipped_by_0_2 = skipped_by_0_2,
        });
        try b.place_anchors(index);
        assert(b.made.count == index + 1);
    }

    /// A spine item that is a picture, at `path`: a chapter of its one page, holding it
    /// (EPUB 3.3 Reading Systems, 5.4 Manifest: a core media type used in the spine).
    fn picture_chapter(b: *Builder, path: []const u8, image: book.Image) !void {
        // The chapter before ended its last paragraph
        assert(b.text.items.len == 0);
        b.file = path;
        b.dir = std.fs.path.dirnamePosix(path) orelse "";
        try b.waiting_anchors.append(b.alloc, anchor_key(path, null));
        // 0.2.0 read only XHTML in the spine
        try b.add_image(try b.with_parts(image, b.dir), true);
        assert(b.waiting_anchors.items.len == 0); // Its start is the picture
    }

    /// Adds one chapter's text: its paragraphs, with their styles, pictures, links and
    /// the anchors links can point to.
    fn chapter(b: *Builder, path: []const u8, xhtml: []const u8) !void {
        // The chapter before ended its last paragraph
        assert(b.text.items.len == 0);
        b.file = path;
        b.dir = std.fs.path.dirnamePosix(path) orelse "";
        // Its start: the first paragraph after it, which is the next chapter's when
        // this one has none
        try b.waiting_anchors.append(b.alloc, anchor_key(path, null));
        b.in_body = false;
        b.svg_styles = null;
        b.skipping = null;
        try b.read_styles(xhtml);
        var t = xml.Tokenizer{ .data = xhtml };
        var svg: ?InlineSvg = null;
        // Bounded: each token moves on through the markup
        while (t.next()) |tok| {
            if (svg) |*open| {
                if (!open.ends(tok)) continue;
                try b.add_inline_svg(xhtml, open.start, t.position);
                try b.end_hidden("svg");
                svg = null;
                continue;
            }
            switch (tok) {
                .text => |text| if (b.in_body and b.skipping == null) try b.add_text(text),
                .open => |tag| if (b.opens_svg(&tag)) {
                    svg = .{ .start = t.token_start };
                    b.start_hidden(&tag, b.styles.of(&tag, &.{}).hidden orelse false);
                    if (xml.attribute(tag.attributes, "id")) |id| try b.note_anchor(id);
                } else try b.open_tag(&tag),
                .close => |name| try b.close_tag(name),
            }
        }
        // One left open runs to the chapter's end, as a forgiving reader takes it
        if (svg) |open| try b.add_inline_svg(xhtml, open.start, t.position);
        // Bold or italic left open closes with the chapter: its last stretch keeps the
        // style, and nothing of it, not even where its run began, reaches the next
        try b.end_run();
        b.raised = 0;
        b.lowered = 0;
        b.setting = .{};
        try b.flush();
        // As do lists, quotations, formulas, and what an unclosed element hides
        b.hidden = null;
        b.lists = .{};
        b.marker = null;
        b.quotations = 0;
        b.formula = .{};
        b.language = "";
        // A heading the file left open ends with it
        b.heading_depth = 0;
        // A preformatted element a chapter leaves open ends with it, as the others do
        b.preformatted = 0;
        // And every element's style
        b.open_count = 0;
        b.open_past = 0;
        b.block_style = .{};
        assert(b.text.items.len == 0);
        assert(b.run_start == null);
    }

    /// The rules of the sheets the chapter's head names or holds, unless it's the chapter
    /// before's: as most of a book's are. One that isn't in the book, or is damaged, or
    /// past the room for them, is passed over.
    fn read_styles(b: *Builder, xhtml: []const u8) !void {
        assert(!b.in_body);
        assert(b.open_count == 0); // The chapter before's are all closed
        const at = b.scratch.mark();
        defer b.scratch.rewind(at);
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(b.dir);
        var named: styles_mod.Head = .{ .t = .{ .data = xhtml } };
        for (0..styles_mod.sheets_max) |_| switch (named.next() orelse break) {
            inline .file, .text => |said, kind| {
                hasher.update(@tagName(kind));
                hasher.update(said);
            },
        };
        if (b.styles.is_of(hasher.final())) return;
        var head: styles_mod.Head = .{ .t = .{ .data = xhtml } };
        for (0..styles_mod.sheets_max) |_| switch (head.next() orelse break) {
            .file => |href| {
                if (!b.styles.take_file()) continue;
                const path = resolve(b.scratch.allocator(), b.dir, href) catch continue;
                const entry = zip.find(b.files, path) orelse continue;
                const room = b.styles.room(@intCast(entry.size)) orelse continue;
                b.styles.add(zip.read(room, &entry) catch continue);
            },
            .text => |text| {
                const room = b.styles.room(@intCast(text.len)) orelse continue;
                b.styles.add(room.dupe(u8, text) catch continue);
            },
        };
        b.styles.settle();
    }

    /// Copies into the book what a chapter's markup leaves waiting for the next: a
    /// link not yet closed. The markup itself goes before the next chapter is read.
    fn keep_pending(b: *Builder) !void {
        assert(b.text.items.len == 0); // The chapter's text is all in paragraphs
        if (b.link) |*l| l.target = try b.alloc.dupe(u8, l.target);
        // Set again by the next chapter before it's read
        b.skipping = null;
    }

    /// Whether `tag` opens an SVG written into the body's text, whose markup is a picture.
    fn opens_svg(b: *const Builder, tag: *const xml.Tag) bool {
        if (!b.in_body or b.skipping != null) return false;
        // One that closes itself holds nothing to draw
        return !tag.self_closing and std.mem.eql(u8, tag.name, "svg");
    }

    fn open_tag(b: *Builder, tag: *const xml.Tag) !void {
        if (b.skipping != null) return;
        const is_body = std.mem.eql(u8, tag.name, "body");
        if (is_body) b.in_body = true;
        if (is_body or std.mem.eql(u8, tag.name, "html")) {
            if (xml.attribute(tag.attributes, "lang")) |language| b.language = language;
        }
        if (!b.in_body) return;
        if (eql_any(tag.name, &skipped_names) and !tag.self_closing) {
            b.skipping = tag.name;
            return;
        }
        if (xml.attribute(tag.attributes, "id")) |id| try b.note_anchor(id);
        // As if it were closed: what it hid or marked ends with it too
        if (b.closes_before(tag.name)) try b.close_tag(tag.name);
        const usual = tag_style(tag.name, b.heading_depth > 0);
        if (is_block(tag.name)) try b.start_block(tag.name);
        const said = b.said_of(tag, &usual);
        b.start_hidden(tag, said.hidden orelse false);
        const holds = !tag.self_closing and !eql_any(tag.name, &void_names);
        if (holds) try b.enter(tag, &said);
        if (!tag.self_closing) b.start_list(tag);
        if (b.formula.inside() or std.mem.eql(u8, tag.name, "math")) {
            try b.start_formula_part(tag);
        }
        if (std.mem.eql(u8, tag.name, "pre") and !tag.self_closing) {
            b.preformatted += 1;
        }
        // A tag that closes itself ("<i/>", "<a id='x'/>") holds no text to style or link
        if (!tag.self_closing) {
            if (eql_any(tag.name, &raised_names)) try b.nest_level(.raised, .in);
            if (eql_any(tag.name, &lowered_names)) try b.nest_level(.lowered, .in);
            if (std.mem.eql(u8, tag.name, "a")) b.start_link(tag);
            if (std.mem.eql(u8, tag.name, "q") and b.style().quoted) {
                try b.insert(.before, quotes.of(b.language, b.quotations).open);
                b.quotations += 1;
            }
        }
        if (eql_any(tag.name, &picture_names)) {
            const src = xml.attribute(tag.attributes, "src") orelse
                xml.attribute(tag.attributes, "href");
            if (src) |named| try b.add_picture(b.dir, named);
        }
        if (tag.self_closing or eql_any(tag.name, &void_names)) try b.end_hidden(tag.name);
        // A block starts with nothing pending, and a run never starts past the text
        if (is_block(tag.name)) assert(b.text.items.len == 0);
        if (b.run_start) |start| assert(start <= b.text_length());
    }

    fn close_tag(b: *Builder, name: []const u8) !void {
        if (b.skipping) |skipped| {
            if (std.mem.eql(u8, skipped, name)) b.skipping = null;
            return;
        }
        if (eql_any(name, &raised_names)) try b.nest_level(.raised, .out);
        if (eql_any(name, &lowered_names)) try b.nest_level(.lowered, .out);
        if (std.mem.eql(u8, name, "a")) try b.end_link();
        if (std.mem.eql(u8, name, "q") and b.quotations > 0 and b.style().quoted) {
            b.quotations -= 1;
            try b.insert_closing(quotes.of(b.language, b.quotations).close);
        }
        if (b.formula.inside()) try b.end_formula_part();
        if (is_block(name)) {
            try b.flush();
            b.end_list(name);
            if (std.mem.eql(u8, name, "pre") and b.preformatted > 0) b.preformatted -= 1;
            if (heading_style(name) != null and b.heading_depth > 0) b.heading_depth -= 1;
            assert(b.text.items.len == 0);
        }
        if (eql_any(name, &void_names)) return; // It closed as it opened
        try b.leave(name);
        try b.end_hidden(name);
    }

    /// Hides what `tag` holds when the book does, by its style, `unshown`, or `hides`, up
    /// to where it closes, or the block it's in does when it's left open.
    fn start_hidden(b: *Builder, tag: *const xml.Tag, unshown: bool) void {
        assert(b.in_body);
        if (b.hidden) |*hidden| {
            assert(hidden.open > 0);
            if (std.mem.eql(u8, hidden.name, tag.name)) hidden.open += 1;
            if (is_block(tag.name)) hidden.blocks += 1;
            return;
        }
        if (!unshown and !hides(tag)) return;
        b.hidden = .{ .name = tag.name, .open = 1, .blocks = 0, .start = b.text_length() };
        assert(b.hidden != null);
    }

    /// Shows the text again once the element that hid it closes, as `name` does, or the
    /// block it's in. A block's paragraphs have ended first, so nothing of the next is
    /// left out.
    fn end_hidden(b: *Builder, name: []const u8) !void {
        const hidden = if (b.hidden) |*open| open else return;
        assert(b.in_body);
        assert(hidden.open > 0);
        if (std.mem.eql(u8, hidden.name, name)) hidden.open -= 1;
        const closed = hidden.open == 0 or (is_block(name) and hidden.blocks == 0);
        if (is_block(name)) hidden.blocks -|= 1;
        if (!closed) return;
        try b.cuts.add(b.alloc, hidden.start, b.text_length());
        b.hidden = null;
    }

    /// Goes into the list `tag` opens, or marks the item it does. A hidden item isn't
    /// counted, having no place in the list (CSS Lists 3, 4.4), and leaves the marker of
    /// the one it's in for what's shown after it.
    fn start_list(b: *Builder, tag: *const xml.Tag) void {
        assert(!tag.self_closing);
        if (lists.is_list(tag.name)) return b.lists.open(tag);
        if (!std.mem.eql(u8, tag.name, "li")) return;
        assert(b.text.items.len == 0); // A block: the text before it has ended
        if (b.hidden != null) return;
        b.marker = null;
        const marker = b.lists.item(tag, b.style().marks) orelse return;
        b.marker = .{ .marker = marker, .depth = b.lists.depth };
    }

    /// Comes out of the list `name` closes, or of an item: one with no text marks none.
    fn end_list(b: *Builder, name: []const u8) void {
        assert(is_block(name));
        assert(b.text.items.len == 0);
        const depth = b.lists.depth; // Of the item `name` closes, or of the list's
        const list = lists.is_list(name);
        if (list) b.lists.close();
        if (!list and !std.mem.eql(u8, name, "li")) return;
        const waiting = b.marker orelse return;
        if (waiting.depth >= depth) b.marker = null;
    }

    /// Steps into a part of a formula, showing what its layout would (math.zig).
    fn start_formula_part(b: *Builder, tag: *const xml.Tag) !void {
        const opening = try b.formula.open(b.alloc, tag);
        try b.insert(.after, opening.after);
        try b.nest_level(opening.level, .in);
        for (opening.before) |sign| try b.insert(.before, sign);
        assert(b.formula.inside());
        if (tag.self_closing) try b.end_formula_part();
    }

    fn end_formula_part(b: *Builder) !void {
        assert(b.formula.inside());
        const closing = b.formula.close();
        for (closing.after) |sign| try b.insert_closing(sign);
        try b.nest_level(closing.level, .out);
    }

    /// Text going to level `to`, or coming back from it.
    fn nest_level(b: *Builder, to: book.Level, way: Way) !void {
        const depth = switch (to) {
            .base => return,
            .raised => &b.raised,
            .lowered => &b.lowered,
        };
        if (way == .out and depth.* == 0) return; // A stray closing tag
        if (way == .in) depth.* += 1 else depth.* -= 1;
        try b.settle_setting();
        assert(b.raised > 0 or b.lowered > 0 or b.level() == .base);
    }

    /// An element with an id, which links can point to: kept for the paragraph about to
    /// start, and noted as partway in when text has already started.
    fn note_anchor(b: *Builder, id: []const u8) !void {
        assert(b.in_body);
        const key = anchor_key(b.file, id);
        if (b.text.items.len > 0) try b.inner_anchors.put(b.alloc, key, {});
        try b.waiting_anchors.append(b.alloc, key);
        assert(b.waiting_anchors.items.len > 0);
    }

    /// A block begins a paragraph, a heading noted if it is one. A line break stays in
    /// its block's look: "<h2><img/><br/>Chapter I.</h2>" is still a heading
    /// after the picture.
    fn start_block(b: *Builder, name: []const u8) !void {
        assert(is_block(name));
        try b.flush();
        assert(b.text.items.len == 0);
        if (std.mem.eql(u8, name, "br")) return;
        if (heading_style(name) == null) return;
        // The book's top heading, a title, outside any other: it may start a page, from
        // what leads into it, its picture (made first) with it
        if (std.mem.eql(u8, name, "h1") and b.heading_depth == 0) {
            if (b.starts.top_heading()) |lead| b.made.at(lead).page_start = true;
        }
        b.heading_depth += 1;
    }

    const Way = enum { in, out };

    /// A link within the book (not to the web) starts here.
    fn start_link(b: *Builder, tag: *const xml.Tag) void {
        assert(std.mem.eql(u8, tag.name, "a"));
        const href = xml.attribute(tag.attributes, "href") orelse return;
        if (href.len == 0) return; // Nowhere to go, and `end_link` reads its first byte
        if (std.mem.indexOf(u8, href, "://") != null) return;
        b.link = .{
            .paragraph = b.made.count,
            .start = b.text_length(),
            .target = href,
        };
        assert(href.len > 0);
    }

    /// The link that started ends here, over the text since, its target resolved
    /// against this chapter: "#note1" or "notes.xhtml#note1".
    fn end_link(b: *Builder) !void {
        const link = b.link orelse return;
        b.link = null;
        // A paragraph ended inside it (a picture in it, a line break, "<p><a>x</p><p>y
        // </a>"): it covers the paragraph now being read from its start, all of whose
        // text came after the link opened ("<a><img/>1</a>" links its "1")
        assert(link.paragraph <= b.made.count);
        const start = if (link.paragraph == b.made.count) link.start else 0;
        const end = b.text_length();
        if (end <= start) return;
        const href = link.target;
        assert(href.len > 0);
        const target = target: {
            const at = b.scratch.mark();
            defer b.scratch.rewind(at);
            const scratch = b.scratch.allocator();
            const file = if (href[0] == '#') b.file else try resolve(scratch, b.dir, href);
            break :target anchor_key(file, fragment_of(href));
        };
        try b.links.append(b.alloc, .{
            .paragraph = b.made.count,
            .start = start,
            .end = end,
            .target = target,
        });
    }

    /// Ties each link to the paragraph its target landed in, among `paragraphs`, the
    /// book's, joined.
    fn resolve_links(b: *Builder, paragraphs: []book.Paragraph) !void {
        assert(paragraphs.len == b.made.count);
        var per_paragraph = std.AutoHashMapUnmanaged(u32, std.ArrayList(book.Link)).empty;
        for (b.links.items) |l| {
            // `end_link` keeps only links over some text
            assert(l.start < l.end);
            if (l.paragraph >= paragraphs.len) continue;
            const target = b.anchors.get(l.target) orelse continue;
            // Anchors are placed on paragraphs as they're added
            assert(target < paragraphs.len);
            const slot = try per_paragraph.getOrPut(b.alloc, l.paragraph);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.append(b.alloc, .{
                .start = l.start,
                .end = l.end,
                .target = target,
                .inside = b.inner_anchors.contains(l.target),
            });
        }
        var it = per_paragraph.iterator();
        while (it.next()) |kv| paragraphs[kv.key_ptr.*].links = kv.value_ptr.items;
    }
};

/// Contents from EPUB 3's nav document, or EPUB 2's NCX.
fn read_contents(
    alloc: std.mem.Allocator,
    files: []const zip.Entry,
    p: *const Package,
    anchors: *const Anchors,
) ![]book.Chapter {
    // Every paragraph added anchors its file, and a book has paragraphs
    assert(anchors.count() > 0);
    var out: std.ArrayList(book.Chapter) = .empty;
    for (p.items) |i| {
        if (std.mem.indexOf(u8, i.properties, "nav") == null) continue;
        const path = try resolve(alloc, p.dir, i.href);
        const nav = read_file(alloc, files, path) catch |err| {
            if (err == error.OutOfMemory) return err;
            break; // No contents to read there: the NCX's are tried
        };
        try read_contents_nav(alloc, &out, path, nav, anchors);
        if (out.items.len > 0) return out.items;
    }
    assert(out.items.len == 0);
    const ncx_id = p.toc_ncx orelse return out.items;
    const ncx_item = p.item(ncx_id) orelse return out.items;
    const path = try resolve(alloc, p.dir, ncx_item.href);
    const ncx = read_file(alloc, files, path) catch |err| {
        if (err == error.OutOfMemory) return err;
        return out.items; // A book without readable contents has none
    };
    try read_contents_ncx(alloc, &out, path, ncx, anchors);
    return out.items;
}

/// EPUB 3's contents: the links in the nav of type "toc", nested in lists.
fn read_contents_nav(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(book.Chapter),
    path: []const u8,
    nav: []const u8,
    anchors: *const Anchors,
) !void {
    assert(out.items.len == 0);
    const dir = std.fs.path.dirnamePosix(path) orelse "";
    assert(dir.len <= path.len);
    var t = xml.Tokenizer{ .data = nav };
    var in_toc = false;
    var depth: u8 = 0;
    while (t.next()) |tok| switch (tok) {
        .open => |o| {
            if (std.mem.eql(u8, o.name, "nav")) {
                const kind = xml.attribute(o.attributes, "type") orelse "";
                in_toc = std.mem.indexOf(u8, kind, "toc") != null;
            }
            if (!in_toc) continue;
            if (std.mem.eql(u8, o.name, "ol")) depth +|= 1;
            if (std.mem.eql(u8, o.name, "a")) {
                const href = xml.attribute(o.attributes, "href") orelse continue;
                const title = try text_of(alloc, &t, &o);
                const found = try anchor_for(alloc, dir, href, anchors);
                const paragraph = found orelse continue;
                try out.append(alloc, .{ .title = title, .para = paragraph, .depth = depth -| 1 });
            }
        },
        .close => |name| {
            if (std.mem.eql(u8, name, "ol")) depth -|= 1;
            if (std.mem.eql(u8, name, "nav")) in_toc = false;
        },
        .text => {},
    };
}

/// EPUB 2's contents: nested navPoints, each a title and where it goes.
fn read_contents_ncx(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(book.Chapter),
    path: []const u8,
    ncx: []const u8,
    anchors: *const Anchors,
) !void {
    assert(out.items.len == 0);
    const dir = std.fs.path.dirnamePosix(path) orelse "";
    assert(dir.len <= path.len);
    var t = xml.Tokenizer{ .data = ncx };
    var depth: u8 = 0;
    var title: []const u8 = "";
    while (t.next()) |tok| switch (tok) {
        .open => |o| {
            if (std.mem.eql(u8, o.name, "navPoint")) depth +|= 1;
            if (std.mem.eql(u8, o.name, "text")) title = try text_of(alloc, &t, &o);
            if (std.mem.eql(u8, o.name, "content")) {
                const src = xml.attribute(o.attributes, "src") orelse continue;
                const found = try anchor_for(alloc, dir, src, anchors);
                const paragraph = found orelse continue;
                try out.append(alloc, .{ .title = title, .para = paragraph, .depth = depth -| 1 });
            }
        },
        .close => |name| if (std.mem.eql(u8, name, "navPoint")) {
            depth -|= 1;
        },
        .text => {},
    };
}

/// The paragraph an href in the contents goes to: its "file#id", else its file's start.
fn anchor_for(
    alloc: std.mem.Allocator,
    dir: []const u8,
    href: []const u8,
    anchors: *const Anchors,
) !?u32 {
    assert(anchors.count() > 0);
    const file = try resolve(alloc, dir, href);
    if (fragment_of(href)) |id| {
        if (anchors.get(anchor_key(file, id))) |paragraph| return paragraph;
    }
    return anchors.get(anchor_key(file, null));
}

/// The element an href names after its '#', or null for none: a file's start.
fn fragment_of(href: []const u8) ?[]const u8 {
    const hash = std.mem.indexOfScalar(u8, href, '#') orelse return null;
    assert(hash < href.len);
    return href[hash + 1 ..];
}

/// The most pictures an SVG names that are read for it (its parts): past them, its
/// `<image>`s draw nothing. More than a drawing in a book holds.
const svg_parts_max = 64;
/// The most of an SVG's markup read for the pictures it names, and kept of one written
/// into a chapter: far past any drawing a book carries (the W3C's EPUB tests' largest
/// is under 10 KB), so the book's memory is kept for its text. A larger one is drawn
/// without its pictures, or, written into a chapter, not kept.
const svg_markup_bytes_max = 4 << 20;

/// An SVG written into a chapter's markup, open: where its opening tag starts, and how
/// many `svg` elements are open inside it, itself the first.
const InlineSvg = struct {
    start: u32,
    depth: u32 = 1,

    /// Whether `token` closes it.
    fn ends(svg: *InlineSvg, token: xml.Token) bool {
        assert(svg.depth > 0);
        switch (token) {
            .open => |tag| {
                if (!tag.self_closing and std.mem.eql(u8, tag.name, "svg")) svg.depth += 1;
            },
            .close => |name| if (std.mem.eql(u8, name, "svg")) {
                svg.depth -= 1;
            },
            .text => {},
        }
        return svg.depth == 0;
    }
};

/// The text of a chapter's `<style>` elements, a piece at a time, wherever in its markup
/// they are, as HTML has them, but in its SVGs, each of which keeps its own.
const StyleTexts = struct {
    t: xml.Tokenizer,
    svg: ?InlineSvg = null,
    in_style: bool = false,

    // Assertions: it reads the book's own markup, which may hold anything.
    fn next(texts: *StyleTexts) ?[]const u8 {
        // Bounded: each token moves on through the markup
        while (texts.t.next()) |token| {
            if (texts.svg) |*open| {
                if (open.ends(token)) texts.svg = null;
                continue;
            }
            switch (token) {
                .open => |tag| if (!tag.self_closing and !texts.in_style) {
                    const start = texts.t.token_start;
                    if (std.mem.eql(u8, tag.name, "svg")) texts.svg = .{ .start = start };
                    texts.in_style = std.mem.eql(u8, tag.name, "style");
                },
                .close => |name| if (std.mem.eql(u8, name, "style")) {
                    texts.in_style = false;
                },
                .text => |text| if (texts.in_style and text.len > 0) return text,
            }
        }
        return null;
    }
};

/// Whether `parts` has one named by `href`.
fn part_named(parts: []const book.Part, href: []const u8) bool {
    for (parts) |part| {
        if (std.mem.eql(u8, part.href, href)) return true;
    }
    return false;
}

/// An SVG's markup whole: its bytes as the book keeps them, or inflated into `scratch`;
/// null past `svg_markup_bytes_max`, or for one that won't inflate in the room there is.
fn svg_markup(scratch: std.mem.Allocator, image: *const book.Image) !?[]const u8 {
    assert(image.svg);
    const size = image.inflate_to orelse return image.data;
    if (size > svg_markup_bytes_max) return null;
    // No room for it, or damaged: drawn without its parts
    const out = scratch.alloc(u8, size) catch return null;
    inflate.exact(image.data, out) catch return null;
    assert(out.len == size);
    return out;
}

/// What starts a data URL (RFC 2397): its scheme, matched in any case as a URL's is.
const data_scheme = "data:";
/// What ends a data URL's media type when its data is base64 (RFC 2397, 3).
const base64_marker = ";base64";
/// The bits each base64 character holds (RFC 4648, 4).
const base64_bits = 6;
/// The most '=' a base64 text ends with (RFC 4648, 4).
const base64_padding_max = 2;
/// The characters of a whole base64 group (RFC 4648, 4).
const base64_group = 4;
/// The bytes a whole base64 group decodes to.
const base64_group_bytes = base64_group * base64_bits / @bitSizeOf(u8);

comptime {
    assert(std.base64.standard_alphabet_chars.len == 1 << base64_bits);
    assert(base64_group * base64_bits % @bitSizeOf(u8) == 0); // A group is whole bytes
    assert(base64_group_bytes == 3);
}

/// The picture a data URL holds (RFC 2397), its bytes decoded into `alloc`, which the
/// book keeps them in, `scratch` for what's worked out on the way. A data URL is no
/// publication resource of its own (EPUB 3.3, 3.7 Data URLs), so no manifest lists it.
/// Null, its bytes given back, for one that isn't a picture noface draws; whatever its size,
/// its bytes are fewer than the markup's that held them.
fn data_picture(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    url: []const u8,
) !?book.Image {
    assert(std.ascii.startsWithIgnoreCase(url, data_scheme));
    const bytes = try data_url_bytes(alloc, scratch, url) orelse return null;
    assert(bytes.len <= url.len);
    if (picture.of_bytes(bytes)) |image| return image;
    alloc.free(bytes); // The last made in `alloc`, so taken back whole
    return null;
}

/// A data URL's bytes, as the URL Standard's data: URL processor reads them: what
/// follows its first comma, percent-decoded, then decoded as base64 when what's
/// before the comma ends ";base64". Null for one without a comma, or whose base64 is
/// damaged.
fn data_url_bytes(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    url: []const u8,
) !?[]u8 {
    assert(std.ascii.startsWithIgnoreCase(url, data_scheme));
    const comma = std.mem.indexOfScalar(u8, url, ',') orelse return null;
    const head = std.mem.trimEnd(u8, url[data_scheme.len..comma], ascii_whitespace);
    const body = try unescape(scratch, url[comma + 1 ..]);
    assert(body.len < url.len);
    if (std.ascii.endsWithIgnoreCase(head, base64_marker)) return base64_bytes(alloc, body);
    return try alloc.dupe(u8, body);
}

/// `text` decoded as Infra's forgiving-base64, into `alloc`: its ASCII whitespace
/// passed over, and up to two '=' at its end. Null when a character isn't base64's,
/// one follows an '=', or the last group is one character, short of a byte.
fn base64_bytes(alloc: std.mem.Allocator, text: []const u8) !?[]u8 {
    const index_of = &std.base64.standard.Decoder.char_to_index;
    const byte_bits = @bitSizeOf(u8);
    // Whole bytes for each whole group, and one fewer at most for a last one cut short
    const out_max = text.len / base64_group * base64_group_bytes + base64_group_bytes - 1;
    const out = try alloc.alloc(u8, out_max);
    var bits: u32 = 0;
    var bits_held: u5 = 0;
    var written: u32 = 0;
    var characters: u32 = 0;
    var padding: u32 = 0;
    const damaged = for (text) |c| {
        if (std.mem.indexOfScalar(u8, ascii_whitespace, c) != null) continue;
        if (c == '=') {
            padding += 1;
            continue;
        }
        if (padding > 0) break true;
        const value = index_of[c];
        if (value >= std.base64.standard_alphabet_chars.len) break true;
        bits = (bits << base64_bits) | value;
        bits_held += base64_bits;
        characters += 1;
        if (bits_held >= byte_bits) {
            bits_held -= byte_bits;
            out[written] = @truncate(bits >> bits_held);
            written += 1;
            bits &= (@as(u32, 1) << bits_held) - 1;
        }
    } else characters % base64_group == 1 or padding > base64_padding_max or
        (padding > 0 and (characters + padding) % base64_group != 0);
    if (damaged) {
        alloc.free(out);
        return null;
    }
    assert(bits_held < byte_bits);
    assert(written <= out.len);
    return try alloc.realloc(out, written);
}

/// The picture the archive's file at `path` holds, as the book keeps it, its header
/// read in `scratch`: null for a file missing, or not a picture noface draws.
fn drawable(
    scratch: std.mem.Allocator,
    files: []const zip.Entry,
    path: []const u8,
) !?book.Image {
    assert(files.len <= std.math.maxInt(u16)); // An archive's count of files is 16 bits
    const entry = zip.find(files, path) orelse return null;
    // The book's own bytes, read only as far as their size: only a picture whose size
    // gfx/picture_header.zig reads can be drawn
    const image = try picture.image(scratch, &entry) orelse return null;
    assert(image.data.ptr == entry.data.ptr); // Never a copy
    return image;
}

/// What a spine item is read as: the first item of its manifest fallback chain noface
/// reads (EPUB 3.3 Reading Systems, 5.4 Manifest), an XHTML chapter, or a picture
/// standing as a page; its path in the archive.
const Content = struct {
    item: Package.Item,
    path: []const u8,
    /// Null for a chapter's markup, to read.
    picture: ?book.Image,
};

/// The content of the spine's `item`, its path made in `alloc`, a picture's header read
/// in `scratch`; null when noface reads nothing of its chain. XHTML is taken by its
/// media type, its file read later, so a chapter missing in the archive is passed as
/// it always was.
fn spine_content(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    files: []const zip.Entry,
    p: *const Package,
    item: Package.Item,
) !?Content {
    assert(p.items.len > 0);
    assert(p.spine.len > 0); // A spine's item
    var chain = p.chain(item);
    for (0..p.items.len) |_| {
        const candidate = chain.next() orelse break;
        const path = try resolve(alloc, p.dir, candidate.href);
        if (std.mem.indexOf(u8, candidate.media, "html") != null) {
            return .{ .item = candidate, .path = path, .picture = null };
        }
        const image = try drawable(scratch, files, path) orelse continue;
        assert(image.width > 0);
        return .{ .item = candidate, .path = path, .picture = image };
    }
    return null;
}

/// Reads a whole EPUB. What the book keeps is allocated from `alloc`, an arena that
/// lives as long as the book is open; the paragraphs point into it, and its pictures
/// into `data`, which must stay mapped as long. Each chapter's markup is read in
/// `scratch`, a bump region, and goes before the next is read: `scratch` is left as
/// it was found.
pub fn parse(alloc: std.mem.Allocator, scratch: *memory.Region, data: []const u8) !book.Book {
    assert(scratch.kind == .bump);
    const found_end = scratch.end;
    defer assert(scratch.end == found_end);
    var markup = memory.Budget{
        .name = "chapter",
        .region = scratch,
        .limit = scratch.bytes.len,
    };
    const start = markup.mark();
    defer markup.rewind(start);
    const files = try zip.entries(alloc, data);
    var p = try read_package(alloc, files);
    try p.list_paths(alloc);
    var b = Builder{
        .alloc = alloc,
        .scratch = &markup,
        .files = files,
        .package = &p,
        // Into the book's own memory when scratch hasn't the room, as a chapter is
        .styles = styles_mod.Styles.init(markup.allocator()) catch try .init(alloc),
    };
    const each_chapter = markup.mark(); // Past the styles' own
    for (p.spine, 0..) |id, index| {
        const item = p.item(id) orelse continue;
        markup.rewind(each_chapter);
        const content = try spine_content(alloc, markup.allocator(), files, &p, item) orelse
            continue;
        if (content.picture) |image| {
            b.section = @intCast(index + 1);
            b.starts.section(); // Its own page, as a chapter's file starts one
            try b.picture_chapter(content.path, image);
            continue;
        }
        const xhtml = read_chapter(alloc, &markup, files, content.path) catch |err| {
            // Out of memory this time: the book doesn't open, rather than open without a
            // chapter and every paragraph after it numbered differently from before
            if (err == error.OutOfMemory) return err;
            // A chapter missing or damaged in the archive is passed, the same on every
            // open, so the numbering holds
            continue;
        };
        b.section = @intCast(index + 1);
        b.starts.section(); // Each chapter's file starts a page
        // A chapter 0.2.0 couldn't find, or a fallback, as it read only the spine's own
        // XHTML: none of its paragraphs were in its numbering
        const fallen_back = !std.mem.eql(u8, content.item.id, item.id);
        b.skipped_by_0_2 = fallen_back or !try found_by_0_2(alloc, files, p.dir, item.href);
        try b.chapter(content.path, xhtml);
        try b.keep_pending();
    }
    if (b.made.count == 0) return error.EmptyBook;
    const paragraphs = try b.made.join(alloc);
    b.usual.settle(paragraphs);
    book.number_positions(paragraphs);
    try b.resolve_links(paragraphs);
    notes.mark_notes(paragraphs);
    const chapters = try read_contents(alloc, files, &p, &b.anchors);
    for (chapters) |c| assert(c.para < paragraphs.len);
    return .{
        .paragraphs = paragraphs,
        .chapters = chapters,
        .sections = @intCast(p.spine.len),
        .missing_refs = 0,
    };
}

const sample = @embedFile("testdata/sample.epub");

test "running out of memory anywhere fails the open, never drops a chapter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    // No room in scratch either: every chapter's markup is read into the book's memory
    scratch.end = @intCast(scratch.bytes.len - 16);
    defer scratch.end = 0;
    const whole = try parse(arena.allocator(), &scratch, sample);
    // Counted once: the allocations a whole open makes, each made to fail in turn
    var counting = std.testing.FailingAllocator.init(arena.allocator(), .{});
    _ = try parse(counting.allocator(), &scratch, sample);
    for (0..counting.allocations) |fail_at| {
        const fail: std.testing.FailingAllocator.Config = .{ .fail_index = fail_at };
        var failing = std.testing.FailingAllocator.init(arena.allocator(), fail);
        const got = parse(failing.allocator(), &scratch, sample) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try std.testing.expectEqual(whole.paragraphs.len, got.paragraphs.len);
    }
}

test "a small EPUB reads into paragraphs, styles, links and contents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const about = try info(alloc, sample, true);
    try std.testing.expectEqualStrings("A Test Book", about.title);
    try std.testing.expectEqualStrings("Ann Author", about.author);
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const b = try parse(alloc, &scratch, sample);
    try std.testing.expect(scratch.empty()); // Each chapter's markup gone
    try std.testing.expect(scratch.end_peak > 0); // Read there
    // With no room in `scratch`, the markup is read into the book's memory instead
    scratch.end = @intCast(scratch.bytes.len - 16);
    const again = try parse(alloc, &scratch, sample);
    try std.testing.expectEqual(scratch.bytes.len - 16, scratch.end);
    try std.testing.expectEqual(b.paragraphs.len, again.paragraphs.len);
    try std.testing.expectEqualStrings(b.paragraphs[1].text, again.paragraphs[1].text);
    scratch.end = 0;
    try std.testing.expectEqualStrings("Chapter One", b.paragraphs[0].text);
    try std.testing.expect(b.paragraphs[0].look.bold);
    try std.testing.expect(b.paragraphs[0].look.size == 4);
    const body = b.paragraphs[1];
    try std.testing.expectEqualStrings("Some bold and italic text, with a note.1", body.text);
    try std.testing.expectEqual(@as(usize, 2), body.runs.len);
    try std.testing.expectEqual(true, body.runs[0].bold);
    try std.testing.expectEqual(null, body.runs[0].italic);
    try std.testing.expectEqualStrings("bold", body.text[body.runs[0].start..body.runs[0].end]);
    try std.testing.expectEqual(true, body.runs[1].italic);
    try std.testing.expectEqual(@as(usize, 1), body.links.len);
    try std.testing.expectEqual(@as(usize, 2), b.chapters.len);
    try std.testing.expectEqualStrings("Two", b.chapters[1].title);
    try std.testing.expect(b.paragraphs[b.chapters[1].para].section == 2);
    const last = b.paragraphs[b.paragraphs.len - 1];
    try std.testing.expectEqualStrings("Caf\u{e9} \u{2014} done", last.text);
    try std.testing.expectEqual(@as(u32, 1), b.paragraphs[0].position.?);
    try std.testing.expect(b.paragraphs[1].position.? > b.paragraphs[0].position.?);
}

test "a chapter with many deflated pictures opens in the chapter scratch" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    // Pictures larger than the whole scratch, kept deflated: each one's head, inflated
    // for its size, takes what its header needs, not a share of the picture
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    const picture_size: u32 = @intCast(2 * test_scratch.region.bytes.len);
    const jpeg = try gpa.alloc(u8, picture_size);
    defer gpa.free(jpeg);
    @memset(jpeg, 0);
    @memcpy(jpeg[0..picture.test_jpeg.len], &picture.test_jpeg);
    const deflated = try picture.test_stored_blocks(gpa, jpeg);
    defer gpa.free(deflated);
    const pictures_count = 64;
    var files: [pictures_count]zip.Entry = undefined;
    var names: [pictures_count][16]u8 = undefined;
    var markup: std.ArrayList(u8) = .empty;
    defer markup.deinit(gpa);
    try markup.appendSlice(gpa, "<html><body>");
    for (&files, &names, 0..) |*entry, *name, index| {
        const named = try std.fmt.bufPrint(name, "p{d}.jpg", .{index});
        entry.* = .{ .name = named, .method = .deflate, .data = deflated, .size = picture_size };
        try markup.print(gpa, "<p><img src=\"{s}\"/></p>", .{named});
    }
    try markup.appendSlice(gpa, "</body></html>");
    const budget = &test_scratch.budget;
    const package = try test_package(arena.allocator(), &files);
    var b = Builder{
        .alloc = arena.allocator(),
        .scratch = budget,
        .files = &files,
        .package = &package,
        .styles = try .init(arena.allocator()),
    };
    try b.chapter("c.xhtml", markup.items);
    try b.flush();
    const paragraphs = try b.made.join(b.alloc);
    try std.testing.expectEqual(@as(usize, pictures_count), paragraphs.len);
    for (paragraphs) |p| {
        const image = p.image.?;
        try std.testing.expectEqual(@as(u32, 80), image.width);
        try std.testing.expectEqual(@as(?u32, picture_size), image.inflate_to);
    }
    // At most a picture's path and the least a size is read from, at once
    try std.testing.expect(test_scratch.region.end_peak < 1024);
}

test "a heading's text after a picture and a line break stays a heading" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // The picture there, stored, so it's added between the heading's tag and its text
    const jpeg = &picture.test_jpeg;
    const jpeg_entry = zip.Entry{
        .name = "x.jpg",
        .method = .store,
        .data = jpeg,
        .size = jpeg.len,
    };
    const files = [_]zip.Entry{jpeg_entry};
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    const package = try test_package(arena.allocator(), &files);
    var b = Builder{
        .alloc = arena.allocator(),
        .scratch = &test_scratch.budget,
        .files = &files,
        .package = &package,
        .styles = try .init(arena.allocator()),
    };
    try b.chapter(
        "c.xhtml",
        "<html><body><h2><img src=\"x.jpg\"/><br/><br/>Chapter I.</h2>" ++
            "<p>It is a truth.</p></body></html>",
    );
    try b.flush();
    const paragraphs = try b.made.join(b.alloc);
    try std.testing.expect(paragraphs[0].image != null); // The picture, first
    try std.testing.expectEqualStrings("Chapter I.", paragraphs[1].text);
    try std.testing.expect(paragraphs[1].look.size != book.normal_size); // Still a heading
    try std.testing.expectEqual(book.normal_size, paragraphs[2].look.size);
}

test "preformatted text keeps its lines and indents, set apart, and the text after it doesn't" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    var b = Builder{
        .alloc = arena.allocator(),
        .scratch = &test_scratch.budget,
        .files = &.{},
        .package = &test_no_package,
        .styles = try .init(arena.allocator()),
    };
    // Once its lines ran together into one justified paragraph, its indents lost
    try b.chapter("c.xhtml", "<html><body><pre>\nfn main() {\r\n  go();\n\tdone();\n}\n</pre>" ++
        "<p>After   it.</p></body></html>");
    try b.flush();
    const paragraphs = try b.made.join(b.alloc);
    const nbsp = "\u{00a0}";
    const indented = "fn main() {\n" ++ nbsp ++ nbsp ++ "go();\n" ++
        nbsp ++ nbsp ++ nbsp ++ nbsp ++ "done();\n}";
    try std.testing.expectEqualStrings(indented, paragraphs[0].text);
    const set_apart: book.Look = .{
        .size = book.normal_size - 1,
        .alignment = .left,
        .space_before = 4,
        .space_after = 4,
    };
    try std.testing.expectEqual(set_apart, paragraphs[0].look);
    try std.testing.expectEqualStrings("After it.", paragraphs[1].text);
    try std.testing.expectEqual(book.normal_size, paragraphs[1].look.size);
}

test "a chapter's file and an <h1> start a page; a title's next lines don't" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    var b = Builder{
        .alloc = arena.allocator(),
        .scratch = &test_scratch.budget,
        .files = &.{},
        .package = &test_no_package,
        .styles = try .init(arena.allocator()),
    };
    b.starts.section(); // As the spine's walk does for each chapter's file
    try b.chapter(
        "c.xhtml",
        "<html><body><p>About the book.</p><h1>THE TITLE</h1><h1>By</h1><h2>Part</h2>" ++
            "<p>It is a truth.</p></body></html>",
    );
    try b.flush();
    const paragraphs = try b.made.join(b.alloc);
    try std.testing.expectEqual(@as(usize, 5), paragraphs.len);
    try std.testing.expect(paragraphs[0].page_start); // The file's first
    try std.testing.expectEqualStrings("THE TITLE", paragraphs[1].text);
    try std.testing.expect(paragraphs[1].page_start); // The top heading
    try std.testing.expect(!paragraphs[2].page_start); // The same title, its next line
    try std.testing.expect(!paragraphs[3].page_start); // A lesser heading doesn't
    try std.testing.expect(!paragraphs[4].page_start);
}

/// The page starts of `xhtml`, read as one chapter's file, a paragraph each, into `out`.
fn test_page_starts(xhtml: []const u8, out: []bool) !u32 {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const jpeg = &picture.test_jpeg;
    const jpeg_entry = zip.Entry{
        .name = "x.jpg",
        .method = .store,
        .data = jpeg,
        .size = jpeg.len,
    };
    const files = [_]zip.Entry{jpeg_entry};
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    const package = try test_package(arena.allocator(), &files);
    var b = Builder{
        .alloc = arena.allocator(),
        .scratch = &test_scratch.budget,
        .files = &files,
        .package = &package,
        .styles = try .init(arena.allocator()),
    };
    b.starts.section(); // As the spine's walk does for each chapter's file
    try b.chapter("c.xhtml", xhtml);
    try b.flush();
    const paragraphs = try b.made.join(b.alloc);
    assert(paragraphs.len <= out.len);
    for (paragraphs, out[0..paragraphs.len]) |p, *starts| starts.* = p.page_start;
    return @intCast(paragraphs.len);
}

fn expect_page_starts(xhtml: []const u8, want: []const bool) !void {
    var got: [16]bool = undefined;
    const count = try test_page_starts(xhtml, &got);
    try std.testing.expectEqualSlices(bool, want, got[0..count]);
}

test "a title starts a page from what leads into it, after running text, in any script" {
    const T = true;
    const F = false;
    // A chapter's number at the file's start opens it, its title with it
    try expect_page_starts("<html><body><p>1</p><h1>Loomings</h1><p>Call me.</p>" ++
        "</body></html>", &.{ T, F, F });
    // A label of more than one word leads in all the same
    try expect_page_starts("<html><body><p>Chapter 1</p><h1>Loomings</h1>" ++
        "<p>Call me.</p></body></html>", &.{ T, F, F });
    // Chapters sharing a file: the next chapter's number and ornament go with its title
    const shared = "<html><body><h1>One</h1><p>It ended.</p><p>2</p>" ++
        "<p><img src=\"x.jpg\"/></p><h1>Two</h1><p>It began.</p></body></html>";
    try expect_page_starts(shared, &.{ T, F, T, F, F, F });
    // A title's picture, inside it, starts its page with it
    try expect_page_starts("<html><body><p>It ended.</p><h1><img src=\"x.jpg\"/><br/>Two</h1>" ++
        "</body></html>", &.{ T, T, F });
    // A title's lines in blocks inside its headings stay one title
    try expect_page_starts("<html><body><p>It ended.</p><h1><div>THE ROAD</div></h1>" ++
        "<h1><div>By</div></h1></body></html>", &.{ T, T, F });
    // Chinese and Japanese end their sentences with their own marks
    try expect_page_starts("<html><body><h1>第一章</h1><p>吾輩は猫である。</p><h1>第二章</h1>" ++
        "</body></html>", &.{ T, F, T });
}

test "a note reference ending in a space at a paragraph's end stays inside it" {
    const endings = [_][]const u8{
        "<a href=\"#fn1\">\n  1\n</a></p>",
        "<a href=\"#fn1\">1 </a></p>",
        "<a href=\"#fn1\">1 </a><br/>",
    };
    for (endings) |ending| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var test_scratch: TestScratch = undefined;
        try test_scratch.init();
        defer test_scratch.deinit();
        var b = Builder{
            .alloc = alloc,
            .scratch = &test_scratch.budget,
            .files = &.{},
            .package = &test_no_package,
            .styles = try .init(alloc),
        };
        const html = try std.fmt.allocPrint(alloc, "<html><body><p>Some text, with a note." ++
            "{s}<p id=\"fn1\">1 The note.</p></body></html>", .{ending});
        try b.chapter("c.xhtml", html);
        try b.flush();
        const paragraphs = try b.made.join(alloc);
        try b.resolve_links(paragraphs);
        notes.mark_notes(paragraphs);
        const body = paragraphs[0];
        try std.testing.expectEqual(@as(usize, 1), body.links.len);
        try std.testing.expect(body.links[0].end <= body.text.len);
        const mark = body.text[body.links[0].start..body.links[0].end];
        try std.testing.expectEqualStrings("1", std.mem.trim(u8, mark, " "));
        try std.testing.expect(paragraphs[paragraphs.len - 1].note);
    }
}

test "a series place that isn't a number in range counts as none" {
    const places = [_]struct { []const u8, f32 }{
        .{ "2", 2 },         .{ "1.5", 1.5 },    .{ "nan", 0 }, .{ "NaN", 0 },
        .{ "inf", 0 },       .{ "-inf", 0 },     .{ "-3", 0 },  .{ "word", 0 },
        .{ "99999", 99999 }, .{ "99999999", 0 }, .{ "", 0 },
    };
    for (places) |place| {
        var p = Package{ .dir = "", .items = &.{}, .spine = &.{} };
        const attributes = try std.fmt.allocPrint(
            std.testing.allocator,
            "name=\"calibre:series_index\" content=\"{s}\"",
            .{place[0]},
        );
        defer std.testing.allocator.free(attributes);
        const meta = xml.Tag{ .name = "meta", .attributes = attributes, .self_closing = true };
        try read_package_meta(std.testing.allocator, &p, &meta);
        try std.testing.expectEqual(place[1], p.series_index);
    }
    // A series' name, its entities decoded
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = Package{ .dir = "", .items = &.{}, .spine = &.{} };
    const named = "name=\"calibre:series\" content=\"Tales &amp; Lies\"";
    const meta = xml.Tag{ .name = "meta", .attributes = named, .self_closing = true };
    try read_package_meta(arena.allocator(), &p, &meta);
    try std.testing.expectEqualStrings("Tales & Lies", p.series_name);
}

test "bold left open ends with what it's in: a paragraph, or the chapter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    var b = Builder{
        .alloc = arena.allocator(),
        .scratch = &test_scratch.budget,
        .files = &.{},
        .package = &test_no_package,
        .styles = try .init(arena.allocator()),
    };
    try b.chapter("a.xhtml", "<html><body><p><b>x</p>Its <b>bold to the end</body></html>");
    try b.chapter("b.xhtml", "<html><body>Hello</body></html>");
    const paragraphs = try b.made.join(b.alloc);
    try std.testing.expectEqual(@as(usize, 3), paragraphs.len);
    try std.testing.expectEqual(@as(usize, 1), paragraphs[1].runs.len);
    try std.testing.expectEqual(true, paragraphs[1].runs[0].bold.?);
    try std.testing.expectEqual(@as(u32, 4), paragraphs[1].runs[0].start);
    try std.testing.expectEqual(@as(u32, 19), paragraphs[1].runs[0].end);
    try std.testing.expectEqualStrings("Hello", paragraphs[2].text);
    try std.testing.expectEqual(@as(usize, 0), paragraphs[2].runs.len);
}

test "an empty link goes nowhere, and doesn't stop the reader" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    var b = Builder{
        .alloc = arena.allocator(),
        .scratch = &test_scratch.budget,
        .files = &.{},
        .package = &test_no_package,
        .styles = try .init(arena.allocator()),
    };
    try b.chapter("c.xhtml", "<html><body><p><a href=\"\">here</a></p></body></html>");
    try std.testing.expectEqual(@as(usize, 0), b.links.items.len);
    try std.testing.expectEqualStrings("here", (try b.made.join(b.alloc))[0].text);
}

test "an id after a chapter's last paragraph, and an empty chapter, keep their own names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    var b = Builder{
        .alloc = arena.allocator(),
        .scratch = &test_scratch.budget,
        .files = &.{},
        .package = &test_no_package,
        .styles = try .init(arena.allocator()),
    };
    const chapters = [_][2][]const u8{
        .{ "c1.xhtml", "<html><body><p>One.</p><div id=\"late\"></div></body></html>" },
        .{ "empty.xhtml", "<html><body><div id=\"none\"></div></body></html>" },
        .{ "c2.xhtml", "<html><body><p id=\"late\">Two.</p><p>Three.</p></body></html>" },
    };
    for (chapters) |c| {
        try b.chapter(c[0], c[1]);
        try b.keep_pending();
    }
    // Each lands on the paragraph after it, in its own chapter's name
    try std.testing.expectEqual(@as(u32, 1), b.anchors.get(anchor_key("c1.xhtml", "late")).?);
    try std.testing.expectEqual(@as(u32, 1), b.anchors.get(anchor_key("empty.xhtml", null)).?);
    try std.testing.expectEqual(@as(u32, 1), b.anchors.get(anchor_key("empty.xhtml", "none")).?);
    try std.testing.expectEqual(@as(u32, 1), b.anchors.get(anchor_key("c2.xhtml", "late")).?);
    try std.testing.expectEqual(@as(u32, 0), b.anchors.get(anchor_key("c1.xhtml", null)).?);
    try std.testing.expectEqual(@as(u32, 1), b.anchors.get(anchor_key("c2.xhtml", null)).?);
}

test "every link lands on the paragraph its target names, the first of an id twice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    var b = Builder{
        .alloc = alloc,
        .scratch = &test_scratch.budget,
        .files = &.{},
        .package = &test_no_package,
        .styles = try .init(alloc),
    };
    const chapters = [_][2][]const u8{
        .{
            "text/c1.xhtml",
            "<html><body><p><a href=\"c2.xhtml#n\">across</a> " ++
                "<a href=\"#own\">here</a> <a href=\"c2.xhtml\">start</a></p>" ++
                "<p id=\"own\">Own.</p></body></html>",
        },
        .{
            "text/c2.xhtml",
            "<html><body><p>Two.</p><p id=\"n\">Note.</p><p id=\"n\">Again.</p></body></html>",
        },
    };
    for (chapters) |c| {
        try b.chapter(c[0], c[1]);
        try b.keep_pending();
    }
    const paragraphs = try b.made.join(alloc);
    try b.resolve_links(paragraphs);
    // Paragraphs: 0 the links, 1 "Own.", 2 "Two.", 3 the first "n", 4 the second
    const links = paragraphs[0].links;
    try std.testing.expectEqual(@as(usize, 3), links.len);
    var targets: [3]u32 = undefined;
    for (links, &targets) |l, *t| t.* = l.target;
    std.mem.sort(u32, &targets, {}, std.sort.asc(u32));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, &targets);
}

test "a '#' written as %23 in a link or a file's name is a name like any other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    var b = Builder{
        .alloc = alloc,
        .scratch = &test_scratch.budget,
        .files = &.{},
        .package = &test_no_package,
        .styles = try .init(alloc),
    };
    // Named as `parse` names it: decoded, a '#' in its name
    try b.chapter(
        "C#.xhtml",
        "<html><body><p><a href=\"C%23.xhtml#n\">one</a> <a href=\"%23n\">two</a> " ++
            "<a href=\"mailto:a@b.c?subject=Issue%231\">three</a></p>" ++
            "<p id=\"n\">Note.</p></body></html>",
    );
    try b.keep_pending();
    const paragraphs = try b.made.join(alloc);
    try b.resolve_links(paragraphs);
    try std.testing.expectEqual(@as(usize, 2), paragraphs.len);
    // "one" names the '#' file and its note: it lands there
    const links = paragraphs[0].links;
    try std.testing.expect(links.len >= 1);
    try std.testing.expectEqual(@as(u32, 1), links[0].target);
    // A file with '#' in its name is never another file's element
    try std.testing.expect(anchor_key("a#b", null) != anchor_key("a", "b"));
}

test "headings h1 to h6 each have a style, and other tags none" {
    const largest = Style.of(&.{}, &heading_style("h1").?);
    try std.testing.expectEqual(@as(u8, 4), largest.look(largest.rem).size);
    try std.testing.expectEqual(heading_style("h4").?, heading_style("h6").?);
    try std.testing.expect(heading_style("h7") == null);
    try std.testing.expect(heading_style("hr") == null);
    try std.testing.expect(is_block("h5"));
    try std.testing.expect(!is_block("b"));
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

test "metadata and labels are stripped and collapsed, a picture standing as its alt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "<dc:creator> \t\t Dave \n  Cramer \r\n </dc:creator>", "Dave Cramer" },
        .{ "<a href=\"x\">\n <img src=\"a.jpg\" alt=\"Q &amp; A\" title=\"T\"/>\n</a>", "Q & A" },
        .{ "<a href=\"x\">Abbey: <img src=\"a.jpg\" title=\"Image\"/></a>", "Abbey: Image" },
        .{ "<a href=\"x\"><img src=\"a.jpg\"/></a>", "" },
    };
    for (cases) |case| {
        var t = xml.Tokenizer{ .data = case[0] };
        const open = t.next().?.open;
        try std.testing.expectEqualStrings(case[1], try text_of(arena.allocator(), &t, &open));
    }
}

test "a package with an empty author or title still lists its chapters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const container =
        \\<container><rootfiles><rootfile full-path="OEBPS/c&amp;o.opf"/></rootfiles></container>
    ;
    const opf =
        \\<package><metadata><dc:title/><dc:creator/></metadata>
        \\<manifest>
        \\<item id="c1" href="Q&amp;A.xhtml" media-type="application/xhtml+xml"/>
        \\</manifest>
        \\<spine><itemref idref="c1"/></spine></package>
    ;
    const stored: zip.Method = .store;
    const container_entry: zip.Entry = .{
        .name = "META-INF/container.xml",
        .method = stored,
        .data = container,
        .size = container.len,
    };
    const opf_name = "OEBPS/c&o.opf";
    const opf_entry: zip.Entry = .{
        .name = opf_name,
        .method = stored,
        .data = opf,
        .size = opf.len,
    };
    const files = [_]zip.Entry{ container_entry, opf_entry };
    const p = try read_package(arena.allocator(), &files);
    try std.testing.expectEqual(@as(usize, 1), p.spine.len);
    try std.testing.expectEqualStrings("", p.author);
    try std.testing.expectEqualStrings("", p.title);
    const chapter = try resolve(arena.allocator(), p.dir, p.items[0].href);
    try std.testing.expectEqualStrings("OEBPS/Q&A.xhtml", chapter);
}

test "a tag that closes itself styles and links nothing; a link a block cuts covers what's after" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    var b = Builder{
        .alloc = arena.allocator(),
        .scratch = &test_scratch.budget,
        .files = &.{},
        .package = &test_no_package,
        .styles = try .init(arena.allocator()),
    };
    const markup = "<html><body><p>An <i class=\"icon\"/>icon and <a href=\"#n\"/>more.</p>" ++
        "<p>Long <a href=\"#n1\">x</p><p>other words</a> here.</p>" ++
        "<p><a href=\"#n2\">*<br/>1</a> A paragraph.</p></body></html>";
    try b.chapter("c.xhtml", markup);
    const paragraphs = try b.made.join(b.alloc);
    try std.testing.expectEqualStrings("An icon and more.", paragraphs[0].text);
    for (paragraphs[0].runs) |r| try std.testing.expect(!(r.italic orelse false));
    // Of the links cut by a new paragraph, what's in the paragraph after the cut
    try std.testing.expectEqual(@as(usize, 2), b.links.items.len);
    for (b.links.items) |l| {
        const text = paragraphs[l.paragraph].text[l.start..l.end];
        try std.testing.expect(std.mem.eql(u8, text, "other words") or std.mem.eql(u8, text, "1"));
    }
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

test "broken EPUBs are refused, never crash" {
    var prng = std.Random.DefaultPrng.init(0x65707562);
    const random = prng.random();
    var buf: [4096]u8 = undefined;
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    for (0..1500) |round| {
        const len = @min(sample.len, buf.len);
        @memcpy(buf[0..len], sample[0..len]);
        for (0..1 + round % 8) |_| buf[random.uintLessThan(usize, len)] = random.int(u8);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        _ = parse(arena.allocator(), &scratch, buf[0..len]) catch {};
        try std.testing.expect(scratch.empty());
        _ = info(arena.allocator(), buf[0..len], true) catch {};
    }
}

test "broken markup is read or refused, never crashes, in each of the book's readers" {
    // Straight to the readers, past the archive: a byte changed in a deflated file
    // almost always fails to inflate, so the markup readers would seldom see it broken
    const chapter = "<html><body><h2 id=\"c\">Ch<i>a</i>p</h2>" ++
        "<p>Some <b>bold <a href=\"#n\">1</a></b> text.<br/><img src=\"x.jpg\"/></p>" ++
        "<p id=\"n\">A note &amp; more.</p></body></html>";
    const opf = "<package><metadata><dc:title>T</dc:title><dc:creator>A</dc:creator>" ++
        "</metadata><manifest>" ++
        "<item id=\"c\" href=\"c.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "</manifest><spine toc=\"ncx\"><itemref idref=\"c\"/></spine></package>";
    const container = "<container><rootfiles><rootfile full-path=\"p.opf\"/>" ++
        "</rootfiles></container>";
    const nav = "<nav epub:type=\"toc\"><ol><li><a href=\"c.xhtml#c\">One</a></li></ol></nav>";
    const ncx = "<ncx><navMap><navPoint><navLabel><text>One</text></navLabel>" ++
        "<content src=\"c.xhtml#c\"/></navPoint></navMap></ncx>";
    const seeds = [_][]const u8{ chapter, opf, nav, ncx };
    var prng = std.Random.DefaultPrng.init(0x6d61726b);
    const random = prng.random();
    var buf: [512]u8 = undefined;
    for (0..2000) |round| {
        const seed = seeds[round % seeds.len];
        assert(seed.len <= buf.len);
        @memcpy(buf[0..seed.len], seed);
        const broken = buf[0..seed.len];
        for (0..1 + round % 6) |_| broken[random.uintLessThan(usize, broken.len)] = random.int(u8);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        // The chapter's markup, as the book is built
        var test_scratch: TestScratch = undefined;
        try test_scratch.init();
        defer test_scratch.deinit();
        var b = Builder{
            .alloc = alloc,
            .scratch = &test_scratch.budget,
            .files = &.{},
            .package = &test_no_package,
            .styles = try .init(alloc),
        };
        b.chapter("c.xhtml", broken) catch {}; // Ignored: refused is as good as read
        // The package, from a container that points at it
        const stored: zip.Method = .store;
        const package_size: u32 = @intCast(broken.len);
        const files = [_]zip.Entry{
            .{
                .name = "META-INF/container.xml",
                .method = stored,
                .data = container,
                .size = container.len,
            },
            .{ .name = "p.opf", .method = stored, .data = broken, .size = package_size },
        };
        _ = read_package(alloc, &files) catch {}; // Ignored: refused is as good as read
        // The contents, either kind, against an anchor there is
        var anchors: Anchors = .empty;
        try anchors.put(alloc, anchor_key("c.xhtml", "c"), 0);
        var out: std.ArrayList(book.Chapter) = .empty;
        read_contents_nav(alloc, &out, "nav.xhtml", broken, &anchors) catch {}; // Ignored: as above
        out.clearRetainingCapacity();
        read_contents_ncx(alloc, &out, "toc.ncx", broken, &anchors) catch {}; // Ignored: as above
    }
}

test "a book of many paragraphs leaves no outgrown list behind in its memory" {
    var region = try memory.Region.reserve("test", .bump, 64 << 20);
    defer region.release();
    var budget = memory.Budget{ .name = "test", .region = &region, .limit = region.bytes.len };
    const alloc = budget.allocator();
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(std.testing.allocator);
    try html.appendSlice(std.testing.allocator, "<html><body>");
    // Several shelves' worth, each paragraph with ids as Kobo's books have them
    const count = 8 * Shelves.first_shelf;
    for (0..count) |i| {
        const paragraph = "<p id=\"p{d}\"><span id=\"k.{d}.1\">Some text.</span></p>";
        try html.print(std.testing.allocator, paragraph, .{ i, i });
    }
    try html.appendSlice(std.testing.allocator, "</body></html>");
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    var b = Builder{
        .alloc = alloc,
        .scratch = &test_scratch.budget,
        .files = &.{},
        .package = &test_no_package,
        .styles = try .init(alloc),
    };
    try b.chapter("c.xhtml", html.items);
    try b.keep_pending();
    const paragraphs = try b.made.join(alloc);
    try std.testing.expectEqual(@as(usize, count), paragraphs.len);
    // A list grown in place of shelves strands two or three times itself; the shelves
    // strand nothing, and what's left over is the maps' and small lists' growth
    const list_bytes = paragraphs.len * @sizeOf(book.Paragraph);
    try std.testing.expect(budget.stranded < list_bytes);
}

test "a spine item read by its manifest fallbacks, a picture in the spine a page" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const opf = "<package><manifest>" ++
        "<item id=\"j\" href=\"moby.json\" media-type=\"application/json\" fallback=\"c\"/>" ++
        "<item id=\"c\" href=\"c.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "<item id=\"p\" href=\"page.jpg\" media-type=\"image/jpeg\" fallback=\"c\"/>" ++
        "<item id=\"l1\" href=\"a.bin\" media-type=\"x/y\" fallback=\"l2\"/>" ++
        "<item id=\"l2\" href=\"b.bin\" media-type=\"x/y\" fallback=\"l1\"/>" ++
        "<item id=\"x\" href=\"x.jpg\" media-type=\"image/jpeg\"/>" ++
        "<item id=\"f\" href=\"star.psd\" media-type=\"image/psd\" fallback=\"x\"/>" ++
        "</manifest><spine><itemref idref=\"j\"/><itemref idref=\"p\"/>" ++
        "<itemref idref=\"l1\"/></spine></package>";
    const chapter = "<html><body><p>Fallen back to.</p><img src=\"x.jpg\"/>" ++
        "<img src=\"star.psd\"/><img src=\"unlisted.jpg\"/></body></html>";
    const jpeg = &picture.test_jpeg;
    const data = try test_epub(alloc, opf, &.{
        .{ "moby.json", "{}" },  .{ "c.xhtml", chapter },   .{ "page.jpg", jpeg },
        .{ "a.bin", "a" },       .{ "b.bin", "b" },         .{ "x.jpg", jpeg },
        .{ "star.psd", "8BPS" }, .{ "unlisted.jpg", jpeg },
    });
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const b = try parse(alloc, &scratch, data);
    // The JSON's fallback, its two pictures (the PSD by its own fallback), not the
    // one the manifest doesn't list; the spine's picture its page; the loop passed
    try std.testing.expectEqual(@as(usize, 4), b.paragraphs.len);
    try std.testing.expectEqualStrings("Fallen back to.", b.paragraphs[0].text);
    try std.testing.expect(b.paragraphs[0].skipped_by_0_2); // 0.2.0 read no JSON's
    try std.testing.expect(b.paragraphs[1].image != null);
    try std.testing.expect(b.paragraphs[2].image != null);
    const page = b.paragraphs[3];
    try std.testing.expect(page.image != null);
    try std.testing.expect(page.page_start);
    try std.testing.expectEqual(@as(u32, 2), page.section);
}

test "a data URL's picture is drawn, base64 or percent-encoded, and anything else isn't" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const jpeg = &picture.test_jpeg;
    var encoded: [std.base64.standard.Encoder.calcSize(jpeg.len)]u8 = undefined;
    const base64 = std.base64.standard.Encoder.encode(&encoded, jpeg);
    var percent: std.ArrayList(u8) = .empty;
    for (jpeg) |byte| try percent.print(alloc, "%{X:0>2}", .{byte});
    // Whitespace in base64 passed over, as forgiving-base64 has it
    const spaced = try std.fmt.allocPrint(alloc, "{s}\n  {s}", .{ base64[0..8], base64[8..] });
    const urls = [_][]const u8{
        try std.fmt.allocPrint(alloc, "data:image/jpeg;base64,{s}", .{base64}),
        try std.fmt.allocPrint(alloc, "DATA:image/jpeg;BASE64,{s}", .{spaced}),
        try std.fmt.allocPrint(alloc, "data:image/jpeg,{s}", .{percent.items}),
    };
    for (urls) |url| {
        const image = (try data_picture(alloc, alloc, url)).?;
        try std.testing.expectEqualSlices(u8, jpeg, image.data);
        try std.testing.expectEqual(@as(u32, 80), image.width);
    }
    const refused = [_][]const u8{
        "data:image/jpeg;base64", // No comma
        "data:image/jpeg;base64,/9j@", // Not base64
        "data:image/jpeg;base64,/9j/4=A", // Data after its padding
        "data:image/jpeg;base64,/9j/4", // A group of one
        "data:image/gif;base64,R0lGODlh", // No picture noface draws
    };
    for (refused) |url| try std.testing.expect(try data_picture(alloc, alloc, url) == null);
    // An SVG's, its size its root's
    const svg = (try data_picture(alloc, alloc, "data:image/svg+xml,%3Csvg%20width='40'" ++
        "%20height='30'%3E%3C/svg%3E")).?;
    try std.testing.expectEqual(@as(u32, 40), svg.width);
    try std.testing.expectEqual(@as(u32, 30), svg.height);
    // In a chapter, where the manifest lists nothing
    var test_scratch: TestScratch = undefined;
    try test_scratch.init();
    defer test_scratch.deinit();
    var b = Builder{
        .alloc = alloc,
        .scratch = &test_scratch.budget,
        .files = &.{},
        .package = &test_no_package,
        .styles = try .init(alloc),
    };
    const html = try std.fmt.allocPrint(alloc, "<html><body><p>See:</p><img src=\"{s}\"/>" ++
        "</body></html>", .{urls[0]});
    try b.chapter("c.xhtml", html);
    const paragraphs = try b.made.join(alloc);
    try std.testing.expectEqual(@as(usize, 2), paragraphs.len);
    try std.testing.expect(paragraphs[1].skipped_by_0_2);
    try std.testing.expectEqualSlices(u8, jpeg, paragraphs[1].image.?.data);
}

test "a fallback chain ends at an item met again, or one not listed" {
    const items = [_]Package.Item{
        .{ .id = "a", .href = "a", .media = "", .properties = "", .fallback = "b" },
        .{ .id = "b", .href = "b", .media = "", .properties = "", .fallback = "c" },
        .{ .id = "c", .href = "c", .media = "", .properties = "", .fallback = "a" },
        .{ .id = "d", .href = "d", .media = "", .properties = "", .fallback = "d" },
        .{ .id = "e", .href = "e", .media = "", .properties = "", .fallback = "none" },
    };
    const p = Package{ .dir = "", .items = @constCast(&items), .spine = &.{} };
    const starts = [_]struct { u32, []const u8 }{
        .{ 0, "abc" }, .{ 1, "bca" }, .{ 3, "d" }, .{ 4, "e" },
    };
    for (starts) |start| {
        var chain = p.chain(items[start[0]]);
        var walked: [items.len]u8 = undefined;
        var count: u32 = 0;
        while (chain.next()) |i| : (count += 1) walked[count] = i.id[0];
        try std.testing.expectEqualStrings(start[1], walked[0..count]);
    }
}

test "an SVG is a picture: in the spine, named by img, or written into a chapter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const opf = "<package><manifest>" ++
        "<item id=\"s\" href=\"art/page.svg\" media-type=\"image/svg+xml\"/>" ++
        "<item id=\"c\" href=\"c.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "<item id=\"i\" href=\"art/icon.svg\" media-type=\"image/svg+xml\"/>" ++
        "<item id=\"j\" href=\"art/p.jpg\" media-type=\"image/jpeg\"/>" ++
        "</manifest><spine><itemref idref=\"s\"/><itemref idref=\"c\"/></spine></package>";
    // Its picture named from its own folder, twice, and one the book hasn't
    const page = "<svg width='600' height='800'><image xlink:href='p.jpg'/>" ++
        "<image href='p.jpg'/><image href='gone.jpg'/></svg>";
    const chapter = "<html><body><p>Before <img src=\"art/icon.svg\"/> after.</p>" ++
        "<svg viewBox='0 0 40 20'><svg><rect/></svg><image href='art/p.jpg'/></svg>" ++
        "<p>Last.</p></body></html>";
    const jpeg = &picture.test_jpeg;
    const data = try test_epub(alloc, opf, &.{
        .{ "art/page.svg", page },
        .{ "c.xhtml", chapter },
        .{ "art/icon.svg", "<svg width='16' height='16'/>" },
        .{ "art/p.jpg", jpeg },
    });
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const b = try parse(alloc, &scratch, data);
    const p = b.paragraphs;
    try std.testing.expectEqual(@as(usize, 6), p.len);
    // The spine's SVG a page, its parts each named once as written, found from its folder
    const spine = p[0].image.?;
    try std.testing.expect(spine.svg);
    try std.testing.expectEqual(@as(u32, 800), spine.height);
    try std.testing.expectEqual(@as(usize, 1), spine.parts.len);
    try std.testing.expectEqualStrings("p.jpg", spine.parts[0].href);
    try std.testing.expectEqual(@as(u32, 80), spine.parts[0].image.width);
    try std.testing.expectEqualStrings("Before", p[1].text);
    try std.testing.expect(p[2].image.?.svg); // The img's
    try std.testing.expect(p[2].skipped_by_0_2); // 0.2.0 drew no SVG
    try std.testing.expectEqualStrings("after.", p[3].text);
    // Written into the chapter: its markup whole, a copy, the nested svg inside it
    const written = p[4].image.?;
    try std.testing.expect(written.svg);
    try std.testing.expect(std.mem.startsWith(u8, written.data, "<svg viewBox"));
    try std.testing.expect(std.mem.endsWith(u8, written.data, "'art/p.jpg'/></svg>"));
    try std.testing.expectEqual(@as(u32, 40), written.width);
    try std.testing.expectEqual(@as(usize, 1), written.parts.len);
    try std.testing.expectEqualStrings("Last.", p[5].text);
}

test "a chapter's styles reach the SVGs written into it, one copy for all, and no file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const opf = "<package><manifest>" ++
        "<item id=\"c\" href=\"c.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "<item id=\"d\" href=\"d.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "<item id=\"i\" href=\"i.svg\" media-type=\"image/svg+xml\"/>" ++
        "</manifest><spine><itemref idref=\"c\"/><itemref idref=\"d\"/></spine></package>";
    const svg = "<svg width='9' height='9'><style>.own{}</style></svg>";
    const chapter = "<html><head><style>.a{fill:red}</style><style/></head><body>" ++ svg ++
        svg ++ "<img src='i.svg'/><style><![CDATA[.b{}]]></style></body></html>";
    const data = try test_epub(alloc, opf, &.{
        .{ "c.xhtml", chapter },
        .{ "d.xhtml", "<html><body>" ++ svg ++ "</body></html>" },
        .{ "i.svg", svg },
    });
    var scratch = try memory.Region.reserve("scratch", .bump, memory.unit_bytes);
    defer scratch.release();
    const p = (try parse(alloc, &scratch, data)).paragraphs;
    try std.testing.expectEqual(@as(usize, 4), p.len);
    const styles = p[0].image.?.styles;
    try std.testing.expectEqualStrings(".a{fill:red}.b{}", styles); // Not the SVGs' own
    try std.testing.expectEqual(styles.ptr, p[1].image.?.styles.ptr); // Kept once
    try std.testing.expectEqualStrings("", p[2].image.?.styles); // A file of its own
    try std.testing.expectEqualStrings("", p[3].image.?.styles); // Another chapter's
}

/// An EPUB of `parts`, each a file's path and contents, stored, with a container
/// naming the package `opf` at the archive's root.
fn test_epub(
    alloc: std.mem.Allocator,
    opf: []const u8,
    parts: []const [2][]const u8,
) ![]const u8 {
    const container = "<container><rootfiles><rootfile full-path=\"p.opf\"/>" ++
        "</rootfiles></container>";
    assert(opf.len > 0);
    assert(parts.len < std.math.maxInt(u16) - 2); // An archive's count of files is 16 bits
    var archive: zip_write.Archive = .{};
    const head = [_][2][]const u8{ .{ "META-INF/container.xml", container }, .{ "p.opf", opf } };
    for ([_][]const [2][]const u8{ &head, parts }) |list| for (list) |part| {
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
    return archive.finish(alloc);
}

/// A package listing each of `files` as an item at its name, for a test's Builder.
fn test_package(alloc: std.mem.Allocator, files: []const zip.Entry) !Package {
    const items = try alloc.alloc(Package.Item, files.len);
    for (files, items) |f, *i| {
        i.* = .{ .id = f.name, .href = f.name, .media = "", .properties = "", .fallback = "" };
    }
    var p = Package{ .dir = "", .items = items, .spine = &.{} };
    try p.list_paths(alloc);
    assert(p.items.len == files.len);
    assert(p.by_path.count() <= files.len);
    return p;
}

/// A package listing nothing, for a test's Builder of a chapter without pictures.
const test_no_package = Package{ .dir = "", .items = &.{}, .spine = &.{} };

/// A chapter's scratch for a test's Builder, as `parse` gives it one.
const TestScratch = struct {
    region: memory.Region,
    budget: memory.Budget,

    fn init(t: *TestScratch) !void {
        t.region = try .reserve("test scratch", .bump, 1 << 20);
        t.budget = .{ .name = "test scratch", .region = &t.region, .limit = t.region.bytes.len };
    }

    fn deinit(t: *TestScratch) void {
        assert(t.budget.live == 0); // Every path given back
        t.region.release();
    }
};

/// A builder and what it's made with, for the tests of what one chapter makes.
const TestChapter = struct {
    arena: std.heap.ArenaAllocator,
    scratch: TestScratch,
    builder: Builder,

    // Assertions: it only makes what it holds
    fn init(t: *TestChapter) !void {
        t.arena = .init(std.testing.allocator);
        try t.scratch.init();
        t.builder = .{
            .alloc = t.arena.allocator(),
            .scratch = &t.scratch.budget,
            .files = &.{},
            .package = &test_no_package,
            .styles = try .init(t.arena.allocator()),
        };
    }

    fn deinit(t: *TestChapter) void {
        t.scratch.deinit();
        t.arena.deinit();
    }

    /// The paragraphs `markup`, a chapter's, makes, numbered.
    fn read(t: *TestChapter, markup: []const u8) ![]book.Paragraph {
        try t.builder.chapter("c.xhtml", markup);
        const paragraphs = try t.builder.made.join(t.builder.alloc);
        if (paragraphs.len > 0) book.number_positions(paragraphs);
        return paragraphs;
    }

    /// `p` as it's shown: its inserts in its text, raised parts after "^" and lowered
    /// after "_", each run of them.
    fn shown(t: *TestChapter, p: *const book.Paragraph) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const alloc = t.builder.alloc;
        var next: u32 = 0;
        for (0..p.text.len + 1) |at| {
            while (next < p.inserts.len and p.inserts[next].at == at) : (next += 1) {
                try out.appendSlice(alloc, p.inserts[next].text);
            }
            for (p.runs) |run| {
                if (run.start == at and run.level != .base) {
                    try out.append(alloc, if (run.level == .raised) '^' else '_');
                }
            }
            if (at < p.text.len) try out.append(alloc, p.text[at]);
        }
        try std.testing.expectEqual(p.inserts.len, next); // In order, each beside text
        return out.items;
    }
};

test "a list's items are marked by its kind, its start, and their own numbers" {
    var t: TestChapter = undefined;
    try t.init();
    defer t.deinit();
    const paragraphs = try t.read("<html><body><p>Before</p><ol start=\"9\" type=\"a\">" ++
        "<li><p>i</p><p>still i</p></li><li value=\"27\">aa</li>" ++
        "<li hidden=\"\">not counted</li><li>ab<ul><li>in</li></ul></li></ol>" ++
        "<ol style=\"list-style: inside lower-greek\"><li>alpha</li></ol>" ++
        "<ul style=\"list-style-type:none\"><li>bare</li></ul>" ++
        "<ol reversed=\"\"><li>uncounted</li></ol>" ++
        "<ol reversed=\"\" start=\"2\"><li>two</li><li>one</li></ol><p>After</p></body></html>");
    const want = [_]struct { []const u8, u8, ?list_marker.Style, i32 }{
        .{ "Before", 0, null, 0 },      .{ "i", 1, .lower_alpha, 9 },
        .{ "still i", 1, null, 0 },     .{ "aa", 1, .lower_alpha, 27 },
        .{ "not counted", 1, null, 0 }, .{ "ab", 1, .lower_alpha, 28 },
        .{ "in", 2, .bullet, 1 },       .{ "alpha", 1, .lower_greek, 1 },
        .{ "bare", 1, null, 0 },        .{ "uncounted", 1, null, 0 },
        .{ "two", 1, .decimal, 2 },     .{ "one", 1, .decimal, 1 },
        .{ "After", 0, null, 0 },
    };
    try std.testing.expectEqual(want.len, paragraphs.len);
    for (want, paragraphs) |expected, p| {
        const text, const depth, const style, const number = expected;
        try std.testing.expectEqualStrings(text, p.text); // The marker is no part of it
        try std.testing.expectEqual(depth, p.list_depth);
        const marker: ?list_marker.Marker =
            if (style) |s| .{ .style = s, .number = number } else null;
        try std.testing.expectEqual(marker, p.marker);
    }
}

test "quotations are marked beside their text, by the chapter's language, inside each other" {
    var t: TestChapter = undefined;
    try t.init();
    defer t.deinit();
    const paragraphs = try t.read("<html lang=\"en\"><body><p>They said <q> yes, <q>no</q> " ++
        "</q>, and<q> </q> left.</p></body></html>");
    try std.testing.expectEqualStrings("They said yes, no , and left.", paragraphs[0].text);
    try std.testing.expectEqualStrings(
        "They said \u{201c}yes, \u{2018}no\u{2019}\u{201d} , and left.",
        try t.shown(&paragraphs[0]),
    );
}

test "a formula is a line of text: powers raised, fractions and fences with their signs" {
    const cases = [_]struct { []const u8, []const u8 }{
        // The W3C's cnt-mathml-support
        .{ "<mrow> <mi>x</mi> <mo>=</mo> <msup> <mfenced> <mrow> <mi>a</mi> <mo>+</mo> " ++
            "<mi>b</mi> </mrow> </mfenced> <mn>2</mn> </msup> </mrow>", "x = (a + b)^2" },
        .{ "<msubsup> <mi>x</mi> <mi>i</mi> <mn>2</mn> </msubsup>", "x_i^2" },
        .{ "<mfrac> <mrow><mi>a</mi><mo>+</mo><mi>b</mi></mrow> <mn>2</mn> </mfrac>", "(a+b)/2" },
        .{ "<msqrt> <mi>x</mi> </msqrt> <mo> = </mo> <mn>3</mn>", "\u{221a}(x) = 3" },
        .{ "<mo>-</mo> <mi>x</mi>", "-x" }, // A sign, not a difference
        .{ "<mi>sin</mi> <mi>x</mi> <mi>y</mi>", "sin xy" },
        .{ "<msup> <mi>H</mi> <mo>+</mo> </msup>", "H^+" },
        .{ "<mfenced open=\"[\" close=\"&gt;\" separators=\";\"><mi>a</mi><mi>b</mi>" ++
            "<mi>c</mi></mfenced>", "[a;b;c>" },
        .{ "<mfenced></mfenced><mi>x</mi><mtext> if it is </mtext><mi>y</mi>", "x if it is y" },
        .{ "<semantics><mi>x</mi><annotation>\\TeX x</annotation></semantics>", "x" },
        .{ "<mfrac><semantics><mi>a</mi><annotation>a b</annotation></semantics>" ++
            "<mi>b</mi></mfrac>", "(a)/b" },
        .{ "<mi>x</mi> <mtext> if </mtext> <mi>y</mi>", "x if y" },
        .{ "<mtable><mtr><mtd><mn>1</mn></mtd> <mtd><mn>0</mn></mtd></mtr></mtable>", "1 0" },
    };
    for (cases) |case| {
        var t: TestChapter = undefined;
        try t.init();
        defer t.deinit();
        const markup = try std.mem.concat(t.builder.alloc, u8, &.{
            "<html><body><p>Let <math>\n",                 case[0],
            "\n</math> be.</p><p>After</p></body></html>",
        });
        const paragraphs = try t.read(markup);
        try std.testing.expectEqual(@as(usize, 2), paragraphs.len);
        const want = try std.mem.concat(t.builder.alloc, u8, &.{ "Let ", case[1], " be." });
        try std.testing.expectEqualStrings(want, try t.shown(&paragraphs[0]));
        try std.testing.expectEqualStrings("After", try t.shown(&paragraphs[1]));
    }
}

test "hidden text is out of what's shown, and every place after it where it was" {
    var t: TestChapter = undefined;
    try t.init();
    defer t.deinit();
    const paragraphs = try t.read("<html><body><h1>One</h1><p>Seen <b><i hidden=\"\">not</i> " ++
        "bold</b> H<sub>2</sub>O.</p><nav hidden=\"\"><p>Landmark</p><p>Two</p></nav>" ++
        "<div style=\"color:red; display: none\">Gone<div>too</div>and this</div>" ++
        "<p><span style=\"display:none\">All</span> </p><p>End<br hidden=\"\"/>line</p>" ++
        "</body></html>");
    // "Seen not bold H2O." once, its places counted so still
    try std.testing.expectEqualStrings("Seen bold H2O.", paragraphs[1].text);
    try std.testing.expectEqualStrings("Seen bold H_2O.", try t.shown(&paragraphs[1]));
    // "bold" is found where a book that showed it all had it
    const bold_at: u32 = "Seen not ".len;
    try std.testing.expectEqual(@as(u32, "Seen ".len), paragraphs[1].byte_at(bold_at));
    try std.testing.expectEqual(bold_at, paragraphs[1].characters_before("Seen ".len));
    const bold = paragraphs[1].runs[0];
    try std.testing.expectEqualStrings("bold", paragraphs[1].text[bold.start..bold.end]);
    const want = [_]struct { []const u8, bool }{
        .{ "Landmark", true }, .{ "Two", true }, .{ "Gone", true }, .{ "too", true },
        .{ "and this", true }, .{ "All", true }, .{ "End", false }, .{ "line", false },
    };
    try std.testing.expectEqual(want.len, paragraphs.len - 2);
    var position = 1 + "One".len + 1 + "Seen not bold H2O.".len + 1;
    for (want, paragraphs[2..]) |expected, p| {
        try std.testing.expectEqualStrings(expected[0], p.text);
        try std.testing.expectEqual(expected[1], !p.flows());
        try std.testing.expectEqual(@as(?u32, @intCast(position)), p.position);
        position += p.text.len + 1;
    }
}

test "what's hidden takes no space, mark or number with it, and no more than its block" {
    var t: TestChapter = undefined;
    try t.init();
    defer t.deinit();
    const paragraphs = try t.read("<html><body><p>one<span hidden=\"\"> gone </span> two</p>" ++
        "<p><q><b hidden=\"\">12</b>Hello</q> <q><i hidden=\"\"><q>x</q></i></q>there</p>" ++
        "<p>A <span hidden=\"\">x</p><p>Next <span>one</span></p>" ++
        "<ol><li><p hidden=\"\"><q>h</q></p><p>shown</p></li><li>two</li>" ++
        "<li><ul hidden=\"\"><li>a<br></br>b</li></ul>three</li></ol></body></html>");
    const want = [_][]const u8{
        "one two",           "\u{201c}Hello\u{201d} there",
        "A",                 "Next one",
        "\u{201c}h\u{201d}", "shown",
        "two",               "a",
        "b",                 "three",
    };
    try std.testing.expectEqual(want.len, paragraphs.len);
    for (want, paragraphs) |expected, *p| {
        try std.testing.expectEqualStrings(expected, try t.shown(p));
    }
    try std.testing.expect(paragraphs[4].hidden);
    try std.testing.expectEqual(@as(?list_marker.Marker, null), paragraphs[4].marker);
    try std.testing.expectEqual(@as(i32, 1), paragraphs[5].marker.?.number);
    try std.testing.expectEqual(@as(i32, 2), paragraphs[6].marker.?.number);
    for (paragraphs[7..9]) |*p| try std.testing.expect(p.hidden);
    try std.testing.expectEqual(@as(i32, 3), paragraphs[9].marker.?.number);
}

test "a picture the book hides is kept but not shown, and hides nothing after it" {
    var t: TestChapter = undefined;
    try t.init();
    defer t.deinit();
    const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"9\" height=\"9\"";
    const paragraphs = try t.read("<html><body><p>One" ++ svg ++ " style=\"display:none\">" ++
        "<svg/></svg>two<img hidden=\"\">three</p>" ++ svg ++ "></svg></body></html>");
    try std.testing.expectEqual(@as(usize, 4), paragraphs.len);
    try std.testing.expect(paragraphs[1].image != null);
    try std.testing.expect(!paragraphs[1].flows());
    try std.testing.expectEqualStrings("twothree", paragraphs[2].text);
    try std.testing.expect(paragraphs[2].flows());
    try std.testing.expect(paragraphs[3].flows());
}

test "markup of any shape keeps its marks beside its text and its places in it" {
    // Every tag that styles, lists, quotes, hides or makes a formula, opened and closed
    // in any order: what's made holds the ranges the layout asserts
    const parts = [_][]const u8{
        "<p>",      "</p>",            "<b>",             "</b>",              "<sup>",
        "</sup>",   "<sub>",           "</sub>",          "<q>",               "</q>",
        "<ol>",     "</ol>",           "<li>",            "</li>",             "<ul>",
        "</ul>",    "<math>",          "</math>",         "<msup>",            "</msup>",
        "<mfrac>",  "</mfrac>",        "<mfenced>",       "</mfenced>",        "<mo>",
        "</mo>",    "<mi>",            "</mi>",           "<mrow/>",           "<msqrt>",
        "</msqrt>", "<i hidden=\"\">", "</i>",            "<div hidden=\"\">", "</div>",
        "<br/>",    " ",               "a",               "bc d",              "+",
        "=",        "\u{e9} ",         "<a href=\"#x\">", "</a>",              "<pre>",
        "</pre>",   "\n",              "<h1>",
    };
    var prng = std.Random.DefaultPrng.init(0x7365656e);
    const random = prng.random();
    for (0..3000) |_| {
        var t: TestChapter = undefined;
        try t.init();
        defer t.deinit();
        const alloc = t.builder.alloc;
        var markup: std.ArrayList(u8) = .empty;
        try markup.appendSlice(alloc, "<html><body>");
        for (0..random.intRangeAtMost(u32, 1, 60)) |_| {
            try markup.appendSlice(alloc, parts[random.uintLessThan(usize, parts.len)]);
        }
        for (try t.read(markup.items)) |*p| {
            try std.testing.expect(p.text.len > 0);
            try std.testing.expect(std.unicode.utf8ValidateSlice(p.text));
            for (p.runs) |run| {
                try std.testing.expect(run.start < run.end);
                try std.testing.expect(run.end <= p.text.len);
            }
            const length: u32 = @intCast(p.text.len);
            for (p.cuts) |cut| {
                try std.testing.expect(cut.at <= length);
                try std.testing.expectEqual(cut.at, p.byte_at(p.characters_before(cut.at)));
            }
            try std.testing.expectEqual(length, p.byte_at(p.characters_before(length)));
            for (p.inserts) |shown| switch (shown.side) {
                .before => try std.testing.expect(p.text[shown.at] != ' '),
                .after => try std.testing.expect(p.text[shown.at - 1] != ' '),
            };
            _ = try t.shown(p); // In order
        }
    }
}

test "a chapter is styled by the sheets it links and holds, each part for as long as it lasts" {
    var t: TestChapter = undefined;
    try t.init();
    defer t.deinit();
    const sheet = ".i{font-style:italic}.sc{font-variant:small-caps}.gone{display:none}" ++
        ".letter{margin:0 2em;font-size:80%}h2{font-weight:normal}.c{text-align:center}";
    t.builder.files = &.{
        .{ .name = "a.css", .method = .store, .data = sheet, .size = sheet.len },
    };
    const paragraphs = try t.read("<html><head><link rel=\"stylesheet\" href=\"a.css\"/>" ++
        "<link rel=\"stylesheet\" href=\"none.css\"/><style>.b{font-weight:bold}</style></head>" ++
        "<body class=\"letter\"><h2>Plain <b>bold</b></h2>" ++
        "<p class=\"c b\">A<span class=\"i\">b<i style=\"font-style:normal\">c</i></span></p>" ++
        "<div class=\"letter\"><p>In <span class=\"sc\">caps</span></p><br/>still</div>" ++
        "<p>x<span class=\"gone\">y</span>z</p><p>left open<p class=\"i\">and shut</p>" ++
        "<p><span class=\"letter\">All small</span></p></body></html>");
    try std.testing.expectEqual(@as(u64, 8), paragraphs.len);
    const heading, const styled, const letter, const still, const cut = paragraphs[0..5].*;
    try std.testing.expect(!heading.look.bold);
    try std.testing.expectEqual(true, heading.runs[0].bold.?);
    try std.testing.expectEqual(@as(u16, 0), heading.look.left); // The body's are the page's
    try std.testing.expect(styled.look.bold);
    try std.testing.expectEqual(book.Look.Alignment.center, styled.look.alignment);
    try std.testing.expectEqual(@as(u64, 1), styled.runs.len); // "b" alone
    try std.testing.expectEqual(true, styled.runs[0].italic.?);
    try std.testing.expectEqual(@as(u32, 2), styled.runs[0].end);
    try std.testing.expectEqual(true, letter.runs[0].small_caps.?);
    for ([_]book.Paragraph{ letter, still }) |p| {
        try std.testing.expectEqual(@as(u16, 16), p.look.left); // Two of its own ems
        try std.testing.expectEqual(@as(u16, 16), p.look.right);
        try std.testing.expectEqual(book.normal_size - 1, p.look.size);
    }
    try std.testing.expectEqualStrings("xz", cut.text);
    try std.testing.expect(!paragraphs[5].look.italic);
    try std.testing.expect(paragraphs[6].look.italic);
    try std.testing.expectEqual(book.normal_size - 1, paragraphs[7].look.size);
}

test "an unclosed paragraph's hiding ends at the next one, and a heading at 1em is still one" {
    var t: TestChapter = undefined;
    try t.init();
    defer t.deinit();
    const paragraphs = try t.read("<html><head><style>.g{display:none} h2{font-size:1em}" ++
        "</style></head><body><div><p class=\"g\">gone<p>shown</p></div><h2>Title</h2>" ++
        "</body></html>");
    try std.testing.expectEqual(@as(usize, 3), paragraphs.len);
    try std.testing.expect(paragraphs[0].hidden);
    try std.testing.expect(!paragraphs[1].hidden);
    try std.testing.expect(!paragraphs[1].look.heading);
    try std.testing.expectEqual(book.normal_size, paragraphs[2].look.size);
    try std.testing.expect(paragraphs[2].look.heading);
}
