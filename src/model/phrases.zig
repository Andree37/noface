//! Running mode's phrases: the book a sentence at a time, large, at a fixed spot, for a head
//! that bounces and would lose its line on a page. A sentence too long is cut at a clause
//! (a comma, a semicolon, a dash) or a word, so each piece reads as sense.
const std = @import("std");
const assert = std.debug.assert;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const book_model = @import("book.zig");
const unicode = @import("../text/unicode.zig");
const stats = @import("stats.zig");

/// The bounds of a phrase's time on the screen, as e-ink takes a moment to change.
pub const phrase_us_min = 1500 * std.time.us_per_ms;
pub const phrase_us_max = 40 * std.time.us_per_s;
/// About the words a phrase aims at: enough to read as a piece of the story, few enough to
/// take in at a glance from a treadmill.
pub const words_aim = 8;
/// The most words in a phrase, still taken in a glance or two.
pub const words_max = 18;

comptime {
    assert(phrase_us_min < phrase_us_max);
    assert(words_aim < words_max);
    assert(words_max < words_max_read);
}

/// Whether some text fits the space phrases are shown in, as the caller lays it out.
pub const Fits = struct {
    ctx: *const anyopaque,
    call: *const fn (ctx: *const anyopaque, text: []const u8) bool,

    fn fits(f: Fits, text: []const u8) bool {
        assert(text.len > 0);
        return f.call(f.ctx, text);
    }
};

/// What a phrase ends: the reader takes a breath after each, longer for the larger.
pub const End = enum { word, clause, sentence, paragraph };

/// Bytes `start` to `end` of paragraph `para`'s text.
pub const Phrase = struct {
    para: u32,
    start: u32,
    end: u32,
    words: u32,
    ends: End,

    /// Where the phrase after it is looked for.
    pub fn after(p: Phrase) book_model.Pos {
        return .{ .para = p.para, .byte = p.end };
    }
};

/// The phrase at `from`, or the first after it: paragraphs with no words (a picture, a note's
/// text) are passed over, and a word begun on the page before is taken whole.
pub fn at(paras: []const book_model.Paragraph, from: book_model.Pos, fits: Fits) ?Phrase {
    var para = from.para;
    var byte = from.byte;
    while (para < paras.len) : ({
        para += 1;
        byte = 0;
    }) {
        const p = paras[para];
        if (p.image != null or !p.flows()) continue;
        assert(byte <= p.text.len);
        const after_spaces = skip_spaces(p.text, byte);
        if (after_spaces == p.text.len) continue;
        const first = skip_spaces(p.text, 0);
        const start = last_word_start(p.text, first, after_spaces + 1);
        assert(start <= after_spaces);
        return in_text(p.text, para, start, fits);
    }
    return null;
}

/// The phrase starting at `start` in `text`, a word's first byte: the sentence there, with
/// the short ones after it that fit, or an even piece of it when it doesn't fit.
fn in_text(text: []const u8, para: u32, start: u32, fits: Fits) Phrase {
    assert(start < text.len);
    assert(!space_at(text, start));
    var sentence: Sentence = undefined;
    const n = sentence.read(text, start);
    assert(n > 0);
    const taken = @min(sentence.words_fitting(text, start, n, fits), words_max);
    if (taken < n) {
        const count = even_cut(&sentence, n, taken);
        assert(count > 0);
        assert(count <= taken);
        return phrase_to(text, para, start, sentence.ends[count - 1], count);
    }
    return with_more(text, phrase_to(text, para, start, sentence.ends[n - 1], n), fits);
}

/// Phrase `whole`, and while it's short the sentences after it in its paragraph, each whole,
/// that fit with it.
fn with_more(text: []const u8, whole: Phrase, fits: Fits) Phrase {
    var end = whole.end;
    var words = whole.words;
    while (words < words_aim) {
        const next = skip_spaces(text, end);
        if (next == text.len) break;
        var more: Sentence = undefined;
        const m = more.read(text, next);
        if (words + m > words_max) break;
        if (!fits.fits(text[whole.start..more.ends[m - 1]])) break;
        end = more.ends[m - 1];
        words += m;
    }
    assert(end >= whole.end);
    assert(words >= whole.words);
    return phrase_to(text, whole.para, whole.start, end, words);
}

/// The phrase from `start` to `end`, and what it ends there.
fn phrase_to(text: []const u8, para: u32, start: u32, end: u32, words: u32) Phrase {
    assert(start < end);
    assert(end <= text.len);
    const word_start = last_word_start(text, start, end);
    var ends = ending(text[word_start..end]);
    if (skip_spaces(text, end) == text.len) ends = .paragraph;
    return .{ .para = para, .start = start, .end = end, .words = words, .ends = ends };
}

