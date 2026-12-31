//! A web page's HTML read as the HTML Standard's tokenizer reads it, where that differs from
//! the forgiving XML tokenizer books are read with (base/xml.zig), whose tokens it gives:
//! stray `<`s, comments, raw text, the case of names, and HTML's own character references
//! (13.2.5). And the encoding a page declares in its first bytes (13.2.3.2).
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");
const unicode = @import("../text/unicode.zig");
const encoding = @import("../text/encoding.zig");
const entities = @import("html_entities.zig");

/// The elements whose content is RCDATA (HTML 13.2.5.2): text up to their own end tag.
const rcdata_tags = [_][]const u8{ "title", "textarea" };
/// Those whose content is RAWTEXT (HTML 13.2.5.3), no character references in it either.
const rawtext_tags = [_][]const u8{ "style", "xmp", "iframe", "noembed", "noframes" };
/// Those whose content is script data (HTML 13.2.5.4), ended here by its first end tag: its
/// escaped states (13.2.5.15 on), which let a script hold one in a comment, aren't followed.
const script_data_tags = [_][]const u8{"script"};
/// All of them, outside SVG and MathML: there they're elements as any other (13.2.6.5).
const raw_text_tags = rcdata_tags ++ rawtext_tags ++ script_data_tags;
/// The elements foreign content is inside of (HTML 13.2.6.5), whose start tags "in body"
/// inserts as foreign elements (13.2.6.4.7).
const foreign_roots = [_][]const u8{ "svg", "math" };

/// What a page's next bytes start, by a `<` and what follows it (HTML 13.2.5.1, "data state",
/// 13.2.5.6, "tag open state", and 13.2.5.7, "end tag open state").
const Opening = enum {
    /// A start or an end tag: a letter follows, or `/` and a letter.
    tag,
    /// A comment: `<!--`.
    comment,
    /// A doctype, a CDATA section outside SVG and MathML, or a bogus comment: `<!`, `<?`, or
    /// `</` and no letter; each ends at the next `>`.
    bogus,
    /// Nothing: the `<` is text.
    text,
};

fn opening_of(rest: []const u8) Opening {
    assert(rest.len > 0);
    if (rest[0] != '<') return .text;
    if (rest.len == 1) return .text;
    if (std.ascii.isAlphabetic(rest[1])) return .tag;
    if (std.mem.startsWith(u8, rest, "<!--")) return .comment;
    if (rest[1] == '!' or rest[1] == '?') return .bogus;
    if (rest[1] != '/') return .text;
    const ends_the_page = rest.len == 2;
    if (ends_the_page) return .text;
    return if (std.ascii.isAlphabetic(rest[2])) .tag else .bogus;
}

