//! What a character is, by Unicode's own tables, and its plain form, for matching words
//! however a book writes them. The only file that imports uucode (build.zig.zon), so the
//! Unicode version and the fields built into its tables (build.zig `unicode_fields`) are
//! one place to look at.
const std = @import("std");
const assert = std.debug.assert;
const uucode = @import("uucode");

/// The highest code point Unicode has room for.
pub const code_point_max = 0x10ffff;
/// The most bytes a character takes in UTF-8 (RFC 3629, 3).
pub const character_bytes_max = 4;
/// The curly quotes books are set with, and the plain ones a keyboard types for them.
const plain_quotes = [_]struct { curly: u21, plain: u21 }{
    .{ .curly = '‘', .plain = '\'' },
    .{ .curly = '’', .plain = '\'' },
    .{ .curly = letter_apostrophe, .plain = '\'' },
    .{ .curly = '“', .plain = '"' },
    .{ .curly = '”', .plain = '"' },
    .{ .curly = '„', .plain = '"' },
};
const letter_apostrophe = 0x02bc;

/// The end of ASCII, whose characters are a byte each in UTF-8 and answered here without
/// the tables.
pub const ascii_end = 0x80;
/// What a byte that starts no character reads as, where text isn't UTF-8.
pub const replacement = 0xfffd;
/// More steps than any canonical decomposition takes to a letter's base (ǖ, ü, u).
const decompositions_max = 8;

/// A character in UTF-8 text: its code point, and how many bytes it takes.
pub const Character = struct { cp: u21, len: u32 };

