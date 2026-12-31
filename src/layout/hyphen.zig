//! Where a word may break across lines, by Liang's algorithm (the one TeX uses) with the
//! standard TeX patterns for English and Portuguese, in hyphen/, or after a dash already in
//! the word, as in "fusion—and". Lengths are counted in bytes, an accented Latin letter two.
const std = @import("std");
const assert = std.debug.assert;
const book_model = @import("../model/book.zig");
const unicode = @import("../text/unicode.zig");

pub const Lang = enum { english, portuguese };

/// A language's patterns, the words that break elsewhere than they say, and TeX's own
/// fewest letters before a break and after it, counted here in bytes.
const Source = struct {
    patterns: []const u8,
    exceptions: []const u8,
    left: u32,
    right: u32,
};

fn source(lang: Lang) Source {
    const chosen: Source = switch (lang) {
        .english => .{
            .patterns = @embedFile("hyphen/hyph-en-us.pat.txt"),
            .exceptions = @embedFile("hyphen/hyph-en-us.hyp.txt"),
            .left = 2,
            .right = 3,
        },
        .portuguese => .{
            .patterns = @embedFile("hyphen/hyph-pt.pat.txt"),
            .exceptions = "",
            .left = 2,
            .right = 3,
        },
    };
    assert(chosen.patterns.len > 0);
    assert(chosen.left > 0);
    assert(chosen.right > 0);
    return chosen;
}

/// The longest word worth hyphenating, in bytes. Longer runs are URLs and the like.
const word_length_max = 48;

/// The longest pattern, in letters, in the files in hyphen/.
const pattern_length_max = 12;

/// The most breaks `breaks` finds in a word, the first kept.
pub const breaks_max = word_length_max;

/// Liang's values for a word and the dots either side: one before, between and after
/// each of its letters.
const Values = [word_length_max + 3]u8;

comptime {
    const word_and_dots_max = word_length_max + 2;
    assert(pattern_length_max <= word_and_dots_max);
    assert(word_length_max <= std.math.maxInt(ExceptionBreak));
}

/// Where a word of the exceptions breaks, in its bytes.
const ExceptionBreak = u8;

pub const Hyphenator = struct {
    /// Whose patterns: page breaks are kept by it (screens/reader/page_store.zig).
    lang: Lang,
    arena: std.heap.ArenaAllocator,
    patterns: Patterns,
    /// A word, to where it breaks: "as-so-ciate" is "associate" -> 2, 4.
    exceptions: Exceptions,
    left: u32,
    right: u32,

    const Exceptions = std.StringHashMapUnmanaged([]const ExceptionBreak);

    pub fn init(child: std.mem.Allocator, lang: Lang) !Hyphenator {
        const chosen = source(lang);
        var arena: std.heap.ArenaAllocator = .init(child);
        errdefer arena.deinit();
        const patterns: Patterns = try .read(arena.allocator(), child, chosen.patterns);
        assert(patterns.longest > 0);
        assert(patterns.longest <= pattern_length_max);
        const exceptions = try read_exceptions(arena.allocator(), chosen.exceptions);
        return .{
            .lang = lang,
            .arena = arena,
            .patterns = patterns,
            .exceptions = exceptions,
            .left = chosen.left,
            .right = chosen.right,
        };
    }

    /// The words of `text`, each with its breaks marked by hyphens, as `exceptions` has them.
    fn read_exceptions(alloc: std.mem.Allocator, text: []const u8) !Exceptions {
        var exceptions: Exceptions = .empty;
        var words = std.mem.tokenizeAny(u8, text, " \n\r\t");
        while (words.next()) |word| {
            const plain = try alloc.alloc(u8, word.len);
            const at = try alloc.alloc(ExceptionBreak, word.len);
            var plain_count: u32 = 0;
            var at_count: u32 = 0;
            for (word) |c| {
                if (c == '-') {
                    at[at_count] = @intCast(plain_count);
                    at_count += 1;
                } else {
                    plain[plain_count] = c;
                    plain_count += 1;
                }
            }
            assert(plain_count + at_count == word.len);
            assert(plain_count <= word_length_max);
            try exceptions.put(alloc, plain[0..plain_count], at[0..at_count]);
        }
        return exceptions;
    }

    pub fn deinit(h: *Hyphenator) void {
        assert(h.patterns.longest > 0);
        h.arena.deinit();
    }

    /// Fills `out` with the byte offsets in `word` (lowercase letters only) where it
    /// may break, in order, and returns them.
    pub fn points(h: *const Hyphenator, word: []const u8, out: []u32) []u32 {
        assert(out.len > 0);
        if (word.len < h.left + h.right or word.len > word_length_max) return out[0..0];
        var count: u32 = 0;
        if (h.exceptions.get(word)) |at| {
            for (at) |p| {
                if (count == out.len) break;
                out[count] = p;
                count += 1;
            }
            return out[0..count];
        }
        var values: Values = @splat(0);
        h.points_values(word, &values);
        const leading_dot = 1;
        var p = h.left;
        while (p + h.right <= word.len) : (p += 1) {
            if (values[leading_dot + p] % 2 == 0) continue;
            if (unicode.inside_character(word[p])) continue;
            if (count == out.len) break;
            out[count] = p;
            count += 1;
        }
        const found = out[0..count];
        if (found.len > 0) assert(found[0] >= h.left);
        if (found.len > 0) assert(found[found.len - 1] + h.right <= word.len);
        return found;
    }

    /// Liang's values between the letters of `word`, with a dot either side: the
    /// highest any pattern found in it gives each place.
    fn points_values(h: *const Hyphenator, word: []const u8, values: *Values) void {
        assert(word.len <= word_length_max);
        assert(h.patterns.longest <= pattern_length_max);
        var padded: [word_length_max + 2]u8 = undefined;
        padded[0] = '.';
        @memcpy(padded[1..][0..word.len], word);
        padded[word.len + 1] = '.';
        const padded_len: u32 = @intCast(word.len + 2);
        for (0..padded_len) |i| {
            const p = &h.patterns;
            var node: u32 = Patterns.root;
            var end = i;
            while (end < padded_len) : (end += 1) {
                node = p.child_of(node, padded[end]) orelse break;
                for (p.nodes[node].values, 0..) |v, k| values[i + k] = @max(values[i + k], v);
            }
            assert(end - i <= p.longest);
        }
    }
};

