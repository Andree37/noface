//! A forgiving tokenizer for the XML inside books: an EPUB's XHTML and package, and the SVG
//! pictures books hold. Tags, their attributes, and text; comments, processing instructions
//! and doctypes are passed over. Broken markup gives fewer or odder tokens, never an error.
const std = @import("std");
const assert = std.debug.assert;
const unicode = @import("../text/unicode.zig");

pub const Tag = struct {
    /// Without any namespace prefix, so "dc:title" is "title".
    name: []const u8,
    /// The raw attribute text, read with `attribute`.
    attributes: []const u8,
    self_closing: bool,
};

pub const Token = union(enum) {
    open: Tag,
    /// The closing tag's name, without prefix.
    close: []const u8,
    /// Raw text, its entities still encoded (`decode`).
    text: []const u8,
};

/// The most a book's markup may be (epub/zip.zig `size_max` is far less), so a position in it
/// fits in 32 bits.
const data_size_max = std.math.maxInt(u32);
/// White space (XML 1.0, 2.3): a vertical tab and a form feed aren't characters of XML at all.
pub const whitespace = " \t\r\n";
const comment_open = "<!--";
const cdata_open = "<![CDATA[";
const cdata_close = "]]>";
/// Longer names between `&` and `;` aren't entities, the longest known being "hellip": the `;`
/// is looked for no further, so a chapter of `&`s is read once.
const entity_name_length_limit = 12;

const named_entities = [_]struct { []const u8, u21 }{
    .{ "amp", '&' },      .{ "lt", '<' },       .{ "gt", '>' },
    .{ "quot", '"' },     .{ "apos", '\'' },    .{ "nbsp", 0xa0 },
    .{ "mdash", 0x2014 }, .{ "ndash", 0x2013 }, .{ "hellip", 0x2026 },
    .{ "lsquo", 0x2018 }, .{ "rsquo", 0x2019 }, .{ "ldquo", 0x201c },
    .{ "rdquo", 0x201d },
};

comptime {
    for (named_entities) |named| {
        assert(named[0].len > 0);
        assert(named[0].len < entity_name_length_limit);
    }
}

pub const Tokenizer = struct {
    data: []const u8,
    position: u32 = 0,
    /// Where the last token given starts in `data`: a tag's `<`, a text's first byte, a
    /// CDATA section's `<![CDATA[`.
    token_start: u32 = 0,

    /// The next token, or null at the end of the data.
    pub fn next(t: *Tokenizer) ?Token {
        assert(t.data.len <= data_size_max);
        assert(t.position <= t.data.len);
        const data = t.data;
        while (t.position < data.len) {
            const start = t.position;
            const rest = data[start..];
            t.token_start = start;
            if (!starts_markup(data, start)) {
                t.position = text_end(data, start);
                return .{ .text = data[start..t.position] };
            }
            if (std.mem.startsWith(u8, rest, comment_open)) {
                t.position = skip_past(data, start, "-->");
            } else if (std.mem.startsWith(u8, rest, cdata_open)) {
                return t.next_cdata();
            } else if (std.mem.startsWith(u8, rest, "<?") or std.mem.startsWith(u8, rest, "<!")) {
                t.position = skip_past(data, start, ">");
            } else {
                return t.next_tag();
            }
            assert(t.position > start);
        }
        return null;
    }

    /// A CDATA section's text, as written, its `<` and `&` characters of it.
    fn next_cdata(t: *Tokenizer) Token {
        const data = t.data;
        assert(std.mem.startsWith(u8, data[t.position..], cdata_open));
        const start = t.position + cdata_open.len;
        const end = std.mem.indexOfPos(u8, data, start, cdata_close) orelse data.len;
        t.position = @intCast(@min(data.len, end + cdata_close.len));
        assert(t.position >= start);
        return .{ .text = data[start..end] };
    }

    /// An opening or closing tag, from its `<`: null when it never closes, nothing left
    /// after it.
    fn next_tag(t: *Tokenizer) ?Token {
        const data = t.data;
        assert(data[t.position] == '<');
        const end = std.mem.indexOfScalarPos(u8, data, t.position, '>') orelse {
            t.position = @intCast(data.len);
            return null;
        };
        const inside = data[t.position + 1 .. end];
        t.position = @intCast(end + 1);
        assert(t.position <= data.len);
        if (inside.len > 0 and inside[0] == '/') {
            return .{ .close = local_name(std.mem.trim(u8, inside[1..], whitespace)) };
        }
        const self_closing = inside.len > 0 and inside[inside.len - 1] == '/';
        const body = if (self_closing) inside[0 .. inside.len - 1] else inside;
        const name_end = std.mem.indexOfAny(u8, body, whitespace) orelse body.len;
        return .{ .open = .{
            .name = local_name(body[0..name_end]),
            .attributes = body[name_end..],
            .self_closing = self_closing,
        } };
    }
};

