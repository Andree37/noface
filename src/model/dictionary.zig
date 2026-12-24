//! Looking words up in noface's own dictionary files, built from Wiktionary by
//! tools/build_dictionary.zig. A file is:
//!
//!   "NFDICT1\n", then the entry count as u32, then count + 1 offsets as u32 (all
//!   little-endian), then the entries back to back. Entry i runs from offsets[i] to
//!   offsets[i + 1] in the part after the offsets: its key, a zero byte, the word as
//!   written, a zero byte, then lines of definition.
//!
//! Keys are folded (lowercase, accents off, as search folds them) and sorted, so a
//! lookup is a binary search. A definition line is a part of speech ("noun"), a
//! numbered sense ("1 a large house"), or "=run", meaning "see run too".
const std = @import("std");
const assert = std.debug.assert;
const search = @import("search.zig");
const unicode = @import("../text/unicode.zig");

pub const magic = "NFDICT1\n";

/// Where the offsets start: after the magic and the entry count.
const offsets_start = magic.len + offset_bytes;
/// The entry count and each offset: a u32.
const offset_bytes = @sizeOf(u32);

comptime {
    assert(magic.len == 8);
    assert(offsets_start % offset_bytes == 0); // The offsets are u32s, aligned in the file
}

pub const Entry = struct {
    word: []const u8, // As the dictionary writes it, like "Polish"
    text: []const u8, // Its definition lines

    /// The word this one is a form of, from a "=run" line, if any.
    pub fn base_form(e: Entry) ?[]const u8 {
        var lines = std.mem.tokenizeScalar(u8, e.text, '\n');
        while (lines.next()) |l| {
            if (l.len > 1 and l[0] == '=') {
                const base = l[1..];
                assert(base.len > 0);
                assert(base.len < e.text.len);
                return base;
            }
        }
        return null;
    }
};

pub const Dictionary = struct {
    data: []const u8,
    count: u32,

    /// Checks the header of a mapped file. Null when it isn't a dictionary.
    pub fn open(data: []const u8) ?Dictionary {
        if (data.len < offsets_start) return null;
        if (!std.mem.eql(u8, data[0..magic.len], magic)) return null;
        const count = std.mem.readInt(u32, data[magic.len..][0..offset_bytes], .little);
        const body = body_start(count);
        if (body > data.len) return null;
        const d = Dictionary{ .data = data, .count = count };
        if (d.offset(count) > data.len - body) return null;
        // Every offset is readable now, and the last entry ends inside the file.
        assert(body <= d.data.len);
        assert(body + d.offset(count) <= d.data.len);
        return d;
    }

    /// Where the entries start: after the header and `count + 1` offsets.
    fn body_start(count: u32) u64 {
        const body = offsets_start + (@as(u64, count) + 1) * offset_bytes;
        assert(body > offsets_start);
        assert(body % offset_bytes == 0);
        return body;
    }

    fn offset(d: Dictionary, i: u32) u32 {
        assert(i <= d.count);
        const at = offsets_start + @as(u64, i) * offset_bytes;
        // `open` saw all `count + 1` offsets fit.
        assert(at + offset_bytes <= d.data.len);
        return std.mem.readInt(u32, d.data[@intCast(at)..][0..offset_bytes], .little);
    }

    fn entry_bytes(d: Dictionary, i: u32) []const u8 {
        assert(i < d.count);
        const body = body_start(d.count);
        const from = d.offset(i);
        const to = d.offset(i + 1);
        if (to < from or body + to > d.data.len) return "";
        const bytes = d.data[@intCast(body + from)..@intCast(body + to)];
        assert(bytes.len == to - from);
        return bytes;
    }

    fn key(d: Dictionary, i: u32) []const u8 {
        assert(i < d.count);
        const bytes = d.entry_bytes(i);
        const k = bytes[0 .. std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len];
        assert(k.len <= bytes.len);
        return k;
    }

    fn entry(d: Dictionary, i: u32) Entry {
        assert(i < d.count);
        const bytes = d.entry_bytes(i);
        const k = std.mem.indexOfScalar(u8, bytes, 0) orelse return .{ .word = "", .text = "" };
        assert(k < bytes.len);
        const rest = bytes[k + 1 ..];
        const w = std.mem.indexOfScalar(u8, rest, 0) orelse return .{ .word = rest, .text = "" };
        return .{ .word = rest[0..w], .text = rest[w + 1 ..] };
    }

    /// The entry for a key already folded with `fold`, if there is one.
    pub fn find_key(d: Dictionary, wanted: []const u8) ?Entry {
        assert(wanted.len <= max_key);
        var lo: u32 = 0;
        var hi: u32 = d.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            assert(mid < hi);
            switch (std.mem.order(u8, d.key(mid), wanted)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return d.entry(mid),
            }
        }
        assert(lo == hi);
        return null;
    }

    /// The entry for a word as it stands in a book: punctuation around it trimmed,
    /// folded, then tried again without an "'s" on the end.
    pub fn lookup(d: Dictionary, word: []const u8) ?Entry {
        var buf: [max_key]u8 = undefined;
        const k = fold(&buf, trimmed(word)) orelse return null;
        assert(k.len <= max_key);
        if (d.find_key(k)) |e| return e;
        if (std.mem.endsWith(u8, k, "'s")) return d.find_key(k[0 .. k.len - 2]);
        return null;
    }
};

