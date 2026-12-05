//! Page breaks saved per book, so opening a book doesn't lay out every page again, and
//! with them the book's words counted (words.zig), so they aren't counted again either.
//!
//! Breaks depend on the book, the reader's settings, the screen, and the code that
//! sets text. All of that goes into a key; a saved file with another key is ignored
//! and replaced. The code's part is `layout_version`, raised by hand when the layout
//! breaks pages differently. A scenario ("the layout breaks pages where …") lays out
//! the test book and compares where its pages break with those recorded, so a change
//! that moves breaks fails until the version is raised, and one that doesn't (a
//! comment, a test, drawing alone) leaves every reader's saved breaks in place.
const std = @import("std");
const assert = std.debug.assert;
const settings_model = @import("../../model/settings.zig");
const book_model = @import("../../model/book.zig");
const file = @import("../../sys/file.zig");
const state = @import("../../sys/state.zig");
const app = @import("../../app.zig");
const paginate = @import("paginate.zig");
const hyphen = @import("../../layout/hyphen.zig");
const Words = @import("words.zig").Words;

const magic = "NFPG";

/// Raised by hand when the layout breaks pages differently, so saved breaks are laid
/// out again; the scenario that checks the recorded page breaks says when
/// (src/testdata/recorded/<model>/breaks.txt).
/// 4: a note's mark is told by its letters in any script (model/notes.zig `is_mark`),
/// so a book with marks in Cyrillic or Japanese flows otherwise.
/// 5: a word holding a byte that isn't UTF-8 has its width (it had none); a tag that
/// closes itself (`<i/>`) styles nothing after it; a note set smaller opens with its
/// mark run into its text; and a link a picture or line break cuts still marks its
/// note. Pages saved by 0.2.0 would skip lines.
/// 6: each of the book's sections (a title page, a chapter's file) starts a page.
/// 7: and so does its top heading (an <h1>, a KFX heading of level 1), a title.
/// 8: a title only after running text, what leads into it kept with it
/// (model/book.zig `PageStarts`); a blank line alone on a page is no page to break after.
/// 9: running text is a sentence's end, in any script; a title's page starts at what
/// leads into it; a blank line carried onto a page takes no room, nor keeps a picture
/// off it.
/// 10: the words before each paragraph are saved after the breaks, the files before
/// holding none.
const layout_version: u64 = 10;

/// Everything the breaks depend on: the screen, the settings, and the book's text as
/// it's laid out, its hyphenation's language too.
pub fn key(a: *const app.App, book_bytes: u64, book_text: paginate.Text) u64 {
    assert(a.display.screen.width > 0);
    assert(a.display.screen.height > 0);
    var h = std.hash.Wyhash.init(layout_version);
    const s = a.user.settings;
    const l = a.layout;
    const parts = [_]u64{
        Words.count_version,
        book_bytes,
        hyphenation_part(book_text.hyphenator),
        a.display.screen.width,
        a.display.screen.height,
        @bitCast(@as(i64, l.margin_top)),
        @bitCast(@as(i64, l.margin_bottom)),
        @as(u32, @bitCast(l.indent)),
    };
    h.update(std.mem.sliceAsBytes(&parts));
    // Every setting that moves breaks, so a new one can't be left out by mistake
    inline for (@typeInfo(settings_model.Settings).@"struct".field_names) |name| {
        if (comptime settings_model.moves_breaks(name)) {
            const value: u64 = key_setting(name, @field(s, name), a.families());
            h.update(std.mem.asBytes(&value));
        }
    }
    return h.final();
}

/// Hyphenation's part of the key: its language, or none, so breaks laid out without
/// it, or with another language's, never serve it.
fn hyphenation_part(hyphenator: ?*const hyphen.Hyphenator) u64 {
    const made = hyphenator orelse return 0;
    return 1 + @as(u64, @backingInt(made.lang));
}

/// One setting's part of the key: a switch as 0 or 1, a choice by its number.
fn key_setting(comptime name: []const u8, value: anytype, families: settings_model.Families) u64 {
    return switch (@typeInfo(@TypeOf(value))) {
        .bool => @intFromBool(value),
        // The typeface drawn, by its name: a font whose file is gone for now is drawn
        // in the first, and breaks laid out so mustn't serve it once it's back
        .@"struct" => if (@TypeOf(value) == settings_model.Family)
            std.hash.Wyhash.hash(0, families.names[value.index(families)])
        else
            @compileError("page_store.key: say how to key the setting " ++ name),
        .int => |int| blk: {
            if (int.signedness != .unsigned or int.bits > 64) {
                @compileError("page_store.key: say how to key the setting " ++ name);
            }
            break :blk value;
        },
        else => @compileError("page_store.key: say how to key the setting " ++ name),
    };
}