/// Whether markup starts at `at`: a comment, a CDATA section, or a tag, an instruction or a
/// declaration, whose `<`, `</`, `<?` or `<!` a name follows.
fn starts_markup(data: []const u8, at: u32) bool {
    // XML 1.0, 2.5 to 2.8, 3.1
    assert(at < data.len);
    const rest = data[at..];
    if (rest[0] != '<') return false;
    if (std.mem.startsWith(u8, rest, comment_open)) return true;
    if (std.mem.startsWith(u8, rest, cdata_open)) return true;
    const marked = rest.len > 1 and std.mem.indexOfScalar(u8, "/!?", rest[1]) != null;
    const name_at: u32 = if (marked) 2 else 1;
    if (name_at >= rest.len) return false;
    const character = unicode.character_at(rest, name_at) orelse return false;
    return is_name_start(character.cp);
}

/// Where the text at `from` ends: at the next markup, or the end of the data.
fn text_end(data: []const u8, from: u32) u32 {
    assert(!starts_markup(data, from));
    var at = from;
    while (std.mem.indexOfScalarPos(u8, data, at, '<')) |open| {
        if (starts_markup(data, @intCast(open))) return @intCast(open);
        at = @intCast(open + 1);
    }
    assert(at <= data.len);
    return @intCast(data.len);
}

/// Whether a name may start with `character`: XML's NameStartChar.
fn is_name_start(character: u21) bool {
    // XML 1.0, 2.3
    return switch (character) {
        ':', '_', 'A'...'Z', 'a'...'z' => true,
        0xc0...0xd6, 0xd8...0xf6, 0xf8...0x2ff => true,
        0x370...0x37d, 0x37f...0x1fff, 0x200c...0x200d => true,
        0x2070...0x218f, 0x2c00...0x2fef, 0x3001...0xd7ff => true,
        0xf900...0xfdcf, 0xfdf0...0xfffd, 0x10000...0xeffff => true,
        else => false,
    };
}

/// Where `marker` ends, from `from` on, or the end of the data without one.
fn skip_past(data: []const u8, from: u32, marker: []const u8) u32 {
    assert(from < data.len);
    assert(marker.len > 0);
    const at = std.mem.indexOfPos(u8, data, from, marker) orelse return @intCast(data.len);
    return @intCast(at + marker.len);
}

/// "dc:title" -> "title".
pub fn local_name(name: []const u8) []const u8 {
    const colon = std.mem.lastIndexOfScalar(u8, name, ':') orelse return name;
    const local = name[colon + 1 ..];
    assert(local.len < name.len);
    assert(std.mem.indexOfScalar(u8, local, ':') == null);
    return local;
}

/// Whether `byte` is white space as XML has it (`whitespace`).
pub fn is_space(byte: u8) bool {
    return std.mem.indexOfScalar(u8, whitespace, byte) != null;
}

/// The first position from `from` on that isn't whitespace, or the end.
fn skip_whitespace(text: []const u8, from: u32) u32 {
    assert(text.len <= data_size_max);
    assert(from <= text.len);
    var at = from;
    while (at < text.len and is_space(text[at])) at += 1;
    return at;
}

