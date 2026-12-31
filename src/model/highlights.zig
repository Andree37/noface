//! Highlights in a book: where they sit in the text, and how they map to a page.
const std = @import("std");
const assert = std.debug.assert;
const unicode = @import("../text/unicode.zig");
const line_of = @import("../text/line.zig").of;
const check = @import("../base/check.zig");
const book_model = @import("book.zig");
const Pos = book_model.Pos;

/// A highlight, plus the Amazon ID that keeps edits on the same record.
pub const Highlight = struct { mark: book_model.Mark, id: []const u8 };

/// Where a highlight starts and ends, which may be on other pages.
pub const Span = struct {
    first_para: u32,
    first_byte: u32,
    last_para: u32,
    last_byte: u32,

    pub fn of(lo: book_model.Word, hi: book_model.Word) Span {
        assert(lo.start <= lo.end);
        assert(hi.start <= hi.end);
        return .{
            .first_para = lo.para,
            .first_byte = lo.start,
            .last_para = hi.para,
            .last_byte = hi.end,
        };
    }
};

/// A highlight's whole range, from all its marks.
pub fn extent(list: []const Highlight, id: []const u8) ?Span {
    var out: ?Span = null;
    for (list) |h| {
        if (!std.mem.eql(u8, h.id, id)) continue;
        const m = h.mark;
        if (out) |*s| {
            const mark_start: Pos = .{ .para = m.para, .byte = m.start };
            if (mark_start.is_before(.{ .para = s.first_para, .byte = s.first_byte })) {
                s.first_para = m.para;
                s.first_byte = m.start;
            }
            assert(s.first_para <= m.para);
            const mark_end: Pos = .{ .para = m.para, .byte = m.end };
            if ((Pos{ .para = s.last_para, .byte = s.last_byte }).is_before(mark_end)) {
                s.last_para = m.para;
                s.last_byte = m.end;
            }
            assert(s.last_para >= m.para);
        } else {
            out = .{
                .first_para = m.para,
                .first_byte = m.start,
                .last_para = m.para,
                .last_byte = m.end,
            };
        }
    }
    if (out) |s| assert(s.first_para <= s.last_para);
    return out;
}

/// The range after dragging one end to `head`. The other end stays where it was, even off
/// this page, or is `fixed`, the on-page word it sits on, once the drag has `crossed` it.
pub fn dragged(
    whole: Span,
    fixed: book_model.Word,
    head: book_model.Word,
    grab_start: bool,
    crossed: bool,
) Span {
    assert(fixed.start <= fixed.end);
    assert(head.start <= head.end);
    if (crossed) return if (grab_start) Span.of(fixed, head) else Span.of(head, fixed);
    var out = whole;
    if (grab_start) {
        out.first_para = head.para;
        out.first_byte = head.start;
        const other_end_stays = out.last_byte == whole.last_byte;
        assert(other_end_stays);
    } else {
        out.last_para = head.para;
        out.last_byte = head.end;
        const other_end_stays = out.first_byte == whole.first_byte;
        assert(other_end_stays);
    }
    return out;
}

/// The start of `s`, at most `max` bytes, ending at a word and never inside a character, for
/// a list of highlights or bookmarks. A byte that isn't UTF-8 is a character of its own.
pub fn excerpt(s: []const u8, max: u32) []const u8 {
    const trimmed = std.mem.trimStart(u8, s, " ");
    if (trimmed.len <= max) return trimmed;
    var end = unicode.start_at_or_before(trimmed, max);
    if (std.mem.lastIndexOfScalar(u8, trimmed[0..end], ' ')) |space| {
        const cuts_little = space > max / 2;
        if (cuts_little) end = @intCast(space);
    }
    assert(end <= max);
    assert(end <= trimmed.len);
    return trimmed[0..end];
}

/// Amazon's short position for the place `byte` in paragraph `p`, which `locate` turns back.
/// Null in a paragraph Amazon doesn't number, or past the largest position (a damaged book).
pub fn short_at(p: *const book_model.Paragraph, byte: u32) ?u32 {
    assert(byte <= p.text.len);
    const chars = p.characters_before(byte);
    const in_picture_words = p.image != null and chars > 0;
    const position = (if (in_picture_words) p.words_position else p.position) orelse return null;
    const short = std.math.add(u32, position, chars) catch return null;
    assert(short >= position);
    return short;
}

/// Finds the paragraph and byte for one of Amazon's short positions.
pub fn locate(paragraphs: []const book_model.Paragraph, short: u32) ?Place {
    return locate_in_pictures(paragraphs, short) orelse locate_in_text(paragraphs, short);
}

