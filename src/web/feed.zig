//! A reading list, as a service gives it at a web address: an RSS feed (RSS 2.0), an
//! Atom feed (RFC 4287), or a plain list of addresses, one a line; or a page of an
//! OPDS catalog (OPDS 1.2), an Atom feed of books and of the catalog's other pages. Read
//! into its title and its items, newest first: a feed's in the order it lists them, as
//! feeds list the newest first, a plain list's from its last line up, as a list kept by
//! hand grows at its foot. Each item is an address to fetch, its title when it says, the
//! book it carries when it carries one noface opens (`book_kind`), and, from Atom, its
//! author, its summary, its ISBN and the catalog's page it leads to. A feed's own links say where
//! its next and previous pages are, and how its catalog is searched. The list is outside
//! data: what can't be read in it is passed over, and its items are as many as its
//! bytes allow, never more than `items_max`.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");
const encoding = @import("../text/encoding.zig");
const url = @import("url.zig");
const html_mod = @import("html.zig");

/// The largest list read, as fetched and as read into UTF-8: past any service's feed
/// of saved links.
pub const list_bytes_max = 2 << 20;
/// The most items read from one list: past any feed's page of them.
pub const items_max = 512;

/// What a list is, by what it holds: an OPDS catalog's page is an Atom feed with a link
/// of a catalog's type or an acquisition's relation (`catalog_type`, `acquisition`).
pub const Kind = enum { rss, atom, opds, plain };

/// What a list is written as, by its first element or its first line.
const Form = enum { rss, atom, plain };

/// One of a list's items: where it is, what it's called (empty when it doesn't say),
/// the file it carries, if it carries one, and what its link names that file (empty when
/// it doesn't say, RFC 4287, 4.2.7.6), who wrote it and what it's about (empty when it
/// doesn't say), the catalog's page it leads to, if it leads to one, its complete entry,
/// where it's a catalog's partial entry linking one (OPDS 1.2, 5.1); and from a catalog,
/// its cover's picture, its thumbnail else its whole image (`Building.pictured`), and its
/// ISBN, its digits alone, when it gives one (`isbn_of`).
pub const Item = struct {
    address: []const u8,
    title: []const u8,
    file: ?[]const u8 = null,
    file_name: []const u8 = "",
    author: []const u8 = "",
    summary: []const u8 = "",
    isbn: ?[]const u8 = null,
    catalog: ?[]const u8 = null,
    complete: ?[]const u8 = null,
    cover: ?[]const u8 = null,
};

/// What an entry of a catalog's page gives to download (`Feed.offered`): nothing, the
/// file it carries, or the first file its complete entry carries, fetched first.
pub const Offer = union(enum) { none, file: []const u8, entry: []const u8 };

/// How a catalog is searched (OPDS 1.2, 3): by the OpenSearch description at an address
/// (web/opensearch.zig), or by a template of the results' address itself, its words'
/// parameter in it.
pub const Search = union(enum) { description: []const u8, template: []const u8 };

pub const Feed = struct {
    kind: Kind,
    title: []const u8,
    items: []const Item,
    /// The addresses of the pages after and before this one (RFC 5005, 3).
    next: ?[]const u8 = null,
    previous: ?[]const u8 = null,
    search: ?Search = null,

    /// What entry `index` gives to download: its file, given freely by its acquisition
    /// link (OPDS 1.2, 5.2.1); else its complete entry, where a partial entry leaves its
    /// acquisitions to it (5.1), one that says so when it's got and gives none. Never a
    /// page of the catalog an entry leads to: an entry with no acquisition link is a
    /// navigation feed's (2.1), a section of the catalog whose page lists more of it, as
    /// a book's page of its editions is too, each edition its own entry offering its file.
    pub fn offered(f: Feed, index: u32) Offer {
        assert(index < f.items.len);
        const item = f.items[index];
        if (item.file) |file| return .{ .file = file };
        const complete = item.complete orelse return .none;
        assert(url.fetchable(complete));
        return .{ .entry = complete };
    }
};