/// The character starting at byte `i` of `text`, or null when none starts there: a
/// byte inside one, or text that isn't UTF-8.
pub fn character_at(text: []const u8, i: u32) ?Character {
    assert(i < text.len);
    if (text[i] < ascii_end) return .{ .cp = text[i], .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
    if (i + len > text.len) return null;
    const cp = std.unicode.utf8Decode(text[i..][0..len]) catch return null;
    assert(len >= 1);
    assert(len <= 4);
    return .{ .cp = cp, .len = len };
}

/// The character starting at byte `i` of `text`, or a byte none starts at, read as
/// `replacement`.
pub fn character_or_replacement(text: []const u8, i: u32) Character {
    assert(i < text.len);
    return character_at(text, i) orelse .{ .cp = replacement, .len = 1 };
}

/// The characters of `text` one after another, every byte of it in one
/// (`character_or_replacement`).
pub const Characters = struct {
    text: []const u8,
    /// Where the next character starts.
    at: u32 = 0,

    pub fn next(it: *Characters) ?Character {
        assert(it.at <= it.text.len);
        if (it.at == it.text.len) return null;
        const c = character_or_replacement(it.text, it.at);
        it.at += c.len;
        assert(it.at <= it.text.len);
        return c;
    }
};

/// Whether all of `text` is UTF-8.
pub fn is_utf8(text: []const u8) bool {
    return std.unicode.utf8ValidateSlice(text);
}

/// How many characters `text` has, or null when it isn't all UTF-8.
pub fn count_characters(text: []const u8) ?u32 {
    const count = std.unicode.utf8CountCodepoints(text) catch return null;
    assert(count <= text.len);
    return @intCast(count);
}

/// Whether `byte` is inside a character written in more than one byte: none starts at it.
pub fn inside_character(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

/// The most bytes of a character after its first.
const continuation_bytes_max = character_bytes_max - 1;

/// The nearest place at or before `at` that's no character's inside, `text.len` such a
/// place, and any in a run of stray bytes.
pub fn start_at_or_before(text: []const u8, at: u32) u32 {
    assert(at <= text.len);
    var start = at;
    for (0..continuation_bytes_max) |_| {
        if (start == 0 or start == text.len or !inside_character(text[start])) break;
        start -= 1;
    }
    assert(start <= at);
    return start;
}

/// `text` copied into `out`, as much as fits, cut where a character starts, never
/// inside one: the copy, a slice of `out`.
pub fn copy_cut(out: []u8, text: []const u8) []u8 {
    const fits: u32 = @intCast(@min(text.len, out.len));
    const length = start_at_or_before(text, fits);
    @memcpy(out[0..length], text[0..length]);
    assert(length <= out.len);
    return out[0..length];
}

test "a copy is cut on a character, never inside one" {
    var out: [4]u8 = undefined;
    try std.testing.expectEqualStrings("Caf", copy_cut(&out, "Caf\u{e9}s"));
    try std.testing.expectEqualStrings("ab", copy_cut(&out, "ab"));
}

/// The nearest place at or after `at` that's no character's inside, `text.len` such a
/// place, and any in a run of stray bytes.
pub fn start_at_or_after(text: []const u8, at: u32) u32 {
    assert(at <= text.len);
    var start = at;
    for (0..continuation_bytes_max) |_| {
        if (start == text.len or !inside_character(text[start])) break;
        start += 1;
    }
    assert(start >= at);
    return start;
}

/// `cp` in UTF-8, in `out`, or null for a code point UTF-8 can't hold (a surrogate).
pub fn encode(cp: u21, out: *[4]u8) ?[]const u8 {
    assert(cp <= code_point_max);
    const length = std.unicode.utf8Encode(cp, out) catch return null;
    return out[0..length];
}

/// What a character folds to (`fold`): one letter, or a Latin ligature's two or three.
pub const Folded = struct {
    len: u8 = 0,
    code_points: [ligature_letters_max]u21 = undefined,

    pub fn slice(folded: *const Folded) []const u21 {
        assert(folded.len >= 1);
        assert(folded.len <= ligature_letters_max);
        return folded.code_points[0..folded.len];
    }
};

/// `cp` as words are matched, ignoring case and accents: its base letter case-folded, or
/// a Latin ligature's letters (`ligature_letters`), each so folded.
pub fn fold(cp: u21) Folded {
    assert(cp <= code_point_max);
    var folded: Folded = .{};
    var single: [1]u21 = undefined;
    for (ligature_letters(cp, &single)) |letter| {
        folded.code_points[folded.len] = fold_letter(letter);
        folded.len += 1;
    }
    assert(folded.len >= 1);
    return folded;
}

/// `cp`'s base letter case-folded, or a typographic quote's plain one.
fn fold_letter(cp: u21) u21 {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return std.ascii.toLower(@intCast(cp));
    for (plain_quotes) |q| {
        if (q.curly == cp) return q.plain;
    }
    const folded = uucode.get(.case_folding_simple, base(uucode.get(.case_folding_simple, cp)));
    assert(uucode.get(.case_folding_simple, folded) == folded);
    return folded;
}

/// The letter `cp` is made from, without the accents its canonical decomposition puts
/// on it: `cp` itself when it has none.
fn base(cp: u21) u21 {
    assert(cp <= code_point_max);
    var at = cp;
    for (0..decompositions_max) |_| {
        if (uucode.get(.decomposition_type, at) != .canonical) return at;
        var buffer: [1]u21 = undefined;
        const parts = uucode.get(.decomposition_mapping, at).with(&buffer, at);
        assert(parts.len > 0);
        assert(parts[0] != at);
        at = parts[0];
    } else unreachable;
}

/// The Latin ligatures Unicode has for compatibility, U+FB00 to U+FB06 in its Alphabetic
/// Presentation Forms (ﬀ ﬁ ﬂ ﬃ ﬄ ﬅ ﬆ): each one character for two or three letters.
const latin_ligature_first = 0xfb00;
const latin_ligature_last = 0xfb06;
/// The most letters a Latin ligature stands for (ﬃ, ﬄ).
const ligature_letters_max = 3;

/// The letters `cp` is: a Latin ligature's by its compatibility decomposition (ﬁ is f
/// then i), else `cp` itself, put in `single`.
fn ligature_letters(cp: u21, single: *[1]u21) []const u21 {
    assert(cp <= code_point_max);
    single[0] = cp;
    if (cp < latin_ligature_first or cp > latin_ligature_last) return single;
    assert(uucode.get(.decomposition_type, cp) == .compat);
    const parts = uucode.get(.decomposition_mapping, cp).with(single, cp);
    assert(parts.len > 1);
    assert(parts.len <= ligature_letters_max);
    return parts;
}

/// `cp` with its case folded and its accents kept, as text is compared ignoring case.
pub fn fold_case(cp: u21) u21 {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return std.ascii.toLower(@intCast(cp));
    return uucode.get(.case_folding_simple, cp);
}

/// How `a` and `b` are ordered ignoring case, character by character in any script; a
/// byte that starts no character is compared as it is.
pub fn order_ignoring_case(a: []const u8, b: []const u8) std.math.Order {
    var i: u32 = 0;
    var j: u32 = 0;
    while (i < a.len and j < b.len) {
        const ka = order_key(a, i);
        const kb = order_key(b, j);
        const order = std.math.order(ka.key, kb.key);
        if (order != .eq) return order;
        i += ka.len;
        j += kb.len;
    }
    assert(i >= a.len or j >= b.len);
    return std.math.order(a.len - i, b.len - j);
}

/// What the character at `i` sorts by, ignoring case: its case-folded code point, or past
/// every code point for a byte that starts none.
fn order_key(text: []const u8, i: u32) struct { key: u32, len: u32 } {
    assert(i < text.len);
    if (character_at(text, i)) |c| return .{ .key = fold_case(c.cp), .len = c.len };
    return .{ .key = code_point_max + 1 + @as(u32, text[i]), .len = 1 };
}

/// Whether `a` and `b` are the same text ignoring case, in any script.
pub fn eql_ignoring_case(a: []const u8, b: []const u8) bool {
    return order_ignoring_case(a, b) == .eq;
}

/// Whether `a` comes before `b` ignoring case, in any script: for sorting names.
pub fn less_ignoring_case(a: []const u8, b: []const u8) bool {
    return order_ignoring_case(a, b) == .lt;
}

/// `cp` in lowercase, by Unicode's simple mapping: one code point for one.
pub fn lowercase(cp: u21) u21 {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return std.ascii.toLower(@intCast(cp));
    return uucode.get(.simple_lowercase_mapping, cp);
}

const Category = uucode.TypeOf(.general_category);
const Bidi = uucode.TypeOf(.bidi_class);

const letters = [_]Category{
    .letter_uppercase, .letter_lowercase, .letter_titlecase, .letter_modifier, .letter_other,
};
const numbers = [_]Category{ .number_decimal_digit, .number_letter, .number_other };
/// Marks that take no room: a nonspacing one (an accent), an enclosing one (a circle).
const combining = [_]Category{ .mark_nonspacing, .mark_enclosing };
/// The bidirectional classes Python's `str.isspace` takes for spaces.
const spacing = [_]Bidi{ .whitespace, .segment_separator, .paragraph_separator };

/// Whether `value` is one of `set`.
fn one_of(comptime T: type, value: T, comptime set: []const T) bool {
    inline for (set) |member| {
        if (value == member) return true;
    }
    return false;
}

/// `cp` in uppercase, by Unicode's simple mapping: one code point for one.
pub fn uppercase(cp: u21) u21 {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return std.ascii.toUpper(@intCast(cp));
    return uucode.get(.simple_uppercase_mapping, cp);
}

/// Whether `cp` is a letter, in any script.
pub fn is_letter(cp: u21) bool {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return std.ascii.isAlphabetic(@intCast(cp));
    return one_of(Category, uucode.get(.general_category, cp), &letters);
}

/// Whether `text` has a letter in it, in any script: a name, not a number or a year.
pub fn has_letter(text: []const u8) bool {
    var characters: Characters = .{ .text = text };
    while (characters.next()) |c| if (is_letter(c.cp)) return true;
    return false;
}

/// Whether `cp` is a letter or a digit, or any other number (a Roman numeral, ½).
pub fn is_letter_or_number(cp: u21) bool {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return std.ascii.isAlphanumeric(@intCast(cp));
    const category = uucode.get(.general_category, cp);
    return one_of(Category, category, &letters) or one_of(Category, category, &numbers);
}

/// Whether `cp` is a mark drawn on the character before it, taking no room of its own:
/// an accent written apart from its letter, a vowel sign over a consonant.
pub fn is_combining(cp: u21) bool {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return false;
    return one_of(Category, uucode.get(.general_category, cp), &combining);
}

/// Whether `cp` is a nonspacing or spacing combining mark (Mn, Mc), as line breaking
/// asks of a script written without spaces (UAX #14, LB1, class SA).
pub fn is_spacing_or_nonspacing_mark(cp: u21) bool {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return false;
    const category = uucode.get(.general_category, cp);
    return category == .mark_nonspacing or category == .mark_spacing_combining;
}

/// Whether `cp` is an initial quotation mark by its category (Pi): ‘ “ «.
pub fn is_initial_quote(cp: u21) bool {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return false;
    return uucode.get(.general_category, cp) == .punctuation_initial_quote;
}

/// Whether `cp` is a final quotation mark by its category (Pf): ’ ” ».
pub fn is_final_quote(cp: u21) bool {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return false;
    return uucode.get(.general_category, cp) == .punctuation_final_quote;
}

/// Whether `cp` is set wide or half width in East Asian text (UAX #11: Fullwidth, Wide
/// or Halfwidth), the set UAX #14 calls $EastAsian.
pub fn is_east_asian_width(cp: u21) bool {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return false;
    const width = uucode.get(.east_asian_width, cp);
    return width == .fullwidth or width == .wide or width == .halfwidth;
}

/// Whether `cp` is kept for an emoji (Extended_Pictographic) not yet assigned (Cn), as
/// line breaking asks (UAX #14, LB30b).
pub fn is_pictographic_unassigned(cp: u21) bool {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return false;
    if (!uucode.get(.is_extended_pictographic, cp)) return false;
    return uucode.get(.general_category, cp) == .other_not_assigned;
}

/// Whether `cp` is drawn as nothing at all, taking no room: a variation selector (the
/// one asking ❤ to show as a picture), a zero-width joiner or space, a word joiner.
pub fn is_invisible(cp: u21) bool {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return false;
    return uucode.get(.is_default_ignorable, cp);
}

/// Scripts written without spaces between words, whose every character is counted as
/// a word, as word counters count Chinese and Japanese.
const word_per_character = [_]Script{ .han, .hiragana, .katakana };
const Script = uucode.TypeOf(.script);

/// Whether `cp` is read as a word by itself: a character of Chinese or Japanese, which
/// put no spaces between words.
pub fn is_word_by_itself(cp: u21) bool {
    assert(cp <= code_point_max);
    if (cp < ascii_end) return false;
    return one_of(Script, uucode.get(.script, cp), &word_per_character);
}

/// What came before a character: a space or the text's start, a word, or a word by itself
/// and the punctuation and marks that stay with it.
pub const WordState = enum { space, word, by_itself };

/// Whether `cp` opens a quote or bracket ("(", "“", "「"), by Unicode's category.
pub fn is_opening(cp: u21) bool {
    assert(cp <= code_point_max);
    const category = uucode.get(.general_category, cp);
    return category == .punctuation_open or category == .punctuation_initial_quote;
}

/// Whether `cp` closes a quote or bracket (")", "”", "」"), by Unicode's category, or is
/// one of ASCII's quotes, which close as often as they open.
pub fn is_closing(cp: u21) bool {
    assert(cp <= code_point_max);
    if (cp == '"' or cp == '\'') return true;
    const category = uucode.get(.general_category, cp);
    return category == .punctuation_close or category == .punctuation_final_quote;
}

/// Whether `cp` starts a word after `before`, and what it leaves for the next: the one
/// rule every counter of words reads text by.
pub fn word_step(before: WordState, cp: u21) struct { starts: bool, after: WordState } {
    assert(cp <= code_point_max);
    if (is_space(cp)) return .{ .starts = false, .after = .space };
    if (is_word_by_itself(cp)) return .{ .starts = true, .after = .by_itself };
    switch (before) {
        .space => return .{ .starts = true, .after = .word },
        .word => return .{ .starts = false, .after = .word },
        .by_itself => {
            if (is_letter_or_number(cp)) return .{ .starts = true, .after = .word };
            if (is_opening(cp)) return .{ .starts = false, .after = .space };
            return .{ .starts = false, .after = .by_itself };
        },
    }
}

/// Marks that end a sentence in the Latin, Arabic, Devanagari, Chinese and Japanese
/// scripts.
const sentence_ends = [_]u21{
    '.',    '!',    '?',    0x2026, 0x203c, 0x2047, 0x2048, 0x2049, 0x061f, 0x06d4,
    0x0964, 0x3002, 0xff01, 0xff0e, 0xff1f, 0xff61,
};

/// Whether `cp` ends a sentence (`sentence_ends`).
pub fn ends_sentence(cp: u21) bool {
    assert(cp <= code_point_max);
    return std.mem.indexOfScalar(u21, &sentence_ends, cp) != null;
}

/// Whether `cp` is a space of any width, a line or paragraph break, or a tab, as
/// Python's `str.isspace` has it.
pub fn is_space(cp: u21) bool {
    assert(cp <= code_point_max);
    if (uucode.get(.general_category, cp) == .separator_space) return true;
    return one_of(Bidi, uucode.get(.bidi_class, cp), &spacing);
}

test "a character is read where one starts, and nowhere else" {
    const text = "a\u{e9}\u{201c}";
    try std.testing.expectEqual(Character{ .cp = 'a', .len = 1 }, character_at(text, 0).?);
    try std.testing.expectEqual(Character{ .cp = 0xe9, .len = 2 }, character_at(text, 1).?);
    try std.testing.expect(character_at(text, 2) == null);
    try std.testing.expectEqual(Character{ .cp = 0x201c, .len = 3 }, character_at(text, 3).?);
    try std.testing.expect(character_at(text[0..4], 3) == null);
}

test "words match however their letters are accented or cased" {
    const pairs = [_][2]u21{
        .{ 'A', 'a' },                .{ 'a', 'a' },
        .{ 'Ç', 'c' },
        .{ 'ã', 'a' },
        .{ 'ǖ', 'u' },
        .{ 'İ', 'i' },
        .{ 'Ά', 'α' },
        .{ 'Й', 'и' },
        .{ 'Æ', 'æ' },
        .{ 'Ø', 'ø' },
        .{ 'ß', 'ß' },
        .{ '1', '1' },                .{ ' ', ' ' },
        .{ '’', '\'' },
        .{ letter_apostrophe, '\'' },
        .{ '“', '"' },
    };
    for (pairs) |pair| {
        const folded = fold(pair[0]);
        try std.testing.expectEqualSlices(u21, &.{pair[1]}, folded.slice());
    }
}

test "a Latin ligature folds to its letters, so a word typed finds one set with it" {
    const ligatures = [_]struct { cp: u21, letters: []const u21 }{
        .{ .cp = 0xfb00, .letters = &.{ 'f', 'f' } },
        .{ .cp = 0xfb01, .letters = &.{ 'f', 'i' } },
        .{ .cp = 0xfb02, .letters = &.{ 'f', 'l' } },
        .{ .cp = 0xfb03, .letters = &.{ 'f', 'f', 'i' } },
        .{ .cp = 0xfb04, .letters = &.{ 'f', 'f', 'l' } },
        .{ .cp = 0xfb05, .letters = &.{ 's', 't' } },
        .{ .cp = 0xfb06, .letters = &.{ 's', 't' } },
    };
    for (ligatures) |ligature| {
        const folded = fold(ligature.cp);
        try std.testing.expectEqualSlices(u21, ligature.letters, folded.slice());
    }
    const after = fold(latin_ligature_last + 1);
    try std.testing.expectEqual(1, after.len);
}

test "letters are told from digits, marks, spaces and punctuation in any script" {
    for ([_]u21{ 'a', 'Z', 0xe9, 0x3b1, 0x4e2d, 0x5d0 }) |cp| try std.testing.expect(is_letter(cp));
    for ([_]u21{ '1', '.', ' ', 0x301, 0x2019, 0x2014 }) |cp| {
        try std.testing.expect(!is_letter(cp));
    }
    try std.testing.expect(has_letter("1984 \u{4e2d}"));
    try std.testing.expect(!has_letter("1984, \u{2014}"));
    const acute_accent = 0x301;
    const vowel_sign_taking_room = 0x93f;
    const vowel_sign_below = 0x941;
    try std.testing.expect(is_letter_or_number('7'));
    try std.testing.expect(is_letter_or_number('½'));
    try std.testing.expect(!is_letter_or_number('“'));
    try std.testing.expect(is_combining(acute_accent));
    try std.testing.expect(!is_combining(vowel_sign_taking_room));
    try std.testing.expect(is_combining(vowel_sign_below));
    try std.testing.expect(!is_combining('e'));
    for ([_]u21{ 0xfe0f, 0xe0100, 0x34f, 0x200d, 0x200b }) |cp| {
        try std.testing.expect(is_invisible(cp));
    }
    for ([_]u21{ 'a', ' ', 0x301, 0x2764 }) |cp| try std.testing.expect(!is_invisible(cp));
    for ([_]u21{ ' ', '\t', '\n', 0xa0, 0x3000, 0x2029 }) |cp| try std.testing.expect(is_space(cp));
    for ([_]u21{ 'a', 0x200b, '-' }) |cp| try std.testing.expect(!is_space(cp));
    try std.testing.expectEqual(@as(u21, 'é'), lowercase('É'));
    try std.testing.expectEqual(@as(u21, 'Ç'), uppercase('ç'));
    try std.testing.expectEqual(@as(u21, 'ß'), uppercase('ß'));
}

test "a dictionary's key, a word folded once, folds to itself again in every script" {
    var cp: u21 = 0;
    while (cp <= code_point_max) : (cp += 1) {
        const surrogate = cp >= 0xd800 and cp <= 0xdfff;
        if (surrogate) continue;
        const folded = fold(cp);
        for (folded.slice()) |letter| {
            const again = fold(letter);
            try std.testing.expectEqualSlices(u21, &.{letter}, again.slice());
        }
    }
}

test "names compare ignoring case in any script, accents kept" {
    try std.testing.expect(eql_ignoring_case("Les \u{e2}mes", "les \u{c2}MES"));
    try std.testing.expect(!eql_ignoring_case("Les \u{e2}mes", "Les ames"));
    try std.testing.expect(eql_ignoring_case("Σο", "σο"));
    try std.testing.expect(less_ignoring_case("apple", "Banana"));
    try std.testing.expect(less_ignoring_case("The", "the end"));
    try std.testing.expect(!less_ignoring_case("b", "B"));
}

test "the spaces are exactly those Python's str.split() splits on" {
    const python_spaces = [_]u21{
        0x09,   0x0A,   0x0B,   0x0C,   0x0D,   0x1C,   0x1D,   0x1E,   0x1F,   0x20,
        0x85,   0xA0,   0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006,
        0x2007, 0x2008, 0x2009, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
    };
    var count: u32 = 0;
    var cp: u21 = 0;
    while (cp <= code_point_max) : (cp += 1) {
        if (!is_space(cp)) continue;
        count += 1;
        try std.testing.expect(std.mem.indexOfScalar(u21, &python_spaces, cp) != null);
    }
    try std.testing.expectEqual(@as(u32, python_spaces.len), count);
}

test "ASCII is answered as Unicode's tables answer it" {
    var cp: u21 = 0;
    while (cp < ascii_end) : (cp += 1) {
        const category = uucode.get(.general_category, cp);
        const letter = one_of(Category, category, &letters);
        const number = one_of(Category, category, &numbers);
        try std.testing.expectEqual(letter, is_letter(cp));
        try std.testing.expectEqual(letter or number, is_letter_or_number(cp));
        try std.testing.expectEqual(one_of(Category, category, &combining), is_combining(cp));
        try std.testing.expectEqual(uucode.get(.simple_lowercase_mapping, cp), lowercase(cp));
        try std.testing.expectEqual(uucode.get(.simple_uppercase_mapping, cp), uppercase(cp));
        const folded = uucode.get(.case_folding_simple, base(uucode.get(.case_folding_simple, cp)));
        const ours = fold(cp);
        try std.testing.expectEqualSlices(u21, &.{folded}, ours.slice());
    }
}

test "Chinese and Japanese characters are words by themselves, and other scripts' aren't" {
    try std.testing.expect(is_word_by_itself('猫'));
    try std.testing.expect(is_word_by_itself('は'));
    try std.testing.expect(is_word_by_itself('ネ'));
    try std.testing.expect(!is_word_by_itself('a'));
    try std.testing.expect(!is_word_by_itself('é'));
    try std.testing.expect(!is_word_by_itself('한'));
    try std.testing.expect(!is_word_by_itself('ก'));
}

test "an opening bracket after a sentence goes with the word it opens" {
    var state: WordState = .space;
    var started: [4]bool = undefined;
    for ([_]u21{ '猫', '。', '「', 'a' }, &started) |cp, *starts| {
        const step = word_step(state, cp);
        starts.* = step.starts;
        state = step.after;
    }
    try std.testing.expectEqual([_]bool{ true, false, false, true }, started);
}

test "places in text are moved to a character's start, back or on" {
    const text = "aç€b";
    try std.testing.expectEqual(@as(u32, 1), start_at_or_before(text, 2));
    try std.testing.expectEqual(@as(u32, 3), start_at_or_before(text, 5));
    try std.testing.expectEqual(@as(u32, 6), start_at_or_before(text, 6));
    try std.testing.expectEqual(@as(u32, 7), start_at_or_before(text, 7));
    try std.testing.expectEqual(@as(u32, 3), start_at_or_after(text, 2));
    try std.testing.expectEqual(@as(u32, 6), start_at_or_after(text, 4));
    try std.testing.expectEqual(@as(u32, 0), start_at_or_after(text, 0));
}

test "a run of stray bytes longer than any character is never walked out of" {
    const broken = "\x80\x80\x80\x80\x80";
    try std.testing.expect(start_at_or_before(broken, 4) <= 4);
    try std.testing.expect(start_at_or_after(broken, 0) <= broken.len);
}

test "a code point is encoded, and a byte no character starts reads as the replacement" {
    const surrogate = 0xd800;
    var out: [4]u8 = undefined;
    try std.testing.expectEqualStrings("\u{20ac}", encode(0x20ac, &out).?);
    try std.testing.expect(encode(surrogate, &out) == null);
    const not_utf8 = character_or_replacement("\xa0", 0);
    try std.testing.expectEqual(Character{ .cp = replacement, .len = 1 }, not_utf8);
    const no_break_space = character_or_replacement("\u{a0}", 0);
    try std.testing.expectEqual(Character{ .cp = 0xa0, .len = 2 }, no_break_space);
}

test "a walk over characters reads every byte, one that isn't text as the replacement" {
    var it = Characters{ .text = "a\xffb\u{e9}" };
    try std.testing.expectEqual(@as(u21, 'a'), it.next().?.cp);
    try std.testing.expectEqual(@as(u21, replacement), it.next().?.cp);
    try std.testing.expectEqual(@as(u21, 'b'), it.next().?.cp);
    try std.testing.expectEqual(Character{ .cp = 0xe9, .len = 2 }, it.next().?);
    try std.testing.expect(it.next() == null);
}

test "a byte that isn't text is never taken for a letter, when sorting or matching" {
    try std.testing.expect(!eql_ignoring_case("\xc3", "ã"));
    try std.testing.expect(!eql_ignoring_case("\xc3", "\xc4"));
    try std.testing.expect(eql_ignoring_case("\xc3", "\xc3"));
    try std.testing.expect(less_ignoring_case("zebra", "\xc3"));
}
