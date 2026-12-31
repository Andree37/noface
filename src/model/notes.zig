//! Telling footnotes from body text, so notes leave the flow and open from their mark;
//! and the reader's own notes, highlights and bookmarks: what kind each is and where in
//! the text it sits, on any device.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("book.zig");
const unicode = @import("../text/unicode.zig");

/// What a reader's note is: a highlight or a bookmark.
pub const Kind = enum {
    highlight,
    bookmark,

    /// The kind's word in the reader's own notes file (screens/reader/note_store.zig), which
    /// a tag renamed leaves as it is.
    pub fn file_word(k: Kind) []const u8 {
        return switch (k) {
            .highlight => "highlight",
            .bookmark => "bookmark",
        };
    }

    /// The kind a notes file's word names, or null for a word that names none.
    pub fn from_file_word(word: []const u8) ?Kind {
        for (std.enums.values(Kind)) |k| {
            if (std.mem.eql(u8, word, k.file_word())) return k;
        }
        return null;
    }
};

/// Why a store of notes gave no whole answer, never taken for no notes: a save would write
/// over them. `NotKept` is whole: the device keeps none at all, the book's all noface's own.
pub const ReadError = error{ OutOfMemory, Unavailable, NotKept };

/// A place in a book's text by its own numbering: the element and the character offset
/// in it, and the short position the book's paragraphs carry (model/highlights.zig).
pub const Point = struct { element: u32, offset: u32, short: u32 };

const max_reference_bytes = 12;

const max_label_bytes = 8;

const max_note_gap = 3;

pub const max_note_parts = 8;

comptime {
    const highlight_word = Kind.highlight.file_word();
    const bookmark_word = Kind.bookmark.file_word();
    const words_differ = !std.mem.eql(u8, highlight_word, bookmark_word);
    assert(words_differ);
    assert(max_label_bytes <= max_reference_bytes);
    assert(max_note_gap < max_note_parts);
}

/// Paragraphs a note spans, starting at its target.
pub fn note_length(paragraphs: []const book.Paragraph, target: u32) u32 {
    assert(target < paragraphs.len);
    var n: u32 = 1;
    while (n < max_note_parts and target + n < paragraphs.len) : (n += 1) {
        const p = paragraphs[target + n];
        if (!p.note or p.note_start) break;
    }
    assert(n >= 1);
    assert(n <= max_note_parts);
    assert(target + n <= paragraphs.len);
    return n;
}

/// Whether `p`, one of `paragraphs`, links to a note's start.
fn has_note_reference(p: *const book.Paragraph, paragraphs: []const book.Paragraph) bool {
    for (p.links) |l| {
        assert(l.target < paragraphs.len);
        if (paragraphs[l.target].note_start) return true;
    }
    return false;
}

/// Whether `s` marks a note, a number or a symbol: a word linked is a cross-reference. Marks
/// decide what flows on a page, so with this page_store.zig `layout_version` changes too.
pub fn is_mark(s: []const u8) bool {
    var letters: u32 = 0;
    var it = unicode.Characters{ .text = s };
    while (it.next()) |c| {
        if (unicode.is_letter(c.cp)) letters += 1;
    }
    assert(letters <= s.len);
    return letters <= 1;
}

/// Whether `text` begins with the letters and digits of `mark`, ignoring the brackets,
/// spaces and marks around either: "[12] See…" opens with "12", as does "12. See…".
fn opens_with(text: []const u8, mark: []const u8) bool {
    const core = letters_of(mark);
    const only_symbols = core.len == 0;
    if (only_symbols) return true;
    const start = text[letters_start(text)..];
    if (!std.mem.startsWith(u8, start, core)) return false;
    assert(start.len >= core.len);
    if (start.len == core.len) return true;
    const after = unicode.character_or_replacement(start, @intCast(core.len));
    const last_at = unicode.start_at_or_before(core, @intCast(core.len - 1));
    const last = unicode.character_or_replacement(core, last_at);
    const mark_goes_on = same_kind(last.cp, after.cp);
    return !mark_goes_on;
}

/// `s` from its first letter or digit to its last: empty when it has none.
fn letters_of(s: []const u8) []const u8 {
    const start = letters_start(s);
    return s[start..@max(start, letters_end(s))];
}