/// The list in `data`, fetched from `address`, read into `alloc` in the encoding its
/// XML declaration names (`xml.declared_encoding`), UTF-8 where it names none read
/// here: null for data that is no list (a page, a picture), so the address is said not
/// to be one.
pub fn read(alloc: std.mem.Allocator, data: []const u8, address: []const u8) !?Feed {
    assert(url.fetchable(address));
    const declared = encoding.of(data, xml.declared_encoding(data));
    const text = encoding.utf8(alloc, xml.without_mark(data), declared, list_bytes_max) catch |err|
        switch (err) {
            error.TooLarge => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
    const form = form_of(text) orelse return null;
    const feed = switch (form) {
        .rss, .atom => try read_markup(alloc, text, form, address),
        .plain => try read_plain(alloc, text),
    };
    if (feed.items.len == 0 and form == .plain) return null; // No address in it at all
    assert(feed.items.len <= items_max);
    return feed;
}

/// What `data`, past any byte order mark, is written as: by its first element, or, with
/// no markup, whether its first line that isn't blank or a note (`plain_line`) is an
/// address: null for neither.
fn form_of(data: []const u8) ?Form {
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
                // An entry document (RFC 4287, 2), as a catalog's complete entry is (OPDS
                // 1.2, 5.1): read as a feed of its one entry, its own element read as one
                if (std.ascii.eqlIgnoreCase(tag.name, "entry")) return .atom;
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
const Field = enum {
    none,
    list_title,
    item_title,
    item_link,
    item_author,
    item_summary,
    item_content,
    item_identifier,

    /// The element whose end ends the field's text: elements inside it, an XHTML
    /// text's paragraphs, don't.
    fn element(field: Field) []const u8 {
        assert(field != .none);
        const name: []const u8 = switch (field) {
            .none => unreachable, // Asserted above: a field being kept
            .list_title, .item_title => "title",
            .item_link => "link",
            .item_author => "name",
            .item_summary => "summary",
            .item_content => "content",
            .item_identifier => "identifier",
        };
        assert(name.len > 0);
        return name;
    }
};

/// An RSS or Atom feed's title and items. RSS 2.0's `channel` `title`, its `item`s'
/// `title`, `link` and `enclosure` (the RSS 2.0 Specification's "Elements of <item>"
/// and "<enclosure> sub-element of <item>"); RSS 1.0's alike. Atom's `feed` `title`
/// (RFC 4287, 4.2.14), its `entry`s' (4.1.2) `title`, `author`'s `name` (4.2.1),
/// `summary` (4.2.13), else `content` (4.1.3), each as text (4.1.3.1, 3.1.1), and `link`s
/// (4.2.7, `Building.link`); the feed's own links (`Reading.feed_link`). An Atom feed
/// with a link of a catalog's type or an acquisition's relation is an OPDS catalog's.
/// Attribute values are decoded (XML 1.0, 3.3.3), and relative addresses made whole
/// against the list's own.
fn read_markup(
    alloc: std.mem.Allocator,
    data: []const u8,
    form: Form,
    address: []const u8,
) !Feed {
    assert(form == .rss or form == .atom);
    var reading: Reading = .{ .alloc = alloc, .form = form, .base = address };
    var tokens: xml.Tokenizer = .{ .data = data };
    // Bounded: each token moves on through the feed
    while (tokens.next()) |token| switch (token) {
        .open => |tag| try reading.open(tag),
        .close => |name| if (!try reading.close(name)) break,
        .text => |text| try reading.text(text),
    };
    const items = reading.items.items;
    assert(items.len <= items_max);
    const kind: Kind = switch (form) {
        .rss => .rss,
        .atom => if (reading.catalog_seen) .opds else .atom,
        .plain => unreachable, // Asserted above: markup
    };
    return .{
        .kind = kind,
        .title = try words_of(alloc, reading.title.items, reading.title_escaped),
        .items = items,
        .next = reading.next,
        .previous = reading.previous,
        .search = reading.search,
    };
}

/// An RSS or Atom feed as its tokens are read: what's kept so far, and where it is.
const Reading = struct {
    alloc: std.mem.Allocator,
    form: Form,
    /// The feed's own address, which relative ones are made whole against.
    base: []const u8,
    items: std.ArrayList(Item) = .empty,
    title: std.ArrayList(u8) = .empty,
    /// Whether its title is escaped markup (`escaped_markup`).
    title_escaped: bool = false,
    /// The item whose elements are being read, inside it, and whether inside its author,
    /// or inside its `source`, whose elements are the source feed's (RFC 4287, 4.2.11).
    item: ?Building = null,
    in_author: bool = false,
    in_source: bool = false,
    field: Field = .none,
    /// Whether a link said it's an OPDS catalog's page.
    catalog_seen: bool = false,
    next: ?[]const u8 = null,
    previous: ?[]const u8 = null,
    search: ?Search = null,

    fn item_tag(r: *const Reading) []const u8 {
        assert(r.form == .rss or r.form == .atom);
        return if (r.form == .rss) "item" else "entry";
    }

    /// An element opened: an item begun, a title's or a link's text to keep, or a link
    /// or an enclosure of the item read.
    fn open(r: *Reading, tag: xml.Tag) !void {
        assert(url.fetchable(r.base));
        const name = tag.name;
        if (std.ascii.eqlIgnoreCase(name, r.item_tag()) and !tag.self_closing) {
            r.item = .{};
            r.in_author = false;
            r.in_source = false;
        } else if (r.in_source) {
            assert(r.item != null); // The source feed's title, authors, links: none the entry's
        } else if (r.item != null and r.form == .atom and r.field == .none and
            std.mem.eql(u8, name, "source") and !tag.self_closing)
        {
            r.in_source = true; // An entry's own element (4.2.11), not one inside its texts
        } else if (std.ascii.eqlIgnoreCase(name, "title") and !tag.self_closing) {
            const list_title: Field = if (r.title.items.len == 0) .list_title else .none;
            r.field = if (r.item != null) .item_title else list_title;
            const html = r.form == .atom and escaped_markup(tag);
            if (r.field == .list_title) r.title_escaped = html;
            if (r.field == .item_title) r.item.?.title_escaped = html;
        } else if (std.ascii.eqlIgnoreCase(name, "link")) {
            if (r.form == .atom) try r.link(tag);
            if (r.form == .rss and r.item != null and !tag.self_closing) r.field = .item_link;
        } else if (std.ascii.eqlIgnoreCase(name, "enclosure")) {
            if (r.item) |*building| {
                try building.carried(r.alloc, tag.attributes, "url", r.base);
            }
        } else if (r.item != null and r.form == .atom and !tag.self_closing) {
            const building = &r.item.?;
            const opened = atom_field(tag, r.in_author);
            r.field = opened orelse r.field;
            if (std.mem.eql(u8, name, "author")) r.in_author = true;
            // Another author's name (RFC 4287, 4.1.2: any number of them), apart
            if (opened == .item_author and building.author.items.len > 0) {
                try building.author.appendSlice(r.alloc, authors_apart);
            }
            if (opened == .item_summary) building.summary_escaped = escaped_markup(tag);
            if (opened == .item_content) building.content_escaped = escaped_markup(tag);
        } else if (r.field != .none) {
            try r.text(" "); // An XHTML text's element, its words apart from those before
        }
        assert(r.items.items.len <= items_max);
    }

    /// An Atom link, of the item being read, or else of the feed itself, which says
    /// whether it's a catalog's page either way.
    fn link(r: *Reading, tag: xml.Tag) !void {
        assert(r.form == .atom);
        const rel = xml.attribute(tag.attributes, "rel") orelse "alternate"; // 4.2.7.2
        const given_type = xml.attribute(tag.attributes, "type");
        const catalog_typed = if (given_type) |t| catalog_type(t) else false;
        if (catalog_typed or acquisition(rel)) r.catalog_seen = true;
        const href = xml.attribute(tag.attributes, "href") orelse return;
        const decoded = try xml.decoded(r.alloc, href);
        const address = try url.resolve(r.alloc, r.base, decoded) orelse return;
        if (r.item) |*building| {
            const given_name = xml.attribute(tag.attributes, "title") orelse ""; // 4.2.7.6
            const name = try one_line(r.alloc, given_name); // Decoded as it is made one line
            building.link(.{ .rel = rel, .given_type = given_type, .address = address }, name);
        } else {
            r.feed_link(rel, given_type, address);
        }
        assert(url.fetchable(address));
    }

    /// A link of the feed's own, to `address`: its next page and its previous (RFC
    /// 5005, 3, "prev" taken as "previous" as servers write both), its search (OPDS 1.2,
    /// 3), each the first given.
    fn feed_link(r: *Reading, rel: []const u8, given_type: ?[]const u8, address: []const u8) void {
        assert(url.fetchable(address));
        assert(r.item == null);
        if (std.mem.eql(u8, rel, "next")) {
            if (r.next == null) r.next = address;
        } else if (std.mem.eql(u8, rel, "previous") or std.mem.eql(u8, rel, "prev")) {
            if (r.previous == null) r.previous = address;
        } else if (std.mem.eql(u8, rel, "search") and r.search == null) {
            const t = given_type orelse return;
            if (media_type_is(t, "application/opensearchdescription+xml")) {
                r.search = .{ .description = address };
            } else if (media_type_is(t, atom_type)) {
                if (url.holds_terms(address)) {
                    r.search = .{ .template = address };
                }
            }
        }
    }

    /// An element closed: an item ended, made and kept, and the text being kept ended
    /// by its own element's end; an item's end outside one passed over. Whether reading
    /// goes on: not once the items are as many as are read.
    fn close(r: *Reading, name: []const u8) !bool {
        assert(r.items.items.len <= items_max);
        if (std.ascii.eqlIgnoreCase(name, r.item_tag())) {
            r.field = .none; // An item's text ends with it, its own end missing or not
            r.in_source = false; // Its source too
            const done = r.item orelse return true;
            r.item = null;
            if (r.items.items.len == items_max) return false;
            if (try done.made(r.alloc)) |made| try r.items.append(r.alloc, made);
        } else if (r.in_source) {
            assert(r.field == .none); // No text kept inside it
            if (std.mem.eql(u8, name, "source")) r.in_source = false;
        } else if (std.mem.eql(u8, name, "author")) {
            r.in_author = false;
        }
        if (r.field != .none and std.ascii.eqlIgnoreCase(name, r.field.element())) {
            if (r.field == .item_identifier) try r.item.?.identified(r.alloc);
            r.field = .none;
        } else if (r.field != .none) {
            try r.text(" "); // An XHTML text's element ended, its words apart from the next
        }
        assert(r.items.items.len <= items_max);
        return true;
    }

    /// Text, kept where an element being read keeps it.
    fn text(r: *Reading, given: []const u8) !void {
        assert(given.len <= list_bytes_max); // A part of the feed
        if (r.field != .none and r.field != .list_title) assert(r.item != null);
        const alloc = r.alloc;
        switch (r.field) {
            .none => {},
            .list_title => try r.title.appendSlice(alloc, given),
            .item_title => try r.item.?.title.appendSlice(alloc, given),
            .item_link => try r.item.?.link_text.appendSlice(alloc, given),
            .item_author => try r.item.?.author.appendSlice(alloc, given),
            .item_summary => try r.item.?.summary.appendSlice(alloc, given),
            .item_content => try r.item.?.content.appendSlice(alloc, given),
            .item_identifier => try r.item.?.identifier.appendSlice(alloc, given),
        }
    }
};

/// The text an Atom entry's element `tag` holds that's kept, inside its author or not:
/// the author's `name`, and a `summary` or `content` that's words (`worded`); and an
/// identifier of it, Dublin Core's `identifier`, whatever its namespace's prefix, as
/// OPDS 1.2, 5.1 gives a book's (`Building.identified`). Null for any other.
fn atom_field(tag: xml.Tag, in_author: bool) ?Field {
    assert(!tag.self_closing); // Text is kept inside an element
    assert(tag.name.len > 0);
    if (in_author) return if (std.mem.eql(u8, tag.name, "name")) .item_author else null;
    if (std.mem.eql(u8, tag.name, "identifier")) return .item_identifier;
    if (!worded(tag)) return null;
    if (std.mem.eql(u8, tag.name, "summary")) return .item_summary;
    if (std.mem.eql(u8, tag.name, "content")) return .item_content;
    return null;
}

/// Whether Atom element `tag`'s text is words noface shows, by its type: absent or
/// "text" (RFC 4287, 3.1.1.1); "html", escaped markup, its words read out of it
/// (3.1.1.2, `escaped_markup`); "xhtml", its div's words (3.1.1.3); or a content's media
/// type of text (4.1.3.3: one starting "text/" is shown as text), read alike in a
/// summary, as servers write it there too. Never another media type's, or Base64.
fn worded(tag: xml.Tag) bool {
    const given_type = xml.attribute(tag.attributes, "type") orelse "text";
    const named = std.mem.eql(u8, given_type, "text") or
        std.mem.eql(u8, given_type, "html") or std.mem.eql(u8, given_type, "xhtml");
    return named or std.ascii.startsWithIgnoreCase(given_type, "text/");
}

/// Whether Atom element `tag`'s text is escaped markup: its type "html" (RFC 4287,
/// 3.1.1.2), or HTML's media type (4.1.3.3), whose words are read out of it
/// (`words_of`).
fn escaped_markup(tag: xml.Tag) bool {
    const given_type = xml.attribute(tag.attributes, "type") orelse return false;
    return std.mem.eql(u8, given_type, "html") or media_type_is(given_type, "text/html");
}

/// The words of an Atom text read, `escaped` markup or not (`escaped_markup`), one line:
/// its entities decoded (`one_line`); of markup, the HTML its entities decoded give
/// (RFC 4287, 3.1.1.2), read as HTML reads it (`shown_words`).
fn words_of(alloc: std.mem.Allocator, text: []const u8, escaped: bool) ![]const u8 {
    assert(text.len <= list_bytes_max);
    if (!escaped) return one_line(alloc, text);
    var markup: std.ArrayList(u8) = .empty;
    try xml.decode(&markup, alloc, text);
    const shown = try shown_words(alloc, markup.items);
    const line = try spaced(alloc, shown);
    assert(line.len <= shown.len);
    return line;
}

/// The elements whose content isn't shown and which hold any (HTML 15.3.1, "Hidden
/// elements"; the void ones among them, `link` and `meta`, hold none to pass over).
const hidden_tags = [_][]const u8{
    "datalist", "head", "noembed", "noframes", "rp", "script", "style", "template", "title",
};
/// The phrasing elements (HTML 3.2.5.2.5) shown inside a line of text, whose tags part no
/// words: `W<i>or</i>d` is one word. Any other element's tag parts the words either side.
const inline_tags = [_][]const u8{
    "a",     "abbr", "b",      "bdi", "bdo", "cite", "code", "data", "del",
    "dfn",   "em",   "i",      "ins", "kbd", "mark", "q",    "s",    "samp",
    "small", "span", "strong", "sub", "sup", "time", "u",    "var",  "wbr",
};

/// The words HTML `markup` shows, read by HTML's tokenizer (web/html.zig): its text, its
/// character references read as HTML's, passing over the content of a hidden element
/// (`hidden_tags`), with a space where a tag parts words (`inline_tags`). Its white space
/// as written.
fn shown_words(alloc: std.mem.Allocator, markup: []const u8) ![]const u8 {
    assert(markup.len <= list_bytes_max);
    var words: std.ArrayList(u8) = .empty;
    var tokens = html_mod.Tokens.init(markup);
    var hidden: ?[]const u8 = null; // The hidden element whose content is being passed
    // Bounded: each token moves on through the markup
    while (tokens.next()) |token| switch (token) {
        .open => |tag| if (hidden == null) {
            if (html_mod.one_of(tag.name, &hidden_tags)) {
                hidden = tag.name;
            } else if (!html_mod.one_of(tag.name, &inline_tags)) {
                try words.append(alloc, ' ');
            }
        },
        .close => |name| if (hidden) |inside| {
            if (std.ascii.eqlIgnoreCase(name, inside)) hidden = null;
        } else if (!html_mod.one_of(name, &inline_tags)) {
            try words.append(alloc, ' ');
        },
        .text => |given| if (hidden == null) {
            try words.appendSlice(alloc, try html_mod.decoded(alloc, given, .text));
        },
    };
    return words.items;
}

/// What an entry's authors' names are written apart by, as a list of names is.
const authors_apart = ", ";

/// An item as its elements are read.
const Building = struct {
    title: std.ArrayList(u8) = .empty,
    /// Whether its title, summary and content are escaped markup (`escaped_markup`).
    title_escaped: bool = false,
    summary_escaped: bool = false,
    content_escaped: bool = false,
    /// RSS's `link`'s text, its address.
    link_text: std.ArrayList(u8) = .empty,
    author: std.ArrayList(u8) = .empty,
    summary: std.ArrayList(u8) = .empty,
    content: std.ArrayList(u8) = .empty,
    /// The text of the identifier being read, and the first ISBN among them.
    identifier: std.ArrayList(u8) = .empty,
    isbn: ?[]const u8 = null,
    /// Atom's `link` to the item's page, and to the catalog's page it leads to.
    alternate: ?[]const u8 = null,
    catalog: ?[]const u8 = null,
    /// Its complete entry (OPDS 1.2, 5.1), where it links one.
    complete: ?[]const u8 = null,
    /// The first book of each kind it carries.
    epub: ?Carried = null,
    pdf: ?Carried = null,
    /// Its cover's picture, small and whole (`pictured`).
    thumbnail: ?[]const u8 = null,
    picture: ?[]const u8 = null,

    /// A picture of the entry at `address`, of relation `rel` and media type
    /// `given_type`: kept as its cover, small (OPDS 1.2, 5.2.2: its thumbnail) or whole
    /// (its image), the first of each that's a JPEG or a PNG, as noface decodes them, by
    /// its type, or of no type said, its bytes telling. One given in the data URL scheme
    /// never comes here: no address to fetch (url.zig `resolve`).
    fn pictured(b: *Building, rel: []const u8, given_type: ?[]const u8, address: []const u8) void {
        assert(url.fetchable(address));
        const decoded = if (given_type) |t|
            media_type_is(t, "image/jpeg") or media_type_is(t, "image/png")
        else
            true;
        if (!decoded) return;
        const slot = if (std.mem.eql(u8, rel, image_rel ++ "/thumbnail"))
            &b.thumbnail
        else if (std.mem.eql(u8, rel, image_rel)) &b.picture else return;
        if (slot.* == null) slot.* = address;
        assert(slot.* != null);
    }

    /// An Atom `link` of relation `rel` and media type `given_type` to `address`: the
    /// item's page (`alternate`, the default); the catalog's page it leads to, the first
    /// of a catalog's feed's type (`page_type`) that isn't the entry's own or merely
    /// related (OPDS 1.2, 2.2); its complete entry, an alternate of a catalog's entry's
    /// type (`entry_type`; OPDS 1.2, 5.1), never a page of the catalog;
    /// or a book it carries, as an enclosure, or for free from a catalog (OPDS 1.2,
    /// 5.2.1: its acquisition, or open access, never bought, borrowed, sampled or
    /// subscribed to; an indirect acquisition's own type is a page's or a lock's, never
    /// a book's, so it's never taken for one, 5.3).
    /// A book it carries is kept with `name`, what the link names it.
    fn link(b: *Building, l: Link, name: []const u8) void {
        const rel = l.rel;
        const given_type = l.given_type;
        const address = l.address;
        assert(url.fetchable(address));
        const t = given_type orelse "";
        const own = std.mem.eql(u8, rel, "self") or std.mem.eql(u8, rel, "related");
        if (page_type(t) and !own and b.catalog == null) b.catalog = address;
        const alternate = std.mem.eql(u8, rel, "alternate");
        if (alternate and entry_type(t) and b.complete == null) b.complete = address;
        if (alternate and b.alternate == null) b.alternate = address;
        const free = std.mem.eql(u8, rel, "enclosure") or
            std.mem.eql(u8, rel, acquisition_rel) or
            std.mem.eql(u8, rel, acquisition_rel ++ "/open-access");
        if (free) b.offered(given_type, .{ .address = address, .name = name });
        if (std.mem.startsWith(u8, rel, image_rel)) b.pictured(rel, given_type, address);
        if (b.catalog) |catalog| assert(url.fetchable(catalog));
    }

    /// An identifier read whole: kept as the item's ISBN when it's the first that's one
    /// (`isbn_of`), else passed over; the next one read from empty.
    fn identified(b: *Building, alloc: std.mem.Allocator) !void {
        assert(b.identifier.items.len <= list_bytes_max);
        if (b.isbn == null) b.isbn = try isbn_of(alloc, b.identifier.items);
        b.identifier.clearRetainingCapacity();
        assert(b.identifier.items.len == 0);
    }

    /// An RSS enclosure, its address in attribute `name`: read as a book offered.
    fn carried(
        b: *Building,
        alloc: std.mem.Allocator,
        attributes: []const u8,
        name: []const u8,
        base: []const u8,
    ) !void {
        assert(url.fetchable(base));
        assert(name.len > 0);
        const given = xml.attribute(attributes, name) orelse return;
        const address = try url.resolve(alloc, base, try xml.decoded(alloc, given)) orelse
            return;
        b.offered(xml.attribute(attributes, "type"), .{ .address = address, .name = "" });
    }

    /// A file offered at `address`, of media type `given_type` when it says: kept as the
    /// first of its kind when it's a book noface opens (`book_kind`), else passed over.
    fn offered(b: *Building, given_type: ?[]const u8, file: Carried) void {
        assert(url.fetchable(file.address));
        const kind = book_kind(given_type, file.address) orelse return;
        const slot = switch (kind) {
            .epub => &b.epub,
            .pdf => &b.pdf,
        };
        if (slot.* == null) slot.* = file;
        assert(slot.* != null);
    }

    /// The item, its text decoded: null for one with nowhere to go. Its file is its
    /// first EPUB, else its first PDF, as an EPUB is laid out for the screen it's read on.
    fn made(b: Building, alloc: std.mem.Allocator) !?Item {
        var address: ?[]const u8 = b.alternate;
        if (address == null and b.link_text.items.len > 0) {
            const given = try one_line(alloc, b.link_text.items);
            if (url.fetchable(given)) address = given;
        }
        const carried_file = b.epub orelse b.pdf;
        const file = if (carried_file) |f| f.address else null;
        const where = address orelse file orelse b.catalog orelse return null;
        assert(url.fetchable(where));
        const title = try words_of(alloc, b.title.items, b.title_escaped);
        assert(title.len <= b.title.items.len);
        const summarized = b.summary.items.len > 0;
        const about = if (summarized) b.summary.items else b.content.items;
        const about_escaped = if (summarized) b.summary_escaped else b.content_escaped;
        return .{
            .address = where,
            .title = title,
            .file = file,
            .file_name = if (carried_file) |f| f.name else "",
            .author = try one_line(alloc, b.author.items),
            .summary = try words_of(alloc, about, about_escaped),
            .isbn = b.isbn,
            .catalog = b.catalog,
            .complete = b.complete,
            .cover = b.thumbnail orelse b.picture,
        };
    }
};

/// An Atom link of an item's: its relation, its media type when it says, and where.
const Link = struct { rel: []const u8, given_type: ?[]const u8, address: []const u8 };

/// A book an item carries: where, and what its link names it, empty when it doesn't.
const Carried = struct { address: []const u8, name: []const u8 };

/// Atom's media type (RFC 4287, 7).
const atom_type = "application/atom+xml";
/// The relation of a link to an OPDS catalog's book, and the start of each of its kinds
/// (OPDS 1.2, 5.2.1).
const acquisition_rel = "http://opds-spec.org/acquisition";
/// The relation of a link to a picture of an OPDS catalog's book, and the start of its
/// thumbnail's (OPDS 1.2, 5.2.2).
const image_rel = "http://opds-spec.org/image";

/// Whether relation `rel` is an acquisition's, of any kind (OPDS 1.2, 5.2.1).
fn acquisition(rel: []const u8) bool {
    return std.mem.startsWith(u8, rel, acquisition_rel);
}

/// Whether media type `given` is an OPDS catalog's: Atom's, its `profile` parameter
/// "opds-catalog" (OPDS 1.2, 7.1.2), as servers write it on every link to a catalog's
/// page. Only a hint, as the spec says, read from the feed itself: noface's fetches give
/// no page's type.
fn catalog_type(given: []const u8) bool {
    assert(atom_type.len > 0);
    if (!media_type_is(given, atom_type)) return false;
    const profile = parameter(given, "profile") orelse return false;
    assert(given.len > atom_type.len); // The type, then its parameter
    return std.mem.eql(u8, profile, "opds-catalog");
}

/// Whether media type `given` is a catalog's page's: a catalog's (`catalog_type`) that
/// is a feed, its `type` parameter "feed" or none (RFC 5023, 12), never an entry's
/// (`entry_type`).
fn page_type(given: []const u8) bool {
    return catalog_type(given) and !entry_type(given);
}

/// Whether media type `given` is a catalog's entry document's, a complete entry (OPDS
/// 1.2, 5.1, 7.1.2): a catalog's (`catalog_type`), its `type` parameter "entry" (RFC
/// 5023, 12).
fn entry_type(given: []const u8) bool {
    if (!catalog_type(given)) return false;
    const document = parameter(given, "type") orelse return false;
    assert(document.len < given.len);
    return std.ascii.eqlIgnoreCase(document, "entry");
}

/// The value media type `given` gives its parameter `name`, in any case, its quotes
/// taken off (RFC 6838, 4.3; RFC 2045, 5.1): null for none.
fn parameter(given: []const u8, name: []const u8) ?[]const u8 {
    assert(name.len > 0);
    var parameters = std.mem.splitScalar(u8, given, ';');
    _ = parameters.first(); // The type itself
    while (parameters.next()) |each| {
        const bare = std.mem.trim(u8, each, xml.whitespace);
        const equals = std.mem.indexOfScalar(u8, bare, '=') orelse continue;
        const named = std.mem.trim(u8, bare[0..equals], xml.whitespace);
        if (!std.ascii.eqlIgnoreCase(named, name)) continue;
        const value = std.mem.trim(u8, bare[equals + 1 ..], xml.whitespace ++ "\"");
        assert(value.len < given.len);
        return value;
    }
    return null;
}

/// The feed a page at `base` names in its head (the RSS Autodiscovery spec; HTML, the
/// `link` element, `rel` a set of tokens holding "alternate"): the first `link` there of
/// RSS's, Atom's or RDF's media type, made whole against `base`. Null for none, the
/// page's `body` or the end of its `head` ending the looking. The page read as HTML
/// reads it (web/html.zig): a script's text holds no link, attribute names match in
/// any case, and an address's references are read as an attribute's are.
pub fn linked(alloc: std.mem.Allocator, page: []const u8, base: []const u8) !?[]const u8 {
    assert(url.fetchable(base));
    assert(page.len <= list_bytes_max);
    var tokens = html_mod.Tokens.init(xml.without_mark(page));
    // Bounded: each token moves on through the page
    while (tokens.next()) |token| switch (token) {
        .open => |tag| {
            if (std.ascii.eqlIgnoreCase(tag.name, "body")) return null;
            if (!std.ascii.eqlIgnoreCase(tag.name, "link")) continue;
            const rel = html_mod.attribute(tag.attributes, "rel") orelse continue;
            if (!holds_token(rel, "alternate")) continue;
            const given = html_mod.attribute(tag.attributes, "type") orelse continue;
            if (!feed_type(given)) continue;
            const href = html_mod.attribute(tag.attributes, "href") orelse continue;
            const address = try html_mod.decoded(alloc, href, .attribute);
            return try url.resolve(alloc, base, address) orelse continue;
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
pub fn holds_token(rel: []const u8, wanted: []const u8) bool {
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
    for (feed_types) |feed_media_type| {
        if (media_type_is(given, feed_media_type)) return true;
    }
    assert(given.len > 0 or !media_type_is(given, feed_types[0]));
    return false;
}

/// Whether media type `given` is `wanted`, its parameters aside, in any case (RFC 6838,
/// 4.2: names are matched without regard to case).
pub fn media_type_is(given: []const u8, wanted: []const u8) bool {
    assert(wanted.len > 0);
    assert(std.mem.indexOfScalar(u8, wanted, ';') == null); // A bare type
    const end = std.mem.indexOfScalar(u8, given, ';') orelse given.len;
    const bare = std.mem.trim(u8, given[0..end], xml.whitespace);
    return std.ascii.eqlIgnoreCase(bare, wanted);
}

/// The books noface opens, as a list or a catalog offers them.
const BookKind = enum { epub, pdf };

/// Which book noface opens a file of media type `given` (its `type`, when it says) at
/// `address` is: an EPUB or a PDF, by its type, or by its name's extension when it gives
/// none. Null for any other: a podcast's audio, a post's picture, are never fetched.
fn book_kind(given: ?[]const u8, address: []const u8) ?BookKind {
    assert(url.fetchable(address));
    const books = [_]struct { kind: BookKind, media_type: []const u8, extension: []const u8 }{
        .{ .kind = .epub, .media_type = "application/epub+zip", .extension = ".epub" },
        .{ .kind = .pdf, .media_type = "application/pdf", .extension = ".pdf" },
    };
    const path_end = std.mem.indexOfAny(u8, address, "?#") orelse address.len;
    const path = address[0..path_end];
    assert(path.len <= address.len);
    for (books) |book| {
        if (given) |media_type| {
            if (media_type_is(media_type, book.media_type)) return book.kind;
        } else if (std.ascii.endsWithIgnoreCase(path, book.extension)) {
            return book.kind;
        }
    }
    return null;
}

/// The ISBN an identifier names, its digits alone (and a check character X): a URN of
/// the ISBN namespace (RFC 3187, 2: "urn:isbn:", its letters of either case), its
/// number of 10 or 13 digits with its hyphens or spaces, its check digit right (ISO
/// 2108: of ten, weights 10 down to 1 summing to a multiple of 11; of thirteen, weights
/// 1 and 3 by turns summing to a multiple of 10). Null for any other identifier.
fn isbn_of(alloc: std.mem.Allocator, identifier: []const u8) !?[]const u8 {
    assert(identifier.len <= list_bytes_max);
    const urn = "urn:isbn:";
    const given = std.mem.trim(u8, identifier, xml.whitespace);
    if (given.len < urn.len or !std.ascii.eqlIgnoreCase(given[0..urn.len], urn)) return null;
    var digits: [isbn13_len]u8 = undefined;
    var count: u32 = 0;
    for (given[urn.len..]) |c| {
        if (c == '-' or c == ' ') continue;
        if (count == digits.len) return null;
        const check_x = count == isbn10_len - 1 and (c == 'X' or c == 'x');
        if (!std.ascii.isDigit(c) and !check_x) return null;
        digits[count] = std.ascii.toUpper(c);
        count += 1;
    }
    const number = digits[0..count];
    const right = switch (count) {
        isbn10_len => isbn10_checked(number),
        isbn13_len => isbn13_checked(number),
        else => false,
    };
    if (!right) return null;
    const kept = try alloc.dupe(u8, number);
    assert(kept.len == isbn10_len or kept.len == isbn13_len);
    return kept;
}

/// An ISBN's lengths in digits (ISO 2108), the longer an item's ISBN's most.
const isbn10_len = 10;
const isbn13_len = 13;
pub const isbn_len_max = isbn13_len;

/// Whether a ten-digit ISBN's check digit is right: X stands for ten, last only.
fn isbn10_checked(number: []const u8) bool {
    assert(number.len == isbn10_len);
    const modulus = 11;
    const ten = 10;
    var sum: u32 = 0;
    for (number, 0..) |c, i| {
        const value: u32 = if (c == 'X') ten else c - '0';
        if (c == 'X') assert(i == isbn10_len - 1);
        sum += value * @as(u32, @intCast(isbn10_len - i));
    }
    return sum % modulus == 0;
}

/// Whether a thirteen-digit ISBN's check digit is right.
fn isbn13_checked(number: []const u8) bool {
    assert(number.len == isbn13_len);
    const modulus = 10;
    const odd_weight = 3;
    var sum: u32 = 0;
    for (number, 0..) |c, i| {
        if (!std.ascii.isDigit(c)) return false; // X is a ten-digit ISBN's alone
        const weight: u32 = if (i % 2 == 0) 1 else odd_weight;
        sum += weight * (c - '0');
    }
    const digit_max = 9;
    assert(sum <= odd_weight * digit_max * isbn13_len); // Each digit weighed
    return sum % modulus == 0;
}

/// `text` with its entities decoded (CDATA kept as written), one line (`spaced`).
fn one_line(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    assert(text.len <= list_bytes_max);
    var decoded: std.ArrayList(u8) = .empty;
    try xml.decode(&decoded, alloc, text);
    return spaced(alloc, decoded.items);
}

/// `text` with its white space each run one space, trimmed.
fn spaced(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var line: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, text, xml.whitespace);
    while (words.next()) |word| {
        if (line.items.len > 0) try line.append(alloc, ' ');
        try line.appendSlice(alloc, word);
    }
    assert(line.items.len <= text.len);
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

test "a feed in ISO-8859-1, as its XML declaration says, keeps its accented letters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // "Café" in Latin-1: é is E9 (WHATWG Encoding, windows-1252)
    const rss = "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><rss version=\"2.0\">" ++
        "<channel><title>Caf\xe9</title><item><title>\xc0 la gare</title>" ++
        "<link>https://s.org/a</link></item></channel></rss>";
    const feed = (try read(arena.allocator(), rss, "https://s.org/rss")).?;
    try std.testing.expectEqualStrings("Caf\u{e9}", feed.title);
    try std.testing.expectEqualStrings("\u{c0} la gare", feed.items[0].title);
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

test "a page's own feed is found as HTML reads the page, never as XML would" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A script's text is no markup (HTML 13.2.5.4); attribute names match in any case
    // (13.2.5.33); in an attribute, `&copy=` is no reference (13.2.5.73) and `&amp;` one
    const page =
        \\<!DOCTYPE html><html><head>
        \\<script>document.write('<link rel="alternate" type="application/rss+xml"
        \\ href="/fake">')</script>
        \\<LINK REL=alternate TYPE="application/atom+xml" HREF="/feed?a=1&copy=2&amp;b=3">
        \\</head><body></body></html>
    ;
    const found = (try linked(alloc, page, "https://blog.org/")).?;
    try std.testing.expectEqualStrings("https://blog.org/feed?a=1&copy=2&b=3", found);
}

test "a catalog's root lists its sections by their links, and says how it's searched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Shaped as a big free library's root is: sections, a search, and its own links
    const root =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<feed xmlns="http://www.w3.org/2005/Atom" xmlns:opds="http://opds-spec.org/">
        \\<id>urn:x</id><title>A Free Library</title>
        \\<link rel="self" type="application/atom+xml;profile=opds-catalog;kind=navigation"
        \\ href="/opds/"/>
        \\<link rel="search" type="application/opensearchdescription+xml" href="/osd.xml"/>
        \\<link rel="next" href="/opds/?page=2"/>
        \\<entry><title>Most read</title><content type="text">The books read most.</content>
        \\<link rel="subsection" type="application/atom+xml;profile=opds-catalog"
        \\ href="popular"/></entry>
        \\<entry><title>New</title>
        \\<link type="application/atom+xml; profile=opds-catalog; kind=acquisition"
        \\ rel="related" href="/related"/>
        \\<link rel="http://opds-spec.org/sort/new" type="application/atom+xml;profile=opds-catalog"
        \\ href="/opds/new"/></entry>
        \\</feed>
    ;
    const feed = (try read(arena.allocator(), root, "https://lib.example/opds/")).?;
    try std.testing.expectEqual(Kind.opds, feed.kind);
    try std.testing.expectEqualStrings("A Free Library", feed.title);
    try std.testing.expectEqual(@as(usize, 2), feed.items.len);
    const popular = feed.items[0];
    try std.testing.expectEqualStrings("https://lib.example/opds/popular", popular.catalog.?);
    try std.testing.expectEqualStrings(popular.catalog.?, popular.address);
    try std.testing.expectEqualStrings("The books read most.", popular.summary);
    try std.testing.expectEqual(null, popular.file);
    // Merely related: not where it leads
    try std.testing.expectEqualStrings("https://lib.example/opds/new", feed.items[1].catalog.?);
    try std.testing.expectEqualStrings("https://lib.example/osd.xml", feed.search.?.description);
    try std.testing.expectEqualStrings("https://lib.example/opds/?page=2", feed.next.?);
    try std.testing.expectEqual(null, feed.previous);
}

test "a catalog's books are read with their author, summary, and an EPUB given free" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const books =
        \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Most read</title>
        \\<link rel="prev" href="/opds/popular?page=1"/>
        \\<entry><title>A Long Novel</title><author><name>An  Author</name>
        \\<uri>https://lib.example/a</uri></author>
        \\<summary>What it's about.</summary><content type="text">Not this.</content>
        \\<link rel="http://opds-spec.org/image/thumbnail" type="image/png"
        \\ href="data:image/png;base64,iVBOR"/>
        \\<link rel="http://opds-spec.org/image" type="image/gif" href="/cover.gif"/>
        \\<link rel="http://opds-spec.org/image" type="image/jpeg" href="/cover.jpg"/>
        \\<link rel="http://opds-spec.org/acquisition/buy" type="application/epub+zip"
        \\ href="/buy.epub"/>
        \\<link rel="http://opds-spec.org/acquisition" type="application/pdf" href="/b.pdf"/>
        \\<link rel="http://opds-spec.org/acquisition/open-access"
        \\ type="application/epub+zip" href="/b.epub" title=" EPUB3 &amp;
        \\ images"/>
        \\</entry>
        \\<entry><title>Only Sold</title><content type="html">&lt;p&gt;Markup</content>
        \\<link rel="http://opds-spec.org/acquisition/borrow" type="application/epub+zip"
        \\ href="/borrow.epub"/>
        \\<link rel="http://opds-spec.org/acquisition/sample" type="application/epub+zip"
        \\ href="/sample.epub"/>
        \\<link rel="http://opds-spec.org/acquisition" type="text/html" href="/indirect"/>
        \\<link rel="alternate" type="text/html" href="/sold"/></entry>
        \\</feed>
    ;
    const feed = (try read(arena.allocator(), books, "https://lib.example/opds/popular?page=2")).?;
    try std.testing.expectEqual(Kind.opds, feed.kind); // By its acquisitions alone
    try std.testing.expectEqualStrings("https://lib.example/opds/popular?page=1", feed.previous.?);
    const novel = feed.items[0];
    try std.testing.expectEqualStrings("An Author", novel.author);
    try std.testing.expectEqualStrings("What it's about.", novel.summary);
    try std.testing.expectEqualStrings("https://lib.example/b.epub", novel.file.?);
    try std.testing.expectEqualStrings(novel.file.?, novel.address); // No page of its own
    try std.testing.expectEqualStrings("EPUB3 & images", novel.file_name); // One line
    // Its thumbnail a data URL, its first image a GIF: its JPEG image its cover
    try std.testing.expectEqualStrings("https://lib.example/cover.jpg", novel.cover.?);
    const sold = feed.items[1];
    try std.testing.expectEqual(null, sold.file);
    try std.testing.expectEqualStrings("", sold.file_name);
    try std.testing.expectEqual(null, sold.catalog);
    try std.testing.expectEqualStrings("Markup", sold.summary); // Its words out of its markup
    try std.testing.expectEqualStrings("https://lib.example/sold", sold.address);
}

test "an entry offers its file, never a page it leads to, a book's editions or sections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Shaped as Project Gutenberg's list is: a book an entry leading to its editions' page
    const section = "<link type=\"application/atom+xml;profile=opds-catalog\" " ++
        "rel=\"subsection\" href=\"/s\"/>";
    const list = "<feed><title>Popular</title><link rel=\"self\" href=\"/p\"/>" ++
        "<link rel=\"start\" href=\"/opds/\"/><entry><title>A Book</title>" ++
        "<content type=\"text\">An Author</content>" ++ section ++ "</entry>" ++
        "<entry><title>Poems</title><link rel=\"subsection\" href=\"/n\" " ++
        "type=\"application/atom+xml; profile=opds-catalog; kind=navigation\"/></entry>" ++
        "<entry><title>Given</title><link rel=\"http://opds-spec.org/acquisition\" " ++
        "type=\"application/epub+zip\" href=\"/g.epub\"/>" ++
        "<link rel=\"http://opds-spec.org/image\" type=\"image/jpeg\" href=\"/g.jpg\"/>" ++
        "<link rel=\"http://opds-spec.org/image/thumbnail\" href=\"/g-small.png\"/>" ++
        "</entry></feed>";
    const books = (try read(alloc, list, "https://lib.example/p")).?;
    try std.testing.expectEqual(Offer.none, books.offered(0)); // Its page opened instead
    try std.testing.expectEqualStrings("https://lib.example/s", books.items[0].catalog.?);
    try std.testing.expectEqualStrings("An Author", books.items[0].summary);
    try std.testing.expectEqual(Offer.none, books.offered(1));
    try std.testing.expectEqualStrings("https://lib.example/g.epub", books.offered(2).file);
    // Its thumbnail its cover before its whole picture, its type unsaid
    try std.testing.expectEqualStrings("https://lib.example/g-small.png", books.items[2].cover.?);
}

test "an entry's XHTML content is read as its words, its paragraphs apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const books =
        \\<feed xmlns="http://www.w3.org/2005/Atom"><title>A book</title>
        \\<entry><title>An Edition</title><content type="xhtml">
        \\<div xmlns="http://www.w3.org/1999/xhtml"><p>Without its pictures.</p><p>Note:
        \\ <a href="/elsewhere">another</a> edition.</p></div></content>
        \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
        \\ href="/e.epub"/></entry>
        \\</feed>
    ;
    const feed = (try read(arena.allocator(), books, "https://lib.example/opds/1")).?;
    const edition = feed.items[0];
    const words = "Without its pictures. Note: another edition.";
    try std.testing.expectEqualStrings(words, edition.summary);
    try std.testing.expectEqualStrings("An Edition", edition.title);
}

test "a blog's Atom feed linking itself is no catalog, and a list's book is its EPUB" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const blog =
        \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Blog</title>
        \\<link rel="self" type="application/atom+xml" href="https://b.org/feed"/>
        \\<entry><title>Post</title><link href="https://b.org/1"/>
        \\<link rel="enclosure" type="application/pdf" href="https://b.org/1.pdf"/>
        \\<link rel="enclosure" type="application/epub+zip" href="https://b.org/1.epub"/>
        \\</entry></feed>
    ;
    const feed = (try read(arena.allocator(), blog, "https://b.org/feed")).?;
    try std.testing.expectEqual(Kind.atom, feed.kind);
    try std.testing.expectEqual(null, feed.next);
    try std.testing.expectEqual(null, feed.search);
    try std.testing.expectEqualStrings("https://b.org/1.epub", feed.items[0].file.?);
    try std.testing.expectEqualStrings("", feed.items[0].author);
}