const Place = struct { para: u32, byte: u32 };

/// Finds a position in a picture's words, whose numbers come after all the text's
/// (`book_model.number_picture_words`), as many as the picture has bytes.
fn locate_in_pictures(paragraphs: []const book_model.Paragraph, short: u32) ?Place {
    for (paragraphs, 0..) |*p, i| {
        const position = p.words_position orelse continue;
        const numbers_given = p.image.?.stored_size();
        if (short < position or short - position > numbers_given) continue;
        return .{ .para = @intCast(i), .byte = p.byte_at(short - position) };
    }
    return null;
}

/// Finds a position in the last numbered paragraph that starts at it or before.
fn locate_in_text(paragraphs: []const book_model.Paragraph, short: u32) ?Place {
    var found: ?struct { para: u32, position: u32 } = null;
    for (paragraphs, 0..) |p, i| {
        const position = p.position orelse continue;
        if (position > short) break;
        found = .{ .para = @intCast(i), .position = position };
    }
    const f = found orelse return null;
    assert(f.para < paragraphs.len);
    assert(f.position <= short);
    const byte = paragraphs[f.para].byte_at(short - f.position);
    assert(byte <= paragraphs[f.para].text.len);
    return .{ .para = f.para, .byte = byte };
}

/// A highlight or bookmark as it's stored: its id and Amazon's character positions,
/// the device's own notes and noface's own file alike.
pub const Note = struct { id: []const u8, start: u32, end: u32 };

/// The highlights of `notes` laid on the book as `add` lays one made here, each id copied
/// once into `alloc`. A note whose positions aren't the book's is passed over.
pub fn parse(
    alloc: std.mem.Allocator,
    paragraphs: []const book_model.Paragraph,
    notes: []const Note,
) ![]Highlight {
    var out: std.ArrayList(Highlight) = .empty;
    for (notes) |note| {
        const from = locate(paragraphs, note.start) orelse continue;
        const to = locate(paragraphs, note.end) orelse continue;
        assert(from.para < paragraphs.len);
        assert(to.para < paragraphs.len);
        const span: Span = .{
            .first_para = from.para,
            .first_byte = from.byte,
            .last_para = to.para,
            .last_byte = to.byte,
        };
        try add(&out, alloc, paragraphs, try alloc.dupe(u8, note.id), span);
    }
    return out.toOwnedSlice(alloc);
}

/// A highlight's mark in paragraph `para`, from byte `start` to `end`, or null where it
/// covers no letter: every mark covers one at least.
fn piece(para: u32, start: u32, end: u32) ?book_model.Mark {
    if (end <= start) return null;
    return .{ .para = para, .start = start, .end = end };
}

fn overlaps(m: book_model.Mark, w: book_model.Word) bool {
    assert(w.start <= w.end);
    return w.para == m.para and w.start < m.end and w.end > m.start;
}

/// An ID, `prefix` and a number, for a highlight starting at `short` or the nearest number
/// past it that none in `list` or `stored` (every ID the book's notes held) has.
pub fn free_id(
    alloc: std.mem.Allocator,
    comptime prefix: []const u8,
    list: []const Highlight,
    stored: []const []const u8,
    short: u32,
) ![]const u8 {
    assert(list.len < std.math.maxInt(u32));
    assert(stored.len < std.math.maxInt(u32) - list.len);
    const taken_max = list.len + stored.len;
    next: for (0..taken_max + 1) |offset| {
        const candidate = std.math.add(u32, short, @intCast(offset)) catch
            return error.PositionTooLarge;
        var id_buffer: [id_bytes_max(prefix)]u8 = undefined;
        const id = line_of(&id_buffer, prefix ++ "{d}", .{candidate});
        for (list) |h| {
            if (std.mem.eql(u8, h.id, id)) continue :next;
        }
        for (stored) |taken| {
            if (std.mem.eql(u8, taken, id)) continue :next;
        }
        return alloc.dupe(u8, id);
    }
    @panic("more ids are tried than are taken, yet none was free");
}

/// The longest id a note made here has: its `prefix` and the largest u32.
pub fn id_bytes_max(comptime prefix: []const u8) u32 {
    comptime assert(prefix.len > 0);
    return prefix.len + std.fmt.count("{d}", .{std.math.maxInt(u32)});
}