/// Where to cut a sentence of `n` words, `fit` of which fit: after the clause end
/// nearest an even cut, from half that on, or at the even cut itself.
fn even_cut(sentence: *const Sentence, n: u32, fit: u32) u32 {
    assert(fit < n);
    assert(fit > 0);
    const pieces = div_ceil(u32, n, fit);
    const even = div_ceil(u32, n, pieces);
    assert(even <= fit);
    var best = even;
    var best_distance: u32 = std.math.maxInt(u32);
    for (@max(even / 2, 1)..fit + 1) |count| {
        if (sentence.marks[count - 1] != .clause) continue;
        const words: u32 = @intCast(count);
        const distance = if (words > even) words - even else even - words;
        if (distance < best_distance) {
            best = words;
            best_distance = distance;
        }
    }
    return best;
}

/// The most words of a sentence looked at: one longer is cut where these end.
const words_max_read = 256;

/// A sentence's words, from a word's start: where each ends, and what it ends.
const Sentence = struct {
    ends: [words_max_read]u32,
    marks: [words_max_read]End,

    /// Reads to the sentence's end, the paragraph's, or `words_max_read` words.
    /// Returns how many words.
    fn read(sentence: *Sentence, text: []const u8, start: u32) u32 {
        assert(start < text.len);
        var at_byte = start;
        var count: u32 = 0;
        while (count < words_max_read) {
            const word_start = skip_spaces(text, at_byte);
            if (word_start == text.len) break;
            const word_end = word_end_at(text, word_start);
            sentence.ends[count] = word_end;
            sentence.marks[count] = ending(text[word_start..word_end]);
            count += 1;
            at_byte = word_end;
            if (sentence.marks[count - 1] == .sentence) break;
        }
        assert(count > 0);
        return count;
    }

    /// How many of its `n` words from `start` in `text` fit, found by halving, or 1 when
    /// not even its first does: that is a phrase alone.
    fn words_fitting(s: *const Sentence, text: []const u8, start: u32, n: u32, fits: Fits) u32 {
        assert(n > 0);
        assert(n <= words_max_read);
        if (fits.fits(text[start..s.ends[n - 1]])) return n;
        var taken: u32 = 1;
        var too_many = n;
        while (too_many - taken > 1) {
            const middle = taken + (too_many - taken) / 2;
            const middle_fits = fits.fits(text[start..s.ends[middle - 1]]);
            if (middle_fits) taken = middle else too_many = middle;
        }
        assert(taken <= n);
        return taken;
    }
};

/// What a word ends, by its last mark before any closing quotes or brackets.
fn ending(word: []const u8) End {
    assert(word.len > 0);
    const marked = without_closing(word);
    const sentence = [_][]const u8{ ".", "!", "?", "\u{2026}" } ++ full_width_sentence;
    for (sentence) |m| if (std.mem.endsWith(u8, marked, m)) return .sentence;
    const clause = [_][]const u8{ ",", ";", ":", "\u{2014}", "\u{2013}" } ++ full_width_clause;
    for (clause) |m| if (std.mem.endsWith(u8, marked, m)) return .clause;
    return .word;
}

/// The marks Chinese and Japanese end their sentences and their clauses with.
const full_width_sentence = [_][]const u8{ "\u{3002}", "\u{FF01}", "\u{FF1F}" };
const full_width_clause = [_][]const u8{ "\u{3001}", "\u{FF0C}", "\u{FF1B}", "\u{FF1A}" };

/// `word` without the closing quotes and brackets at its end, of any script ("”", "」"), its
/// first character kept.
fn without_closing(word: []const u8) []const u8 {
    assert(word.len > 0);
    var trimmed = word;
    for (0..word.len) |_| {
        const last_at = unicode.start_at_or_before(trimmed, @intCast(trimmed.len - 1));
        if (last_at == 0) break;
        const last = unicode.character_or_replacement(trimmed, last_at);
        if (!unicode.is_closing(last.cp)) break;
        trimmed = trimmed[0..last_at];
    }
    return trimmed;
}

/// How long a phrase stays up at `wpm`.
pub fn phrase_us(wpm: f64, p: Phrase) u64 {
    assert(wpm > 0);
    assert(p.words > 0);
    const breath: f64 = switch (p.ends) {
        .word, .clause => 1,
        .sentence => 1.1,
        .paragraph => 1.25,
    };
    const us = @as(f64, @floatFromInt(p.words)) * 60 / wpm * breath * std.time.us_per_s;
    const capped = @min(us, @as(f64, phrase_us_max));
    const result = std.math.clamp(@as(u64, @intFromFloat(capped)), phrase_us_min, phrase_us_max);
    assert(result >= phrase_us_min);
    return result;
}

