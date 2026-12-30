//! SVG pictures made to break noface's drawing: the starting files damaged byte by byte,
//! a number made one at the edges a float holds or none at all, or a piece of markup
//! from one tag to another repeated elsewhere, so elements nest deeper, tags don't
//! nest, and `use`s name what's around them. Each is read for its size as the EPUB
//! reader reads it (gfx/svg_header.zig), drawn at a size its bytes choose with the
//! picture its `<image>`s name given as a book gives it (render/svg.zig), its words
//! found (render/svg_words.zig), and drawn as a cover is, in its own shape
//! (render/book_picture.zig). One the reader lays out, its root read, must be one the
//! drawing draws.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const mutate = @import("mutate.zig");
const regressions = @import("svg_regressions.zig");
const Allocator = std.mem.Allocator;

/// The root and the style sheet come first: half the plain damage goes there.
const head_bytes = 400;
/// The most pixels across or down a picture is drawn at: a book's small picture, as
/// the elements' work is the same at any size and the pixels' grows with it.
const side_most = 300;
/// Numbers at the edges: a float's largest and smallest, none, a sign alone, one past
/// a float's whole numbers, and words a number isn't.
const extremes = [_][]const u8{
    "1e38",
    "-3.4e38",
    "0",
    "-0",
    "1e-45",
    "16777217",
    "-",
    ".",
    "NaN",
    "1e999",
    "9999999999999999999999999999999999999999",
};

pub const Format = common.FileFormat(struct {
    pub const name = "svg";
    pub const corpus = &core.fuzz_corpus.svgs;

    /// A starting file damaged, a number made extreme, or a piece repeated elsewhere.
    // Assertions: its source's bounds are FileFormat.make's, past this one
    pub fn made(
        alloc: Allocator,
        random: *std.Random,
        source: []const u8,
    ) error{OutOfMemory}![]const u8 {
        return switch (random.uintLessThan(u8, 4)) {
            0 => extreme_number(alloc, random, source),
            1 => repeated_piece(alloc, random, source),
            else => mutate.damaged(alloc, random, source, head_bytes),
        };
    }

    /// `input` read for its size, drawn at a size chosen from its bytes, and drawn as a
    /// cover: one with a size must draw.
    pub fn checked(gpa: Allocator, input: []const u8) !common.Outcome {
        var prng = common.input_random(input);
        const random = prng.random();
        const own = core.svg_header.size(input);
        const size: core.rows.Size = .{
            .width = 1 + random.uintLessThan(u32, side_most),
            .height = 1 + random.uintLessThan(u32, side_most),
        };
        const parts = [_]core.book.Part{.{ .href = "p.png", .image = part }};
        const source: core.svg.Source = .{ .bytes = input, .parts = &parts, .styles = styles };
        const pixels = core.svg.draw(
            gpa,
            core.decoder_memory.lent(),
            &source,
            size,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Undecodable => {
                // Laid out, its root read, it's drawn: a picture is never laid out blank
                if (own != null) std.debug.panic("svg: sized {any}, not drawn", .{own});
                return .refused;
            },
        };
        assert(pixels.len == size.width * size.height);
        gpa.free(pixels);
        if (own) |laid_out| try words_found(gpa, &source, laid_out);
        const box: core.rows.Size = .{ .width = side_most, .height = side_most };
        const cover = core.book_picture.fitted(
            gpa,
            core.decoder_memory.lent(),
            input,
            box,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Undecodable => return .read, // Drawn at its size, a cover or not
        };
        // In its own shape, within the box
        assert(cover.width <= box.width);
        assert(cover.height <= box.height);
        gpa.free(cover.pixels);
        return .read;
    }
});

/// What words are found in, as the device's region is: kept until the fuzzer exits, as
/// noface keeps its regions, and left empty by each input.
var words_region: ?core.memory.Region = null;

/// The words of `source`, a picture of `size` alone in a book, found as a book's are
/// when it opens: each some of its text, in a box in the picture.
fn words_found(
    gpa: Allocator,
    source: *const core.svg.Source,
    size: core.rows.Size,
) error{OutOfMemory}!void {
    const bytes = core.setup.region_bytes.scratch;
    if (words_region == null) {
        words_region = core.memory.Region.reserve("words", .bump, bytes) catch
            return error.OutOfMemory;
    }
    const region = &words_region.?;
    assert(region.empty());
    var scratch: core.memory.Budget = .{ .name = "words", .region = region, .limit = bytes };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var paragraphs = [_]core.book.Paragraph{.{ .text = "", .image = .{
        .data = source.bytes,
        .parts = source.parts,
        .styles = source.styles,
        .width = size.width,
        .height = size.height,
        .svg = true,
    } }};
    core.book.number_positions(&paragraphs);
    try core.svg_words.find_all(arena.allocator(), &scratch, &paragraphs);
    assert(region.empty());
    const text = paragraphs[0].text;
    assert(text.len <= source.bytes.len);
    for (paragraphs[0].image.?.words) |word| {
        assert(word.start < word.end);
        assert(word.end <= text.len);
        assert(word.left >= 0);
        assert(word.left <= word.right);
        assert(word.right <= 1);
        assert(word.top >= 0);
        assert(word.top <= word.bottom);
        assert(word.bottom <= 1);
    }
}

