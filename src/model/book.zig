//! A book as noface holds it, whatever format it came from: paragraphs with their look,
//! links, pictures and contents. Parsers fill it; layout and screens read it.
const std = @import("std");
const assert = std.debug.assert;
const unicode = @import("../text/unicode.zig");
const page_ink = @import("page_ink.zig");
const Table = @import("table.zig").Table;
const list_marker = @import("../text/list_marker.zig");

/// What a book's bytes say it is (formats.zig `kind`): one of the device family's own formats,
/// a PDF, or an EPUB. Here, for what may not reach the device's formats (the library).
pub const Kind = enum {
    device,
    pdf,
    epub,

    /// Whether a book of this kind is laid out by its file, its pages drawn as the file has
    /// them, not flowed by noface's own layout.
    pub fn fixed_layout(k: Kind) bool {
        return switch (k) {
            .pdf => true,
            .device, .epub => false,
        };
    }
};

/// What tells a book's kind from its bytes, for whatever may not reach the device's formats
/// itself: null for a file of no format noface opens.
pub const KindOf = fn ([]const u8) ?Kind;

/// A byte range of a paragraph that links to another paragraph.
pub const Link = struct {
    start: u32,
    end: u32,
    target: u32,
    /// The target is an anchor partway into its paragraph (a page marker, say), so it can't
    /// be where a note begins.
    inside: bool = false,
};

/// How text is set: weight, slant, size, alignment and spacing around it.
pub const Look = struct {
    bold: bool = false,
    italic: bool = false,
    /// Its small letters set as small capitals.
    small_caps: bool = false,
    case: Case = .own,
    lines: Lines = .{},
    /// Index into `size_scales`.
    size: u8 = normal_size,
    alignment: Alignment = .auto,
    /// Its book's own: never set as body text, whatever its size.
    heading: bool = false,
    /// How far in from each margin it's set, in tenths of an em.
    left: u16 = 0,
    right: u16 = 0,
    /// How far in from `left` its first line starts, or out when negative, in tenths of an
    /// em: null for the reader's own indent.
    first_line: ?i16 = null,
    /// It's in a block whose first line hangs out to the left, so none of its lines takes the
    /// reader's indent.
    hangs: bool = false,
    /// The space around it, in tenths of a line.
    space_before: u8 = 0,
    space_after: u8 = 0,
    /// A rule across the middle of the space before it.
    rule_before: bool = false,

    pub const Alignment = enum { auto, left, center, right, justify };
};

/// The letters text is shown in, whatever it's written in: as it is, all capitals, none, or
/// each word's first.
pub const Case = enum { own, upper, lower, title };

/// The lines drawn along text: under it, and through it.
pub const Lines = packed struct(u2) {
    under: bool = false,
    through: bool = false,

    pub fn with(lines: Lines, more: Lines) Lines {
        const both: u2 = @as(u2, @bitCast(lines)) | @as(u2, @bitCast(more));
        return @bitCast(both);
    }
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
    for (size_class_bounds, size_scales[0..size_class_bounds.len], size_scales[1..]) |b, lo, hi| {
        const between_the_two_it_divides = lo < b and b < hi;
        assert(between_the_two_it_divides);
    }
}