/// The longest key a dictionary keeps, folded: the dictionaries were built with it, so a
/// longer word, never one of theirs, is looked up as none.
pub const max_key = 64;

comptime {
    assert(max_key >= 4); // A key holds a code point at least
}

/// The letters of a word without what surrounds it: quotes, commas, dashes.
pub fn trimmed(word: []const u8) []const u8 {
    var start: u32 = 0;
    var end: u32 = @intCast(word.len);
    while (start < end and !is_word_byte(word, start)) start += 1;
    while (end > start and !is_word_byte(word, last_start(word, end))) end = last_start(word, end);
    assert(start <= end);
    assert(end <= word.len);
    return word[start..end];
}

fn last_start(word: []const u8, end: u32) u32 {
    assert(end > 0);
    assert(end <= word.len);
    const i = unicode.start_at_or_before(word, end - 1);
    assert(i < end);
    return i;
}

/// Whether a letter or a digit, in any script, starts at byte `i` of `word`.
fn is_word_byte(word: []const u8, i: u32) bool {
    assert(i < word.len);
    const c = unicode.character_at(word, i) orelse return false;
    return unicode.is_letter_or_number(c.cp);
}

/// A dictionary key: lowercase, accents off, curly apostrophes made straight. Null
/// when it won't fit or isn't text.
pub fn fold(buf: []u8, word: []const u8) ?[]const u8 {
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < word.len) {
        const c = unicode.character_at(word, i) orelse return null;
        i += c.len;
        // A curly apostrophe plain too, and a ligature its letters, as the search has them
        const letters = search.fold(c.cp);
        for (letters.slice()) |letter| {
            var out: [4]u8 = undefined;
            const folded = unicode.encode(letter, &out) orelse return null;
            if (n + folded.len > buf.len) return null;
            @memcpy(buf[n..][0..folded.len], folded);
            n += @intCast(folded.len);
        }
    }
    assert(i == word.len);
    assert(n <= buf.len);
    return buf[0..n];
}

/// An entry as it's written: its key (`fold`ed), the word as written, its lines.
pub const Written = struct { key: []const u8, word: []const u8, text: []const u8 };

