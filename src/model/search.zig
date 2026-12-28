//! Finding words in a book. Matching ignores case and accents, so "acao" finds
//! "Ação", the way people type on a small keyboard.
const std = @import("std");
const assert = std.debug.assert;
const book_model = @import("book.zig");
const unicode = @import("../text/unicode.zig");

/// A match: its paragraph, where in it it starts, and how many of its bytes it takes,
/// which may differ from the query's, as accents fold away.
pub const Match = struct { para: u32, byte: u32, len: u32 };

/// The most bytes typed into a search: a web address's worth, which the library's
/// search takes too (web/url.zig `typed_address`), each a character at most, so
/// `contains` holds any query typed.
pub const query_bytes_max = 256;

/// What's typed into a search box.
pub const Query = struct {
    buf: [query_bytes_max]u8 = undefined,
    len: u32 = 0,

    pub fn slice(q: *const Query) []const u8 {
        assert(q.len <= q.buf.len);
        return q.buf[0..q.len];
    }

    /// Adds `cp` at the end, in UTF-8, when all of it fits: never half a character.
    /// Says whether it did.
    pub fn push(q: *Query, cp: u21) bool {
        assert(q.len <= q.buf.len);
        var bytes: [4]u8 = undefined;
        const encoded = unicode.encode(cp, &bytes) orelse return false;
        if (q.len + encoded.len > q.buf.len) return false;
        @memcpy(q.buf[q.len..][0..encoded.len], encoded);
        q.len += @intCast(encoded.len);
        assert(q.len <= q.buf.len);
        return true;
    }

    /// Takes the last character off, all of its bytes. Says whether there was one.
    pub fn pop(q: *Query) bool {
        assert(q.len <= q.buf.len);
        if (q.len == 0) return false;
        // Back over all of a character written in more than a byte
        q.len = unicode.start_at_or_before(q.buf[0..q.len], q.len - 1);
        assert(q.len < q.buf.len);
        return true;
    }

    /// What's typed, without spaces at either end: what's searched for.
    pub fn words(q: *const Query) []const u8 {
        const result = words_of(q.slice());
        assert(result.len <= q.len);
        return result;
    }
};

test "plain quotes typed find the curly ones books are set with" {
    try std.testing.expect(contains("Ender\u{2019}s Game", "ender's"));
    try std.testing.expect(contains("she said \u{201c}no\u{201d}", "\"no\""));
    try std.testing.expect(!contains("Enders Game", "ender's"));
}

test "what's typed is added and taken back a whole character at a time" {
    var q: Query = .{};
    try std.testing.expect(q.push('A'));
    try std.testing.expect(q.push(0xe7)); // ç, two bytes
    try std.testing.expect(q.push(0x20ac)); // €, three
    try std.testing.expectEqualStrings("A\u{e7}\u{20ac}", q.slice());
    try std.testing.expect(q.pop());
    try std.testing.expectEqualStrings("A\u{e7}", q.slice());
    try std.testing.expect(q.pop());
    try std.testing.expect(q.pop());
    try std.testing.expect(!q.pop()); // Nothing left
    // Full: a character that doesn't fit whole isn't added in part
    while (q.len < q.buf.len - 1) try std.testing.expect(q.push('x'));
    try std.testing.expect(!q.push(0xe7));
    try std.testing.expectEqual(@as(u32, q.buf.len - 1), q.len);
}

/// `typed` without spaces at either end: what's searched for when that's typed.
pub fn words_of(typed: []const u8) []const u8 {
    const result = std.mem.trim(u8, typed, " ");
    assert(result.len <= typed.len);
    return result;
}

/// A character as it's matched: the letters it folds to, and the bytes it takes.
const Folded = struct { letters: unicode.Folded, len: u32 };

/// The character at `i`, as words are matched (`unicode.fold`): a byte that starts no
/// character is the replacement character, which nothing typed is, so it matches
/// nothing (a stray 0xE6 isn't æ).
fn fold_at(s: []const u8, i: u32) Folded {
    assert(i < s.len);
    const c = unicode.character_or_replacement(s, i);
    const folded: Folded = .{ .letters = unicode.fold(c.cp), .len = c.len };
    assert(folded.len >= 1);
    assert(i + folded.len <= s.len);
    return folded;
}

/// A character as words are matched, ignoring case and accents (`unicode.fold`): the
/// search's, and a dictionary's keys'.
pub const fold = unicode.fold;

