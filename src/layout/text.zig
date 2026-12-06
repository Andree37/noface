//! Glyph cache and page layout for 8-bit grayscale pages.
const std = @import("std");
const assert = std.debug.assert;
const Font = @import("../gfx/font.zig").Font;
const Page = @import("../gfx/page.zig").Page;
const book_model = @import("../model/book.zig");
const Paragraph = @import("../model/book.zig").Paragraph;
const hyphen = @import("hyphen.zig");
const unicode = @import("../text/unicode.zig");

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
pub const Underline = struct { thick_px: u32, above_foot_px: u32 };

/// The most words on one line.
const max_words = 96;

comptime {
    assert(max_words > 1);
}

fn is_marked(marks: []const book_model.Mark, para: u32, start: u32, end: u32) bool {
    assert(start <= end);
    for (marks) |m| {
        if (m.para == para and start < m.end and end > m.start) return true;
    }
    return false;
}

/// A note mark is raised a line's third above the text's baseline, as a superscript.
const mark_raise_parts = 3;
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

    pub fn clear(h: *Hits) void {
        assert(h.len <= h.items.len);
        assert(h.word_count <= h.words.len);
        assert(h.picture_count <= h.pictures.len);
        h.len = 0;
        h.word_count = 0;
        h.picture_count = 0;
    }

    fn add_picture(h: *Hits, hit: Hit) void {
        assert(h.picture_count <= h.pictures.len);
        assert(hit.w > 0); // `image_size` makes every picture at least a pixel
        assert(hit.h > 0);
        if (h.picture_count == h.pictures.len) return;
        h.pictures[h.picture_count] = hit;
        h.picture_count += 1;
    }

    /// The paragraph of the picture at a point, if there's one there.
    pub fn picture_at(h: *const Hits, x: i32, y: i32) ?u32 {
        assert(h.picture_count <= h.pictures.len);
        for (h.pictures[0..h.picture_count]) |r| {
            if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return r.target;
        }
        return null;
    }

    pub fn add_word(h: *Hits, word: book_model.Word) void {
        assert(h.word_count <= h.words.len);
        assert(word.start <= word.end);
        if (h.word_count == h.words.len) return;
        h.words[h.word_count] = word;
        h.word_count += 1;
    }

    fn add(h: *Hits, hit: Hit) void {
        assert(h.len <= h.items.len);
        assert(hit.w > 0); // A mark is at least a pixel wide, to be found
        if (h.len == h.items.len) return;
        h.items[h.len] = hit;
        h.len += 1;
    }

    /// Finds the reference at a tap, or the nearest within `reach` pixels round it,
    /// with room for how small they are: two marks close together, on one line or one
    /// above the other, each opens its own.
    pub fn find(h: *const Hits, x: i32, y: i32, reach: i32) ?u32 {
        assert(h.len <= h.items.len);
        assert(reach >= 0);
        var nearest: ?u32 = null;
        var nearest_away: i32 = reach;
        for (h.items[0..h.len]) |r| {
            const away = r.away(x, y);
            if (away <= nearest_away) {
                // The first of two as near wins: no later one replaces it
                if (nearest == null or away < nearest_away) nearest = r.target;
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
        w: u32,
        h: u32,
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
    reference: ?*Font = null, // Smaller font for note references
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

/// Whether `link` refers to a note and overlaps `len` bytes from `start`.
fn is_reference(link: Link, paras: []const Paragraph, start: u32, len: u32) bool {
    if (link.start >= link.end) return false; // A book's empty link: nothing to tap
    if (link.end <= start or link.start >= start + len) return false;
    assert(link.target < paras.len); // A book's links point at its paragraphs
    return paras[link.target].note_start;
}

/// Whether any link in `links` refers to a note and overlaps `len` bytes from `start`.
fn has_reference(links: []const Link, paras: []const Paragraph, start: u32, len: u32) bool {
    for (links) |link| {
        if (is_reference(link, paras, start, len)) return true;
    }
    return false;
}

fn face(layout: *const Layout, base: *Font, bold: bool, italic: bool, size: u8) !*Font {
    assert(size < book_model.size_scales.len); // The model snaps sizes to these steps
    const f = layout.faces orelse return base;
    return f.pick(f.ctx, bold, italic, size);
}

/// How many bytes of `word` are set bold with bold word starts: anything before its
/// first letter, then half its letters and digits (one for words of up to three),
/// rounded up, each with the accents written after it.
pub fn bold_start(word: []const u8) u32 {
    var letters: u32 = 0;
    var i: u32 = 0;
    while (i < word.len) {
        const c = unicode.character_at(word, i) orelse return 0; // Not text: none bold
        if (unicode.is_letter_or_number(c.cp)) letters += 1;
        i += c.len;
    }
    if (letters == 0) return 0;
    const want = if (letters <= 3) 1 else (letters + 1) / 2;
    assert(want > 0);
    assert(want <= letters);
    var seen: u32 = 0;
    var end: u32 = 0;
    while (seen < want) {
        const c = unicode.character_at(word, end).?; // Read whole above
        if (unicode.is_letter_or_number(c.cp)) seen += 1;
        end += c.len;
    }
    // With the accents on its last letter, written apart (e and a combining acute for é)
    while (end < word.len) {
        const c = unicode.character_at(word, end).?;
        if (!unicode.is_combining(c.cp)) break;
        end += c.len;
    }
    assert(seen == want);
    assert(end <= word.len);
    return end;
}

/// A word's bold start: the face, and how many of the word's bytes it sets.
const BoldStart = struct { face: *Font, bytes: u32 };

/// The bold start of the word, or rest of a broken word, at `word_start`, or null: off,
/// or the word is bold already, or its bold start all went on the line before. Counted
/// from the whole word, so a word broken across lines is as bold as it is unbroken.
fn start_face(
    layout: *const Layout,
    base: *Font,
    p: *const Paragraph,
    word_font: *Font,
    word_start: u32,
) !?BoldStart {
    assert(word_start < p.text.len);
    assert(p.image == null); // Only text has faces
    if (!layout.bold_starts) return null;
    const text = p.text;
    var begin = word_start; // Where the whole word begins: before it on a broken word
    while (begin > 0 and text[begin - 1] != ' ' and text[begin - 1] != '\n') begin -= 1;
    const end = fill_line_word_end(text, word_start, @intCast(text.len));
    const bold_bytes = bold_start(text[begin..end]);
    const before = word_start - begin; // On the lines before
    if (bold_bytes <= before) return null;
    var italic = p.look.italic;
    for (p.runs) |r| {
        if (word_start >= r.start and word_start < r.end) italic = italic or r.italic;
    }
    const bold = try face(layout, base, true, italic, p.look.size);
    if (bold == word_font) return null;
    assert(bold_bytes - before <= end - word_start);
    return .{ .face = bold, .bytes = bold_bytes - before };
}

/// A word's width, its bold start in `start` when given. A word's first part, broken
/// at the line's end, is bold as far as it goes.
fn word_width(word_font: *Font, start: ?BoldStart, word: []const u8) !f32 {
    const opening = start orelse return word_font.measure(word);
    const bold_bytes = @min(opening.bytes, word.len);
    const rest = word[bold_bytes..];
    return try opening.face.measure(word[0..bold_bytes]) + try word_font.measure(rest);
}

fn draw_word(p: Page, word_font: *Font, start: ?BoldStart, x: f32, y: i32, word: []const u8) !void {
    const opening = start orelse return word_font.draw(p, x, y, word);
    const bold_bytes = @min(opening.bytes, word.len);
    try opening.face.draw(p, x, y, word[0..bold_bytes]);
    const rest_x = x + try opening.face.measure(word[0..bold_bytes]);
    try word_font.draw(p, rest_x, y, word[bold_bytes..]);
}

/// Bold and italic for a word: its paragraph's, plus any run it starts in.
fn word_face(layout: *const Layout, base: *Font, p: *const Paragraph, word_start: u32) !*Font {
    assert(word_start < p.text.len);
    assert(p.image == null); // Only text has faces
    var bold = p.look.bold;
    var italic = p.look.italic;
    for (p.runs) |r| {
        if (word_start >= r.start and word_start < r.end) {
            bold = bold or r.bold;
            italic = italic or r.italic;
        }
    }
    return face(layout, base, bold, italic, p.look.size);
}

/// A picture's size on the page, in pixels.
pub const PictureSize = struct { w: i32, h: i32 };

/// A picture's size on the page: as large as fits, but at most twice its own size,
/// so small ornaments don't turn into blocks.
pub fn image_size(img: book_model.Image, max_w: f32, max_h: f32) PictureSize {
    assert(max_w > 0);
    assert(max_h > 0);
    // The book readers keep only pictures with a size
    assert(img.width > 0);
    assert(img.height > 0);
    const w: f32 = @floatFromInt(img.width);
    const h: f32 = @floatFromInt(img.height);
    const scale = @min(@min(max_w / w, max_h / h), 2.0);
    return .{
        .w = @max(1, @as(i32, @intFromFloat(w * scale))),
        .h = @max(1, @as(i32, @intFromFloat(h * scale))),
    };
}

fn space_lines(tenths: u8, base: *Font) i32 {
    assert(base.line_height > 0);
    const lines = @divTrunc(@as(i32, tenths) * base.line_height, 10);
    assert(lines >= 0);
    return lines;
}

/// Where a picture `w` wide starts: centred in the text column.
fn picture_left(layout: *const Layout, line_width: f32, w: i32) u32 {
    assert(line_width > 0);
    assert(w > 0);
    return @intCast(layout.margin_x + @divTrunc(@as(i32, @intFromFloat(line_width)) - w, 2));
}

/// Lays out one page from `start`, drawing it into `maybe_page` when given (else only
/// measuring, to find where pages break), and returns where the next page starts.
pub fn layout_page(
    font: *Font,
    maybe_page: ?Page,
    geometry: Page,
    paras: []const Paragraph,
    start: book_model.Pos,
    layout: *const Layout,
    hits: ?*Hits,
) !book_model.Pos {
    if (maybe_page) |p| @memset(p.buf, 0xff);
    const next = try layout_page_paragraphs(font, maybe_page, geometry, paras, start, layout, hits);
    // A page never ends before it starts
    assert(next.para >= start.para);
    if (next.para == start.para) assert(next.byte >= start.byte);
    return next;
}

/// Sets paragraphs from `start` until the page is full, or the stop or the end is
/// reached, and returns where that is.
fn layout_page_paragraphs(
    font: *Font,
    maybe_page: ?Page,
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
        if (para.note) continue; // Notes open in a panel, not in the text
        // One the book starts a page with does, unless nothing's been set on this one
        if (para.page_start and inked) {
            return .{ .para = pos.para, .byte = 0 };
        }
        if (!inked and !opened_by_book and para.image == null and book_model.is_blank(para.text)) {
            continue;
        }
        if (para.image) |img| {
            const size = image_size(img, line_width, @floatFromInt(bottom - layout.margin_top));
            // A picture never splits: it starts the next page unless it opens this one
            if (top + size.h > bottom + font.ascent and inked) {
                return .{ .para = pos.para, .byte = 0 };
            }
            if (maybe_page) |p| {
                draw_picture(p, layout, img, line_width, size, top, @intCast(pos.para), hits);
            }
            top += size.h + @divTrunc(font.line_height, picture_gap_parts);
            inked = true;
            continue;
        }
        const placed = try layout_page_lines(&.{
            .font = font,
            .maybe_page = maybe_page,
            .paras = paras,
            .para_index = @intCast(pos.para),
            .byte = @intCast(pos.byte),
            .layout = layout,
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
    font: *Font,
    maybe_page: ?Page,
    paras: []const Paragraph,
    para_index: u32,
    byte: u32, // Where in the paragraph to start
    layout: *const Layout,
    hits: ?*Hits,
    line_width: f32,
    bottom: i32,
};

/// Sets the lines of one paragraph from `lines.byte`, moving `top` down past them. Null
/// when all of it fit; else the byte the next page starts at.
fn layout_page_lines(lines: *const Lines, top: *i32) !?u32 {
    const layout = lines.layout;
    const para = &lines.paras[lines.para_index];
    assert(para.image == null);
    assert(!para.note);
    const look = para.look;
    const font = lines.font;
    // Sets the line height
    const paragraph_font = try face(layout, font, look.bold, look.italic, look.size);
    const style = ParagraphStyle.of(look, layout);
    const space = try paragraph_font.measure(" ");
    const text = para.text;
    var i = lines.byte;
    var indent: f32 = if (i == 0 and style.plain) layout.indent else 0;
    // Space above, below something: a carried-over blank line took no room, so only
    // the book's own spacing on a page it starts is above a title here
    if (i == 0 and top.* > layout.margin_top) top.* += space_lines(look.space_before, font);

    while (i < text.len) {
        while (i < text.len and (text[i] == ' ' or text[i] == '\n')) i += 1;
        if (i >= text.len) break;
        if (at_stop(layout, lines.para_index, i)) return i;
        const avail = lines.line_width - indent;
        const line = try fill_line_to_stop(layout, font, lines, i, avail, style.plain, space);
        const baseline = top.* + paragraph_font.ascent;
        if (baseline > lines.bottom) return i; // The page is full
        const gap = line_gap(&line, style.justify, avail, space);
        const used = line.width() + gap * @as(f32, @floatFromInt(@max(line.count, 1) - 1));
        const left = line_left(layout, look.alignment, indent, avail, used);
        if (lines.maybe_page) |p| {
            try draw_line(p, layout, lines.paras, lines.para_index, &line, &.{
                .left = left,
                .baseline = baseline,
                .gap = gap,
                .paragraph_font = paragraph_font,
                .hits = lines.hits,
            });
        }
        top.* += paragraph_font.line_height;
        assert(line.next > i); // Every line moves on
        i = line.next;
        indent = if (line.ends_para and style.plain) layout.indent else 0;
    }
    top.* += space_lines(look.space_after, font);
    return null;
}

/// The space between a line's words: justified lines spread them, up to a limit;
/// others keep a space.
/// How far a justified line's spaces stretch, as many spaces wide at most: a line
/// with too few words to fill it stays a little short, rather than full of holes.
const justify_stretch_max = 2.5;

fn line_gap(line: *const Line, justify: bool, avail: f32, space: f32) f32 {
    assert(line.count > 0);
    assert(avail > 0);
    if (justify and !line.ends_para and line.count > 1) {
        const stretched = (avail - line.width()) / @as(f32, @floatFromInt(line.count - 1));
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

/// How a paragraph's lines are set: `plain` body text is indented and may be
/// hyphenated; `justify`ed lines are spread to the margins.
const ParagraphStyle = struct {
    plain: bool,
    justify: bool,

    fn of(look: book_model.Look, layout: *const Layout) ParagraphStyle {
        const body_size = look.size == book_model.normal_size;
        const alignment = look.alignment;
        const style = ParagraphStyle{
            // Headings and centred lines aren't indented
            .plain = body_size and
                (alignment == .auto or alignment == .justify or alignment == .left),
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

/// The line from byte `i` as it falls without a stop, unless its words run past the
/// stop: only then is it cut there, set like a paragraph's last line. A stop where a
/// page breaks anyway so leaves every line as it was, justified and hyphenated.
fn fill_line_to_stop(
    layout: *const Layout,
    font: *Font,
    lines: *const Lines,
    i: u32,
    avail: f32,
    plain: bool,
    space: f32,
) !Line {
    const para = &lines.paras[lines.para_index];
    const line = try fill_line(layout, font, para, i, @intCast(para.text.len), avail, plain, space);
    const stop = layout.stop orelse return line;
    // A stop before this line would have ended the page before it
    assert(stop.para >= lines.para_index);
    if (stop.para > lines.para_index) return line;
    assert(stop.byte > i);
    if (line.words_end(para.text) <= stop.byte) return line;
    return fill_line(layout, font, para, i, stop.byte, avail, plain, space);
}

/// The words of one line, as measured, and where the next line starts.
const Line = struct {
    words: [max_words][]const u8 = undefined,
    widths: [max_words]f32 = undefined,
    fonts: [max_words]*Font = undefined,
    starts: [max_words]?BoldStart = undefined, // Per word
    count: u32 = 0,
    next: u32 = 0, // Where the next line starts, in the paragraph's text
    ends_para: bool = false, // Set like a paragraph's last line: not spread
    /// The last word is a broken word's first part, its hyphen this far on from the
    /// part's start: the part's width, measured as the line was laid out.
    hyphen_at: ?f32 = null,

    fn add(line: *Line, word: []const u8, w: f32, word_font: *Font, opening: ?BoldStart) void {
        assert(line.count < max_words);
        assert(line.hyphen_at == null); // A broken word ends its line
        line.words[line.count] = word;
        line.widths[line.count] = w;
        line.fonts[line.count] = word_font;
        line.starts[line.count] = opening;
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

    fn width(line: *const Line) f32 {
        assert(line.count <= max_words);
        var total: f32 = 0;
        for (line.widths[0..line.count]) |w| total += w;
        return total;
    }
};

/// The words from byte `i` that fit in `avail`. The word that doesn't fit is
/// hyphenated if part of it fits (in plain text), else left for the next line; a
/// word wider than a whole line (a URL, unspaced CJK) is cut.
fn fill_line(
    layout: *const Layout,
    font: *Font,
    para: *const Paragraph,
    i: u32,
    limit: u32,
    avail: f32,
    plain: bool,
    space: f32,
) !Line {
    assert(i < limit);
    assert(avail > 0); // A cut word keeps at least a letter
    const text = para.text;
    var line = Line{};
    var used: f32 = 0;
    var j = i;
    while (line.count < max_words) {
        if (j >= limit) {
            line.ends_para = true; // Ends early at the stop
            break;
        }
        const end = fill_line_word_end(text, j, limit);
        const word = text[j..end];
        const word_font = try word_face(layout, font, para, j);
        const opening = try start_face(layout, font, para, word_font, j);
        const w = try word_width(word_font, opening, word);
        if (line.count == 0 and w > avail) {
            const part = word[0..try word_font.fit(word, avail)];
            line.add(part, try word_font.measure(part), word_font, null);
            j += @intCast(part.len);
            break;
        }
        const gap: f32 = if (line.count == 0) 0 else space;
        if (line.count > 0 and used + gap + w > avail) {
            // Rather than leave a hole, take as much of the word as fits
            const room = avail - used - gap;
            if (plain and room > space) {
                if (try hyphenated(layout, word_font, opening, word, room)) |broken| {
                    line.add(word[0..broken.at], broken.width, word_font, opening);
                    j += broken.at;
                    if (broken.hyphen) line.hyphen_at = broken.part_width;
                }
            }
            break;
        }
        line.add(word, w, word_font, opening);
        used += gap + w;
        j = end;
        if (j >= text.len or text[j] == '\n') {
            line.ends_para = true;
            if (j < text.len) j += 1;
            break;
        }
        while (j < text.len and text[j] == ' ') j += 1;
        if (j >= text.len) {
            line.ends_para = true;
            break;
        }
    }
    line.next = j;
    assert(line.count > 0);
    return line;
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

/// The longest first part of `word` (by its hyphenation points) that fits in `room`,
/// with its width, the hyphen included where one is drawn, and without it.
fn hyphenated(
    layout: *const Layout,
    word_font: *Font,
    opening: ?BoldStart,
    word: []const u8,
    room: f32,
) !?struct { at: u32, hyphen: bool, width: f32, part_width: f32 } {
    assert(room > 0);
    var found: [hyphen.breaks_max]hyphen.Break = undefined;
    const breaks = hyphen.breaks(layout.hyphenator, word, &found);
    var index = breaks.len;
    while (index > 0) {
        index -= 1;
        const candidate = breaks[index];
        assert(candidate.at < word.len); // A part of the word, never all of it
        const hyphen_width = if (candidate.hyphen) try word_font.measure("-") else 0;
        const part_width = try word_width(word_font, opening, word[0..candidate.at]);
        const w = part_width + hyphen_width;
        if (w <= room) {
            return .{
                .at = candidate.at,
                .hyphen = candidate.hyphen,
                .width = w,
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
/// their tap areas, note marks raised and small, and the hyphen of a broken word.
fn draw_line(
    p: Page,
    layout: *const Layout,
    paras: []const Paragraph,
    para_index: u32,
    line: *const Line,
    place: *const LinePlace,
) !void {
    assert(para_index < paras.len);
    assert(line.count > 0);
    const para = &paras[para_index];
    const paragraph_font = place.paragraph_font;
    var x = place.left;
    for (0..line.count) |word_index| {
        const word = line.words[word_index];
        const w = line.widths[word_index];
        const word_font = line.fonts[word_index];
        const word_start = offset_in(para.text, word);
        const word_end: u32 = @intCast(word_start + word.len);
        const line_top = place.baseline - paragraph_font.ascent;
        if (is_marked(layout.marks, para_index, word_start, word_end)) {
            // Reaches into the gap only when the next word is marked too, so a marked
            // phrase reads as one line and nothing past its last word is underlined
            const joined = word_index + 1 < line.count and
                word_marked(layout.marks, para.text, para_index, line.words[word_index + 1]);
            const mark_width: u32 = @intFromFloat(if (joined) w + place.gap else w);
            // The line sits within its line's height, above the next line's words
            const u = layout.underline;
            assert(u.above_foot_px > u.thick_px);
            assert(paragraph_font.line_height > u.above_foot_px);
            const above_foot: i32 = @intCast(u.above_foot_px);
            const mark_top: u32 = @intCast(line_top + paragraph_font.line_height - above_foot);
            p.fill_rect(@intFromFloat(x), mark_top, mark_width, u.thick_px, 0x00);
        }
        if (place.hits) |h| h.add_word(.{
            .x = @intFromFloat(x),
            .y = line_top,
            .w = @intFromFloat(w),
            .h = paragraph_font.line_height,
            .para = para_index,
            .start = word_start,
            .end = word_end,
        });
        var shrink: f32 = 0; // A small mark takes less room than was measured
        // A broken word's hyphen, after its last letter: where the layout measured it,
        // or where its small marks, drawn smaller than measured, end
        const hyphen_at: ?f32 = if (word_index + 1 == line.count) line.hyphen_at else null;
        var hyphen_x: ?f32 = if (hyphen_at) |at| x + at else null;
        if (has_reference(para.links, paras, word_start, @intCast(word.len))) {
            const bold = line.starts[word_index];
            const in_word: InWord = .{ .text = word, .start = word_start, .bold = bold };
            const links = para.links;
            const mark = try draw_with_marks(p, layout, word_font, in_word, links, paras, x, place);
            shrink = mark.shrink;
            if (hyphen_x != null) hyphen_x = mark.end_x;
        } else {
            try draw_word(p, word_font, line.starts[word_index], x, place.baseline, word);
        }
        if (hyphen_x) |at| {
            assert(at >= x);
            try word_font.draw(p, at, place.baseline, "-");
        }
        x += w + place.gap - shrink;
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

/// A word, where it starts in its paragraph's text, and its bold start, if any.
const InWord = struct { text: []const u8, start: u32, bold: ?BoldStart };

/// The width of `piece`, the word's bytes from `offset` on, with what of it is in the
/// word's bold start measured in bold, as `draw_piece` draws it.
fn piece_width(word_font: *Font, start: ?BoldStart, offset: u32, piece: []const u8) !f32 {
    const bold = bold_in_piece(start, offset, piece);
    const opening = start orelse return word_font.measure(piece);
    return try opening.face.measure(piece[0..bold]) + try word_font.measure(piece[bold..]);
}

/// Draws `piece`, the word's bytes from `offset` on, at `x`: what of it is in the
/// word's bold start in bold, as `draw_word` draws a whole word. Returns its width.
fn draw_piece(
    p: Page,
    word_font: *Font,
    start: ?BoldStart,
    offset: u32,
    piece: []const u8,
    x: f32,
    y: i32,
) !f32 {
    const bold = bold_in_piece(start, offset, piece);
    var pen = x;
    if (start) |opening| {
        try opening.face.draw(p, pen, y, piece[0..bold]);
        pen += try opening.face.measure(piece[0..bold]);
    }
    try word_font.draw(p, pen, y, piece[bold..]);
    pen += try word_font.measure(piece[bold..]);
    assert(pen >= x);
    return pen - x;
}

/// How many of `piece`'s first bytes, the word's from `offset` on, are in its bold start.
fn bold_in_piece(start: ?BoldStart, offset: u32, piece: []const u8) u32 {
    const opening = start orelse return 0;
    if (opening.bytes <= offset) return 0;
    const bold: u32 = @intCast(@min(opening.bytes - offset, piece.len));
    assert(bold <= piece.len);
    return bold;
}

/// A word holding notes' references: each mark raised and small, like a printed one,
/// and tappable, the word's other bytes drawn as body text round them, its bold start
/// in bold. Returns how much narrower the marks are than measured, and where it ends.
fn draw_with_marks(
    p: Page,
    layout: *const Layout,
    word_font: *Font,
    word: InWord,
    links: []const Link,
    paras: []const Paragraph,
    x: f32,
    place: *const LinePlace,
) !struct { shrink: f32, end_x: f32 } {
    assert(word.text.len > 0);
    const small = layout.reference orelse word_font;
    const paragraph_font = place.paragraph_font;
    const baseline = place.baseline;
    const len: u32 = @intCast(word.text.len);
    var drawn: u32 = 0; // The word's bytes drawn so far
    var pen = x;
    var shrink: f32 = 0;
    for (links) |r| {
        if (!is_reference(r, paras, word.start, len)) continue;
        // The mark's bytes in the word: it overlaps it
        const mark_start = @max(r.start, word.start) - word.start;
        const mark_end = @min(r.end, word.start + len) - word.start;
        assert(mark_start < mark_end);
        assert(mark_end <= len);
        // A book's links out of order, or overlapping: what's drawn already stays
        if (mark_start < drawn) continue;
        const before_mark = word.text[drawn..mark_start];
        const bold = word.bold;
        const mark_x = pen + try draw_piece(p, word_font, bold, drawn, before_mark, pen, baseline);
        const raised = baseline - @divTrunc(paragraph_font.line_height, mark_raise_parts);
        try small.draw(p, mark_x, raised, word.text[mark_start..mark_end]);
        const mark_w = try small.measure(word.text[mark_start..mark_end]);
        if (place.hits) |h| h.add(.{
            .x = @intFromFloat(mark_x),
            .y = baseline - paragraph_font.ascent,
            .w = @intFromFloat(@max(mark_w, 1)),
            .h = paragraph_font.line_height,
            .target = r.target,
        });
        const mark_text = word.text[mark_start..mark_end];
        shrink += try piece_width(word_font, word.bold, mark_start, mark_text) - mark_w;
        pen = mark_x + mark_w;
        drawn = mark_end;
    }
    assert(drawn > 0); // A word holding a reference drew its mark
    pen += try draw_piece(p, word_font, word.bold, drawn, word.text[drawn..], pen, baseline);
    return .{ .shrink = shrink, .end_x = pen };
}

fn draw_picture(
    p: Page,
    layout: *const Layout,
    img: book_model.Image,
    line_width: f32,
    size: PictureSize,
    top: i32,
    para_index: u32,
    hits: ?*Hits,
) void {
    assert(size.w > 0);
    assert(size.h > 0);
    const x = picture_left(layout, line_width, size.w);
    if (layout.images) |im| {
        im.draw(im.ctx, p, img, x, @intCast(top), @intCast(size.w), @intCast(size.h));
    }
    if (hits) |h| h.add_picture(.{
        .x = @intCast(x),
        .y = @intCast(top),
        .w = size.w,
        .h = size.h,
        .target = para_index,
    });
}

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
    try std.testing.expectEqual(@as(i32, 1000), big.w);
    try std.testing.expectEqual(@as(i32, 500), big.h);
    const tall = image_size(.{ .data = "", .width = 500, .height = 3000 }, 1000, 1400);
    try std.testing.expectEqual(@as(i32, 1400), tall.h);
    const ornament = image_size(.{ .data = "", .width = 50, .height = 16 }, 1000, 1400);
    try std.testing.expectEqual(@as(i32, 100), ornament.w);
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
        for (words) |w| try std.testing.expect(w.end <= byte);
        // Every line above the stop's is drawn as on the page without it
        for (words, free.hits.words[0..words.len]) |w, f| {
            if (w.y < middle.y) try std.testing.expectEqual(f, w);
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
        .{ .text = "The first note.", .note_start = true },
        .{ .text = "The second note.", .note_start = true },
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

test "a word broken across lines is as bold as it is whole" {
    var regular = try Font.init(@embedFile("../testdata/fonts/Go-Regular.ttf"), 30, 1.2);
    var bold = try Font.init(@embedFile("../testdata/fonts/Go-Bold.ttf"), 30, 1.2);
    const TestFaces = struct {
        regular: *Font,
        bold: *Font,

        fn pick(ctx: *anyopaque, is_bold: bool, italic: bool, size: u8) anyerror!*Font {
            const faces: *@This() = @ptrCast(@alignCast(ctx));
            assert(!italic);
            assert(size == book_model.normal_size);
            return if (is_bold) faces.bold else faces.regular;
        }
    };
    var faces = TestFaces{ .regular = &regular, .bold = &bold };
    const layout = Layout{
        .faces = .{ .ctx = &faces, .pick = TestFaces.pick },
        .margin_x = 40,
        .margin_top = 30,
        .margin_bottom = 30,
        .indent = 0,
        .underline = test_underline,
        .bold_starts = true,
    };
    const p = Paragraph{ .text = "we acknowledged it" };
    const begin = 3;
    const whole = bold_start("acknowledged");
    const unbroken = (try start_face(&layout, &regular, &p, &regular, begin)).?;
    try std.testing.expectEqual(whole, unbroken.bytes);
    try std.testing.expectEqual(&bold, unbroken.face);
    // Broken after each of its letters: the first part is bold as far as it goes (the
    // whole word's count, cut at the part's end), and the rest carries what's left
    for (1.."acknowledged".len) |at| {
        const first = @min(whole, at);
        const rest = try start_face(&layout, &regular, &p, &regular, @intCast(begin + at));
        try std.testing.expectEqual(whole, first + if (rest) |r| r.bytes else 0);
    }
}

test "a word cut into pieces round a note's mark keeps its bold start across the cuts" {
    var regular = try Font.init(@embedFile("../testdata/fonts/Go-Regular.ttf"), 30, 1.2);
    var bold = try Font.init(@embedFile("../testdata/fonts/Go-Bold.ttf"), 30, 1.2);
    const word = "abcdef";
    const start: BoldStart = .{ .face = &bold, .bytes = 3 }; // "abc" in bold
    const whole = try word_width(&regular, start, word);
    // Cut at 2 and 4: the bold start runs into the second piece, and stops there
    const pieces = try piece_width(&regular, start, 0, word[0..2]) +
        try piece_width(&regular, start, 2, word[2..4]) +
        try piece_width(&regular, start, 4, word[4..]);
    try std.testing.expectApproxEqAbs(whole, pieces, 0.01);
    try std.testing.expectEqual(@as(u32, 1), bold_in_piece(start, 2, word[2..4]));
    try std.testing.expectEqual(@as(u32, 0), bold_in_piece(start, 4, word[4..]));
    try std.testing.expectEqual(@as(u32, 0), bold_in_piece(null, 0, word));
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
