//! A book as noface holds it, whatever format it came from: paragraphs with their look,
//! links, pictures and contents. Parsers fill it; layout and screens read it.
const std = @import("std");
const assert = std.debug.assert;
const unicode = @import("../text/unicode.zig");
const page_ink = @import("page_ink.zig");
const list_marker = @import("../text/list_marker.zig");

/// What a book's bytes say it is (formats.zig `kind`, which tells them): one of the
/// device family's own formats, a PDF (laid out by its file), or an EPUB (laid out by
/// noface). Here, with the book, so what may not reach the device's formats (the
/// library) can still be told it.
pub const Kind = enum {
    device,
    pdf,
    epub,

    /// Whether a book of this kind is laid out by its file, its pages drawn as the file
    /// has them, rather than flowed by noface's own layout.
    pub fn fixed_layout(k: Kind) bool {
        return switch (k) {
            .pdf => true,
            .device, .epub => false,
        };
    }
};

/// What tells a book's kind from its bytes (formats.zig `kind`), for whatever may not
/// reach the device's formats itself: null for a file of no format noface opens.
pub const KindOf = fn ([]const u8) ?Kind;

/// A byte range of a paragraph that links to another paragraph.
/// `inside`: the target is an anchor partway into its paragraph (a page marker, say),
/// not the paragraph's start, so it can't be where a note begins.
pub const Link = struct { start: u32, end: u32, target: u32, inside: bool = false };

/// How text is set: weight, slant, size, alignment and spacing around it.
pub const Look = struct {
    bold: bool = false,
    italic: bool = false,
    small_caps: bool = false, // Its small letters set as small capitals
    size: u8 = normal_size, // Index into `size_scales`
    alignment: Alignment = .auto,
    heading: bool = false, // Its book's own: never set as body text, whatever its size
    left: u16 = 0, // How far in from each margin it's set, in tenths of an em
    right: u16 = 0,
    space_before: u8 = 0, // Tenths of a line
    space_after: u8 = 0,

    pub const Alignment = enum { auto, left, center, right, justify };
};

/// Text sizes, relative to the reader's chosen size. Book sizes snap to these.
pub const size_scales = [_]f32{ 0.8, 1.0, 1.2, 1.45, 1.75 };

pub const normal_size = 1;

/// Where `size_class` moves to the next step: halfway between two scales, roughly.
const size_class_bounds = [_]f64{ 0.9, 1.1, 1.33, 1.62 };

comptime {
    assert(size_scales.len == size_class_bounds.len + 1);
    assert(normal_size < size_scales.len);
    assert(size_scales[normal_size] == 1.0);
    for (size_class_bounds, 0..) |bound, index| {
        // Each bound sits between the two scales it divides.
        assert(bound > size_scales[index]);
        assert(bound < size_scales[index + 1]);
    }
}

/// Snaps a book's size (1.0 is body text) to the nearest step in `size_scales`.
pub fn size_class(rem: f64) u8 {
    // Not below a bound (NaN included) moves up past it, so NaN snaps to the largest.
    var class: u8 = 0;
    for (size_class_bounds) |bound| {
        if (rem < bound) break;
        class += 1;
    }
    assert(class < size_scales.len);
    return class;
}

/// Where text stands: on its line, or raised above it (a power, a note's number) or
/// lowered under it (an index, a chemical formula's count), a step smaller than its line.
pub const Level = enum { base, raised, lowered };

/// Text over part of a paragraph set otherwise than its look has it: bold or regular,
/// slanted or upright, in small capitals or not, each null where it's as the look says;
/// or raised or lowered.
pub const Run = struct {
    start: u32,
    end: u32,
    bold: ?bool = null,
    italic: ?bool = null,
    small_caps: ?bool = null,
    level: Level = .base,
};