/// The patterns as a trie, each a path of letters from the root to the node holding the
/// values between and around them ("1b2l" is b, l -> 1,2,0), laid out level by level.
const Patterns = struct {
    nodes: []const Node,
    /// The root's children by their byte, which every walk starts from and which are the
    /// most: `none` where no pattern starts.
    starts: [256]u32,
    /// The most letters in a pattern.
    longest: u32,

    /// A letter on a pattern's path: the values of the pattern that ends with it, and its
    /// children, `count` of them side by side from `first`, in order of their byte.
    const Node = struct { values: []const u8 = &.{}, first: u32 = 0, count: u32 = 0, byte: u8 };
    const root = 0;
    /// The root's own place, as it's no node's child.
    const none = root;

    /// The node for `byte` after `node`, or null when no pattern goes on that way.
    fn child_of(p: *const Patterns, node: u32, byte: u8) ?u32 {
        assert(node < p.nodes.len);
        if (node == root) {
            const start = p.starts[byte];
            return if (start == none) null else start;
        }
        const n = p.nodes[node];
        for (p.nodes[n.first..][0..n.count], n.first..) |c, at| {
            if (c.byte == byte) return @intCast(at);
            if (c.byte > byte) return null;
        }
        return null;
    }

    /// The patterns in `text` ("1b2l" and the like, one a line), in `arena`: `scratch` holds
    /// the trie only as it's read.
    fn read(arena: std.mem.Allocator, scratch: std.mem.Allocator, text: []const u8) !Patterns {
        assert(text.len > 0);
        var reading = std.heap.ArenaAllocator.init(scratch);
        defer reading.deinit();
        var tree = Tree{};
        const root_link: Tree.Link = .{ .byte = 0 };
        try tree.links.append(reading.allocator(), root_link);
        var longest: u32 = 0;
        var lines = std.mem.tokenizeAny(u8, text, " \n\r\t");
        while (lines.next()) |pattern| {
            const letters_and_values_max = 2 * pattern_length_max + 1;
            if (pattern.len > letters_and_values_max) return error.PatternTooLong;
            var letters: [letters_and_values_max]u8 = undefined;
            const values = try arena.alloc(u8, pattern.len + 1);
            @memset(values, 0);
            var count: u32 = 0;
            for (pattern) |c| {
                if (c >= '0' and c <= '9') {
                    values[count] = c - '0';
                } else {
                    letters[count] = c;
                    count += 1;
                }
            }
            try tree.add(reading.allocator(), letters[0..count], values[0 .. count + 1]);
            longest = @max(longest, count);
        }
        return tree.laid_out(arena, reading.allocator(), longest);
    }

    /// The trie as it's read: each node linked to its first child and its next sibling.
    const Tree = struct {
        links: std.ArrayList(Link) = .empty,
        /// The root's children by their byte.
        starts: [256]u32 = @splat(none),

        const Link = struct {
            byte: u8,
            child: u32 = none,
            sibling: u32 = none,
            values: []const u8 = &.{},
        };

        fn find(t: *const Tree, node: u32, byte: u8) ?u32 {
            assert(node < t.links.items.len);
            if (node == root) return if (t.starts[byte] == none) null else t.starts[byte];
            var at = t.links.items[node].child;
            while (at != none) : (at = t.links.items[at].sibling) {
                if (t.links.items[at].byte == byte) return at;
            }
            return null;
        }

        fn add(t: *Tree, gpa: std.mem.Allocator, letters: []const u8, values: []const u8) !void {
            assert(letters.len > 0);
            assert(values.len == letters.len + 1);
            var node: u32 = root;
            for (letters) |byte| {
                node = t.find(node, byte) orelse added: {
                    const new: u32 = @intCast(t.links.items.len);
                    if (node == root) t.starts[byte] = new;
                    const first = t.links.items[node].child;
                    t.links.items[node].child = new;
                    try t.links.append(gpa, .{ .byte = byte, .sibling = first });
                    break :added new;
                };
            }
            assert(node != root);
            t.links.items[node].values = values;
        }

        /// The trie level by level, in `arena`, each node's children side by side.
        fn laid_out(
            t: *const Tree,
            arena: std.mem.Allocator,
            gpa: std.mem.Allocator,
            longest: u32,
        ) !Patterns {
            const total = t.links.items.len;
            const root_and_a_pattern = 2;
            assert(total >= root_and_a_pattern);
            const nodes = try arena.alloc(Node, total);
            const link_of = try gpa.alloc(u32, total);
            nodes[root] = .{ .byte = 0 };
            link_of[root] = root;
            var placed: u32 = 1;
            var parent: u32 = 0;
            while (parent < placed) : (parent += 1) {
                const one_per_byte = 256;
                var children: [one_per_byte]u32 = undefined;
                var count: u32 = 0;
                var at = t.links.items[link_of[parent]].child;
                while (at != none) : (at = t.links.items[at].sibling) {
                    children[count] = at;
                    count += 1;
                }
                const sorted = children[0..count];
                std.mem.sortUnstable(u32, sorted, t, by_byte);
                nodes[parent].first = placed;
                nodes[parent].count = count;
                for (sorted) |link| {
                    const l = t.links.items[link];
                    nodes[placed] = .{ .byte = l.byte, .values = l.values };
                    link_of[placed] = link;
                    placed += 1;
                }
            }
            assert(placed == total);
            var starts: [256]u32 = @splat(none);
            const r = nodes[root];
            for (nodes[r.first..][0..r.count], r.first..) |c, at| starts[c.byte] = @intCast(at);
            return .{ .nodes = nodes, .starts = starts, .longest = longest };
        }

        fn by_byte(t: *const Tree, a: u32, b: u32) bool {
            return t.links.items[a].byte < t.links.items[b].byte;
        }
    };
};

