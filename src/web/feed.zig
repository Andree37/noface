//! A reading list, as a service gives it at a web address: an RSS feed (RSS 2.0), an
//! Atom feed (RFC 4287), or a plain list of addresses, one a line. Read into its title
//! and its items, newest first as feeds list them, each an address to fetch, its title
//! when it says, and the file it carries when it carries one (an RSS enclosure, an Atom
//! link of `rel="enclosure"`). The list is outside data: what can't be read in it is
//! passed over, and its items are as many as its bytes allow, never more than `items_max`.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");
const url = @import("url.zig");

/// The largest list read: past any service's feed of saved links.
pub const list_bytes_max = 2 << 20;
/// The most items read from one list: past any feed's page of them.
pub const items_max = 512;

/// What a list is, by what it holds.
pub const Kind = enum { rss, atom, plain };

/// One of a list's items: where it is, what it's called (empty when it doesn't say),
/// and the file it carries, if it carries one.
pub const Item = struct {
    address: []const u8,
    title: []const u8,
    file: ?[]const u8 = null,
};

pub const Feed = struct {
    kind: Kind,
    title: []const u8,
    items: []const Item,
};

/// The list in `data`, fetched from `address`, read into `alloc`: null for data that is
/// no list (a page, a picture), so the address is said not to be one.
pub fn read(alloc: std.mem.Allocator, data: []const u8, address: []const u8) !?Feed {
    assert(url.fetchable(address));
    if (data.len > list_bytes_max) return null;
    const kind = kind_of(data) orelse return null;
    var feed: Feed = .{ .kind = kind, .title = "", .items = &.{} };
    feed = switch (kind) {
        .rss, .atom => try read_markup(alloc, data, kind, address),
        .plain => try read_plain(alloc, data),
    };
    if (feed.items.len == 0 and kind == .plain) return null; // No address in it at all
    assert(feed.items.len <= items_max);
    return feed;
}

/// What `data` is, by its first element, or, with no markup, whether its lines are
/// addresses: null for neither.
fn kind_of(data: []const u8) ?Kind {
    assert(data.len <= list_bytes_max);
    var tokens: xml.Tokenizer = .{ .data = data };
    // The first elements decide: past a declaration, a comment, a stylesheet's link
    for (0..first_elements_read) |_| {
        const token = tokens.next() orelse break;
        switch (token) {
            .open => |tag| {
                if (std.ascii.eqlIgnoreCase(tag.name, "rss")) return .rss;
                if (std.ascii.eqlIgnoreCase(tag.name, "RDF")) return .rss; // RSS 1.0
                if (std.ascii.eqlIgnoreCase(tag.name, "feed")) return .atom;
                return null; // Markup, but no list's: a page
            },
            .close => return null,
            .text => |text| {
                const trimmed = std.mem.trim(u8, text, xml.whitespace);
                if (trimmed.len == 0) continue;
                const line = first_line(trimmed);
                assert(line.len <= trimmed.len);
                return if (url.fetchable(line)) .plain else null;
            },
        }
    }
    return null;
}

/// How many tokens are read for a list's first element.
const first_elements_read = 8;

fn first_line(text: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, text, "\r\n") orelse text.len;
    return std.mem.trim(u8, text[0..end], " \t");
}

/// A plain list's items: each line that is an address noface fetches, in order.
fn read_plain(alloc: std.mem.Allocator, data: []const u8) !Feed {
    assert(data.len <= list_bytes_max);
    var items: std.ArrayList(Item) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (items.items.len == items_max) break;
        const address = std.mem.trim(u8, line, " \t\r");
        if (!url.fetchable(address)) continue;
        try items.append(alloc, .{ .address = address, .title = "" });
    }
    assert(items.items.len <= items_max);
    return .{ .kind = .plain, .title = "", .items = items.items };
}

/// Where an RSS or Atom feed's reading is: the element whose text is being kept.
const Field = enum { none, list_title, item_title, item_link };

/// An RSS or Atom feed's title and items: RSS's `channel` `title`, its `item`s'
/// `title`, `link` and `enclosure`; Atom's `feed` `title`, its `entry`s' `title` and
/// `link`s, the one of `rel="alternate"` (or none) its address, `rel="enclosure"` its
/// file. Relative addresses are made whole against the list's own.
fn read_markup(
    alloc: std.mem.Allocator,
    data: []const u8,
    kind: Kind,
    address: []const u8,
) !Feed {
    assert(kind == .rss or kind == .atom);
    var items: std.ArrayList(Item) = .empty;
    var title: std.ArrayList(u8) = .empty;
    var item: ?Building = null;
    var field: Field = .none;
    var tokens: xml.Tokenizer = .{ .data = data };
    const item_tag: []const u8 = if (kind == .rss) "item" else "entry";
    while (tokens.next()) |token| switch (token) {
        .open => |tag| {
            const name = tag.name;
            if (std.ascii.eqlIgnoreCase(name, item_tag) and !tag.self_closing) {
                item = .{};
            } else if (std.ascii.eqlIgnoreCase(name, "title") and !tag.self_closing) {
                const list_title: Field = if (title.items.len == 0) .list_title else .none;
                field = if (item != null) .item_title else list_title;
            } else if (std.ascii.eqlIgnoreCase(name, "link")) {
                if (item) |*building| try building.link(alloc, kind, tag, address);
                if (kind == .rss and item != null and !tag.self_closing) field = .item_link;
            } else if (std.ascii.eqlIgnoreCase(name, "enclosure")) {
                const given = xml.attribute(tag.attributes, "url") orelse continue;
                if (item) |*building| building.file = try url.resolve(alloc, address, given);
            }
        },
        .close => |name| {
            if (std.ascii.eqlIgnoreCase(name, item_tag)) {
                const done = item orelse continue;
                item = null;
                if (items.items.len == items_max) break;
                if (try done.made(alloc)) |made| try items.append(alloc, made);
            }
            field = .none;
        },
        .text => |text| switch (field) {
            .none => {},
            .list_title => try title.appendSlice(alloc, text),
            .item_title => try item.?.title.appendSlice(alloc, text),
            .item_link => try item.?.link_text.appendSlice(alloc, text),
        },
    };
    assert(items.items.len <= items_max);
    return .{ .kind = kind, .title = try one_line(alloc, title.items), .items = items.items };
}

