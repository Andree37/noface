//! The layout of a page of paragraphs, and its drawing in 8-bit gray.
const std = @import("std");
const assert = std.debug.assert;
const Font = @import("../gfx/font.zig").Font;
const Page = @import("../gfx/page.zig").Page;
const rows = @import("../gfx/rows.zig");
const book_model = @import("../model/book.zig");
const table_model = @import("../model/table.zig");
const in_span = @import("../base/geometry.zig").in_span;
const Paragraph = book_model.Paragraph;
const Table = table_model.Table;
const Row = table_model.Row;
const Pos = book_model.Pos;
const hyphen = @import("hyphen.zig");
const columns = @import("columns.zig");
const unicode = @import("../text/unicode.zig");
const line_break = @import("../text/line_break.zig");
const list_marker = @import("../text/list_marker.zig");

/// Where a note reference landed on a page.
pub const Hit = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    target: u32,

    /// How far a point is from the hit, in pixels, across or up and down, whichever is
    /// farther: 0 on it.
    fn away(hit: Hit, x: i32, y: i32) i32 {
        assert(hit.w > 0);
        assert(hit.h > 0);
        return @max(outside(x, hit.x, hit.w), outside(y, hit.y, hit.h));
    }

    /// How far `at` is outside the `length` pixels from `start`: 0 inside them.
    fn outside(at: i32, start: i32, length: i32) i32 {
        assert(length > 0);
        const last = start + length - 1;
        if (at < start) return start - at;
        if (at > last) return at - last;
        return 0;
    }
};

/// The black line under a highlight's words: its thickness, and how far up from the foot of
/// its line's height it sits, under the descenders. Black alone changes without a blink.
pub const Underline = struct {
    thick_px: u32,
    above_foot_px: u32,

    /// The line under a word whose box is its letters' own, not its line's (a PDF's, or one
    /// in a picture): inside the box's foot, so it stays on the page.
    pub fn draw_in(underline: Underline, page: Page, word: *const book_model.Word) void {
        assert(word.w > 0);
        assert(word.h > 0);
        const width: u32 = @intCast(word.w);
        const height: u32 = @intCast(word.h);
        const thick = @min(height, underline.thick_px);
        const top = @as(u32, @intCast(word.y)) + height - thick;
        page.fill_rect(@intCast(word.x), top, width, thick, 0x00);
    }
};

/// The most words on one line.
const max_words = 96;

comptime {
    assert(max_words > 1);
}

/// Whether one of `marks` covers any of bytes `start` to `end` of paragraph `para`.
pub fn any_marked(marks: []const book_model.Mark, para: u32, start: u32, end: u32) bool {
    assert(start <= end);
    for (marks) |m| {
        if (m.para == para and start < m.end and end > m.start) return true;
    }
    return false;
}

/// Raised text (`book_model.Level`) stands a line's third above the text's baseline, as a
/// printed superscript does.
const raise_parts = 3;
/// Lowered text sinks an eighth of a line: its digits, a step smaller, then reach no lower
/// than the text's own descenders.
const lower_parts = 8;
/// Lists take at most a third of the line for how far in they're set, and their markers as
/// much again.
const list_inset_parts = 3;
/// The book's own margins take at most a seventh of the line from each side.
const block_inset_parts = 7;
comptime {
    const list_takes = 2 * block_inset_parts;
    const margins_take = 2 * list_inset_parts;
    const line = list_inset_parts * block_inset_parts;
    assert(list_takes + margins_take < line);
}
const cased_bytes_max = 64;
/// Half a line is left below a picture, before the text goes on.
const picture_gap_parts = 2;

/// The most a page records of each: note marks to tap, words to select and look up (more
/// than the smallest text sets on one), and pictures to open. The rest is drawn all the same.
const hit_marks_max = 32;
const hit_words_max = 1024;
const hit_pictures_max = 16;

pub const Hits = struct {
    items: [hit_marks_max]Hit = undefined,
    len: u32 = 0,
    words: [hit_words_max]book_model.Word = undefined,
    word_count: u32 = 0,
    /// Where each picture sits, its paragraph its target.
    pictures: [hit_pictures_max]Hit = undefined,
    picture_count: u32 = 0,

    pub fn clear(hits: *Hits) void {
        assert(hits.len <= hits.items.len);
        assert(hits.word_count <= hits.words.len);
        assert(hits.picture_count <= hits.pictures.len);
        hits.len = 0;
        hits.word_count = 0;
        hits.picture_count = 0;
    }

    fn add_picture(hits: *Hits, hit: Hit) void {
        assert(hits.picture_count <= hits.pictures.len);
        assert(hit.w > 0);
        assert(hit.h > 0);
        if (hits.picture_count == hits.pictures.len) return;
        hits.pictures[hits.picture_count] = hit;
        hits.picture_count += 1;
    }

    /// The paragraph of the picture at a point, if there's one there.
    pub fn picture_at(hits: *const Hits, x: i32, y: i32) ?u32 {
        assert(hits.picture_count <= hits.pictures.len);
        for (hits.pictures[0..hits.picture_count]) |hit| {
            const across = in_span(x, hit.x, hit.w);
            if (across and in_span(y, hit.y, hit.h)) return hit.target;
        }
        return null;
    }

    pub fn add_word(hits: *Hits, word: book_model.Word) void {
        assert(hits.word_count <= hits.words.len);
        assert(word.start <= word.end);
        if (hits.word_count == hits.words.len) return;
        hits.words[hits.word_count] = word;
        hits.word_count += 1;
    }

    fn add(hits: *Hits, hit: Hit) void {
        assert(hits.len <= hits.items.len);
        assert(hit.w > 0);
        if (hits.len == hits.items.len) return;
        hits.items[hits.len] = hit;
        hits.len += 1;
    }

    /// The reference at a tap, or the nearest within `reach` pixels round it, for how small
    /// they are: the first of two as near.
    pub fn find(hits: *const Hits, x: i32, y: i32, reach: i32) ?u32 {
        assert(hits.len <= hits.items.len);
        assert(reach >= 0);
        var nearest: ?u32 = null;
        var nearest_away: i32 = reach;
        for (hits.items[0..hits.len]) |hit| {
            const away = hit.away(x, y);
            const nearer = if (nearest == null) away <= reach else away < nearest_away;
            if (!nearer) continue;
            nearest = hit.target;
            nearest_away = away;
        }
        return nearest;
    }
};

/// A mark of a page's, a row of pixels past its last at `test_hit_end`.
const test_hit: Hit = .{ .x = 100, .y = 200, .w = 20, .h = 40, .target = 1 };
const test_hit_end = test_hit.y + test_hit.h;

test "a tap between two references opens the one it's on, or nearer, or else the first" {
    var hits = Hits{};
    const reach = 10;
    var next_line = test_hit;
    next_line.y = test_hit_end + 5;
    next_line.target = 2;
    hits.add(test_hit);
    hits.add(next_line);
    const taps = [_]struct { y: i32, target: u32 }{
        .{ .y = test_hit_end - 1, .target = 1 },
        .{ .y = test_hit_end + 1, .target = 1 },
        .{ .y = test_hit_end + 2, .target = 1 },
        .{ .y = next_line.y - 1, .target = 2 },
        .{ .y = next_line.y, .target = 2 },
        .{ .y = next_line.y + 9, .target = 2 },
    };
    for (taps) |tap| {
        try std.testing.expectEqual(tap.target, hits.find(test_hit.x + 10, tap.y, reach).?);
    }
}

test "a tap finds a reference as far as the reach round it, and no farther" {
    var hits = Hits{};
    hits.add(test_hit);
    const reach = 10;
    const x = test_hit.x;
    const y = test_hit.y;
    try std.testing.expectEqual(test_hit.target, hits.find(x - reach, y - reach, reach).?);
    try std.testing.expect(hits.find(x - reach - 1, y, reach) == null);
    try std.testing.expect(hits.find(x + 200, y, reach) == null);
}

/// Where layout gets the font for a weight, slant and size.
pub const Faces = struct {
    ctx: *anyopaque,
    pick: *const fn (ctx: *anyopaque, bold: bool, italic: bool, size: u8) anyerror!*Font,
};

/// Draws a picture into a page. Decoding lives outside layout, which only needs sizes.
pub const Images = struct {
    ctx: *anyopaque,
    draw: *const fn (
        ctx: *anyopaque,
        page: Page,
        image: book_model.Image,
        x: u32,
        y: u32,
        width: u32,
        height: u32,
    ) void,
};

pub const Layout = struct {
    /// Without them, every word uses the base font.
    faces: ?Faces = null,
    images: ?Images = null,
    margin_x: i32,
    margin_top: i32,
    margin_bottom: i32,
    indent: f32,
    underline: Underline,
    marks: []const book_model.Mark = &.{},
    /// The book's.
    tables: []const table_model.Table = &.{},
    justify: bool = true,
    /// The first half of each word's letters in bold, to lead the eye.
    bold_starts: bool = false,
    /// The book's language's, when known.
    hyphenator: ?*const hyphen.Hyphenator = null,
    /// Where a page ends at the latest: a page made to break where another is known to start.
    stop: ?book_model.Pos = null,
};

/// Whether `para`, `byte` has reached the stop position.
fn at_stop(layout: *const Layout, para: u32, byte: u32) bool {
    const stop = layout.stop orelse return false;
    const here = book_model.Pos{ .para = para, .byte = byte };
    return !here.is_before(stop);
}

const Link = book_model.Link;

/// Whether `link` refers to a note, and has something to tap, which a book's may not.
fn is_reference(link: Link, paras: []const Paragraph) bool {
    if (link.start >= link.end) return false;
    assert(link.target < paras.len);
    return paras[link.target].note_start;
}

fn face(layout: *const Layout, base: *Font, bold: bool, italic: bool, size: u8) !*Font {
    assert(size < book_model.size_scales.len);
    const faces = layout.faces orelse return base;
    return faces.pick(faces.ctx, bold, italic, size);
}

/// How many bytes of `word` are set bold with bold word starts: anything before its first
/// letter, then half its letters and digits (one for words of up to three), rounded up.
fn bold_start(word: []const u8) u32 {
    var letters: u32 = 0;
    var at: u32 = 0;
    while (at < word.len) {
        const character = unicode.character_at(word, at) orelse return 0;
        if (unicode.is_letter_or_number(character.cp)) letters += 1;
        at += character.len;
    }
    if (letters == 0) return 0;
    const want = if (letters <= 3) 1 else (letters + 1) / 2;
    assert(want > 0);
    assert(want <= letters);
    var seen: u32 = 0;
    var end: u32 = 0;
    while (seen < want) {
        const character = unicode.character_at(word, end).?;
        if (unicode.is_letter_or_number(character.cp)) seen += 1;
        end += character.len;
    }
    assert(seen == want);
    return past_accents(word, end);
}

/// Past the accents written apart from byte `from` of `word` on (e and a combining acute for
/// é), which go with the letter before them.
fn past_accents(word: []const u8, from: u32) u32 {
    var end = from;
    while (end < word.len) {
        const character = unicode.character_at(word, end).?;
        if (!unicode.is_combining(character.cp)) break;
        end += character.len;
    }
    assert(end <= word.len);
    return end;
}

/// Text of a paragraph being set as one, all of it or a part that stands apart, and what its
/// words are set by.
const Source = struct {
    layout: *const Layout,
    /// The base font, which sets every word when the layout has no faces.
    font: *Font,
    paras: []const Paragraph,
    para_index: u32,
    /// Where the text starts in its paragraph, and ends: no word goes on past either.
    from: u32,
    to: u32,

    /// All of paragraph `para_index`.
    fn whole(
        layout: *const Layout,
        font: *Font,
        paras: []const Paragraph,
        para_index: u32,
    ) Source {
        assert(para_index < paras.len);
        return .{
            .layout = layout,
            .font = font,
            .paras = paras,
            .para_index = para_index,
            .from = 0,
            .to = @intCast(paras[para_index].text.len),
        };
    }

    /// The text being set.
    fn text(s: *const Source) []const u8 {
        assert(s.from <= s.to);
        return s.paragraph().text[s.from..s.to];
    }

    /// Its paragraph, of text: a picture isn't set in words.
    fn paragraph(s: *const Source) *const Paragraph {
        const para = &s.paras[s.para_index];
        assert(para.image == null);
        return para;
    }

    /// The font of the text at byte `at`, as if it stood on its line and had no bold start:
    /// what a hyphen after it is set in.
    fn text_font(s: *const Source, at: u32) !*Font {
        const para = s.paragraph();
        assert(at < para.text.len);
        var bold = para.look.bold;
        var italic = para.look.italic;
        for (para.runs) |run| {
            if (at < run.start or at >= run.end) continue;
            bold = run.bold orelse bold;
            italic = run.italic orelse italic;
        }
        return face(s.layout, s.font, bold, italic, para.look.size);
    }

    /// The book's lines along the character at byte `at`.
    fn lines_at(s: *const Source, at: u32) book_model.Lines {
        const para = s.paragraph();
        assert(at < para.text.len);
        const begun = std.sort.partitionPoint(book_model.Run, para.runs, at, starts_by);
        if (begun == 0) return para.look.lines;
        const run = para.runs[begun - 1];
        return if (at < run.end) run.lines orelse para.look.lines else para.look.lines;
    }

    fn starts_by(at: u32, run: book_model.Run) bool {
        return run.start <= at;
    }

    /// Where the bold start of the word round byte `at` ends, counted from the whole word
    /// between its spaces, however it's broken: 0 when bold word starts are off.
    fn bold_end(s: *const Source, at: u32) u32 {
        if (!s.layout.bold_starts) return 0;
        const own = s.text();
        const middle = at - s.from;
        assert(middle < own.len);
        var begin = middle;
        while (begin > 0 and own[begin - 1] != ' ' and own[begin - 1] != '\n') begin -= 1;
        const end = whole_word_end(own, middle);
        const bold_bytes = bold_start(own[begin..end]);
        assert(begin + bold_bytes <= end);
        return s.from + begin + bold_bytes;
    }
};