test "a catalog's book's ISBN is read from its Dublin Core identifier, its check digit right" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const books =
        \\<feed xmlns="http://www.w3.org/2005/Atom" xmlns:dc="http://purl.org/dc/terms/">
        \\<title>New</title>
        \\<entry><title>Ten</title><id>urn:isbn:0306406152</id>
        \\<dc:identifier>urn:uuid:6e8bc430-9c3a-11d9-9669-0800200c9a66</dc:identifier>
        \\<dc:identifier>URN:ISBN:0-8044-2957-X</dc:identifier>
        \\<dc:identifier>urn:isbn:978-0-306-40615-7</dc:identifier>
        \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
        \\ href="/t.epub"/></entry>
        \\<entry><title>Thirteen</title>
        \\<dcterms:identifier>urn:isbn:978-0-306-40615-7</dcterms:identifier>
        \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
        \\ href="/h.epub"/></entry>
        \\<entry><title>Wrong</title><dc:identifier>urn:isbn:978-0-306-40615-8</dc:identifier>
        \\<dc:identifier>urn:isbn:12345</dc:identifier>
        \\<dc:identifier>isbn 9780306406157</dc:identifier>
        \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
        \\ href="/w.epub"/></entry>
        \\</feed>
    ;
    const feed = (try read(arena.allocator(), books, "https://lib.example/opds/new")).?;
    try std.testing.expectEqual(@as(usize, 3), feed.items.len);
    // Its Atom id passed over, its first ISBN among its identifiers kept
    try std.testing.expectEqualStrings("080442957X", feed.items[0].isbn.?);
    try std.testing.expectEqualStrings("9780306406157", feed.items[1].isbn.?);
    try std.testing.expectEqual(null, feed.items[2].isbn); // A wrong check digit, too short
    try std.testing.expectEqualStrings("Thirteen", feed.items[1].title);
}