/// A place a word may break: before byte `at`, adding a hyphen or not.
pub const Break = struct { at: u32, hyphen: bool };

/// Whether a letter, in any script, starts at byte `i` of `word`.
fn is_letter_start(word: []const u8, i: u32) bool {
    assert(i < word.len);
    const c = unicode.character_at(word, i) orelse return false;
    return unicode.is_letter(c.cp);
}

const en_dash = 0x2013;
const em_dash = 0x2014;

/// How many bytes the dash at `word[i]` takes: 0 for none there.
fn dash_bytes_at(word: []const u8, i: u32) u32 {
    assert(i < word.len);
    if (word[i] == '-') return 1;
    const c = unicode.character_at(word, i) orelse return 0;
    return if (c.cp == en_dash or c.cp == em_dash) c.len else 0;
}

/// Where the dashes `word` ends with start, nothing after them to break before: its end for
/// none.
fn end_dashes_start(word: []const u8) u32 {
    var start: u32 = @intCast(word.len);
    while (start > 0) {
        const last = unicode.start_at_or_before(word, start - 1);
        if (dash_bytes_at(word, last) != start - last) break;
        start = last;
    }
    assert(start <= word.len);
    return start;
}

/// Every place `word`, as it stands in the text, may break, shortest first: after a dash as
/// it is, or inside the letters of a word with none but at its end, with a hyphen.
pub fn breaks(h: ?*const Hyphenator, word: []const u8, out: *[breaks_max]Break) []Break {
    if (breaks_after_dashes(word, out)) |found| return found;
    const hyphenator = h orelse return out[0..0];
    const inner = letters_of(word);
    const letters = word[inner.start..inner.end];
    if (letters.len == 0 or letters.len > word_length_max) return out[0..0];
    var lower: [word_length_max]u8 = undefined;
    if (!breaks_lowered(letters, &lower)) return out[0..0];
    var at: [word_length_max]u32 = undefined;
    const points = hyphenator.points(lower[0..letters.len], &at);
    for (points, out[0..points.len]) |p, *b| {
        b.* = .{ .at = inner.start + p, .hyphen = true };
        assert(b.at > 0);
        assert(b.at < word.len);
    }
    return out[0..points.len];
}