/// "<dir>/pages-<book>", beside the book's state file "<dir>/state-<book>".
pub fn path_for(buf: []u8, state_path: []const u8) ![:0]u8 {
    assert(state_path.len > 0);
    const path = try state.sibling(buf, state_path, .pages);
    assert(path.len < buf.len); // Room for the sentinel too
    return path;
}

/// The magic, the key, then the page count; each page's break follows in 8 bytes, then
/// the words before each paragraph and the whole book's (`Words.before`), 8 bytes each,
/// and last a hash of those words' bytes.
pub const header_len = magic.len + 8 + 4;
const page_len = 8;
const word_len = 8;
const words_hash_len = 8;

comptime {
    // The header's offsets below are written out by hand
    assert(magic.len == 4);
    assert(header_len == 16);
    assert(page_len == 2 * @sizeOf(u32));
    assert(word_len == @sizeOf(u64)); // `Words.before`'s
}

/// What's saved for a book: its pages' breaks and its words, both in the memory they
/// were read into.
pub const Stored = struct {
    pages: []const book_model.Pos,
    words: Words,
};

/// The saved breaks and words, or null when there are none for this key.
pub fn load(
    alloc: std.mem.Allocator,
    path: [*:0]const u8,
    want: u64,
    paragraphs: []const book_model.Paragraph,
) ?Stored {
    assert(std.mem.len(path) > 0);
    const data = file.map(path) catch return null;
    defer file.unmap(data);
    const stored = decode(alloc, data, want, paragraphs) orelse return null;
    assert(stored.pages.len > 0);
    assert(stored.words.before.len == paragraphs.len + 1);
    return stored;
}

pub fn save(
    alloc: std.mem.Allocator,
    path: [*:0]const u8,
    k: u64,
    stored: Stored,
) void {
    assert(std.mem.len(path) > 0);
    const pages = stored.pages;
    assert(pages.len > 0);
    // The breaks move forward as they're saved, as `decode` insists when they're read back
    for (pages[1..], pages[0 .. pages.len - 1]) |page, previous| {
        assert(previous.is_before(page));
    }
    // Not saving only costs laying the book out again next time
    const bytes = encode(alloc, k, stored) catch return;
    defer alloc.free(bytes);
    _ = file.write_small(path, bytes); // Unwritten, it's laid out again, as above
}

pub fn encode(alloc: std.mem.Allocator, k: u64, stored: Stored) ![]u8 {
    const pages = stored.pages;
    const before = stored.words.before;
    assert(before.len > 1); // A book has a paragraph at least
    assert(before[0] == 0);
    const count: u32 = @intCast(pages.len);
    const words_at = header_len + pages.len * page_len;
    const words_end = words_at + before.len * word_len;
    const out = try alloc.alloc(u8, words_end + words_hash_len);
    @memcpy(out[0..magic.len], magic);
    std.mem.writeInt(u64, out[4..12], k, .little);
    std.mem.writeInt(u32, out[12..16], count, .little);
    for (pages, 0..) |p, i| {
        const at = header_len + i * page_len;
        std.mem.writeInt(u32, out[at..][0..4], @intCast(p.para), .little);
        std.mem.writeInt(u32, out[at + 4 ..][0..4], @intCast(p.byte), .little);
    }
    for (before, 0..) |w, i| {
        std.mem.writeInt(u64, out[words_at + i * word_len ..][0..word_len], w, .little);
    }
    const hash = std.hash.Wyhash.hash(0, out[words_at..words_end]);
    std.mem.writeInt(u64, out[words_end..][0..words_hash_len], hash, .little);
    assert(std.mem.readInt(u32, out[12..16], .little) == pages.len);
    assert(breaks_len(out[0..header_len]).? == words_at - header_len);
    return out;
}

/// The bytes of breaks following the header `header`, as many as its page count says,
/// or null for a header that isn't a pages file's.
pub fn breaks_len(header: *const [header_len]u8) ?u64 {
    if (!std.mem.eql(u8, header[0..magic.len], magic)) return null;
    const count = std.mem.readInt(u32, header[12..16], .little);
    return @as(u64, count) * page_len;
}