test "a book of two authors, each its own Atom author, names both apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // As Calibre's content server and others write a book of two authors (RFC 4287,
    // 4.1.2: an entry has any number of atom:author elements)
    const books =
        \\<feed xmlns="http://www.w3.org/2005/Atom"><title>New</title>
        \\<entry><title>Good Omens</title>
        \\<author><name>Terry Pratchett</name></author>
        \\<author><name>Neil Gaiman</name></author>
        \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
        \\ href="/g.epub"/></entry></feed>
    ;
    const feed = (try read(arena.allocator(), books, "https://lib.example/opds/new")).?;
    const both = "Terry Pratchett" ++ authors_apart ++ "Neil Gaiman";
    try std.testing.expectEqualStrings(both, feed.items[0].author);
}

test "an entry's source, the feed it's copied from, gives none of the entry's own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // RFC 4287, 4.2.11: a source's author, title and links are the source feed's
    const books =
        \\<feed xmlns="http://www.w3.org/2005/Atom"><title>New</title>
        \\<entry><title>Good Omens</title>
        \\<author><name>Terry Pratchett</name></author>
        \\<source><title>Elsewhere</title><author><name>A Curator</name></author>
        \\<link rel="alternate" href="/elsewhere"/></source>
        \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
        \\ href="/g.epub"/></entry></feed>
    ;
    const feed = (try read(arena.allocator(), books, "https://lib.example/opds/new")).?;
    try std.testing.expectEqual(@as(usize, 1), feed.items.len);
    try std.testing.expectEqualStrings("Terry Pratchett", feed.items[0].author);
    try std.testing.expectEqualStrings("Good Omens", feed.items[0].title);
    try std.testing.expectEqualStrings("https://lib.example/g.epub", feed.items[0].address);
}

