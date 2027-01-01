//! The article a web page holds, read from its HTML as a browser's reader view finds it, and
//! written as the XHTML an EPUB's chapter holds (web/article_book.zig), with its pictures.
//! One walk (`Walk`) goes over the page twice, numbering its elements alike: to score them
//! (`score`), then to write the best container and the siblings near it (`write`).
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");
const encoding = @import("../text/encoding.zig");
const html_mod = @import("html.zig");
const url = @import("url.zig");

/// The largest page read, as fetched and as read into UTF-8: past any article's HTML, scripts
/// and all.
pub const page_bytes_max = 8 << 20;
/// The deepest elements are nested, as a browser nests them at most (Blink's own limit): past
/// it, an element's content counts toward the element at this depth.
const depth_max = 512;
/// The most pictures an article keeps: past any article's own.
pub const pictures_max = 256;
/// The fewest characters a paragraph has to count toward its container's score, as reader views
/// count them: shorter ones are captions, buttons and bylines.
const paragraph_chars_least = 25;
/// A paragraph's score for its length: a point a hundred characters, three at most.
const chars_per_point = 100;
const length_points_max = 3;
/// A sibling of the best container is taken with it when it scores this share of it.
const sibling_share = 0.2;
/// The least of that share: half of what one likely word gives a score.
const sibling_score_least = class_weight / 2;
/// A paragraph beside the best container is its prose with as many characters as three that count.
const sibling_prose_chars_least = 3 * paragraph_chars_least;
/// And with less of them in links than this share: one of more is a list of links.
const sibling_link_share_limit = 0.25;

/// What reading a page gives, in the memory it was read into, its `site` in the page's
/// address.
pub const Article = struct {
    title: []const u8,
    /// Empty when the page doesn't say.
    author: []const u8,
    site: []const u8,
    /// Empty when the page doesn't say.
    language: []const u8,
    /// XHTML, the content of a `body`.
    body: []const u8,
    /// The addresses of those the XHTML shows, each kept under its `picture_name`.
    pictures: []const []const u8,
};

const picture_folder = "pictures/";
/// The longest picture name (`picture_name`).
pub const picture_name_bytes_max = picture_folder.len +
    std.fmt.count("{d}", .{std.math.maxInt(u32)});

/// The name picture `index` of an article is kept under in its book, its kind told by its bytes
/// as the book is made.
pub fn picture_name(buffer: *[picture_name_bytes_max]u8, index: u32) []const u8 {
    assert(index < pictures_max);
    buffer[0..picture_folder.len].* = picture_folder.*;
    const digits = std.fmt.printInt(buffer[picture_folder.len..], index, 10, .lower, .{});
    return buffer[0 .. picture_folder.len + digits];
}

/// The index of the picture kept under `name` (`picture_name`): null for a name that is no
/// picture's, or one written another way ("pictures/01").
pub fn picture_index(name: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, name, picture_folder)) return null;
    const digits = name[picture_folder.len..];
    const index = std.fmt.parseInt(u32, digits, 10) catch return null;
    if (index >= pictures_max) return null;
    var buffer: [picture_name_bytes_max]u8 = undefined;
    if (!std.mem.eql(u8, picture_name(&buffer, index), name)) return null;
    return index;
}

/// The article in `page`, the page at `page_url`, read into `alloc` in the encoding its `meta`
/// declares, or UTF-8: null for a page whose content has no text at all.
pub fn read(alloc: std.mem.Allocator, page: []const u8, page_url: []const u8) !?Article {
    assert(url.fetchable(page_url));
    const declared = encoding.of(page, html_mod.declared_encoding(page));
    const html = try encoding.utf8(alloc, page, declared, page_bytes_max);
    const scores = try score(alloc, html);
    const best = chosen(scores) orelse return null;
    var out: Out = .{ .alloc = alloc, .page_url = page_url };
    try write(&out, html, scores, best);
    if (out.text_chars == 0) return null;
    const head = try head_of(alloc, html);
    const site = url.host(page_url);
    assert(out.pictures.items.len <= pictures_max);
    return .{
        .title = if (head.title.len > 0) head.title else site,
        .author = head.author,
        .site = site,
        .language = head.language,
        .body = out.xhtml.items,
        .pictures = out.pictures.items,
    };
}

/// What an element is, as the walk reads it.
const Kind = enum {
    /// Its content never read: scripts, styling, forms, and the page's own furniture.
    skipped,
    /// Takes no content and no closing tag (`<br>`, `<img>`).
    empty,
    /// Holds a paragraph's text, scored for its container (`p`, `pre`, `td`).
    paragraph,
    /// Holds blocks and text: whatever else.
    container,
};

const skipped_tags = [_][]const u8{
    "script",   "style",  "noscript", "template", "iframe", "object",  "embed",
    "nav",      "header", "footer",   "aside",    "form",   "button",  "select",
    "textarea", "input",  "label",    "menu",     "dialog", "canvas",  "video",
    "audio",    "svg",    "math",     "head",     "title",  "noembed", "noframes",
};
const empty_tags = [_][]const u8{
    "area", "base", "br", "col", "hr", "img", "link", "meta", "param", "source", "track", "wbr",
};
const paragraph_tags = [_][]const u8{ "p", "pre", "td", "blockquote" };

const one_of = html_mod.one_of;

fn kind_of(name: []const u8) Kind {
    if (one_of(name, &skipped_tags)) return .skipped;
    if (one_of(name, &empty_tags)) return .empty;
    if (one_of(name, &paragraph_tags)) return .paragraph;
    return .container;
}

/// The words of a class or id that say an element is no part of an article, and those
/// that say it is: matched against each word of its `class` and `id`.
const unlikely_words = [_][]const u8{
    "comment",  "comments", "sidebar",    "share",       "sharing", "social",
    "related",  "promo",    "newsletter", "subscribe",   "footer",  "nav",
    "navbar",   "menu",     "breadcrumb", "breadcrumbs", "cookie",  "banner",
    "advert",   "ad",       "ads",        "sponsor",     "popup",   "modal",
    "masthead", "toolbar",  "pagination", "widget",
};
const likely_words = [_][]const u8{
    "article", "content", "post", "entry", "main", "body", "text", "story", "prose",
};