/// A page's tokens, as HTML's tokenizer gives them.
pub const Tokens = struct {
    tokens: xml.Tokenizer,
    /// The element whose content is next, read as text to its end tag (`raw_text_tags`).
    raw: ?[]const u8 = null,
    /// How many SVG or MathML elements are open round the tokens read: inside one, the content
    /// is foreign (13.2.6.5).
    foreign: u32 = 0,

    pub fn init(html: []const u8) Tokens {
        assert(html.len <= std.math.maxInt(u32));
        return .{ .tokens = .{ .data = html } };
    }

    /// The next token, or null at the end of the page. A tag's name is as written, never empty
    /// (13.2.5.8); its self-closing flag is set on foreign elements alone (13.2.6.5).
    pub fn next(t: *Tokens) ?xml.Token {
        const data = t.tokens.data;
        assert(t.tokens.position <= data.len);
        for (0..data.len + 1) |_| {
            const start = t.tokens.position;
            if (start == data.len) return null;
            if (t.raw) |name| {
                if (t.raw_text(name)) |token| return token;
                continue;
            }
            switch (opening_of(data[start..])) {
                .tag => return t.tag(start),
                .text => {
                    t.tokens.token_start = start;
                    t.tokens.position = text_end(data, start);
                    return .{ .text = data[start..t.tokens.position] };
                },
                .comment => t.tokens.position = comment_end(data, start),
                .bogus => t.tokens.position = past(data, start, ">"),
            }
            assert(t.tokens.position > start);
        } else unreachable;
    }

    /// The tag at `start`, an opening or a closing one by `opening_of`, as HTML reads it: null
    /// for one that never ends, which takes the rest of the page.
    fn tag(t: *Tokens, start: u32) ?xml.Token {
        const data = t.tokens.data;
        assert(opening_of(data[start..]) == .tag);
        const token = t.tokens.next() orelse return null;
        const closing = data[start + 1] == '/';
        const name_start: u32 = start + 1 + @intFromBool(closing);
        const name = data[name_start..name_end(data, name_start)];
        assert(name.len > 0);
        switch (token) {
            .close => {
                if (t.foreign > 0 and one_of(name, &foreign_roots)) t.foreign -= 1;
                return .{ .close = name };
            },
            .open => |written| {
                const root = one_of(name, &foreign_roots);
                const foreign = t.foreign > 0 or root;
                if (root and !written.self_closing) t.foreign += 1;
                if (!foreign and one_of(name, &raw_text_tags)) t.raw = name;
                assert(t.foreign <= data.len);
                return .{ .open = .{
                    .name = name,
                    .attributes = written.attributes,
                    .self_closing = written.self_closing and foreign,
                } };
            },
            .text => unreachable,
        }
    }

    /// The content of the element `name`, up to its end tag, as text: null for none, and the end
    /// tag next.
    fn raw_text(t: *Tokens, name: []const u8) ?xml.Token {
        const data = t.tokens.data;
        const start = t.tokens.position;
        assert(start < data.len);
        t.raw = null;
        const end = raw_text_end(data, start, name);
        assert(end >= start);
        t.tokens.token_start = start;
        t.tokens.position = end;
        if (end == start) return null;
        return .{ .text = data[start..end] };
    }
};

/// Where the text at `from` ends: at the next `<` that starts something else, or the page's end.
fn text_end(data: []const u8, from: u32) u32 {
    assert(opening_of(data[from..]) == .text);
    var at = from;
    while (std.mem.indexOfScalarPos(u8, data, at, '<')) |open| {
        if (opening_of(data[open..]) != .text) return @intCast(open);
        at = @intCast(open + 1);
    }
    assert(at <= data.len);
    return @intCast(data.len);
}

/// Whether `name` is one of `list`'s, in any case, as HTML's tag names are matched (13.2.5.8,
/// "tag name state", lowercases them).
pub fn one_of(name: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |item| if (std.ascii.eqlIgnoreCase(name, item)) return true;
    return false;
}

/// Where a tag's name from `from` on ends: at white space, `/` or `>` (HTML 13.2.5.8, "tag name
/// state"), or at the page's end.
fn name_end(data: []const u8, from: u32) u32 {
    assert(from < data.len);
    const end = std.mem.indexOfAnyPos(u8, data, from, "\t\n\x0c\r />") orelse data.len;
    assert(end >= from);
    return @intCast(end);
}

/// Where the raw text of element `name` from `from` on ends: at its end tag, its name in any
/// case (HTML 13.2.5.11, an "appropriate end tag"), or at the page's end without one.
fn raw_text_end(data: []const u8, from: u32, name: []const u8) u32 {
    assert(from <= data.len);
    assert(name.len > 0);
    var at = from;
    while (std.mem.indexOfPos(u8, data, at, "</")) |open| {
        const after = open + "</".len + name.len;
        if (after < data.len and std.ascii.eqlIgnoreCase(data[open + "</".len .. after], name)) {
            if (std.mem.indexOfScalar(u8, "\t\n\x0c\r />", data[after]) != null) {
                return @intCast(open);
            }
        }
        at = @intCast(open + "</".len);
    }
    return @intCast(data.len);
}