test "a navigation feed's sections, below the root, offer no Download" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Shaped as Calibre's "By Author" page is: below the root, its links' type a feed's
    // (RFC 5023, 12: type=feed) without OPDS's kind. An entry of no acquisition link
    // is a section (OPDS 1.2, 2.1): its page opened, never its first book got
    const authors =
        \\<feed xmlns="http://www.w3.org/2005/Atom"><title>By Author</title>
        \\<link rel="self" type="application/atom+xml;type=feed;profile=opds-catalog"
        \\ href="/opds/navcatalog/4e617574686f7273"/>
        \\<link rel="start" type="application/atom+xml;type=feed;profile=opds-catalog"
        \\ href="/opds"/>
        \\<entry><title>Ann Writer</title><content type="text">12 books</content>
        \\<link type="application/atom+xml;type=feed;profile=opds-catalog"
        \\ href="/opds/category/authors/1"/></entry></feed>
    ;
    const base = "https://lib.example/opds/navcatalog/4e617574686f7273";
    const feed = (try read(arena.allocator(), authors, base)).?;
    try std.testing.expectEqual(Offer.none, feed.offered(0));
    const page = "https://lib.example/opds/category/authors/1";
    try std.testing.expectEqualStrings(page, feed.items[0].catalog.?);
}