/// Every place `query` appears, in reading order, up to `limit`. Notes are skipped,
/// as they aren't part of the flow.
pub fn find(
    alloc: std.mem.Allocator,
    paragraphs: []const book_model.Paragraph,
    query: []const u8,
    limit: u32,
) ![]Match {
    assert(limit > 0);
    var wanted: std.ArrayList(u21) = .empty;
    defer wanted.deinit(alloc);
    var q: u32 = 0;
    while (q < query.len) {
        const f = fold_at(query, q);
        try wanted.appendSlice(alloc, f.letters.slice());
        q += f.len;
    }
    // A character takes a byte at least, a ligature's letters no more than its bytes
    assert(wanted.items.len <= query.len);
    var out: std.ArrayList(Match) = .empty;
    if (wanted.items.len == 0) return out.toOwnedSlice(alloc);
    for (paragraphs, 0..) |p, para| {
        if (!p.flows()) continue;
        const s = p.text;
        var i: u32 = 0;
        while (i < s.len) {
            if (match_at(s, i, wanted.items)) |len| {
                try out.append(alloc, .{ .para = @intCast(para), .byte = i, .len = len });
                if (out.items.len >= limit) return out.toOwnedSlice(alloc);
            }
            i += fold_at(s, i).len;
        }
    }
    assert(out.items.len < limit);
    return out.toOwnedSlice(alloc);
}

/// Whether `query` appears anywhere in `s`, ignoring case and accents. For short
/// texts like titles; a query past `query_bytes_max` characters never matches.
pub fn contains(s: []const u8, query: []const u8) bool {
    var wanted: [query_bytes_max]u21 = undefined;
    var n: u32 = 0;
    var q: u32 = 0;
    while (q < query.len) {
        const f = fold_at(query, q);
        const letters = f.letters.slice();
        if (n + letters.len > wanted.len) return false;
        @memcpy(wanted[n..][0..letters.len], letters);
        n += @intCast(letters.len);
        q += f.len;
    }
    assert(q == query.len);
    assert(n <= wanted.len);
    if (n == 0) return true;
    var i: u32 = 0;
    while (i < s.len) {
        if (match_at(s, i, wanted[0..n]) != null) return true;
        i += fold_at(s, i).len;
    }
    return false;
}

test "contains ignores case and accents" {
    try std.testing.expect(contains("As intermitências da morte", "intermitencias"));
    try std.testing.expect(contains("Project Hail Mary", "hail"));
    try std.testing.expect(contains("anything", ""));
    try std.testing.expect(!contains("Artemis", "weir"));
    try std.testing.expect(!contains("ab", "abc"));
}

/// How many bytes of `s` a match of `wanted` starting in the character at `start` takes:
/// from any of its folded letters, as "ind" is in "ﬁnd", the first that matches. A
/// match takes each character it touches whole, so its place is a character's, as a
/// ligature's glyph is one. Null for no match.
fn match_at(s: []const u8, start: u32, wanted: []const u21) ?u32 {
    assert(start < s.len);
    assert(wanted.len > 0);
    const first = fold_at(s, start);
    for (first.letters.slice(), 0..) |letter, from| {
        if (letter != wanted[0]) continue;
        if (matched_len(s, start, @intCast(from), wanted)) |len| return len;
    }
    return null;
}

/// How many bytes of `s` from `start` match `wanted`, folded, from letter `from` of
/// the character there: null for no match.
fn matched_len(s: []const u8, start: u32, from: u32, wanted: []const u21) ?u32 {
    assert(start < s.len);
    assert(wanted.len > 0);
    var i = start;
    var skip = from; // The letters of the first character before the match
    var matched: u32 = 0;
    // Each turn matches a letter of `wanted` at least, as a character folds to one
    for (0..wanted.len) |_| {
        if (matched == wanted.len) break;
        if (i >= s.len) return null;
        const f = fold_at(s, i);
        const letters = f.letters.slice();
        assert(skip < letters.len);
        for (letters[skip..]) |letter| {
            if (matched == wanted.len) break; // Ends inside it: it's taken whole
            if (letter != wanted[matched]) return null;
            matched += 1;
        }
        skip = 0;
        i += f.len;
    }
    assert(matched == wanted.len);
    assert(i > start);
    return i - start;
}

/// How far a line around a match starts before it, at most (`snippet`).
pub const snippet_lead = 48;

/// A line of text around a match, starting at a word a little before it.
pub fn snippet(s: []const u8, byte: u32, max: u32) []const u8 {
    assert(byte <= s.len); // A match `find` made in this text
    const lead = snippet_lead;
    var start: u32 = if (byte > lead) byte - lead else 0;
    if (start > 0) {
        if (std.mem.indexOfScalarPos(u8, s, start, ' ')) |space| {
            if (space < byte) start = @intCast(space + 1);
        }
    }
    // With no space before the match (Chinese, Japanese, a long address), the lead
    // may land inside a character, and a line that starts there draws as nothing.
    // The match starts on a character, so this stops there at the latest.
    start = unicode.start_at_or_after(s[0..byte], start);
    // Never inside a character: the one `end` is in starts at `start` at the earliest
    const end = unicode.start_at_or_before(s, @intCast(@min(s.len, start + max)));
    assert(start <= end);
    assert(end <= s.len);
    return s[start..end];
}