/// Text a paragraph shows that the book doesn't write but its markup asks for (CSS
/// Generated Content 3): a quotation's marks, a fraction's bar. Beside the paragraph's
/// text, never in it, so places and highlights, which count the text's characters, stay
/// on their words. `before`: set before the character at `at`, and like it; `after`: set
/// after the character that ends there, and like that one.
pub const Insert = struct { at: u32, side: Side, text: []const u8 };
pub const Side = enum { after, before };

/// A picture in the text: its encoded bytes (of a format gfx/picture_header.zig reads the
/// size of) and size in pixels. The bytes are the book file's own, never a copy, but an
/// SVG written into a chapter's markup, copied out of it; an EPUB may keep a picture
/// deflated, which is inflated to `inflate_to` bytes only when it's drawn. An SVG's
/// `parts` are the pictures it names (its `<image>` elements' `href`s), each read by
/// the book's own reader as any of its pictures is, so drawing an SVG reads nothing of
/// the book; a part's own parts are none. An SVG written into a chapter also keeps the
/// chapter's own style sheet, `styles`, the one copy every SVG of the chapter shares;
/// one that's a file of its own has none, as a page's styles never reach it.
pub const Image = struct {
    data: []const u8,
    width: u32,
    height: u32,
    inflate_to: ?u32 = null, // Deflated: its size inflated. Null: kept as it is
    /// An SVG, drawn (render/svg.zig), as its header said; else a picture decoded.
    svg: bool = false,
    parts: []const Part = &.{},
    styles: []const u8 = "",
    /// An SVG's words, in its paragraph's text, and where each is in it.
    words: []const PictureWord = &.{},

    /// The bytes it is as it's read, inflated if it's kept deflated.
    pub fn stored_size(kept: *const Image) u32 {
        return kept.inflate_to orelse @intCast(kept.data.len);
    }
};

/// A word in a picture: its bytes of its paragraph's text, and its box in shares of the
/// picture's width and height, from its top left.
pub const PictureWord = struct {
    start: u32,
    end: u32,
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,
};

/// A picture an SVG names: the `href` it's named by, as the SVG writes it, and the
/// picture the book reads there.
pub const Part = struct {
    href: []const u8,
    image: Image,
};

/// Characters of the book's text left out of a paragraph's (hidden, or a formula's
/// markup), before its byte `at`.
pub const Cut = struct { at: u32, characters: u32 };

pub const Paragraph = struct {
    /// A picture standing alone, in place of text: `text` is then the words in it
    /// (`Image.words`), which the layout never sets.
    image: ?Image = null,
    text: []const u8,
    look: Look = .{},
    runs: []const Run = &.{},
    links: []const Link = &.{},
    /// What its markup shows beside its text, in the order it's shown: by place, those
    /// after a character before those before the next.
    inserts: []const Insert = &.{},
    /// Its list's marker, on its first line; its paragraph is a list item's first.
    marker: ?list_marker.Marker = null,
    list_depth: u8 = 0, // How many lists it's inside: how far in it's set
    /// The book's text left out of `text`, in order, which its places still count.
    cuts: []const Cut = &.{},
    section: u32 = 0,
    element: u32 = 0, // Position IDs Amazon uses for this text
    position: ?u32 = null, // Amazon's number for its first character; null if it has none
    /// The number of the start of a picture's words (`number_picture_words`): null for
    /// any other paragraph.
    words_position: ?u32 = null,
    note: bool = false, // Part of a note, so hidden from the flow
    note_start: bool = false, // First paragraph of a note: what references point at
    /// Text the book hides (HTML's `hidden`): never shown, but still a paragraph, so
    /// places saved by a paragraph's number stay on theirs.
    hidden: bool = false,
    /// Starts a page of its own, as `PageStarts` decides from the book.
    page_start: bool = false,
    /// From a chapter or picture noface 0.2.0 couldn't find, its link written with an
    /// entity or from the archive's root: places and notes it saved number without it
    /// (`text_index_from_0_2`, `position_from_0_2`).
    skipped_by_0_2: bool = false,

    /// Whether it's part of the text a reader pages through: a note opens in its panel,
    /// and hidden text nowhere.
    pub fn flows(p: *const Paragraph) bool {
        if (p.note_start) assert(p.note);
        return !p.note and !p.hidden;
    }

    /// The characters it's numbered by: its text's, and those left out of it; none for a
    /// picture, whose words are numbered apart (`number_picture_words`).
    fn numbered(p: *const Paragraph) u32 {
        if (p.image != null) return 0;
        return p.characters_before(@intCast(p.text.len));
    }

    /// The characters of the book's text before `byte` of this one's: those left out of
    /// it too, so a place counts the same whatever is left out. `byte_at` turns it back.
    pub fn characters_before(p: *const Paragraph, byte: u32) u32 {
        assert(byte <= p.text.len);
        var characters = char_offset(p.text, byte);
        for (p.cuts) |cut| {
            if (cut.at > byte) break;
            characters += cut.characters;
        }
        return characters;
    }

    /// The byte with `characters` of the book's text before it: for a character left
    /// out, where it was.
    pub fn byte_at(p: *const Paragraph, characters: u64) u32 {
        var from: u32 = 0; // Where the last cut passed was
        var before: u64 = 0; // The characters up to it, its own too
        for (p.cuts) |cut| {
            assert(cut.at >= from);
            const until = before + char_offset(p.text[from..], cut.at - from);
            if (characters < until) break;
            if (characters < until + cut.characters) return cut.at;
            from = cut.at;
            before = until + cut.characters;
        }
        assert(before <= characters);
        return from + byte_offset(p.text[from..], characters - before);
    }
};