/// Where the comment opening at `start` ends (HTML 13.2.5.43 to 13.2.5.52), or the page's end.
/// A `--!>` is looked for no further than the `-->`, so a page of comments is read once.
fn comment_end(data: []const u8, start: u32) u32 {
    assert(std.mem.startsWith(u8, data[start..], "<!--"));
    const from: u32 = @intCast(start + "<!--".len);
    if (std.mem.startsWith(u8, data[from..], ">")) return @intCast(from + ">".len);
    if (std.mem.startsWith(u8, data[from..], "->")) return @intCast(from + "->".len);
    const to_first_end = data[0..past(data, from, "-->")];
    const end = past(to_first_end, from, "--!>");
    assert(end > start);
    return end;
}

/// Where `marker` ends, from `from` on, or the end of the data without one.
fn past(data: []const u8, from: u32, marker: []const u8) u32 {
    assert(from <= data.len);
    assert(marker.len > 0);
    const at = std.mem.indexOfPos(u8, data, from, marker) orelse return @intCast(data.len);
    return @intCast(at + marker.len);
}

/// An attribute's raw value by its name, in any case, as HTML's names are (13.2.5.33, "attribute
/// name state", which lowercases them).
pub fn attribute(attributes: []const u8, name: []const u8) ?[]const u8 {
    assert(name.len > 0);
    assert(attributes.len <= std.math.maxInt(u32));
    var all: xml.Attributes = .{ .text = attributes };
    while (all.next()) |one| {
        if (std.ascii.eqlIgnoreCase(one.name, name)) return one.value;
    }
    return null;
}

/// Where a character reference is read.
pub const Place = enum {
    text,
    /// A name without its `;`, followed by a letter, a digit or `=`, is no reference in one, as
    /// `&copy=1` in an address's query isn't `©=1` (HTML 13.2.5.73).
    attribute,
};

/// `raw`, a page's text or an attribute's value, with its character references read as HTML
/// reads them (HTML 13.2.5.72 to 13.2.5.80), into `alloc`. A `&` that starts none is itself.
pub fn decoded(alloc: std.mem.Allocator, raw: []const u8, place: Place) ![]const u8 {
    assert(raw.len <= std.math.maxInt(u32));
    var out: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    while (std.mem.indexOfScalarPos(u8, raw, at, '&')) |ampersand| {
        const start = at;
        try out.appendSlice(alloc, raw[at..ampersand]);
        var buffer: [unicode.character_bytes_max]u8 = undefined;
        const numbered = ampersand + 1 < raw.len and raw[ampersand + 1] == '#';
        const found = if (numbered)
            numeric(raw, @intCast(ampersand), &buffer)
        else
            named(raw, @intCast(ampersand), place);
        if (found) |reference| {
            try out.appendSlice(alloc, reference.characters);
            at = reference.end;
        } else {
            try out.append(alloc, '&');
            at = @intCast(ampersand + 1);
        }
        assert(at > start);
    }
    try out.appendSlice(alloc, raw[at..]);
    assert(std.mem.indexOfScalar(u8, raw, '&') != null or out.items.len == raw.len);
    return out.items;
}

/// A character reference read: the characters it stands for, and where it ends.
const Reference = struct { characters: []const u8, end: u32 };

/// What every number past the largest code point is held at.
const past_unicode = unicode.code_point_max + 1;

/// The numeric reference at `ampersand`, decimal or after an `x` hexadecimal (HTML 13.2.5.74 to
/// 13.2.5.79), its character encoded into `buffer`: null without digits, its `&#` text.
fn numeric(raw: []const u8, ampersand: u32, buffer: *[unicode.character_bytes_max]u8) ?Reference {
    assert(raw[ampersand] == '&');
    assert(raw[ampersand + 1] == '#');
    var at: u32 = @intCast(ampersand + "&#".len);
    const hex = at < raw.len and (raw[at] == 'x' or raw[at] == 'X');
    if (hex) at += 1;
    const base: u8 = if (hex) 16 else 10;
    const digits_start = at;
    var value: u32 = 0;
    while (at < raw.len) : (at += 1) {
        const digit = std.fmt.charToDigit(raw[at], base) catch break;
        value = @min(value * base + digit, past_unicode);
    }
    if (at == digits_start) return null;
    if (at < raw.len and raw[at] == ';') at += 1;
    const character = referenced(value);
    const characters = unicode.encode(character, buffer).?;
    assert(at > digits_start);
    return .{ .characters = characters, .end = at };
}