/// Writes a dictionary file of `entries`, sorted by key, to `w`: the one writer of the
/// format this file reads, for tools/build_dictionary.zig and the tests alike.
pub fn write(w: *std.Io.Writer, entries: []const Written) !void {
    // Sorted, each key once: a lookup halves its way to it
    for (0..entries.len -| 1) |i| assert(std.mem.lessThan(u8, entries[i].key, entries[i + 1].key));
    if (entries.len > std.math.maxInt(u32)) return error.DictionaryTooLarge;
    try w.writeAll(magic);
    try w.writeInt(u32, @intCast(entries.len), .little);
    var at: u64 = 0; // Where each entry starts, after the offsets
    for (entries) |e| {
        assert(e.key.len > 0);
        assert(e.key.len <= max_key);
        if (at > std.math.maxInt(u32)) return error.DictionaryTooLarge;
        try w.writeInt(u32, @intCast(at), .little);
        at += e.key.len + 1 + e.word.len + 1 + e.text.len;
    }
    if (at > std.math.maxInt(u32)) return error.DictionaryTooLarge;
    try w.writeInt(u32, @intCast(at), .little);
    for (entries) |e| {
        try w.writeAll(e.key);
        try w.writeByte(0);
        try w.writeAll(e.word);
        try w.writeByte(0);
        try w.writeAll(e.text);
    }
}

/// Builds a dictionary file in memory, for tests. `entries` must be sorted by key.
fn build(alloc: std.mem.Allocator, entries: []const [3][]const u8) ![]u8 {
    var written: std.ArrayList(Written) = .empty;
    defer written.deinit(alloc);
    for (entries) |e| try written.append(alloc, .{ .key = e[0], .word = e[1], .text = e[2] });
    var out: std.Io.Writer.Allocating = .init(alloc);
    try write(&out.writer, written.items);
    const file = try out.toOwnedSlice();
    assert(Dictionary.open(file).?.count == entries.len); // Reads back
    return file;
}

test "words are found however the book writes them" {
    const alloc = std.testing.allocator;
    const file = try build(alloc, &.{
        .{ "acao", "ação", "noun\n1 action" },
        .{ "polish", "Polish", "adjective\n1 of Poland" },
        .{ "ran", "ran", "verb\n1 simple past of run\n=run" },
        .{ "run", "run", "verb\n1 to move fast on foot" },
    });
    defer alloc.free(file);
    const d = Dictionary.open(file).?;
    try std.testing.expectEqualStrings("Polish", d.lookup("Polish,").?.word);
    try std.testing.expectEqualStrings("ação", d.lookup("\u{201c}Ação").?.word);
    try std.testing.expectEqualStrings("run", d.lookup("Run\u{2019}s").?.word);
    try std.testing.expectEqualStrings("run", d.lookup("ran").?.base_form().?);
    try std.testing.expect(d.lookup("ran").?.base_form() != null);
    try std.testing.expect(d.lookup("run").?.base_form() == null);
    try std.testing.expect(d.lookup("walk") == null);
    try std.testing.expect(d.lookup("\u{2014}") == null);
}

test "a word set with a ligature finds the plain word's entry" {
    // A PDF's text keeps a ligature's glyph as its one character (ﬁ, U+FB01): the key
    // is folded to its letters, as the dictionary's keys are
    const alloc = std.testing.allocator;
    const file = try build(alloc, &.{
        .{ "affix", "affix", "noun\n1 an addition to a word" },
        .{ "find", "find", "verb\n1 to come upon" },
    });
    defer alloc.free(file);
    const d = Dictionary.open(file).?;
    try std.testing.expectEqualStrings("find", d.lookup("\u{FB01}nd").?.word);
    try std.testing.expectEqualStrings("affix", d.lookup("a\u{FB03}x,").?.word);
}

test "a damaged file is refused, not read past its end" {
    try std.testing.expect(Dictionary.open("NFDICT1\n") == null);
    try std.testing.expect(Dictionary.open("something else entirely") == null);
    // Claims a million entries in a few bytes
    try std.testing.expect(Dictionary.open("NFDICT1\n\x40\x42\x0f\x00") == null);
}

test "trimming keeps the letters and digits of a word" {
    try std.testing.expectEqualStrings("hello", trimmed("\u{201c}hello,\u{201d}"));
    try std.testing.expectEqualStrings("ação", trimmed("(ação)"));
    try std.testing.expectEqualStrings("", trimmed("\u{2014}"));
}