/// Where a book starts its pages, decided as each format's parser makes its paragraphs,
/// the same for every format: each of its sections (a chapter's file, say) starts a
/// page, and so does its top heading, a title, once running text has come since a page
/// last started. What leads into a title (a chapter's number or label, an ornament, a
/// blank line), made after the running text, starts the page with it; a title's next
/// lines (its author's name) stay with it.
pub const PageStarts = struct {
    next: bool = false, // The next paragraph made starts a page
    running: bool = false, // Running text has come since a page last started
    /// The first paragraph made since running text last came: where a title's page
    /// starts, what leads into the title going with it. Null while running text is last.
    lead: ?u32 = null,

    /// A section begins: its first paragraph starts a page.
    pub fn section(s: *PageStarts) void {
        s.next = true;
        s.running = false;
        s.lead = null;
    }

    /// The book's top heading begins. After running text it starts a page, from what
    /// leads into it: the paragraph already made that the parser marks as starting
    /// one, or null when the heading's own first paragraph will, or none does.
    pub fn top_heading(s: *PageStarts) ?u32 {
        if (!s.running) return null;
        const lead = s.lead;
        s.running = false;
        s.lead = null;
        if (lead == null) s.next = true;
        assert(s.next == (lead == null));
        return lead;
    }

    /// Whether paragraph `index`, about to be made, starts a page: `text` its text,
    /// empty for a picture, `in_heading` if it's part of a heading.
    pub fn take(s: *PageStarts, index: u32, text: []const u8, in_heading: bool) bool {
        if (s.lead) |lead| assert(lead < index);
        const starts = s.next;
        if (starts) {
            s.next = false;
            s.running = false;
            s.lead = null;
        }
        if (!in_heading and is_running(text)) {
            s.running = true;
            s.lead = null;
        } else if (s.running and s.lead == null) {
            s.lead = index; // Made after running text: it may lead into a title
        }
        assert(!s.next);
        return starts;
    }
};

/// Whether `text` is running text: it ends a sentence somewhere, a letter followed by a
/// sentence's end ("." "!" "?" "…" "。"), in any script. A chapter's number ("1",
/// "1."), a label ("Chapter 1", "PART TWO"), an ornament ("* * *"), a blank line or a
/// picture's empty text isn't.
pub fn is_running(text: []const u8) bool {
    var after_letter = false;
    var characters = unicode.Characters{ .text = text };
    // Bounded: each pass takes a character of `text`
    while (characters.next()) |c| {
        if (after_letter and unicode.ends_sentence(c.cp)) return true;
        after_letter = unicode.is_letter(c.cp);
    }
    return false;
}

