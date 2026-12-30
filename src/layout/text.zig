//! Glyph cache and page layout for 8-bit grayscale pages.
const std = @import("std");
const assert = std.debug.assert;
const Font = @import("../gfx/font.zig").Font;
const Page = @import("../gfx/page.zig").Page;
const rows = @import("../gfx/rows.zig");
const book_model = @import("../model/book.zig");
const in_span = @import("../base/geometry.zig").in_span;
const Paragraph = @import("../model/book.zig").Paragraph;
const hyphen = @import("hyphen.zig");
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

/// A highlight is a black line under its words, not a gray band: on this panel every
/// refresh that turns grays blinks a gray black as it comes or goes, where black and
/// white change cleanly with the page. Its thickness, and how far up from the foot of
/// its line's height it sits, under the descenders: the screen's to say, in pixels.
pub const Underline = struct {
    thick_px: u32,
    above_foot_px: u32,

    /// The line under a word whose box is its letters' own, not its line's (a PDF's, or
    /// one in a picture): inside the box's foot, so it stays on the page.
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

pub fn is_marked(marks: []const book_model.Mark, para: u32, start: u32, end: u32) bool {
    assert(start <= end);
    for (marks) |m| {
        if (m.para == para and start < m.end and end > m.start) return true;
    }
    return false;
}

/// Raised text (`book_model.Level`), a note's mark too, stands a line's third above the
/// text's baseline, as a printed superscript does.
const raise_parts = 3;
/// Lowered text sinks an eighth of a line under it: its digits, a step smaller, then
/// reach no lower than the text's own descenders, and the next line stays clear.
const lower_parts = 8;
/// Lists take at most a third of the line for how far in they're set, however deep one
/// is, so their text keeps the rest.
const list_inset_parts = 3;
/// The book's own margins take at most a seventh of the line from each side, so a block
/// set in, a list in it with a long marker too, keeps room for its text.
const block_inset_parts = 7;
comptime {
    // A marker moves its text over to two thirds of the line (`Inset`)
    assert(2 * list_inset_parts + 2 * block_inset_parts < list_inset_parts * block_inset_parts);
}
/// Small capitals are uppercased this many bytes of them at a time, at most.
const capitals_bytes_max = 64;
/// Half a line is left below a picture, before the text goes on.
const picture_gap_parts = 2;

/// The most a page records of each: note marks to tap, words to select and look up,
/// and pictures to open. Past them, the page still draws whole; what's past is only
/// not found by a tap. The words are more than the smallest text sets on a page.
const hit_marks_max = 32;
const hit_words_max = 1024;
const hit_pictures_max = 16;

pub const Hits = struct {
    items: [hit_marks_max]Hit = undefined,
    len: u32 = 0,
    words: [hit_words_max]book_model.Word = undefined,
    word_count: u32 = 0,
    pictures: [hit_pictures_max]Hit = undefined, // Where each sits; target is its paragraph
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
        assert(hit.w > 0); // `image_size` makes every picture at least a pixel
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
        assert(hit.w > 0); // A mark is at least a pixel wide, to be found
        if (hits.len == hits.items.len) return;
        hits.items[hits.len] = hit;
        hits.len += 1;
    }

    /// Finds the reference at a tap, or the nearest within `reach` pixels round it,
    /// with room for how small they are: two marks close together, on one line or one
    /// above the other, each opens its own.
    pub fn find(hits: *const Hits, x: i32, y: i32, reach: i32) ?u32 {
        assert(hits.len <= hits.items.len);
        assert(reach >= 0);
        var nearest: ?u32 = null;
        var nearest_away: i32 = reach;
        for (hits.items[0..hits.len]) |hit| {
            const away = hit.away(x, y);
            if (away <= nearest_away) {
                // The first of two as near wins: no later one replaces it
                if (nearest == null or away < nearest_away) nearest = hit.target;
                nearest_away = away;
            }
        }
        return nearest;
    }
};

test "a tap between two references opens the one it's nearer, or the one it's on" {
    var hits = Hits{};
    const reach = 10;
    // One line's mark, and the next line's just below it
    hits.add(.{ .x = 100, .y = 200, .w = 20, .h = 40, .target = 1 });
    hits.add(.{ .x = 100, .y = 245, .w = 20, .h = 40, .target = 2 });
    try std.testing.expectEqual(@as(u32, 1), hits.find(110, 239, reach).?); // On the first
    try std.testing.expectEqual(@as(u32, 2), hits.find(110, 245, reach).?); // On the second
    try std.testing.expectEqual(@as(u32, 1), hits.find(110, 241, reach).?); // Nearer it
    try std.testing.expectEqual(@as(u32, 2), hits.find(110, 244, reach).?);
    try std.testing.expectEqual(@as(u32, 2), hits.find(110, 240 + 4 + reach, reach).?);
}

test "tap near a reference finds it" {
    var hits = Hits{};
    hits.add(.{ .x = 100, .y = 200, .w = 20, .h = 40, .target = 7 });
    // Within the reach round it, and just past it
    const reach = 10;
    try std.testing.expectEqual(@as(u32, 7), hits.find(100 - reach, 200 - reach, reach).?);
    try std.testing.expect(hits.find(100 - reach - 1, 200, reach) == null);
    try std.testing.expect(hits.find(300, 200, reach) == null);
}

/// Where layout gets the font for a weight, slant and size. Without one, every
/// word uses the base font.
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
    faces: ?Faces = null,
    images: ?Images = null,
    margin_x: i32,
    margin_top: i32,
    margin_bottom: i32,
    indent: f32,
    underline: Underline,
    marks: []const book_model.Mark = &.{},
    justify: bool = true,
    bold_starts: bool = false, // The first half of each word's letters in bold, to lead the eye
    hyphenator: ?*const hyphen.Hyphenator = null, // The book's language, when known
    // A page ends here at the latest, so a page can be made to break exactly where
    // another page is known to start
    stop: ?book_model.Pos = null,
};

/// Whether `para`, `byte` has reached the stop position.
fn at_stop(layout: *const Layout, para: u32, byte: u32) bool {
    const stop = layout.stop orelse return false;
    const here = book_model.Pos{ .para = para, .byte = byte };
    return !here.is_before(stop);
}

const Link = book_model.Link;

/// Whether `link` refers to a note.
fn is_reference(link: Link, paras: []const Paragraph) bool {
    if (link.start >= link.end) return false; // A book's empty link: nothing to tap
    assert(link.target < paras.len); // A book's links point at its paragraphs
    return paras[link.target].note_start;
}

