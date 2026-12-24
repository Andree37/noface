//! Web addresses as an article needs them (RFC 3986): the site a page is on, and an
//! address a page gives (a picture's), relative to the page or not, made whole. Only
//! http and https are fetched; anything else is no address to fetch. And whether a
//! search's template address holds its words' parameter (OpenSearch 1.1).
const std = @import("std");
const assert = std.debug.assert;
const search = @import("../model/search.zig");

/// The parameter a template's words go in (OpenSearch 1.1, "The "searchTerms"
/// parameter"): a template without it is no search noface makes (`holds_terms`).
pub const terms_name = "searchTerms";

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

/// Whether `address` is one noface fetches: http or https, with a host.
pub fn fetchable(address: []const u8) bool {
    const rest = after_scheme(address) orelse return false;
    assert(rest.len < address.len);
    return host_of(rest).len > 0;
}

/// What follows `http://` or `https://` in `address`, by its scheme in any case: null
/// for another scheme or none.
fn after_scheme(address: []const u8) ?[]const u8 {
    for ([_][]const u8{ "https://", "http://" }) |scheme| {
        if (address.len < scheme.len) continue;
        if (std.ascii.eqlIgnoreCase(address[0..scheme.len], scheme)) return address[scheme.len..];
    }
    return null;
}

/// The host at the start of `rest`, an address past its scheme: up to its path, query or
/// fragment, without a user or a port.
fn host_of(rest: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    assert(end <= rest.len);
    var named = rest[0..end];
    if (std.mem.lastIndexOfScalar(u8, named, '@')) |at| named = named[at + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, named, ':')) |at| named = named[0..at];
    assert(named.len <= end);
    return named;
}

/// The site `address` is on: its host, without "www.". Empty for an address noface
/// doesn't fetch.
pub fn host(address: []const u8) []const u8 {
    const rest = after_scheme(address) orelse return "";
    const whole = host_of(rest);
    assert(whole.len <= rest.len);
    const www = "www.";
    const site = if (whole.len > www.len and std.ascii.eqlIgnoreCase(whole[0..www.len], www))
        whole[www.len..]
    else
        whole;
    assert(site.len <= whole.len);
    return site;
}

/// The longest address typed (`typed_address`): what's typed, with a scheme added.
pub const typed_bytes_max = typed_most + "https://".len;
/// The most bytes typed into the library's search.
pub const typed_most = search.query_bytes_max;
/// The longest address fetched: past any a list's item has, or one typed.
pub const address_bytes_max = 4 * typed_bytes_max;

/// What's `typed` into the library's search as a web address to fetch, into `buffer`:
/// one word, an address with its scheme, or a site's name and path without one (a dot
/// in the name, and no character a name doesn't have), which is taken as https. Null
/// for anything else, as it's a search's words.
pub fn typed_address(buffer: *[typed_bytes_max]u8, typed: []const u8) ?[]const u8 {
    assert(typed.len <= typed_most);
    const word = std.mem.trim(u8, typed, " ");
    if (word.len == 0 or std.mem.indexOfScalar(u8, word, ' ') != null) return null;
    if (after_scheme(word) != null) {
        if (!fetchable(word)) return null;
        @memcpy(buffer[0..word.len], word);
        return buffer[0..word.len];
    }
    const name = host_of(word);
    if (std.mem.indexOfScalar(u8, name, '.') == null) return null; // A word, or a name alone
    if (name[0] == '.' or name[name.len - 1] == '.') return null; // "e.g." and the like
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return null;
    }
    const scheme = "https://";
    @memcpy(buffer[0..scheme.len], scheme);
    @memcpy(buffer[scheme.len..][0..word.len], word);
    const address = buffer[0 .. scheme.len + word.len];
    assert(fetchable(address));
    return address;
}