/// Whether paragraph `p` puts ink on a page from byte `from` on, as the layout sets it
/// (layout/text.zig `layout_page`): a word, or the picture it stands for, from its
/// start. A note's are kept out of the text, for its panel, and hidden ones anywhere.
pub fn inks_from(p: Paragraph, from: u32) bool {
    assert(from <= p.text.len);
    if (!p.flows()) return false;
    if (p.image != null) return from == 0;
    return !is_blank(p.text[from..]);
}

/// Whether anything from `at` to the book's end puts ink on a page: nothing does past
/// its last word, where a page would be blank. A place found outside the book's text
/// (a saved one, the device's) may be there.
pub fn inked_after(paragraphs: []const Paragraph, at: Pos) bool {
    if (at.para >= paragraphs.len) return false;
    if (inks_from(paragraphs[at.para], at.byte)) return true;
    // Bounded by the book; a place on its words is found at the next paragraph or so
    for (paragraphs[at.para + 1 ..]) |p| {
        if (inks_from(p, 0)) return true;
    }
    return false;
}

/// Whether `text` puts no ink on a page: only spaces of any width and characters drawn
/// as nothing (a zero-width space), by Unicode's rules.
pub fn is_blank(text: []const u8) bool {
    var characters = unicode.Characters{ .text = text };
    // Bounded: each pass takes a character of `text`
    while (characters.next()) |c| {
        if (!unicode.is_space(c.cp) and !unicode.is_invisible(c.cp)) return false;
    }
    return true;
}

test "a title starts a page after running text, from what leads into it" {
    var s: PageStarts = .{};
    s.section();
    try std.testing.expect(s.take(0, "1", false)); // A chapter's number opens its file
    try std.testing.expectEqual(@as(?u32, null), s.top_heading());
    try std.testing.expect(!s.take(1, "Loomings", true)); // Its title stays with it
    try std.testing.expect(!s.take(2, "Call me Ishmael. Some years ago.", false));
    try std.testing.expect(!s.take(3, "Chapter 2", false)); // A label, after running text
    try std.testing.expect(!s.take(4, "", false)); // An ornament
    try std.testing.expectEqual(@as(?u32, 3), s.top_heading()); // The page starts there
    try std.testing.expect(!s.take(5, "The Carpet-Bag", true));
    try std.testing.expectEqual(@as(?u32, null), s.top_heading()); // Its next line
    try std.testing.expect(!s.take(6, "I stuffed a shirt or two.", false));
    try std.testing.expectEqual(@as(?u32, null), s.top_heading());
    try std.testing.expect(s.take(7, "THE ROAD", true)); // Nothing leading in: the title
}

test "running text ends a sentence, in any script; blank is spaces of any kind" {
    try std.testing.expect(is_running("Yes."));
    try std.testing.expect(is_running("吾輩は猫である。名前はまだ無い"));
    try std.testing.expect(!is_running("Chapter 1"));
    try std.testing.expect(!is_running("1."));
    try std.testing.expect(!is_running("* * *"));
    try std.testing.expect(!is_running("第一章"));
    try std.testing.expect(is_blank(""));
    try std.testing.expect(is_blank(" \u{a0}\u{3000}\u{200b}\n"));
    try std.testing.expect(!is_blank("\u{a0}a"));
}

/// Whether any paragraph is one 0.2.0 didn't read, so what it saved numbers otherwise.
pub fn numbered_otherwise_by_0_2(paragraphs: []const Paragraph) bool {
    for (paragraphs) |p| {
        if (p.skipped_by_0_2) return true;
    }
    return false;
}