fn face(layout: *const Layout, base: *Font, bold: bool, italic: bool, size: u8) !*Font {
    assert(size < book_model.size_scales.len); // The model snaps sizes to these steps
    const faces = layout.faces orelse return base;
    return faces.pick(faces.ctx, bold, italic, size);
}

/// How many bytes of `word` are set bold with bold word starts: anything before its
/// first letter, then half its letters and digits (one for words of up to three),
/// rounded up, each with the accents written after it.
pub fn bold_start(word: []const u8) u32 {
    var letters: u32 = 0;
    var at: u32 = 0;
    while (at < word.len) {
        const character = unicode.character_at(word, at) orelse return 0; // Not text: none bold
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
        const character = unicode.character_at(word, end).?; // Read whole above
        if (unicode.is_letter_or_number(character.cp)) seen += 1;
        end += character.len;
    }
    // With the accents on its last letter, written apart (e and a combining acute for é)
    while (end < word.len) {
        const character = unicode.character_at(word, end).?;
        if (!unicode.is_combining(character.cp)) break;
        end += character.len;
    }
    assert(seen == want);
    assert(end <= word.len);
    return end;
}

/// The paragraph whose words are being set, and what they're set by.
const Source = struct {
    layout: *const Layout,
    font: *Font, // The base font, which sets every word when the layout has no faces
    paras: []const Paragraph,
    para_index: u32,

    fn paragraph(s: *const Source) *const Paragraph {
        const para = &s.paras[s.para_index];
        assert(para.image == null); // Only text is set in words
        return para;
    }

    /// The font of the text at byte `at`, as if it stood on its line and had no bold
    /// start: its paragraph's look, and any run it's in. What a hyphen after it is set in.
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

    /// Where the bold start of the word round byte `at` ends: `at` or before it when
    /// bold word starts are off, or it all came earlier. Counted from the whole word,
    /// between its spaces, so one broken across lines is as bold as it is unbroken.
    fn bold_end(s: *const Source, at: u32) u32 {
        if (!s.layout.bold_starts) return 0;
        const text = s.paragraph().text;
        assert(at < text.len);
        var begin = at;
        while (begin > 0 and text[begin - 1] != ' ' and text[begin - 1] != '\n') begin -= 1;
        const end = fill_line_word_end(text, at, @intCast(text.len));
        const bold_bytes = bold_start(text[begin..end]);
        assert(begin + bold_bytes <= end);
        return begin + bold_bytes;
    }
};

/// Part of a word set in one way: its text, a slice of the paragraph's, that in
/// capitals (good until the next piece), or what its markup shows there
/// (`book_model.Insert`), and the font and level it's in.
const Piece = struct {
    text: []const u8,
    bytes: u32, // The paragraph's own it stands for: none for what its markup shows
    font: *Font,
    level: book_model.Level,
    target: ?u32, // The note it refers to, if it's a note's mark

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
    at: u32, // Where the next piece of text starts
    end: u32,
    bold_end: u32,
    insert: u32, // The next of the paragraph's inserts
    run: u32 = 0, // The first of its runs, and of its links, not passed yet
    link: u32 = 0,
    capitals: [capitals_bytes_max]u8 = undefined, // The last piece's, if set in them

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
            assert(insert.at >= p.at); // In order, and text stops at each
            const here = insert.at == p.at and (p.at < p.end or insert.side == .after);
            if (here) {
                p.insert += 1;
                // Like the character it's beside
                var piece = try p.styled(if (insert.side == .before) p.at else p.at - 1);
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
        var level: book_model.Level = .base;
        while (p.run < para.runs.len and para.runs[p.run].end <= at) p.run += 1;
        for (para.runs[p.run..]) |run| {
            if (at < run.start) {
                end = @min(end, run.start);
                break; // They're in order, by where they start
            }
            if (at >= run.end) continue;
            end = @min(end, run.end);
            bold = run.bold orelse bold;
            italic = run.italic orelse italic;
            small_caps = run.small_caps orelse small_caps;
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
                break; // As the runs are
            }
            if (!is_reference(link, source.paras) or at >= link.end) continue;
            end = @min(end, link.end);
            target = link.target;
            level = .raised; // A note's mark, whether its markup raises it or not
        }
        assert(end > at);
        const cased: Cased = if (small_caps)
            p.in_capitals(at, end)
        else
            .{ .text = para.text[at..end], .bytes = end - at, .small = false };
        // A step smaller off its line, or as a small capital; the smallest text has none
        // to go
        const smaller = level != .base or cased.small;
        const size = if (smaller) para.look.size -| 1 else para.look.size;
        return .{
            .text = cased.text,
            .bytes = cased.bytes,
            .font = try face(source.layout, source.font, bold, italic, size),
            .level = level,
            .target = target,
        };
    }

    /// Text as it's shown, `small` for small capitals, and the paragraph's bytes it is.
    const Cased = struct { text: []const u8, bytes: u32, small: bool };

    /// The text from byte `at`, to `end` at most, as small capitals have it (CSS Fonts 3,
    /// 6.6): its small letters as capitals, or those that have none as they are, whichever
    /// it starts with, an accent written apart going with its letter.
    fn in_capitals(p: *Pieces, at: u32, end: u32) Cased {
        assert(at < end);
        const text = p.source.paragraph().text[at..end];
        var it: unicode.Characters = .{ .text = text };
        var small: ?bool = null;
        var bytes: u32 = 0;
        var used: u32 = 0;
        while (it.next()) |character| {
            const upper = unicode.uppercase(character.cp);
            const is_small = upper != character.cp;
            if (small == null) small = is_small;
            if (is_small != small.? and !unicode.is_combining(character.cp)) break;
            var encoded: [4]u8 = undefined; // UTF-8's longest
            const length = std.unicode.utf8Encode(upper, &encoded) catch |err| switch (err) {
                // Decoded from the paragraph's text, or its capital: neither can be
                error.Utf8CannotEncodeSurrogateHalf, error.CodepointTooLarge => unreachable,
            };
            if (used + length > p.capitals.len) break;
            @memcpy(p.capitals[used..][0..length], encoded[0..length]);
            used += length;
            bytes = it.at;
        }
        assert(bytes > 0); // The first fits
        return .{ .text = p.capitals[0..used], .bytes = bytes, .small = small.? };
    }
};