/// Adds a highlight, one mark per paragraph it covers a letter of. One whose ends are the
/// wrong way round, as a damaged note's may be, is put in order.
pub fn add(
    list: *std.ArrayList(Highlight),
    alloc: std.mem.Allocator,
    paragraphs: []const book_model.Paragraph,
    id: []const u8,
    span_given: Span,
) !void {
    const span = ordered(span_given);
    assert(span.first_para <= span.last_para);
    check.that(span.last_para < paragraphs.len, "highlight ends inside the book");
    const count_before = list.items.len;
    var index = span.first_para;
    while (index <= span.last_para) : (index += 1) {
        const first = if (index == span.first_para) span.first_byte else 0;
        const para_len: u32 = @intCast(paragraphs[index].text.len);
        const last = if (index == span.last_para) span.last_byte else para_len;
        const mark = piece(index, first, last) orelse continue;
        try list.append(alloc, .{ .mark = mark, .id = id });
    }
    const paragraphs_crossed = span.last_para - span.first_para + 1;
    assert(list.items.len - count_before <= paragraphs_crossed);
}

/// `span` with its ends swapped if it ends before it starts.
fn ordered(span: Span) Span {
    const last: Pos = .{ .para = span.last_para, .byte = span.last_byte };
    const in_order = !last.is_before(.{ .para = span.first_para, .byte = span.first_byte });
    if (in_order) return span;
    const swapped: Span = .{
        .first_para = span.last_para,
        .first_byte = span.last_byte,
        .last_para = span.first_para,
        .last_byte = span.first_byte,
    };
    assert(swapped.first_para <= swapped.last_para);
    if (swapped.first_para == swapped.last_para) assert(swapped.first_byte < swapped.last_byte);
    return swapped;
}

/// Whether `list[i]` is the first mark of its highlight, which has one per paragraph it
/// covers: for listing or counting each highlight once.
pub fn first_of_id(list: []const Highlight, i: u32) bool {
    assert(i < list.len);
    for (list[0..i]) |earlier| {
        if (std.mem.eql(u8, earlier.id, list[i].id)) {
            assert(i > 0);
            return false;
        }
    }
    return true;
}

/// How many highlights there are, each counted once however many paragraphs it covers.
pub fn count(list: []const Highlight) u32 {
    assert(list.len <= std.math.maxInt(u32));
    var highlights: u32 = 0;
    for (0..list.len) |i| highlights += @intFromBool(first_of_id(list, @intCast(i)));
    assert(highlights <= list.len);
    const has_a_first = highlights > 0;
    if (list.len > 0) assert(has_a_first);
    return highlights;
}

/// Removes every mark of a highlight.
pub fn remove(list: *std.ArrayList(Highlight), id: []const u8) void {
    const count_before = list.items.len;
    var i: u32 = 0;
    while (i < list.items.len) {
        if (std.mem.eql(u8, list.items[i].id, id)) {
            _ = list.orderedRemove(i);
        } else {
            i += 1;
        }
    }
    assert(list.items.len <= count_before);
    for (list.items) |h| assert(!std.mem.eql(u8, h.id, id));
}

/// First and last word of a highlight on this page.
pub fn word_range(
    words: []const book_model.Word,
    list: []const Highlight,
    id: []const u8,
) ?struct { lo: u32, hi: u32 } {
    var lo: ?u32 = null;
    var hi: u32 = 0;
    for (words, 0..) |w, i| {
        for (list) |h| {
            if (!std.mem.eql(u8, h.id, id) or !overlaps(h.mark, w)) continue;
            if (lo == null) lo = @intCast(i);
            hi = @intCast(i);
            break;
        }
    }
    const first = lo orelse return null;
    assert(first <= hi);
    assert(hi < words.len);
    return .{ .lo = first, .hi = hi };
}

/// The ID of the highlight containing a word, if any.
pub fn at_word(list: []const Highlight, w: book_model.Word) ?[]const u8 {
    assert(w.start <= w.end);
    for (list) |h| {
        if (overlaps(h.mark, w)) {
            assert(h.mark.para == w.para);
            return h.id;
        }
    }
    return null;
}

fn sample(content: []const u8, position: u32) book_model.Paragraph {
    return .{ .text = content, .position = position };
}

test "short positions find paragraph and byte" {
    const paras = [_]book_model.Paragraph{ sample("abcdef", 100), sample("\u{e1}bcd", 106) };
    const a = locate(&paras, 102).?;
    try std.testing.expectEqual(@as(u32, 0), a.para);
    try std.testing.expectEqual(@as(u32, 2), a.byte);
    const b = locate(&paras, 107).?;
    try std.testing.expectEqual(@as(u32, 1), b.para);
    const bytes_after_accent = "\u{e1}".len;
    try std.testing.expectEqual(@as(u32, bytes_after_accent), b.byte);
    try std.testing.expect(locate(&paras, 50) == null);
}