/// `reference`, as the page at `base` gives it, made a whole address into `alloc` (RFC
/// 3986, 5.2.2, without dot segments removed, which servers read alike): null for one
/// that isn't to fetch (another scheme, no host, or none to make). Whatever it gives is
/// `fetchable`, and one word (`one_word`): what can't be in one percent-encoded.
pub fn resolve(alloc: std.mem.Allocator, base: []const u8, reference: []const u8) !?[]const u8 {
    assert(fetchable(base));
    // Its spaces and C0 controls at either end dropped, and its tabs and line breaks
    // wherever they are, as a browser drops them (the WHATWG URL standard, 4.4, "basic
    // URL parser"), so one address is one line
    var kept: std.ArrayList(u8) = .empty;
    for (std.mem.trim(u8, reference, &c0_or_space)) |byte| {
        if (byte != '\t' and byte != '\r' and byte != '\n') try kept.append(alloc, byte);
    }
    if (kept.items.len == 0) return null;
    const whole = try joined(alloc, base, kept.items) orelse return null;
    const address = try one_word(alloc, whole);
    assert(fetchable(address));
    return address;
}

/// The bytes a reference is trimmed of at either end: the C0 controls and the space
/// (the WHATWG URL standard, 4.4, "C0 control or space").
const c0_or_space = blk: {
    var bytes: [' ' + 1]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = i;
    break :blk bytes;
};

/// `reference`, not empty, made whole against `base` (RFC 3986, 5.2.2, "Transform
/// References"), into `alloc`: null for one not to fetch.
fn joined(alloc: std.mem.Allocator, base: []const u8, reference: []const u8) !?[]const u8 {
    assert(reference.len > 0);
    if (after_scheme(reference) != null) {
        return if (fetchable(reference)) reference else null;
    }
    // Another scheme (data:, mailto:, javascript:): none to fetch
    if (std.mem.indexOfScalar(u8, reference, ':')) |colon| {
        const slash = std.mem.indexOfAny(u8, reference, "/?#") orelse reference.len;
        if (colon < slash) return null;
    }
    const scheme_end = std.mem.indexOf(u8, base, "://").? + "://".len;
    assert(scheme_end < base.len); // A host follows (`fetchable`)
    const rest = base[scheme_end..];
    const authority_end = scheme_end + (std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len);
    const path_end = authority_end + (std.mem.indexOfAny(u8, base[authority_end..], "?#") orelse
        base.len - authority_end);
    const query_end = path_end + (std.mem.indexOfScalar(u8, base[path_end..], '#') orelse
        base.len - path_end);
    assert(authority_end <= path_end);
    assert(path_end <= query_end);
    const whole = switch (reference[0]) {
        // Its own host after the base's scheme: none ("//", "///a") is no address
        '/' => if (std.mem.startsWith(u8, reference, "//"))
            try std.mem.concat(alloc, u8, &.{ base[0 .. scheme_end - "//".len], reference })
        else
            try std.mem.concat(alloc, u8, &.{ base[0..authority_end], reference }),
        // No path: the base's, with this query; or the base's and its query, with this
        // fragment
        '?' => try std.mem.concat(alloc, u8, &.{ base[0..path_end], reference }),
        '#' => try std.mem.concat(alloc, u8, &.{ base[0..query_end], reference }),
        // Relative to the page's folder: its path up to its last slash, "/" for a base
        // with no path (5.2.3, "Merge Paths")
        else => merged: {
            const slash = std.mem.lastIndexOfScalar(u8, base[authority_end..path_end], '/');
            const folder_end = if (slash) |at| authority_end + at + 1 else authority_end;
            const separator: []const u8 = if (slash == null) "/" else "";
            const parts = .{ base[0..folder_end], separator, reference };
            break :merged try std.mem.concat(alloc, u8, &parts);
        },
    };
    return if (fetchable(whole)) whole else null;
}

/// `address` with each C0 control and space percent-encoded, into `alloc`: one word, as
/// a file of addresses keeps it (source_lines.zig). These are the part of the WHATWG URL
/// standard's sets (1.3: the C0 controls of the "C0 control percent-encode set", and the
/// space the fragment, query and path sets add) that splits a word; the rest of those
/// sets (DEL, past ASCII, quotes, angle brackets) is left as the page wrote it, as one
/// word holds it and a server reads it alike.
fn one_word(alloc: std.mem.Allocator, address: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (address) |byte| {
        if (byte > ' ') {
            try out.append(alloc, byte);
        } else {
            try out.print(alloc, "%{X:0>2}", .{byte});
        }
    }
    assert(is_one_word(out.items));
    assert(out.items.len >= address.len);
    return out.items;
}