fn sample(t: []const u8) book_model.Paragraph {
    return .{ .text = t };
}

test "matching ignores case and accents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const paras = [_]book_model.Paragraph{
        sample("A Ação começa."),
        sample("Nothing here"),
        sample("acao e ACAO"),
    };
    const found = try find(arena.allocator(), &paras, "acao", 10);
    try std.testing.expectEqual(@as(u32, 3), found.len);
    try std.testing.expectEqual(@as(u32, 0), found[0].para);
    try std.testing.expectEqual(@as(u32, 2), found[0].byte);
    try std.testing.expectEqual(@as(u32, "Ação".len), found[0].len); // Its own bytes, accented
    try std.testing.expectEqual(@as(u32, "acao".len), found[1].len);
    try std.testing.expectEqual(@as(u32, 2), found[1].para);
    const capitals = try find(arena.allocator(), &paras, "COMEÇA", 10);
    try std.testing.expectEqual(@as(u32, 1), capitals.len);
    try std.testing.expectEqual(@as(u32, 0), (try find(arena.allocator(), &paras, "", 10)).len);
}

test "a word typed finds it set with a ligature, the match the ligature's character whole" {
    // A PDF's text keeps a ligature's glyph as one character (U+FB01 ﬁ, U+FB03 ﬃ), so
    // a match's bytes are its glyphs': a match starting or ending inside one takes it
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const paras = [_]book_model.Paragraph{ sample("to \u{FB01}nd"), sample("o\u{FB03}ce") };
    const found = try find(alloc, &paras, "find", 10);
    try std.testing.expectEqual(1, found.len);
    try std.testing.expectEqual(3, found[0].byte); // At the ligature
    try std.testing.expectEqual("\u{FB01}nd".len, found[0].len);
    const office = try find(alloc, &paras, "Office", 10);
    try std.testing.expectEqual(1, office.len);
    try std.testing.expectEqual("o\u{FB03}ce".len, office[0].len);
    const inside = try find(alloc, &paras, "ffi", 10); // The ligature's letters alone
    try std.testing.expectEqual(1, inside.len);
    try std.testing.expectEqual(1, inside[0].byte);
    try std.testing.expectEqual("\u{FB03}".len, inside[0].len);
    const from_inside = try find(alloc, &paras, "ind", 10); // Starting in it: from it
    try std.testing.expectEqual(1, from_inside.len);
    try std.testing.expectEqual(3, from_inside[0].byte);
    try std.testing.expect(contains("o\u{FB03}ce", "fic"));
    try std.testing.expect(!contains("o\u{FB03}ce", "fl"));
}

test "notes are skipped and the limit holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var note = sample("word word");
    note.note = true;
    const paras = [_]book_model.Paragraph{ sample("word word word"), note };
    const limited = try find(arena.allocator(), &paras, "word", 2);
    try std.testing.expectEqual(@as(u32, 2), limited.len);
    const all = try find(arena.allocator(), &paras, "word", 99);
    try std.testing.expectEqual(@as(u32, 3), all.len);
}

test "snippets start at a word before the match" {
    const s = "The first part of a long sentence leads up to the word we wanted to find here.";
    const at = std.mem.indexOf(u8, s, "wanted").?;
    const line = snippet(s, @intCast(at), 60);
    try std.testing.expect(std.mem.indexOf(u8, line, "wanted") != null);
    try std.testing.expect(line[0] != ' ');
}

test "snippets of text without spaces start on a whole character" {
    // Three-byte characters, then one ASCII digit, so 48 bytes back lands mid-character
    const sentence = "日本語の文章です。";
    const s = sentence ++ sentence ++ sentence ++ sentence ++ "1探す言葉";
    const at = std.mem.indexOf(u8, s, "探す").?;
    try std.testing.expect(unicode.inside_character(s[at - 48]));
    const line = snippet(s, @intCast(at), 120);
    try std.testing.expect(unicode.is_utf8(line));
    try std.testing.expect(std.mem.indexOf(u8, line, "探す") != null);
}

test "a stray byte in a book matches no letter typed" {
    try std.testing.expect(!contains("Caf\xe6", "caf\u{e6}"));
    try std.testing.expect(!contains("stra\xdfe", "stra\u{df}e"));
    try std.testing.expect(contains("Caf\xe6 au lait", "au lait"));
}