/// A drawing whose words are read, and a picture that has none, for the tests.
const test_picture: book_model.Image = .{ .data = "a dozen bytes", .width = 1, .height = 1 };
const test_drawing: book_model.Image = drawing: {
    var drawing = test_picture;
    drawing.svg = true;
    break :drawing drawing;
};

test "a picture's words are numbered after the text, which stays where it was" {
    var paras = [_]book_model.Paragraph{
        .{ .text = "abc" },
        .{ .text = "", .image = test_drawing },
        .{ .text = "", .image = test_picture },
        .{ .text = "", .image = test_drawing },
        .{ .text = "def" },
    };
    book_model.number_positions(&paras);
    const last = short_at(&paras[4], 3).?;
    paras[1].text = "one two";
    paras[3].text = "three";
    book_model.number_positions(&paras);
    book_model.number_picture_words(&paras);
    try std.testing.expectEqual(last, short_at(&paras[4], 3).?);
    try expect_places_found(&paras);
}

/// Every place of every paragraph is found again by its number.
fn expect_places_found(paras: []const book_model.Paragraph) !void {
    assert(paras.len > 0);
    for (paras, 0..) |*p, para| {
        for (0..p.text.len + 1) |byte| {
            const place: Place = .{ .para = @intCast(para), .byte = @intCast(byte) };
            try std.testing.expectEqual(place, locate(paras, short_at(p, place.byte).?));
        }
    }
}

test "a picture's words keep their numbers whatever is read of another's" {
    var paras = [_]book_model.Paragraph{
        .{ .text = "one two", .image = test_drawing },
        .{ .text = "three", .image = test_drawing },
    };
    book_model.number_positions(&paras);
    book_model.number_picture_words(&paras);
    const three = short_at(&paras[1], 1).?;
    paras[0].text = "";
    book_model.number_picture_words(&paras);
    try std.testing.expectEqual(three, short_at(&paras[1], 1).?);
}

test "notes become marks, split across paragraphs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const paras = [_]book_model.Paragraph{ sample("abcdef", 100), sample("ghijkl", 106) };
    const before_the_book: Note = .{ .id = "outside", .start = 1, .end = 2 };
    const notes = [_]Note{
        .{ .id = "kindle.highlight-101", .start = 101, .end = 104 },
        .{ .id = "kindle.highlight-104", .start = 104, .end = 108 },
        before_the_book,
    };
    const list = try parse(arena.allocator(), &paras, &notes);
    try std.testing.expectEqual(@as(u32, 3), list.len);
    try std.testing.expectEqual(@as(u32, 1), list[0].mark.start);
    try std.testing.expectEqual(@as(u32, 4), list[0].mark.end);
    try std.testing.expectEqual(@as(u32, 1), list[2].mark.para);
    try std.testing.expectEqual(@as(u32, 2), list[2].mark.end);
}

test "words map to a highlight" {
    const words = [_]book_model.Word{
        .{ .x = 0, .y = 0, .w = 10, .h = 10, .para = 0, .start = 0, .end = 3 },
        .{ .x = 20, .y = 0, .w = 10, .h = 10, .para = 0, .start = 4, .end = 7 },
        .{ .x = 40, .y = 0, .w = 10, .h = 10, .para = 0, .start = 8, .end = 11 },
    };
    const list = [_]Highlight{.{ .mark = .{ .para = 0, .start = 4, .end = 11 }, .id = "x" }};
    const r = word_range(&words, &list, "x").?;
    try std.testing.expectEqual(@as(u32, 1), r.lo);
    try std.testing.expectEqual(@as(u32, 2), r.hi);
    try std.testing.expect(word_range(&words, &list, "y") == null);
    try std.testing.expectEqualStrings("x", at_word(&list, words[1]).?);
    try std.testing.expect(at_word(&list, words[0]) == null);
}

