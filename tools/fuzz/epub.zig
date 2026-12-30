//! EPUBs made to break noface's EPUB reading: the starting books damaged as archives, or
//! with one file inside damaged and the archive written again whole, so the damage
//! reaches the markup readers. Each is read as the library reads a book (its title,
//! author and cover) and as the reader opens one, its chapters read in the device's
//! region for them, which each book leaves as it found it, its drawings' words found
//! (render/svg_words.zig), and its pictures drawn as its pages draw them, an SVG's with the
//! pictures it names.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const mutate = @import("mutate.zig");
const zip = @import("zip.zig");
const Allocator = std.mem.Allocator;

/// A file's own markup starts with its declarations and head: half the damage there.
const head_bytes = 400;

pub const Format = struct {
    memory: common.Memory,
    /// What a book's chapters are read in as it opens, as the device's region is.
    scratch: core.memory.Region,
    tally: common.Tally = .{},

    pub fn init(f: *Format) !void {
        const bytes = core.setup.region_bytes.scratch;
        f.* = .{ .memory = undefined, .scratch = try .reserve("scratch", .bump, bytes) };
        try f.memory.init();
        assert(f.memory.decoders.live == 0);
        assert(f.scratch.empty());
    }

    pub fn deinit(f: *Format) void {
        assert(f.scratch.empty());
        f.memory.deinit();
    }

    /// A starting book damaged whole, or one file inside it.
    pub fn make(
        f: *Format,
        alloc: Allocator,
        random: *std.Random,
        corpus: []const []const u8,
    ) error{OutOfMemory}![]const u8 {
        assert(f.scratch.empty());
        const files = common.starting_files(corpus, &core.fuzz_corpus.epubs);
        const source = files[random.uintLessThan(u32, @intCast(files.len))];
        assert(source.len <= std.math.maxInt(u32));
        const length: u32 = @intCast(@max(source.len, 1));
        if (random.boolean()) return mutate.damaged(alloc, random, source, length);
        return inside_damaged(alloc, random, source);
    }

    /// `input` read as the library and the reader read a book.
    pub fn check(f: *Format, input: []const u8) void {
        assert(input.len <= std.math.maxInt(u32));
        f.memory.begin();
        defer f.memory.end();
        // A book's memory comes from one arena here, as the app's from its book region:
        // let go of whole once the book is closed, never piece by piece, so nothing
        // freed or not inside it is a leak, and the leak check (`Memory.end`) sees the
        // arena given back whole. What the reader takes for its chapters' markup comes
        // from the scratch region instead, which each book must leave empty (below).
        var arena = std.heap.ArenaAllocator.init(f.memory.gpa());
        defer arena.deinit();
        const alloc = arena.allocator();
        var read = false;
        if (core.epub.info(alloc, input, true)) |info| {
            assert(info.title.len <= input.len);
            read = true;
        } else |_| {} // Ignored: refused, which `read` says
        // Refused or read, either is an answer
        _ = core.epub.cover_of(alloc, input) catch null;
        if (core.epub.parse(alloc, &f.scratch, input)) |book| {
            words_found(alloc, &f.scratch, book.paragraphs) catch |err| {
                std.debug.panic("fuzz epub: {t}", .{err});
            };
            for (book.chapters) |chapter| assert(chapter.para <= book.paragraphs.len);
            for (book.paragraphs) |paragraph| {
                const picture = paragraph.image orelse continue;
                drawn(f.memory.gpa(), &picture) catch |err| {
                    std.debug.panic("fuzz epub: {t}", .{err});
                };
            }
        } else |_| {} // Ignored: refused, as `info` was or not
        // Its chapters' markup read and let go of, as the app's is between books
        assert(f.scratch.empty());
        f.tally.note(if (read) .read else .refused);
    }
};

/// The words in a book's drawings found in `scratch`, as they are when it opens
/// (formats.zig `open_epub`): each some of its paragraph's text.
fn words_found(
    alloc: Allocator,
    scratch: *core.memory.Region,
    paragraphs: []core.book.Paragraph,
) error{OutOfMemory}!void {
    assert(scratch.empty());
    const limit = scratch.bytes.len;
    var budget: core.memory.Budget = .{ .name = "words", .region = scratch, .limit = limit };
    try core.svg_words.find_all(alloc, &budget, paragraphs);
    assert(scratch.empty());
    for (paragraphs) |*paragraph| {
        const picture = if (paragraph.image) |*image| image else continue;
        for (picture.words) |word| {
            assert(word.start < word.end);
            assert(word.end <= paragraph.text.len);
        }
    }
}

/// The side of the box a book's pictures are drawn in: small, as a picture's work is
/// mostly its own, whatever it's drawn at.
const picture_side = 32;

/// A book's picture drawn as its page draws it (render/book_picture.zig): decoded, or an
/// SVG drawn with the pictures it names, as the book read them, or refused: either way
/// an answer. An error only for the check's own memory running out, never the book's.
fn drawn(gpa: Allocator, picture: *const core.book.Image) error{OutOfMemory}!void {
    assert(picture.width > 0);
    assert(picture.height > 0);
    const size: core.rows.Size = .{ .width = picture_side, .height = picture_side };
    const pixels = core.book_picture.prepare(gpa, picture, size) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Undecodable => return, // Refused, as the page shows a box for it
    };
    assert(pixels.len == picture_side * picture_side);
    gpa.free(pixels);
}

pub fn fuzz(run: *const common.Run) common.Error!void {
    _ = try common.fuzz_format(Format, run, &.{});
}

pub fn replay(input: []const u8) common.Error!void {
    return common.replay_format(Format, input);
}

/// The book with one of its files damaged, and the archive written again around it.
fn inside_damaged(alloc: Allocator, random: *std.Random, source: []const u8) ![]const u8 {
    const list = core.zip.entries(alloc, source) catch return source;
    if (list.len == 0) return source;
    const chosen = random.uintLessThan(u32, @intCast(list.len));
    assert(chosen < list.len);
    const copies = try alloc.alloc(zip.File, list.len);
    for (list, copies, 0..) |*entry, *copy, index| {
        const contents = core.zip.read(alloc, entry) catch "";
        const deflated = core.zip.deflated(entry);
        copy.* = .{ .name = entry.name, .contents = contents, .deflated = deflated };
        if (index != chosen or contents.len == 0) continue;
        copy.contents = try mutate.damaged(alloc, random, contents, head_bytes);
    }
    const archive = try zip.written(alloc, random.*, copies, random.boolean());
    assert(core.zip.is_zip(archive));
    return archive;
}

test "a short run of damaged EPUBs: none crashes, hangs or leaks" {
    const tally = try common.fuzz_format(Format, &test_run, &.{});
    try std.testing.expect(tally.counts.get(.read) > 0);
    try std.testing.expect(tally.counts.get(.refused) > 0);
}

/// The longest one input may take, in processor time: a page's time on the device,
/// as a hang detector's limit (common.zig `page_ms`).
pub const input_ms_max = common.page_ms;

const test_run: common.Run = .{
    .io = std.testing.io,
    .format = "epub",
    .iterations = 300,
    .seed = 0x65707562,
    .corpus = &.{},
    .input_ms_max = input_ms_max,
    .verbose = false,
};