/// Whether a space of any kind starts at byte `i` (no-break and ideographic ones too).
fn space_at(text: []const u8, i: u32) bool {
    assert(i < text.len);
    return unicode.is_space(unicode.character_or_replacement(text, i).cp);
}

/// Past the spaces from `from`: the next word's first byte, or the text's end.
fn skip_spaces(text: []const u8, from: u32) u32 {
    var it = unicode.Characters{ .text = text, .at = from };
    var at_byte = from;
    while (it.next()) |c| {
        if (!unicode.is_space(c.cp)) break;
        at_byte = it.at;
    }
    assert(at_byte <= text.len);
    return at_byte;
}

/// Where the word starting at `from` ends, by the rule of `unicode.word_step`, as words are
/// counted: Chinese and Japanese, with no spaces, a character and the marks after it ("猫。").
fn word_end_at(text: []const u8, from: u32) u32 {
    assert(from < text.len);
    var it = unicode.Characters{ .text = text, .at = from };
    const first = it.next().?;
    var state = unicode.word_step(.space, first.cp).after;
    var at_byte = it.at;
    while (it.next()) |c| {
        const step = unicode.word_step(state, c.cp);
        if (step.starts or step.after == .space) break;
        state = step.after;
        at_byte = it.at;
    }
    assert(at_byte > from);
    return at_byte;
}

/// Where the last word before `end`, from `start` on, starts.
fn last_word_start(text: []const u8, start: u32, end: u32) u32 {
    assert(start < end);
    var word_start = start;
    var at_byte = start;
    while (at_byte < end) {
        word_start = at_byte;
        at_byte = skip_spaces(text, word_end_at(text, at_byte));
    }
    assert(word_start < end);
    return word_start;
}

/// Fits text of up to `bytes` bytes: a stand-in for a font's measure.
fn test_fits(bytes: *const u32) Fits {
    const Measure = struct {
        fn call(ctx: *const anyopaque, text: []const u8) bool {
            const most: *const u32 = @ptrCast(@alignCast(ctx));
            return text.len <= most.*;
        }
    };
    return .{ .ctx = bytes, .call = Measure.call };
}

fn test_phrases(paras: []const book_model.Paragraph, bytes: u32, out: [][]const u8) !u32 {
    var pos: book_model.Pos = .{};
    var count: u32 = 0;
    const room = bytes;
    while (at(paras, pos, test_fits(&room))) |p| : (pos = p.after()) {
        if (count == out.len) return error.TooMany;
        out[count] = paras[p.para].text[p.start..p.end];
        count += 1;
    }
    return count;
}

test "short sentences join while they fit, and pictures and footnotes are skipped" {
    const paras = [_]book_model.Paragraph{
        .{ .text = "He sat. She stood. They waited by the old gate for an hour or more." },
        .{ .text = "", .image = .{ .data = "", .width = 1, .height = 1 } },
        .{ .text = "  \u{201C}Wait!\u{201D} she said.  " },
        .{ .text = "A footnote", .note = true },
        .{ .text = "The end." },
    };
    var out: [16][]const u8 = undefined;
    const count = try test_phrases(&paras, 80, &out);
    const expected = [_][]const u8{
        "He sat. She stood. They waited by the old gate for an hour or more.",
        "\u{201C}Wait!\u{201D} she said.",
        "The end.",
    };
    try std.testing.expectEqual(@as(u32, expected.len), count);
    for (expected, out[0..count]) |e, got| try std.testing.expectEqualStrings(e, got);
    const tight = try test_phrases(paras[0..1], 20, &out);
    try std.testing.expectEqualStrings("He sat. She stood.", out[0]);
    try std.testing.expect(tight > 2);
}

test "a sentence too long for the space is cut evenly at its comma, no few words left over" {
    const paras = [_]book_model.Paragraph{
        .{ .text = "one two three four five six, seven eight nine ten eleven twelve" },
    };
    var out: [4][]const u8 = undefined;
    const room_for_nine_words = 50;
    const count = try test_phrases(&paras, room_for_nine_words, &out);
    try std.testing.expectEqual(@as(u32, 2), count);
    try std.testing.expectEqualStrings("one two three four five six,", out[0]);
    try std.testing.expectEqualStrings("seven eight nine ten eleven twelve", out[1]);
}