/// How a word of an element's class or id weighs on its score: down for a word unlikely
/// in an article, up for a likely one. An element weighed down by it is dropped.
const class_weight = 25;

fn weight_of(attributes: []const u8) i32 {
    assert(attributes.len <= page_bytes_max);
    var weight: i32 = 0;
    for ([_][]const u8{ "class", "id" }) |name| {
        const value = html_mod.attribute(attributes, name) orelse continue;
        var words = std.mem.tokenizeAny(u8, value, " \t\r\n-_");
        while (words.next()) |word| {
            if (one_of(word, &unlikely_words)) weight -= class_weight;
            if (one_of(word, &likely_words)) weight += class_weight;
        }
    }
    assert(@rem(weight, class_weight) == 0);
    return weight;
}

/// The weight a container starts with by its tag, as reader views weigh them: blocks that hold
/// prose up, lists and headings down.
fn start_score(name: []const u8) i32 {
    if (one_of(name, &.{ "div", "article", "main", "section" })) return 5;
    if (one_of(name, &.{ "pre", "td", "blockquote" })) return 3;
    if (one_of(name, &.{ "address", "ol", "ul", "dl", "dd", "dt", "li" })) return -3;
    if (one_of(name, &.{ "h1", "h2", "h3", "h4", "h5", "h6", "th" })) return -5;
    return 0;
}

/// One element as the first walk counts it.
const Element = struct {
    parent: ?u32,
    kind: Kind,
    link: bool,
    /// Its tag's start weight (`start_score`) and its class's (`weight_of`).
    base: i32,
    chars: u32 = 0,
    link_chars: u32 = 0,
    commas: u32 = 0,
    /// What its paragraphs gave it: all of a child's points, half of a grandchild's.
    points: f32 = 0,
    /// Left out with all inside it: skipped, or weighed down by its class, or inside one.
    dropped: bool,

    /// The share of its text in links: none of no text.
    fn link_share(e: Element) f32 {
        assert(e.link_chars <= e.chars);
        if (e.chars == 0) return 0;
        const share = @as(f32, @floatFromInt(e.link_chars)) / @as(f32, @floatFromInt(e.chars));
        assert(share <= 1);
        return share;
    }

    /// Its score as a container: what its paragraphs gave it with its own weight, less the share
    /// of its text in links, as a list of links is no article.
    fn score(e: Element) f32 {
        return (e.points + @as(f32, @floatFromInt(e.base))) * (1 - e.link_share());
    }

    /// Whether it's a paragraph's worth of prose, taken beside the best container.
    fn is_prose(e: Element) bool {
        if (e.kind != .paragraph) return false;
        if (e.chars < sibling_prose_chars_least) return false;
        return e.link_share() < sibling_link_share_limit;
    }
};

/// What the walk tells its reader, in the page's order.
const Event = union(enum) {
    open: struct {
        index: u32,
        name: []const u8,
        attributes: []const u8,
        kind: Kind,
        /// It's open for its content; an empty one, and one nested past the deepest, whose
        /// content is its parent's, close at once.
        held: bool,
    },
    close: u32,
    text: []const u8,
};

/// Numbered never: an element inside a skipped one, whose content is never read.
const unnumbered = std.math.maxInt(u32);