/// Snaps a book's size (1.0 is body text) to the nearest step in `size_scales`: to the
/// largest for one that's no number.
pub fn size_class(rem: f64) u8 {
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

/// Text over part of a paragraph set apart from its look: in weight, slant, letters or lines,
/// each null where it's as the look says, or raised or lowered.
pub const Run = struct {
    start: u32,
    end: u32,
    bold: ?bool = null,
    italic: ?bool = null,
    small_caps: ?bool = null,
    case: ?Case = null,
    lines: ?Lines = null,
    level: Level = .base,
};

/// Text a paragraph shows that its markup asks for and the book doesn't write: a quotation's
/// marks, a fraction's bar. Beside its text, whose characters places and highlights count.
// CSS Generated Content 3
pub const Insert = struct { at: u32, side: Side, text: []const u8 };
/// Whether an insert is set after the character that ends at its place, or before the one
/// that starts there; and like that one.
pub const Side = enum { after, before };

/// A picture in the text, still encoded, in a format gfx/picture_header.zig reads the size of,
/// and its size in pixels.
pub const Image = struct {
    /// Borrowed from the book's file, or for an SVG written into a chapter's markup, a copy
    /// the book holds.
    data: []const u8,
    width: u32,
    height: u32,
    /// Its size inflated, for one its book keeps deflated till it's drawn.
    inflate_to: ?u32 = null,
    /// An SVG, drawn (render/svg.zig), as its header said; else a picture decoded.
    svg: bool = false,
    /// The pictures an SVG names, read by the book's reader as any of its pictures, so
    /// drawing it reads nothing of the book. A part's own parts are none.
    parts: []const Part = &.{},
    /// The style sheets of the chapter an SVG is written into, in one copy all of the
    /// chapter's share. None for one in a file of its own, which a page's never reach.
    styles: []const []const u8 = &.{},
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
    /// What its markup shows beside its text, by place, those after a character before those
    /// before the next.
    inserts: []const Insert = &.{},
    /// Its list's marker, on its first line; its paragraph is a list item's first.
    marker: ?list_marker.Marker = null,
    /// How many lists it's inside: how far in it's set.
    list_depth: u8 = 0,
    /// The book's text left out of `text`, in order, which its places still count.
    cuts: []const Cut = &.{},
    section: u32 = 0,
    /// The position ID Amazon uses for this text.
    element: u32 = 0,
    /// Amazon's number for its first character; null if it has none.
    position: ?u32 = null,
    /// The number of the start of a picture's words (`number_picture_words`): null for any
    /// paragraph with none.
    words_position: ?u32 = null,
    /// Part of a note, so hidden from the flow.
    note: bool = false,
    /// First paragraph of a note: what references point at.
    note_start: bool = false,
    /// Text the book hides (HTML's `hidden`): never shown, but still a paragraph, so
    /// places saved by a paragraph's number stay on theirs.
    hidden: bool = false,
    /// Starts a page of its own, as `PageStarts` decides from the book.
    page_start: bool = false,
    /// From a chapter or picture noface 0.2.0 couldn't find: places and notes it saved
    /// number without it (`text_index_from_0_2`, `position_from_0_2`).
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

    /// The characters of the book's text before `byte` of this one's, those left out of it
    /// too, so a place counts the same whatever is left out. `byte_at` turns it back.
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
        var cut_from: u32 = 0;
        var passed: u64 = 0;
        for (p.cuts) |cut| {
            assert(cut.at >= cut_from);
            const until = passed + char_offset(p.text[cut_from..], cut.at - cut_from);
            if (characters < until) break;
            const left_out = characters < until + cut.characters;
            if (left_out) return cut.at;
            cut_from = cut.at;
            passed = until + cut.characters;
        }
        assert(passed <= characters);
        return cut_from + byte_offset(p.text[cut_from..], characters - passed);
    }
};

/// Where a book starts its pages, by one rule for every format: at each section (a chapter's
/// file, say), and at a top heading once running text has come since a page last started.
pub const PageStarts = struct {
    /// The next paragraph made starts a page.
    next: bool = false,
    /// Running text has come since a page last started.
    running: bool = false,
    /// The first paragraph made since running text last came (a chapter's number, an
    /// ornament), where a title's page starts. Null while running text is last.
    lead: ?u32 = null,

    /// A section begins: its first paragraph starts a page.
    pub fn section(s: *PageStarts) void {
        s.next = true;
        s.running = false;
        s.lead = null;
    }

    /// The book's top heading begins. After running text it starts a page, from what leads
    /// into it: a paragraph already made, to be marked so, or null for none to mark.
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
        const running_text = !in_heading and is_running(text);
        const may_lead_into_a_title = s.running and s.lead == null;
        if (running_text) {
            s.running = true;
            s.lead = null;
        } else if (may_lead_into_a_title) {
            s.lead = index;
        }
        assert(!s.next);
        return starts;
    }
};