test "an Atom text of escaped markup is read as its words; a text media type's content, as text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // RFC 4287, 3.1.1.2 (html), 4.1.3.3 (a media type starting "text/")
    const books =
        \\<feed xmlns="http://www.w3.org/2005/Atom"><title type="html">New &amp;amp; Noted</title>
        \\<entry><title type="html">&lt;i&gt;Marked&lt;/i&gt; Up</title>
        \\<content type="text/plain">Plain words.</content>
        \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
        \\ href="/m.epub"/></entry>
        \\<entry><title>Kept &lt;as&gt; written</title>
        \\<summary type="text/html">&lt;p&gt;One&lt;/p&gt;&lt;p&gt;Two&lt;/p&gt;</summary>
        \\<content type="application/octet-stream">AAAA</content>
        \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
        \\ href="/k.epub"/></entry></feed>
    ;
    const feed = (try read(arena.allocator(), books, "https://lib.example/opds/new")).?;
    try std.testing.expectEqualStrings("New & Noted", feed.title);
    try std.testing.expectEqualStrings("Marked Up", feed.items[0].title);
    try std.testing.expectEqualStrings("Plain words.", feed.items[0].summary);
    try std.testing.expectEqualStrings("Kept <as> written", feed.items[1].title);
    try std.testing.expectEqualStrings("One Two", feed.items[1].summary);
}