/// The most of a run of text either side of a piece that says whether it's an address's: the
/// longest name in a path (POSIX.1, NAME_MAX), past which one is joined again.
const address_name_max = 255;

/// Whether the piece of `text` from `start` to `end` is part of an address, no word: a `/` or a
/// `.` joins the names in the run between spaces it's in (RFC 3986, 3.2.2, 3.3).
pub fn in_address(text: []const u8, start: u32, end: u32) bool {
    assert(start < end);
    assert(end <= text.len);
    var from = start;
    while (from > start -| address_name_max and !is_gap(text[from - 1])) from -= 1;
    var to = end;
    while (to < @min(text.len, end + address_name_max) and !is_gap(text[to])) to += 1;
    var after_name = false;
    var joins = false;
    var at = unicode.start_at_or_before(text, from);
    while (at < to) {
        const c = unicode.character_or_replacement(text, at);
        const in_name = unicode.is_letter_or_number(c.cp);
        if (in_name and joins) return true;
        joins = c.cp == '/' or (c.cp == '.' and after_name);
        after_name = in_name;
        at += c.len;
    }
    return false;
}

/// Whether `byte` ends a run of text: a space or a line's end.
fn is_gap(byte: u8) bool {
    return std.ascii.isWhitespace(byte);
}

/// The breaks after the dashes in `word`, with two bytes at least on either side of each:
/// null when it has no dash but those it ends with.
fn breaks_after_dashes(word: []const u8, out: *[breaks_max]Break) ?[]Break {
    const side_bytes_min = 2;
    var count: u32 = 0;
    var has_dash = false;
    var i: u32 = 0;
    const end = end_dashes_start(word);
    while (i < end) {
        const dash_bytes = dash_bytes_at(word, i);
        i += @max(dash_bytes, 1);
        if (dash_bytes == 0) continue;
        has_dash = true;
        if (i < side_bytes_min or i + side_bytes_min > word.len) continue;
        if (count == out.len) continue;
        out[count] = .{ .at = i, .hyphen = false };
        count += 1;
    }
    assert(i == end);
    return if (has_dash) out[0..count] else null;
}

/// Where the letters of `word` are, between any quotes or punctuation round them.
fn letters_of(word: []const u8) struct { start: u32, end: u32 } {
    var start: u32 = 0;
    while (start < word.len and !is_letter_start(word, start)) start += 1;
    var end: u32 = @intCast(word.len);
    while (end > start) {
        const last_character = @max(start, unicode.start_at_or_before(word, end - 1));
        const utf8_bytes_max = 4;
        assert(end - last_character <= utf8_bytes_max);
        if (is_letter_start(word, last_character)) break;
        end = last_character;
    }
    return .{ .start = start, .end = end };
}

/// `core` in lowercase, into `lower`, byte for byte where `core` has it: false for one with
/// anything but letters in it, or one whose lowercase takes another number of bytes.
fn breaks_lowered(core: []const u8, lower: *[word_length_max]u8) bool {
    assert(core.len > 0);
    assert(core.len <= lower.len);
    var k: u32 = 0;
    while (k < core.len) {
        const c = unicode.character_at(core, k) orelse return false;
        if (!unicode.is_letter(c.cp)) return false;
        const lowered = unicode.lowercase(c.cp);
        var bytes: [4]u8 = undefined;
        const encoded = unicode.encode(lowered, &bytes) orelse return false;
        if (encoded.len != c.len) return false;
        @memcpy(lower[k..][0..encoded.len], encoded);
        k += c.len;
    }
    assert(k == core.len);
    return true;
}