/// A tag's attributes, read from its raw attribute text one at a time.
pub const Attributes = struct {
    text: []const u8,
    at: u32 = 0,

    pub const Attribute = struct {
        /// Without its prefix.
        name: []const u8,
        /// With its prefix, if it has one.
        written: []const u8,
        /// As written, its entities still encoded.
        value: []const u8,
    };

    /// The next attribute, or null past the last.
    pub fn next(a: *Attributes) ?Attribute {
        assert(a.text.len <= data_size_max);
        assert(a.at <= a.text.len);
        const text = a.text;
        const start = skip_whitespace(text, a.at);
        a.at = start;
        if (start == text.len) return null;
        while (a.at < text.len and text[a.at] != '=' and !is_space(text[a.at])) a.at += 1;
        const written = text[start..a.at];
        const value = a.next_value();
        assert(a.at > start);
        return .{ .name = local_name(written), .written = written, .value = value };
    }

    /// The value of the name just read: empty for a name alone.
    fn next_value(a: *Attributes) []const u8 {
        // HTML 13.1.2.3
        const text = a.text;
        const name_end = a.at;
        a.at = skip_whitespace(text, name_end);
        assert(a.at >= name_end);
        if (a.at == text.len or text[a.at] != '=') return "";
        a.at = skip_whitespace(text, a.at + 1);
        if (a.at == text.len) return "";
        const start = a.at;
        const quote = text[start];
        if (quote == '"' or quote == '\'') {
            const end = std.mem.indexOfScalarPos(u8, text, start + 1, quote) orelse text.len;
            a.at = @intCast(@min(text.len, end + 1));
            return text[start + 1 .. end];
        }
        const end = std.mem.indexOfAnyPos(u8, text, start, whitespace) orelse text.len;
        a.at = @intCast(end);
        assert(a.at > start);
        return text[start..end];
    }
};

/// An attribute's raw value, matching its name without prefix: `attribute(a, "href")`.
pub fn attribute(attributes: []const u8, name: []const u8) ?[]const u8 {
    assert(attributes.len <= data_size_max);
    assert(name.len > 0);
    var all: Attributes = .{ .text = attributes };
    while (all.next()) |one| {
        if (std.mem.eql(u8, one.name, name)) return one.value;
    }
    return null;
}

/// The label of the encoding `data`'s XML declaration names (XML 1.0, 2.8 and 4.3.3): null
/// for no declaration at its start, past a byte order mark, or one naming none.
pub fn declared_encoding(data: []const u8) ?[]const u8 {
    assert(data.len <= data_size_max);
    const rest = without_mark(data);
    const opening = "<?xml";
    if (!std.mem.startsWith(u8, rest, opening)) return null;
    // XML 1.0, 2.6
    const is_instruction = rest.len == opening.len or !is_space(rest[opening.len]);
    if (is_instruction) return null;
    const end = std.mem.indexOf(u8, rest, "?>") orelse return null;
    assert(end >= opening.len);
    return attribute(rest[opening.len..end], "encoding");
}

/// `data` past a UTF-8 byte order mark, if it starts with one (XML 1.0, 4.3.3).
pub fn without_mark(data: []const u8) []const u8 {
    const mark = "\xef\xbb\xbf";
    const rest = if (std.mem.startsWith(u8, data, mark)) data[mark.len..] else data;
    assert(rest.len + mark.len >= data.len);
    return rest;
}

/// `text`, an attribute's value say, with its entities decoded (XML 1.0, 3.3.3): `text`
/// itself when it has none, or else in `alloc`.
pub fn decoded(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '&') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    try decode(&out, alloc, text);
    assert(out.items.len <= text.len);
    return out.items;
}

/// Appends text with its entities decoded. Unknown entities are kept as written.
pub fn decode(out: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8) !void {
    assert(text.len <= data_size_max);
    var at: u32 = 0;
    while (at < text.len) {
        const start = at;
        const ampersand = std.mem.indexOfScalarPos(u8, text, at, '&') orelse {
            try out.appendSlice(alloc, text[at..]);
            return;
        };
        try out.appendSlice(alloc, text[at..ampersand]);
        const longest_end = @min(text.len, ampersand + entity_name_length_limit + 1);
        const within = text[0..longest_end];
        if (std.mem.indexOfScalarPos(u8, within, ampersand + 1, ';')) |semicolon| {
            if (entity(text[ampersand + 1 .. semicolon])) |character| {
                var encoded: [4]u8 = undefined;
                try out.appendSlice(alloc, unicode.encode(character, &encoded).?);
                at = @intCast(semicolon + 1);
                assert(at > start);
                continue;
            }
        }
        try out.append(alloc, '&');
        at = @intCast(ampersand + 1);
        assert(at > start);
    }
}

/// The character an entity's name stands for, or null when it isn't one ("&;" isn't).
fn entity(name: []const u8) ?u21 {
    assert(name.len < entity_name_length_limit);
    if (name.len == 0) return null;
    if (name[0] == '#') return entity_numeric(name);
    for (named_entities) |named| {
        if (std.mem.eql(u8, named[0], name)) return named[1];
    }
    return null;
}