/// A walk of a page's elements, nested as a browser nests them (HTML 13.2.6). Each is numbered
/// in the order it opens, the same on every walk of the same page.
const Walk = struct {
    tokens: html_mod.Tokens,
    /// The page's length, which bounds the walk.
    bytes: u32,
    stack: [depth_max]struct { index: u32, name: []const u8 } = undefined,
    depth: u32 = 0,
    count: u32 = 0,
    /// The elements still to close, from the top of the stack, before the next event.
    closing: u32 = 0,
    /// An opening tag held while the elements it ends close.
    waiting: ?xml.Tag = null,
    /// An element opened that closes at once, its closing the next event: one with no content,
    /// or one nested past the deepest, never put on the stack.
    closes_now: ?u32 = null,
    /// Inside a skipped element: the depth it's at in the stack.
    skipping: ?u32 = null,

    fn init(html: []const u8) Walk {
        assert(html.len <= page_bytes_max);
        return .{ .tokens = .init(html), .bytes = @intCast(html.len) };
    }

    /// The next event, or null at the page's end, every element closed.
    fn next(w: *Walk) ?Event {
        assert(w.depth <= depth_max);
        assert(w.closing <= w.depth);
        const turns_max = 2 * (w.bytes + depth_max + 1);
        for (0..turns_max) |_| {
            if (w.closes_now) |index| {
                w.closes_now = null;
                return .{ .close = index };
            }
            if (w.closing > 0) {
                w.closing -= 1;
                return w.pop();
            }
            if (w.waiting) |tag| {
                w.waiting = null;
                if (w.opened(tag)) |event| return event;
                continue;
            }
            const token = w.tokens.next() orelse {
                if (w.depth == 0) return null;
                return w.pop();
            };
            switch (token) {
                .open => |tag| {
                    const ends = if (w.skipping == null) w.implied(tag.name) else 0;
                    if (ends == 0) {
                        if (w.opened(tag)) |event| return event;
                        continue;
                    }
                    w.closing = ends;
                    w.waiting = tag;
                },
                .close => |name| w.close_to(name),
                .text => |text| if (w.skipping == null) return .{ .text = text },
            }
        } else unreachable;
    }

    fn pop(w: *Walk) Event {
        assert(w.depth > 0);
        w.depth -= 1;
        if (w.skipping) |at| {
            assert(at <= w.depth);
            if (w.depth == at) w.skipping = null;
        }
        const index = w.stack[w.depth].index;
        assert(index < w.count or index == unnumbered);
        return .{ .close = index };
    }

    /// An opening tag's event: none inside a skipped element.
    fn opened(w: *Walk, tag: xml.Tag) ?Event {
        assert(w.closing == 0);
        assert(w.closes_now == null);
        const kind = kind_of(tag.name);
        const holds_nothing = kind == .empty or tag.self_closing;
        const closes_at_once = holds_nothing or w.depth == depth_max;
        if (w.skipping != null) {
            if (!closes_at_once) w.push(unnumbered, tag.name);
            return null;
        }
        const index = w.count;
        w.count += 1;
        if (closes_at_once) {
            w.closes_now = index;
        } else {
            w.push(index, tag.name);
            if (kind == .skipped) w.skipping = w.depth - 1;
        }
        return .{ .open = .{
            .index = index,
            .name = tag.name,
            .attributes = tag.attributes,
            .kind = kind,
            .held = !closes_at_once,
        } };
    }

    fn push(w: *Walk, index: u32, name: []const u8) void {
        assert(w.depth < depth_max);
        w.stack[w.depth] = .{ .index = index, .name = name };
        w.depth += 1;
    }

    /// How many elements open an opening tag `name` ends, as a browser ends them (HTML
    /// 13.2.6.4.7): a block a paragraph, and an item, a row or a cell the one before it.
    fn implied(w: *const Walk, name: []const u8) u32 {
        assert(w.skipping == null);
        var outermost: ?u32 = null;
        if (one_of(name, &ends_paragraph)) outermost = w.open_within(&.{"p"}, &paragraph_scope);
        const own = w.own_kind_open(name);
        if (own) |at| outermost = if (outermost) |paragraph| @min(paragraph, at) else at;
        const at = outermost orelse return 0;
        assert(at < w.depth);
        return w.depth - at;
    }

    /// Where an item, a term, a row or a cell an opening tag `name` ends is open: the one of its
    /// own kind, in its own list or table. Null for none, or another tag.
    fn own_kind_open(w: *const Walk, name: []const u8) ?u32 {
        assert(name.len > 0);
        if (std.ascii.eqlIgnoreCase(name, "li")) {
            return w.open_within(&.{"li"}, &(.{ "ul", "ol" } ++ paragraph_scope));
        }
        if (one_of(name, &.{ "dt", "dd" })) {
            return w.open_within(&.{ "dt", "dd" }, &(.{"dl"} ++ paragraph_scope));
        }
        if (std.ascii.eqlIgnoreCase(name, "tr")) return w.open_within(&.{"tr"}, &.{"table"});
        if (one_of(name, &.{ "td", "th" })) {
            return w.open_within(&.{ "td", "th" }, &.{ "tr", "table" });
        }
        assert(w.depth <= depth_max);
        return null;
    }

    /// Where in the stack the innermost element of `names` is open, looking no further out than
    /// the innermost of `bounds`: null for none there.
    fn open_within(
        w: *const Walk,
        comptime names: []const []const u8,
        comptime bounds: []const []const u8,
    ) ?u32 {
        var at = w.depth;
        while (at > 0) {
            at -= 1;
            const open = w.stack[at].name;
            if (one_of(open, names)) return at;
            if (one_of(open, bounds)) return null;
        }
        return null;
    }

    /// A closing tag: the elements open down to the one it closes are closed, or none when none
    /// of its name is open.
    fn close_to(w: *Walk, name: []const u8) void {
        assert(w.closing == 0);
        assert(w.depth <= depth_max);
        var at = w.depth;
        while (at > 0) {
            at -= 1;
            if (std.ascii.eqlIgnoreCase(w.stack[at].name, name)) {
                w.closing = w.depth - at;
                return;
            }
        }
    }
};

/// The tags whose opening ends a paragraph open (HTML 13.2.6.4.7, "in body").
const ends_paragraph = [_][]const u8{
    "address", "article",  "aside",      "blockquote", "details", "dialog", "div",
    "dl",      "fieldset", "figcaption", "figure",     "footer",  "form",   "h1",
    "h2",      "h3",       "h4",         "h5",         "h6",      "header", "hgroup",
    "hr",      "main",     "menu",       "nav",        "ol",      "p",      "pre",
    "section", "table",    "ul",         "li",         "dd",      "dt",
};
/// What a paragraph open is looked for inside of, and no further (its "button scope").
const paragraph_scope = [_][]const u8{
    "button", "table", "td", "th", "caption", "html", "template", "object", "marquee", "applet",
};

/// Every element's counts and score, by its number (`Walk`).
const Scores = []const Element;

fn score(alloc: std.mem.Allocator, html: []const u8) !Scores {
    var elements: std.ArrayList(Element) = .empty;
    var open_stack: std.ArrayList(u32) = .empty;
    var links_open: u32 = 0;
    var walk: Walk = .init(html);
    while (walk.next()) |event| switch (event) {
        .open => |o| {
            assert(o.index == elements.items.len);
            const weight = weight_of(o.attributes);
            const parent = open_stack.getLastOrNull();
            const inside_dropped = if (parent) |p| elements.items[p].dropped else false;
            const link = std.ascii.eqlIgnoreCase(o.name, "a");
            try elements.append(alloc, .{
                .parent = parent,
                .kind = o.kind,
                .link = link,
                .base = start_score(o.name) + weight,
                .dropped = inside_dropped or o.kind == .skipped or weight <= -class_weight,
            });
            try open_stack.append(alloc, o.index);
            if (link) links_open += 1;
        },
        .close => |index| {
            if (index == unnumbered) continue;
            assert(open_stack.items.len > 0);
            assert(open_stack.items[open_stack.items.len - 1] == index);
            _ = open_stack.pop();
            const e = elements.items[index];
            if (e.link) links_open -= 1;
            if (e.kind == .paragraph and !e.dropped) credit(elements.items, index);
            const parent = e.parent orelse continue;
            const p = &elements.items[parent];
            p.chars += e.chars;
            p.link_chars += e.link_chars;
            p.commas += e.commas;
        },
        .text => |text| {
            if (open_stack.items.len == 0) continue;
            const e = &elements.items[open_stack.items[open_stack.items.len - 1]];
            const chars = visible_chars(text);
            e.chars += chars;
            if (links_open > 0) e.link_chars += chars;
            e.commas += @intCast(std.mem.count(u8, text, ","));
        },
    };
    assert(open_stack.items.len == 0);
    return elements.items;
}