/// The character a numeric reference to `value` stands for (HTML 13.2.5.80): the replacement
/// for what's none, and windows-1252's for a C1 control, as old pages meant it.
fn referenced(value: u32) u21 {
    assert(value <= past_unicode);
    const surrogate = value >= surrogates_start and value < surrogates_end;
    const none = value == 0 or surrogate or value > unicode.code_point_max;
    const c1_control = value >= c1_controls_start and value < c1_controls_end;
    const character: u21 = character: {
        if (none) break :character unicode.replacement;
        if (c1_control) break :character encoding.windows_1252_character(@intCast(value));
        break :character @intCast(value);
    };
    assert(character > 0);
    assert(character < surrogates_start or character >= surrogates_end);
    return character;
}

/// The code points kept for UTF-16's surrogates, no characters (Unicode 3.8, D71).
const surrogates_start = 0xd800;
const surrogates_end = 0xe000;
/// The C1 controls (Unicode 23.1), which a numeric reference takes as windows-1252's.
const c1_controls_start = 0x80;
const c1_controls_end = 0xa0;

/// The named reference at `ampersand`: the longest name of the table the text after it starts
/// with (HTML 13.2.5.73), `;` and all where the text has it. Null for none in `place`.
fn named(raw: []const u8, ampersand: u32, place: Place) ?Reference {
    assert(raw[ampersand] == '&');
    const rest = raw[ampersand + 1 ..];
    var alphanumeric: u32 = 0;
    while (alphanumeric < @min(rest.len, entities.name_bytes_max) and
        std.ascii.isAlphanumeric(rest[alphanumeric])) alphanumeric += 1;
    const semicolon = alphanumeric < rest.len and rest[alphanumeric] == ';';
    const longest = @min(alphanumeric + @intFromBool(semicolon), entities.name_bytes_max);
    var length: u32 = longest;
    while (length > 0) : (length -= 1) {
        const entry = entry_of(rest[0..length]) orelse continue;
        const end: u32 = ampersand + 1 + length;
        const closed = rest[length - 1] == ';';
        const runs_on = end < raw.len and (raw[end] == '=' or std.ascii.isAlphanumeric(raw[end]));
        if (place == .attribute and !closed and runs_on) return null;
        assert(entry.characters.len > 0);
        return .{ .characters = entry.characters, .end = end };
    }
    return null;
}

fn entry_of(name: []const u8) ?entities.Entry {
    assert(name.len > 0);
    assert(name.len <= entities.name_bytes_max);
    const index = std.sort.binarySearch(entities.Entry, &entities.entries, name, struct {
        fn order(wanted: []const u8, entry: entities.Entry) std.math.Order {
            return std.mem.order(u8, wanted, entry.name);
        }
    }.order) orelse return null;
    return entities.entries[index];
}

/// How far into a page the encoding its `meta` declares is looked for (HTML 13.2.3.2, "prescan
/// a byte stream to determine its encoding").
const prescan_bytes = 1024;

/// The label of the encoding `html`'s `meta` element declares in its first bytes, by its
/// `charset`, or its `http-equiv` and `content` (HTML 13.2.3.2, the prescan): null for none.
pub fn declared_encoding(html: []const u8) ?[]const u8 {
    assert(html.len <= std.math.maxInt(u32));
    var tokens: Tokens = .init(html[0..@min(html.len, prescan_bytes)]);
    while (tokens.next()) |token| {
        const tag = switch (token) {
            .open => |tag| tag,
            .close, .text => continue,
        };
        if (!std.ascii.eqlIgnoreCase(tag.name, "meta")) continue;
        if (attribute(tag.attributes, "charset")) |label| return label;
        const equiv = attribute(tag.attributes, "http-equiv") orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, equiv, xml.whitespace), "content-type")) {
            continue;
        }
        const content = attribute(tag.attributes, "content") orelse continue;
        return charset_of(content) orelse continue;
    }
    return null;
}

