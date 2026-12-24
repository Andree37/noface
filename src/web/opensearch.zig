//! A catalog's search, as its OpenSearch description says it (OpenSearch 1.1 Draft 6):
//! the template of the address its results are at (`template`), and that address with
//! the words searched for filled in (`filled`). Only results noface reads as a catalog's
//! page are asked for: an Atom feed. The description is outside data: what can't be read
//! in it is passed over.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");
const search = @import("../model/search.zig");
const feed = @import("feed.zig");
const url = @import("url.zig");

/// A search's address, with its parameters to fill (OpenSearch 1.1, "OpenSearch URL
/// template syntax"), and where its counts start (the `Url` element's `indexOffset` and
/// `pageOffset`, 1 when it doesn't say).
pub const Template = struct {
    address: []const u8,
    index_offset: u32 = 1,
    page_offset: u32 = 1,
};

/// The parameter a template's words go in (OpenSearch 1.1, "The "searchTerms"
/// parameter"): a template without it is no search noface makes (`holds_terms`).
const terms_name = "searchTerms";

/// Whether template `address` holds the words' parameter, as required, "{searchTerms}",
/// or optional, "{searchTerms?}" (OpenSearch 1.1, "OpenSearch URL template syntax":
/// any parameter may be marked optional by a question mark after its name).
pub fn holds_terms(address: []const u8) bool {
    assert(terms_name.len > 0);
    const required = "{" ++ terms_name ++ "}";
    const optional = "{" ++ terms_name ++ "?}";
    return std.mem.indexOf(u8, address, required) != null or
        std.mem.indexOf(u8, address, optional) != null;
}

/// What's `typed` as a catalog's search template, into `buffer`: a web address as the
/// library's search takes one (url.zig `typed_address`) that's a template noface
/// searches by (`searchable`). Null for anything else.
pub fn typed_template(buffer: *[url.typed_bytes_max]u8, typed: []const u8) ?[]const u8 {
    assert(typed.len <= url.typed_most);
    const address = url.typed_address(buffer, typed) orelse return null;
    if (!searchable(address)) return null;
    assert(url.fetchable(address));
    return address;
}

/// Whether `address`, outside data (typed, or a catalog's line), is a template noface
/// searches by: an address it fetches, holding the words' parameter, that, filled, is
/// an address it fetches too (`fill_into`).
pub fn searchable(address: []const u8) bool {
    if (address.len > url.address_bytes_max) return false;
    if (!url.fetchable(address)) return false;
    if (!holds_terms(address)) return false;
    var room: [fill_bytes_max]u8 = undefined;
    const words = "words"; // Any word filled in, to see it makes an address
    const made = fill_into(&room, .{ .address = address }, words);
    if (made) |filled_in| assert(url.fetchable(filled_in));
    return made != null;
}

/// The template of the description in `data`, fetched from `base`, read into `alloc`:
/// its first `Url` of the results (its `rel` holding "results", the default) as an Atom
/// feed (the media type, its parameters aside), with the words' parameter in it. Null
/// for none, or a description past what's read.
pub fn template(alloc: std.mem.Allocator, data: []const u8, base: []const u8) !?Template {
    assert(url.fetchable(base));
    assert(feed.list_bytes_max > 0);
    if (data.len > feed.list_bytes_max) return null;
    var tokens: xml.Tokenizer = .{ .data = xml.without_mark(data) };
    // Bounded: each token moves on through the description
    while (tokens.next()) |token| switch (token) {
        .open => |tag| {
            if (!std.mem.eql(u8, tag.name, "Url")) continue;
            if (try results_template(alloc, tag.attributes, base)) |found| return found;
        },
        .close, .text => {},
    };
    return null;
}

/// The template a `Url` element of `attributes` gives, made whole against `base`: null
/// for one not of an Atom feed's results, or without the words' parameter.
fn results_template(
    alloc: std.mem.Allocator,
    attributes: []const u8,
    base: []const u8,
) !?Template {
    assert(url.fetchable(base));
    const rel = xml.attribute(attributes, "rel") orelse "results";
    if (!feed.holds_token(rel, "results")) return null;
    const given_type = xml.attribute(attributes, "type") orelse return null;
    if (!feed.media_type_is(given_type, "application/atom+xml")) return null;
    const given = xml.attribute(attributes, "template") orelse return null;
    const address = try url.resolve(alloc, base, try xml.decoded(alloc, given)) orelse
        return null;
    if (!holds_terms(address)) return null;
    const found: Template = .{
        .address = address,
        .index_offset = offset_of(attributes, "indexOffset"),
        .page_offset = offset_of(attributes, "pageOffset"),
    };
    assert(url.fetchable(found.address));
    return found;
}