/// The text index (`text_index`) of the paragraph 0.2.0 numbered `old`, counting only
/// the paragraphs it read. One past them is past the book, as `old` was.
pub fn text_index_from_0_2(paragraphs: []const Paragraph, old: u32) u32 {
    var old_count: u32 = 0;
    var new_count: u32 = 0;
    for (paragraphs) |p| {
        if (p.image != null) continue;
        if (!p.skipped_by_0_2) {
            if (old_count == old) return new_count;
            old_count += 1;
        }
        new_count += 1;
    }
    assert(old_count <= new_count);
    return new_count + (old - old_count); // Past the end, as far as it was
}

/// Amazon's number (`Paragraph.position`) for the character 0.2.0 numbered `old`, which
/// counted only the paragraphs it read, each its characters and one more after.
pub fn position_from_0_2(paragraphs: []const Paragraph, old: u32) u32 {
    var old_position: u32 = 1; // As epub.zig's `parse_positions` starts
    for (paragraphs) |p| {
        if (p.skipped_by_0_2) continue;
        const span = p.numbered() + 1;
        if (old < old_position + span) {
            const into = old -| old_position;
            return (p.position orelse return old) + into;
        }
        old_position += span;
    }
    // Past the book: past it still, as far, which the reader finds nothing at
    assert(paragraphs.len > 0);
    const last = paragraphs[paragraphs.len - 1];
    const new_end = (last.position orelse 0) + last.numbered() + 1;
    return new_end + (old - old_position);
}

/// A paragraph's number counting text only. Saved reading positions use this, so
/// they stay put whether or not pictures are shown.
pub fn text_index(paragraphs: []const Paragraph, para: u32) u32 {
    assert(paragraphs.len <= std.math.maxInt(u32));
    var count: u32 = 0;
    for (paragraphs[0..@min(para, paragraphs.len)]) |p| {
        if (p.image == null) count += 1;
    }
    assert(count <= para);
    assert(count <= paragraphs.len);
    return count;
}

/// The paragraph for a number from `text_index`.
pub fn from_text_index(paragraphs: []const Paragraph, index: u32) u32 {
    assert(paragraphs.len <= std.math.maxInt(u32));
    var count: u32 = 0;
    for (paragraphs, 0..) |p, i| {
        if (p.image != null) continue;
        if (count == index) {
            assert(i >= index); // Pictures before it only push it further on
            return @intCast(i);
        }
        count += 1;
    }
    assert(count <= paragraphs.len);
    return @intCast(paragraphs.len);
}

/// How many bytes a character at `lead` takes in a saved position: as many as its first
/// byte says, one for a byte that starts none. A saved format, the same since 0.2.0:
/// for UTF-8 it's the character's length, and in text that isn't, places and notes
/// saved before stay on the words they were made on.
fn position_step(lead: u8) u32 {
    return std.unicode.utf8ByteSequenceLength(lead) catch 1;
}

/// Characters before a byte offset, which is how Amazon counts positions.
pub fn char_offset(text: []const u8, byte: u32) u32 {
    var bytes: u32 = 0;
    var chars: u32 = 0;
    while (bytes < byte and bytes < text.len) : (chars += 1) {
        bytes += position_step(text[bytes]);
    }
    // Every character takes at least one byte.
    assert(chars <= bytes);
    assert(chars <= text.len);
    return chars;
}

/// Byte offset of the `count`th code point, as KFX offsets count characters.
pub fn byte_offset(text: []const u8, count: u64) u32 {
    assert(text.len <= std.math.maxInt(u32));
    var bytes: u32 = 0;
    var seen: u64 = 0;
    while (bytes < text.len and seen < count) : (seen += 1) {
        bytes += position_step(text[bytes]);
    }
    assert(seen <= count);
    assert(seen <= bytes);
    return @intCast(@min(bytes, text.len));
}

/// A table of contents entry: its title, where it starts, and how deep it nests.
pub const Chapter = struct { title: []const u8, para: u32, depth: u8 };