/// Whether two characters are both letters, or both numbers: one goes on from the
/// other within a word or a number.
fn same_kind(a: u21, b: u21) bool {
    if (!unicode.is_letter_or_number(a) or !unicode.is_letter_or_number(b)) return false;
    return unicode.is_letter(a) == unicode.is_letter(b);
}

/// Where `s`'s first letter or digit starts, or its end when it has none.
fn letters_start(s: []const u8) u32 {
    var it = unicode.Characters{ .text = s };
    var start: u32 = 0;
    while (it.next()) |c| {
        if (unicode.is_letter_or_number(c.cp)) break;
        start = it.at;
    }
    assert(start <= s.len);
    return start;
}

/// Where `s`'s last letter or digit ends, or its start when it has none.
fn letters_end(s: []const u8) u32 {
    var it = unicode.Characters{ .text = s };
    var end: u32 = 0;
    while (it.next()) |c| {
        if (unicode.is_letter_or_number(c.cp)) end = it.at;
    }
    assert(end <= s.len);
    return end;
}

/// Marks each note of a book, whole, by the short links in its text that point forward to
/// where one starts. A contents line is a link whole, and a note's link back points backward.
pub fn mark_notes(paragraphs: []book.Paragraph) void {
    for (paragraphs, 0..) |p, i| {
        for (p.links) |l| {
            if (!references_note(paragraphs, @intCast(i), l)) continue;
            paragraphs[l.target].note = true;
            paragraphs[l.target].note_start = true;
        }
    }
    take_text_after_labels(paragraphs);
    take_gaps(paragraphs);
    take_hidden_parts(paragraphs);
}

/// Whether link `l` of paragraph `from` is a note's reference. A note may be set smaller than
/// the text, and then opens with its mark; a heading, a picture or a place inside is body.
fn references_note(paragraphs: []const book.Paragraph, from: u32, l: book.Link) bool {
    const text = paragraphs[from].text;
    const forward = l.target > from and l.target < paragraphs.len;
    const over_text = l.start < l.end and l.end <= text.len;
    if (!forward or !over_text) return false;
    const target = paragraphs[l.target];
    const target_is_body = l.inside or target.image != null or
        target.look.size > book.normal_size;
    if (target_is_body) return false;
    const span = l.end - l.start;
    const short = span <= max_reference_bytes and span * 2 <= text.len;
    if (!short) return false;
    const mark = text[l.start..l.end];
    if (!is_mark(mark)) return false;
    const set_smaller = target.look.size < book.normal_size;
    return !set_smaller or opens_with(target.text, mark);
}

/// Some books put a note's number in its own paragraph, with its text in the next.
fn take_text_after_labels(paragraphs: []book.Paragraph) void {
    for (paragraphs, 0..) |p, i| {
        const label_only = p.note_start and p.text.len <= max_label_bytes;
        if (label_only and i + 1 < paragraphs.len) paragraphs[i + 1].note = true;
    }
}

/// A short gap between two notes of a section is the rest of the first, or body text when
/// a paragraph of it references a note itself.
fn take_gaps(paragraphs: []book.Paragraph) void {
    var previous: ?u32 = null;
    for (paragraphs, 0..) |p, i| {
        if (!p.note_start) continue;
        defer previous = @intCast(i);
        const from = previous orelse continue;
        assert(from < i);
        assert(paragraphs[from].note_start);
        if (paragraphs[from].section != p.section or i - from - 1 > max_note_gap) continue;
        const gap = paragraphs[from + 1 .. i];
        const is_body = for (gap) |*g| {
            if (has_note_reference(g, paragraphs)) break true;
        } else false;
        if (is_body) continue;
        for (gap) |*g| g.note = true;
    }
}

/// A note the book hides, to show it as a reference is tapped, has its later paragraphs
/// hidden with it: they're the note's, up to what's shown again, or the next section.
fn take_hidden_parts(paragraphs: []book.Paragraph) void {
    var hidden_note_section: ?u32 = null;
    for (paragraphs) |*p| {
        if (!p.hidden) hidden_note_section = null;
        if (hidden_note_section) |section| {
            if (p.section == section) p.note = true else hidden_note_section = null;
        }
        if (p.hidden and p.note_start) hidden_note_section = p.section;
        if (p.note_start) assert(p.note);
    }
}