/// Whether `address` is one word: no space or C0 control in it, as `resolve` gives
/// every address, and a file of addresses reads one back whole (source_lines.zig).
pub fn is_one_word(address: []const u8) bool {
    for (address) |byte| {
        if (byte <= ' ') return false;
    }
    return true;
}

test "a page's site is its host, without www" {
    try std.testing.expectEqualStrings("without.boats", host("https://without.boats/blog/x/"));
    try std.testing.expectEqualStrings("example.org", host("HTTP://www.example.org:8080/a?b"));
    try std.testing.expectEqualStrings("", host("ftp://example.org/"));
    try std.testing.expect(fetchable("https://a.b/c"));
    try std.testing.expect(!fetchable("https:///c"));
    try std.testing.expect(!fetchable("example.org"));
}

test "an address a page gives is made whole against the page's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const base = "https://site.org/blog/post/?x=1";
    const cases = [_][2][]const u8{
        .{ "pic.png", "https://site.org/blog/post/pic.png" },
        .{ "/img/a.jpg", "https://site.org/img/a.jpg" },
        .{ "//cdn.org/a.jpg", "https://cdn.org/a.jpg" },
        .{ "http://other.org/b.jpg", "http://other.org/b.jpg" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], (try resolve(alloc, base, case[0])).?);
    }
    const at_root = (try resolve(alloc, "https://s.org", "a.jpg")).?;
    try std.testing.expectEqualStrings("https://s.org/a.jpg", at_root);
    try std.testing.expectEqual(null, try resolve(alloc, base, "data:image/png;base64,AA"));
    try std.testing.expectEqual(null, try resolve(alloc, base, "mailto:a@b.c"));
    try std.testing.expectEqual(null, try resolve(alloc, base, "  "));
    // A host of its own that's empty: no address
    try std.testing.expectEqual(null, try resolve(alloc, base, "//"));
    try std.testing.expectEqual(null, try resolve(alloc, base, "///post"));
    // A line break inside one, as a page may write it, is no part of it; a space or a
    // control is percent-encoded, so the address is one word
    const broken = (try resolve(alloc, base, "/img/\n  a.jpg")).?;
    try std.testing.expectEqualStrings("https://site.org/img/%20%20a.jpg", broken);
    const spaced = (try resolve(alloc, base, "http://x.org/my file\x01.png")).?;
    try std.testing.expectEqualStrings("http://x.org/my%20file%01.png", spaced);
}

test "an address is told from a search's words as it's typed" {
    var buffer: [typed_bytes_max]u8 = undefined;
    const given = "https://without.boats/blog/why-async-rust/";
    try std.testing.expectEqualStrings(given, typed_address(&buffer, given).?);
    const bare = "without.boats/blog/why-async-rust/";
    try std.testing.expectEqualStrings(given, typed_address(&buffer, bare).?);
    const words_typed = [_][]const u8{ "war and peace", "tolstoy", "e.g.", "a..", "dr. no", "" };
    for (words_typed ++ [_][]const u8{"ftp://x.org"}) |words| {
        try std.testing.expectEqual(null, typed_address(&buffer, words));
    }
}

test "a reference of a query or a fragment alone keeps the base's path (RFC 3986, 5.2.2)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A catalog's next page written `<link rel="next" href="?page=2"/>`: R.path empty, so
    // T.path = Base.path, T.query = R.query
    const base = "https://lib.example/opds/popular?page=1";
    const next = (try resolve(alloc, base, "?page=2")).?;
    try std.testing.expectEqualStrings("https://lib.example/opds/popular?page=2", next);
    // RFC 3986, 5.4.1's own examples
    const rfc_base = "http://a/b/c/d;p?q";
    const query = (try resolve(alloc, rfc_base, "?y")).?;
    try std.testing.expectEqualStrings("http://a/b/c/d;p?y", query);
    const fragment = (try resolve(alloc, rfc_base, "#s")).?;
    try std.testing.expectEqualStrings("http://a/b/c/d;p?q#s", fragment);
}