test "a highlight crossing paragraphs covers both and stays one highlight" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const paras = [_]book_model.Paragraph{
        sample("first para text here", 100),
        sample("second para", 121),
    };
    const words = [_]book_model.Word{
        .{ .x = 0, .y = 0, .w = 10, .h = 10, .para = 0, .start = 11, .end = 15 },
        .{ .x = 0, .y = 20, .w = 10, .h = 10, .para = 0, .start = 16, .end = 20 },
        .{ .x = 0, .y = 40, .w = 10, .h = 10, .para = 1, .start = 0, .end = 6 },
    };
    var list: std.ArrayList(Highlight) = .empty;
    try add(&list, alloc, &paras, "h", Span.of(words[0], words[2]));
    try std.testing.expectEqual(@as(u32, 2), list.items.len);
    try std.testing.expectEqual(@as(u32, 20), list.items[0].mark.end);
    try std.testing.expectEqual(@as(u32, 0), list.items[1].mark.start);
    const r = word_range(&words, list.items, "h").?;
    try std.testing.expectEqual(@as(u32, 0), r.lo);
    try std.testing.expectEqual(@as(u32, 2), r.hi);
    remove(&list, "h");
    try std.testing.expectEqual(@as(u32, 0), list.items.len);
}

test "dragging keeps an end that sits on another page" {
    const whole = Span{ .first_para = 3, .first_byte = 10, .last_para = 8, .last_byte = 40 };
    const list = [_]Highlight{
        .{ .mark = .{ .para = 3, .start = 10, .end = 90 }, .id = "h" },
        .{ .mark = .{ .para = 8, .start = 0, .end = 40 }, .id = "h" },
        .{ .mark = .{ .para = 1, .start = 0, .end = 9 }, .id = "other" },
    };
    try std.testing.expectEqual(whole, extent(&list, "h").?);
    try std.testing.expect(extent(&list, "none") == null);

    const fixed = book_model.Word{
        .x = 0,
        .y = 0,
        .w = 1,
        .h = 1,
        .para = 7,
        .start = 0,
        .end = 4,
    };
    const head = book_model.Word{
        .x = 0,
        .y = 0,
        .w = 1,
        .h = 1,
        .para = 8,
        .start = 50,
        .end = 55,
    };
    const longer = dragged(whole, fixed, head, false, false);
    try std.testing.expectEqual(@as(u32, 3), longer.first_para);
    try std.testing.expectEqual(@as(u32, 10), longer.first_byte);
    try std.testing.expectEqual(@as(u32, 55), longer.last_byte);
}

test "dragging past the other end swaps the ends" {
    const whole = Span{ .first_para = 2, .first_byte = 10, .last_para = 2, .last_byte = 20 };
    const fixed = book_model.Word{
        .x = 0,
        .y = 0,
        .w = 1,
        .h = 1,
        .para = 2,
        .start = 10,
        .end = 14,
    };
    const head = book_model.Word{ .x = 0, .y = 0, .w = 1, .h = 1, .para = 2, .start = 2, .end = 6 };
    const swapped = dragged(whole, fixed, head, false, true);
    try std.testing.expectEqual(@as(u32, 2), swapped.first_byte);
    try std.testing.expectEqual(@as(u32, 14), swapped.last_byte);
}

/// A device's prefix for its highlights' ids, as the tests make them.
const test_prefix = "kindle.highlight-";

test "a new highlight never takes an ID in use" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mark = book_model.Mark{ .para = 0, .start = 0, .end = 1 };
    const list = [_]Highlight{
        .{ .mark = mark, .id = "kindle.highlight-100" },
        .{ .mark = mark, .id = "kindle.highlight-101" },
    };
    const before = try free_id(arena.allocator(), test_prefix, &list, &.{}, 99);
    try std.testing.expectEqualStrings("kindle.highlight-99", before);
    const after = try free_id(arena.allocator(), test_prefix, &list, &.{}, 100);
    try std.testing.expectEqualStrings("kindle.highlight-102", after);
}

test "a new highlight never takes the ID of a stored one that covers no letter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const paragraphs = [_]book_model.Paragraph{.{ .text = "Some text.", .position = 10 }};
    const covers_no_letter: Note = .{ .id = "kindle.highlight-12", .start = 12, .end = 12 };
    const covers_some: Note = .{ .id = "kindle.highlight-14", .start = 14, .end = 17 };
    const notes = [_]Note{ covers_no_letter, covers_some };
    const placed = try parse(arena.allocator(), &paragraphs, &notes);
    try std.testing.expect(placed.len == 1);
    try std.testing.expectEqualStrings("kindle.highlight-12", try free_id(
        arena.allocator(),
        test_prefix,
        placed,
        &.{},
        12,
    ));
    const stored = [_][]const u8{ notes[0].id, notes[1].id };
    const id = try free_id(arena.allocator(), test_prefix, placed, &stored, 12);
    try std.testing.expectEqualStrings("kindle.highlight-13", id);
}