test "an escaped markup's words are read as HTML reads them, never as XML" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cases = [_][2][]const u8{
        // A `<` starting no tag is text (HTML 13.2.5.6), its words after it kept
        .{ "5 &lt; 6 and more", "5 < 6 and more" },
        .{ "a &lt; b, c &gt; d", "a < b, c > d" },
        // A script's and a style's content are never shown (HTML 15.3.1)
        .{ "&lt;style&gt;p { color: red }&lt;/style&gt;Words" ++
            "&lt;script&gt;x(1 &lt; 2)&lt;/script&gt;", "Words" },
        // An inline element parts no word; a break and a block do
        .{ "W&lt;i&gt;or&lt;/i&gt;d", "Word" },
        .{ "One&lt;br&gt;Two&lt;div&gt;Three&lt;/div&gt;", "One Two Three" },
        // HTML's references, its names written without a `;` among them, and a literal
        // `<b>` written as references twice over
        .{ "Caf&amp;eacute; &amp;copy 2026", "Caf\u{e9} \u{a9} 2026" },
        .{ "&amp;lt;b&amp;gt;", "<b>" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], try words_of(alloc, case[0], true));
    }
}

test "a partial entry whose book is in its complete entry offers that entry to get" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // OPDS 1.2, 5.1: its acquisitions left to its complete entry, linked as an alternate
    // of an entry's type: an entry document (RFC 4287, 2), never a page of the catalog
    const list =
        \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Books</title>
        \\<entry><title>A Book</title>
        \\<link rel="alternate" type="application/atom+xml;type=entry;profile=opds-catalog"
        \\ href="/opds/entry/1"/></entry></feed>
    ;
    const feed = (try read(alloc, list, "https://lib.example/opds/books")).?;
    try std.testing.expectEqual(null, feed.items[0].catalog);
    try std.testing.expectEqualStrings("https://lib.example/opds/entry/1", feed.offered(0).entry);
    const complete =
        \\<?xml version="1.0"?><entry xmlns="http://www.w3.org/2005/Atom"><title>A Book</title>
        \\<link rel="self" type="application/atom+xml;type=entry;profile=opds-catalog"
        \\ href="/opds/entry/1"/>
        \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
        \\ href="/files/1.epub"/></entry>
    ;
    const entry = (try read(alloc, complete, "https://lib.example/opds/entry/1")).?;
    try std.testing.expectEqual(Kind.opds, entry.kind);
    try std.testing.expectEqual(@as(usize, 1), entry.items.len);
    try std.testing.expectEqualStrings("https://lib.example/files/1.epub", entry.offered(0).file);
    try std.testing.expectEqual(null, entry.items[0].complete); // Its own, never offered
}