/// Reads saved breaks and words. The file comes from disk, so anything off means "not
/// saved": a break past the book's last paragraph or past its paragraph's text, a first
/// page that isn't the book's start, or words for another count of paragraphs, not
/// counted forward, or not as hashed.
pub fn decode(
    alloc: std.mem.Allocator,
    data: []const u8,
    want: u64,
    paragraphs: []const book_model.Paragraph,
) ?Stored {
    if (data.len < header_len) return null;
    if (!std.mem.eql(u8, data[0..magic.len], magic)) return null;
    if (std.mem.readInt(u64, data[4..12], .little) != want) return null;
    const count = std.mem.readInt(u32, data[12..16], .little);
    if (count == 0) return null;
    const words_at = header_len + @as(u64, count) * page_len;
    const words_end = words_at + (@as(u64, paragraphs.len) + 1) * word_len;
    if (data.len != words_end + words_hash_len) return null;
    const pages = alloc.alloc(book_model.Pos, count) catch return null;
    for (pages, 0..) |*p, i| {
        const at = header_len + i * page_len;
        p.* = .{
            .para = std.mem.readInt(u32, data[at..][0..4], .little),
            .byte = std.mem.readInt(u32, data[at + 4 ..][0..4], .little),
        };
        const previous = if (i > 0) pages[i - 1] else null;
        if (!decode_fits(paragraphs, previous, p.*)) {
            alloc.free(pages);
            return null;
        }
    }
    // Both inside the file, as its length was checked against them
    const words_bytes = data[@intCast(words_at)..@intCast(words_end)];
    const words = decode_words(alloc, words_bytes, data[@intCast(words_end)..]) orelse {
        alloc.free(pages);
        return null;
    };
    // What the checks above let through: a page on every break, all inside the book,
    // and words before each paragraph and after the last
    assert(pages.len == count);
    assert(pages[pages.len - 1].para < paragraphs.len);
    assert(words.before.len == paragraphs.len + 1);
    return .{ .pages = pages, .words = words };
}

/// The words before each paragraph read back from `bytes`, hashed as `hash` says, or
/// null when they aren't, or don't start at none and count forward.
fn decode_words(alloc: std.mem.Allocator, bytes: []const u8, hash: []const u8) ?Words {
    assert(bytes.len % word_len == 0);
    assert(hash.len == words_hash_len);
    const hashed = std.mem.readInt(u64, hash[0..words_hash_len], .little);
    if (std.hash.Wyhash.hash(0, bytes) != hashed) return null;
    const before = alloc.alloc(u64, bytes.len / word_len) catch return null;
    for (before, 0..) |*w, i| {
        w.* = std.mem.readInt(u64, bytes[i * word_len ..][0..word_len], .little);
    }
    const forward = for (before[1..], before[0 .. before.len - 1]) |w, previous| {
        if (w < previous) break false;
    } else true;
    if (before[0] != 0 or !forward) {
        alloc.free(before);
        return null;
    }
    return .{ .before = before };
}

/// Whether a break read back can follow `previous` (null for the first page): inside
/// the book's text, and moving forward from the book's start.
fn decode_fits(
    paragraphs: []const book_model.Paragraph,
    previous: ?book_model.Pos,
    p: book_model.Pos,
) bool {
    if (p.para >= paragraphs.len) return false;
    // At most the paragraph's end: an empty paragraph breaks at its byte 0
    if (p.byte > paragraphs[p.para].text.len) return false;
    const after = previous orelse return std.meta.eql(p, book_model.Pos{});
    return after.is_before(p);
}

/// A book of ten paragraphs of 64 letters, for reading breaks back against, and the
/// words before each of its paragraphs, as if each held one.
const test_letters: [64]u8 = @splat('a');
const test_book: [10]book_model.Paragraph = @splat(.{ .text = &test_letters });
const test_words: Words = .{ .before = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 } };

/// Encodes `pages` with the test book's words, in `alloc`.
fn test_encode(alloc: std.mem.Allocator, k: u64, pages: []const book_model.Pos) ![]u8 {
    return encode(alloc, k, .{ .pages = pages, .words = test_words });
}

/// Frees what `decode` read back.
fn test_free(alloc: std.mem.Allocator, stored: Stored) void {
    alloc.free(stored.pages);
    alloc.free(stored.words.before);
}