test "a highlight at the largest position has no ID to take, and never overflows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const max = std.math.maxInt(u32);
    const mark = book_model.Mark{ .para = 0, .start = 0, .end = 1 };
    const list = [_]Highlight{.{ .mark = mark, .id = "kindle.highlight-4294967295" }};
    const free = try free_id(arena.allocator(), test_prefix, &.{}, &.{}, max);
    try std.testing.expectEqualStrings("kindle.highlight-4294967295", free);
    const none = free_id(arena.allocator(), test_prefix, &list, &.{}, max);
    try std.testing.expectError(error.PositionTooLarge, none);
}

test "excerpts end at a word and never split a character" {
    try std.testing.expectEqualStrings("short", excerpt("short", 20));
    try std.testing.expectEqualStrings("one two", excerpt("one two three", 10));
    const half_an_accent = "caf\u{e9}".len - 1;
    try std.testing.expectEqualStrings("caf", excerpt("caf\u{e9}", half_an_accent));
    try std.testing.expectEqualStrings("lead", excerpt("  lead", 20));
}

test "an excerpt of text that isn't UTF-8 is cut where it's asked" {
    const cp1252_dashes = "a" ++ @as([12]u8, @splat(0x97));
    try std.testing.expect(excerpt(cp1252_dashes, 8).len <= 8);
    const shift_jis_kana = [_]u8{ 0x83, 0x41, 0x83, 0x43, 0x83, 0x45 };
    const kana = shift_jis_kana ++ shift_jis_kana ++ shift_jis_kana ++ shift_jis_kana;
    try std.testing.expect(excerpt(&kana, 10).len <= 10);
}

test "a highlight over several paragraphs counts once" {
    const list = [_]Highlight{
        .{ .id = "a", .mark = .{ .para = 0, .start = 0, .end = 3 } },
        .{ .id = "a", .mark = .{ .para = 1, .start = 0, .end = 3 } },
        .{ .id = "b", .mark = .{ .para = 2, .start = 0, .end = 3 } },
    };
    try std.testing.expectEqual(@as(u32, 2), count(&list));
    try std.testing.expect(first_of_id(&list, 0));
    try std.testing.expect(!first_of_id(&list, 1));
    try std.testing.expect(first_of_id(&list, 2));
}

test "a highlight that ends before it starts is added in order, not refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const paras = [_]book_model.Paragraph{ sample("first para", 100), sample("second", 111) };
    var list: std.ArrayList(Highlight) = .empty;
    const backwards = Span{ .first_para = 1, .first_byte = 3, .last_para = 0, .last_byte = 6 };
    try add(&list, arena.allocator(), &paras, "h", backwards);
    try std.testing.expectEqual(@as(u32, 2), list.items.len);
    try std.testing.expectEqual(@as(u32, 6), list.items[0].mark.start);
    try std.testing.expectEqual(@as(u32, 3), list.items[1].mark.end);
    const reversed = Span{ .first_para = 0, .first_byte = 5, .last_para = 0, .last_byte = 2 };
    try add(&list, arena.allocator(), &paras, "g", reversed);
    try std.testing.expectEqual(@as(u32, 2), list.items[2].mark.start);
    try std.testing.expectEqual(@as(u32, 5), list.items[2].mark.end);
}

test "a highlight's pieces that cover no letter are no marks" {
    const paragraphs = [_]book_model.Paragraph{
        .{ .text = "First paragraph." },
        .{ .text = "" },
        .{ .text = "Third." },
    };
    var list: std.ArrayList(Highlight) = .empty;
    defer list.deinit(std.testing.allocator);
    const middle_of_first = 6;
    const start_of_third = 0;
    const span: Span = .{
        .first_para = 0,
        .first_byte = middle_of_first,
        .last_para = 2,
        .last_byte = start_of_third,
    };
    try add(&list, std.testing.allocator, &paragraphs, "h", span);
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expectEqual(@as(u32, 0), list.items[0].mark.para);
    for (list.items) |h| try std.testing.expect(h.mark.start < h.mark.end);
}

test "finding a free id leaves nothing allocated but the one it gives" {
    const stored = [_][]const u8{
        "kindle.highlight-12",
        "kindle.highlight-13",
        "kindle.highlight-14",
    };
    const id = try free_id(std.testing.allocator, test_prefix, &.{}, &stored, 12);
    defer std.testing.allocator.free(id);
    try std.testing.expectEqualStrings("kindle.highlight-15", id);
}