/// "#233" or "#xe9": a character by its number, if it is one.
fn entity_numeric(name: []const u8) ?u21 {
    assert(name.len > 0);
    assert(name[0] == '#');
    const hex = name.len > 1 and (name[1] == 'x' or name[1] == 'X');
    const digits = name[if (hex) 2 else 1..];
    const value = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch return null;
    const is_surrogate = value >= 0xd800 and value <= 0xdfff;
    if (value == 0 or is_surrogate or value > unicode.code_point_max) return null;
    return value;
}

test "tags, attributes and text come out in order" {
    var t = Tokenizer{
        .data = "<?xml version=\"1.0\"?><!-- note --><dc:title id='t'>A &amp; B</dc:title><br/>",
    };
    const open = t.next().?.open;
    try std.testing.expectEqualStrings("title", open.name);
    try std.testing.expectEqualStrings("t", attribute(open.attributes, "id").?);
    try std.testing.expectEqualStrings("A &amp; B", t.next().?.text);
    try std.testing.expectEqualStrings("title", t.next().?.close);
    try std.testing.expect(t.next().?.open.self_closing);
    try std.testing.expect(t.next() == null);
}

test "attributes read with any quoting, and missing ones are null" {
    const a = " href=\"ch1.xhtml#n2\" xml:lang=en  data-x='y'";
    try std.testing.expectEqualStrings("ch1.xhtml#n2", attribute(a, "href").?);
    try std.testing.expectEqualStrings("en", attribute(a, "lang").?);
    try std.testing.expectEqualStrings("y", attribute(a, "data-x").?);
    try std.testing.expect(attribute(a, "src") == null);
}

test "an attribute without a value is there, its value empty, and those after it are read" {
    // HTML 13.1.2.3
    const a = " hidden id = 'x' reversed\nstart=3 open=";
    for ([_][]const u8{ "hidden", "reversed", "open" }) |name| {
        try std.testing.expectEqualStrings("", attribute(a, name).?);
    }
    try std.testing.expectEqualStrings("x", attribute(a, "id").?);
    try std.testing.expectEqualStrings("3", attribute(a, "start").?);
    var none: Attributes = .{ .text = " \n" };
    for (0..2) |_| try std.testing.expect(none.next() == null);
}

test "an XML declaration's encoding is read from it, past a byte order mark" {
    const latin = "<?xml version=\"1.0\" encoding='ISO-8859-1'?><rss/>";
    try std.testing.expectEqualStrings("ISO-8859-1", declared_encoding(latin).?);
    const marked = "\xef\xbb\xbf<?xml version=\"1.0\" encoding=\"utf-8\" ?><rss/>";
    try std.testing.expectEqualStrings("utf-8", declared_encoding(marked).?);
}

test "a declaration not at the start, never closed, or naming no encoding names none" {
    const names_none = "<?xml version=\"1.0\"?><rss/>";
    const after_a_space = " <?xml encoding=\"latin1\"?>";
    const another_instruction = "<?xml-stylesheet encoding=\"x\"?>";
    const never_closed = "<?xml encoding=\"latin1\"";
    for ([_][]const u8{
        names_none, after_a_space, another_instruction, never_closed,
    }) |data| try std.testing.expectEqual(null, declared_encoding(data));
}

test "white space is XML's four, no vertical tab or form feed" {
    for (" \t\r\n") |byte| try std.testing.expect(is_space(byte));
    for ("\x0b\x0c\x00a") |byte| try std.testing.expect(!is_space(byte));
}

test "a form feed is no gap between an attribute's name and its value" {
    try std.testing.expect(attribute("x\x0c=\"1\"", "x") == null);
}

test "entities decode, unknown ones stay" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try decode(&out, alloc, "caf&#233; &#x2014; &lt;b&gt; &bogus; &");
    try std.testing.expectEqualStrings("caf\u{e9} \u{2014} <b> &bogus; &", out.items);
}

