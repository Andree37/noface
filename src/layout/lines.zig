//! The lines of a book's text, set in a column of the page: how a paragraph's words are
//! measured, broken into lines and drawn.
const std = @import("std");
const assert = std.debug.assert;
const Font = @import("../gfx/font.zig").Font;
const Page = @import("../gfx/page.zig").Page;
const book_model = @import("../model/book.zig");
const table_model = @import("../model/table.zig");
const Hits = @import("hits.zig").Hits;
const hyphen = @import("hyphen.zig");
const unicode = @import("../text/unicode.zig");
const line_break = @import("../text/line_break.zig");
const list_marker = @import("../text/list_marker.zig");
const Paragraph = book_model.Paragraph;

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
pub const list_inset_parts = 3;
/// The book's own margins take at most a seventh of the line from each side.
pub const block_inset_parts = 7;
comptime {
    const list_takes = 2 * block_inset_parts;
    const margins_take = 2 * list_inset_parts;
    const line = list_inset_parts * block_inset_parts;
    assert(list_takes + margins_take < line);
}
const cased_bytes_max = 64;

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
pub const Source = struct {
    layout: *const Layout,
    /// The base font, which sets every word when the layout has no faces.
    font: *Font,
    paras: []const Paragraph,
    para_index: u32,
    /// Where the text starts in its paragraph, and ends: no word goes on past either.
    from: u32,
    to: u32,

    /// All of paragraph `para_index`.
    pub fn whole(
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

pub fn line_thickness(font: *const Font) u32 {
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

fn space_lines(tenths: u8, base: *Font) i32 {
    assert(base.line_height > 0);
    const lines = @divTrunc(@as(i32, tenths) * base.line_height, 10);
    assert(lines >= 0);
    return lines;
}

/// The share of its column a rule between paragraphs is wide, where that's an em at least.
const rule_parts = 3;

/// What's above a paragraph or a picture: the book's space, none above a page's first ink,
/// or a line for its rule.
pub const Above = struct {
    height: i32,
    rule: bool,

    pub const none: Above = .{ .height = 0, .rule = false };

    pub fn of(look: *const book_model.Look, font: *Font, below_ink: bool) Above {
        const space = if (below_ink) space_lines(look.space_before, font) else 0;
        const rule_space = if (look.rule_before) font.line_height else 0;
        return .{ .height = @max(space, rule_space), .rule = look.rule_before };
    }

    /// Where what looks as `look` starts when it's the first on a page.
    pub fn top_of_page(look: *const book_model.Look, font: *Font, layout: *const Layout) i32 {
        return layout.margin_top + Above.of(look, font, false).height;
    }

    /// Draws the rule, across the middle of the space that ends at `bottom`.
    pub fn draw(
        above: *const Above,
        page: Page,
        font: *const Font,
        layout: *const Layout,
        column: *const Column,
        bottom: i32,
    ) void {
        assert(above.rule);
        assert(above.height > 0);
        const share = @max(column.width / rule_parts, font.em());
        const rule_width: i32 = @intFromFloat(@min(share, column.width));
        const left = column.centred(rule_width);
        const middle: u32 = @intCast(bottom - @divTrunc(above.height, 2));
        page.fill_rect(left, middle, @intCast(rule_width), layout.underline.thick_px, 0x00);
    }
};

/// Where lines are set across a page: between its margins, or in a table's column.
pub const Column = struct {
    left: f32,
    width: f32,
    /// How many lists it's inside itself: text in no more is set at its edge.
    list_depth: u32,

    pub fn of_page(geometry: Page, layout: *const Layout) Column {
        const width = @as(i32, @intCast(geometry.width)) - 2 * layout.margin_x;
        assert(width > 0);
        return .{
            .left = @floatFromInt(layout.margin_x),
            .width = @floatFromInt(width),
            .list_depth = 0,
        };
    }

    /// What of it is beside the markers of text `depth` lists deep, as a column of its own.
    pub fn in_list(column: *const Column, font: *Font, depth: u32) !Column {
        assert(depth >= column.list_depth);
        const inset = try list_inset(font, depth - column.list_depth, column.width);
        assert(inset.text < column.width);
        return .{
            .left = column.left + inset.text,
            .width = column.width - inset.text,
            .list_depth = depth,
        };
    }

    /// Where something `width` wide starts, centred in it.
    pub fn centred(column: *const Column, width: i32) u32 {
        assert(column.width > 0);
        assert(width > 0);
        const spare = @as(i32, @intFromFloat(column.width)) - width;
        return @intCast(@as(i32, @intFromFloat(column.left)) + @divTrunc(spare, 2));
    }
};

/// How far down a page setting lines has got: where the next starts, and the last one's baseline.
pub const Pen = struct { top: i32, baseline: i32 = 0 };

/// How far down a page has been filled.
pub const Filled = struct {
    /// Where the next of its text starts.
    top: i32,
    /// It has something drawn on it.
    inked: bool = false,
    /// The book has a page start where it does.
    opened_by_book: bool = false,

    /// Whether text with no ink, which looks as `look`, is one carried over from the page
    /// before, so takes no room.
    pub fn carries_over(filled: *const Filled, look: *const book_model.Look) bool {
        return !filled.inked and !filled.opened_by_book and !look.rule_before;
    }
};

/// How much is measured together: a word, or a line of as many as a column has room for.
pub const Measured = enum { word, line };

/// How wide a column as `column` has to be for bytes `start` to `end` of `source`, set as
/// `together` says, its list's inset among it.
pub fn width_needed(
    source: *const Source,
    start: u32,
    end: u32,
    column: *const Column,
    together: Measured,
) !f32 {
    const para = source.paragraph();
    assert(para.flows());
    assert(start < end);
    const look = &para.look;
    const inset = try list_inset(source.font, para.list_depth -| column.list_depth, column.width);
    if (together == .word) return inset.text + try word_width(source, start, end);
    const font = try face(source.layout, source.font, look.bold, look.italic, look.size);
    const space = try font.measure(" ");
    const line = try fill_line(source, start, end, column.width, false, space);
    return inset.text + line.width() + space * @as(f32, @floatFromInt(line.gaps()));
}

/// What setting the lines of one paragraph, or a part of it, needs to know.
pub const Lines = struct {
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
pub fn set_lines(lines: *const Lines, pen: *Pen) !?u32 {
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
        const into_line = aligned_start(look.alignment, avail, used);
        const left = column.left + (text_left + indent) + into_line;
        if (lines.target) |page| {
            if (above.rule) above.draw(page, font, layout, column, pen.top);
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

/// Where and how a line is drawn, as `set_lines` placed it.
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
            .starts_line = word_index == 0,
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
pub const test_underline: Underline = .{ .thick_px = 5, .above_foot_px = 10 };

pub fn test_font() !Font {
    return Font.init(@embedFile("../testdata/fonts/Go-Regular.ttf"), 30, 1.2);
}

/// The layout of the tests' pages, in the base font alone.
pub const test_layout: Layout = .{
    .margin_x = 40,
    .margin_top = 30,
    .margin_bottom = 30,
    .indent = 0,
    .underline = test_underline,
};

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
pub const TestFaces = struct {
    regular: Font,
    bold: Font,
    small: Font,

    pub fn init() !TestFaces {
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

    pub fn layout(faces: *TestFaces) Layout {
        var layout_faced = test_layout;
        layout_faced.faces = .{ .ctx = faces, .pick = pick };
        return layout_faced;
    }
};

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

pub fn test_layout_indented(hyphenator: ?*const hyphen.Hyphenator) Layout {
    var layout = test_layout;
    layout.indent = 40;
    layout.hyphenator = hyphenator;
    return layout;
}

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

test "a heading at the text's own size is neither indented, hyphenated nor justified" {
    var faces = try TestFaces.init();
    const layout = faces.layout();
    const heading: Paragraph = .{ .text = "Title", .look = .{ .heading = true } };
    const style: ParagraphStyle = .of(&heading.look, heading.list_depth, &layout);
    try std.testing.expect(!style.plain);
    try std.testing.expect(!style.indented);
    try std.testing.expect(!style.justify);
}