test "saved breaks and words come back only for the same key" {
    const alloc = std.testing.allocator;
    const pages = [_]book_model.Pos{ .{}, .{ .para = 3, .byte = 40 }, .{ .para = 9, .byte = 0 } };
    const bytes = try test_encode(alloc, 42, &pages);
    defer alloc.free(bytes);
    const back = decode(alloc, bytes, 42, &test_book).?;
    defer test_free(alloc, back);
    try std.testing.expectEqualSlices(book_model.Pos, &pages, back.pages);
    try std.testing.expectEqualSlices(u64, test_words.before, back.words.before);
    try std.testing.expect(decode(alloc, bytes, 43, &test_book) == null);
    // The book has fewer paragraphs now
    try std.testing.expect(decode(alloc, bytes, 42, test_book[0..9]) == null);
    try std.testing.expect(decode(alloc, bytes[0 .. bytes.len - 1], 42, &test_book) == null);
}

test "damaged files read as not saved" {
    const alloc = std.testing.allocator;
    const backwards = [_]book_model.Pos{ .{}, .{ .para = 5 }, .{ .para = 2 } };
    const bytes = try test_encode(alloc, 7, &backwards);
    defer alloc.free(bytes);
    try std.testing.expect(decode(alloc, bytes, 7, &test_book) == null);
    try std.testing.expect(decode(alloc, "NFPGjunk", 7, &test_book) == null);
}

test "words changed on the drive, or not counted forward, read as not saved" {
    // The time left asserts the words before a place are no more than the book's
    const alloc = std.testing.allocator;
    const pages = [_]book_model.Pos{ .{}, .{ .para = 5 } };
    const bytes = try test_encode(alloc, 7, &pages);
    defer alloc.free(bytes);
    const words_at = header_len + pages.len * page_len;
    bytes[words_at + word_len] ^= 1; // The words before the second paragraph
    try std.testing.expect(decode(alloc, bytes, 7, &test_book) == null);
    const backwards: Words = .{ .before = &.{ 0, 1, 2, 3, 4, 3, 6, 7, 8, 9, 10 } };
    const counted = try encode(alloc, 7, .{ .pages = &pages, .words = backwards });
    defer alloc.free(counted);
    try std.testing.expect(decode(alloc, counted, 7, &test_book) == null);
}

test "a break past its paragraph's text, or a first page not at the start, reads as not saved" {
    // Bookmarks and notes assert on these breaks' bytes, so a damaged file stops here
    const alloc = std.testing.allocator;
    const at_end = [_]book_model.Pos{ .{}, .{ .para = 3, .byte = 64 } };
    const fits = try test_encode(alloc, 7, &at_end);
    defer alloc.free(fits);
    const back = decode(alloc, fits, 7, &test_book).?;
    defer test_free(alloc, back);
    try std.testing.expectEqualSlices(book_model.Pos, &at_end, back.pages);
    const past_end = [_]book_model.Pos{ .{}, .{ .para = 3, .byte = 65 } };
    const past = try test_encode(alloc, 7, &past_end);
    defer alloc.free(past);
    try std.testing.expect(decode(alloc, past, 7, &test_book) == null);
    const late_start = [_]book_model.Pos{ .{ .para = 1 }, .{ .para = 3 } };
    const late = try test_encode(alloc, 7, &late_start);
    defer alloc.free(late);
    try std.testing.expect(decode(alloc, late, 7, &test_book) == null);
}

test "pages files sit beside state files" {
    var buf: [128]u8 = undefined;
    const path = try path_for(&buf, "/d/state-0bee89b07a248e27");
    try std.testing.expectEqualStrings("/d/pages-0bee89b07a248e27", path);
}

test "breaks laid out with one hyphenation, or none, are kept apart" {
    // Every language's part, and none's, differs from every other's
    var parts: [std.enums.values(hyphen.Lang).len + 1]u64 = undefined;
    parts[0] = hyphenation_part(null);
    for (std.enums.values(hyphen.Lang), parts[1..]) |lang, *part| {
        var made = try hyphen.Hyphenator.init(std.testing.allocator, lang);
        defer made.deinit();
        part.* = hyphenation_part(&made);
    }
    for (parts, 0..) |part, i| {
        for (parts[i + 1 ..]) |other| try std.testing.expect(part != other);
    }
}