/// How many of a book's first paragraphs `detect` looks at.
const detect_paragraphs_max = 300;
/// How many common words of a language make a book clearly in it.
const detect_words_min = 20;
/// How many, leading the other language's, settle it before the paragraphs run out: a PDF's
/// are whole pages, and reading 300 took a sixth of opening one again.
const detect_words_settled = 10 * detect_words_min;

/// The language most of a book is in, by how often a few common words turn up in its first
/// paragraphs: null when neither is clear.
pub fn detect(paragraphs: []const book_model.Paragraph) ?Lang {
    const Common = [5][]const u8;
    const english: Common = .{ "the", "and", "of", "was", "that" };
    const portuguese: Common = .{ "que", "não", "uma", "de", "os" };
    var en: u32 = 0;
    var pt: u32 = 0;
    var seen: u32 = 0;
    for (paragraphs) |p| {
        if (!p.flows() or p.image != null) continue;
        var words = std.mem.tokenizeAny(u8, p.text, " \n,.;:!?\"'()");
        while (words.next()) |w| {
            for (english) |e| {
                if (unicode.eql_ignoring_case(w, e)) en += 1;
            }
            for (portuguese) |e| {
                if (unicode.eql_ignoring_case(w, e)) pt += 1;
            }
        }
        seen += 1;
        if (seen >= detect_paragraphs_max) break;
        if (@max(en, pt) >= detect_words_settled and leading(en, pt) != null) break;
    }
    assert(seen <= detect_paragraphs_max);
    if (en < detect_words_min and pt < detect_words_min) return null;
    return leading(en, pt);
}

/// How many times the other language's count one's must be past.
const detect_lead_factor = 2;

/// The language whose common words outnumber the other's `detect_lead_factor` times over:
/// null when neither's do.
fn leading(en: u32, pt: u32) ?Lang {
    assert(en <= std.math.maxInt(u32) / detect_lead_factor);
    assert(pt <= std.math.maxInt(u32) / detect_lead_factor);
    if (en > detect_lead_factor * pt) return .english;
    if (pt > detect_lead_factor * en) return .portuguese;
    return null;
}

/// `word` with its breaks marked, '-' for a hyphen and '|' for none.
fn joined(h: *const Hyphenator, word: []const u8, buf: []u8) []const u8 {
    var at: [breaks_max]Break = undefined;
    const found = breaks(h, word, &at);
    assert(buf.len >= word.len + found.len);
    var n: u32 = 0;
    var last: u32 = 0;
    for (found) |b| {
        @memcpy(buf[n..][0 .. b.at - last], word[last..b.at]);
        n += b.at - last;
        buf[n] = if (b.hyphen) '-' else '|';
        n += 1;
        last = b.at;
    }
    @memcpy(buf[n..][0 .. word.len - last], word[last..]);
    const result = buf[0 .. n + word.len - last];
    assert(result.len == word.len + found.len);
    return result;
}

test "every pattern is found again along its letters, with its values" {
    for ([_]Lang{ .english, .portuguese }) |lang| {
        var h = try Hyphenator.init(std.testing.allocator, lang);
        defer h.deinit();
        var lines = std.mem.tokenizeAny(u8, source(lang).patterns, " \n\r\t");
        var count: u32 = 0;
        while (lines.next()) |pattern| : (count += 1) {
            var node: u32 = Patterns.root;
            var values: [2 * pattern_length_max + 2]u8 = @splat(0);
            var letters: u32 = 0;
            for (pattern) |c| {
                if (c >= '0' and c <= '9') {
                    values[letters] = c - '0';
                } else {
                    node = h.patterns.child_of(node, c) orelse return error.PatternLost;
                    letters += 1;
                }
            }
            const found = h.patterns.nodes[node].values;
            try std.testing.expectEqualSlices(u8, values[0 .. letters + 1], found);
        }
        try std.testing.expect(count > 0);
    }
}

test "English words break where TeX breaks them" {
    var h = try Hyphenator.init(std.testing.allocator, .english);
    defer h.deinit();
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("hy-phen-ation", joined(&h, "hyphenation", &buf));
    try std.testing.expectEqualStrings("De-part-ment,", joined(&h, "Department,", &buf));
    try std.testing.expectEqualStrings("as-so-ciate", joined(&h, "associate", &buf));
    const commander = joined(&h, "\u{201c}Commander,", &buf);
    try std.testing.expectEqualStrings("\u{201c}Com-man-der,", commander);
    try std.testing.expectEqualStrings("the", joined(&h, "the", &buf));
}

