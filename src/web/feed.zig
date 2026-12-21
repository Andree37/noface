//! A reading list, as a service gives it at a web address: an RSS feed (RSS 2.0), an
//! Atom feed (RFC 4287), or a plain list of addresses, one a line. Read into its title
//! and its items, newest first: a feed's in the order it lists them, as feeds list the
//! newest first, a plain list's from its last line up, as a list kept by hand grows at
//! its foot. Each item is an address to fetch, its title when it says, and the book it
//! carries when it carries one noface opens (`book_enclosure`). The list is outside
//! data: what can't be read in it is passed over, and its items are as many as its
//! bytes allow, never more than `items_max`.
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
    const kind = kind_of(xml.without_mark(data)) orelse return null;
    var feed: Feed = .{ .kind = kind, .title = "", .items = &.{} };
    feed = switch (kind) {
        .rss, .atom => try read_markup(alloc, xml.without_mark(data), kind, address),
        .plain => try read_plain(alloc, xml.without_mark(data)),
    };
    if (feed.items.len == 0 and kind == .plain) return null; // No address in it at all
    assert(feed.items.len <= items_max);
    return feed;
}

/// What `data`, past any byte order mark, is: by its first element, or, with no markup,
/// whether its first line that isn't blank or a note (`plain_line`) is an address: null
/// for neither.
fn kind_of(data: []const u8) ?Kind {
    assert(data.len <= list_bytes_max);
    assert(xml.without_mark(data).len == data.len); // Its mark passed over already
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
                var lines = std.mem.splitScalar(u8, text, '\n');
                while (lines.next()) |line| {
                    const given = plain_line(line) orelse continue;
                    return if (url.fetchable(given)) .plain else null;
                }
            },
        }
    }
    return null;
}

/// How many tokens are read for a list's first element.
const first_elements_read = 8;

/// What a plain list's `line` gives: its first word, as a line may say more after its
/// address (a title, pasted beside it); null for a blank line or a note, one starting
/// with `#`.
fn plain_line(line: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeAny(u8, line, xml.whitespace);
    const first = words.next() orelse return null;
    if (first[0] == '#') return null;
    assert(std.mem.indexOfAny(u8, first, xml.whitespace) == null);
    return first;
}

/// A plain list's items: each line's address noface fetches (`plain_line`), from the
/// last line up, its newest.
fn read_plain(alloc: std.mem.Allocator, data: []const u8) !Feed {
    assert(data.len <= list_bytes_max);
    var items: std.ArrayList(Item) = .empty;
    var lines = std.mem.splitBackwardsScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (items.items.len == items_max) break;
        const address = plain_line(line) orelse continue;
        if (!url.fetchable(address)) continue;
        try items.append(alloc, .{ .address = address, .title = "" });
    }
    assert(items.items.len <= items_max);
    return .{ .kind = .plain, .title = "", .items = items.items };
}

/// Where an RSS or Atom feed's reading is: the element whose text is being kept.
const Field = enum { none, list_title, item_title, item_link };

/// An RSS or Atom feed's title and items. RSS 2.0's `channel` `title`, its `item`s'
/// `title`, `link` and `enclosure` (the RSS 2.0 Specification's "Elements of <item>"
/// and "<enclosure> sub-element of <item>"); RSS 1.0's alike. Atom's `feed` `title`
/// (RFC 4287, 4.2.14), its `entry`s' (4.1.2) `title` and `link`s (4.2.7), the one of
/// `rel="alternate"` (or none, 4.2.7.2) its address, `rel="enclosure"` its file.
/// Attribute values are decoded (XML 1.0, 3.3.3), and relative addresses made whole
/// against the list's own.
fn read_markup(
    alloc: std.mem.Allocator,
    data: []const u8,
    kind: Kind,
    address: []const u8,
) !Feed {
    assert(kind == .rss or kind == .atom);
    var reading: Reading = .{ .alloc = alloc, .kind = kind, .base = address };
    var tokens: xml.Tokenizer = .{ .data = data };
    // Bounded: each token moves on through the feed
    while (tokens.next()) |token| switch (token) {
        .open => |tag| try reading.open(tag),
        .close => |name| if (!try reading.close(name)) break,
        .text => |text| try reading.text(text),
    };
    const items = reading.items.items;
    assert(items.len <= items_max);
    return .{ .kind = kind, .title = try one_line(alloc, reading.title.items), .items = items };
}