/// ASCII white space (Infra): tab, line feed, form feed, carriage return, space.
const ascii_whitespace = "\t\n\x0c\r ";

/// The encoding's label a `content` like "text/html; charset=iso-8859-1" gives (HTML's
/// "algorithm for extracting a character encoding from a meta element"): null for none.
fn charset_of(content: []const u8) ?[]const u8 {
    assert(content.len <= std.math.maxInt(u32));
    const word = "charset";
    var at: u32 = 0;
    while (std.ascii.findIgnoreCasePos(content, at, word)) |found| {
        at = @intCast(found + word.len);
        var i = past_whitespace(content, at);
        if (i == content.len or content[i] != '=') continue;
        i = past_whitespace(content, i + 1);
        if (i == content.len) return null;
        const quote = content[i];
        if (quote == '"' or quote == '\'') {
            const end = std.mem.indexOfScalarPos(u8, content, i + 1, quote) orelse return null;
            return content[i + 1 .. end];
        }
        const end = std.mem.indexOfAnyPos(u8, content, i, ascii_whitespace ++ ";") orelse
            content.len;
        assert(end > i);
        return content[i..end];
    }
    return null;
}

/// Where the ASCII white space in `text` from `from` on ends.
fn past_whitespace(text: []const u8, from: u32) u32 {
    assert(from <= text.len);
    var at = from;
    while (at < text.len and std.mem.indexOfScalar(u8, ascii_whitespace, text[at]) != null) {
        at += 1;
    }
    assert(at >= from);
    return at;
}

/// `html`'s tokens, written out one after another by their kinds.
fn test_tokens(alloc: std.mem.Allocator, html: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var tokens: Tokens = .init(html);
    while (tokens.next()) |token| switch (token) {
        .open => |tag| try out.print(alloc, "<{s}>", .{tag.name}),
        .close => |name| try out.print(alloc, "</{s}>", .{name}),
        .text => |text| try out.print(alloc, "[{s}]", .{text}),
    };
    return out.items;
}

test "a < that starts no tag is text, and the tag after it still a tag (HTML 13.2.5.6)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const read = try test_tokens(alloc, "<p>a < b<></p><");
    try std.testing.expectEqualStrings("<p>[a < b<>]</p>[<]", read);
}

test "a </ with no letter after it is a bogus comment, one at the page's end text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const read = try test_tokens(arena.allocator(), "a</ x>b</");
    try std.testing.expectEqualStrings("[a][b</]", read);
}

test "a script's, a style's and a title's content is text to its own end tag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page = "<script>w(\"</div><!--\");</scripts></SCRIPT ><p>x</p>" ++
        "<title>A <b> &amp; b</title><style></style><i>";
    const read = try test_tokens(alloc, page);
    const want = "<script>[w(\"</div><!--\");</scripts>]</SCRIPT><p>[x]</p>" ++
        "<title>[A <b> &amp; b]</title><style></style><i>";
    try std.testing.expectEqualStrings(want, read);
}

test "raw text never closed runs to the page's end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const unclosed = try test_tokens(arena.allocator(), "<style>a</styl");
    try std.testing.expectEqualStrings("<style>[a</styl]", unclosed);
}

test "a script's first end tag ends it, one held in its comment too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const read = try test_tokens(arena.allocator(), "<script><!--<script>a</script>b");
    try std.testing.expectEqualStrings("<script>[<!--<script>a]</script>[b]", read);
}

test "a tag's name is as written, a colon and all, never empty (HTML 13.2.5.8)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const read = try test_tokens(alloc, "<a:>x</a:><x:/><o:title>Word's</o:title><o:p></o:p>");
    const want = "<a:>[x]</a:><x:><o:title>[Word's]</o:title><o:p></o:p>";
    try std.testing.expectEqualStrings(want, read);
}