/// A paragraph's points, given to its container and half to the one round that.
fn credit(elements: []Element, index: u32) void {
    const e = elements[index];
    assert(e.kind == .paragraph);
    if (e.chars < paragraph_chars_least) return;
    const length = @min(e.chars / chars_per_point, length_points_max);
    const points: f32 = @floatFromInt(1 + e.commas + length);
    assert(points >= 1);
    const parent = e.parent orelse return;
    elements[parent].points += points;
    const grandparent = elements[parent].parent orelse return;
    elements[grandparent].points += points / 2;
}

/// The characters of `text` a reader sees: its bytes, each run of white space one.
fn visible_chars(text: []const u8) u32 {
    assert(text.len <= page_bytes_max);
    var count: u32 = 0;
    var after_space_or_start = true;
    for (text) |byte| {
        const space = xml.is_space(byte);
        if (!space or !after_space_or_start) count += 1;
        after_space_or_start = space;
    }
    assert(count <= text.len);
    return count;
}

/// The container that scores best, not dropped: null when no paragraph gave any points.
fn chosen(scores: Scores) ?u32 {
    assert(scores.len <= page_bytes_max);
    var best: ?u32 = null;
    var best_score: f32 = 0;
    for (scores, 0..) |e, index| {
        if (e.dropped or e.points == 0) continue;
        const s = e.score();
        if (best == null or s > best_score) {
            best = @intCast(index);
            best_score = s;
        }
    }
    if (best) |index| assert(!scores[index].dropped);
    return best;
}

/// Whether each element is taken whole into the article: the best container, and its siblings
/// scoring near it or holding a paragraph's worth of prose.
fn taken_of(alloc: std.mem.Allocator, scores: Scores, best: u32) ![]bool {
    assert(best < scores.len);
    assert(!scores[best].dropped);
    const taken = try alloc.alloc(bool, scores.len);
    @memset(taken, false);
    taken[best] = true;
    const parent = scores[best].parent orelse return taken;
    const threshold = @max(sibling_score_least, scores[best].score() * sibling_share);
    for (scores, 0..) |e, index| {
        if (e.parent != parent or e.dropped or index == best) continue;
        if (e.is_prose() or (e.points > 0 and e.score() >= threshold)) taken[index] = true;
    }
    assert(taken[best]);
    return taken;
}

/// The tags an article is written with that hold text and inline tags: a paragraph, a heading, a
/// list item.
const text_blocks = [_][]const u8{
    "p", "h1", "h2", "h3", "h4", "h5", "h6", "pre", "li", "figcaption", "dt", "dd", "td", "th",
};
/// Other blocks.
const holders = [_][]const u8{
    "blockquote", "ul", "ol", "dl", "figure", "table", "thead", "tbody", "tr",
};
/// Inline tags, kept inside text.
const inlines = [_][]const u8{ "em", "i", "strong", "b", "code", "sub", "sup" };

/// What the second walk writes: the article's XHTML, its pictures' addresses, and how much text
/// it took.
const Out = struct {
    alloc: std.mem.Allocator,
    page_url: []const u8,
    xhtml: std.ArrayList(u8) = .empty,
    pictures: std.ArrayList([]const u8) = .empty,
    text_chars: u32 = 0,
    /// The tags written and not yet closed, innermost last.
    open: std.ArrayList([]const u8) = .empty,
    /// Where in `open` a paragraph opened round loose text sits, while it's open.
    loose: ?u32 = null,

    /// The tags open: one at most for each element the walk holds open, and a paragraph round
    /// loose text.
    fn depth(out: *const Out) u32 {
        const count: u32 = @intCast(out.open.items.len);
        assert(count <= depth_max + 1);
        return count;
    }

    /// Whether text may be written here: inside a text block, or a paragraph opened round loose
    /// text.
    fn in_text(out: *const Out) bool {
        for (out.open.items) |name| {
            if (one_of(name, &text_blocks) or one_of(name, &inlines)) return true;
        }
        return false;
    }

    fn open_tag(out: *Out, name: []const u8) !void {
        assert(name.len > 0);
        try out.xhtml.print(out.alloc, "<{s}>", .{name});
        try out.open.append(out.alloc, name);
    }

    /// The tags written closed down to `depth` of them, innermost first.
    fn close_to(out: *Out, to: u32) !void {
        assert(to <= depth_max + 1);
        while (out.depth() > to) {
            const name = out.open.pop().?;
            try out.xhtml.print(out.alloc, "</{s}>", .{name});
        }
        if (out.loose) |at| {
            if (at >= out.depth()) out.loose = null;
        }
        assert(out.depth() <= to);
    }

    /// Text or an inline tag about to be written outside a text block: a paragraph opened round
    /// it.
    fn text_here(out: *Out) !void {
        if (out.in_text()) return;
        out.loose = out.depth();
        try out.open_tag("p");
        assert(out.in_text());
    }

    /// A block about to be written: a paragraph round loose text before it closed.
    fn block_here(out: *Out) !void {
        const at = out.loose orelse return;
        try out.close_to(at);
        assert(out.loose == null);
    }

    fn text(out: *Out, raw: []const u8) !void {
        assert(raw.len <= page_bytes_max);
        const chars = visible_chars(raw);
        const between_blocks = chars == 0 and !out.in_text();
        if (between_blocks) return;
        try out.text_here();
        try escaped(&out.xhtml, out.alloc, try html_mod.decoded(out.alloc, raw, .text));
        out.text_chars += chars;
        assert(out.in_text());
    }

    /// A picture, by the page's `img` attributes, written under its name in the book: one with no
    /// address to fetch, or past the most kept, left out.
    fn picture(out: *Out, attributes: []const u8) !void {
        assert(out.pictures.items.len <= pictures_max);
        const given = picture_source(attributes) orelse return;
        const source = try html_mod.decoded(out.alloc, given, .attribute);
        const address = try url.resolve(out.alloc, out.page_url, source) orelse return;
        const index = for (out.pictures.items, 0..) |kept, at| {
            if (std.mem.eql(u8, kept, address)) break at;
        } else index: {
            if (out.pictures.items.len == pictures_max) return;
            try out.pictures.append(out.alloc, address);
            break :index out.pictures.items.len - 1;
        };
        var name_buffer: [picture_name_bytes_max]u8 = undefined;
        const name = picture_name(&name_buffer, @intCast(index));
        try out.xhtml.print(out.alloc, "<img src=\"{s}\" alt=\"", .{name});
        const alt = html_mod.attribute(attributes, "alt") orelse "";
        try escaped(&out.xhtml, out.alloc, try html_mod.decoded(out.alloc, alt, .attribute));
        try out.xhtml.appendSlice(out.alloc, "\"/>");
        assert(index < out.pictures.items.len);
    }
};