/// The offset attribute `name` gives: 1, the default, where it gives none that reads.
fn offset_of(attributes: []const u8, name: []const u8) u32 {
    assert(name.len > 0);
    const given = xml.attribute(attributes, name) orelse return 1;
    const offset = std.fmt.parseInt(u32, std.mem.trim(u8, given, xml.whitespace), 10) catch
        return 1;
    return offset;
}

/// The address of `t` searching for `terms`, into `alloc`: each parameter filled
/// (`fill`), the words percent-encoded. Null for one past what noface fetches.
pub fn filled(alloc: std.mem.Allocator, t: Template, terms: []const u8) !?[]const u8 {
    assert(terms.len > 0);
    assert(terms.len <= search.query_bytes_max);
    assert(url.fetchable(t.address));
    var out: std.ArrayList(u8) = .empty;
    var rest = t.address;
    // Bounded: each parameter moves on through the template
    while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
        const close = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse break;
        try out.appendSlice(alloc, rest[0..open]);
        try fill(alloc, &out, t, rest[open + 1 .. close], terms);
        rest = rest[close + 1 ..];
    }
    try out.appendSlice(alloc, rest);
    const address = out.items;
    if (address.len > url.address_bytes_max) return null;
    return if (url.fetchable(address)) address else null;
}

/// The room `fill_into` fills a template in: the longest address it gives, and the
/// list it's built in grown past that before it's turned down.
pub const fill_bytes_max = 4 * url.address_bytes_max;

/// The address of `t` searching for `terms` (`filled`), into `buffer`: null for one past
/// what noface fetches, or past the room.
pub fn fill_into(buffer: *[fill_bytes_max]u8, t: Template, terms: []const u8) ?[]const u8 {
    assert(terms.len > 0);
    assert(url.fetchable(t.address));
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    // Out of room is an address past the longest fetched
    const address = filled(fixed.allocator(), t, terms) catch return null;
    if (address) |made| assert(made.len <= url.address_bytes_max);
    return address;
}

/// Parameter `given` of `t`, its name and a question mark after it when it's optional,
/// filled into `out`: the words, percent-encoded; the counts' first numbers, as the
/// template's offsets say; the results a page holds, left to the server where it may be
/// ("OpenSearch URL template syntax": an optional parameter given no value is filled
/// empty), else as many as a page is read to; any language; UTF-8; and any other, its
/// own or another namespace's, left empty (OpenSearch 1.1, "OpenSearch 1.1 parameters").
fn fill(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    t: Template,
    given: []const u8,
    terms: []const u8,
) !void {
    assert(terms.len <= search.query_bytes_max);
    const before = out.items.len;
    const name = std.mem.trimEnd(u8, given, "?");
    const optional = name.len < given.len;
    assert(name.len <= given.len);
    if (std.mem.eql(u8, name, "searchTerms")) {
        try percent_encoded(alloc, out, terms);
    } else if (std.mem.eql(u8, name, "startIndex")) {
        try out.print(alloc, "{d}", .{t.index_offset});
    } else if (std.mem.eql(u8, name, "startPage")) {
        try out.print(alloc, "{d}", .{t.page_offset});
    } else if (std.mem.eql(u8, name, "count") and !optional) {
        try out.print(alloc, "{d}", .{feed.items_max});
    } else if (std.mem.eql(u8, name, "language")) {
        try out.append(alloc, '*');
    } else if (std.mem.eql(u8, name, "inputEncoding") or std.mem.eql(u8, name, "outputEncoding")) {
        try out.appendSlice(alloc, "UTF-8");
    }
    assert(out.items.len >= before);
}

/// `text` percent-encoded into `out` (RFC 3986, 2.1): every byte but the unreserved
/// characters (2.3), a UTF-8 character's bytes each.
fn percent_encoded(alloc: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    assert(text.len <= search.query_bytes_max); // What's typed
    const before = out.items.len;
    for (text) |byte| {
        const unreserved = std.ascii.isAlphanumeric(byte) or
            std.mem.indexOfScalar(u8, "-._~", byte) != null;
        if (unreserved) {
            try out.append(alloc, byte);
        } else {
            try out.print(alloc, "%{X:0>2}", .{byte});
        }
    }
    assert(out.items.len >= before + text.len);
}

