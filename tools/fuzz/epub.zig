//! EPUBs made to break noface's EPUB reading: the starting books damaged as archives, or
//! with one file inside damaged and the archive written again whole, so the damage reaches
//! the markup readers. Each is read as the library reads a book, opened as the reader opens
//! one, and its pictures drawn as its pages draw them.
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
        var book_memory = std.heap.ArenaAllocator.init(f.memory.gpa());
        defer book_memory.deinit();
        const listed = read_for_the_library(book_memory.allocator(), input);
        open_and_draw(f, book_memory.allocator(), input) catch |err| {
            std.debug.panic("fuzz epub: {t}", .{err});
        };
        f.tally.note(listed);
    }
};

/// The book's title, author and cover read as the library reads them, in `book_memory`:
/// whether they're read or refused.
fn read_for_the_library(book_memory: Allocator, input: []const u8) common.Outcome {
    assert(input.len <= std.math.maxInt(u32));
    const info = core.epub_package.info(book_memory, input, true);
    const cover_read = core.epub_package.cover_of(book_memory, input) catch null;
    if (cover_read) |cover| assert(cover.len <= std.math.maxInt(u32));
    const book = info catch return .refused;
    assert(book.title.len <= input.len);
    return .read;
}

/// The book opened as the reader opens it, its drawings' words found and its pictures drawn,
/// or refused: its chapters' markup is let go of either way. An error is memory run out.
fn open_and_draw(f: *Format, book_memory: Allocator, input: []const u8) error{OutOfMemory}!void {
    assert(f.scratch.empty());
    defer assert(f.scratch.empty());
    const book = core.epub.parse(book_memory, &f.scratch, input) catch return;
    try common.words_found(book_memory, &f.scratch, book.paragraphs);
    for (book.chapters) |chapter| assert(chapter.para <= book.paragraphs.len);
    for (book.paragraphs) |paragraph| {
        const picture = paragraph.image orelse continue;
        try drawn(f.memory.gpa(), &picture);
    }
}

/// The side of the box a book's pictures are drawn in: small, as a picture's work is
/// mostly its own, whatever it's drawn at.
const picture_side = 32;

/// A book's picture drawn as its page draws it (render/book_picture.zig), or refused, as the
/// page shows a box for it. An error is the check's own memory running out.
fn drawn(gpa: Allocator, picture: *const core.book.Image) error{OutOfMemory}!void {
    assert(picture.width > 0);
    assert(picture.height > 0);
    const size: core.rows.Size = .{ .width = picture_side, .height = picture_side };
    const pixels = core.book_picture.prepare(gpa, picture, size) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Undecodable => return,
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