/// A picture's address as its `img` gives it: its `src`, or what a script swaps a placeholder
/// there for (`data-src`, lazy loading), or the first of its `srcset`.
fn picture_source(attributes: []const u8) ?[]const u8 {
    const src = address_in(attributes, "src");
    const lazy = address_in(attributes, "data-src") orelse
        address_in(attributes, "data-original");
    if (src) |given| {
        const is_placeholder = std.mem.startsWith(u8, given, "data:");
        if (!is_placeholder) return given;
    }
    if (lazy) |given| return given;
    const set = address_in(attributes, "srcset") orelse return src;
    var candidates = std.mem.tokenizeAny(u8, set, " \t\r\n,");
    return candidates.next() orelse src;
}

/// The address an `img` gives in attribute `name`: null for none, or an empty one, which names
/// nothing (HTML 4.8.3).
fn address_in(attributes: []const u8, name: []const u8) ?[]const u8 {
    assert(name.len > 0);
    const given = html_mod.attribute(attributes, name) orelse return null;
    return if (std.mem.trim(u8, given, xml.whitespace).len > 0) given else null;
}

/// `text`, a page's, as XHTML text or an attribute's value: its markup characters escaped, the
/// controls XML can't hold left out (XML 1.0, 2.2), and bytes that aren't UTF-8 replaced.
pub fn escaped(out: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8) !void {
    const before = out.items.len;
    var at: u32 = 0;
    while (at < text.len) {
        const byte = text[at];
        if (byte < 0x80) {
            at += 1;
            switch (byte) {
                '&' => try out.appendSlice(alloc, "&amp;"),
                '<' => try out.appendSlice(alloc, "&lt;"),
                '>' => try out.appendSlice(alloc, "&gt;"),
                '"' => try out.appendSlice(alloc, "&quot;"),
                '\t', '\n', '\r' => try out.append(alloc, byte),
                else => if (byte >= ' ' and byte != 0x7f) try out.append(alloc, byte),
            }
            continue;
        }
        const length = std.unicode.utf8ByteSequenceLength(byte) catch 0;
        const whole = length > 0 and at + length <= text.len and
            std.unicode.utf8ValidateSlice(text[at..][0..length]);
        if (whole) {
            try out.appendSlice(alloc, text[at..][0..length]);
            at += length;
        } else {
            try out.appendSlice(alloc, "\u{fffd}");
            at += 1;
        }
    }
    assert(at == text.len);
    assert(std.unicode.utf8ValidateSlice(out.items[before..]));
}

/// The tag an element is written with in the article, null for its content alone: a heading a
/// level down, as the book's title is its first, and `i` and `b` as `em` and `strong`.
fn written_tag(name: []const u8) ?[]const u8 {
    const headings = [_][2][]const u8{
        .{ "h1", "h2" }, .{ "h2", "h3" }, .{ "h3", "h4" }, .{ "h4", "h5" }, .{ "h5", "h6" },
        .{ "h6", "h6" },
    };
    for (headings) |heading| if (std.ascii.eqlIgnoreCase(name, heading[0])) return heading[1];
    if (std.ascii.eqlIgnoreCase(name, "i")) return "em";
    if (std.ascii.eqlIgnoreCase(name, "b")) return "strong";
    inline for (text_blocks ++ holders ++ inlines) |tag| {
        if (std.ascii.eqlIgnoreCase(name, tag)) return tag;
    }
    return null;
}

fn write(out: *Out, html: []const u8, scores: Scores, best: u32) !void {
    const taken = try taken_of(out.alloc, scores, best);
    var tags_below_each_open: std.ArrayList(u32) = .empty;
    var inside_taken: ?u32 = null;
    var inside_dropped: ?u32 = null;
    var walk: Walk = .init(html);
    while (walk.next()) |event| switch (event) {
        .open => |o| {
            if (inside_taken == null and taken[o.index]) inside_taken = o.index;
            const in_article = inside_taken != null and inside_dropped == null;
            if (in_article and scores[o.index].dropped) inside_dropped = o.index;
            const writing = in_article and inside_dropped == null;
            if (writing and o.kind == .empty) try written_empty(out, o.name, o.attributes);
            const has_own_tag = writing and o.held;
            const below = if (has_own_tag) try written(out, o.name) else out.depth();
            try tags_below_each_open.append(out.alloc, below);
        },
        .close => |index| {
            if (index == unnumbered) continue;
            const below = tags_below_each_open.pop().?;
            if (inside_dropped == index) inside_dropped = null;
            if (inside_taken != null and inside_dropped == null) try out.close_to(below);
            if (inside_taken == index) inside_taken = null;
        },
        .text => |text| if (inside_taken != null and inside_dropped == null) try out.text(text),
    };
    try out.close_to(0);
    assert(tags_below_each_open.items.len == 0);
    assert(out.open.items.len == 0);
}