/// Whether `text` is running text: a letter is followed by a sentence's end somewhere, in any
/// script. A chapter's number ("1."), a label ("PART TWO") or an ornament ("* * *") isn't.
pub fn is_running(text: []const u8) bool {
    var after_letter = false;
    var characters = unicode.Characters{ .text = text };
    while (characters.next()) |c| {
        if (after_letter and unicode.ends_sentence(c.cp)) return true;
        after_letter = unicode.is_letter(c.cp);
    }
    return false;
}

/// Whether paragraph `p` puts ink on a page from byte `from` on, as the layout sets it
/// (layout/text.zig `layout_page`): a word, or from its start, the picture it stands for.
pub fn inks_from(p: Paragraph, from: u32) bool {
    assert(from <= p.text.len);
    if (!p.flows()) return false;
    if (p.image != null) return from == 0;
    return !is_blank(p.text[from..]);
}

/// Whether anything from `at` to the book's end puts ink on a page: nothing does past its last
/// word, nor from a place outside its text, as a saved one may be.
pub fn inked_after(paragraphs: []const Paragraph, at: Pos) bool {
    if (at.para >= paragraphs.len) return false;
    if (inks_from(paragraphs[at.para], at.byte)) return true;
    for (paragraphs[at.para + 1 ..]) |p| {
        if (inks_from(p, 0)) return true;
    }
    return false;
}

/// Whether `text` puts no ink on a page: only spaces of any width and characters drawn
/// as nothing (a zero-width space), by Unicode's rules.
pub fn is_blank(text: []const u8) bool {
    var characters = unicode.Characters{ .text = text };
    while (characters.next()) |c| {
        if (!unicode.is_space(c.cp) and !unicode.is_invisible(c.cp)) return false;
    }
    return true;
}

test "a title starts a page after running text, from what leads into it" {
    var s: PageStarts = .{};
    const nothing_marked: ?u32 = null;
    s.section();
    const number_opens_its_file = s.take(0, "1", false);
    try std.testing.expect(number_opens_its_file);
    try std.testing.expectEqual(nothing_marked, s.top_heading());
    const title_starts_another = s.take(1, "Loomings", true);
    try std.testing.expect(!title_starts_another);
    try std.testing.expect(!s.take(2, "Call me Ishmael. Some years ago.", false));
    const label = 3;
    const ornament = 4;
    try std.testing.expect(!s.take(label, "Chapter 2", false));
    try std.testing.expect(!s.take(ornament, "", false));
    try std.testing.expectEqual(@as(?u32, label), s.top_heading());
    try std.testing.expect(!s.take(5, "The Carpet-Bag", true));
    const second_line_of_title = s.top_heading();
    try std.testing.expectEqual(nothing_marked, second_line_of_title);
}

test "a title right after running text starts its page itself" {
    var s: PageStarts = .{};
    try std.testing.expect(!s.take(0, "I stuffed a shirt or two.", false));
    try std.testing.expectEqual(@as(?u32, null), s.top_heading());
    try std.testing.expect(s.take(1, "THE ROAD", true));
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

/// Whether any paragraph is one 0.2.0 didn't read, so what it saved numbers them its own way.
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
    const past_the_book_by = old - old_count;
    return new_count + past_the_book_by;
}