/// An item as its elements are read.
const Building = struct {
    title: std.ArrayList(u8) = .empty,
    /// RSS's `link`'s text, its address.
    link_text: std.ArrayList(u8) = .empty,
    /// Atom's `link` to the item's page.
    alternate: ?[]const u8 = null,
    file: ?[]const u8 = null,

    /// An Atom `link`: the item's page (`alternate`, the default), or its file.
    fn link(
        b: *Building,
        alloc: std.mem.Allocator,
        kind: Kind,
        tag: xml.Tag,
        base: []const u8,
    ) !void {
        assert(url.fetchable(base));
        if (kind != .atom) return;
        const href = xml.attribute(tag.attributes, "href") orelse return;
        const rel = xml.attribute(tag.attributes, "rel") orelse "alternate";
        if (std.mem.eql(u8, rel, "alternate") and b.alternate == null) {
            b.alternate = try url.resolve(alloc, base, href);
        } else if (std.mem.eql(u8, rel, "enclosure") and b.file == null) {
            b.file = try url.resolve(alloc, base, href);
        }
        if (b.file) |file| assert(url.fetchable(file));
    }

    /// The item, its text decoded: null for one with nowhere to go.
    fn made(b: Building, alloc: std.mem.Allocator) !?Item {
        var address: ?[]const u8 = b.alternate;
        if (address == null and b.link_text.items.len > 0) {
            const given = try one_line(alloc, b.link_text.items);
            if (url.fetchable(given)) address = given;
        }
        const where = address orelse b.file orelse return null;
        assert(url.fetchable(where));
        const title = try one_line(alloc, b.title.items);
        assert(title.len <= b.title.items.len);
        return .{ .address = where, .title = title, .file = b.file };
    }
};

/// `text` with its entities decoded (CDATA kept as written), its white space each run one
/// space, trimmed.
fn one_line(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    assert(text.len <= list_bytes_max);
    var decoded: std.ArrayList(u8) = .empty;
    try xml.decode(&decoded, alloc, text);
    var line: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, decoded.items, xml.whitespace);
    while (words.next()) |word| {
        if (line.items.len > 0) try line.append(alloc, ' ');
        try line.appendSlice(alloc, word);
    }
    assert(line.items.len <= decoded.items.len);
    return line.items;
}

test "an RSS feed's items are read with their titles and files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rss =
        \\<?xml version="1.0"?><rss version="2.0"><channel><title>My &amp; Unread</title>
        \\<link>https://www.instapaper.com/</link>
        \\<item><title>Why async Rust?</title>
        \\<link>https://without.boats/blog/why-async-rust/</link></item>
        \\<item><title>A book</title><link>https://s.org/b</link>
        \\<enclosure url="/files/b.epub" type="application/epub+zip" length="10"/></item>
        \\<item><title>Nowhere</title></item>
        \\</channel></rss>
    ;
    const feed = (try read(arena.allocator(), rss, "https://s.org/rss")).?;
    try std.testing.expectEqual(Kind.rss, feed.kind);
    try std.testing.expectEqualStrings("My & Unread", feed.title);
    try std.testing.expectEqual(@as(usize, 2), feed.items.len);
    const first = "https://without.boats/blog/why-async-rust/";
    try std.testing.expectEqualStrings(first, feed.items[0].address);
    try std.testing.expectEqualStrings("Why async Rust?", feed.items[0].title);
    try std.testing.expectEqualStrings("https://s.org/files/b.epub", feed.items[1].file.?);
}

test "an Atom feed's entries are read by their links" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const atom =
        \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Blog</title>
        \\<entry><title type="html">One</title><link rel="alternate" href="https://b.org/one"/>
        \\<link rel="enclosure" href="https://b.org/one.pdf"/></entry>
        \\<entry><title>Two</title><link href="/two"/></entry></feed>
    ;
    const feed = (try read(arena.allocator(), atom, "https://b.org/feed")).?;
    try std.testing.expectEqual(Kind.atom, feed.kind);
    try std.testing.expectEqualStrings("Blog", feed.title);
    try std.testing.expectEqual(@as(usize, 2), feed.items.len);
    try std.testing.expectEqualStrings("https://b.org/one.pdf", feed.items[0].file.?);
    try std.testing.expectEqualStrings("https://b.org/two", feed.items[1].address);
}

test "a plain list's addresses are its items; a page is no list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const plain = "https://a.org/1\n\nnot an address\nhttps://a.org/2\r\n";
    const feed = (try read(alloc, plain, "https://a.org/list.txt")).?;
    try std.testing.expectEqual(Kind.plain, feed.kind);
    try std.testing.expectEqual(@as(usize, 2), feed.items.len);
    const page = "<html><body>A page</body></html>";
    try std.testing.expectEqual(null, try read(alloc, page, "https://a.org/"));
    try std.testing.expectEqual(null, try read(alloc, "just words", "https://a.org/"));
}