/// Part of a word set in one way: its text, a slice of the paragraph's or of what's good
/// until the next piece, and the font and level it's in.
const Piece = struct {
    text: []const u8,
    /// The paragraph's own bytes it stands for: none for what its markup shows there
    /// (`book_model.Insert`).
    bytes: u32,
    font: *Font,
    level: book_model.Level,
    lines: book_model.Lines,
    /// The note it refers to, if it's a note's mark.
    target: ?u32,

    /// How far below the line's baseline its own is: up, for a raised one, is less.
    fn drop(piece: *const Piece, line_height: i32) i32 {
        assert(line_height > 0);
        return switch (piece.level) {
            .base => 0,
            .raised => -@divTrunc(line_height, raise_parts),
            .lowered => @divTrunc(line_height, lower_parts),
        };
    }
};

/// The pieces of the word at bytes `at` to `end` of its paragraph's text, in order: the
/// one way a word is cut up, so it's measured, broken and drawn alike.
const Pieces = struct {
    source: *const Source,
    /// Where the next piece of text starts.
    at: u32,
    end: u32,
    bold_end: u32,
    /// The next of the paragraph's inserts.
    insert: u32,
    /// The first of its runs not passed yet.
    run: u32 = 0,
    /// The first of its links not passed yet.
    link: u32 = 0,
    /// The last piece's text, if it's shown in other letters than its own.
    cased: [cased_bytes_max]u8 = undefined,

    fn init(source: *const Source, start: u32, end: u32) Pieces {
        const para = source.paragraph();
        assert(start < end);
        assert(end <= para.text.len);
        const first = std.sort.partitionPoint(book_model.Insert, para.inserts, start, is_earlier);
        return .{
            .source = source,
            .at = start,
            .end = end,
            .bold_end = source.bold_end(start),
            .insert = @intCast(first),
        };
    }

    /// Whether `insert` is shown before a word starting at `start`: with the word before.
    fn is_earlier(start: u32, insert: book_model.Insert) bool {
        return switch (insert.side) {
            .before => insert.at < start,
            .after => insert.at <= start,
        };
    }

    fn next(p: *Pieces) !?Piece {
        assert(p.at <= p.end);
        const inserts = p.source.paragraph().inserts;
        if (p.insert < inserts.len) {
            const insert = inserts[p.insert];
            assert(insert.at >= p.at);
            const here = insert.at == p.at and (p.at < p.end or insert.side == .after);
            if (here) {
                p.insert += 1;
                const beside = if (insert.side == .before) p.at else p.at - 1;
                var piece = try p.styled(beside);
                piece.text = insert.text;
                piece.bytes = 0;
                return piece;
            }
        }
        if (p.at == p.end) return null;
        const piece = try p.styled(p.at);
        assert(piece.bytes > 0);
        p.at += piece.bytes;
        return piece;
    }

    /// The text from byte `at` that's set as its first character is, to the next insert or
    /// the word's end at most. Each call's is no earlier than the last's.
    fn styled(p: *Pieces, at: u32) !Piece {
        const source = p.source;
        const para = source.paragraph();
        assert(at < p.end);
        var end = p.end;
        if (p.insert < para.inserts.len) {
            const until = para.inserts[p.insert].at;
            if (until > at) end = @min(end, until);
        }
        var bold = para.look.bold;
        var italic = para.look.italic;
        var small_caps = para.look.small_caps;
        var case = para.look.case;
        var lines = para.look.lines;
        var level: book_model.Level = .base;
        while (p.run < para.runs.len and para.runs[p.run].end <= at) p.run += 1;
        for (para.runs[p.run..]) |run| {
            if (at < run.start) {
                end = @min(end, run.start);
                break;
            }
            if (at >= run.end) continue;
            end = @min(end, run.end);
            bold = run.bold orelse bold;
            italic = run.italic orelse italic;
            small_caps = run.small_caps orelse small_caps;
            case = run.case orelse case;
            lines = run.lines orelse lines;
            if (run.level != .base) level = run.level;
        }
        if (at < p.bold_end) {
            end = @min(end, p.bold_end);
            bold = true;
        }
        var target: ?u32 = null;
        while (p.link < para.links.len and para.links[p.link].end <= at) p.link += 1;
        for (para.links[p.link..]) |link| {
            if (at < link.start) {
                end = @min(end, link.start);
                break;
            }
            if (!is_reference(link, source.paras) or at >= link.end) continue;
            end = @min(end, link.end);
            target = link.target;
            level = .raised;
        }
        assert(end > at);
        const cased: Cased = if (small_caps or case != .own)
            p.in_case(at, end, case, small_caps)
        else
            .{ .text = para.text[at..end], .bytes = end - at, .small = false };
        const smaller = level != .base or cased.small;
        const size = if (smaller) para.look.size -| 1 else para.look.size;
        return .{
            .text = cased.text,
            .bytes = cased.bytes,
            .font = try face(source.layout, source.font, bold, italic, size),
            .level = level,
            .lines = lines,
            .target = target,
        };
    }

    /// Text as it's shown, `small` for small capitals, and the paragraph's bytes it is.
    const Cased = struct { text: []const u8, bytes: u32, small: bool };

    /// The text from byte `at`, to `end` at most, in `case` (CSS 2.1, 16.5). In small capitals
    /// (CSS Fonts 3, 6.6), its small letters, or those that aren't, whichever it starts with.
    fn in_case(p: *Pieces, at: u32, end: u32, case: book_model.Case, small_caps: bool) Cased {
        assert(at < end);
        const from = p.source.from;
        const whole = p.source.text();
        const text = whole[at - from .. end - from];
        var it: unicode.Characters = .{ .text = text };
        var small: ?bool = null;
        var bytes: u32 = 0;
        var used: u32 = 0;
        var in_word = goes_on_word(whole, at - from);
        while (it.next()) |character| {
            const own = switch (case) {
                .own => character.cp,
                .upper => unicode.uppercase(character.cp),
                .lower => unicode.lowercase(character.cp),
                .title => if (in_word) character.cp else unicode.uppercase(character.cp),
            };
            const shown = if (small_caps) unicode.uppercase(own) else own;
            const is_small = shown != own;
            if (small == null) small = is_small;
            if (is_small != small.? and !unicode.is_combining(character.cp)) break;
            var buffer: [4]u8 = undefined;
            const encoded = unicode.encode(shown, &buffer).?;
            const length: u32 = @intCast(encoded.len);
            if (used + length > p.cased.len) break;
            @memcpy(p.cased[used..][0..length], encoded);
            used += length;
            bytes = it.at;
            if (!is_inside_word(character.cp)) in_word = unicode.is_letter_or_number(character.cp);
        }
        assert(bytes > 0);
        return .{ .text = p.cased[0..used], .bytes = bytes, .small = small.? };
    }
};

/// Whether the character at byte `at` of `text` goes on a word: the last before it that isn't
/// one found inside words is a letter or a number.
fn goes_on_word(text: []const u8, at: u32) bool {
    assert(at <= text.len);
    var before = at;
    while (before > 0) {
        before = unicode.start_at_or_before(text, before - 1);
        const cp = unicode.character_or_replacement(text, before).cp;
        if (!is_inside_word(cp)) return unicode.is_letter_or_number(cp);
    }
    return false;
}

/// Whether `cp` neither starts nor ends a word it's in: an accent, an apostrophe, a soft hyphen.
fn is_inside_word(cp: u21) bool {
    return unicode.is_combining(cp) or unicode.is_invisible(cp) or cp == '\'' or cp == '\u{2019}';
}

/// The width of the word at bytes `start` to `end`, all its pieces side by side.
fn word_width(source: *const Source, start: u32, end: u32) !f32 {
    var pieces: Pieces = .init(source, start, end);
    var width: f32 = 0;
    while (try pieces.next()) |piece| width += try piece.font.measure(piece.text);
    assert(width >= 0);
    return width;
}

/// Where the word at bytes `start` to `end` is cut to fit in `avail`: after as many of
/// its characters as do, and one at least.
fn word_cut(source: *const Source, start: u32, end: u32, avail: f32) !u32 {
    assert(avail > 0);
    var pieces: Pieces = .init(source, start, end);
    var at = start;
    var used: f32 = 0;
    while (try pieces.next()) |piece| {
        const width = try piece.font.measure(piece.text);
        if (used + width > avail and piece.bytes > 0) {
            const fitting = try piece.font.fit(piece.text, @max(avail - used, 0));
            const part = try piece.font.measure(piece.text[0..fitting]);
            const own = source.paragraph().text[at..][0..piece.bytes];
            if (at == start or used + part <= avail) at += own_bytes(own, piece.text[0..fitting]);
            break;
        }
        used += width;
        at += piece.bytes;
    }
    assert(at > start);
    assert(at <= end);
    return at;
}

/// How many bytes of `own` the text `shown` of it is: as many characters.
fn own_bytes(own: []const u8, shown: []const u8) u32 {
    var shown_characters: unicode.Characters = .{ .text = shown };
    var characters: unicode.Characters = .{ .text = own };
    while (shown_characters.next() != null) {
        assert(characters.at < own.len);
        _ = characters.next();
    }
    assert(characters.at <= own.len);
    return characters.at;
}

/// Draws the word at bytes `start` to `end` from `x`, on the line `place` gives: each
/// of its notes' marks tappable.
fn draw_word(
    page: Page,
    source: *const Source,
    start: u32,
    end: u32,
    x: f32,
    place: *const LinePlace,
) !void {
    const line_height = place.paragraph_font.line_height;
    assert(line_height > 0);
    assert(x >= 0);
    var pieces: Pieces = .init(source, start, end);
    var pen = x;
    while (try pieces.next()) |piece| {
        try piece.font.draw(page, pen, place.baseline + piece.drop(line_height), piece.text);
        const width = try piece.font.measure(piece.text);
        draw_lines_along(page, piece.lines, place, piece.drop(line_height), pen, width);
        if (piece.target) |target| {
            if (place.hits) |hits| hits.add(.{
                .x = @intFromFloat(pen),
                .y = place.baseline - place.paragraph_font.ascent,
                .w = @intFromFloat(@max(width, 1)),
                .h = line_height,
                .target = target,
            });
        }
        pen += width;
    }
    assert(pen >= x);
}

/// How thick the book's lines along text are, in parts of an em, and how far under its
/// baseline or over it they're drawn.
const text_line_parts = 18;
const under_parts = 10;
const through_parts = 4;

fn line_thickness(font: *const Font) u32 {
    const thick: u32 = @intFromFloat(font.em() / text_line_parts);
    return @max(1, thick);
}

/// Draws the book's `lines` along `width` of a line's text, from `x`, as its paragraph's font
/// has them (CSS 2.1, 16.3.1): the one through it moved by the text's own `drop`.
fn draw_lines_along(
    page: Page,
    lines: book_model.Lines,
    place: *const LinePlace,
    drop: i32,
    x: f32,
    width: f32,
) void {
    assert(x >= 0);
    assert(width >= 0);
    const em = place.paragraph_font.em();
    const thick = line_thickness(place.paragraph_font);
    const left: u32 = @intFromFloat(x);
    const length = @as(u32, @intFromFloat(x + width)) - left;
    const baseline: f32 = @floatFromInt(place.baseline);
    const under: u32 = @intFromFloat(baseline + em / under_parts);
    const through_y = baseline + @as(f32, @floatFromInt(drop)) - em / through_parts;
    const through: u32 = @intFromFloat(@max(through_y, 0));
    if (lines.under) page.fill_rect(left, under, length, thick, 0x00);
    if (lines.through) page.fill_rect(left, through, length, thick, 0x00);
}

/// A picture's size on the page, in pixels.
const PictureSize = struct { width: i32, height: i32 };

/// A picture's size on the page: as large as fits in the whole pixels of `width_max` by
/// `height_max`, and at most `picture_scale_max` times its own.
fn image_size(picture: book_model.Image, width_max: f32, height_max: f32) PictureSize {
    assert(width_max > 0);
    assert(height_max > 0);
    assert(picture.width > 0);
    assert(picture.height > 0);
    const own: rows.Size = .{ .width = picture.width, .height = picture.height };
    const box: rows.Size = .{
        .width = @intCast(@min(whole_px(width_max), @as(u64, own.width) * picture_scale_max)),
        .height = @intCast(@min(whole_px(height_max), @as(u64, own.height) * picture_scale_max)),
    };
    const fit = rows.fitted(own, box);
    assert(fit.width <= @as(u64, own.width) * picture_scale_max);
    assert(fit.height <= @as(u64, own.height) * picture_scale_max);
    return .{ .width = @intCast(fit.width), .height = @intCast(fit.height) };
}

/// The most times its own size a picture is drawn at, so small ornaments aren't blocks.
const picture_scale_max = 2;

/// The whole pixels in `length`, one at least.
fn whole_px(length: f32) u32 {
    assert(length > 0);
    return @max(1, @as(u32, @intFromFloat(length)));
}

fn space_lines(tenths: u8, base: *Font) i32 {
    assert(base.line_height > 0);
    const lines = @divTrunc(@as(i32, tenths) * base.line_height, 10);
    assert(lines >= 0);
    return lines;
}

/// The share of the line a rule between paragraphs is wide.
const rule_parts = 3;

/// What's above a paragraph or a picture: the book's space, none above a page's first ink,
/// or a line for its rule.
const Above = struct {
    height: i32,
    rule: bool,

    const none: Above = .{ .height = 0, .rule = false };

    fn of(look: *const book_model.Look, font: *Font, below_ink: bool) Above {
        const space = if (below_ink) space_lines(look.space_before, font) else 0;
        const rule_space = if (look.rule_before) font.line_height else 0;
        return .{ .height = @max(space, rule_space), .rule = look.rule_before };
    }

    /// Draws the rule, across the middle of the space that ends at `bottom`.
    fn draw(
        above: *const Above,
        page: Page,
        layout: *const Layout,
        column: *const Column,
        bottom: i32,
    ) void {
        assert(above.rule);
        assert(above.height > 0);
        const rule_width: i32 = @intFromFloat(column.width / rule_parts);
        const left = column.centred(rule_width);
        const middle: u32 = @intCast(bottom - @divTrunc(above.height, 2));
        page.fill_rect(left, middle, @intCast(rule_width), layout.underline.thick_px, 0x00);
    }
};