/// An RSS or Atom feed as its tokens are read: what's kept so far, and where it is.
const Reading = struct {
    alloc: std.mem.Allocator,
    kind: Kind,
    /// The feed's own address, which relative ones are made whole against.
    base: []const u8,
    items: std.ArrayList(Item) = .empty,
    title: std.ArrayList(u8) = .empty,
    /// The item whose elements are being read, inside it.
    item: ?Building = null,
    field: Field = .none,

    fn item_tag(r: *const Reading) []const u8 {
        assert(r.kind == .rss or r.kind == .atom);
        return if (r.kind == .rss) "item" else "entry";
    }

    /// An element opened: an item begun, a title's or a link's text to keep, or a link
    /// or an enclosure of the item read.
    fn open(r: *Reading, tag: xml.Tag) !void {
        assert(url.fetchable(r.base));
        const name = tag.name;
        if (std.ascii.eqlIgnoreCase(name, r.item_tag()) and !tag.self_closing) {
            r.item = .{};
        } else if (std.ascii.eqlIgnoreCase(name, "title") and !tag.self_closing) {
            const list_title: Field = if (r.title.items.len == 0) .list_title else .none;
            r.field = if (r.item != null) .item_title else list_title;
        } else if (std.ascii.eqlIgnoreCase(name, "link")) {
            if (r.item) |*building| try building.link(r.alloc, r.kind, tag, r.base);
            if (r.kind == .rss and r.item != null and !tag.self_closing) r.field = .item_link;
        } else if (std.ascii.eqlIgnoreCase(name, "enclosure")) {
            if (r.item) |*building| {
                try building.carried(r.alloc, tag.attributes, "url", r.base);
            }
        }
        assert(r.items.items.len <= items_max);
    }

    /// An element closed: an item ended, made and kept, and the text being kept ended;
    /// an item's end outside one passed over. Whether reading goes on: not once the
    /// items are as many as are read.
    fn close(r: *Reading, name: []const u8) !bool {
        assert(r.items.items.len <= items_max);
        if (std.ascii.eqlIgnoreCase(name, r.item_tag())) {
            const done = r.item orelse return true;
            r.item = null;
            if (r.items.items.len == items_max) return false;
            if (try done.made(r.alloc)) |made| try r.items.append(r.alloc, made);
        }
        r.field = .none;
        assert(r.items.items.len <= items_max);
        return true;
    }

    /// Text, kept where an element being read keeps it.
    fn text(r: *Reading, given: []const u8) !void {
        assert(given.len <= list_bytes_max); // A part of the feed
        if (r.field == .item_title or r.field == .item_link) assert(r.item != null);
        switch (r.field) {
            .none => {},
            .list_title => try r.title.appendSlice(r.alloc, given),
            .item_title => try r.item.?.title.appendSlice(r.alloc, given),
            .item_link => try r.item.?.link_text.appendSlice(r.alloc, given),
        }
    }
};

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
        const rel = xml.attribute(tag.attributes, "rel") orelse "alternate";
        if (std.mem.eql(u8, rel, "alternate") and b.alternate == null) {
            const href = xml.attribute(tag.attributes, "href") orelse return;
            b.alternate = try url.resolve(alloc, base, try xml.decoded(alloc, href));
        } else if (std.mem.eql(u8, rel, "enclosure")) {
            try b.carried(alloc, tag.attributes, "href", base);
        }
        if (b.alternate) |alternate| assert(url.fetchable(alternate));
    }

    /// An enclosure, its address in attribute `name`: the item's file when it's the
    /// first that's a book noface opens (`book_enclosure`), anything else passed over.
    fn carried(
        b: *Building,
        alloc: std.mem.Allocator,
        attributes: []const u8,
        name: []const u8,
        base: []const u8,
    ) !void {
        assert(url.fetchable(base));
        if (b.file != null) return; // The first book kept
        const given = xml.attribute(attributes, name) orelse return;
        const address = try url.resolve(alloc, base, try xml.decoded(alloc, given)) orelse
            return;
        if (book_enclosure(xml.attribute(attributes, "type"), address)) b.file = address;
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

/// The feed a page at `base` names in its head (the RSS Autodiscovery spec; HTML, the
/// `link` element, `rel` a set of tokens holding "alternate"): the first `link` there of
/// RSS's, Atom's or RDF's media type, made whole against `base`. Null for none, the
/// page's `body` or the end of its `head` ending the looking.
pub fn linked(alloc: std.mem.Allocator, html: []const u8, base: []const u8) !?[]const u8 {
    assert(url.fetchable(base));
    assert(html.len <= list_bytes_max);
    var tokens: xml.Tokenizer = .{ .data = xml.without_mark(html) };
    // Bounded: each token moves on through the page
    while (tokens.next()) |token| switch (token) {
        .open => |tag| {
            if (std.ascii.eqlIgnoreCase(tag.name, "body")) return null;
            if (!std.ascii.eqlIgnoreCase(tag.name, "link")) continue;
            const rel = xml.attribute(tag.attributes, "rel") orelse continue;
            if (!holds_token(rel, "alternate")) continue;
            const given = xml.attribute(tag.attributes, "type") orelse continue;
            if (!feed_type(given)) continue;
            const href = xml.attribute(tag.attributes, "href") orelse continue;
            return try url.resolve(alloc, base, try xml.decoded(alloc, href)) orelse continue;
        },
        .close => |name| if (std.ascii.eqlIgnoreCase(name, "head")) return null,
        .text => {},
    };
    return null;
}

/// Where sites usually keep their feed, tried in turn on a site whose page names none:
/// by habit, not by any spec, so each is kept only when what it gives reads as a list.
/// WordPress, Ghost and Substack's `/feed` and `/rss`, Jekyll's `/feed.xml`, Hugo's
/// `/index.xml`, and `/atom.xml` of others.
pub const usual_paths = [_][]const u8{ "/feed", "/rss", "/feed.xml", "/index.xml", "/atom.xml" };

/// Whether `rel`, a set of tokens split by white space, holds `wanted`, in any case.
fn holds_token(rel: []const u8, wanted: []const u8) bool {
    assert(wanted.len > 0);
    assert(std.mem.indexOfAny(u8, wanted, xml.whitespace) == null); // One token
    var tokens = std.mem.tokenizeAny(u8, rel, xml.whitespace);
    while (tokens.next()) |token| {
        if (std.ascii.eqlIgnoreCase(token, wanted)) return true;
    }
    return false;
}

/// The media types of RSS 2.0, Atom (RFC 4287, 7) and RSS 1.0, as pages name feeds.
const feed_types = [_][]const u8{
    "application/rss+xml",
    "application/atom+xml",
    "application/rdf+xml",
};

/// Whether media type `given` (its parameters aside) is a feed's.
fn feed_type(given: []const u8) bool {
    assert(feed_types.len > 0);
    const end = std.mem.indexOfScalar(u8, given, ';') orelse given.len;
    const bare = std.mem.trim(u8, given[0..end], xml.whitespace);
    assert(bare.len <= given.len);
    for (feed_types) |feed_media_type| {
        if (std.ascii.eqlIgnoreCase(bare, feed_media_type)) return true;
    }
    return false;
}

/// Whether an enclosure of media type `given` (its `type`, when it says) at `address` is
/// a book noface opens: an EPUB or a PDF, by its type, or by its name's extension when
/// it gives none. A podcast's audio, a post's picture, are never fetched.
fn book_enclosure(given: ?[]const u8, address: []const u8) bool {
    assert(url.fetchable(address));
    const books = [_][2][]const u8{
        .{ "application/epub+zip", ".epub" },
        .{ "application/pdf", ".pdf" },
    };
    const path_end = std.mem.indexOfAny(u8, address, "?#") orelse address.len;
    const path = address[0..path_end];
    assert(path.len <= address.len);
    for (books) |book| {
        if (given) |media_type| {
            const bare = std.mem.trim(u8, media_type, xml.whitespace);
            if (std.ascii.eqlIgnoreCase(bare, book[0])) return true;
        } else if (std.ascii.endsWithIgnoreCase(path, book[1])) {
            return true;
        }
    }
    return false;
}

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

test "a mark, notes and words after an address are passed over; a plain list's foot is newest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const marked = "\xef\xbb\xbf<?xml version=\"1.0\"?><rss><channel><title>T</title>" ++
        "<item><link>https://a.org/1</link></item></channel></rss>";
    try std.testing.expectEqual(Kind.rss, (try read(alloc, marked, "https://a.org/f")).?.kind);
    const plain = "# My links\nhttps://a.org/1\tFirst\nhttps://a.org/2 Second\n";
    const feed = (try read(alloc, plain, "https://a.org/list.txt")).?;
    try std.testing.expectEqual(@as(usize, 2), feed.items.len);
    try std.testing.expectEqualStrings("https://a.org/2", feed.items[0].address);
    try std.testing.expectEqualStrings("https://a.org/1", feed.items[1].address);
}