/// What an empty element of the article is written as: a picture, a line break or a rule, or
/// nothing. It has no content, and leaves no tag open.
fn written_empty(out: *Out, name: []const u8, attributes: []const u8) !void {
    assert(kind_of(name) == .empty);
    const depth_before = out.depth();
    defer assert(out.depth() <= depth_before);
    if (std.ascii.eqlIgnoreCase(name, "img")) {
        return out.picture(attributes);
    }
    if (std.ascii.eqlIgnoreCase(name, "br")) {
        if (out.in_text()) try out.xhtml.appendSlice(out.alloc, "<br/>");
        return;
    }
    if (std.ascii.eqlIgnoreCase(name, "hr")) {
        try out.block_here();
        const misplaced = out.in_text();
        if (misplaced) return;
        return out.xhtml.appendSlice(out.alloc, "<hr/>");
    }
}

/// Writes what an element held open for its content opens as: its tag, or nothing. Gives how
/// many tags are open below its own, all of which stay open after it.
fn written(out: *Out, name: []const u8) !u32 {
    assert(kind_of(name) != .empty);
    const depth_before = out.depth();
    const paragraph_and_tag = 2;
    defer assert(out.depth() <= depth_before + paragraph_and_tag);
    const tag = written_tag(name) orelse return out.depth();
    if (one_of(tag, &inlines)) {
        try out.text_here();
    } else {
        try out.block_here();
        const misplaced = out.in_text();
        if (misplaced) return out.depth();
    }
    const below = out.depth();
    try out.open_tag(tag);
    assert(out.depth() == below + 1);
    return below;
}

/// What a page's head says of it.
const Head = struct { title: []const u8, author: []const u8, language: []const u8 };

/// The page's title (its Open Graph title, else its `title`), its author and its language, read
/// into `alloc`: each empty where none is said.
fn head_of(alloc: std.mem.Allocator, html: []const u8) !Head {
    assert(html.len <= page_bytes_max);
    var language: []const u8 = "";
    var author: []const u8 = "";
    var graph_title: []const u8 = "";
    var title: std.ArrayList(u8) = .empty;
    var in_title = false;
    var tokens: html_mod.Tokens = .init(html);
    while (tokens.next()) |token| switch (token) {
        .open => |tag| {
            if (std.ascii.eqlIgnoreCase(tag.name, "body")) break;
            if (std.ascii.eqlIgnoreCase(tag.name, "html")) {
                language = html_mod.attribute(tag.attributes, "lang") orelse language;
            }
            if (std.ascii.eqlIgnoreCase(tag.name, "title")) in_title = true;
            if (std.ascii.eqlIgnoreCase(tag.name, "meta")) {
                const name = html_mod.attribute(tag.attributes, "property") orelse
                    html_mod.attribute(tag.attributes, "name") orelse continue;
                const content = html_mod.attribute(tag.attributes, "content") orelse continue;
                if (std.ascii.eqlIgnoreCase(name, "og:title")) graph_title = content;
                const is_author = std.ascii.eqlIgnoreCase(name, "author") or
                    std.ascii.eqlIgnoreCase(name, "article:author");
                if (is_author and !url.fetchable(content)) author = content;
            }
        },
        .close => |name| if (std.ascii.eqlIgnoreCase(name, "title")) {
            in_title = false;
        },
        .text => |text| if (in_title) try title.appendSlice(alloc, text),
    };
    const head: Head = .{
        .title = if (graph_title.len > 0)
            try decoded_line(alloc, graph_title, .attribute)
        else
            try decoded_line(alloc, title.items, .text),
        .author = try decoded_line(alloc, author, .attribute),
        .language = try decoded_line(alloc, language, .attribute),
    };
    const under_twice_the_page = head.title.len < html.len * 2;
    assert(under_twice_the_page or html.len == 0);
    return head;
}

/// `raw`, read at `place`, with its character references decoded and its white space each run
/// one space, trimmed, into `alloc`.
fn decoded_line(alloc: std.mem.Allocator, raw: []const u8, place: html_mod.Place) ![]const u8 {
    assert(raw.len <= page_bytes_max);
    const decoded = try html_mod.decoded(alloc, raw, place);
    var line: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, decoded, xml.whitespace);
    while (words.next()) |word| {
        if (line.items.len > 0) try line.append(alloc, ' ');
        try line.appendSlice(alloc, word);
    }
    assert(line.items.len <= decoded.len);
    return line.items;
}

test "a page's article is its prose, without its menus, sidebars, scripts or comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page =
        \\<!DOCTYPE html><html lang="en"><head><title>Why it works &amp; how</title>
        \\<meta name="author" content="A Writer"><script>if (a < b) { x(); }</script></head>
        \\<body><nav><a href="/">Home</a> <a href="/blog">Blog</a></nav>
        \\<div class="sidebar"><p>Subscribe to the newsletter, it is very good, really.</p></div>
        \\<article><h1>Why it works</h1>
        \\<p>The first paragraph says what the article is about, at some length, with commas.</p>
        \\<p>The second goes on, with <em>emphasis</em> and a <a href="x">link</a>, as
        \\prose does.</p>
        \\<img src="/pics/one.png" alt="A &quot;picture&quot;">
        \\<pre><code>fn main() {}</code></pre>
        \\Loose text the article holds outside a paragraph, which is kept in one.
        \\</article>
        \\<div class="comments"><p>A comment, long enough to count as a paragraph here.</p></div>
        \\<footer>Copyright</footer></body></html>
    ;
    const article = (try read(alloc, page, "https://www.site.org/blog/why")).?;
    try std.testing.expectEqualStrings("Why it works & how", article.title);
    try std.testing.expectEqualStrings("A Writer", article.author);
    try std.testing.expectEqualStrings("site.org", article.site);
    try std.testing.expectEqualStrings("en", article.language);
    const kept = [_][]const u8{
        "<h2>Why it works</h2>",
        "<em>emphasis</em>",
        "<pre><code>fn main() {}</code></pre>",
        "<p>\nLoose text",
        "img src=\"pictures/0\" alt=\"A &quot;picture&quot;\"",
    };
    for (kept) |part| try std.testing.expect(std.mem.indexOf(u8, article.body, part) != null);
    for ([_][]const u8{ "Subscribe", "comment", "Home", "Copyright", "x();" }) |left_out| {
        try std.testing.expect(std.mem.indexOf(u8, article.body, left_out) == null);
    }
    try std.testing.expectEqual(@as(usize, 1), article.pictures.len);
    try std.testing.expectEqualStrings("https://www.site.org/pics/one.png", article.pictures[0]);
}