/// Where lines are set across a page: between its margins, or in a table's column.
const Column = struct {
    left: f32,
    width: f32,
    /// How many lists it's inside itself: text in no more is set at its edge.
    list_depth: u32,

    fn of_page(geometry: Page, layout: *const Layout) Column {
        const width = @as(i32, @intCast(geometry.width)) - 2 * layout.margin_x;
        assert(width > 0);
        return .{
            .left = @floatFromInt(layout.margin_x),
            .width = @floatFromInt(width),
            .list_depth = 0,
        };
    }

    /// Where something `width` wide starts, centred in it.
    fn centred(column: *const Column, width: i32) u32 {
        assert(column.width > 0);
        assert(width > 0);
        const spare = @as(i32, @intFromFloat(column.width)) - width;
        return @intCast(@as(i32, @intFromFloat(column.left)) + @divTrunc(spare, 2));
    }
};

/// Lays out one page from `start`, drawing it into `target` when given (else only
/// measuring, to find where pages break), and returns where the next page starts.
pub fn layout_page(
    font: *Font,
    target: ?Page,
    geometry: Page,
    paras: []const Paragraph,
    start: book_model.Pos,
    layout: *const Layout,
    hits: ?*Hits,
) !book_model.Pos {
    assert(start.para < paras.len);
    if (target) |page| @memset(page.buf, 0xff);
    var sheet: Sheet = .of(font, target, geometry, paras, layout, hits);
    sheet.opened_by_book = start.byte == 0 and paras[start.para].page_start;
    const next = try sheet.set(start);
    assert(!next.is_before(start));
    return next;
}

/// Where the page that's to show `at` from its top starts: there, or where the row does it's in,
/// which is never split between pages.
pub fn page_start(
    font: *Font,
    geometry: Page,
    paras: []const Paragraph,
    at: Pos,
    layout: *const Layout,
) !Pos {
    assert(at.para <= paras.len);
    if (at.para == paras.len) return at;
    var sheet: Sheet = .of(font, null, geometry, paras, layout, null);
    const placed = try sheet.row_at(at.para) orelse return at;
    const start = placed.row.start();
    assert(!at.is_before(start));
    return start;
}

/// A page being set: what all of it is set by, and how far down it has got.
const Sheet = struct {
    font: *Font,
    target: ?Page,
    paras: []const Paragraph,
    layout: *const Layout,
    hits: ?*Hits,
    column: Column,
    bottom: i32,
    /// Where the next paragraph starts.
    top: i32,
    /// It has something drawn on it.
    inked: bool = false,
    /// The book has a page start where it does.
    opened_by_book: bool = false,
    /// The table last come to, its columns' widths null when it has no room for them.
    fitted: ?struct { table: *const Table, widths: ?columns.Widths } = null,
    /// The paragraph up to which those of tables are set one under another.
    stacked_to: u32 = 0,

    fn of(
        font: *Font,
        target: ?Page,
        geometry: Page,
        paras: []const Paragraph,
        layout: *const Layout,
        hits: ?*Hits,
    ) Sheet {
        const bottom = @as(i32, @intCast(geometry.height)) - layout.margin_bottom;
        assert(bottom > layout.margin_top);
        return .{
            .font = font,
            .target = target,
            .paras = paras,
            .layout = layout,
            .hits = hits,
            .column = .of_page(geometry, layout),
            .bottom = bottom,
            .top = layout.margin_top,
        };
    }

    /// Sets what's from `start` until the page is full, or the stop or the end is reached, and
    /// returns where that is.
    fn set(sheet: *Sheet, start: book_model.Pos) !book_model.Pos {
        assert(!sheet.inked);
        assert(sheet.top == sheet.layout.margin_top);
        var pos = start;
        while (pos.para < sheet.paras.len) {
            if (at_stop(sheet.layout, pos.para, pos.byte)) return pos;
            if (try sheet.row_at(pos.para)) |placed| {
                if (try sheet.set_row(&placed, pos)) |next| return next;
                pos = placed.row.end();
            } else {
                if (try sheet.set_paragraph(pos)) |next| return next;
                pos = .{ .para = pos.para + 1, .byte = 0 };
            }
        }
        return pos;
    }

    /// Sets the paragraph at `pos`, from there on: where the next page starts, or null when
    /// there's room for more.
    fn set_paragraph(sheet: *Sheet, pos: book_model.Pos) !?book_model.Pos {
        assert(pos.para < sheet.paras.len);
        const para = &sheet.paras[pos.para];
        if (!para.flows()) return null;
        if (para.page_start and sheet.inked) return .{ .para = pos.para, .byte = 0 };
        if (para.image) |picture| return sheet.set_picture(pos.para, picture);
        const blank = book_model.is_blank(para.text);
        const opens_page = !sheet.inked and !sheet.opened_by_book;
        const carried_over = blank and opens_page and !para.look.rule_before;
        if (carried_over) return null;
        const source: Source = .whole(sheet.layout, sheet.font, sheet.paras, pos.para);
        const starts = pos.byte == 0;
        const until = if (sheet.stop_in(pos.para)) |byte| @min(byte, source.to) else source.to;
        var pen: Pen = .{ .top = sheet.top };
        const left_off = try set_lines(&.{
            .source = source,
            .look = para.look,
            .target = sheet.target,
            .byte = pos.byte,
            .until = until,
            .hits = sheet.hits,
            .column = sheet.column,
            .bottom = sheet.bottom,
            .above = if (starts) .of(&para.look, sheet.font, sheet.inked) else .none,
        }, &pen);
        sheet.top = pen.top;
        if (left_off) |byte| return .{ .para = pos.para, .byte = byte };
        if (!blank or para.look.rule_before) sheet.inked = true;
        return null;
    }

    /// The byte of paragraph `para` the page stops at, if it stops in it.
    fn stop_in(sheet: *const Sheet, para: u32) ?u32 {
        const stop = sheet.layout.stop orelse return null;
        assert(stop.para >= para);
        return if (stop.para == para) stop.byte else null;
    }

    /// Where what looks as `look` starts when it's the first on a page.
    fn top_of_page(sheet: *const Sheet, look: *const book_model.Look) i32 {
        return sheet.layout.margin_top + Above.of(look, sheet.font, false).height;
    }

    /// Sets the picture that's paragraph `index`, on the next page where there's no room.
    fn set_picture(sheet: *Sheet, index: u32, picture: book_model.Image) ?book_model.Pos {
        const look = &sheet.paras[index].look;
        const font = sheet.font;
        const above: Above = .of(look, font, sheet.inked);
        const page_top = sheet.top_of_page(look);
        const room: f32 = @floatFromInt(sheet.bottom - page_top);
        const size = image_size(picture, sheet.column.width, room);
        const foot = sheet.top + above.height + size.height;
        const fits = foot <= sheet.bottom + font.ascent;
        if (sheet.inked and !fits) return .{ .para = index, .byte = 0 };
        sheet.top = if (fits) sheet.top + above.height else page_top;
        if (sheet.target) |page| {
            if (above.rule) above.draw(page, sheet.layout, &sheet.column, sheet.top);
            const left = sheet.column.centred(size.width);
            draw_picture(page, sheet.layout, picture, left, size, sheet.top, index, sheet.hits);
        }
        sheet.top += size.height + @divTrunc(font.line_height, picture_gap_parts);
        sheet.inked = true;
        assert(sheet.top > page_top);
        return null;
    }

    /// The row of a table paragraph `para` is in, when it's set in columns. One whose table has no
    /// room for them, or that no page has room for, is set as any paragraphs are.
    fn row_at(sheet: *Sheet, para: u32) !?PlacedRow {
        if (para < sheet.stacked_to) return null;
        const table = table_model.with(sheet.layout.tables, para) orelse return null;
        const row = table.row_with(para) orelse return null;
        const widths = try sheet.widths_of(table) orelse {
            sheet.stacked_to = table.to();
            return null;
        };
        const first = for (sheet.paras[row.from..row.to]) |*in_row| {
            if (in_row.flows()) break in_row;
        } else null;
        if (first) |shown| {
            var placed: PlacedRow = .{
                .table = table,
                .row = row,
                .first = shown,
                .widths = widths,
                .font = sheet.font,
                .column = try sheet.column_of(table),
                .size = undefined,
            };
            assert(shown.image == null);
            const top = sheet.top_of_page(&shown.look);
            if (try sheet.set_cells(&placed, row.start(), row.end(), top, null)) |foot| {
                placed.size = .{ .top = foot.top - top, .baseline = foot.baseline - top };
                return placed;
            }
        }
        sheet.stacked_to = row.to;
        assert(para < sheet.stacked_to);
        return null;
    }

    /// Where `table` is set across the page: as far in as the list it's in.
    fn column_of(sheet: *const Sheet, table: *const Table) !Column {
        const depth = sheet.paras[table.from()].list_depth;
        const inset = try list_inset(sheet.font, depth, sheet.column.width);
        assert(inset.text < sheet.column.width);
        return .{
            .left = sheet.column.left + inset.text,
            .width = sheet.column.width - inset.text,
            .list_depth = depth,
        };
    }

    /// How wide the columns of `table` are: null when its longest words have no room side by
    /// side.
    fn widths_of(sheet: *Sheet, table: *const Table) !?*const columns.Widths {
        const found = if (sheet.fitted) |*fitted| fitted.table == table else false;
        if (!found) sheet.fitted = .{ .table = table, .widths = try sheet.fitted_widths(table) };
        return if (sheet.fitted.?.widths) |*widths| widths else null;
    }

    fn fitted_widths(sheet: *const Sheet, table: *const Table) !?columns.Widths {
        // CSS 2.1, 17.5.2.2
        const column = try sheet.column_of(table);
        var least: columns.Widths = .{ .count = table.columns, .gap = @round(sheet.font.em()) };
        for (table.needs) |*need| {
            for (need.words) |*words| {
                const width = try sheet.width_of(words, &column, .word);
                least.widen(need.column, need.span, width);
            }
            if (least.total() > column.width) return null;
        }
        var wanted = least;
        for (table.needs) |*need| {
            for (need.lines) |*words| {
                const width = try sheet.width_of(words, &column, .line);
                wanted.widen(need.column, need.span, width);
            }
        }
        return least.shared(&wanted, column.width);
    }

    /// Sets the row at `pos`, from there on, never splitting it: where the next page starts, or
    /// null when there's room for more.
    fn set_row(sheet: *Sheet, placed: *const PlacedRow, pos: Pos) !?Pos {
        const row = placed.row;
        const look = &placed.first.look;
        assert(!pos.is_before(row.start()));
        assert(pos.is_before(row.end()));
        if (placed.first.page_start and sheet.inked) return row.start();
        const blank = for (sheet.paras[row.from..row.to]) |*para| {
            if (para.flows() and !book_model.is_blank(para.text)) break false;
        } else true;
        const opens_page = !sheet.inked and !sheet.opened_by_book;
        const carried_over = blank and opens_page and !look.rule_before;
        if (carried_over) return null;
        var above: Above = .of(look, sheet.font, sheet.inked);
        const opens_table = row.from == placed.table.from();
        if (sheet.inked and opens_table) above.height = @max(above.height, row_gap(sheet.font));
        const fits = sheet.top + above.height + placed.size.baseline <= sheet.bottom;
        if (!fits and sheet.inked) return row.start();
        const top = if (fits) sheet.top + above.height else sheet.top_of_page(look);
        const stop = sheet.layout.stop orelse row.end();
        const until = if (stop.is_before(row.end())) stop else row.end();
        const foot = top + placed.size.top + row_gap(sheet.font);
        sheet.top = if (placed.ends_header()) foot + row_gap(sheet.font) else foot;
        if (sheet.target) |page| {
            if (above.rule) above.draw(page, sheet.layout, &sheet.column, top);
            const drawn = try sheet.set_cells(placed, pos, until, top, page);
            assert(drawn != null);
            if (placed.ends_header()) placed.draw_rule(page, foot);
        }
        sheet.inked = sheet.inked or !blank;
        return if (until.is_before(row.end())) until else null;
    }

    /// Sets what `placed`'s cells have from `from` to `until`, each in its columns, from `top`
    /// down: how far the longest gets, or null for one that goes past the page.
    fn set_cells(
        sheet: *const Sheet,
        placed: *const PlacedRow,
        from: Pos,
        until: Pos,
        top: i32,
        target: ?Page,
    ) !?Pen {
        assert(from.is_before(until));
        var lowest: Pen = .{ .top = top };
        for (placed.row.cells, 0..) |*cell, index| {
            const end = placed.row.cell_end(@intCast(index));
            const part: CellPart = .{
                .cell = cell,
                .from = if (cell.from.is_before(from)) from else cell.from,
                .until = if (until.is_before(end)) until else end,
            };
            if (!part.from.is_before(part.until)) continue;
            var pen: Pen = .{ .top = top };
            if (!try sheet.set_cell(placed, &part, target, &pen)) return null;
            lowest.top = @max(lowest.top, pen.top);
            lowest.baseline = @max(lowest.baseline, pen.baseline);
        }
        return lowest;
    }

    /// Sets `part` of a cell, its paragraphs one under another, moving `pen` down: whether the
    /// page has room for it.
    fn set_cell(
        sheet: *const Sheet,
        placed: *const PlacedRow,
        part: *const CellPart,
        target: ?Page,
        pen: *Pen,
    ) !bool {
        assert(part.from.is_before(part.until));
        const column = placed.column_of(part.cell);
        const top = pen.top;
        const past = if (part.until.byte > 0) part.until.para + 1 else part.until.para;
        for (part.from.para..past) |index| {
            var source: Source = .whole(sheet.layout, sheet.font, sheet.paras, @intCast(index));
            if (index == part.from.para) source.from = part.from.byte;
            if (index == part.until.para) source.to = part.until.byte;
            const para = &sheet.paras[index];
            if (!para.flows() or source.from == source.to) continue;
            const under_another = pen.top > top;
            const left_off = try set_lines(&.{
                .source = source,
                .look = part.cell_look(&para.look),
                .target = target,
                .byte = source.from,
                .until = source.to,
                .hits = sheet.hits,
                .column = column,
                .bottom = sheet.bottom,
                .above = if (under_another) .of(&para.look, sheet.font, true) else .none,
            }, pen);
            if (left_off != null) return false;
        }
        assert(pen.top >= top);
        return true;
    }

    /// How wide `words` are set in `column`, with their list's inset: as one word, or as much of
    /// a line as there's room for.
    fn width_of(
        sheet: *const Sheet,
        words: *const table_model.Words,
        column: *const Column,
        as: enum { word, line },
    ) !f32 {
        const para = &sheet.paras[words.para];
        if (!para.flows()) return 0;
        var source: Source = .whole(sheet.layout, sheet.font, sheet.paras, words.para);
        source.from = words.from;
        source.to = words.to;
        const depth = para.list_depth -| column.list_depth;
        const inset = try list_inset(sheet.font, depth, column.width);
        const look = &para.look;
        return inset.text + switch (as) {
            .word => try word_width(&source, words.start, words.end),
            .line => line: {
                const font = try face(sheet.layout, sheet.font, look.bold, look.italic, look.size);
                const space = try font.measure(" ");
                const room = column.width;
                const line = try fill_line(&source, words.start, words.end, room, false, space);
                break :line line.width() + space * @as(f32, @floatFromInt(line.gaps()));
            },
        };
    }
};