pub const Book = struct {
    paragraphs: []Paragraph,
    chapters: []Chapter = &.{},
    sections: u32,
    missing_refs: u32,
    /// Its pages laid out by the file itself (a PDF): a paragraph a page, its text, the
    /// page drawn as the file draws it rather than set by noface's layout.
    fixed_layout: bool = false,
    /// A fixed layout's pages' ink, as their text lays it out, by page (null for one
    /// with no text): what the reader crops its margins by. None for any other book.
    page_ink: []const ?page_ink.Shape = &.{},
};

/// A book laid out by its file (a PDF): a paragraph a page, `paragraphs` holding each
/// page's text, each starting its page and numbered for highlights and bookmarks as
/// any book's, and `ink`, where each page's text lays out its ink. Made so by the
/// format's parse and by what was saved of it, alike.
pub fn fixed(paragraphs: []Paragraph, ink: []const ?page_ink.Shape) Book {
    assert(paragraphs.len > 0); // A PDF has a page at least
    assert(ink.len == paragraphs.len);
    for (paragraphs) |*p| p.page_start = true;
    number_positions(paragraphs);
    return .{
        .paragraphs = paragraphs,
        .sections = @intCast(paragraphs.len),
        .missing_refs = 0,
        .fixed_layout = true,
        .page_ink = ink,
    };
}

/// Some books style every paragraph bold, so the reader's Bold switch could never
/// make them regular. When most text paragraphs are bold, bold is that book's normal
/// weight: show it regular. Bold words inside paragraphs stay bold.
pub fn plain_body(paragraphs: []Paragraph) void {
    var text: u32 = 0;
    var bold: u32 = 0;
    for (paragraphs) |p| {
        if (p.image != null) continue;
        text += 1;
        if (p.look.bold) bold += 1;
    }
    assert(bold <= text);
    assert(text <= paragraphs.len);
    if (bold * 2 <= text) return;
    for (paragraphs) |*p| p.look.bold = false;
}

test "a book that is bold throughout reads as regular" {
    var ps = [_]Paragraph{
        .{ .text = "a", .look = .{ .bold = true } },
        .{ .text = "b", .look = .{ .bold = true } },
        .{ .text = "c" },
    };
    plain_body(&ps);
    for (ps) |p| try std.testing.expect(!p.look.bold);
}

test "a few bold headings stay bold" {
    const runs = [_]Run{.{ .start = 0, .end = 1, .bold = true }};
    var ps = [_]Paragraph{
        .{ .text = "Chapter", .look = .{ .bold = true } },
        .{ .text = "b", .runs = &runs },
        .{ .text = "c" },
    };
    plain_body(&ps);
    try std.testing.expect(ps[0].look.bold);
    try std.testing.expect(ps[1].runs[0].bold.?);
}

test "offsets count characters, not bytes" {
    try std.testing.expectEqual(@as(u32, 3), byte_offset("\u{e1}bc", 2));
    try std.testing.expectEqual(@as(u32, 4), byte_offset("\u{e1}bc", 99));
}

test "places 0.2.0 saved are found past what it couldn't read" {
    // A chapter 0.2.0 missed (its two paragraphs) between two it read
    var paras = [_]Paragraph{
        .{ .text = "one" },
        .{ .text = "two", .skipped_by_0_2 = true },
        .{ .text = "three", .skipped_by_0_2 = true },
        .{ .text = "four" },
    };
    var position: u32 = 1;
    for (&paras) |*p| {
        p.position = position;
        position += char_offset(p.text, @intCast(p.text.len)) + 1;
    }
    try std.testing.expect(numbered_otherwise_by_0_2(&paras));
    try std.testing.expectEqual(@as(u32, 0), text_index_from_0_2(&paras, 0));
    try std.testing.expectEqual(@as(u32, 3), text_index_from_0_2(&paras, 1)); // "four"
    // 0.2.0 numbered "four"'s 'o' 6: "one" took 1 to 4, "four" started at 5
    try std.testing.expectEqual(paras[3].position.? + 1, position_from_0_2(&paras, 6));
    try std.testing.expectEqual(@as(u32, 2), position_from_0_2(&paras, 2)); // In "one"
    try std.testing.expect(position_from_0_2(&paras, 99) >= position); // Past it, still
}