test "broken markup is read as well as it goes, every tag written closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page = "<div><p>An unclosed paragraph, long enough to score, with a comma." ++
        "<p>Another, with <b>bold <i>both</b> and on</i>, still a paragraph's worth." ++
        "</span></div></div><ul><li>a<li>b</ul>";
    const article = (try read(alloc, page, "https://s.org/")).?;
    var tokens: xml.Tokenizer = .{ .data = article.body };
    var depth: i32 = 0;
    while (tokens.next()) |token| switch (token) {
        .open => |tag| if (!tag.self_closing) {
            depth += 1;
        },
        .close => depth -= 1,
        .text => {},
    };
    try std.testing.expectEqual(@as(i32, 0), depth);
    const nested = "<strong>bold <em>both</em></strong>";
    try std.testing.expect(std.mem.indexOf(u8, article.body, nested) != null);
}

test "a picture's address is one it gives: an empty `src` leaves it to what a script swaps in" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ " src data-src='a.png'", "a.png" },
        .{ " src='' srcset='b.png 2x, c.png 3x'", "b.png" },
        .{ " src='d.png' data-src='a.png'", "d.png" },
        .{ " src alt='none'", null },
    };
    for (cases) |case| {
        const source = picture_source(case[0]);
        try std.testing.expectEqual(case[1] == null, source == null);
        if (case[1]) |wanted| try std.testing.expectEqualStrings(wanted, source.?);
    }
}

test "a paragraph beside the best container is prose by its length and its share in links" {
    const least: Element = .{
        .parent = null,
        .kind = .paragraph,
        .link = false,
        .base = 0,
        .chars = sibling_prose_chars_least,
        .dropped = false,
    };
    try std.testing.expect(least.is_prose());
    var shorter = least;
    shorter.chars -= 1;
    try std.testing.expect(!shorter.is_prose());
    var linked = least;
    linked.chars = 4 * paragraph_chars_least;
    linked.link_chars = paragraph_chars_least;
    try std.testing.expect(!linked.is_prose());
    linked.link_chars -= 1;
    try std.testing.expect(linked.is_prose());
    var container = least;
    container.kind = .container;
    try std.testing.expect(!container.is_prose());
}

test "a page with no text has no article" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pictures_alone = "<html><body><img src=a.png></body>";
    const article = try read(arena.allocator(), pictures_alone, "https://s.org/");
    try std.testing.expectEqual(null, article);
}

test "paragraphs and items left open are ended as a browser ends them, more than nest deepest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var page: std.ArrayList(u8) = .empty;
    try page.appendSlice(alloc, "<div>");
    for (0..depth_max + 100) |_| {
        try page.appendSlice(alloc, "<p>A paragraph left open, long enough to count, as many are.");
    }
    try page.appendSlice(alloc, "<ul><li>first item<li>second item</ul></div>");
    const article = (try read(alloc, page.items, "https://s.org/")).?;
    const one = "<p>A paragraph left open, long enough to count, as many are.</p>";
    try std.testing.expectEqual(@as(usize, depth_max + 100), std.mem.count(u8, article.body, one));
    const items = "<ul><li>first item</li><li>second item</li></ul>";
    try std.testing.expect(std.mem.indexOf(u8, article.body, items) != null);
}

test "a < that starts no tag is text, never a tag without a name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page = "<body><p>We know that x < y holds and that y > z, which is long enough.</p>" ++
        "<p><></p></body>";
    const article = (try read(alloc, page, "https://s.org/")).?;
    try std.testing.expect(std.mem.indexOf(u8, article.body, "x &lt; y holds") != null);
}

test "text written into the book is XML's: controls left out, bytes not UTF-8 replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    try escaped(&out, arena.allocator(), "a\x01b\xffc<\u{e9}>\t");
    try std.testing.expectEqualStrings("ab\u{fffd}c&lt;\u{e9}&gt;\t", out.items);
}

test "loose text before a heading and paragraphs leaves them blocks of their own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page = "<article>Intro words, loose in the article.<h2>A heading</h2>" ++
        "<p>A paragraph long enough to count, with commas, here and there.</p>" ++
        "<ul><li>An item</li></ul></article>";
    const article = (try read(alloc, page, "https://s.org/")).?;
    try std.testing.expect(std.mem.indexOf(u8, article.body, "<h3>A heading</h3>") != null);
    try std.testing.expect(std.mem.indexOf(u8, article.body, "<li>An item</li>") != null);
    const intro = "<p>Intro words, loose in the article.</p><h3>";
    try std.testing.expect(std.mem.indexOf(u8, article.body, intro) != null);
}

test "loose text's paragraph goes on past a bold word that opened it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bold = "<article><b>Bold</b> and plain, loose.<p>A paragraph long enough to count, " ++
        "with commas, here and there.</p></article>";
    const read_bold = (try read(alloc, bold, "https://s.org/")).?;
    const together = "<p><strong>Bold</strong> and plain, loose.</p><p>A paragraph";
    try std.testing.expect(std.mem.indexOf(u8, read_bold.body, together) != null);
}