/// Amazon's number (`Paragraph.position`) for the character 0.2.0 numbered `old`, which
/// counted only the paragraphs it read. One past the book is still past it, by as much.
pub fn position_from_0_2(paragraphs: []const Paragraph, old: u32) u32 {
    var old_position: u32 = first_position;
    for (paragraphs) |p| {
        if (p.skipped_by_0_2) continue;
        const span = p.numbered() + 1;
        if (old < old_position + span) {
            const into = old -| old_position;
            return (p.position orelse return old) + into;
        }
        old_position += span;
    }
    assert(paragraphs.len > 0);
    const last = paragraphs[paragraphs.len - 1];
    const new_end = (last.position orelse 0) + last.numbered() + 1;
    const past_the_book_by = old -| old_position;
    return new_end +| past_the_book_by;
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
            const pictures_only_push_it_on = i >= index;
            assert(pictures_only_push_it_on);
            return @intCast(i);
        }
        count += 1;
    }
    assert(count <= paragraphs.len);
    return @intCast(paragraphs.len);
}

/// How many bytes a character at `lead` takes in a saved position: as many as its first byte
/// says, one for a byte that starts none. The same since 0.2.0, in text that isn't UTF-8 too.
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
    const each_takes_a_byte = chars <= bytes;
    assert(each_takes_a_byte);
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
    /// Those whose rows are set in columns, in the text's order.
    tables: []const Table = &.{},
    sections: u32,
    /// Its pages laid out by the file itself (a PDF): a paragraph a page, its text, the page
    /// drawn as the file draws it.
    fixed_layout: bool = false,
    /// A fixed layout's pages' ink, as their text lays it out, by page (null for one with no
    /// text), for cropping margins. None for any other book.
    page_ink: []const ?page_ink.Shape = &.{},
};

/// A book laid out by its file (a PDF), as its parse and what was saved of it both make it: a
/// paragraph a page, `paragraphs` the pages' text, `ink` where each lays out its ink.
pub fn fixed(paragraphs: []Paragraph, ink: []const ?page_ink.Shape) Book {
    assert(paragraphs.len > 0);
    assert(ink.len == paragraphs.len);
    for (paragraphs) |*p| p.page_start = true;
    number_positions(paragraphs);
    return .{
        .paragraphs = paragraphs,
        .sections = @intCast(paragraphs.len),
        .fixed_layout = true,
        .page_ink = ink,
    };
}

/// Shows a book whose text paragraphs are mostly bold as regular, bold being its normal
/// weight, so the reader's Bold switch still does something. Bold words in it stay bold.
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
    const bold_is_its_normal = bold * 2 > text;
    if (!bold_is_its_normal) return;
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

test "places 0.2.0 saved are found past the chapter it couldn't read" {
    var paras = [_]Paragraph{
        .{ .text = "one" },
        .{ .text = "two", .skipped_by_0_2 = true },
        .{ .text = "three", .skipped_by_0_2 = true },
        .{ .text = "four" },
    };
    number_positions(&paras);
    const four = &paras[3];
    try std.testing.expect(numbered_otherwise_by_0_2(&paras));
    try std.testing.expectEqual(@as(u32, 0), text_index_from_0_2(&paras, 0));
    try std.testing.expectEqual(@as(u32, 3), text_index_from_0_2(&paras, 1));
    const old_in_one = 2;
    try std.testing.expectEqual(@as(u32, old_in_one), position_from_0_2(&paras, old_in_one));
    const old_four = first_position + "one".len + 1;
    const its_o = position_from_0_2(&paras, old_four + 1);
    try std.testing.expectEqual(four.position.? + 1, its_o);
    const end = four.position.? + "four".len + 1;
    try std.testing.expect(position_from_0_2(&paras, 99) >= end);
    const furthest = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(u32, furthest), position_from_0_2(&paras, furthest));
    const all_skipped = paras[1..3];
    try std.testing.expect(position_from_0_2(all_skipped, 0) > paras[2].position.?);
}

test "byte and character offsets agree" {
    try std.testing.expectEqual(@as(u32, 2), char_offset("\u{e1}bc", 3));
    try std.testing.expectEqual(@as(u32, 0), char_offset("abc", 0));
}

test "text that isn't UTF-8 is counted as 0.2.0 counted it, by what each byte declares" {
    const latin_1_e_declaring_three_bytes = "caf\xe9 au lait";
    const text = latin_1_e_declaring_three_bytes;
    try std.testing.expectEqual(@as(u32, 5), char_offset(text, 7));
    try std.testing.expectEqual(@as(u32, 6), byte_offset(text, 4));
}