/// How far down a page setting lines has got: where the next starts, and the last one's baseline.
const Pen = struct { top: i32, baseline: i32 = 0 };

/// A row of a table set in columns.
const PlacedRow = struct {
    table: *const Table,
    row: *const Row,
    /// The first of its paragraphs that's shown.
    first: *const Paragraph,
    widths: *const columns.Widths,
    font: *const Font,
    /// Where its table is across the page.
    column: Column,
    /// How far from its top its foot is, and its last baseline.
    size: Pen,

    fn column_of(placed: *const PlacedRow, cell: *const table_model.Cell) Column {
        const reach = placed.widths.reach(cell.column, cell.span);
        assert(reach.left + reach.width <= placed.column.width);
        return .{
            .left = placed.column.left + reach.left,
            .width = reach.width,
            .list_depth = placed.column.list_depth,
        };
    }

    /// Whether it's the last of its table's header, over other rows.
    fn ends_header(placed: *const PlacedRow) bool {
        const headers = placed.table.header_rows;
        if (headers == 0 or headers == placed.table.rows.len) return false;
        return placed.row == &placed.table.rows[headers - 1];
    }

    /// A line across the table at `top`.
    fn draw_rule(placed: *const PlacedRow, page: Page, top: i32) void {
        assert(placed.ends_header());
        assert(top > 0);
        const left: u32 = @intFromFloat(placed.column.left);
        const width: u32 = @intFromFloat(placed.widths.total());
        page.fill_rect(left, @intCast(top), width, line_thickness(placed.font), 0x00);
    }
};

/// Part of a cell's text.
const CellPart = struct {
    cell: *const table_model.Cell,
    from: Pos,
    until: Pos,

    /// How a paragraph of it that looks as `look` is set: from its column's edges, its lines
    /// centred or to the right where its book has them so, and from the left elsewhere.
    fn cell_look(part: *const CellPart, look: *const book_model.Look) book_model.Look {
        var own = look.*;
        own.left = 0;
        own.right = 0;
        own.first_line = 0;
        own.alignment = switch (part.cell.alignment) {
            .center, .right => |alignment| alignment,
            .auto, .left, .justify => .left,
        };
        return own;
    }
};

/// What's between two rows of a table, of an em: two cells' padding and the space between them,
/// four pixels of a browser's sixteen.
// HTML, 15.3.8
const row_gap_parts = 4;

fn row_gap(font: *const Font) i32 {
    const gap: i32 = @intFromFloat(@ceil(font.em() / row_gap_parts));
    assert(gap >= 0);
    return gap;
}

/// What setting the lines of one paragraph, or a part of it, needs to know.
const Lines = struct {
    source: Source,
    /// How they look: as their paragraph, or as where they're set has it.
    look: book_model.Look,
    target: ?Page,
    /// Where in the paragraph to start, and the byte no line is set from: the page's stop, or
    /// the source's end.
    byte: u32,
    until: u32,
    hits: ?*Hits,
    column: Column,
    bottom: i32,
    /// What's between them and what's over them.
    above: Above,
};

/// Sets `lines`, moving `pen` down past them: the byte the next page starts at, or null when all
/// of them fit.
fn set_lines(lines: *const Lines, pen: *Pen) !?u32 {
    const source = &lines.source;
    const layout = source.layout;
    const para = source.paragraph();
    const column = &lines.column;
    assert(para.flows());
    assert(lines.until <= source.to);
    const look = &lines.look;
    const font = source.font;
    const paragraph_font = try face(layout, font, look.bold, look.italic, look.size);
    const style = ParagraphStyle.of(look, para.list_depth, layout);
    const space = try paragraph_font.measure(" ");
    const text = para.text[0..source.to];
    const sides: Sides = .of(look, font, column.width);
    const inset = try list_inset(font, para.list_depth -| column.list_depth, column.width);
    const text_left = sides.left + inset.text;
    var marker = try PlacedMarker.of(para, lines.byte, paragraph_font, inset);
    var at = lines.byte;
    const readers = if (style.indented) layout.indent else 0;
    const indented = first_line_indent(look, font.em(), readers, column.width, text_left);
    var indent: f32 = if (marker) |m|
        m.text_start - inset.text
    else if (at == 0) indented else 0;
    var above = lines.above;
    pen.top += above.height;

    while (at < text.len) {
        while (at < text.len and (text[at] == ' ' or text[at] == '\n')) at += 1;
        if (at >= text.len) break;
        if (at >= lines.until) return at;
        const avail = column.width - text_left - sides.right - indent;
        const line = try fill_line_until(source, at, lines.until, avail, style.plain, space);
        const baseline = pen.top + paragraph_font.ascent;
        if (baseline > lines.bottom) return at;
        const gap = line_gap(&line, style.justify, avail, space);
        const used = line.width() + gap * @as(f32, @floatFromInt(line.gaps()));
        const left = column.left + text_left + indent + aligned_start(look.alignment, avail, used);
        if (lines.target) |page| {
            if (above.rule) above.draw(page, layout, column, pen.top);
            if (marker) |*m| {
                const x = @max(column.left + sides.left + m.start, 0);
                try paragraph_font.draw(page, x, baseline, m.text());
            }
            try draw_line(page, source, &line, &.{
                .left = left,
                .baseline = baseline,
                .gap = gap,
                .paragraph_font = paragraph_font,
                .hits = lines.hits,
            });
        }
        pen.* = .{ .top = pen.top + paragraph_font.line_height, .baseline = baseline };
        assert(line.next > at);
        at = line.next;
        const starts_another = line.ends_para and style.indented and look.first_line == null;
        indent = if (starts_another) layout.indent else 0;
        marker = null;
        above = .none;
    }
    pen.top += space_lines(look.space_after, font);
    return null;
}

/// How far in from the text's edges the book sets a paragraph, a letter or verse say, in
/// pixels, its ems those of the reader's own text.
const Sides = struct {
    left: f32,
    right: f32,

    fn of(look: *const book_model.Look, font: *const Font, line_width: f32) Sides {
        assert(line_width > 0);
        const most = line_width / block_inset_parts;
        const tenth = font.em() / 10;
        const sides: Sides = .{
            .left = @min(@as(f32, @floatFromInt(look.left)) * tenth, most),
            .right = @min(@as(f32, @floatFromInt(look.right)) * tenth, most),
        };
        assert(sides.left >= 0);
        assert(sides.right >= 0);
        return sides;
    }
};

comptime {
    const margins_and_first_line = 3 * list_inset_parts;
    assert(block_inset_parts + margins_and_first_line < list_inset_parts * block_inset_parts);
}

/// How far in from `text_left` a paragraph's first line starts: as its book says, out to the
/// text's edge at most, or as far as the reader has it.
fn first_line_indent(
    look: *const book_model.Look,
    em: f32,
    readers: f32,
    line_width: f32,
    text_left: f32,
) f32 {
    assert(line_width > 0);
    assert(text_left >= 0);
    const own = look.first_line orelse return readers;
    const most = line_width / block_inset_parts;
    return std.math.clamp(@as(f32, @floatFromInt(own)) * em / 10, -text_left, most);
}

/// How far in a list's text is set from the text's edge, the list it's inside is, and the
/// text may be moved by a marker that takes more room than stands between them.
const Inset = struct { outer: f32, text: f32, text_max: f32 };

/// The inset of text `depth` lists deep: each list takes room for a two-figure number, its
/// full stop and a space.
fn list_inset(font: *Font, depth: u32, line_width: f32) !Inset {
    assert(line_width > 0);
    if (depth == 0) return .{ .outer = 0, .text = 0, .text_max = 0 };
    const step = try font.measure("00. ");
    const inset_max = line_width / list_inset_parts;
    const deep: f32 = @floatFromInt(depth);
    const inset: Inset = .{
        .outer = @min(step * (deep - 1), inset_max),
        .text = @min(step * deep, inset_max),
        .text_max = inset_max * 2,
    };
    assert(inset.outer <= inset.text);
    return inset;
}

/// A list's marker on its item's first line, and where it's drawn, from the text's edge:
/// against the item's text, from the outer list's when longer, or out in the margin.
const PlacedMarker = struct {
    buffer: [list_marker.bytes_max]u8,
    length: u32,
    start: f32,
    /// Where the item's first line starts, a space after it.
    text_start: f32,

    /// The marker of `para`, set from byte `from` on: null when it has none, or its first
    /// line is on the page before.
    fn of(para: *const Paragraph, from: u32, font: *Font, inset: Inset) !?PlacedMarker {
        const marker = para.marker orelse return null;
        if (from > 0) return null;
        var placed: PlacedMarker = undefined;
        const shown = list_marker.write(marker, &placed.buffer);
        std.mem.copyForwards(u8, placed.buffer[0..shown.len], shown);
        placed.length = @intCast(shown.len);
        const room = try font.measure(shown) + try font.measure(" ");
        placed.start = @min(@max(inset.text - room, inset.outer), inset.text_max - room);
        placed.text_start = @min(@max(placed.start + room, inset.text), inset.text_max);
        assert(placed.length > 0);
        assert(placed.text_start <= inset.text_max);
        return placed;
    }

    fn text(m: *const PlacedMarker) []const u8 {
        assert(m.length <= m.buffer.len);
        return m.buffer[0..m.length];
    }
};

/// How far a justified line's spaces stretch, as many spaces wide at most: a line with too
/// few words to fill it stays a little short.
const justify_stretch_max = 2.5;

/// The space between a line's words, where it has one: justified lines spread them, up to a
/// limit, and others keep a space.
fn line_gap(line: *const Line, justify: bool, avail: f32, space: f32) f32 {
    assert(line.count > 0);
    assert(avail > 0);
    const gaps = line.gaps();
    if (justify and !line.ends_para and gaps > 0) {
        const stretched = (avail - line.width()) / @as(f32, @floatFromInt(gaps));
        return @min(stretched, space * justify_stretch_max);
    }
    return space;
}

/// How far into the `avail` it has a line `used` wide starts, by its alignment.
fn aligned_start(alignment: book_model.Look.Alignment, avail: f32, used: f32) f32 {
    assert(avail > 0);
    assert(used >= 0);
    return switch (alignment) {
        .center => @max(avail - used, 0) / 2,
        .right => @max(avail - used, 0),
        .auto, .left, .justify => 0,
    };
}

/// How a paragraph's lines are set: `plain` body text may be hyphenated, and is `indented`
/// outside a list, whose markers set items apart. `justify`ed lines reach both margins.
const ParagraphStyle = struct {
    plain: bool,
    indented: bool,
    justify: bool,

    fn of(look: *const book_model.Look, list_depth: u32, layout: *const Layout) ParagraphStyle {
        const body_size = look.size == book_model.normal_size and !look.heading;
        const alignment = look.alignment;
        const plain = body_size and
            (alignment == .auto or alignment == .justify or alignment == .left);
        const style = ParagraphStyle{
            .plain = plain,
            .indented = plain and list_depth == 0,
            .justify = switch (alignment) {
                .auto => layout.justify and body_size,
                .justify => true,
                .left, .center, .right => false,
            },
        };
        if (style.plain) assert(body_size);
        if (alignment == .center or alignment == .right) assert(!style.justify);
        return style;
    }
};

/// The line from byte `from` as it falls in all of the source's text, or cut at `until`, as a
/// paragraph's last line, when its words run past it.
fn fill_line_until(
    source: *const Source,
    from: u32,
    until: u32,
    avail: f32,
    plain: bool,
    space: f32,
) !Line {
    assert(from < until);
    assert(until <= source.to);
    const line = try fill_line(source, from, source.to, avail, plain, space);
    if (line.words_end() <= until) return line;
    return fill_line(source, from, until, avail, plain, space);
}

