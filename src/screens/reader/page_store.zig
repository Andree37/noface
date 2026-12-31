//! Page breaks saved per book, so opening a book doesn't lay out every page again, and
//! with them the book's words counted (words.zig), so they aren't counted again either.
//!
//! Breaks depend on the book, the reader's settings, the screen, and the code that
//! sets text. All of that goes into a key. A book's file keeps a few sets of breaks,
//! each under its key, so going back to settings used before finds their breaks; the
//! set used longest ago makes room for a new one. The code's part is the file's version
//! (`layout_version`, in the head every saved file starts with: base/saved_file.zig),
//! raised by hand when the layout breaks pages differently or the file is written
//! otherwise. A scenario ("the layout breaks pages where …") lays out the test book and compares
//! where its pages break with those recorded, so a change that moves breaks fails
//! until the version is raised, and one that doesn't (a comment, a test, drawing
//! alone) leaves every reader's saved breaks in place; and a test ("a pages file is
//! written as its version's recorded print") fails when the file is written otherwise.
const std = @import("std");
const assert = std.debug.assert;
const digest = @import("../../base/digest.zig");
const settings_model = @import("../../model/settings.zig");
const book_model = @import("../../model/book.zig");
const file = @import("../../sys/file.zig");
const state = @import("../../sys/state.zig");
const app = @import("../../app.zig");
const paginate = @import("paginate.zig");
const hyphen = @import("../../layout/hyphen.zig");
const Words = @import("words.zig").Words;
const saved_file = @import("../../base/saved_file.zig");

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
/// 11: a file keeps several sets of breaks, the book's words once after them, and a
/// hash of all of it.
/// 12: kept under the book's print (formats.zig `print`), its content's as well as its
/// size, no longer its size alone, so another edition of the same size, read back the
/// same, isn't given this one's breaks and words; every book laid out and its words
/// counted once again.
/// 13: the file starts with the head every saved file does, the version in it; every
/// book laid out and its words counted once again, its breaks where they were.
/// 14: its header and each set's written as structs (`FileHeader`, `SetHeader`), each
/// padded with zeros to a whole 8 bytes, where 13 packed them; every book laid out once
/// again, its breaks where they were. Raised, not folded into 13, which never shipped
/// either (0.5.0 wrote 12): a file 13 wrote reads as another version's, never misread.
/// 15: a picture its own decoder turns down (a PNG whose first chunk isn't its header,
/// a JPEG it can't read) leaves the layout, and one with bytes between its segments
/// joins it (epub/picture.zig, through gfx/picture_header.zig). Raised, not folded into
/// 14, which never shipped either: what a reader at 0.5.0 (12) has is laid out once
/// again all the same, and a device that ran 14 has its stale breaks made again.
/// 16: a book's picture is sized in whole pixels by rows.fitted (layout/text.zig
/// `image_size`), where float rounding could leave it a pixel short and its page break
/// elsewhere. Raised, not folded into 15, which never shipped either: a device that ran
/// 15 has its breaks made again, and 0.5.0's (12) are still laid out once.
/// 17: an EPUB's spine item or picture noface can't read is read by its manifest
/// fallbacks, a picture in the spine is a page, and a picture the manifest doesn't list
/// isn't drawn (epub/epub.zig `spine_content`, epub/pictures.zig); and a data URL's
/// JPEG or PNG is drawn (epub/data_url.zig). An SVG is a picture laid out at its root's
/// size, a file in the spine or named by `img`, or written into a chapter, which is one
/// picture where each `image` inside it was one (epub/epub.zig `add_inline_svg`). A
/// WebP is a picture laid out at its canvas's size (gfx/webp.zig), not left out.
/// 18: a JPEG 2000 picture is laid out at its size (gfx/picture_header.zig), not left
/// out, as it was drawn all along but never sized.
/// 19: a line ends where Unicode's line breaking algorithm allows (text/line_break.zig,
/// UAX #14), not only at spaces: after a hyphen or a slash, between ideographs, never
/// before closing punctuation, so lines and the pages they make fall otherwise. And
/// an EPUB's preformatted text (`<pre>`) keeps its lines and indents, a size smaller
/// (epub/draft.zig `add_preformatted`).
/// 20: raised and lowered text (`sup`, `sub`, a formula's powers, a note's mark) is
/// measured as it's drawn, a step smaller, and a word styled in part as each part is
/// (layout/text.zig `Pieces`). An EPUB's lists are set in, with their items' markers;
/// its quotations have their marks; and text it hides takes no room. The words in its
/// SVGs count among the book's (render/svg_words.zig). And it's set as its style sheets
/// say (epub/styles.zig): sizes, alignment, margins, small capitals and what's hidden.
/// 21: a style sheet's sizes and margins are read however many digits they're written in,
/// a sheet for screens among others is read, and a form feed in one is white space
/// (epub/styles.zig), its rules for elements in others, children of them or with an
/// attribute and those in a `@media` for screens applied, a `<style>` in a chapter's body
/// read, and linked sheets style the SVGs written into a chapter; and the words of
/// an SVG's text are placed as its `tspan`s and the text round them say, a link's and the
/// last of them no longer lost (render/svg_text.zig), so its lines count their words
/// otherwise.
const layout_version: u32 = 21;

