//! The links between a book's paragraphs: the places its markup names, noted as they're
//! read, and the links to them, tied once every paragraph is made.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");

/// A place links and the contents name: a file's start ("c1.xhtml") or an element in it
/// ("c1.xhtml#late"), hashed. A book of many ids keeps a number for each, never a
/// string; two that collide can only send a link to the other's paragraph, as a target
/// that isn't there sends it nowhere.
pub const Place = u64;

/// `file`'s start, or the element `id` names in it: the one way every place and every
/// link's target is named, so the two always meet.
// Assertions: it hashes a book's own names, any bytes at all ('#' too, from "%23").
pub fn place(file: []const u8, id: ?[]const u8) Place {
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

/// A link over a paragraph's bytes `start` to `end`, before its target is found.
pub const Link = struct { start: u32, end: u32, target: Place };

pub const Links = struct {
    /// The paragraph each place is in, the first of a name noted twice.
    paragraphs: std.AutoHashMapUnmanaged(Place, u32) = .empty,
    /// The places partway into their paragraph.
    inside: std.AutoHashMapUnmanaged(Place, void) = .empty,
    /// The places for the next paragraph: an element's, or a chapter's start. Named when
    /// seen, so one after its chapter's last paragraph still names that chapter.
    waiting: std.ArrayList(Place) = .empty,
    made: std.ArrayList(struct { paragraph: u32, link: Link }) = .empty, // In order

    /// `noted` is where the next paragraph made starts.
    pub fn note(links: *Links, alloc: std.mem.Allocator, noted: Place) !void {
        try links.waiting.append(alloc, noted);
        assert(links.waiting.items.len > 0);
    }

    /// `noted` is partway into the next paragraph made, whose text has started.
    pub fn note_inside(links: *Links, alloc: std.mem.Allocator, noted: Place) !void {
        try links.inside.put(alloc, noted, {});
        try links.note(alloc, noted);
        assert(links.inside.contains(noted));
    }

    /// Paragraph `index`, just made, is the one the places noted were waiting for, and
    /// has the links `own`.
    pub fn add(links: *Links, alloc: std.mem.Allocator, index: u32, own: []const Link) !void {
        for (links.waiting.items) |noted| {
            const slot = try links.paragraphs.getOrPut(alloc, noted);
            if (!slot.found_existing) slot.value_ptr.* = index;
        }
        links.waiting.clearRetainingCapacity();
        if (links.made.items.len > 0) {
            assert(links.made.items[links.made.items.len - 1].paragraph < index);
        }
        for (own) |link| {
            assert(link.start < link.end); // Over some text
            try links.made.append(alloc, .{ .paragraph = index, .link = link });
        }
    }

    /// Gives each of `paragraphs`, the book's, its links, those whose target the book
    /// doesn't have left out.
    pub fn resolve(
        links: *const Links,
        alloc: std.mem.Allocator,
        paragraphs: []book.Paragraph,
    ) !void {
        const all = links.made.items;
        var at: u32 = 0;
        // Bounded: each turn takes a paragraph's links, one at least
        while (at < all.len) {
            const index = all[at].paragraph;
            assert(index < paragraphs.len);
            var found: std.ArrayList(book.Link) = .empty;
            while (at < all.len and all[at].paragraph == index) : (at += 1) {
                const link = all[at].link;
                const target = links.paragraphs.get(link.target) orelse continue;
                assert(target < paragraphs.len);
                try found.append(alloc, .{
                    .start = link.start,
                    .end = link.end,
                    .target = target,
                    .inside = links.inside.contains(link.target),
                });
            }
            paragraphs[index].links = found.items;
        }
        assert(at == all.len);
    }
};

test "a file with '#' in its name is never another file's element" {
    try std.testing.expect(place("a#b", null) != place("a", "b"));
}