/// The words of one line, as measured, and where the next line starts. A word here is what
/// lies between two places a line may break: a whole word, or part of a hyphenated one's.
const Line = struct {
    words: [max_words]Span = undefined,
    widths: [max_words]f32 = undefined,
    /// Per word: a space comes before it, after the word before; never the first's.
    spaced: [max_words]bool = undefined,
    count: u32 = 0,
    /// Where the next line starts, in the paragraph's text.
    next: u32 = 0,
    /// Set like a paragraph's last line: not spread.
    ends_para: bool = false,
    /// Where the hyphen of a word broken at the line's end is drawn, on from that part's
    /// start.
    hyphen_at: ?f32 = null,

    /// A word's bytes in the paragraph's text.
    const Span = struct {
        start: u32,
        end: u32,

        /// Whether a highlight in paragraph `para` covers any of it.
        fn is_marked(span: Span, marks: []const book_model.Mark, para: u32) bool {
            return any_marked(marks, para, span.start, span.end);
        }
    };

    fn add(
        line: *Line,
        word: Span,
        measured: f32,
        spaced: bool,
    ) void {
        assert(line.count < max_words);
        assert(word.start < word.end);
        assert(line.hyphen_at == null);
        if (line.count == 0) assert(!spaced);
        line.spaced[line.count] = spaced;
        line.words[line.count] = word;
        line.widths[line.count] = measured;
        line.count += 1;
    }

    /// Where the line's last word, or the part of it on this line, ends in the text.
    fn words_end(line: *const Line) u32 {
        assert(line.count > 0);
        const end = line.words[line.count - 1].end;
        assert(end >= line.words[0].end);
        return end;
    }

    /// Ends the line at `at`, `room_left` wide left beside it, and returns where the next
    /// starts: a last word that ends with a soft hyphen shows it, or moves on for want of room.
    fn end_at_soft_hyphen(line: *Line, source: *const Source, at: u32, room_left: f32) !u32 {
        // UAX #14, 5.3
        assert(line.count > 0);
        assert(line.hyphen_at == null);
        const index = line.count - 1;
        const last = line.words[index];
        const text = source.paragraph().text;
        const start = last.start;
        if (!std.mem.endsWith(u8, text[start..last.end], soft_hyphen)) return at;
        const hyphen_width = try (try source.text_font(start)).measure("-");
        if (hyphen_width <= room_left or line.count == 1) {
            line.hyphen_at = line.widths[index];
            line.widths[index] += hyphen_width;
            return at;
        }
        line.count -= 1;
        assert(start < at);
        return start;
    }

    /// The spaces between its words: those a word comes after with one.
    fn gaps(line: *const Line) u32 {
        assert(line.count <= max_words);
        var count: u32 = 0;
        for (line.spaced[0..line.count]) |spaced| count += @intFromBool(spaced);
        assert(count < @max(line.count, 1));
        return count;
    }

    /// The gap after word `index`: `gap` where a space follows it, or none.
    fn gap_after(line: *const Line, index: u32, gap: f32) f32 {
        assert(index < line.count);
        if (index + 1 == line.count) return 0;
        return if (line.spaced[index + 1]) gap else 0;
    }

    fn width(line: *const Line) f32 {
        assert(line.count <= max_words);
        var total: f32 = 0;
        for (line.widths[0..line.count]) |measured| total += measured;
        return total;
    }
};

/// The words from byte `from` that fit in `avail`, up to a line break or `limit`. Of the word
/// that doesn't, a part is hyphenated in `plain` text, or cut where it's wider than a line.
fn fill_line(
    source: *const Source,
    from: u32,
    limit: u32,
    avail: f32,
    plain: bool,
    space: f32,
) !Line {
    assert(from < limit);
    assert(avail > 0);
    const text = source.paragraph().text;
    var line = Line{};
    var used: f32 = 0;
    var at = from;
    var spaced = false;
    var breaks: line_break.Breaks = .init(text[from..limit]);
    while (line.count < max_words) {
        const place = breaks.next().?;
        const end = from + place.at;
        assert(end > at);
        assert(end <= limit);
        const word_end = drawn_end(text, at, end);
        const measured = try word_width(source, at, word_end);
        if (line.count == 0 and measured > avail) {
            const cut = try word_cut(source, at, word_end, avail);
            line.add(.{ .start = at, .end = cut }, try word_width(source, at, cut), false);
            at = cut;
            break;
        }
        const gap: f32 = if (spaced) space else 0;
        if (line.count > 0 and used + gap + measured > avail) {
            const room = avail - used - gap;
            if (plain and room > space) {
                if (try hyphenated(source, at, word_end, room)) |broken| {
                    const part: Line.Span = .{ .start = at, .end = at + broken.at };
                    line.add(part, broken.width, spaced);
                    at = part.end;
                    if (broken.hyphen) line.hyphen_at = broken.part_width;
                    break;
                }
            }
            at = try line.end_at_soft_hyphen(source, at, avail - used);
            break;
        }
        line.add(.{ .start = at, .end = word_end }, measured, spaced);
        used += gap + measured;
        spaced = end > word_end;
        at = end;
        if (place.mandatory) {
            line.ends_para = true;
            break;
        }
    }
    line.next = at;
    assert(line.count > 0);
    return line;
}

/// Where the word of `text` from `start` to the place a line may break at `end` ends: before
/// the spaces and line break it ends with.
fn drawn_end(text: []const u8, start: u32, end: u32) u32 {
    assert(start < end);
    assert(end <= text.len);
    var last = end;
    while (last > start + 1 and is_trailing(text[last - 1])) last -= 1;
    assert(last > start);
    return last;
}

/// U+00AD SOFT HYPHEN, in UTF-8: drawn as a hyphen only where a line breaks at it.
const soft_hyphen = "\u{00ad}";

/// Whether `byte` is a space or a line break, which a word ends with but never draws.
fn is_trailing(byte: u8) bool {
    return byte == ' ' or byte == '\n' or byte == '\r';
}

/// Where the word round byte `start` ends: at a space, a line break or the text's end.
fn whole_word_end(text: []const u8, start: u32) u32 {
    assert(start < text.len);
    var end = start;
    while (end < text.len) : (end += 1) {
        if (text[end] == ' ' or text[end] == '\n') break;
    }
    assert(end <= text.len);
    return end;
}

/// The longest first part of the word at bytes `start` to `end` (by its hyphenation points)
/// that fits in `room`, with its width, and that without the hyphen, if one is drawn.
fn hyphenated(
    source: *const Source,
    start: u32,
    end: u32,
    room: f32,
) !?struct { at: u32, hyphen: bool, width: f32, part_width: f32 } {
    assert(room > 0);
    var found: [hyphen.breaks_max]hyphen.Break = undefined;
    const from = source.from;
    const text = source.text();
    const word = text[start - from .. end - from];
    const is_word = !hyphen.in_address(text, start - from, end - from);
    const hyphenator = if (is_word) source.layout.hyphenator else null;
    const breaks = hyphen.breaks(hyphenator, word, &found);
    const hyphen_font = try source.text_font(start);
    var index = breaks.len;
    while (index > 0) {
        index -= 1;
        const candidate = breaks[index];
        assert(candidate.at < word.len);
        const hyphen_width = if (candidate.hyphen) try hyphen_font.measure("-") else 0;
        const part_width = try word_width(source, start, start + candidate.at);
        const width = part_width + hyphen_width;
        if (width <= room) {
            return .{
                .at = candidate.at,
                .hyphen = candidate.hyphen,
                .width = width,
                .part_width = part_width,
            };
        }
    }
    return null;
}

/// Where and how a line is drawn, as `layout_page_lines` placed it.
const LinePlace = struct {
    left: f32,
    baseline: i32,
    /// Between words.
    gap: f32,
    /// The paragraph's font, which sets the line height.
    paragraph_font: *Font,
    hits: ?*Hits,
};

/// Draws a line's words from `left`, `gap` apart: a highlight's line under them, their tap
/// areas, and the hyphen of a broken word.
fn draw_line(
    page: Page,
    source: *const Source,
    line: *const Line,
    place: *const LinePlace,
) !void {
    assert(line.count > 0);
    const layout = source.layout;
    const para_index = source.para_index;
    const paragraph_font = place.paragraph_font;
    var x = place.left;
    var last_word_x = x;
    for (0..line.count) |word_index| {
        const word = line.words[word_index];
        const measured = line.widths[word_index];
        const line_top = place.baseline - paragraph_font.ascent;
        if (word.is_marked(layout.marks, para_index)) {
            const reaches_next = word_index + 1 < line.count and
                line.words[word_index + 1].is_marked(layout.marks, para_index);
            const after = if (reaches_next) line.gap_after(@intCast(word_index), place.gap) else 0;
            const mark_width: u32 = @intFromFloat(measured + after);
            const underline = layout.underline;
            assert(underline.above_foot_px > underline.thick_px);
            assert(paragraph_font.line_height > underline.above_foot_px);
            const above_foot: i32 = @intCast(underline.above_foot_px);
            const mark_top: u32 = @intCast(line_top + paragraph_font.line_height - above_foot);
            page.fill_rect(@intFromFloat(x), mark_top, mark_width, underline.thick_px, 0x00);
        }
        if (place.hits) |hits| hits.add_word(.{
            .x = @intFromFloat(x),
            .y = line_top,
            .w = @intFromFloat(measured),
            .h = paragraph_font.line_height,
            .para = para_index,
            .start = word.start,
            .end = word.end,
        });
        try draw_word(page, source, word.start, word.end, x, place);
        last_word_x = x;
        const after = line.gap_after(@intCast(word_index), place.gap);
        if (after > 0) {
            const along = source.lines_at(word.end);
            draw_lines_along(page, along, place, 0, x + measured, after);
        }
        x += measured + after;
    }
    if (line.hyphen_at) |at| {
        const hyphen_font = try source.text_font(line.words[line.count - 1].start);
        try hyphen_font.draw(page, last_word_x + at, place.baseline, "-");
        const along = source.lines_at(line.next - 1);
        draw_lines_along(page, along, place, 0, last_word_x + at, try hyphen_font.measure("-"));
    }
}

fn draw_picture(
    page: Page,
    layout: *const Layout,
    picture: book_model.Image,
    x: u32,
    size: PictureSize,
    top: i32,
    para_index: u32,
    hits: ?*Hits,
) void {
    assert(size.width > 0);
    assert(size.height > 0);
    if (layout.images) |images| {
        const width: u32 = @intCast(size.width);
        const height: u32 = @intCast(size.height);
        images.draw(images.ctx, page, picture, x, @intCast(top), width, height);
    }
    if (hits) |hits_kept| hits_kept.add_picture(.{
        .x = @intCast(x),
        .y = @intCast(top),
        .w = size.width,
        .h = size.height,
        .target = para_index,
    });
    const rect: PictureRect = .{ .x = @intCast(x), .y = top, .size = size };
    for (picture.words) |*word| {
        const placed = rect.word_at(word, para_index) orelse continue;
        if (any_marked(layout.marks, para_index, word.start, word.end)) {
            layout.underline.draw_in(page, &placed);
        }
        if (hits) |hits_kept| hits_kept.add_word(placed);
    }
}

/// Where a picture is on the page.
const PictureRect = struct {
    x: i32,
    y: i32,
    size: PictureSize,

    /// A word in the picture as a word of the page: null for one less than a pixel.
    fn word_at(
        rect: *const PictureRect,
        word: *const book_model.PictureWord,
        para_index: u32,
    ) ?book_model.Word {
        assert(word.start < word.end);
        const width: f32 = @floatFromInt(rect.size.width);
        const height: f32 = @floatFromInt(rect.size.height);
        const left: i32 = @intFromFloat(word.left * width);
        const top: i32 = @intFromFloat(word.top * height);
        const right: i32 = @intFromFloat(word.right * width);
        const bottom: i32 = @intFromFloat(word.bottom * height);
        if (right <= left or bottom <= top) return null;
        assert(right <= rect.size.width);
        assert(bottom <= rect.size.height);
        return .{
            .x = rect.x + left,
            .y = rect.y + top,
            .w = right - left,
            .h = bottom - top,
            .para = para_index,
            .start = word.start,
            .end = word.end,
            .box_is_line = false,
        };
    }
};

pub fn render_page(
    font: *Font,
    page: Page,
    paras: []const Paragraph,
    start: book_model.Pos,
    layout: *const Layout,
    hits: ?*Hits,
) !book_model.Pos {
    assert(page.buf.len > 0);
    assert(page.width <= page.stride);
    return layout_page(font, page, page, paras, start, layout, hits);
}

test "pictures fit the page and small ones stay small" {
    const big = image_size(.{ .data = "", .width = 2000, .height = 1000 }, 1000, 1400);
    try std.testing.expectEqual(@as(i32, 1000), big.width);
    try std.testing.expectEqual(@as(i32, 500), big.height);
    const tall = image_size(.{ .data = "", .width = 500, .height = 3000 }, 1000, 1400);
    try std.testing.expectEqual(@as(i32, 1400), tall.height);
    const ornament = image_size(.{ .data = "", .width = 50, .height = 16 }, 1000, 1400);
    try std.testing.expectEqual(@as(i32, 100), ornament.width);
}

test "bold word starts cover half of each word's letters" {
    try std.testing.expectEqualStrings("acknow", "acknowledged"[0..bold_start("acknowledged")]);
    try std.testing.expectEqualStrings("t", "the"[0..bold_start("the")]);
    const quoted = "\u{201c}Bingley.\u{201d}";
    try std.testing.expectEqualStrings("\u{201c}Bing", quoted[0..bold_start(quoted)]);
    try std.testing.expectEqualStrings("caf", "caf\u{e9}s"[0..bold_start("caf\u{e9}s")]);
    try std.testing.expectEqual(@as(u32, 0), bold_start("\u{2014}"));
    const accent_apart = "ope\u{301}ra";
    const its_start = accent_apart[0..bold_start(accent_apart)];
    try std.testing.expectEqualStrings("ope\u{301}", its_start);
    const greek = "\u{3b1}\u{3bb}\u{3c6}\u{3b1}";
    try std.testing.expectEqualStrings("\u{3b1}\u{3bb}", greek[0..bold_start(greek)]);
}