test "a < before a closing tag is text, the tag still closing (HTML 13.2.5.6)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page = "<body><p>When a < b holds, the sum is long enough, with commas.</p>" ++
        "<p>A second paragraph, long enough to count, with commas.</p></body>";
    const article = (try read(alloc, page, "https://s.org/")).?;
    try std.testing.expect(std.mem.indexOf(u8, article.body, "&lt;/p&gt;") == null);
    try std.testing.expect(std.mem.indexOf(u8, article.body, "a &lt; b holds") != null);
}

test "a script's text is its own, its markup in strings no page's (HTML 13.2.5.4)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const article_text = "<p>The first paragraph, long enough to count, with commas.</p>" ++
        "<p>The second paragraph, long enough to count, with commas.</p>";
    const page = "<body><div id=\"main\">" ++ article_text ++
        "<script>document.write(\"</div>\");</script>" ++
        "<p>Third, short, still the article's.</p></div></body>";
    const one = (try read(alloc, page, "https://s.org/")).?;
    try std.testing.expect(std.mem.indexOf(u8, one.body, "Third, short") != null);
}

test "a script holding a comment's opening in a string hides nothing after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const article_text = "<p>The first paragraph, long enough to count, with commas.</p>" ++
        "<p>The second paragraph, long enough to count, with commas.</p>";
    const commented = "<body><div id=\"main\">" ++ article_text ++
        "<script>var start = \"<!--\";</script>" ++
        "<p>Third, short, still the article's.</p></div></body>";
    const two = (try read(alloc, commented, "https://s.org/")).?;
    try std.testing.expect(std.mem.indexOf(u8, two.body, "Third, short") != null);
}

test "HTML's named characters are read as their characters (HTML 13.5)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page = "<body><p>Le caf&eacute; est &laquo;ouvert&raquo;, &copy; 2026, " ++
        "long enough, with commas.</p></body>";
    const article = (try read(alloc, page, "https://s.org/")).?;
    try std.testing.expect(std.mem.indexOf(u8, article.body, "caf\u{e9}") != null);
    try std.testing.expect(std.mem.indexOf(u8, article.body, "&amp;laquo;") == null);
}

test "a page in ISO-8859-1, as its meta says, keeps its accented letters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page = "<html><head><meta charset=\"iso-8859-1\"><title>Caf\xe9</title></head>" ++
        "<body><p>Le caf\xe9 de la gare, \xe0 Paris, est ouvert le matin, et le soir.</p>" ++
        "</body></html>";
    const article = (try read(alloc, page, "https://s.org/")).?;
    try std.testing.expect(std.mem.indexOf(u8, article.body, "caf\u{e9}") != null);
    try std.testing.expectEqualStrings("Caf\u{e9}", article.title);
}

test "bold nested past the deepest in a blockquote, round loose text, is read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var page: std.ArrayList(u8) = .empty;
    const makes_it_best = "<p>A paragraph long enough, with commas, here.</p>";
    try page.appendSlice(alloc, "<blockquote>" ++ makes_it_best);
    const past_the_deepest = depth_max + 4;
    for (0..past_the_deepest) |_| try page.appendSlice(alloc, "<b>");
    try page.appendSlice(alloc, "deep words</blockquote>");
    const article = (try read(alloc, page.items, "https://s.org/")).?;
    try std.testing.expect(std.mem.indexOf(u8, article.body, "deep words") != null);
}

test "a tag named with a colon, as Word's and namespaced ones are, is read, never a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page = "<body><p>A paragraph long enough, with commas, here and there.</p>" ++
        "<a:>x</a:><x:/><svg:>y<o:p>Word's own, long enough, with commas, it is.</o:p></body>";
    const article = (try read(alloc, page, "https://s.org/")).?;
    try std.testing.expect(std.mem.indexOf(u8, article.body, "Word's own") != null);
}

test "an inline SVG's title or style closing itself leaves the article after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page = "<body><div><svg><title/><style/><path d=\"M0 0\"/></svg>" ++
        "<p>The paragraph after the icon, long enough, with commas, here.</p></div></body>";
    const article = (try read(alloc, page, "https://s.org/")).?;
    try std.testing.expect(std.mem.indexOf(u8, article.body, "after the icon") != null);
}

test "hostile pages, nested deep, broken and odd, are read without a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const prose = "words, with commas, long enough to count as a paragraph, ";
    const pieces = [_][]const u8{
        "<a:>",        "<x:/>",   "</a:>",                 "<svg>",     "</svg>",
        "<math>",      "</math>", "<title/>",              "<title>",   "</title>",
        "<style/>",    "<b>",     "</b>",                  "<i>",       "</i>",
        "<p>",         "</p>",    "<li>",                  "<ul>",      "</ul>",
        "<div>",       "</div>",  "<blockquote>",          "<script>",  "</script>",
        "<!--",        "-->",     "<",                     "</",        ">",
        "&amp",        "&#x80;",  "&notit;",               "&#9999999", "&NotEqualTilde;",
        "<img src=a>", "<br/>",   "<hr>",                  "<h2>",      "</h2>",
        "<table>",     "<tr>",    "<td>",                  "<dd>",      "<pre>",
        "\xe9",        "<o:p>",   "<meta charset=latin1>", "<article>", prose,
    };
    var prng = std.Random.DefaultPrng.init(0x68746d6c);
    const random = prng.random();
    var page: std.ArrayList(u8) = .empty;
    for (0..2_000) |_| {
        page.clearRetainingCapacity();
        const count = random.uintLessThan(u32, 200);
        for (0..count) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            const nested_past_the_deepest = random.uintLessThan(u32, 50) == 0;
            const times: u32 = if (nested_past_the_deepest) depth_max + 8 else 1;
            for (0..times) |_| try page.appendSlice(alloc, piece);
        }
        const article = try read(alloc, page.items, "https://s.org/") orelse continue;
        try std.testing.expect(std.unicode.utf8ValidateSlice(article.body));
    }
}
