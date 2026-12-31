//! Page breaks saved per book, with its words counted, so opening it lays out no page and
//! counts no word again. A few sets are kept, each under a key of all its breaks depend on
//! but the code, which is the file's version (docs/SAVED_DATA.md).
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

/// Raised when where the layout breaks pages, or how the file is written, changes.
const layout_version: u32 = 21;

/// A pages file's kind and version, keyed by the book (`book_key`).
const file_format: saved_file.Format = .{ .magic = "NFPG".*, .version = layout_version };

/// The print of what the test "a pages file is written as its version's recorded print"
/// writes, recorded with `layout_version` and raised with it.
const made_by_print: u64 = 0xdf0f7b61a4ecc117;

/// The sets of breaks a book's file keeps: for two settings a reader switches between, a
/// third, and bold. The file is rewritten whole on each save.
pub const sets_max = 4;

/// What the words saved in a book's file depend on: the book, by its print (formats.zig
/// `print`), and how words are counted. A file for any other is replaced whole.
pub fn book_key(book_print: u64) u64 {
    assert(Words.count_version > 0);
    return digest.of_numbers(0, &.{ Words.count_version, book_print });
}

/// Everything the breaks depend on but the file's version: the screen, every setting that
/// moves breaks, and the book's text and its hyphenation.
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
    inline for (@typeInfo(settings_model.Settings).@"struct".field_names) |name| {
        if (comptime settings_model.moves_breaks(name)) {
            const value: u64 = key_setting(name, @field(s, name), a.families());
            h.update(std.mem.asBytes(&value));
        }
    }
    return h.final();
}

/// Hyphenation's part of the key: its language, or none.
fn hyphenation_part(hyphenator: ?*const hyphen.Hyphenator) u64 {
    const made = hyphenator orelse return 0;
    return 1 + @as(u64, @backingInt(made.lang));
}

/// One setting's part of the key: a switch as 0 or 1, a choice by its number, a typeface by
/// the name of the one drawn, which is the first while its own file is gone.
fn key_setting(comptime name: []const u8, value: anytype, families: settings_model.Families) u64 {
    return switch (@typeInfo(@TypeOf(value))) {
        .bool => @intFromBool(value),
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
    assert(path.len < buf.len);
    return path;
}

/// A file's start. Each set follows, the last used first, as its `SetHeader` and its breaks,
/// then the words before each paragraph and the whole book's, then a hash of it all.
const FileHeader = extern struct {
    head: saved_file.Head,
    set_count: u32,
    /// Zeros, so the sets after start a whole 8 bytes in.
    padding: u32 = 0,
};
/// A set's start: its key, and how many pages' breaks follow it.
const SetHeader = extern struct {
    key: u64,
    page_count: u32,
    /// Zeros, as `FileHeader`'s.
    padding: u32 = 0,
};
const file_header_len = @sizeOf(FileHeader);
const set_header_len = @sizeOf(SetHeader);
/// The file's header and its first set's: what `breaks_len` reads.
pub const header_len = file_header_len + set_header_len;
const page_len = 8;
const word_len = 8;
const hash_len = 8;

comptime {
    assert(std.meta.hasUniqueRepresentation(FileHeader));
    assert(std.meta.hasUniqueRepresentation(SetHeader));
    assert(file_header_len == saved_file.head_bytes + 2 * @sizeOf(u32));
    assert(set_header_len == @sizeOf(u64) + 2 * @sizeOf(u32));
    assert(page_len == 2 * @sizeOf(u32));
    assert(word_len == @sizeOf(u64));
    assert(sets_max > 1);
}

/// What's read back for a book: its words, and the breaks for the settings asked for.
pub const Loaded = struct {
    words: Words,
    /// Null when none are saved for these settings.
    pages: ?[]const book_model.Pos,
    /// Whether they're the set used last already, with nothing to save for using them.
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

/// Breaks saved as the set used last: laid out now, or in the file already and used again.
pub const Use = union(enum) { laid_out: []const book_model.Pos, reused };

/// Saves the breaks under `k` as the set used last, with the book's words, encoded in
/// `alloc`. The set used longest ago makes room. Unsaved, the book is laid out again.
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
            for (p[1..], p[0 .. p.len - 1]) |page, previous| assert(previous.is_before(page));
        },
        .reused => {},
    }
    const bytes = encoded_over(alloc, path, book, k, use, words) orelse return;
    defer alloc.free(bytes);
    _ = file.write_small(path, bytes);
}

/// The file `save` writes, encoded in `alloc` with the sets it keeps of the one at `path`,
/// which is unmapped on return. Null when there's nothing new to save, or no memory.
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
    const old = file.map(path) catch &.{};
    defer if (old.len > 0) file.unmap(old);
    const kept = read_sets(old, book) orelse Sets{};
    const sets = used(&kept, k, use) orelse return null;
    return encode(alloc, book, sets.list[0..sets.count], words) catch null;
}