test "byte and character offsets agree" {
    try std.testing.expectEqual(@as(u32, 2), char_offset("\u{e1}bc", 3));
    try std.testing.expectEqual(@as(u32, 0), char_offset("abc", 0));
    // Not UTF-8: counted as 0.2.0 saved them, so a highlight made then stays put. A
    // Latin-1 'é' (0xe9) declares three bytes, and steps over them
    try std.testing.expectEqual(@as(u32, 5), char_offset("caf\xe9 au lait", 7));
    try std.testing.expectEqual(@as(u32, 6), byte_offset("caf\xe9 au lait", 4));
}

test "book sizes snap to the reader's steps" {
    try std.testing.expectEqual(@as(u8, 0), size_class(0.8));
    try std.testing.expectEqual(@as(u8, 1), size_class(1.0));
    try std.testing.expectEqual(@as(u8, 2), size_class(1.125));
    try std.testing.expectEqual(@as(u8, 3), size_class(1.5));
    try std.testing.expectEqual(@as(u8, 4), size_class(2.0));
}

test "saved positions count text paragraphs only" {
    const img = Image{ .data = "", .width = 1, .height = 1 };
    const paras = [_]Paragraph{
        .{ .text = "a" },
        .{ .text = "", .image = img },
        .{ .text = "b" },
    };
    try std.testing.expectEqual(@as(u32, 1), text_index(&paras, 2));
    try std.testing.expectEqual(@as(u32, 2), from_text_index(&paras, 1));
    try std.testing.expectEqual(@as(u32, 0), from_text_index(&paras, 0));
}

/// A place in a book: a paragraph, and a byte within its text.
pub const Pos = struct {
    para: u32 = 0,
    byte: u32 = 0,

    /// Whether `first` comes strictly before `second` in the book.
    pub fn is_before(first: Pos, second: Pos) bool {
        if (first.para != second.para) return first.para < second.para;
        return first.byte < second.byte;
    }
};

/// The last page starting at or before a place, or the first page for a place before
/// them all (pages laid out from the reader's place, while a first open runs).
/// Called for every bookmark as a page is drawn, so it halves rather than walks: pages
/// only move forward, as pagination and saved breaks check where they're made.
pub fn page_containing(pages: []const Pos, para: u32, byte: u32) u32 {
    assert(pages.len > 0);
    assert(pages.len <= std.math.maxInt(u32));
    const at = Pos{ .para = para, .byte = byte };
    var low: u32 = 0; // Pages before `low` start at or before the place
    var high: u32 = @intCast(pages.len); // Pages from `high` on start after it
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (at.is_before(pages[middle])) high = middle else low = middle + 1;
    }
    const found = low -| 1;
    assert(found < pages.len);
    // The page found starts at or before the place, and the next one after it
    if (low > 0) assert(!at.is_before(pages[found]));
    if (found + 1 < pages.len) assert(at.is_before(pages[found + 1]));
    return found;
}

