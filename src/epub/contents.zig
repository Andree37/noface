//! A book's contents: EPUB 3's navigation document (EPUB 3.3, 7) or EPUB 2's NCX.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const zip = @import("zip.zig");
const xml = @import("../base/xml.zig");
const links_mod = @import("links.zig");
const package_mod = @import("package.zig");
const paths = @import("paths.zig");
const spacing = @import("spacing.zig");

const Links = links_mod.Links;

/// Contents from EPUB 3's nav document, or EPUB 2's NCX.
pub fn read(
    alloc: std.mem.Allocator,
    files: []const zip.Entry,
    p: *const package_mod.Package,
    links: *const Links,
) ![]book.Chapter {
    // Every chapter's start is a place noted, and a book has paragraphs
    assert(links.paragraphs.count() > 0);
    assert(p.spine.len > 0);
    var out: std.ArrayList(book.Chapter) = .empty;
    for (p.items) |i| {
        if (std.mem.indexOf(u8, i.properties, "nav") == null) continue;
        const path = try paths.resolve(alloc, p.dir, i.href);
        const nav = zip.read_named(alloc, files, path) catch |err| {
            if (err == error.OutOfMemory) return err;
            break; // No contents to read there: the NCX's are tried
        };
        try read_nav(alloc, &out, path, nav, links);
        if (out.items.len > 0) return out.items;
    }
    assert(out.items.len == 0);
    const ncx_id = p.toc_ncx orelse return out.items;
    const ncx_item = p.item(ncx_id) orelse return out.items;
    const path = try paths.resolve(alloc, p.dir, ncx_item.href);
    const ncx = zip.read_named(alloc, files, path) catch |err| {
        if (err == error.OutOfMemory) return err;
        return out.items; // A book without readable contents has none
    };
    try read_ncx(alloc, &out, path, ncx, links);
    return out.items;
}

/// EPUB 3's contents: the links in the nav of type "toc", nested in lists.
fn read_nav(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(book.Chapter),
    path: []const u8,
    nav: []const u8,
    links: *const Links,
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
                const title = try spacing.text_of(alloc, &t, &o);
                const found = try paragraph_of(alloc, dir, href, links);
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
fn read_ncx(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(book.Chapter),
    path: []const u8,
    ncx: []const u8,
    links: *const Links,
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
            if (std.mem.eql(u8, o.name, "text")) title = try spacing.text_of(alloc, &t, &o);
            if (std.mem.eql(u8, o.name, "content")) {
                const src = xml.attribute(o.attributes, "src") orelse continue;
                const found = try paragraph_of(alloc, dir, src, links);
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
fn paragraph_of(
    alloc: std.mem.Allocator,
    dir: []const u8,
    href: []const u8,
    links: *const Links,
) !?u32 {
    assert(links.paragraphs.count() > 0);
    const file = try paths.resolve(alloc, dir, href);
    if (paths.fragment_of(href)) |id| {
        if (links.paragraphs.get(links_mod.place(file, id))) |paragraph| return paragraph;
    }
    return links.paragraphs.get(links_mod.place(file, null));
}

test "broken contents of either kind are read or refused, never crash" {
    const nav = "<nav epub:type=\"toc\"><ol><li><a href=\"c.xhtml#c\">One</a></li></ol></nav>";
    const ncx = "<ncx><navMap><navPoint><navLabel><text>One</text></navLabel>" ++
        "<content src=\"c.xhtml#c\"/></navPoint></navMap></ncx>";
    var prng = std.Random.DefaultPrng.init(0x636f6e74);
    const random = prng.random();
    var buf: [nav.len + ncx.len]u8 = undefined;
    for (0..2000) |round| {
        const seed: []const u8 = if (round % 2 == 0) nav else ncx;
        @memcpy(buf[0..seed.len], seed);
        const broken = buf[0..seed.len];
        for (0..1 + round % 6) |_| broken[random.uintLessThan(usize, broken.len)] = random.int(u8);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var links: Links = .{};
        try links.note(alloc, links_mod.place("c.xhtml", "c"));
        try links.add(alloc, 0, &.{});
        var out: std.ArrayList(book.Chapter) = .empty;
        read_nav(alloc, &out, "nav.xhtml", broken, &links) catch {}; // Ignored: refused is fine
        out.clearRetainingCapacity();
        read_ncx(alloc, &out, "toc.ncx", broken, &links) catch {}; // Ignored: as above
    }
}