test "a word that isn't text has no bold start" {
    try std.testing.expectEqual(@as(u32, 0), bold_start("ab\xffcd"));
}

/// The highlight line the tests' pages draw.
const test_underline: Underline = .{ .thick_px = 5, .above_foot_px = 10 };

/// A test page's own size: any that holds the few lines set in it.
const test_page_size: rows.Size = .{ .width = 600, .height = 420 };

/// One page drawn from `start` on a fresh page, its words' places and where it ends.
const TestPage = struct {
    pixels: [test_page_size.width * test_page_size.height]u8 = undefined,
    hits: Hits = .{},
    next: book_model.Pos = .{},

    fn create() !*TestPage {
        const made = try std.testing.allocator.create(TestPage);
        made.* = .{};
        return made;
    }

    fn destroy(out: *TestPage) void {
        std.testing.allocator.destroy(out);
    }

    fn draw(
        out: *TestPage,
        font: *Font,
        paras: []const Paragraph,
        start: book_model.Pos,
        layout: Layout,
    ) !void {
        const page = Page{
            .buf = &out.pixels,
            .width = test_page_size.width,
            .height = test_page_size.height,
            .stride = test_page_size.width,
        };
        assert(start.para < paras.len);
        out.hits.clear();
        out.next = try render_page(font, page, paras, start, &layout, &out.hits);
        assert(!out.next.is_before(start));
    }

    fn expect_same(a: *const TestPage, b: *const TestPage) !void {
        try std.testing.expectEqual(a.next, b.next);
        try std.testing.expectEqualSlices(u8, &a.pixels, &b.pixels);
        try std.testing.expectEqual(a.hits.word_count, b.hits.word_count);
        const count = a.hits.word_count;
        const Word = book_model.Word;
        try std.testing.expectEqualSlices(Word, a.hits.words[0..count], b.hits.words[0..count]);
    }
};

/// Long words, so that pages often end on a word broken across them.
const test_text =
    "Notwithstanding the extraordinary circumstances, the international " ++
    "representatives demonstrated unquestionable responsibility, understanding " ++
    "the incomprehensible characteristics of their constitutional arrangements. " ++
    "Nevertheless, communication between neighbourhoods remained uncharacteristically " ++
    "straightforward, and the administration acknowledged its disproportionate " ++
    "contributions to the establishment of interdisciplinary institutions.";

fn test_font() !Font {
    return Font.init(@embedFile("../testdata/fonts/Go-Regular.ttf"), 30, 1.2);
}

/// The layout of the tests' pages, in the base font alone.
const test_layout: Layout = .{
    .margin_x = 40,
    .margin_top = 30,
    .margin_bottom = 30,
    .indent = 0,
    .underline = test_underline,
};

fn test_layout_indented(hyphenator: ?*const hyphen.Hyphenator) Layout {
    var layout = test_layout;
    layout.indent = 40;
    layout.hyphenator = hyphenator;
    return layout;
}

test "a stop at a page's own end leaves its last line justified and hyphenated as without" {
    var font = try test_font();
    var english = try hyphen.Hyphenator.init(std.testing.allocator, .english);
    defer english.deinit();
    const paras = [_]Paragraph{
        .{ .text = test_text ++ " " ++ test_text },
        .{ .text = test_text },
    };
    const plain = test_layout_indented(&english);
    const free: *TestPage = try .create();
    defer free.destroy();
    const stopped: *TestPage = try .create();
    defer stopped.destroy();
    var start = book_model.Pos{};
    var ended_inside_word: u32 = 0;
    var mid_paragraph: u32 = 0;
    for (0..64) |_| {
        if (start.para >= paras.len) break;
        try free.draw(&font, &paras, start, plain);
        var with_stop = plain;
        with_stop.stop = free.next;
        try stopped.draw(&font, &paras, start, with_stop);
        try TestPage.expect_same(free, stopped);
        const next = free.next;
        if (next.para < paras.len and next.byte > 0) {
            mid_paragraph += 1;
            if (paras[next.para].text[next.byte - 1] != ' ') ended_inside_word += 1;
        }
        start = next;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(mid_paragraph > 0);
    try std.testing.expect(ended_inside_word > 0);
}

test "a stop inside a page ends it exactly there, the lines above as they were" {
    var font = try test_font();
    var english = try hyphen.Hyphenator.init(std.testing.allocator, .english);
    defer english.deinit();
    const paras = [_]Paragraph{.{ .text = test_text }};
    const plain = test_layout_indented(&english);
    const free: *TestPage = try .create();
    defer free.destroy();
    const stopped: *TestPage = try .create();
    defer stopped.destroy();
    try free.draw(&font, &paras, .{}, plain);
    const count = free.hits.word_count;
    try std.testing.expect(count > 8);
    const middle = free.hits.words[count / 2];
    const word_start = middle.start;
    const inside_word = middle.start + 3;
    for ([_]u32{ word_start, inside_word }) |byte| {
        var with_stop = plain;
        with_stop.stop = .{ .para = 0, .byte = byte };
        try stopped.draw(&font, &paras, .{}, with_stop);
        try std.testing.expectEqual(book_model.Pos{ .para = 0, .byte = byte }, stopped.next);
        const words = stopped.hits.words[0..stopped.hits.word_count];
        try std.testing.expect(words.len > 0);
        for (words) |word| try std.testing.expect(word.end <= byte);
        for (words, free.hits.words[0..words.len]) |word, free_word| {
            if (word.y < middle.y) try std.testing.expectEqual(free_word, word);
        }
    }
}

test "a highlight's line spans the gap between its words, and none after its last" {
    var font = try test_font();
    const paras = [_]Paragraph{.{ .text = test_text }};
    const out: *TestPage = try .create();
    defer out.destroy();
    const first_word = "Notwithstanding".len;
    const both_words = "Notwithstanding the".len;
    for ([_]u32{ first_word, both_words }, [_]u8{ 0xff, 0x00 }) |mark_end, in_gap| {
        const marks = [_]book_model.Mark{.{ .para = 0, .start = 0, .end = mark_end }};
        var layout = test_layout;
        layout.marks = &marks;
        try out.draw(&font, &paras, .{}, layout);
        const first = out.hits.words[0];
        const second = out.hits.words[1];
        try std.testing.expectEqual(@as(u32, first_word), first.end);
        const gap_px: i32 = second.x - (first.x + first.w);
        try std.testing.expect(gap_px > 4);
        const y: u32 = @intCast(first.y + first.h - test_underline.above_foot_px + 2);
        const x: u32 = @intCast(first.x + first.w + 2);
        try std.testing.expectEqual(in_gap, out.pixels[y * test_page_size.width + x]);
    }
}

test "two notes' marks run together in a word stand side by side, each opening its own" {
    var font = try test_font();
    const text = "A noted word12 here.";
    const marks_at: u32 = comptime std.mem.indexOf(u8, text, "12").?;
    const links = [_]Link{
        .{ .start = marks_at, .end = marks_at + 1, .target = 1 },
        .{ .start = marks_at + 1, .end = marks_at + 2, .target = 2 },
    };
    const paras = [_]Paragraph{
        .{ .text = text, .links = &links },
        .{ .text = "The first note.", .note = true, .note_start = true },
        .{ .text = "The second note.", .note = true, .note_start = true },
    };
    const out: *TestPage = try .create();
    defer out.destroy();
    const layout = test_layout;
    try out.draw(&font, &paras, .{}, layout);
    try std.testing.expectEqual(@as(u32, 2), out.hits.len);
    const first = out.hits.items[0];
    const second = out.hits.items[1];
    try std.testing.expectEqual(@as(u32, 1), first.target);
    try std.testing.expectEqual(@as(u32, 2), second.target);
    try std.testing.expect(second.x >= first.x + first.w);
    const y = first.y + @divTrunc(first.h, 2);
    const no_reach = 0;
    const first_x = first.x + @divTrunc(first.w, 2);
    const second_x = second.x + @divTrunc(second.w, 2);
    try std.testing.expectEqual(@as(u32, 1), out.hits.find(first_x, y, no_reach).?);
    try std.testing.expectEqual(@as(u32, 2), out.hits.find(second_x, y, no_reach).?);
}

/// The first line of a paragraph of `text` alone, set in the base font as wide as
/// `room_for` and `spaces` spaces after it.
fn first_line(font: *Font, text: []const u8, room_for: []const u8, spaces: f32) !Line {
    assert(text.len > 0);
    assert(spaces > 0);
    const paras = [_]Paragraph{.{ .text = text }};
    const source: Source = .whole(&test_layout, font, &paras, 0);
    const space = try font.measure(" ");
    const room = try font.measure(room_for) + spaces * space;
    return fill_line(&source, 0, @intCast(text.len), room, false, space);
}

test "a compound breaks after its hyphen, its parts set close on a line that holds both" {
    var font = try test_font();
    const line = try first_line(&font, "so well-known", "so well-", 0.5);
    try std.testing.expectEqual(@as(u32, 2), line.count);
    try std.testing.expectEqual(Line.Span{ .start = 3, .end = 8 }, line.words[1]);
    try std.testing.expect(line.spaced[1]);
    try std.testing.expectEqual(@as(u32, "so well-".len), line.next);
    const whole = try first_line(&font, "so well-known", "so well-known", 1);
    try std.testing.expectEqual(@as(u32, 3), whole.count);
    try std.testing.expect(!whole.spaced[2]);
    try std.testing.expectEqual(@as(u32, 1), whole.gaps());
}

test "a long address breaks after a slash, not inside a part" {
    var font = try test_font();
    const line = try first_line(&font, "example.org/some/where", "example.org/some/", 0.5);
    try std.testing.expectEqual(@as(u32, "example.org/some/".len), line.next);
}

test "a compound's first part is hyphenated at a line's end, an address's moves on whole" {
    var font = try test_font();
    var english = try hyphen.Hyphenator.init(std.testing.allocator, .english);
    defer english.deinit();
    const layout = test_layout_indented(&english);
    const lead = "so ";
    const cases = [_]struct { []const u8, bool }{
        .{ "hyphenation-based", true },
        .{ "a.org/hyphenation-based", false },
        .{ "hyphenation/based", false },
    };
    for (cases) |case| {
        const text = try std.mem.concat(std.testing.allocator, u8, &.{ lead, case[0] });
        defer std.testing.allocator.free(text);
        const paras = [_]Paragraph{.{ .text = text }};
        const source: Source = .whole(&layout, &font, &paras, 0);
        const piece: u32 = @intCast(std.mem.indexOf(u8, text, "hyphenation").?);
        const room = try font.measure(text[0 .. piece + "hyphenati".len]);
        const space = try font.measure(" ");
        const line = try fill_line(&source, 0, @intCast(text.len), room, true, space);
        try std.testing.expectEqual(case[1], line.hyphen_at != null);
        const next = if (case[1]) piece + "hyphen".len else piece;
        try std.testing.expectEqual(@as(u32, @intCast(next)), line.next);
    }
}

test "a word broken at its soft hyphen shows it, or moves on where there's no room for it" {
    var font = try test_font();
    const text = "so lang\u{00ad}uage";
    const broken = try first_line(&font, text, "so lang-", 0.5);
    try std.testing.expectEqual(@as(u32, "so lang\u{00ad}".len), broken.next);
    try std.testing.expect(broken.hyphen_at != null);
    const moved_on = try first_line(&font, text, "so lang", 0.25);
    try std.testing.expectEqual(@as(u32, "so ".len), moved_on.next);
    try std.testing.expectEqual(@as(?f32, null), moved_on.hyphen_at);
}

/// Faces for the tests: a real bold, and the smaller size text off its line is set in.
const TestFaces = struct {
    regular: Font,
    bold: Font,
    small: Font,

    fn init() !TestFaces {
        const go_regular = @embedFile("../testdata/fonts/Go-Regular.ttf");
        const small_px = 30 * book_model.size_scales[book_model.normal_size - 1];
        return .{
            .regular = try Font.init(go_regular, 30, 1.2),
            .bold = try Font.init(@embedFile("../testdata/fonts/Go-Bold.ttf"), 30, 1.2),
            .small = try Font.init(go_regular, small_px, 1.2),
        };
    }

    fn pick(ctx: *anyopaque, is_bold: bool, italic: bool, size: u8) anyerror!*Font {
        const faces: *TestFaces = @ptrCast(@alignCast(ctx));
        assert(!italic);
        if (size < book_model.normal_size) return &faces.small;
        return if (is_bold) &faces.bold else &faces.regular;
    }

    fn layout(faces: *TestFaces) Layout {
        var layout_faced = test_layout;
        layout_faced.faces = .{ .ctx = faces, .pick = pick };
        return layout_faced;
    }
};

test "a word broken across lines, or cut round a note's mark, is as bold as it is whole" {
    var faces: TestFaces = try .init();
    var layout = faces.layout();
    layout.bold_starts = true;
    const begin = 3;
    const word = "acknowledged";
    const links = [_]Link{.{ .start = begin + 2, .end = begin + 4, .target = 1 }};
    const paras = [_]Paragraph{
        .{ .text = "we acknowledged it" },
        .{ .text = "A note.", .note = true, .note_start = true },
        .{ .text = "we acknowledged it", .links = &links },
    };
    for ([_]u32{ 0, 2 }) |para_index| {
        const source: Source = .whole(&layout, &faces.regular, &paras, para_index);
        for (1..word.len) |at| {
            const middle: u32 = @intCast(begin + at);
            var bold_bytes: u32 = 0;
            for ([_][2]u32{ .{ begin, middle }, .{ middle, begin + word.len } }) |part| {
                var pieces: Pieces = .init(&source, part[0], part[1]);
                var length: u32 = 0;
                while (try pieces.next()) |piece| {
                    length += @intCast(piece.text.len);
                    const small = piece.font == &faces.small;
                    try std.testing.expectEqual(piece.level != .base, small);
                    if (piece.font == &faces.bold) bold_bytes += @intCast(piece.text.len);
                }
                try std.testing.expectEqual(part[1] - part[0], length);
            }
            const in_small_marks: u32 = if (para_index == 2) 2 else 0;
            try std.testing.expectEqual(bold_start(word) - in_small_marks, bold_bytes);
        }
    }
}

/// "“x²” is", its marks and its fraction's bar beside the text.
const beside_text = struct {
    const runs = [_]book_model.Run{
        .{ .start = 1, .end = 2, .bold = false, .italic = false, .level = .raised },
        .{ .start = 2, .end = 3, .bold = false, .italic = false, .level = .lowered },
    };
    const inserts = [_]book_model.Insert{
        .{ .at = 0, .side = .before, .text = "\u{201c}" },
        .{ .at = 3, .side = .after, .text = "\u{201d}" },
        .{ .at = 4, .side = .before, .text = "(" },
    };
    const paras = [_]Paragraph{.{ .text = "x2i is", .runs = &runs, .inserts = &inserts }};

    fn source(faces: *TestFaces, layout: *const Layout) Source {
        return .whole(layout, &faces.regular, &paras, 0);
    }
};

test "raised and lowered text, and what markup shows beside it, are measured as drawn" {
    var faces: TestFaces = try .init();
    const layout = faces.layout();
    const source = beside_text.source(&faces, &layout);
    var pieces: Pieces = .init(&source, 0, 3);
    const want = [_]struct { []const u8, book_model.Level }{
        .{ "\u{201c}", .base },
        .{ "x", .base },
        .{ "2", .raised },
        .{ "i", .lowered },
        .{ "\u{201d}", .lowered },
    };
    var width: f32 = 0;
    for (want) |expected| {
        const piece = (try pieces.next()).?;
        try std.testing.expectEqualStrings(expected[0], piece.text);
        try std.testing.expectEqual(expected[1], piece.level);
        width += try piece.font.measure(piece.text);
    }
    try std.testing.expectEqual(@as(?Piece, null), try pieces.next());
    try std.testing.expectEqual(width, try word_width(&source, 0, 3));
}

test "what markup shows before a word is with that word, not the one it follows" {
    var faces: TestFaces = try .init();
    const layout = faces.layout();
    const source = beside_text.source(&faces, &layout);
    var following: Pieces = .init(&source, 4, 6);
    try std.testing.expectEqualStrings("(", (try following.next()).?.text);
    try std.testing.expectEqualStrings("is", (try following.next()).?.text);
}

test "a word is cut after its first letter, though there's no room for even that" {
    var faces: TestFaces = try .init();
    const layout = faces.layout();
    const source = beside_text.source(&faces, &layout);
    const quote_and_x = try faces.regular.measure("\u{201c}") + try faces.regular.measure("x");
    for ([_]f32{ quote_and_x + 1, 1 }) |avail| {
        try std.testing.expectEqual(@as(u32, 1), try word_cut(&source, 0, 3, avail));
    }
}

/// Where the first word of each of `count` paragraphs on `page` starts: null for none.
fn first_word_lefts(comptime count: u32, page: *const TestPage) [count]?i32 {
    var lefts: [count]?i32 = @splat(null);
    for (page.hits.words[0..page.hits.word_count]) |word| {
        if (lefts[word.para] == null) lefts[word.para] = word.x;
    }
    return lefts;
}

/// Whether anything is drawn left of the first word of paragraph `para` on `page`.
fn inked_before(page: *const TestPage, para: u32) bool {
    const first = for (page.hits.words[0..page.hits.word_count]) |word| {
        if (word.para == para) break word;
    } else unreachable;
    const top: u32 = @intCast(first.y);
    for (top..top + @as(u32, @intCast(first.h))) |y| {
        const line = page.pixels[y * test_page_size.width ..][0..@intCast(first.x)];
        for (line) |pixel| if (pixel < 0x80) return true;
    }
    return false;
}

const test_bullet: list_marker.Marker = .{ .style = .bullet, .number = 1 };

test "a list's text is set in, its marker beside its first line, and hidden text nowhere" {
    var faces: TestFaces = try .init();
    const layout = faces.layout();
    const paras = [_]Paragraph{
        .{ .text = "Body." },
        .{ .text = "Item one.", .marker = test_bullet, .list_depth = 1 },
        .{ .text = "Hidden.", .hidden = true },
        .{ .text = "Its second paragraph.", .list_depth = 1 },
        .{ .text = "Inner.", .marker = test_bullet, .list_depth = 2 },
    };
    const out: *TestPage = try .create();
    defer out.destroy();
    try out.draw(&faces.regular, &paras, .{}, layout);
    try std.testing.expectEqual(@as(u32, paras.len), out.next.para);
    const lefts = first_word_lefts(paras.len, out);
    try std.testing.expectEqual(@as(?i32, layout.margin_x), lefts[0]);
    try std.testing.expect(lefts[1].? > layout.margin_x);
    try std.testing.expectEqual(@as(?i32, null), lefts[2]);
    try std.testing.expectEqual(lefts[1], lefts[3]);
    try std.testing.expect(lefts[4].? > lefts[1].?);
    try std.testing.expect(inked_before(out, 1));
    try std.testing.expect(!inked_before(out, 3));
}

test "a long marker moves its item's text over, never past two thirds of the line" {
    var faces: TestFaces = try .init();
    const layout = faces.layout();
    const long: list_marker.Marker = .{ .style = .decimal, .number = 1234567 };
    const longest: list_marker.Marker = .{ .style = .upper_roman, .number = 3888 };
    const paras = [_]Paragraph{
        .{ .text = "Item one.", .marker = test_bullet, .list_depth = 1 },
        .{ .text = "Far.", .marker = long, .list_depth = 1 },
        .{ .text = "Deepest.", .list_depth = 200 },
        .{ .text = "Longest.", .marker = longest, .list_depth = 1, .look = .{ .size = 4 } },
    };
    const out: *TestPage = try .create();
    defer out.destroy();
    try out.draw(&faces.regular, &paras, .{}, layout);
    try std.testing.expectEqual(@as(u32, paras.len), out.next.para);
    const lefts = first_word_lefts(paras.len, out);
    try std.testing.expect(lefts[1].? > lefts[0].?);
    const line_width = @as(i32, test_page_size.width) - 2 * layout.margin_x;
    const third = @divTrunc(line_width, list_inset_parts);
    try std.testing.expect(lefts[2].? <= layout.margin_x + third);
    try std.testing.expect(lefts[3].? <= layout.margin_x + 2 * third + 1);
}

/// A chapter's last spacer, spilt onto the page the next chapter starts.
const test_spacer: Paragraph = .{ .text = "\u{a0}" };

/// Where the page after the one `paras` start ends, only measured.
fn measured_page(font: *Font, paras: []const Paragraph) !book_model.Pos {
    assert(paras.len > 0);
    var unread: [1]u8 = undefined;
    const geometry: Page = .{
        .buf = &unread,
        .width = test_page_size.width,
        .height = test_page_size.height,
        .stride = test_page_size.width,
    };
    return layout_page(font, null, geometry, paras, .{}, &test_layout, null);
}

/// As tall as a page's text once it's fitted to one.
const test_tall: book_model.Image = .{ .data = "", .width = 520, .height = 2000 };

test "a blank line carried onto a page keeps neither a picture nor a new page's title off it" {
    var font = try test_font();
    const picture: Paragraph = .{ .text = "", .image = test_tall, .page_start = true };
    const title: Paragraph = .{ .text = "Two", .page_start = true };
    const after_both: book_model.Pos = .{ .para = 2, .byte = 0 };
    for ([_]Paragraph{ picture, title }) |opener| {
        const ended = try measured_page(&font, &.{ test_spacer, opener });
        try std.testing.expectEqual(after_both, ended);
    }
}

test "a book's space is left between paragraphs, not atop a page, where its rule still is" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    const line = font.line_height;
    const two_lines = 20;
    const spaced: book_model.Look = .{ .space_before = two_lines };
    var ruled = spaced;
    ruled.rule_before = true;
    const cases = [_]struct { book_model.Look, i32, i32, bool }{
        .{ .{}, 0, line, false },
        .{ spaced, 0, 3 * line, false },
        .{ ruled, line, 3 * line, true },
    };
    for (cases) |case| {
        const paras = [_]Paragraph{
            .{ .text = "one", .look = case[0] },
            .{ .text = "two", .look = case[0] },
        };
        try out.draw(&font, &paras, .{}, test_layout);
        const words = out.hits.words[0..2];
        try std.testing.expectEqual(test_layout.margin_top + case[1], words[0].y);
        try std.testing.expectEqual(case[2], words[1].y - words[0].y);
        const middle: u32 = @intCast(words[1].y - line);
        const centre = middle * test_page_size.width + test_page_size.width / 2;
        try std.testing.expectEqual(case[3], out.pixels[centre] == 0);
    }
}

