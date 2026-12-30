//! An EPUB's package document (EPUB 3.3, 5): its metadata, every file it lists and the
//! reading order, and what the library shows of a book, read without opening the whole.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("../model/catalog.zig");
const zip = @import("zip.zig");
const xml = @import("../base/xml.zig");
const paths = @import("paths.zig");
const spacing = @import("spacing.zig");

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
pub const Package = struct {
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

    pub const Item = struct {
        id: []const u8,
        href: []const u8,
        media: []const u8,
        properties: []const u8,
        /// The id of the item to use in its place where it can't be (EPUB 3.3, 3.5.1
        /// Manifest fallbacks); empty for none.
        fallback: []const u8,
    };

    pub fn item(p: *const Package, id: []const u8) ?Item {
        for (p.items) |i| {
            if (std.mem.eql(u8, i.id, id)) return i;
        }
        return null;
    }

    /// The item at `path` in the archive, the first listed there; null for a file the
    /// manifest doesn't list.
    pub fn item_at(p: *const Package, path: []const u8) ?Item {
        const index = p.by_path.get(path) orelse return null;
        assert(index < p.items.len);
        return p.items[index];
    }

    /// Fills `by_path`, each item's href resolved against the package's folder.
    pub fn list_paths(p: *Package, alloc: std.mem.Allocator) !void {
        assert(p.by_path.count() == 0);
        for (p.items, 0..) |i, index| {
            const slot = try p.by_path.getOrPut(alloc, try paths.resolve(alloc, p.dir, i.href));
            if (!slot.found_existing) slot.value_ptr.* = @intCast(index);
        }
        assert(p.by_path.count() <= p.items.len);
    }

    /// `first`'s manifest fallback chain: the item, then each its `fallback` names.
    pub fn chain(p: *const Package, first: Item) Chain {
        return .{ .package = p, .first = first, .at = first };
    }
};

/// A manifest fallback chain walked (EPUB 3.3, 3.5.1 Manifest fallbacks), ended at an
/// id the manifest doesn't list, or at the first item met again: "A reading system MUST
/// terminate the fallback chain at the first reference to a manifest item it has
/// already encountered" (EPUB 3.3 Reading Systems, 5.4 Manifest).
pub const Chain = struct {
    package: *const Package,
    first: Package.Item,
    at: ?Package.Item,
    /// Items given so far: each a different id, so never more than the manifest has.
    taken: u32 = 0,

    pub fn next(c: *Chain) ?Package.Item {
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

/// Title, author and, if asked for, the cover, for the library.
pub fn info(alloc: std.mem.Allocator, data: []const u8, with_cover: bool) !Info {
    const files = try zip.entries(alloc, data);
    const p = try read(alloc, files);
    assert(p.spine.len > 0);
    const cover = if (with_cover) try cover_in(alloc, files, &p) else null;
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
    const p = try read(alloc, files);
    assert(p.spine.len > 0);
    const found = try cover_in(alloc, files, &p);
    if (found != null) assert(p.items.len > 0); // One of the package's items
    return found;
}

/// The cover's bytes: the item EPUB 3 marks as the cover image, or the one EPUB 2's
/// metadata names. Null when there's none, or it won't read.
fn cover_in(alloc: std.mem.Allocator, files: []const zip.Entry, p: *const Package) !?[]const u8 {
    assert(p.spine.len > 0);
    const i = cover_item(p) orelse return null;
    assert(p.items.len > 0);
    const path = try paths.resolve(alloc, p.dir, i.href);
    // A cover that won't read means no picture, not no book; one without the room is
    // the caller's to retry without it
    return zip.read_named(alloc, files, path) catch |err| {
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
    // None of its items is a cover, though it may name one it doesn't list
    return null;
}

/// The package the archive's container names (EPUB 3.3, 4.2.6.3.1), its strings the
/// archive's own where they're stored as they are, else in `alloc`.
pub fn read(alloc: std.mem.Allocator, files: []const zip.Entry) !Package {
    // A zip without one is no EPUB at all, where one whose package is missing or
    // damaged is an EPUB damaged: the library lists the second by its name
    const container = zip.read_named(alloc, files, "META-INF/container.xml") catch |err|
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
    const opf_path = try xml.decoded(alloc, path orelse return error.NoPackage);
    const opf = try zip.read_named(alloc, files, opf_path);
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
            p.title = try spacing.text_of(alloc, &t, &o);
        }
        if (std.mem.eql(u8, o.name, "creator") and p.author.len == 0) {
            p.author = try spacing.text_of(alloc, &t, &o);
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
        if (std.mem.eql(u8, o.name, "meta")) try read_meta(alloc, &p, &o);
    }
    p.items = items.items;
    p.spine = spine.items;
    if (p.spine.len == 0) return error.NoSpine;
    assert(p.spine.len > 0);
    assert(p.by_path.count() == 0); // For a book being read to list
    return p;
}

/// A <meta> naming the cover, or Calibre's series and place in it.
fn read_meta(alloc: std.mem.Allocator, p: *Package, meta: *const xml.Tag) !void {
    assert(std.mem.eql(u8, meta.name, "meta"));
    const name = xml.attribute(meta.attributes, "name") orelse "";
    const content = xml.attribute(meta.attributes, "content");
    if (std.mem.eql(u8, name, "cover")) p.cover_id = content;
    // An attribute's entities decoded: "Q&amp;A" is "Q&A"
    if (std.mem.eql(u8, name, "calibre:series")) {
        p.series_name = try xml.decoded(alloc, content orelse "");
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
    assert(place >= 0);
    return place;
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
        try read_meta(std.testing.allocator, &p, &meta);
        try std.testing.expectEqual(place[1], p.series_index);
    }
    // A series' name, its entities decoded
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = Package{ .dir = "", .items = &.{}, .spine = &.{} };
    const named = "name=\"calibre:series\" content=\"Tales &amp; Lies\"";
    const meta = xml.Tag{ .name = "meta", .attributes = named, .self_closing = true };
    try read_meta(arena.allocator(), &p, &meta);
    try std.testing.expectEqualStrings("Tales & Lies", p.series_name);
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
    const p = try read(arena.allocator(), &files);
    try std.testing.expectEqual(@as(usize, 1), p.spine.len);
    try std.testing.expectEqualStrings("", p.author);
    try std.testing.expectEqualStrings("", p.title);
    const chapter = try paths.resolve(arena.allocator(), p.dir, p.items[0].href);
    try std.testing.expectEqualStrings("OEBPS/Q&A.xhtml", chapter);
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

test "a broken package is read or refused, never crashes" {
    const opf = "<package><metadata><dc:title>T</dc:title><dc:creator>A</dc:creator>" ++
        "</metadata><manifest>" ++
        "<item id=\"c\" href=\"c.xhtml\" media-type=\"application/xhtml+xml\"/>" ++
        "</manifest><spine toc=\"ncx\"><itemref idref=\"c\"/></spine></package>";
    const container = "<container><rootfiles><rootfile full-path=\"p.opf\"/>" ++
        "</rootfiles></container>";
    var prng = std.Random.DefaultPrng.init(0x7061636b);
    const random = prng.random();
    for (0..1000) |round| {
        var broken = opf.*;
        for (0..1 + round % 6) |_| broken[random.uintLessThan(usize, broken.len)] = random.int(u8);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const named = "META-INF/container.xml";
        _ = read(arena.allocator(), &.{
            .{ .name = named, .method = .store, .data = container, .size = container.len },
            .{ .name = "p.opf", .method = .store, .data = &broken, .size = broken.len },
        }) catch {}; // Ignored: refused is as good as read
    }
}