test "the page holding a place is the one a walk over every page finds" {
    // The walk it replaced, kept as what the halving must agree with
    const Walk = struct {
        fn find(pages: []const Pos, at: Pos) u32 {
            var found: u32 = 0;
            for (pages, 0..) |p, i| {
                if (!at.is_before(p)) found = @intCast(i);
            }
            return found;
        }
    };
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var pages: [64]Pos = undefined;
    for (0..200) |_| {
        // Strictly increasing breaks, from the book's start or from a place later on
        const count = random.intRangeAtMost(u32, 1, pages.len);
        var at = Pos{ .para = random.uintLessThan(u32, 3), .byte = 0 };
        for (pages[0..count]) |*p| {
            p.* = at;
            if (random.boolean()) {
                at.para += 1 + random.uintLessThan(u32, 2);
                at.byte = random.uintLessThan(u32, 4);
            } else {
                at.byte += 1 + random.uintLessThan(u32, 40);
            }
        }
        for (0..50) |_| {
            const place = Pos{
                .para = random.uintLessThan(u32, at.para + 2),
                .byte = random.uintLessThan(u32, 200),
            };
            const want = Walk.find(pages[0..count], place);
            const got = page_containing(pages[0..count], place.para, place.byte);
            try std.testing.expectEqual(want, got);
        }
    }
}

/// A word as laid out on a page: where it is on screen and where it came from.
pub const Word = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    para: u32,
    start: u32,
    end: u32,
    /// Its box is its line's whole height, every letter inside it, as a book noface
    /// lays out sets it. False for a word in a PDF or in a picture, whose box is its
    /// font's size (pdf/walk.zig `below_share`), which a letter's tail or accent may
    /// reach past.
    box_is_line: bool = true,
};

/// Numbers `paragraphs`' characters the way Kindle books are, so highlights and
/// bookmarks work the same way in every format. From 1, as noface always has, so the
/// IDs and places saved with books before stay where they were.
pub fn number_positions(paragraphs: []Paragraph) void {
    assert(paragraphs.len > 0);
    var position: u32 = 1;
    for (paragraphs) |*paragraph| {
        paragraph.position = position;
        position += paragraph.numbered() + 1;
    }
    assert(paragraphs[0].position.? == 1);
    assert(paragraphs[paragraphs.len - 1].position.? < position);
}

/// Numbers the words in `paragraphs`' SVGs, after every number `number_positions` gave:
/// so what's saved in the text of a book read before its pictures' words were stays on
/// its place. Each picture is given as many as its markup has bytes, which its text is
/// never longer than, so its words' numbers don't change with what's read of another's.
/// One past the largest number, only in a damaged book, has none.
pub fn number_picture_words(paragraphs: []Paragraph) void {
    assert(paragraphs.len > 0);
    const last = &paragraphs[paragraphs.len - 1];
    var after: u64 = @as(u64, last.position.?) + last.numbered() + 1;
    for (paragraphs) |*p| {
        const picture = if (p.image) |*image| image else continue;
        if (!picture.svg) continue;
        const size = picture.stored_size();
        assert(p.text.len <= size);
        if (after + size > std.math.maxInt(u32)) return;
        p.words_position = @intCast(after);
        after += @as(u64, size) + 1;
    }
    assert(after > last.position.?);
}

/// Part of a paragraph with a highlight on it.
pub const Mark = struct { para: u32, start: u32, end: u32 };

test "a place counts the characters left out before it, and is found again by them" {
    // "é gone two hidden." with "gone " and ", hid" out of it, and a space at its end
    const p: Paragraph = .{ .text = "\u{e9} two hidden.", .cuts = &.{
        .{ .at = 3, .characters = 5 },
        .{ .at = 7, .characters = 4 },
        .{ .at = 7, .characters = 1 },
        .{ .at = 14, .characters = 1 },
    } };
    try std.testing.expectEqual(@as(u32, 1), p.characters_before(2));
    try std.testing.expectEqual(@as(u32, 7), p.characters_before(3)); // Past "gone "
    try std.testing.expectEqual(@as(u32, 3), p.byte_at(4)); // Inside "gone "
    var byte: u32 = 0;
    while (byte < p.text.len) : (byte += position_step(p.text[byte])) {
        try std.testing.expectEqual(byte, p.byte_at(p.characters_before(byte)));
    }
    const length: u32 = @intCast(p.text.len);
    try std.testing.expectEqual(length, p.byte_at(p.numbered()));
    try std.testing.expectEqual(length, p.byte_at(p.numbered() + 9));
}