/// `decode`, looking for each `&`'s `;` anywhere after it: the oracle that the bounded
/// search gives the same text.
fn test_decode_unbounded(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    text: []const u8,
) !void {
    assert(text.len <= data_size_max);
    var at: u32 = 0;
    while (at < text.len) {
        const ampersand = std.mem.indexOfScalarPos(u8, text, at, '&') orelse {
            return out.appendSlice(alloc, text[at..]);
        };
        try out.appendSlice(alloc, text[at..ampersand]);
        const semicolon = std.mem.indexOfScalarPos(u8, text, ampersand, ';') orelse {
            return out.appendSlice(alloc, text[ampersand..]);
        };
        const name = text[ampersand + 1 .. semicolon];
        if (name.len < entity_name_length_limit) {
            if (entity(name)) |code_point| {
                var encoded: [4]u8 = undefined;
                try out.appendSlice(alloc, unicode.encode(code_point, &encoded).?);
                at = @intCast(semicolon + 1);
                continue;
            }
        }
        try out.append(alloc, '&');
        at = @intCast(ampersand + 1);
    }
}

test "entities decode the same with each `;` looked for only as far as the longest name" {
    const alloc = std.testing.allocator;
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(alloc);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(alloc);
    var prng = std.Random.DefaultPrng.init(0x26_3b);
    const random = prng.random();
    const alphabet = "&;#x0123456789amplthellipquotnbsp ";
    var buf: [64]u8 = undefined;
    for (0..50_000) |_| {
        const len = random.uintLessThan(usize, buf.len);
        for (buf[0..len]) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        got.clearRetainingCapacity();
        want.clearRetainingCapacity();
        try decode(&got, alloc, buf[0..len]);
        try test_decode_unbounded(&want, alloc, buf[0..len]);
        try std.testing.expectEqualStrings(want.items, got.items);
    }
}

test "a chapter of `&`s with one `;` at its end is kept as it's written" {
    const alloc = std.testing.allocator;
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(alloc);
    const ampersands = try alloc.alloc(u8, 400_000);
    defer alloc.free(ampersands);
    @memset(ampersands, '&');
    ampersands[ampersands.len - 1] = ';';
    try decode(&got, alloc, ampersands);
    try std.testing.expectEqualStrings(ampersands, got.items);
}

test "CDATA comes out as text, markup and all" {
    var t = Tokenizer{ .data = "<p><![CDATA[a <b> c]]></p>" };
    try std.testing.expectEqualStrings("p", t.next().?.open.name);
    try std.testing.expectEqualStrings("a <b> c", t.next().?.text);
    try std.testing.expectEqualStrings("p", t.next().?.close);
    try std.testing.expect(t.next() == null);
}

test "a `<` no markup starts with is text, and the markup after it is read" {
    // XML 1.0, 2.4
    const stray = [_][]const u8{
        "a < b",      "<",       "<3 <3",  "1 <\u{d7}2", "<>",       "<\xff",
        "\u{e9}<= x", "I </3 u", "</",     "</>",        "a <! b",   "<!",
        "<!-",        "<![x",    "a <? b", "<?",         "<!> <?> ",
    };
    for (stray) |text| {
        const alloc = std.testing.allocator;
        const data = try std.mem.concat(alloc, u8, &.{ "<p>", text, "</p>", text });
        defer alloc.free(data);
        var t: Tokenizer = .{ .data = data };
        try std.testing.expectEqualStrings("p", t.next().?.open.name);
        try std.testing.expectEqualStrings(text, t.next().?.text);
        try std.testing.expectEqualStrings("p", t.next().?.close);
        try std.testing.expectEqualStrings(text, t.next().?.text);
        try std.testing.expect(t.next() == null);
    }
    var named: Tokenizer = .{ .data = "<!DOCTYPE a><?b c?><!-- d --><\u{e9}t\u{e9}/><_a/><b:c/>" };
    for ([_][]const u8{ "\u{e9}t\u{e9}", "_a", "c" }) |name| {
        try std.testing.expectEqualStrings(name, named.next().?.open.name);
    }
}

test "random markup never crashes the tokenizer" {
    var prng = std.Random.DefaultPrng.init(0x786d6c);
    const random = prng.random();
    const alphabet = "<>/=\"' &;#x!-?[]abcdpq:\n";
    var buf: [256]u8 = undefined;
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    for (0..20_000) |_| {
        const len = random.uintLessThan(usize, buf.len);
        for (buf[0..len]) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        var t = Tokenizer{ .data = buf[0..len] };
        var guard: usize = 0;
        while (t.next()) |tok| : (guard += 1) {
            if (guard > len + 2) return error.TokenizerStalled;
            switch (tok) {
                .open => |o| _ = attribute(o.attributes, "href"),
                .text => |s| {
                    out.clearRetainingCapacity();
                    try decode(&out, alloc, s);
                },
                .close => {},
            }
        }
    }
}