test "a hidden note opens whole: its later paragraphs are hidden with it" {
    var paras = [_]book.Paragraph{
        .{
            .text = "body text with a reference in it",
            .links = &.{.{ .start = 10, .end = 11, .target = 1 }},
        },
        .{ .text = "the note", .hidden = true },
        .{ .text = "its second paragraph", .hidden = true },
        .{ .text = "more body" },
        .{ .text = "hidden, no note's", .hidden = true },
    };
    mark_notes(&paras);
    try std.testing.expectEqual(@as(u32, 2), note_length(&paras, 1));
    try std.testing.expect(!paras[3].note);
    try std.testing.expect(!paras[4].note);
    try std.testing.expect(!paras[4].flows());
}

test "short forward references mark their target as a note" {
    var paras = [_]book.Paragraph{
        .{
            .text = "body text with a reference in it",
            .links = &.{.{ .start = 10, .end = 11, .target = 2 }},
        },
        .{ .text = "more body" },
        .{ .text = "the note", .links = &.{.{ .start = 0, .end = 1, .target = 0 }} },
    };
    mark_notes(&paras);
    try std.testing.expect(paras[2].note);
    const links_back = &paras[0];
    try std.testing.expect(!links_back.note);
    try std.testing.expect(!paras[1].note);
}

test "a link reaching past its paragraph's text is skipped, never read" {
    var paras = [_]book.Paragraph{
        .{
            .text = "Some text, with a note.1",
            .links = &.{
                .{ .start = 23, .end = 25, .target = 1 },
                .{ .start = 30, .end = 31, .target = 1 },
                .{ .start = 5, .end = 5, .target = 1 },
            },
        },
        .{ .text = "1 The note." },
    };
    mark_notes(&paras);
    try std.testing.expect(!paras[1].note);
    try std.testing.expect(!paras[0].note);
}

test "page numbers that point at headings or into paragraphs hide nothing" {
    var paras = [_]book.Paragraph{
        .{ .text = "The efforts of his aunt 448", .links = &.{
            .{ .start = 24, .end = 27, .target = 1 },
            .{ .start = 24, .end = 27, .target = 2, .inside = true },
        } },
        .{ .text = "Chapter I.", .look = .{ .size = book.normal_size + 1 } },
        .{ .text = "It is a truth universally acknowledged" },
    };
    mark_notes(&paras);
    try std.testing.expect(!paras[1].note);
    try std.testing.expect(!paras[2].note);
}

test "a contents line does not hide its chapter" {
    var paras = [_]book.Paragraph{
        .{
            .text = "book.Chapter 1",
            .links = &.{.{ .start = 0, .end = 9, .target = 1 }},
        },
        .{ .text = "book.Chapter 1 begins" },
    };
    mark_notes(&paras);
    try std.testing.expect(!paras[1].note);
}

test "a number on its own takes the next paragraph with it" {
    var paras = [_]book.Paragraph{
        .{
            .text = "body text with a reference in it",
            .links = &.{.{ .start = 10, .end = 11, .target = 1 }},
        },
        .{ .text = "12" },
        .{ .text = "the note text itself, which is much longer" },
        .{ .text = "body continues here" },
    };
    mark_notes(&paras);
    try std.testing.expect(paras[1].note);
    try std.testing.expect(paras[2].note);
    try std.testing.expect(!paras[3].note);
}

test "paragraphs between notes stay with their note" {
    var paras = [_]book.Paragraph{
        .{ .text = "body text with a reference and another one", .links = &.{
            .{ .start = 5, .end = 6, .target = 1 },
            .{ .start = 9, .end = 10, .target = 3 },
        } },
        .{ .text = "first note", .section = 1 },
        .{ .text = "second paragraph of the first note", .section = 1 },
        .{ .text = "second note", .section = 1 },
        .{ .text = "next chapter", .section = 2 },
    };
    mark_notes(&paras);
    try std.testing.expect(paras[2].note);
    try std.testing.expectEqual(@as(u32, 2), note_length(&paras, 1));
    try std.testing.expectEqual(@as(u32, 1), note_length(&paras, 3));
    try std.testing.expect(!paras[4].note);
}