test "a picture that doesn't fit under text starts the next page, never splitting" {
    var font = try test_font();
    const picture: Paragraph = .{ .text = "", .image = test_tall };
    const ended = try measured_page(&font, &.{ .{ .text = "Text." }, picture });
    try std.testing.expectEqual(book_model.Pos{ .para = 1, .byte = 0 }, ended);
}

test "blank lines that open a page leave a picture all it needs, and no page without ink" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    var opening = test_spacer;
    opening.page_start = true;
    const far_below: book_model.Look = .{ .space_before = std.math.maxInt(u8) };
    const picture: Paragraph = .{ .text = "", .image = test_tall, .look = far_below };
    try out.draw(&font, &.{ opening, picture }, .{}, test_layout);
    const drawn = out.hits.pictures[0];
    try std.testing.expectEqual(test_layout.margin_top, drawn.y);
    const bottom: i32 = test_page_size.height - test_layout.margin_bottom;
    try std.testing.expectEqual(bottom, drawn.y + drawn.h);

    try out.draw(&font, &.{ opening, .{ .text = "Two", .look = far_below } }, .{}, test_layout);
    const text_top = out.hits.words[out.hits.word_count - 1].y;
    try std.testing.expectEqual(test_layout.margin_top + font.line_height, text_top);
}

test "a first line starts where its book says, never out of the text, the rest at its margin" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    const layout = test_layout_indented(null);
    const inset: i32 = @intFromFloat(font.em());
    const reader_indent: i32 = @intFromFloat(layout.indent);
    const cases = [_]struct { ?i16, u16, i32, i32 }{
        .{ null, 0, reader_indent, 0 }, .{ 0, 0, 0, 0 },        .{ 10, 0, inset, 0 },
        .{ -10, 10, 0, inset },         .{ -30, 10, 0, inset },
    };
    for (cases) |case| {
        const look: book_model.Look = .{ .left = case[1], .first_line = case[0] };
        try out.draw(&font, &.{.{ .text = test_text, .look = look }}, .{}, layout);
        const words = out.hits.words[0..out.hits.word_count];
        const second = for (words) |*word| {
            if (word.y > words[0].y) break word;
        } else return error.TestUnexpectedResult;
        const edge: i32 = layout.margin_x;
        try std.testing.expect(@abs(words[0].x - edge - case[2]) <= 1);
        try std.testing.expect(@abs(second.x - edge - case[3]) <= 1);
    }
}

test "a picture after a rule is as tall as the page leaves it" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    const ruled: book_model.Look = .{ .rule_before = true };
    const picture: Paragraph = .{ .text = "", .image = test_tall, .look = ruled };
    try out.draw(&font, &.{picture}, .{}, test_layout);
    const drawn = out.hits.pictures[0];
    try std.testing.expectEqual(test_layout.margin_top + font.line_height, drawn.y);
    const bottom: i32 = test_page_size.height - test_layout.margin_bottom;
    try std.testing.expectEqual(bottom, drawn.y + drawn.h);
}

test "a blank line takes room on a page the book starts, and none carried onto another" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    var spacer_starting_page = test_spacer;
    spacer_starting_page.page_start = true;
    var tops: [2]i32 = undefined;
    for ([_]Paragraph{ test_spacer, spacer_starting_page }, &tops) |spacer, *top| {
        try out.draw(&font, &.{ spacer, .{ .text = "Two" } }, .{}, test_layout);
        top.* = out.hits.words[out.hits.word_count - 1].y;
    }
    try std.testing.expectEqual(test_layout.margin_top, tops[0]);
    try std.testing.expectEqual(test_layout.margin_top + font.line_height, tops[1]);
}

test "text is shown in the letters its case asks for, and its places are its own" {
    var faces = try TestFaces.init();
    const layout = faces.layout();
    const text = "d\u{00e9}j\u{00e0}-Vu";
    const cases = [_]struct { book_model.Case, []const u8 }{
        .{ .own, text },                      .{ .upper, "D\u{00c9}J\u{00c0}-VU" },
        .{ .lower, "d\u{00e9}j\u{00e0}-vu" }, .{ .title, "D\u{00e9}j\u{00e0}-Vu" },
    };
    for (cases) |case| {
        const paras = [_]Paragraph{.{ .text = text, .look = .{ .case = case[0] } }};
        const source: Source = .whole(&layout, &faces.regular, &paras, 0);
        var pieces: Pieces = .init(&source, 0, text.len);
        const piece = (try pieces.next()).?;
        try std.testing.expectEqualStrings(case[1], piece.text);
        try std.testing.expectEqual(@as(u32, text.len), piece.bytes);
        try std.testing.expectEqual(&faces.regular, piece.font);
    }
    const on = [_]struct { []const u8, u32 }{ .{ "it's", 3 }, .{ "won\u{00ad}der", 5 } };
    for (on) |case| try std.testing.expect(goes_on_word(case[0], case[1]));
    const starting = [_]struct { []const u8, u32 }{
        .{ "a b", 2 }, .{ "'quoted", 1 }, .{ "so \u{2019}twas", 6 },
    };
    for (starting) |case| try std.testing.expect(!goes_on_word(case[0], case[1]));
}