test "a feed's addresses are decoded, made whole or passed over; only books are carried" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const atom =
        \\<feed><title>B</title>
        \\<entry><title>Hostless</title><link href="///post"/></entry>
        \\<entry><title>Query</title><link href="https://a.org/p?a=1&amp;b=2"/>
        \\<link rel="enclosure" type="audio/mpeg" href="https://a.org/p.mp3"/>
        \\<link rel="enclosure" type="application/pdf" href="https://a.org/p?x=1&amp;y=2"/>
        \\</entry></feed>
    ;
    const feed = (try read(arena.allocator(), atom, "https://a.org/feed")).?;
    try std.testing.expectEqual(@as(usize, 1), feed.items.len);
    try std.testing.expectEqualStrings("https://a.org/p?a=1&b=2", feed.items[0].address);
    try std.testing.expectEqualStrings("https://a.org/p?x=1&y=2", feed.items[0].file.?);
    const rss =
        \\<rss><channel><title>R</title><item><link>https://a.org/1</link>
        \\<enclosure url="https://a.org/cover.jpg" type="image/jpeg"/></item>
        \\<item><link>https://a.org/2</link><enclosure url="///b.epub"/></item>
        \\</channel></rss>
    ;
    const pictures = (try read(arena.allocator(), rss, "https://a.org/rss")).?;
    try std.testing.expectEqual(@as(usize, 2), pictures.items.len);
    try std.testing.expectEqual(null, pictures.items[0].file); // A picture: its page saved
    try std.testing.expectEqual(null, pictures.items[1].file); // No host: none
}

test "a page's own feed is found in its head, its address made whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page =
        \\<!DOCTYPE html><html><head><title>A blog</title>
        \\<link rel="stylesheet" href="/s.css">
        \\<LINK rel="Alternate home" type="application/RSS+xml; charset=utf-8"
        \\ href="/feed?a=1&amp;b=2">
        \\</head><body><link rel="alternate" type="application/atom+xml" href="/no"></body>
    ;
    const found = (try linked(alloc, page, "https://blog.org/post/")).?;
    try std.testing.expectEqualStrings("https://blog.org/feed?a=1&b=2", found);
    const none = "<html><head><title>T</title></head><body>" ++
        "<link rel=\"alternate\" type=\"application/rss+xml\" href=\"/late\"></body>";
    try std.testing.expectEqual(null, try linked(alloc, none, "https://blog.org/"));
}