/// A pages file's kind and version, keyed by the book (`book_key`).
const file_format: saved_file.Format = .{ .magic = "NFPG".*, .version = layout_version };

/// The print of what the test "a pages file is written as its version's recorded
/// print" writes, recorded with `layout_version` and raised with it.
const made_by_print: u64 = 0xdf0f7b61a4ecc117;

/// The sets of breaks a book's file keeps. A reader trying a size or typeface and
/// going back, or switching between two they like, finds both; a few more cover a
/// third choice and bold. Each set is 8 bytes a page, small beside the words saved
/// once with them, and the file is rewritten whole on each save, so few is plenty.
pub const sets_max = 4;

/// What the words saved in a book's file depend on, but the file's version: the book,
/// by its print (formats.zig `print`) as the breaks' key has it, and how words are
/// counted. A file for any other is replaced whole, sets and all.
pub fn book_key(book_print: u64) u64 {
    assert(Words.count_version > 0);
    return digest.of_numbers(0, &.{ Words.count_version, book_print });
}

/// Everything the breaks depend on, but the file's version: the screen, the settings,
/// and the book's text as it's laid out, its hyphenation's language too.
pub fn key(a: *const app.App, book_print: u64, book_text: paginate.Text) u64 {
    assert(a.display.screen.width > 0);
    assert(a.display.screen.height > 0);
    var h = std.hash.Wyhash.init(0);
    const s = a.user.settings;
    const l = a.layout;
    const parts = [_]u64{
        Words.count_version,
        book_print,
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

/// A file is its head (`file_format`'s, keyed by `book_key`) and its count of sets; then
/// each set, most recently used first: its key, its page count and each page's break,
/// 8 bytes each; then the words before each paragraph and the whole book's
/// (`Words.before`), 8 bytes each; and last a hash of everything before it.
const FileHeader = extern struct {
    head: saved_file.Head,
    set_count: u32,
    /// Zeros, written so: the sets after start a whole 8 bytes in, as a set's key is a
    /// u64, never bytes left as memory had them.
    padding: u32 = 0,
};
/// A set's start: its key, and how many pages' breaks follow it.
const SetHeader = extern struct {
    key: u64,
    page_count: u32,
    padding: u32 = 0, // Zeros, as `FileHeader`'s
};
const file_header_len = @sizeOf(FileHeader);
const set_header_len = @sizeOf(SetHeader);
/// The file's header and its first set's: what `breaks_len` reads.
pub const header_len = file_header_len + set_header_len;
const page_len = 8;
const word_len = 8;
const hash_len = 8;

comptime {
    // Written as they lie in memory: every byte a field's, none the compiler's padding
    assert(std.meta.hasUniqueRepresentation(FileHeader));
    assert(std.meta.hasUniqueRepresentation(SetHeader));
    assert(file_header_len == saved_file.head_bytes + 2 * @sizeOf(u32));
    assert(set_header_len == @sizeOf(u64) + 2 * @sizeOf(u32));
    assert(page_len == 2 * @sizeOf(u32));
    assert(word_len == @sizeOf(u64)); // `Words.before`'s
    assert(sets_max > 1); // More than the one the reader's settings use now
}

/// What's read back for a book: its words, and the breaks for the settings asked for.
pub const Loaded = struct {
    words: Words,
    pages: ?[]const book_model.Pos, // Null when none are saved for these settings
    /// Whether they're the set used last already: nothing to save for using them.
    latest: bool,
};

/// The book's words and the breaks saved under `want`, in `alloc`, or null when the
/// file holds none for this book.
pub fn load(
    alloc: std.mem.Allocator,
    path: [*:0]const u8,
    book: u64,
    want: u64,
    paragraphs: []const book_model.Paragraph,
) ?Loaded {
    assert(std.mem.len(path) > 0);
    assert(paragraphs.len > 0);
    const data = file.map(path) catch return null;
    defer file.unmap(data);
    const loaded = decode(alloc, data, book, want, paragraphs) orelse return null;
    assert(loaded.words.before.len == paragraphs.len + 1);
    if (loaded.pages) |pages| assert(pages.len > 0);
    return loaded;
}

/// Breaks saved as the set used last: laid out now, or already in the file, only now
/// used again.
pub const Use = union(enum) { laid_out: []const book_model.Pos, reused };

/// Saves the breaks under `k` as the set used last, as `use` says, with the book's
/// words; the file's other sets stay behind it, but the one used longest ago when there
/// are `sets_max`. Encoded in `alloc`. Not saving only costs laying the book out again
/// next time.
pub fn save(
    alloc: std.mem.Allocator,
    path: [*:0]const u8,
    book: u64,
    k: u64,
    use: Use,
    words: Words,
) void {
    assert(std.mem.len(path) > 0);
    switch (use) {
        .laid_out => |p| {
            assert(p.len > 0);
            // Forward as they're saved, as `decode` insists when they're read back
            for (p[1..], p[0 .. p.len - 1]) |page, previous| assert(previous.is_before(page));
        },
        .reused => {},
    }
    const bytes = encoded_over(alloc, path, book, k, use, words) orelse return;
    defer alloc.free(bytes);
    _ = file.write_small(path, bytes); // Unwritten, it's laid out again, as above
}

/// The file `save` writes, encoded in `alloc` with the sets of the one at `path` it
/// keeps, or null when there's nothing new to save or no memory for it. The file there
/// is let go of before this returns, so nothing reads it once it's replaced.
fn encoded_over(
    alloc: std.mem.Allocator,
    path: [*:0]const u8,
    book: u64,
    k: u64,
    use: Use,
    words: Words,
) ?[]u8 {
    assert(std.mem.len(path) > 0);
    assert(words.before.len > 1);
    const old = file.map(path) catch &.{}; // None there yet, or unreadable: none kept
    defer if (old.len > 0) file.unmap(old);
    const kept = read_sets(old, book) orelse Sets{};
    const sets = used(&kept, k, use) orelse return null;
    // Copied out of the old file here, before it's unmapped
    return encode(alloc, book, sets.list[0..sets.count], words) catch null;
}

/// The sets once those under `k` are used as `use` says: first, the breaks laid out
/// now, or those kept; then the others as they were, but the one used longest ago when
/// there's no room. Null when there's nothing new to save: those reused are first
/// already, or gone (the file changed since it was read).
fn used(kept: *const Sets, k: u64, use: Use) ?Sets {
    assert(kept.count <= sets_max);
    var sets: Sets = .{ .count = 1 };
    sets.list[0] = switch (use) {
        .laid_out => |p| .{ .key = k, .breaks = .{ .pages = p } },
        .reused => reused: {
            const at = kept.find(k) orelse return null;
            if (at == 0) return null;
            break :reused kept.list[at];
        },
    };
    for (kept.list[0..kept.count]) |set| {
        if (sets.count == sets_max) break; // The rest were used longer ago
        if (set.key == k) continue;
        sets.list[sets.count] = set;
        sets.count += 1;
    }
    assert(sets.list[0].key == k);
    assert(sets.count <= sets_max);
    return sets;
}

/// A set's breaks: laid out now, or as a file holds them.
pub const Breaks = union(enum) {
    pages: []const book_model.Pos,
    bytes: []const u8, // `page_len` a page, as `encode` writes them

    fn count(b: Breaks) u32 {
        const n = switch (b) {
            .pages => |p| p.len,
            .bytes => |bytes| bytes.len / page_len,
        };
        assert(n > 0); // A book has a page at least
        return @intCast(n);
    }
};

/// One set of breaks and its key.
pub const Set = struct { key: u64, breaks: Breaks };

/// The sets a file holds, most recently used first, their breaks in the file's bytes.
const Sets = struct {
    list: [sets_max]Set = undefined,
    count: u32 = 0,
    words: []const u8 = &.{}, // The words' bytes, after the sets

    fn find(sets: *const Sets, k: u64) ?u32 {
        assert(sets.count <= sets_max);
        for (sets.list[0..sets.count], 0..) |set, at| {
            if (set.key == k) return @intCast(at);
        }
        return null;
    }
};

pub fn encode(alloc: std.mem.Allocator, book: u64, sets: []const Set, words: Words) ![]u8 {
    assert(sets.len > 0);
    assert(sets.len <= sets_max);
    const before = words.before;
    assert(before.len > 1); // A book has a paragraph at least
    assert(before[0] == 0);
    var size: u64 = file_header_len + @as(u64, before.len) * word_len + hash_len;
    for (sets) |set| size += set_header_len + @as(u64, set.breaks.count()) * page_len;
    // A book's pages and paragraphs fit a u32 each (`Pos`), and their bytes in memory
    if (size > std.math.maxInt(u32)) return error.OutOfMemory;
    const out = try alloc.alloc(u8, @intCast(size));
    const header: FileHeader = .{ .head = file_format.head(book), .set_count = @intCast(sets.len) };
    @memcpy(out[0..file_header_len], std.mem.asBytes(&header));
    var at: u32 = file_header_len;
    for (sets, 0..) |set, index| {
        // Each key once: the first found is the one read
        for (sets[0..index]) |other| assert(other.key != set.key);
        const count = set.breaks.count();
        const set_header: SetHeader = .{ .key = set.key, .page_count = count };
        @memcpy(out[at..][0..set_header_len], std.mem.asBytes(&set_header));
        at += set_header_len;
        const breaks = out[at..][0 .. count * page_len];
        switch (set.breaks) {
            .bytes => |bytes| @memcpy(breaks, bytes),
            .pages => |pages| for (pages, 0..) |p, i| {
                std.mem.writeInt(u32, breaks[i * page_len ..][0..4], p.para, .little);
                std.mem.writeInt(u32, breaks[i * page_len + 4 ..][0..4], p.byte, .little);
            },
        }
        at += count * page_len;
    }
    for (before) |w| {
        std.mem.writeInt(u64, out[at..][0..word_len], w, .little);
        at += word_len;
    }
    const hash = std.hash.Wyhash.hash(0, out[0..at]);
    std.mem.writeInt(u64, out[at..][0..hash_len], hash, .little);
    assert(at + hash_len == out.len);
    assert(read_sets(out, book).?.count == sets.len);
    return out;
}

/// The bytes of breaks of the set used last, after the header `header`, as many as its
/// page count says, or null for a header that isn't a pages file's.
pub fn breaks_len(header: *const [header_len]u8) ?u64 {
    if (file_format.key_of(header) == null) return null;
    const file_header = std.mem.bytesToValue(FileHeader, header[0..file_header_len]);
    if (file_header.set_count == 0) return null;
    const first = std.mem.bytesToValue(SetHeader, header[file_header_len..]);
    return @as(u64, first.page_count) * page_len;
}

/// The sets a file holds, or null for a file of another book, or anything off: not
/// as hashed, a set past the end or without pages, more sets than are ever saved.
/// The file comes from disk, so nothing about it is assumed.
fn read_sets(data: []const u8, book: u64) ?Sets {
    if (data.len < file_header_len + hash_len) return null;
    if (data.len > std.math.maxInt(u32)) return null; // Never written so long (`encode`)
    if (!file_format.holds(data, book)) return null;
    const hashed_end: u32 = @intCast(data.len - hash_len);
    const hash = std.mem.readInt(u64, data[hashed_end..][0..hash_len], .little);
    if (std.hash.Wyhash.hash(0, data[0..hashed_end]) != hash) return null;
    const header = std.mem.bytesToValue(FileHeader, data[0..file_header_len]);
    if (header.padding != 0) return null; // Never written so
    var sets: Sets = .{ .count = header.set_count };
    if (sets.count == 0 or sets.count > sets_max) return null;
    var at: u32 = file_header_len;
    for (sets.list[0..sets.count]) |*set| {
        if (@as(u64, at) + set_header_len > hashed_end) return null;
        const set_header = std.mem.bytesToValue(SetHeader, data[at..][0..set_header_len]);
        if (set_header.padding != 0) return null; // Never written so
        const count = set_header.page_count;
        const end = @as(u64, at) + set_header_len + @as(u64, count) * page_len;
        if (count == 0 or end > hashed_end) return null;
        set.* = .{
            .key = set_header.key,
            .breaks = .{ .bytes = data[at + set_header_len .. @intCast(end)] },
        };
        at = @intCast(end);
    }
    sets.words = data[at..hashed_end];
    if (sets.words.len % word_len != 0) return null;
    assert(sets.count <= sets_max);
    assert(at <= hashed_end);
    return sets;
}

/// Reads back the words and the breaks saved under `want`, for a book of `paragraphs`.
/// Anything off means "not saved": a break past the book's last paragraph or past its
/// paragraph's text, a first page that isn't the book's start, or words for another
/// count of paragraphs or not counted forward.
pub fn decode(
    alloc: std.mem.Allocator,
    data: []const u8,
    book: u64,
    want: u64,
    paragraphs: []const book_model.Paragraph,
) ?Loaded {
    assert(paragraphs.len > 0);
    const sets = read_sets(data, book) orelse return null;
    if (sets.words.len != (paragraphs.len + 1) * word_len) return null;
    const words = decode_words(alloc, sets.words) orelse return null;
    const at = sets.find(want) orelse return .{ .words = words, .pages = null, .latest = false };
    const pages = decode_breaks(alloc, sets.list[at].breaks.bytes, paragraphs);
    // What the checks let through: words before each paragraph and after the last, and
    // the breaks inside the book
    assert(words.before.len == paragraphs.len + 1);
    if (pages) |p| assert(p[p.len - 1].para < paragraphs.len);
    return .{ .words = words, .pages = pages, .latest = at == 0 };
}

/// A set's breaks read back, or null when one doesn't fit the book (`decode_fits`).
fn decode_breaks(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    paragraphs: []const book_model.Paragraph,
) ?[]const book_model.Pos {
    assert(bytes.len > 0);
    assert(bytes.len % page_len == 0);
    const pages = alloc.alloc(book_model.Pos, bytes.len / page_len) catch return null;
    for (pages, 0..) |*p, i| {
        p.* = .{
            .para = std.mem.readInt(u32, bytes[i * page_len ..][0..4], .little),
            .byte = std.mem.readInt(u32, bytes[i * page_len + 4 ..][0..4], .little),
        };
        const previous = if (i > 0) pages[i - 1] else null;
        if (!decode_fits(paragraphs, previous, p.*)) {
            alloc.free(pages);
            return null;
        }
    }
    return pages;
}

/// The words before each paragraph read back from `bytes`, or null when they don't
/// start at none and count forward.
fn decode_words(alloc: std.mem.Allocator, bytes: []const u8) ?Words {
    assert(bytes.len % word_len == 0);
    assert(bytes.len >= 2 * word_len); // A paragraph at least, checked by `decode`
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

/// The test book's key, and another book's.
const test_book_key = 0xb00c;
const test_other_book = 0xb00d;

/// Encodes `pages` with the test book's words as its file's one set, in `alloc`.
fn test_encode(alloc: std.mem.Allocator, k: u64, pages: []const book_model.Pos) ![]u8 {
    const set: Set = .{ .key = k, .breaks = .{ .pages = pages } };
    return encode(alloc, test_book_key, &.{set}, test_words);
}

/// Frees what `decode` read back.
fn test_free(alloc: std.mem.Allocator, loaded: Loaded) void {
    if (loaded.pages) |pages| alloc.free(pages);
    alloc.free(loaded.words.before);
}

/// Decodes the test book's file, and frees what it read: whether its breaks under `k`
/// came back.
fn test_breaks_back(bytes: []const u8, k: u64) bool {
    const alloc = std.testing.allocator;
    const loaded = decode(alloc, bytes, test_book_key, k, &test_book) orelse return false;
    defer test_free(alloc, loaded);
    return loaded.pages != null;
}

test "a pages file is written as its version's recorded print" {
    // A change to how a pages file is written changes this: raise `layout_version`, so
    // every reader's books are laid out again, and record the new print in
    // `made_by_print`. Where the layout breaks pages is a scenario's to check
    const alloc = std.testing.allocator;
    const pages = [_]book_model.Pos{ .{}, .{ .para = 3, .byte = 40 }, .{ .para = 9, .byte = 0 } };
    const bytes = try test_encode(alloc, 42, &pages);
    defer alloc.free(bytes);
    try saved_file.expect_print("page_store", made_by_print, saved_file.print(bytes));
}

test "saved breaks come back only for the same key, the words for the same book" {
    const alloc = std.testing.allocator;
    const pages = [_]book_model.Pos{ .{}, .{ .para = 3, .byte = 40 }, .{ .para = 9, .byte = 0 } };
    const bytes = try test_encode(alloc, 42, &pages);
    defer alloc.free(bytes);
    const back = decode(alloc, bytes, test_book_key, 42, &test_book).?;
    defer test_free(alloc, back);
    try std.testing.expectEqualSlices(book_model.Pos, &pages, back.pages.?);
    try std.testing.expectEqualSlices(u64, test_words.before, back.words.before);
    try std.testing.expect(back.latest);
    // Other settings: the words are the book's still, without breaks
    const other = decode(alloc, bytes, test_book_key, 43, &test_book).?;
    defer test_free(alloc, other);
    try std.testing.expect(other.pages == null);
    try std.testing.expectEqualSlices(u64, test_words.before, other.words.before);
    try std.testing.expect(decode(alloc, bytes, test_other_book, 42, &test_book) == null);
    // The book has fewer paragraphs now
    try std.testing.expect(decode(alloc, bytes, test_book_key, 42, test_book[0..9]) == null);
    const short = bytes[0 .. bytes.len - 1];
    try std.testing.expect(decode(alloc, short, test_book_key, 42, &test_book) == null);
}

test "damaged files read as not saved" {
    const alloc = std.testing.allocator;
    const backwards = [_]book_model.Pos{ .{}, .{ .para = 5 }, .{ .para = 2 } };
    const bytes = try test_encode(alloc, 7, &backwards);
    defer alloc.free(bytes);
    try std.testing.expect(!test_breaks_back(bytes, 7));
    const junk = "NFPGjunk";
    try std.testing.expect(decode(alloc, junk, test_book_key, 7, &test_book) == null);
    // Any byte changed on the drive, anywhere in the file
    const pages = [_]book_model.Pos{ .{}, .{ .para = 5 } };
    const good = try test_encode(alloc, 7, &pages);
    defer alloc.free(good);
    for (0..good.len) |at| {
        good[at] ^= 1;
        try std.testing.expect(decode(alloc, good, test_book_key, 7, &test_book) == null);
        good[at] ^= 1;
    }
    try std.testing.expect(test_breaks_back(good, 7));
}

test "words not counted forward read as not saved" {
    // The time left asserts the words before a place are no more than the book's
    const alloc = std.testing.allocator;
    const pages = [_]book_model.Pos{ .{}, .{ .para = 5 } };
    const backwards: Words = .{ .before = &.{ 0, 1, 2, 3, 4, 3, 6, 7, 8, 9, 10 } };
    const set: Set = .{ .key = 7, .breaks = .{ .pages = &pages } };
    const counted = try encode(alloc, test_book_key, &.{set}, backwards);
    defer alloc.free(counted);
    try std.testing.expect(decode(alloc, counted, test_book_key, 7, &test_book) == null);
}

test "a break past its paragraph's text, or a first page not at the start, reads as not saved" {
    // Bookmarks and notes assert on these breaks' bytes, so a damaged file stops here
    const alloc = std.testing.allocator;
    const at_end = [_]book_model.Pos{ .{}, .{ .para = 3, .byte = 64 } };
    const fits = try test_encode(alloc, 7, &at_end);
    defer alloc.free(fits);
    const back = decode(alloc, fits, test_book_key, 7, &test_book).?;
    defer test_free(alloc, back);
    try std.testing.expectEqualSlices(book_model.Pos, &at_end, back.pages.?);
    const past_end = [_]book_model.Pos{ .{}, .{ .para = 3, .byte = 65 } };
    const past = try test_encode(alloc, 7, &past_end);
    defer alloc.free(past);
    try std.testing.expect(!test_breaks_back(past, 7));
    const late_start = [_]book_model.Pos{ .{ .para = 1 }, .{ .para = 3 } };
    const late = try test_encode(alloc, 7, &late_start);
    defer alloc.free(late);
    try std.testing.expect(!test_breaks_back(late, 7));
}

test "a file keeps the sets used last, and lets go of the one used longest ago" {
    const alloc = std.testing.allocator;
    // Each set's own breaks, told apart by where the second page starts
    var pages: [sets_max + 2][2]book_model.Pos = undefined;
    for (&pages, 0..) |*p, i| p.* = .{ .{}, .{ .para = @intCast(1 + i) } };
    var bytes: []u8 = &.{};
    defer alloc.free(bytes);
    // Laid out with each of more settings than a file keeps, one after another
    for (0..sets_max + 1) |i| {
        const kept = read_sets(bytes, test_book_key) orelse Sets{};
        const sets = used(&kept, @intCast(i), .{ .laid_out = &pages[i] }).?;
        const next = try encode(alloc, test_book_key, sets.list[0..sets.count], test_words);
        alloc.free(bytes);
        bytes = next;
    }
    try std.testing.expect(!test_breaks_back(bytes, 0)); // Used longest ago
    for (1..sets_max + 1) |k| try std.testing.expect(test_breaks_back(bytes, k));
    // The second used now: first, its breaks as saved, and nothing new to save for it again
    const kept = read_sets(bytes, test_book_key).?;
    try std.testing.expectEqual(@as(?u32, sets_max - 1), kept.find(1));
    const sets = used(&kept, 1, .reused).?;
    const next = try encode(alloc, test_book_key, sets.list[0..sets.count], test_words);
    alloc.free(bytes);
    bytes = next;
    const back = decode(alloc, bytes, test_book_key, 1, &test_book).?;
    defer test_free(alloc, back);
    try std.testing.expect(back.latest);
    try std.testing.expectEqualSlices(book_model.Pos, &pages[1], back.pages.?);
    try std.testing.expect(used(&read_sets(bytes, test_book_key).?, 1, .reused) == null);
    // A new set lets go of the one used longest ago now, not the one just used
    const kept_now = read_sets(bytes, test_book_key).?;
    const added = used(&kept_now, sets_max + 1, .{ .laid_out = &pages[sets_max + 1] }).?;
    try std.testing.expectEqual(@as(u32, sets_max), added.count);
    try std.testing.expect(added.find(1) != null);
    try std.testing.expect(added.find(2) == null);
    // Another book's file is none of this one's
    try std.testing.expect(read_sets(bytes, test_other_book) == null);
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