test "inside SVG and MathML a title or a style is markup, and closes itself (13.2.6.5)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page = "<svg><title/><style/></svg><p>x</p><math><mi/></math><title>a<b></title>";
    const read = try test_tokens(alloc, page);
    const want = "<svg><title><style></svg><p>[x]</p><math><mi></math><title>[a<b>]</title>";
    try std.testing.expectEqualStrings(want, read);
}

test "a self-closing flag is taken on foreign elements alone" {
    var tokens: Tokens = .init("<svg><path/></svg><div/>");
    const svg = tokens.next().?.open;
    const path = tokens.next().?.open;
    const svg_end = tokens.next().?.close;
    const div = tokens.next().?.open;
    try std.testing.expect(!svg.self_closing);
    try std.testing.expect(path.self_closing);
    try std.testing.expectEqualStrings("svg", svg_end);
    try std.testing.expect(!div.self_closing);
}

test "comments end as HTML ends them, the empty ones at once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page = "a<!-->b<!--->c<!-- x --!>d<!-- y -->e<!DOCTYPE html>f<?php x ?>g<!-- z";
    try std.testing.expectEqualStrings("[a][b][c][d][e][f][g]", try test_tokens(alloc, page));
}

test "character references are HTML's: every name, without `;` where HTML allows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqual(2231, entities.entries.len);
    for (entities.entries[1..], entities.entries[0 .. entities.entries.len - 1]) |b, a| {
        try std.testing.expect(std.mem.order(u8, a.name, b.name) == .lt);
    }
    const text = "caf&eacute; &laquo;x&raquo; &copy 2026 &notit; &NotEqualTilde; &bogus; &;";
    const want = "caf\u{e9} \u{ab}x\u{bb} \u{a9} 2026 \u{ac}it; \u{2242}\u{338} &bogus; &;";
    try std.testing.expectEqualStrings(want, try decoded(alloc, text, .text));
}

test "no named reference decodes to twice its bytes" {
    for (entities.entries) |entry| {
        const written = "&".len + entry.name.len;
        try std.testing.expect(entry.characters.len < 2 * written);
    }
}

test "in an attribute, a name without its `;` running on is no reference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const query = "a?x=1&copy=2&amp;y&notit&lt;";
    const address = try decoded(arena.allocator(), query, .attribute);
    try std.testing.expectEqualStrings("a?x=1&copy=2&y&notit<", address);
}

test "numeric references: windows-1252's for 0x80 to 0x9F, none for what's no character" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const text = "&#233;&#xE9&#x80;&#150;&#0;&#xd800;&#99999999999;&#;&#x;&#65";
    const want = "\u{e9}\u{e9}\u{20ac}\u{2013}\u{fffd}\u{fffd}\u{fffd}&#;&#x;A";
    try std.testing.expectEqualStrings(want, try decoded(alloc, text, .text));
}

test "a page's declared encoding is read from its meta, by charset or content type" {
    try std.testing.expectEqualStrings("iso-8859-1", declared_encoding(
        "<html><head><meta charset=\"iso-8859-1\"><title>x</title>",
    ).?);
    try std.testing.expectEqualStrings("windows-1252", declared_encoding(
        "<HEAD><META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; CHARSET='windows-1252'\">",
    ).?);
    try std.testing.expectEqualStrings("latin1", declared_encoding(
        "<meta http-equiv=content-type content=\"text/html;charset = latin1 ;x\">",
    ).?);
}

test "an encoding declared in a comment, past the prescan's bytes, or in no shape is none" {
    try std.testing.expectEqual(null, declared_encoding("<!-- <meta charset=latin1> -->"));
    const filler: [prescan_bytes]u8 = @splat('x');
    const late = "<p>" ++ filler ++ "<meta charset=latin1>";
    try std.testing.expectEqual(null, declared_encoding(late));
    try std.testing.expectEqual(null, charset_of("text/html; charset"));
    try std.testing.expectEqual(null, charset_of("text/html; charset=\"latin1"));
}