/// A chapter's style sheet, as one an SVG is written into gives it: a starting file's
/// pattern painted in where the others have none.
const styles = "p { margin: 0 } ellipse, tspan { fill: url(#star); stroke: url(#hatch) }";

/// The picture the starting files name, as a book reads it.
const part: core.book.Image = .{ .data = core.fuzz_corpus.svg_part, .width = 33, .height = 65 };

pub fn fuzz(run: *const common.Run) common.Error!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const kept = try common.made_all(arena.allocator(), &regressions.makers);
    _ = try common.fuzz_format(Format, run, kept);
}

pub fn replay(input: []const u8) common.Error!void {
    return common.replay_format(Format, input);
}

/// `source` with the number around a digit chosen at random made one of `extremes`;
/// damaged plainly when it has no digit.
fn extreme_number(alloc: Allocator, random: *std.Random, source: []const u8) ![]const u8 {
    assert(source.len <= std.math.maxInt(u32));
    const from = random.uintLessThan(u32, @intCast(@max(source.len, 1)));
    const digit = std.mem.indexOfAnyPos(u8, source, from, "0123456789") orelse
        return mutate.damaged(alloc, random, source, head_bytes);
    var start: u32 = @intCast(digit);
    while (start > 0 and number_byte(source[start - 1])) start -= 1;
    var end: u32 = @intCast(digit);
    while (end < source.len and number_byte(source[end])) end += 1;
    const extreme = extremes[random.uintLessThan(u32, extremes.len)];
    const made = try std.mem.concat(alloc, u8, &.{ source[0..start], extreme, source[end..] });
    assert(made.len == source.len - (end - start) + extreme.len);
    return made;
}

fn number_byte(byte: u8) bool {
    return std.ascii.isDigit(byte) or byte == '.' or byte == 'e' or byte == '-' or byte == '+';
}

/// `source` with the markup from one tag's start to a later one's repeated at another
/// tag's start: elements nested and named where they weren't. Damaged plainly when it
/// has fewer than two tags.
fn repeated_piece(alloc: Allocator, random: *std.Random, source: []const u8) ![]const u8 {
    assert(source.len <= std.math.maxInt(u32));
    const tags: u32 = @intCast(std.mem.count(u8, source, "<"));
    if (tags < 2) return mutate.damaged(alloc, random, source, head_bytes);
    const first = tag_start(source, random.uintLessThan(u32, tags));
    const last = tag_start(source, random.uintLessThan(u32, tags));
    const piece = source[@min(first, last)..@max(first, last)];
    const at = tag_start(source, random.uintLessThan(u32, tags));
    const made = try std.mem.concat(alloc, u8, &.{ source[0..at], piece, source[at..] });
    assert(made.len == source.len + piece.len);
    return made;
}

/// Where the `index`th `<` of `source` is.
fn tag_start(source: []const u8, index: u32) u32 {
    assert(source.len <= std.math.maxInt(u32));
    assert(index < std.mem.count(u8, source, "<"));
    var at: u32 = 0;
    for (0..index + 1) |count| {
        const found = std.mem.indexOfScalarPos(u8, source, at, '<').?; // As counted
        if (count == index) return @intCast(found);
        at = @intCast(found + 1);
    }
    unreachable; // The loop returns at its last turn
}

test "a short run of damaged SVGs and every regression: none crashes, hangs or leaks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const kept = try common.made_all(arena.allocator(), &regressions.makers);
    const tally = try common.fuzz_format(Format, &test_run, kept);
    try std.testing.expect(tally.counts.get(.read) > 0);
    try std.testing.expect(tally.counts.get(.refused) > 0);
}

/// The longest one input may take, in processor time: a page's time on the device,
/// as a hang detector's limit (common.zig `page_ms`).
pub const input_ms_max = common.page_ms;

const test_run: common.Run = .{
    .io = std.testing.io,
    .format = "svg",
    .iterations = 200,
    .seed = 0x737667,
    .corpus = &.{},
    .input_ms_max = input_ms_max,
    .verbose = false,
};