test "a word with an apostrophe is left whole" {
    var h = try Hyphenator.init(std.testing.allocator, .english);
    defer h.deinit();
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("we\u{2019}ve", joined(&h, "we\u{2019}ve", &buf));
}

test "a letter whose lowercase takes more bytes leaves its word whole" {
    var lower: [word_length_max]u8 = undefined;
    try std.testing.expect(breaks_lowered("ABC", &lower));
    try std.testing.expectEqualStrings("abc", lower[0..3]);
    try std.testing.expect(!breaks_lowered("A\u{023a}", &lower));
    try std.testing.expect(!breaks_lowered("a1", &lower));
}

test "words break after a dash, without another hyphen" {
    var h = try Hyphenator.init(std.testing.allocator, .english);
    defer h.deinit();
    var buf: [96]u8 = undefined;
    const fusion = joined(&h, "fusion\u{2014}and", &buf);
    try std.testing.expectEqualStrings("fusion\u{2014}|and", fusion);
    try std.testing.expectEqualStrings("well-|known", joined(&h, "well-known", &buf));
}

test "a word with a dash breaks there alone, and not with a letter by itself after it" {
    var h = try Hyphenator.init(std.testing.allocator, .english);
    defer h.deinit();
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("vitamin-c", joined(&h, "vitamin-c", &buf));
}

test "a word that ends with dashes breaks inside its letters, as one without them" {
    var h = try Hyphenator.init(std.testing.allocator, .english);
    defer h.deinit();
    var buf: [96]u8 = undefined;
    for ([_][]const u8{ "-", "--", "\u{2013}", "\u{2014}", "\u{2014}\u{2014}" }) |dashes| {
        var word: [32]u8 = undefined;
        var want: [32]u8 = undefined;
        const ended = try std.fmt.bufPrint(&word, "hyphenation{s}", .{dashes});
        const broken = try std.fmt.bufPrint(&want, "hy-phen-ation{s}", .{dashes});
        try std.testing.expectEqualStrings(broken, joined(&h, ended, &buf));
        try std.testing.expectEqualStrings(dashes, joined(&h, dashes, &buf));
    }
}

test "a piece of an address is told by what joins its run, and a word by its sentence isn't" {
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "see https://a.org/hyphenation-of/", "hyphenation-", true },
        .{ "at hyphenation/understanding here", "hyphenation/", true },
        .{ "or hyphenation-understanding.org.", "hyphenation-", true },
        .{ "a well-understood hyphenation. a.org", "hyphenation.", false },
        .{ "a.org hyphenation-based.", "hyphenation-", false },
        .{ "Wait...hyphenation-based", "hyphenation-", false },
        .{ "(hyphenation\u{2014}understood.)\nb/c", "hyphenation", false },
        .{ "\xff\u{e9}/hyphenation", "hyphenation", true },
    };
    for (cases) |case| {
        const start: u32 = @intCast(std.mem.indexOf(u8, case[0], case[1]).?);
        const end: u32 = @intCast(start + case[1].len);
        try std.testing.expectEqual(case[2], in_address(case[0], start, end));
    }
    const far = "a/" ++ @as([2 * address_name_max]u8, @splat('b')) ++ "-";
    try std.testing.expect(!in_address(far, far.len - 1, far.len));
}

test "Portuguese words break, accents and all" {
    var h = try Hyphenator.init(std.testing.allocator, .portuguese);
    defer h.deinit();
    var buf: [96]u8 = undefined;
    const word = joined(&h, "intermitências", &buf);
    try std.testing.expectEqualStrings("in-ter-mi-tên-cias", word);
}

test "language comes from common words" {
    var en: [30]book_model.Paragraph = undefined;
    for (&en) |*p| p.* = .{ .text = "the cat and the dog of the house" };
    try std.testing.expectEqual(Lang.english, detect(&en).?);
    var pt: [30]book_model.Paragraph = undefined;
    for (&pt) |*p| p.* = .{ .text = "o gato que não tem uma casa de os" };
    try std.testing.expectEqual(Lang.portuguese, detect(&pt).?);
    const none = [_]book_model.Paragraph{.{ .text = "hello" }};
    try std.testing.expect(detect(&none) == null);
}

test "a language's words in capitals count, their accented letters too" {
    const pt: [30]book_model.Paragraph = @splat(.{ .text = "NÃO, NÃO" });
    try std.testing.expectEqual(Lang.portuguese, detect(&pt).?);
}