test "a long sentence is cut into even pieces of at most the most words, however wide the space" {
    const paras = [_]book_model.Paragraph{
        .{ .text = "a b c d e f g h i j k l m n o p q r s t u v w x y z a b c d e f g h i j k" },
    };
    var out: [8][]const u8 = undefined;
    const count = try test_phrases(&paras, 1000, &out);
    try std.testing.expectEqual(@as(u32, 3), count);
    const words_in_pieces = [_]u32{ 13, 12, 12 };
    for (words_in_pieces, out[0..count]) |words, piece| {
        try std.testing.expect(words <= words_max);
        const spaces: u32 = @intCast(std.mem.count(u8, piece, " "));
        try std.testing.expectEqual(words, spaces + 1);
    }
}

test "a word too long for the space is a phrase by itself" {
    const paras = [_]book_model.Paragraph{.{ .text = "Incomprehensibilities notwithstanding a" }};
    var out: [8][]const u8 = undefined;
    _ = try test_phrases(&paras, 10, &out);
    try std.testing.expectEqualStrings("Incomprehensibilities", out[0]);
}

test "a phrase's time grows with its words and what it ends, within bounds" {
    const word: Phrase = .{ .para = 0, .start = 0, .end = 4, .words = 10, .ends = .word };
    var sentence = word;
    sentence.ends = .sentence;
    try std.testing.expectEqual(@as(u64, 4_000_000), phrase_us(150, word));
    try std.testing.expect(phrase_us(150, sentence) > phrase_us(150, word));
    var one = word;
    one.words = 1;
    try std.testing.expectEqual(phrase_us_min, phrase_us(600, one));
    var long = sentence;
    long.words = 400;
    try std.testing.expectEqual(phrase_us_max, phrase_us(60, long));
}

test "Chinese and Japanese, without spaces, are read a sentence at a time, a word a character" {
    const seven_words = "\u{543e}\u{8f29}\u{306f}\u{732b}\u{3067}\u{3042}\u{308b}\u{3002}";
    const seven_more = "\u{540d}\u{524d}\u{306f}\u{307e}\u{3060}\u{7121}\u{3044}\u{3002}";
    const paras = [_]book_model.Paragraph{.{ .text = seven_words ++ seven_more }};
    var out: [8][]const u8 = undefined;
    const room_for_one: u32 = seven_words.len + 6;
    const count = try test_phrases(&paras, room_for_one, &out);
    try std.testing.expectEqual(@as(u32, 2), count);
    try std.testing.expectEqualStrings(seven_words, out[0]);
    const first = at(&paras, .{}, test_fits(&room_for_one)).?;
    try std.testing.expectEqual(@as(u32, 7), first.words);
    try std.testing.expectEqual(End.sentence, first.ends);
}

test "a phrase never holds more words than running counts as left from its start" {
    const stop_then_letters = "吾輩は猫であるね。The End";
    const hyphenated = "won-derful day.";
    const quotes = "「猫」と言った。“Yes,” he said.";
    const texts = [_][]const u8{ stop_then_letters, hyphenated, quotes };
    const wide: u32 = 1000;
    for (texts) |text| {
        const paras = [_]book_model.Paragraph{.{ .text = text }};
        var from: book_model.Pos = .{ .para = 0, .byte = 0 };
        for (0..text.len) |_| {
            const p = at(&paras, from, test_fits(&wide)) orelse break;
            const left = stats.count_words(text) - stats.count_words(text[0..p.start]);
            try std.testing.expect(left >= p.words);
            from = p.after();
        }
    }
}

test "a sentence ends at its stop, and the quote opening after it starts the next" {
    const wide: u32 = 1000;
    const quoted = "彼女は静かに言った。「あなたの名前は何ですか？」";
    const said = [_]book_model.Paragraph{.{ .text = quoted }};
    const first = at(&said, .{ .para = 0, .byte = 0 }, test_fits(&wide)).?;
    try std.testing.expect(std.mem.endsWith(u8, quoted[first.start..first.end], "。"));
    try std.testing.expectEqual(End.sentence, first.ends);
    const next = at(&said, first.after(), test_fits(&wide)).?;
    try std.testing.expect(std.mem.endsWith(u8, quoted[next.start..next.end], "」"));
}

test "a word's mark is the one under its closing quote" {
    try std.testing.expectEqual(End.sentence, ending("ですか？」"));
}

test "a phrase looked for inside a word starts at the word's start" {
    const wide: u32 = 1000;
    const broken = [_]book_model.Paragraph{.{ .text = "wonderful day." }};
    const p = at(&broken, .{ .para = 0, .byte = 4 }, test_fits(&wide)).?;
    try std.testing.expectEqual(@as(u32, 0), p.start);
    try std.testing.expectEqual(@as(u64, p.words), stats.count_words(broken[0].text));
}