test "the first Url of an Atom feed's results is the template, its offsets read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const description =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
        \\<ShortName>Library</ShortName>
        \\<Url type="text/html" template="https://lib.example/find?q={searchTerms}"/>
        \\<Url type="application/atom+xml" rel="suggestions"
        \\ template="https://lib.example/suggest?q={searchTerms}"/>
        \\<Url type="application/atom+xml;profile=opds-catalog" indexOffset="0" pageOffset="2"
        \\ template="/opds/search?q={searchTerms}&amp;start={startIndex?}"/>
        \\</OpenSearchDescription>
    ;
    const t = (try template(alloc, description, "https://lib.example/osd.xml")).?;
    const want = "https://lib.example/opds/search?q={searchTerms}&start={startIndex?}";
    try std.testing.expectEqualStrings(want, t.address);
    try std.testing.expectEqual(@as(u32, 0), t.index_offset);
    try std.testing.expectEqual(@as(u32, 2), t.page_offset);
    // Without the words' parameter, or none of Atom's: no search noface makes
    const wordless = "<OpenSearchDescription><Url type=\"application/atom+xml\" " ++
        "template=\"https://lib.example/all\"/></OpenSearchDescription>";
    try std.testing.expectEqual(null, try template(alloc, wordless, "https://lib.example/"));
    try std.testing.expectEqual(null, try template(alloc, "<html/>", "https://lib.example/"));
}

test "a template is filled: the words encoded, the counts from their offsets, the rest empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const t: Template = .{
        .address = "https://lib.example/s?q={searchTerms}&i={startIndex?}&p={startPage}" ++
            "&n={count?}&l={language}&e={inputEncoding}&a={atom:author?}&x={other?}",
        .index_offset = 0,
    };
    const address = (try filled(alloc, t, "caf\u{e9} & tea")).?;
    const want = "https://lib.example/s?q=caf%C3%A9%20%26%20tea&i=0&p=1&n=&l=*&e=UTF-8&a=&x=";
    try std.testing.expectEqualStrings(want, address);
    // A count the server requires: as many as a page is read to
    const counted = (try filled(alloc, .{ .address = "https://lib.example/s?q={searchTerms}" ++
        "&n={count}" }, "tea")).?;
    const counted_want =
        std.fmt.comptimePrint("https://lib.example/s?q=tea&n={d}", .{feed.items_max});
    try std.testing.expectEqualStrings(counted_want, counted);
    try std.testing.expectEqualStrings(
        "https://lib.example/s?q=a-b_c.d~e",
        (try filled(alloc, .{ .address = "https://lib.example/s?q={searchTerms}" }, "a-b_c.d~e")).?,
    );
}

test "a template filled past the longest address fetched gives none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const xs: [url.address_bytes_max]u8 = @splat('x');
    const long = "https://lib.example/" ++ xs ++ "?q={searchTerms}";
    try std.testing.expectEqual(null, try filled(alloc, .{ .address = long }, "words"));
}

test "a template typed is an address with the words' parameter, its scheme added" {
    var buffer: [url.typed_bytes_max]u8 = undefined;
    const typed = "lib.example/opds/search?q={searchTerms}";
    const t = typed_template(&buffer, typed).?;
    try std.testing.expectEqualStrings("https://lib.example/opds/search?q={searchTerms}", t);
    try std.testing.expectEqual(null, typed_template(&buffer, "https://lib.example/opds"));
    try std.testing.expectEqual(null, typed_template(&buffer, "{searchTerms}"));
    try std.testing.expectEqual(null, typed_template(&buffer, "ftp://lib.example/{searchTerms}"));
}

test "only an address with the words' parameter, fetched and fetchable filled, searches" {
    try std.testing.expect(searchable("https://lib.example/s?q={searchTerms}"));
    const xs: [url.address_bytes_max]u8 = @splat('x');
    const refused = [_][]const u8{
        "search here",
        "ftp://lib.example/{searchTerms}",
        "https://lib.example/opds",
        "{searchTerms}",
        "",
        "https://lib.example/" ++ xs ++ "?q={searchTerms}",
    };
    for (refused) |address| try std.testing.expect(!searchable(address));
}

test "a template whose words' parameter is marked optional is still a search" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // OpenSearch 1.1, "OpenSearch URL template syntax": any parameter, searchTerms among
    // them, may be written "{name?}"
    const optional = "https://lib.example/s?q={searchTerms?}";
    const description = "<OpenSearchDescription><Url type=\"application/atom+xml\" " ++
        "template=\"" ++ optional ++ "\"/></OpenSearchDescription>";
    try std.testing.expect(try template(alloc, description, "https://lib.example/") != null);
    try std.testing.expect(searchable(optional));
    const filled_in = (try filled(alloc, .{ .address = optional }, "tea")).?;
    try std.testing.expectEqualStrings("https://lib.example/s?q=tea", filled_in);
}