test "inline notes do not swallow body text with references" {
    var paras = [_]book.Paragraph{
        .{
            .text = "body text with a reference in it",
            .links = &.{.{ .start = 5, .end = 6, .target = 1 }},
        },
        .{ .text = "inline note" },
        .{
            .text = "more body text with its own reference",
            .links = &.{.{ .start = 5, .end = 6, .target = 3 }},
        },
        .{ .text = "another inline note" },
    };
    mark_notes(&paras);
    try std.testing.expect(!paras[2].note);
}

test "marks are numbers and symbols, not words" {
    try std.testing.expect(is_mark("12"));
    try std.testing.expect(is_mark("[3]"));
    try std.testing.expect(is_mark("*"));
    try std.testing.expect(is_mark("\u{2020}"));
    try std.testing.expect(is_mark("a"));
    try std.testing.expect(!is_mark("Taleb"));
    try std.testing.expect(!is_mark("\u{e9}t\u{e9}"));
}

test "a linked word does not hide its target" {
    var paras = [_]book.Paragraph{
        .{
            .text = "as argued by Popper in the earlier chapter",
            .links = &.{.{ .start = 13, .end = 19, .target = 1 }},
        },
        .{ .text = "a heading that must stay visible" },
    };
    mark_notes(&paras);
    try std.testing.expect(!paras[1].note);
}

test "a note set smaller than the text is still a note" {
    var paras = [_]book.Paragraph{
        .{
            .text = "See the note.1",
            .links = &.{.{ .start = 13, .end = 14, .target = 1 }},
        },
        .{ .text = "1 The note itself.", .look = .{ .size = 0 } },
    };
    mark_notes(&paras);
    try std.testing.expect(paras[1].note_start);
}

test "a smaller caption a list of pictures links to stays in the text" {
    var paras = [_]book.Paragraph{
        .{
            .text = "The castle at dawn 21",
            .links = &.{.{ .start = 19, .end = 21, .target = 1 }},
        },
        .{ .text = "Plate 3. The castle at dawn.", .look = .{ .size = 0 } },
    };
    mark_notes(&paras);
    try std.testing.expect(!paras[1].note_start);
}

test "a note's mark has a letter at most, counted in any script" {
    try std.testing.expect(is_mark("12"));
    try std.testing.expect(is_mark("*"));
    try std.testing.expect(is_mark("a"));
    const japanese_one_letter = "\u{8a33}";
    const russian_word = "\u{43f}\u{440}\u{438}\u{43c}";
    const japanese_word_numbered = "\u{8a33}\u{6ce8}1";
    try std.testing.expect(is_mark(japanese_one_letter));
    try std.testing.expect(!is_mark(russian_word));
    try std.testing.expect(!is_mark(japanese_word_numbered));
    try std.testing.expect(!is_mark("see"));
}

test "a note's mark matches its note by whole characters" {
    try std.testing.expect(opens_with("[12] See the map.", "12"));
    try std.testing.expect(opens_with("12. See the map.", "[12]"));
    try std.testing.expect(!opens_with("12 Another note", "1"));
}

test "a mark set small without a space opens its note, unless a word or number goes on" {
    try std.testing.expect(opens_with("1The note itself.", "1"));
    try std.testing.expect(opens_with("\u{2460}\u{8fd9}\u{662f}\u{6ce8}\u{91ca}", "\u{2460}"));
    try std.testing.expect(!opens_with("ab note", "a"));
}

test "a mark of symbols matches any note, with no letter to compare" {
    try std.testing.expect(opens_with("\u{2021} Another note", "\u{2020}"));
    try std.testing.expect(opens_with("A note", "*"));
}

test "a mark in another script matches between no-break spaces, by whole words" {
    try std.testing.expect(opens_with("\u{a0}\u{8a33}\u{a0}See", "\u{8a33}"));
    try std.testing.expect(!opens_with("\u{8a33}\u{6ce8} See", "\u{8a33}"));
}

test "a notes file's word names its kind, and no other word does" {
    for (std.enums.values(Kind)) |k| {
        try std.testing.expectEqual(@as(?Kind, k), Kind.from_file_word(k.file_word()));
    }
}

test "the numbering line a notes file starts with names no kind" {
    try std.testing.expectEqual(@as(?Kind, null), Kind.from_file_word("numbering-5"));
    try std.testing.expectEqual(@as(?Kind, null), Kind.from_file_word(""));
}