test "a book's lines run along its words and the spaces between them, and no further" {
    const text = "one two three";
    const both: book_model.Lines = .{ .under = true, .through = true };
    const runs = [_]book_model.Run{.{ .start = 0, .end = 7, .lines = both }};
    const paras = [_]Paragraph{.{ .text = text, .runs = &runs }};
    var faces = try TestFaces.init();
    const layout = faces.layout();
    const source: Source = .whole(&layout, &faces.regular, &paras, 0);
    for (0..text.len) |at| {
        const want: book_model.Lines = if (at < runs[0].end) both else .{};
        try std.testing.expectEqual(want, source.lines_at(@intCast(at)));
    }
}

test "small capitals are measured, cut and drawn as capitals, a step smaller" {
    var faces = try TestFaces.init();
    const layout = faces.layout();
    const runs = [_]book_model.Run{
        .{ .start = 0, .end = 12, .small_caps = true },
        .{ .start = 12, .end = 13, .small_caps = false },
    };
    const text = "Ma\u{00f1}ana\u{00df}7d.x";
    const paras = [_]Paragraph{
        .{ .text = text, .runs = &runs, .look = .{ .small_caps = true } },
    };
    const source: Source = .whole(&layout, &faces.regular, &paras, 0);
    var pieces: Pieces = .init(&source, 0, text.len);
    const want = [_]struct { []const u8, bool }{
        .{ "M", false }, .{ "A\u{00d1}ANA", true }, .{ "\u{00df}7", false },
        .{ "D", true },  .{ ".", false },           .{ "x", false },
    };
    var width: f32 = 0;
    for (want) |expected| {
        const piece = (try pieces.next()).?;
        try std.testing.expectEqualStrings(expected[0], piece.text);
        try std.testing.expectEqual(expected[1], piece.font == &faces.small);
        width += try piece.font.measure(piece.text);
    }
    try std.testing.expectEqual(null, try pieces.next());
    try std.testing.expectEqual(width, try word_width(&source, 0, text.len));
    const cut_after_whole_character = try word_cut(&source, 0, text.len, width / 3);
    try std.testing.expect(!unicode.inside_character(text[cut_after_whole_character]));
    const cut_width = try word_width(&source, 0, cut_after_whole_character);
    try std.testing.expect(cut_width <= width / 3);
    try std.testing.expectEqual(@as(u32, 3), own_bytes("\u{0131}a", "IA"));
}

test "a block the book sets in keeps clear of both edges, however far in it asks" {
    var faces = try TestFaces.init();
    const layout = faces.layout();
    const part = "a letter set in from the text round it ";
    const text = part ++ part ++ part ++ part ++ part ++ part;
    const paras = [_]Paragraph{
        .{ .text = text, .look = .{ .alignment = .left } },
        .{ .text = text, .look = .{ .left = 10, .right = 20, .alignment = .left } },
        .{ .text = text, .look = .{ .left = 300, .right = 300, .alignment = .left } },
    };
    const out: *TestPage = try .create();
    defer out.destroy();
    const line_width = @as(i32, test_page_size.width) - 2 * layout.margin_x;

    const em = faces.regular.em();
    const most = @as(f32, @floatFromInt(line_width)) / block_inset_parts;
    const lefts = [_]f32{ 0, em, most };
    const rights = [_]f32{ 0, 2 * em, most };
    for (lefts, rights, 0..) |left, right, para| {
        out.* = .{};
        try out.draw(&faces.regular, &paras, .{ .para = @intCast(para) }, layout);
        for (out.hits.words[0..out.hits.word_count]) |word| {
            if (word.para != para) break;
            const start = @as(f32, @floatFromInt(layout.margin_x)) + left;
            const end = @as(f32, @floatFromInt(layout.margin_x + line_width)) - right;
            try std.testing.expect(@as(f32, @floatFromInt(word.x)) >= @floor(start));
            try std.testing.expect(@as(f32, @floatFromInt(word.x + word.w)) <= end);
        }
    }
}

test "a heading at the text's own size is neither indented, hyphenated nor justified" {
    var faces = try TestFaces.init();
    const layout = faces.layout();
    const heading: Paragraph = .{ .text = "Title", .look = .{ .heading = true } };
    const style: ParagraphStyle = .of(&heading.look, heading.list_depth, &layout);
    try std.testing.expect(!style.plain);
    try std.testing.expect(!style.indented);
    try std.testing.expect(!style.justify);
}

/// Random rows of words in cells, a paragraph of text before and after them.
const TestRows = struct {
    paras: std.ArrayList(Paragraph) = .empty,
    rows: std.ArrayList(Row) = .empty,
    needs: std.ArrayList(table_model.Need) = .empty,
    alloc: std.mem.Allocator,

    const columns_count = 3;

    fn add_text(t: *TestRows, text: []const u8) !void {
        assert(text.len > 0);
        try t.paras.append(t.alloc, .{ .text = text });
    }

    /// A row of up to `words_max` words a cell, all in one paragraph or the last in its own.
    fn add_row(t: *TestRows, random: std.Random, words_max: u32) !void {
        assert(words_max > 0);
        assert(t.paras.items.len > 0);
        const from: u32 = @intCast(t.paras.items.len);
        const wide = random.uintLessThan(u8, 4) == 0;
        const starts = if (wide) &[_]u8{ 0, 2 } else &[_]u8{ 0, 1, 2 };
        const cells = try t.alloc.alloc(table_model.Cell, starts.len);
        var text: std.ArrayList(u8) = .empty;
        for (starts, cells, 0..) |column, *cell, index| {
            const own = index + 1 == starts.len and random.boolean();
            if (own) {
                try t.add_text(try text.toOwnedSlice(t.alloc));
            }
            const para: u32 = @intCast(t.paras.items.len);
            const start: u32 = @intCast(text.items.len);
            const end_column = if (index + 1 < starts.len) starts[index + 1] else columns_count;
            cell.* = .{
                .from = .{ .para = para, .byte = start },
                .column = column,
                .span = end_column - column,
                .alignment = random.enumValue(book_model.Look.Alignment),
            };
            for (0..random.intRangeAtMost(u32, 1, words_max)) |_| {
                const length = random.intRangeAtMost(u32, 1, 9);
                for (0..length) |_| {
                    try text.append(t.alloc, random.intRangeAtMost(u8, 'a', 'z'));
                }
                const word_end: u32 = @intCast(text.items.len);
                const words = try t.alloc.alloc(table_model.Words, 1);
                words[0] = .{
                    .para = para,
                    .from = start,
                    .to = word_end,
                    .start = word_end - length,
                    .end = word_end,
                };
                const lines = try t.alloc.dupe(table_model.Words, words);
                lines[0].start = start;
                try t.needs.append(t.alloc, .{
                    .column = cell.column,
                    .span = cell.span,
                    .words = words,
                    .lines = lines,
                });
                try text.append(t.alloc, ' ');
            }
        }
        try t.add_text(try text.toOwnedSlice(t.alloc));
        const to: u32 = @intCast(t.paras.items.len);
        try t.rows.append(t.alloc, .{ .from = from, .to = to, .cells = cells });
    }

    fn table(t: *const TestRows) Table {
        assert(t.rows.items.len > 0);
        return .{
            .rows = t.rows.items,
            .columns = columns_count,
            .header_rows = 1,
            .needs = t.needs.items,
        };
    }
};

/// Counts in `drawn` the bytes of each paragraph that `page` has a word over, all of them
/// inside its margins.
fn count_drawn(page: *const TestPage, drawn: []const []u8) !void {
    assert(page.hits.word_count < hit_words_max);
    assert(page.hits.word_count > 0);
    for (page.hits.words[0..page.hits.word_count]) |word| {
        try std.testing.expect(word.x >= test_layout.margin_x);
        const right = word.x + @as(i32, @intCast(word.w));
        try std.testing.expect(right <= test_page_size.width - test_layout.margin_x + 1);
        for (drawn[word.para][word.start..word.end]) |*count| count.* += 1;
    }
}

test "a table's words are each drawn once over its pages, each the same drawn on its own" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    const again: *TestPage = try .create();
    defer again.destroy();
    var prng = std.Random.DefaultPrng.init(0x726f7773);
    const random = prng.random();
    for (0..60) |round| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var t: TestRows = .{ .alloc = arena.allocator() };
        try t.add_text(test_text);
        const words_max: u32 = if (round % 3 == 0) 60 else 8;
        for (0..random.intRangeAtMost(u32, 1, 12)) |_| try t.add_row(random, words_max);
        try t.add_text(test_text);
        const paras = t.paras.items;
        const tables = [_]Table{t.table()};
        tables[0].check(paras);
        var layout = test_layout;
        layout.tables = &tables;
        const drawn = try t.alloc.alloc([]u8, paras.len);
        for (drawn, paras) |*counts, para| {
            counts.* = try t.alloc.alloc(u8, para.text.len);
            @memset(counts.*, 0);
        }
        var at: Pos = .{};
        for (0..paras.len * test_text.len) |_| {
            if (at.para == paras.len) break;
            try out.draw(&font, paras, at, layout);
            try std.testing.expect(at.is_before(out.next));
            try count_drawn(out, drawn);
            var stopped = layout;
            stopped.stop = out.next;
            try again.draw(&font, paras, at, stopped);
            try out.expect_same(again);
            at = out.next;
        } else return error.NeverEnds;
        for (drawn, paras) |counts, para| for (counts, para.text) |count, byte| {
            const want: u8 = if (byte == ' ') count else 1;
            try std.testing.expectEqual(want, count);
        };
    }
}

/// Two columns of a name and what it is, each row a paragraph.
const test_table = struct {
    const paras = [_]Paragraph{
        .{ .text = "Above." },
        .{ .text = "Name What" },
        .{ .text = "ant small and busy" },
        .{ .text = "Below." },
    };
    const header = cells_at(1, 5);
    const body = cells_at(2, 4);
    const rows_made = [_]Row{
        .{ .from = 1, .to = 2, .cells = &header },
        .{ .from = 2, .to = 3, .cells = &body },
    };

    fn cells_at(para: u32, second: u32) [2]table_model.Cell {
        const first: Pos = .{ .para = para };
        const next: Pos = .{ .para = para, .byte = second };
        return .{
            .{ .from = first, .column = 0, .span = 1, .alignment = .auto },
            .{ .from = next, .column = 1, .span = 1, .alignment = .justify },
        };
    }

    fn with_needs(needs: []const table_model.Need) Table {
        assert(needs.len > 0);
        return .{ .rows = &rows_made, .columns = 2, .header_rows = 1, .needs = needs };
    }
};

const test_needs = [_]table_model.Need{
    .{
        .column = 0,
        .span = 1,
        .words = &.{.{ .para = 1, .from = 0, .to = 5, .start = 0, .end = 4 }},
        .lines = &.{},
    },
    .{
        .column = 1,
        .span = 1,
        .words = &.{.{ .para = 2, .from = 4, .to = 18, .start = 4, .end = 9 }},
        .lines = &.{.{ .para = 2, .from = 4, .to = 18, .start = 4, .end = 18 }},
    },
};

test "a row's cells start at one height, each column at one place, a line under the header" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    var layout = test_layout;
    layout.tables = &.{test_table.with_needs(&test_needs)};
    try out.draw(&font, &test_table.paras, .{}, layout);
    try std.testing.expectEqual(@as(u32, test_table.paras.len), out.next.para);
    const words = out.hits.words[1..out.hits.word_count];
    const name, const what, const ant, const small = words[0..4].*;
    try std.testing.expectEqual(name.y, what.y);
    try std.testing.expectEqual(ant.y, small.y);
    try std.testing.expectEqual(name.x, ant.x);
    try std.testing.expectEqual(what.x, small.x);
    try std.testing.expect(what.x > name.x + @as(i32, @intCast(name.w)));
    const between: u32 = @intCast(@divTrunc(name.x + @as(i32, @intCast(name.w)) + what.x, 2));
    var lines: u32 = 0;
    for (0..@intCast(ant.y)) |y| {
        const is_ink = out.pixels[y * test_page_size.width + between] == 0;
        const above_is = out.pixels[(y -| 1) * test_page_size.width + between] == 0;
        if (is_ink and !above_is) lines += 1;
    }
    try std.testing.expectEqual(@as(u32, 1), lines);
}

test "a place inside a row opens its whole row, and a page from it has what's after it" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    var layout = test_layout;
    layout.tables = &.{test_table.with_needs(&test_needs)};
    const geometry: Page = .{
        .buf = &out.pixels,
        .width = test_page_size.width,
        .height = test_page_size.height,
        .stride = test_page_size.width,
    };
    const inside: Pos = .{ .para = 2, .byte = 10 };
    const start = try page_start(&font, geometry, &test_table.paras, inside, &layout);
    try std.testing.expectEqual(Pos{ .para = 2 }, start);
    const in_text: Pos = .{ .para = 3, .byte = 2 };
    const same = try page_start(&font, geometry, &test_table.paras, in_text, &layout);
    try std.testing.expectEqual(in_text, same);
    try out.draw(&font, &test_table.paras, inside, layout);
    try std.testing.expectEqual(@as(u32, 10), out.hits.words[0].start);
}

test "a table with a word too long for its columns is set as its paragraphs are" {
    var font = try test_font();
    const plain: *TestPage = try .create();
    defer plain.destroy();
    const out: *TestPage = try .create();
    defer out.destroy();
    var paras = test_table.paras;
    paras[3].text = "incomprehensibleuncharacteristicallyinterdisciplinary";
    const length: u32 = @intCast(paras[3].text.len);
    var needs = test_needs;
    needs[0].words = &.{.{ .para = 3, .from = 0, .to = length, .start = 0, .end = length }};
    var layout = test_layout;
    try plain.draw(&font, &paras, .{}, layout);
    layout.tables = &.{test_table.with_needs(&needs)};
    try out.draw(&font, &paras, .{}, layout);
    try plain.expect_same(out);
}