/// The width of the word at bytes `start` to `end`, all its pieces side by side.
fn word_width(source: *const Source, start: u32, end: u32) !f32 {
    var pieces: Pieces = .init(source, start, end);
    var width: f32 = 0;
    // Bounded: each piece moves on through the word, or its inserts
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
    var pieces: Pieces = .init(source, start, end);
    var pen = x;
    while (try pieces.next()) |piece| {
        try piece.font.draw(page, pen, place.baseline + piece.drop(line_height), piece.text);
        const width = try piece.font.measure(piece.text);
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

/// A picture's size on the page, in pixels.
pub const PictureSize = struct { width: i32, height: i32 };

/// A picture's size on the page: as large as fits in the whole pixels of `width_max`
/// by `height_max`, but at most `picture_scale_max` times its own size, so small
/// ornaments don't turn into blocks: fitted (gfx/rows.zig `fitted`) into the box those
/// two bounds make.
pub fn image_size(picture: book_model.Image, width_max: f32, height_max: f32) PictureSize {
    assert(width_max > 0);
    assert(height_max > 0);
    // The book readers keep only pictures with a size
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

/// The most times its own size a picture is drawn at.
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

/// Where a picture `width` wide starts: centred in the text column.
fn picture_left(layout: *const Layout, line_width: f32, width: i32) u32 {
    assert(line_width > 0);
    assert(width > 0);
    return @intCast(layout.margin_x + @divTrunc(@as(i32, @intFromFloat(line_width)) - width, 2));
}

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
    if (target) |page| @memset(page.buf, 0xff);
    const next = try layout_page_paragraphs(font, target, geometry, paras, start, layout, hits);
    // A page never ends before it starts
    assert(next.para >= start.para);
    if (next.para == start.para) assert(next.byte >= start.byte);
    return next;
}

/// Sets paragraphs from `start` until the page is full, or the stop or the end is
/// reached, and returns where that is.
fn layout_page_paragraphs(
    font: *Font,
    target: ?Page,
    geometry: Page,
    paras: []const Paragraph,
    start: book_model.Pos,
    layout: *const Layout,
    hits: ?*Hits,
) !book_model.Pos {
    const line_width: f32 = @floatFromInt(@as(i32, @intCast(geometry.width)) - 2 * layout.margin_x);
    const bottom = @as(i32, @intCast(geometry.height)) - layout.margin_bottom;
    // The page leaves room for text: these come from our own settings
    assert(line_width > 0);
    assert(bottom > layout.margin_top);
    var top = layout.margin_top; // Top of the next line
    var pos = start;
    // Whether anything with ink is on the page: a blank line alone doesn't make a page
    // another must break after, nor push a picture that opens it off it
    var inked = false;
    // A page the book starts, its blank lines its own spacing; on any other, a blank
    // line before anything inked (a chapter's spacer spilt over) takes no room
    const opened_by_book = start.byte == 0 and paras[start.para].page_start;

    while (pos.para < paras.len) : ({
        pos.para += 1;
        pos.byte = 0;
    }) {
        if (at_stop(layout, @intCast(pos.para), @intCast(pos.byte))) return pos;
        const para = &paras[pos.para];
        if (!para.flows()) continue; // A note opens in its panel, not in the text
        // One the book starts a page with does, unless nothing's been set on this one
        if (para.page_start and inked) {
            return .{ .para = pos.para, .byte = 0 };
        }
        if (!inked and !opened_by_book and para.image == null and book_model.is_blank(para.text)) {
            continue;
        }
        if (para.image) |picture| {
            const size = image_size(picture, line_width, @floatFromInt(bottom - layout.margin_top));
            // A picture never splits: it starts the next page unless it opens this one
            if (top + size.height > bottom + font.ascent and inked) {
                return .{ .para = pos.para, .byte = 0 };
            }
            if (target) |page| {
                const index: u32 = @intCast(pos.para);
                draw_picture(page, layout, picture, line_width, size, top, index, hits);
            }
            top += size.height + @divTrunc(font.line_height, picture_gap_parts);
            inked = true;
            continue;
        }
        const placed = try layout_page_lines(&.{
            .source = .{
                .layout = layout,
                .font = font,
                .paras = paras,
                .para_index = @intCast(pos.para),
            },
            .target = target,
            .byte = @intCast(pos.byte),
            .hits = hits,
            .line_width = line_width,
            .bottom = bottom,
        }, &top);
        if (placed) |byte| return .{ .para = pos.para, .byte = byte };
        if (!book_model.is_blank(para.text)) inked = true;
    }
    return pos;
}

/// What setting one paragraph's lines needs to know about the page.
const Lines = struct {
    source: Source,
    target: ?Page,
    byte: u32, // Where in the paragraph to start
    hits: ?*Hits,
    line_width: f32,
    bottom: i32,
};

/// Sets the lines of one paragraph from `lines.byte`, moving `top` down past them. Null
/// when all of it fit; else the byte the next page starts at.
fn layout_page_lines(lines: *const Lines, top: *i32) !?u32 {
    const source = &lines.source;
    const layout = source.layout;
    const para = source.paragraph();
    assert(para.flows());
    const look = para.look;
    const font = source.font;
    // Sets the line height
    const paragraph_font = try face(layout, font, look.bold, look.italic, look.size);
    const style = ParagraphStyle.of(para, layout);
    const space = try paragraph_font.measure(" ");
    const text = para.text;
    const sides: Sides = .of(&look, font, lines.line_width);
    const inset = try list_inset(font, para.list_depth, lines.line_width);
    const text_left = sides.left + inset.text;
    var marker = try PlacedMarker.of(para, lines.byte, paragraph_font, inset);
    var at = lines.byte;
    var indent: f32 = if (marker) |m|
        m.text_start - inset.text
    else if (at == 0 and style.indented) layout.indent else 0;
    // Space above, below something: a carried-over blank line took no room, so only
    // the book's own spacing on a page it starts is above a title here
    if (at == 0 and top.* > layout.margin_top) top.* += space_lines(look.space_before, font);

    while (at < text.len) {
        while (at < text.len and (text[at] == ' ' or text[at] == '\n')) at += 1;
        if (at >= text.len) break;
        if (at_stop(layout, source.para_index, at)) return at;
        const avail = lines.line_width - text_left - sides.right - indent;
        const line = try fill_line_to_stop(source, at, avail, style.plain, space);
        const baseline = top.* + paragraph_font.ascent;
        if (baseline > lines.bottom) return at; // The page is full
        const gap = line_gap(&line, style.justify, avail, space);
        const used = line.width() + gap * @as(f32, @floatFromInt(line.gaps()));
        const left = line_left(layout, look.alignment, text_left + indent, avail, used);
        if (lines.target) |page| {
            if (marker) |*m| {
                const x = @as(f32, @floatFromInt(layout.margin_x)) + sides.left + m.start;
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
        top.* += paragraph_font.line_height;
        assert(line.next > at); // Every line moves on
        at = line.next;
        indent = if (line.ends_para and style.indented) layout.indent else 0;
        marker = null; // On the first line only
    }
    top.* += space_lines(look.space_after, font);
    return null;
}

/// How far in from the text's edges the book sets a paragraph, a letter or verse say, in
/// pixels: its ems those of the reader's own text.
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

/// How far in a list's text is set from the text's edge, and how far the list it's
/// inside is: its marker stands between them. A longer one moves the text over, to
/// `text_max` at most.
const Inset = struct { outer: f32, text: f32, text_max: f32 };

/// The inset of text `depth` lists deep: each list takes room for a two-figure number,
/// its full stop and a space, so the text of a list's items lines up past ninety-nine.
fn list_inset(font: *Font, depth: u8, line_width: f32) !Inset {
    assert(line_width > 0);
    if (depth == 0) return .{ .outer = 0, .text = 0, .text_max = 0 };
    const step = try font.measure("00. ");
    const inset_max = line_width / list_inset_parts;
    const deep: f32 = @floatFromInt(depth);
    const inset: Inset = .{
        .outer = @min(step * (deep - 1), inset_max),
        .text = @min(step * deep, inset_max),
        .text_max = inset_max * 2, // As much again for a marker
    };
    assert(inset.outer <= inset.text);
    return inset;
}

/// A list's marker on its item's first line, and where it's drawn, from the text's edge:
/// against the item's text, or from the outer list's when it takes more room than that;
/// one with more than there is starts out in the margin, as CSS's outside markers do.
const PlacedMarker = struct {
    buffer: [list_marker.bytes_max]u8,
    length: u32,
    start: f32,
    text_start: f32, // Where the item's first line starts, a space after it

    /// The marker of `para`, set from byte `from` on, or null: it has none, or its first
    /// line is on the page before.
    fn of(para: *const Paragraph, from: u32, font: *Font, inset: Inset) !?PlacedMarker {
        const marker = para.marker orelse return null;
        if (from > 0) return null;
        var placed: PlacedMarker = undefined;
        const shown = list_marker.write(marker, &placed.buffer);
        // A bullet is written in the module's own memory
        if (shown.ptr != &placed.buffer) @memcpy(placed.buffer[0..shown.len], shown);
        placed.length = @intCast(shown.len);
        const room = try font.measure(shown) + try font.measure(" ");
        placed.start = @min(@max(inset.text - room, inset.outer), inset.text_max - room);
        // `start` plus `room` may round to just past the most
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

/// The space between a line's words: justified lines spread them, up to a limit;
/// others keep a space.
/// How far a justified line's spaces stretch, as many spaces wide at most: a line
/// with too few words to fill it stays a little short, rather than full of holes.
const justify_stretch_max = 2.5;

fn line_gap(line: *const Line, justify: bool, avail: f32, space: f32) f32 {
    assert(line.count > 0);
    assert(avail > 0);
    // Only the spaces between words stretch: pieces a line broke between with none
    // (after a hyphen, between ideographs) stay together
    const gaps = line.gaps();
    if (justify and !line.ends_para and gaps > 0) {
        const stretched = (avail - line.width()) / @as(f32, @floatFromInt(gaps));
        return @min(stretched, space * justify_stretch_max);
    }
    return space;
}

/// Where a line `used` wide starts, by its paragraph's alignment.
fn line_left(
    layout: *const Layout,
    alignment: book_model.Look.Alignment,
    indent: f32,
    avail: f32,
    used: f32,
) f32 {
    assert(indent >= 0);
    assert(avail > 0);
    return @as(f32, @floatFromInt(layout.margin_x)) + indent + switch (alignment) {
        .center => @max(avail - used, 0) / 2,
        .right => @max(avail - used, 0),
        .auto, .left, .justify => 0,
    };
}

/// How a paragraph's lines are set: `plain` body text may be hyphenated, and is
/// `indented` outside a list, whose text its marker sets apart; `justify`ed lines are
/// spread to the margins.
const ParagraphStyle = struct {
    plain: bool,
    indented: bool,
    justify: bool,

    fn of(para: *const Paragraph, layout: *const Layout) ParagraphStyle {
        const look = para.look;
        const body_size = look.size == book_model.normal_size and !look.heading;
        const alignment = look.alignment;
        // Headings and centred lines aren't body text
        const plain = body_size and
            (alignment == .auto or alignment == .justify or alignment == .left);
        const style = ParagraphStyle{
            .plain = plain,
            .indented = plain and para.list_depth == 0,
            // Only body text is justified, unless the book asks for it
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

/// The line from byte `from` as it falls without a stop, unless its words run past the
/// stop: only then is it cut there, set like a paragraph's last line. A stop where a
/// page breaks anyway so leaves every line as it was, justified and hyphenated.
fn fill_line_to_stop(
    source: *const Source,
    from: u32,
    avail: f32,
    plain: bool,
    space: f32,
) !Line {
    const para = source.paragraph();
    const text_end: u32 = @intCast(para.text.len);
    const line = try fill_line(source, from, text_end, avail, plain, space);
    const stop = source.layout.stop orelse return line;
    // A stop before this line would have ended the page before it
    assert(stop.para >= source.para_index);
    if (stop.para > source.para_index) return line;
    assert(stop.byte > from);
    if (line.words_end(para.text) <= stop.byte) return line;
    return fill_line(source, from, stop.byte, avail, plain, space);
}

/// The words of one line, as measured, and where the next line starts. A word here is
/// what lies between two places a line may break (text/line_break.zig): a whole word,
/// or a part of one a line may end after (a hyphenated compound's, an ideograph), whose
/// next part is `spaced` false, set against it with no space between.
const Line = struct {
    words: [max_words][]const u8 = undefined,
    widths: [max_words]f32 = undefined,
    /// Per word: a space comes before it, after the word before; never the first's.
    spaced: [max_words]bool = undefined,
    count: u32 = 0,
    next: u32 = 0, // Where the next line starts, in the paragraph's text
    ends_para: bool = false, // Set like a paragraph's last line: not spread
    /// The last word is a broken word's first part, its hyphen this far on from the
    /// part's start: the part's width, measured as the line was laid out.
    hyphen_at: ?f32 = null,

    fn add(
        line: *Line,
        word: []const u8,
        measured: f32,
        spaced: bool,
    ) void {
        assert(line.count < max_words);
        assert(line.hyphen_at == null); // A broken word ends its line
        if (line.count == 0) assert(!spaced); // Nothing before the first
        line.spaced[line.count] = spaced;
        line.words[line.count] = word;
        line.widths[line.count] = measured;
        line.count += 1;
    }

    /// Where the line's last word, or the part of it on this line, ends in `text`.
    fn words_end(line: *const Line, text: []const u8) u32 {
        assert(line.count > 0);
        const last = line.words[line.count - 1];
        const end = offset_in(text, last) + @as(u32, @intCast(last.len));
        assert(end <= text.len);
        return end;
    }

    /// The line ending at `at` after its last word, `room_left` wide left beside it: a
    /// word that ends with a soft hyphen, where Unicode lets a line break (UAX #14, 5.3,
    /// SHY), shows a hyphen there, its width taken from the room; a word whose hyphen
    /// doesn't fit goes on the next line, the line ending before it. Returns where the
    /// next line starts.
    fn end_at_soft_hyphen(line: *Line, source: *const Source, at: u32, room_left: f32) !u32 {
        assert(line.count > 0);
        assert(line.hyphen_at == null);
        const index = line.count - 1;
        const last = line.words[index];
        if (!std.mem.endsWith(u8, last, soft_hyphen)) return at;
        const start = offset_in(source.paragraph().text, last);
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
        assert(count < @max(line.count, 1)); // Never before the first
        return count;
    }

    /// The gap after word `index`: `gap` where a space follows it, none where the next
    /// word is set against it or it's the last.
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

/// The words from byte `from` that fit in `avail`, each what lies between two places
/// a line may break (text/line_break.zig, UAX #14): a line ends at the last that fits,
/// and must at a line break or `limit`. The word that doesn't fit is hyphenated if part
/// of it fits (in plain text), else left for the next line; a word wider than a whole
/// line (a long URL) is cut.
fn fill_line(
    source: *const Source,
    from: u32,
    limit: u32,
    avail: f32,
    plain: bool,
    space: f32,
) !Line {
    assert(from < limit);
    assert(avail > 0); // A cut word keeps at least a letter
    const text = source.paragraph().text;
    var line = Line{};
    var used: f32 = 0;
    var at = from;
    var spaced = false; // The word before ended at a space
    var breaks: line_break.Breaks = .init(text[from..limit]);
    while (line.count < max_words) {
        // `limit` is the last place, so one is left while `at` is before it
        const place = breaks.next().?;
        const end = from + place.at;
        assert(end > at);
        assert(end <= limit);
        const word_end = drawn_end(text, at, end);
        const word = text[at..word_end];
        const measured = try word_width(source, at, word_end);
        if (line.count == 0 and measured > avail) {
            const cut = try word_cut(source, at, word_end, avail);
            line.add(text[at..cut], try word_width(source, at, cut), false);
            at = cut;
            break;
        }
        const gap: f32 = if (spaced) space else 0;
        if (line.count > 0 and used + gap + measured > avail) {
            // Rather than leave a hole, take as much of the word as fits
            const room = avail - used - gap;
            if (plain and room > space) {
                if (try hyphenated(source, at, word_end, room)) |broken| {
                    line.add(word[0..broken.at], broken.width, spaced);
                    at += broken.at;
                    if (broken.hyphen) line.hyphen_at = broken.part_width;
                    break;
                }
            }
            at = try line.end_at_soft_hyphen(source, at, avail - used);
            break;
        }
        line.add(word, measured, spaced);
        used += gap + measured;
        spaced = end > at + word.len; // Spaces or a line break after it
        at = end;
        // A line break, the paragraph's end, or the stop: the line's last
        if (place.mandatory) {
            line.ends_para = true;
            break;
        }
    }
    line.next = at;
    assert(line.count > 0);
    return line;
}

/// Where the word of `text` from `start` to the place a line may break at `end` ends:
/// before the spaces and line break it ends with, which a line never draws.
fn drawn_end(text: []const u8, start: u32, end: u32) u32 {
    assert(start < end);
    assert(end <= text.len);
    var last = end;
    while (last > start + 1 and is_trailing(text[last - 1])) last -= 1;
    assert(last > start); // A word starts with what isn't a space (`layout_page_lines`)
    return last;
}

/// U+00AD SOFT HYPHEN, in UTF-8: drawn as a hyphen only where a line breaks at it.
const soft_hyphen = "\u{00ad}";

/// Whether `byte` is a space or a line break, which a word ends with but never draws.
fn is_trailing(byte: u8) bool {
    return byte == ' ' or byte == '\n' or byte == '\r';
}

/// Where the word from byte `start` ends: at a space, a line break, `limit` or the
/// text's end.
fn fill_line_word_end(text: []const u8, start: u32, limit: u32) u32 {
    assert(start < text.len);
    assert(start < limit);
    var end = start;
    while (end < limit and end < text.len) : (end += 1) {
        if (text[end] == ' ' or text[end] == '\n') break;
    }
    assert(end <= text.len);
    return end;
}

/// The longest first part of the word at bytes `start` to `end` (by its hyphenation
/// points) that fits in `room`, with its width, the hyphen included where one is drawn,
/// and without it.
fn hyphenated(
    source: *const Source,
    start: u32,
    end: u32,
    room: f32,
) !?struct { at: u32, hyphen: bool, width: f32, part_width: f32 } {
    assert(room > 0);
    var found: [hyphen.breaks_max]hyphen.Break = undefined;
    const word = source.paragraph().text[start..end];
    const breaks = hyphen.breaks(source.layout.hyphenator, word, &found);
    const hyphen_font = try source.text_font(start);
    var index = breaks.len;
    while (index > 0) {
        index -= 1;
        const candidate = breaks[index];
        assert(candidate.at < word.len); // A part of the word, never all of it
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
    gap: f32, // Between words
    paragraph_font: *Font, // The paragraph's font, which sets the line height
    hits: ?*Hits,
};

/// Draws a line's words from `left`, `gap` apart: a highlight's line under them,
/// their tap areas, and the hyphen of a broken word.
fn draw_line(
    page: Page,
    source: *const Source,
    line: *const Line,
    place: *const LinePlace,
) !void {
    assert(line.count > 0);
    const layout = source.layout;
    const para_index = source.para_index;
    const para = source.paragraph();
    const paragraph_font = place.paragraph_font;
    var x = place.left;
    for (0..line.count) |word_index| {
        const word = line.words[word_index];
        const measured = line.widths[word_index];
        const word_start = offset_in(para.text, word);
        const word_end: u32 = @intCast(word_start + word.len);
        const line_top = place.baseline - paragraph_font.ascent;
        if (is_marked(layout.marks, para_index, word_start, word_end)) {
            // Reaches into the gap only when the next word is marked too, so a marked
            // phrase reads as one line and nothing past its last word is underlined
            const joined = word_index + 1 < line.count and
                word_marked(layout.marks, para.text, para_index, line.words[word_index + 1]);
            const after = line.gap_after(@intCast(word_index), place.gap);
            const mark_width: u32 = @intFromFloat(if (joined) measured + after else measured);
            // The line sits within its line's height, above the next line's words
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
            .start = word_start,
            .end = word_end,
        });
        try draw_word(page, source, word_start, word_end, x, place);
        // A broken word's hyphen, after its last letter
        if (word_index + 1 == line.count) {
            if (line.hyphen_at) |at| {
                const hyphen_font = try source.text_font(word_start);
                try hyphen_font.draw(page, x + at, place.baseline, "-");
            }
        }
        x += measured + line.gap_after(@intCast(word_index), place.gap);
    }
}

/// Where `word`, a slice of `text`, starts in it.
fn offset_in(text: []const u8, word: []const u8) u32 {
    assert(@intFromPtr(word.ptr) >= @intFromPtr(text.ptr));
    const start = @intFromPtr(word.ptr) - @intFromPtr(text.ptr);
    assert(start + word.len <= text.len);
    return @intCast(start);
}

/// Whether a highlight covers any of `word`, a slice of paragraph `para_index`'s `text`.
fn word_marked(
    marks: []const book_model.Mark,
    text: []const u8,
    para_index: u32,
    word: []const u8,
) bool {
    const start = offset_in(text, word);
    return is_marked(marks, para_index, start, start + @as(u32, @intCast(word.len)));
}

fn draw_picture(
    page: Page,
    layout: *const Layout,
    picture: book_model.Image,
    line_width: f32,
    size: PictureSize,
    top: i32,
    para_index: u32,
    hits: ?*Hits,
) void {
    assert(size.width > 0);
    assert(size.height > 0);
    const x = picture_left(layout, line_width, size.width);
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
        if (is_marked(layout.marks, para_index, word.start, word.end)) {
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
            .box_is_line = false, // Its font's size: a letter's tail may reach past it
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
    assert(page.buf.len > 0); // Drawn into, unlike a page only measured
    assert(page.width <= page.stride);
    return layout_page(font, page, page, paras, start, layout, hits);
}

/// Hard black and white, for waveforms that cannot show gray: darker than half way is
/// black.
pub fn threshold(src: []const u8, dst: []u8) void {
    assert(src.len == dst.len);
    const half_way = 0x80;
    for (src, dst) |s, *d| d.* = if (s < half_way) 0x00 else 0xff;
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
    // An accent written apart from its letter stays with it
    const apart = "ope\u{301}ra";
    try std.testing.expectEqualStrings("ope\u{301}", apart[0..bold_start(apart)]);
    const greek = "\u{3b1}\u{3bb}\u{3c6}\u{3b1}"; // Letters in any script
    try std.testing.expectEqualStrings("\u{3b1}\u{3bb}", greek[0..bold_start(greek)]);
}

/// The highlight line the tests' pages draw.
const test_underline: Underline = .{ .thick_px = 5, .above_foot_px = 10 };

/// One page drawn from `start` on a fresh page, its words' places and where it ends.
const TestPage = struct {
    pixels: [test_width * test_height]u8 = undefined,
    hits: Hits = .{},
    next: book_model.Pos = .{},

    // Not a size: a test page's, any size holding the few lines set in it will do
    const test_width = 600;
    // Not a size: as wide
    const test_height = 420;

    fn draw(
        out: *TestPage,
        font: *Font,
        paras: []const Paragraph,
        start: book_model.Pos,
        layout: Layout,
    ) !void {
        const page = Page{
            .buf = &out.pixels,
            .width = test_width,
            .height = test_height,
            .stride = test_width,
        };
        out.hits.clear();
        out.next = try render_page(font, page, paras, start, &layout, &out.hits);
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

test "a stop at a page's own end draws that page exactly as it falls without one" {
    // Saved page breaks are drawn with the next page's start as the stop, so a page
    // whose break fell naturally must keep its justified last line and its hyphen
    var font = try Font.init(@embedFile("../testdata/fonts/Go-Regular.ttf"), 30, 1.2);
    var english = try hyphen.Hyphenator.init(std.testing.allocator, .english);
    defer english.deinit();
    const paras = [_]Paragraph{
        .{ .text = test_text ++ " " ++ test_text },
        .{ .text = test_text },
    };
    const plain = Layout{
        .margin_x = 40,
        .margin_top = 30,
        .margin_bottom = 30,
        .indent = 40,
        .underline = test_underline,
        .hyphenator = &english,
    };
    const free = try std.testing.allocator.create(TestPage);
    defer std.testing.allocator.destroy(free);
    free.* = .{};
    const stopped = try std.testing.allocator.create(TestPage);
    defer std.testing.allocator.destroy(stopped);
    stopped.* = .{};
    var start = book_model.Pos{};
    var broken_words: u32 = 0; // Pages that end inside a word, hyphenated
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
            if (paras[next.para].text[next.byte - 1] != ' ') broken_words += 1;
        }
        start = next;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(mid_paragraph > 0);
    try std.testing.expect(broken_words > 0);
}

test "a stop inside a page ends it exactly there, the lines above as they were" {
    // The pages before a reader's place are laid out to end at it, which is rarely
    // where a page would break; drawn with that stop, the page shows nothing past it
    var font = try Font.init(@embedFile("../testdata/fonts/Go-Regular.ttf"), 30, 1.2);
    var english = try hyphen.Hyphenator.init(std.testing.allocator, .english);
    defer english.deinit();
    const paras = [_]Paragraph{.{ .text = test_text }};
    const plain = Layout{
        .margin_x = 40,
        .margin_top = 30,
        .margin_bottom = 30,
        .indent = 40,
        .underline = test_underline,
        .hyphenator = &english,
    };
    const free = try std.testing.allocator.create(TestPage);
    defer std.testing.allocator.destroy(free);
    free.* = .{};
    const stopped = try std.testing.allocator.create(TestPage);
    defer std.testing.allocator.destroy(stopped);
    stopped.* = .{};
    try free.draw(&font, &paras, .{}, plain);
    const count = free.hits.word_count;
    try std.testing.expect(count > 8);
    const middle = free.hits.words[count / 2];
    // At a word's start, and inside a word
    for ([_]u32{ middle.start, middle.start + 3 }) |byte| {
        var with_stop = plain;
        with_stop.stop = .{ .para = 0, .byte = byte };
        try stopped.draw(&font, &paras, .{}, with_stop);
        try std.testing.expectEqual(book_model.Pos{ .para = 0, .byte = byte }, stopped.next);
        const words = stopped.hits.words[0..stopped.hits.word_count];
        try std.testing.expect(words.len > 0);
        for (words) |word| try std.testing.expect(word.end <= byte);
        // Every line above the stop's is drawn as on the page without it
        for (words, free.hits.words[0..words.len]) |word, free_word| {
            if (word.y < middle.y) try std.testing.expectEqual(free_word, word);
        }
    }
}

test "a highlight's line spans the gap between its words, and none after its last" {
    var font = try Font.init(@embedFile("../testdata/fonts/Go-Regular.ttf"), 30, 1.2);
    const paras = [_]Paragraph{.{ .text = test_text }};
    const out = try std.testing.allocator.create(TestPage);
    defer std.testing.allocator.destroy(out);
    out.* = .{};
    // "Notwithstanding the": its first word alone, then both
    for ([_]u32{ 15, 19 }, [_]u8{ 0xff, 0x00 }) |mark_end, in_gap| {
        const marks = [_]book_model.Mark{.{ .para = 0, .start = 0, .end = mark_end }};
        const layout = Layout{
            .margin_x = 40,
            .margin_top = 30,
            .margin_bottom = 30,
            .indent = 0,
            .underline = test_underline,
            .marks = &marks,
        };
        try out.draw(&font, &paras, .{}, layout);
        const first = out.hits.words[0];
        const second = out.hits.words[1];
        try std.testing.expectEqual(@as(u32, 15), first.end);
        try std.testing.expect(second.x > first.x + first.w + 4); // A gap to look into
        const y: u32 = @intCast(first.y + first.h - test_underline.above_foot_px + 2);
        const x: u32 = @intCast(first.x + first.w + 2);
        try std.testing.expectEqual(in_gap, out.pixels[y * TestPage.test_width + x]);
    }
}

test "every note's mark in a word is drawn small and opens its own note" {
    var font = try Font.init(@embedFile("../testdata/fonts/Go-Regular.ttf"), 30, 1.2);
    // "word12": two references in one word, as a book may run them together
    const links = [_]Link{
        .{ .start = 12, .end = 13, .target = 1 },
        .{ .start = 13, .end = 14, .target = 2 },
    };
    const paras = [_]Paragraph{
        .{ .text = "A noted word12 here.", .links = &links },
        .{ .text = "The first note.", .note = true, .note_start = true },
        .{ .text = "The second note.", .note = true, .note_start = true },
    };
    const out = try std.testing.allocator.create(TestPage);
    defer std.testing.allocator.destroy(out);
    out.* = .{};
    const layout = Layout{
        .margin_x = 40,
        .margin_top = 30,
        .margin_bottom = 30,
        .indent = 0,
        .underline = test_underline,
    };
    try out.draw(&font, &paras, .{}, layout);
    try std.testing.expectEqual(@as(u32, 2), out.hits.len);
    const first = out.hits.items[0];
    const second = out.hits.items[1];
    try std.testing.expectEqual(@as(u32, 1), first.target);
    try std.testing.expectEqual(@as(u32, 2), second.target);
    try std.testing.expect(second.x >= first.x + first.w); // Side by side, in order
    // Each opens its own note, tapped on its middle
    const y = first.y + @divTrunc(first.h, 2);
    const no_reach = 0;
    const first_x = first.x + @divTrunc(first.w, 2);
    const second_x = second.x + @divTrunc(second.w, 2);
    try std.testing.expectEqual(@as(u32, 1), out.hits.find(first_x, y, no_reach).?);
    try std.testing.expectEqual(@as(u32, 2), out.hits.find(second_x, y, no_reach).?);
}

test "a line ends where Unicode's line breaking allows: after a hyphen or a slash, set close" {
    var regular = try Font.init(@embedFile("../testdata/fonts/Go-Regular.ttf"), 30, 1.2);
    const OneFace = struct {
        fn pick(ctx: *anyopaque, _: bool, _: bool, _: u8) anyerror!*Font {
            return @ptrCast(@alignCast(ctx));
        }
    };
    const layout = Layout{
        .faces = .{ .ctx = &regular, .pick = OneFace.pick },
        .margin_x = 40,
        .margin_top = 30,
        .margin_bottom = 30,
        .indent = 0,
        .underline = test_underline,
    };
    const space = try regular.measure(" ");
    // A compound too long for the line breaks after its hyphen, its parts set close:
    // once a line broke only at spaces, and a compound was hyphenated or cut
    const paras = [_]Paragraph{
        .{ .text = "so well-known" },
        .{ .text = "example.org/some/where" },
        .{ .text = "so lang\u{00ad}uage" },
    };
    const compound: Source =
        .{ .layout = &layout, .font = &regular, .paras = &paras, .para_index = 0 };
    const room = try regular.measure("so well-") + space / 2;
    const line = try fill_line(&compound, 0, 13, room, false, space);
    try std.testing.expectEqual(@as(u32, 2), line.count);
    try std.testing.expectEqualStrings("well-", line.words[1]);
    try std.testing.expect(line.spaced[1]);
    try std.testing.expectEqual(@as(u32, 8), line.next);
    const rest = try fill_line(&compound, 0, 13, 1000, false, space);
    try std.testing.expectEqual(@as(u32, 3), rest.count); // so, well-, known
    try std.testing.expect(!rest.spaced[2]); // Against "well-", no space between
    try std.testing.expectEqual(@as(u32, 1), rest.gaps());
    // A long address breaks after a slash rather than being cut inside a part
    var address = compound;
    address.para_index = 1;
    const to_slash = try regular.measure("example.org/some/") + space / 2;
    const cut = try fill_line(&address, 0, 22, to_slash, false, space);
    try std.testing.expectEqual(@as(u32, 17), cut.next);
    // A word broken at its soft hyphen shows a hyphen there, its width counted
    var soft = compound;
    soft.para_index = 2;
    const to_soft = try regular.measure("so lang-") + space / 2;
    const at_soft = try fill_line(&soft, 0, 13, to_soft, false, space);
    try std.testing.expectEqual(@as(u32, 9), at_soft.next);
    try std.testing.expect(at_soft.hyphen_at != null);
    // Too narrow for its hyphen: the word goes on, the line ends before it
    const no_room = try regular.measure("so lang") + space / 4;
    const before = try fill_line(&soft, 0, 13, no_room, false, space);
    try std.testing.expectEqual(@as(u32, 3), before.next);
    try std.testing.expectEqual(@as(?f32, null), before.hyphen_at);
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
        return .{
            .faces = .{ .ctx = faces, .pick = pick },
            .margin_x = 40,
            .margin_top = 30,
            .margin_bottom = 30,
            .indent = 0,
            .underline = test_underline,
        };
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
        const source: Source = .{
            .layout = &layout,
            .font = &faces.regular,
            .paras = &paras,
            .para_index = para_index,
        };
        // Broken after each of its letters, the two parts hold as many bold letters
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
            // The mark's two letters are in its small face, not the bold one
            const marked: u32 = if (para_index == 2) 2 else 0;
            try std.testing.expectEqual(bold_start(word) - marked, bold_bytes);
        }
    }
}

test "raised and lowered text, and what markup shows beside it, are measured as drawn" {
    var faces: TestFaces = try .init();
    const layout = faces.layout();
    // "“x²” is", its marks and its fraction's bar beside the text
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
    const source: Source =
        .{ .layout = &layout, .font = &faces.regular, .paras = &paras, .para_index = 0 };
    var pieces: Pieces = .init(&source, 0, 3);
    const want = [_]struct { []const u8, book_model.Level }{
        .{ "\u{201c}", .base },
        .{ "x", .base },
        .{ "2", .raised },
        .{ "i", .lowered },
        .{ "\u{201d}", .lowered }, // Like the character it closes after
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
    // Each side's mark is with its own word: the bracket opens the next
    var following: Pieces = .init(&source, 4, 6);
    try std.testing.expectEqualStrings("(", (try following.next()).?.text);
    try std.testing.expectEqualStrings("is", (try following.next()).?.text);
    // Cut where there's room for its first letter only, or for none
    const quote_and_x = try faces.regular.measure("\u{201c}") + try faces.regular.measure("x");
    try std.testing.expectEqual(@as(u32, 1), try word_cut(&source, 0, 3, quote_and_x + 1));
    try std.testing.expectEqual(@as(u32, 1), try word_cut(&source, 0, 3, 1));
}

test "a list's text is set in, its marker beside its first line, and hidden text nowhere" {
    var faces: TestFaces = try .init();
    const layout = faces.layout();
    const bullet: list_marker.Marker = .{ .style = .bullet, .number = 1 };
    const wide: list_marker.Marker = .{ .style = .decimal, .number = 1234567 };
    // As long as a marker gets, in a heading's size: wider than the line
    const longest: list_marker.Marker = .{ .style = .upper_roman, .number = 3888 };
    const paras = [_]Paragraph{
        .{ .text = "Body." },
        .{ .text = "Item one.", .marker = bullet, .list_depth = 1 },
        .{ .text = "Hidden.", .hidden = true },
        .{ .text = "Its second paragraph.", .list_depth = 1 },
        .{ .text = "Inner.", .marker = bullet, .list_depth = 2 },
        .{ .text = "Far.", .marker = wide, .list_depth = 1 },
        .{ .text = "Deepest.", .list_depth = 200 },
        .{ .text = "Longest.", .marker = longest, .list_depth = 1, .look = .{ .size = 4 } },
    };
    const out = try std.testing.allocator.create(TestPage);
    defer std.testing.allocator.destroy(out);
    out.* = .{};
    try out.draw(&faces.regular, &paras, .{}, layout);
    try std.testing.expectEqual(@as(u32, paras.len), out.next.para);
    var first_x: [paras.len]?i32 = @splat(null);
    for (out.hits.words[0..out.hits.word_count]) |word| {
        if (first_x[word.para] == null) first_x[word.para] = word.x;
    }
    try std.testing.expectEqual(@as(?i32, layout.margin_x), first_x[0]);
    try std.testing.expect(first_x[1].? > layout.margin_x);
    try std.testing.expectEqual(@as(?i32, null), first_x[2]);
    try std.testing.expectEqual(first_x[1], first_x[3]);
    try std.testing.expect(first_x[4].? > first_x[1].?);
    try std.testing.expect(first_x[5].? > first_x[1].?); // Moved over by its long number
    const third = @divTrunc(TestPage.test_width - 2 * layout.margin_x, list_inset_parts);
    try std.testing.expect(first_x[6].? <= layout.margin_x + third);
    try std.testing.expect(first_x[7].? <= layout.margin_x + 2 * third + 1);
    // The bullet is drawn, left of its item's text, and nothing left of the plain part's
    const inked = struct {
        fn left_of(page: *const TestPage, x: i32, para: u32) bool {
            const top = for (page.hits.words[0..page.hits.word_count]) |word| {
                if (word.para == para) break word;
            } else unreachable;
            for (0..@intCast(top.h)) |row| {
                const y = @as(usize, @intCast(top.y)) + row;
                const line = page.pixels[y * TestPage.test_width ..][0..@intCast(x)];
                for (line) |pixel| if (pixel < 0x80) return true;
            }
            return false;
        }
    }.left_of;
    try std.testing.expect(inked(out, first_x[1].?, 1));
    try std.testing.expect(!inked(out, first_x[3].?, 3));
}

test "a blank line carried onto a page takes no room, nor keeps a picture or page off it" {
    // A chapter's last spacer spilt onto a page, then the next chapter: a picture as
    // tall as the text, or a title the book starts a page with
    var font = try Font.init(@embedFile("../testdata/fonts/Go-Regular.ttf"), 30, 1.2);
    var pixels: [1]u8 = undefined;
    const geometry = Page{ .buf = &pixels, .width = 600, .height = 420, .stride = 600 };
    const layout = Layout{
        .margin_x = 40,
        .margin_top = 30,
        .margin_bottom = 30,
        .indent = 40,
        .underline = test_underline,
    };
    const tall: book_model.Image = .{ .data = "", .width = 520, .height = 2000 };
    const spacer: Paragraph = .{ .text = "\u{a0}" };
    const picture = [_]Paragraph{ spacer, .{ .text = "", .image = tall, .page_start = true } };
    const after = try layout_page(&font, null, geometry, &picture, .{}, &layout, null);
    try std.testing.expectEqual(book_model.Pos{ .para = 2, .byte = 0 }, after); // One page
    const title = [_]Paragraph{ spacer, .{ .text = "Two", .page_start = true } };
    const titled = try layout_page(&font, null, geometry, &title, .{}, &layout, null);
    try std.testing.expectEqual(book_model.Pos{ .para = 2, .byte = 0 }, titled);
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
    const source: Source = .{
        .layout = &layout,
        .font = &faces.regular,
        .paras = &paras,
        .para_index = 0,
    };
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
    // Cut after a character of the paragraph's, whatever its capital's bytes
    const cut = try word_cut(&source, 0, text.len, width / 3);
    try std.testing.expect(!unicode.inside_character(text[cut]));
    try std.testing.expect(try word_width(&source, 0, cut) <= width / 3);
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
    const out = try std.testing.allocator.create(TestPage);
    defer std.testing.allocator.destroy(out);
    const line_width = TestPage.test_width - 2 * layout.margin_x;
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
    const style: ParagraphStyle = .of(&heading, &layout);
    try std.testing.expect(!style.plain);
    try std.testing.expect(!style.indented);
    try std.testing.expect(!style.justify);
}