/// The sets once those under `k` are used, first of all, the one used longest ago gone when
/// there's no room. Null when those reused are first already, or gone.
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
        if (sets.count == sets_max) break;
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
    /// `page_len` a page, as `encode` writes them.
    bytes: []const u8,

    fn count(b: Breaks) u32 {
        const n = switch (b) {
            .pages => |p| p.len,
            .bytes => |bytes| bytes.len / page_len,
        };
        assert(n > 0);
        return @intCast(n);
    }
};

/// One set of breaks and its key.
pub const Set = struct { key: u64, breaks: Breaks };

/// The sets a file holds, most recently used first, their breaks in the file's bytes.
const Sets = struct {
    list: [sets_max]Set = undefined,
    count: u32 = 0,
    /// The words' bytes, after the sets.
    words: []const u8 = &.{},

    fn find(sets: *const Sets, k: u64) ?u32 {
        assert(sets.count <= sets_max);
        for (sets.list[0..sets.count], 0..) |set, at| {
            if (set.key == k) return @intCast(at);
        }
        return null;
    }
};

/// A pages file for `book`, its `sets` the last used first, each under a key of its own.
pub fn encode(alloc: std.mem.Allocator, book: u64, sets: []const Set, words: Words) ![]u8 {
    assert(sets.len > 0);
    assert(sets.len <= sets_max);
    const before = words.before;
    assert(before.len > 1);
    assert(before[0] == 0);
    var size: u64 = file_header_len + @as(u64, before.len) * word_len + hash_len;
    for (sets) |set| size += set_header_len + @as(u64, set.breaks.count()) * page_len;
    if (size > std.math.maxInt(u32)) return error.OutOfMemory;
    const out = try alloc.alloc(u8, @intCast(size));
    const header: FileHeader = .{ .head = file_format.head(book), .set_count = @intCast(sets.len) };
    @memcpy(out[0..file_header_len], std.mem.asBytes(&header));
    var at: u32 = file_header_len;
    for (sets, 0..) |set, index| {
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

/// The bytes of breaks of the set used last, by the header `header`, or null for a header
/// that isn't a pages file's.
pub fn breaks_len(header: *const [header_len]u8) ?u64 {
    if (file_format.key_of(header) == null) return null;
    const file_header = std.mem.bytesToValue(FileHeader, header[0..file_header_len]);
    if (file_header.set_count == 0) return null;
    const first = std.mem.bytesToValue(SetHeader, header[file_header_len..]);
    return @as(u64, first.page_count) * page_len;
}

/// The sets a file holds, or null for a file of another book, or one that isn't as `encode`
/// writes it.
fn read_sets(data: []const u8, book: u64) ?Sets {
    if (data.len < file_header_len + hash_len) return null;
    if (data.len > std.math.maxInt(u32)) return null;
    if (!file_format.holds(data, book)) return null;
    const hashed_end: u32 = @intCast(data.len - hash_len);
    const hash = std.mem.readInt(u64, data[hashed_end..][0..hash_len], .little);
    if (std.hash.Wyhash.hash(0, data[0..hashed_end]) != hash) return null;
    const header = std.mem.bytesToValue(FileHeader, data[0..file_header_len]);
    if (header.padding != 0) return null;
    var sets: Sets = .{ .count = header.set_count };
    if (sets.count == 0 or sets.count > sets_max) return null;
    var at: u32 = file_header_len;
    for (sets.list[0..sets.count]) |*set| {
        if (@as(u64, at) + set_header_len > hashed_end) return null;
        const set_header = std.mem.bytesToValue(SetHeader, data[at..][0..set_header_len]);
        if (set_header.padding != 0) return null;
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
/// Breaks or words that don't fit it read as not saved.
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

/// The words before each paragraph read back from `bytes`, or null when they don't start at
/// none and count forward.
fn decode_words(alloc: std.mem.Allocator, bytes: []const u8) ?Words {
    assert(bytes.len % word_len == 0);
    assert(bytes.len >= 2 * word_len);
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

/// Whether a break read back can follow `previous` (null for the first page): forward from
/// the book's start, and at most at its paragraph's end.
fn decode_fits(
    paragraphs: []const book_model.Paragraph,
    previous: ?book_model.Pos,
    p: book_model.Pos,
) bool {
    if (p.para >= paragraphs.len) return false;
    if (p.byte > paragraphs[p.para].text.len) return false;
    const after = previous orelse return std.meta.eql(p, book_model.Pos{});
    return after.is_before(p);
}

/// A book of ten paragraphs of 64 letters, for reading breaks back against, and the words
/// before each of them, as if each held one.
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

/// Whether the test book's breaks under `k` come back from its file `bytes`.
fn test_breaks_back(bytes: []const u8, k: u64) bool {
    const alloc = std.testing.allocator;
    const loaded = decode(alloc, bytes, test_book_key, k, &test_book) orelse return false;
    defer test_free(alloc, loaded);
    return loaded.pages != null;
}

test "a pages file is written as its version's recorded print" {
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
}

test "with other settings, a pages file gives the book's words and no breaks" {
    const alloc = std.testing.allocator;
    const bytes = try test_encode(alloc, 42, &.{ .{}, .{ .para = 5 } });
    defer alloc.free(bytes);
    const other = decode(alloc, bytes, test_book_key, 43, &test_book).?;
    defer test_free(alloc, other);
    try std.testing.expect(other.pages == null);
    try std.testing.expectEqualSlices(u64, test_words.before, other.words.before);
}

test "a pages file of another book, or of other paragraphs, or cut short, reads as not saved" {
    const alloc = std.testing.allocator;
    const bytes = try test_encode(alloc, 42, &.{ .{}, .{ .para = 5 } });
    defer alloc.free(bytes);
    const fewer_paragraphs = test_book[0..9];
    try std.testing.expect(decode(alloc, bytes, test_other_book, 42, &test_book) == null);
    try std.testing.expect(decode(alloc, bytes, test_book_key, 42, fewer_paragraphs) == null);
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
}

test "a pages file with any byte changed reads as not saved" {
    const alloc = std.testing.allocator;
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
    const alloc = std.testing.allocator;
    const pages = [_]book_model.Pos{ .{}, .{ .para = 5 } };
    const backwards: Words = .{ .before = &.{ 0, 1, 2, 3, 4, 3, 6, 7, 8, 9, 10 } };
    const set: Set = .{ .key = 7, .breaks = .{ .pages = &pages } };
    const counted = try encode(alloc, test_book_key, &.{set}, backwards);
    defer alloc.free(counted);
    try std.testing.expect(decode(alloc, counted, test_book_key, 7, &test_book) == null);
}

test "a break past its paragraph's text, or a first page not at the start, reads as not saved" {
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

/// A pages file laid out with each of the keys from 0 to `sets_max`, one after another:
/// one more than it keeps. Each key's breaks are `test_breaks_of`'s.
fn test_file_filled(alloc: std.mem.Allocator) ![]u8 {
    var bytes: []u8 = &.{};
    errdefer alloc.free(bytes);
    for (0..sets_max + 1) |k| {
        const kept = read_sets(bytes, test_book_key) orelse Sets{};
        const breaks = test_breaks_of(@intCast(k));
        const next = try test_file_used(alloc, &kept, k, .{ .laid_out = &breaks });
        alloc.free(bytes);
        bytes = next;
    }
    assert(read_sets(bytes, test_book_key).?.count == sets_max);
    return bytes;
}

/// The test book's file once the breaks under `k` are used as `use` says.
fn test_file_used(alloc: std.mem.Allocator, kept: *const Sets, k: u64, use: Use) ![]u8 {
    const sets = used(kept, k, use).?;
    assert(sets.list[0].key == k);
    return encode(alloc, test_book_key, sets.list[0..sets.count], test_words);
}

/// The breaks laid out under key `k`, told from any other's by where the second page starts.
fn test_breaks_of(k: u32) [2]book_model.Pos {
    assert(k + 1 < test_book.len);
    return .{ .{}, .{ .para = k + 1 } };
}

test "a file keeps the sets used last, and lets go of the one used longest ago" {
    const alloc = std.testing.allocator;
    const bytes = try test_file_filled(alloc);
    defer alloc.free(bytes);
    try std.testing.expect(!test_breaks_back(bytes, 0));
    for (1..sets_max + 1) |k| try std.testing.expect(test_breaks_back(bytes, k));
    try std.testing.expect(read_sets(bytes, test_other_book) == null);
}

test "breaks used again are first, as they were saved, with nothing new to save for them" {
    const alloc = std.testing.allocator;
    const bytes = try test_file_filled(alloc);
    defer alloc.free(bytes);
    const kept = read_sets(bytes, test_book_key).?;
    try std.testing.expectEqual(@as(?u32, sets_max - 1), kept.find(1));
    const reused = try test_file_used(alloc, &kept, 1, .reused);
    defer alloc.free(reused);
    const back = decode(alloc, reused, test_book_key, 1, &test_book).?;
    defer test_free(alloc, back);
    try std.testing.expect(back.latest);
    try std.testing.expectEqualSlices(book_model.Pos, &test_breaks_of(1), back.pages.?);
    try std.testing.expect(used(&read_sets(reused, test_book_key).?, 1, .reused) == null);
}

test "a new set lets go of the one used longest ago, not of the one used again" {
    const alloc = std.testing.allocator;
    const bytes = try test_file_filled(alloc);
    defer alloc.free(bytes);
    const kept = read_sets(bytes, test_book_key).?;
    const reused = try test_file_used(alloc, &kept, 1, .reused);
    defer alloc.free(reused);
    const kept_now = read_sets(reused, test_book_key).?;
    const breaks = test_breaks_of(sets_max + 1);
    const added = used(&kept_now, sets_max + 1, .{ .laid_out = &breaks }).?;
    try std.testing.expectEqual(@as(u32, sets_max), added.count);
    try std.testing.expect(added.find(1) != null);
    try std.testing.expect(added.find(2) == null);
}

test "pages files sit beside state files" {
    var buf: [128]u8 = undefined;
    const path = try path_for(&buf, "/d/state-0bee89b07a248e27");
    try std.testing.expectEqualStrings("/d/pages-0bee89b07a248e27", path);
}

test "breaks laid out with one hyphenation are kept apart from any other's, and from none's" {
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