test "book sizes snap to the reader's steps" {
    try std.testing.expectEqual(@as(u8, 0), size_class(0.8));
    try std.testing.expectEqual(@as(u8, 1), size_class(1.0));
    try std.testing.expectEqual(@as(u8, 2), size_class(1.125));
    try std.testing.expectEqual(@as(u8, 3), size_class(1.5));
    try std.testing.expectEqual(@as(u8, 4), size_class(2.0));
    try std.testing.expectEqual(@as(u8, 4), size_class(std.math.nan(f64)));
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

/// The last page starting at or before a place, or the first for a place before them all, as
/// when pages are laid out from the reader's place. Halves, as each page starts past the last.
pub fn page_containing(pages: []const Pos, para: u32, byte: u32) u32 {
    assert(pages.len > 0);
    assert(pages.len <= std.math.maxInt(u32));
    const at = Pos{ .para = para, .byte = byte };
    var started: u32 = 0;
    var not_started: u32 = @intCast(pages.len);
    while (started < not_started) {
        const middle = started + (not_started - started) / 2;
        if (at.is_before(pages[middle])) not_started = middle else started = middle + 1;
    }
    const found = started -| 1;
    assert(found < pages.len);
    if (started > 0) assert(!at.is_before(pages[found]));
    if (found + 1 < pages.len) assert(at.is_before(pages[found + 1]));
    return found;
}

test "the page holding a place is the one a walk over every page finds" {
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
        const starts_later_in_the_book = random.uintLessThan(u32, 3);
        const count = random.intRangeAtMost(u32, 1, pages.len);
        var at = Pos{ .para = starts_later_in_the_book, .byte = 0 };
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
    /// Its box is its line's whole height, every letter inside it. False for a word in a PDF
    /// or a picture, whose letters may reach past its font's size (pdf/walk.zig).
    box_is_line: bool = true,
    /// It's the first of a line, or of one in a table's column.
    starts_line: bool = false,
};

/// The number of a book's first character: 1 since noface's first version, as saved IDs and
/// places count.
const first_position = 1;

/// Numbers `paragraphs`' characters the way Kindle books are, so highlights and bookmarks work
/// the same way in every format.
pub fn number_positions(paragraphs: []Paragraph) void {
    assert(paragraphs.len > 0);
    var position: u32 = first_position;
    for (paragraphs) |*paragraph| {
        paragraph.position = position;
        position += paragraph.numbered() + 1;
    }
    assert(paragraphs[0].position.? == first_position);
    assert(paragraphs[paragraphs.len - 1].position.? < position);
}

/// Numbers the words in `paragraphs`' SVGs, each given as many as its markup has bytes, after
/// all the text's numbers, which stay as they are. One past the largest number has none.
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
    const gone = "gone ";
    const p: Paragraph = .{ .text = "\u{e9} two hidden.", .cuts = &.{
        .{ .at = 3, .characters = gone.len },
        .{ .at = 7, .characters = 4 },
        .{ .at = 7, .characters = 1 },
        .{ .at = 14, .characters = 1 },
    } };
    try std.testing.expectEqual(@as(u32, 1), p.characters_before(2));
    const past_gone = 2 + gone.len;
    try std.testing.expectEqual(@as(u32, past_gone), p.characters_before(3));
    const inside_gone = 4;
    try std.testing.expectEqual(@as(u32, 3), p.byte_at(inside_gone));
    var byte: u32 = 0;
    while (byte < p.text.len) : (byte += position_step(p.text[byte])) {
        try std.testing.expectEqual(byte, p.byte_at(p.characters_before(byte)));
    }
    const length: u32 = @intCast(p.text.len);
    try std.testing.expectEqual(length, p.byte_at(p.numbered()));
    try std.testing.expectEqual(length, p.byte_at(p.numbered() + 9));
}
