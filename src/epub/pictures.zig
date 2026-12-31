//! The pictures an EPUB's markup names, found in its archive or in the markup itself, an
//! SVG's own with it; render/svg.zig draws those.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const zip = @import("zip.zig");
const xml = @import("../base/xml.zig");
const data_url = @import("data_url.zig");
const paths = @import("paths.zig");
const picture = @import("picture.zig");
const memory = @import("../base/memory.zig");
const inflate = @import("../base/inflate.zig");
const Package = @import("package.zig").Package;

/// The most pictures an SVG names that are read for it, more than a drawing in a book holds.
const svg_parts_max = 64;
/// The most of an SVG's markup read for the pictures it names, and kept of one written into a
/// chapter: far past any drawing a book carries.
pub const svg_bytes_max = 4 << 20;

/// What finds the pictures of the book being read, by the names its markup has for them.
pub const Pictures = struct {
    /// The book's memory.
    alloc: std.mem.Allocator,
    /// A picture's path is worked out in it and given back once it's found.
    scratch: *memory.Budget,
    files: []const zip.Entry,
    /// The book's manifest, its paths listed: only what it lists is drawn.
    package: *const Package,

    /// A picture the manifest lists, and its path in the archive.
    const Listed = struct { image: book.Image, path: []const u8 };

    /// A picture the markup names, and whether noface 0.2.0, which drew no SVG, drew it.
    pub const Named = struct { image: book.Image, by_0_2: bool };

    /// The picture the markup names by `src`, a data URL's or the file's at `src` from `dir`
    /// that the manifest lists: null for one the book can't show.
    pub fn named(p: *const Pictures, dir: []const u8, src: []const u8) !?Named {
        const at = p.scratch.mark();
        defer p.scratch.rewind(at);
        const scratch = p.scratch.allocator();
        if (data_url.is_one(src)) {
            const image = try data_url.read(p.alloc, scratch, try xml.decoded(scratch, src)) orelse
                return null;
            return .{ .image = try p.with_parts(image, dir), .by_0_2 = false };
        }
        const listed = try p.listed_picture(try paths.resolve(scratch, dir, src)) orelse
            return null;
        const folder = std.fs.path.dirnamePosix(listed.path) orelse "";
        const image = try p.with_parts(listed.image, folder);
        assert(image.width > 0);
        assert(image.data.ptr == listed.image.data.ptr);
        const found = try paths.found_by_0_2(scratch, p.files, dir, src);
        return .{ .image = image, .by_0_2 = found and !image.svg };
    }

    /// The picture at `path`, with the path it's at: the manifest's item there, or the first of
    /// its fallbacks noface draws (EPUB 3.3 Reading Systems, 5.4). Null for one not listed.
    fn listed_picture(p: *const Pictures, path: []const u8) !?Listed {
        assert(p.package.by_path.count() <= p.package.items.len);
        const scratch = p.scratch.allocator();
        var chain = p.package.chain(p.package.item_at(path) orelse return null);
        for (0..p.package.items.len) |_| {
            const candidate = chain.next() orelse break;
            const candidate_path = try paths.resolve(scratch, p.package.dir, candidate.href);
            const image = try drawable(scratch, p.files, candidate_path) orelse continue;
            assert(image.width > 0);
            return .{ .image = image, .path = candidate_path };
        }
        return null;
    }

    /// `image` with its parts when it's an SVG (SVG 1.1, 5.7), in the book's memory: each
    /// picture its `<image>` elements name from `dir`, its folder, that the book can read.
    pub fn with_parts(p: *const Pictures, image: book.Image, dir: []const u8) !book.Image {
        if (!image.svg) return image;
        const scratch = p.scratch.allocator();
        assert(image.parts.len == 0);
        const markup = svg_markup(scratch, &image) orelse return image;
        var parts: std.ArrayList(book.Part) = .empty;
        var t = xml.Tokenizer{ .data = markup };
        while (t.next()) |token| {
            const tag = switch (token) {
                .open => |tag| tag,
                .close, .text => continue,
            };
            if (!std.mem.eql(u8, tag.name, "image")) continue;
            const href = xml.attribute(tag.attributes, "href") orelse continue;
            if (part_named(parts.items, href)) continue;
            if (parts.items.len == svg_parts_max) break;
            const part = try p.part_at(dir, href) orelse continue;
            try parts.append(scratch, .{ .href = try p.alloc.dupe(u8, href), .image = part });
        }
        var kept = image;
        kept.parts = try p.alloc.dupe(book.Part, parts.items);
        assert(kept.parts.len <= svg_parts_max);
        return kept;
    }

    /// The picture an SVG's `href` names, from `dir`: a data URL's, or the file's the manifest
    /// lists; its own parts none.
    fn part_at(p: *const Pictures, dir: []const u8, href: []const u8) !?book.Image {
        const scratch = p.scratch.allocator();
        if (data_url.is_one(href)) {
            const url = try xml.decoded(scratch, href);
            return data_url.read(p.alloc, scratch, url);
        }
        const path = try paths.resolve(scratch, dir, href);
        const listed = try p.listed_picture(path) orelse return null;
        assert(listed.image.parts.len == 0);
        assert(listed.image.width > 0);
        return listed.image;
    }
};

/// Whether `parts` has one named by `href`.
fn part_named(parts: []const book.Part, href: []const u8) bool {
    assert(parts.len <= svg_parts_max);
    for (parts) |part| {
        if (std.mem.eql(u8, part.href, href)) return true;
    }
    return false;
}

/// An SVG's markup whole: its bytes as the book keeps them, or inflated into `scratch`. Null
/// past `svg_bytes_max`, damaged, or with no room for it, when it's drawn without its parts.
fn svg_markup(scratch: std.mem.Allocator, image: *const book.Image) ?[]const u8 {
    assert(image.svg);
    const size = image.inflate_to orelse return image.data;
    if (size > svg_bytes_max) return null;
    const out = scratch.alloc(u8, size) catch return null;
    inflate.exact(image.data, out) catch return null;
    assert(out.len == size);
    return out;
}

/// The picture the archive's file at `path` holds, as the book keeps it, its header read in
/// `scratch`: null for a file missing, or not a picture noface draws.
pub fn drawable(
    scratch: std.mem.Allocator,
    files: []const zip.Entry,
    path: []const u8,
) !?book.Image {
    assert(files.len <= zip.files_max);
    const entry = zip.find(files, path) orelse return null;
    const image = try picture.image(scratch, &entry) orelse return null;
    assert(image.data.ptr == entry.data.ptr);
    return image;
}
