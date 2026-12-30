//! The words in an SVG picture and where each is in it, so a book's drawings are searched
//! and their words held and highlighted as its text is (model/book.zig `Image.words`).
//! Its texts are laid out as they're drawn (svg_walk.zig, svg_text.zig), nothing drawn,
//! and their characters joined into words as a PDF page's are (pdf/text.zig): by the gaps
//! between them, as a drawing's words may each be a text of its own. Each is read along
//! its own baseline, so an axis' label set up the page is words too. One in a nested
//! viewport's clip or past the picture isn't seen, so it's left out; one a `clip-path`
//! cuts away is found all the same.
//!
//! Untrusted, it's bounded: a book's pictures are read on one budget, `book_work_max`,
//! past which the rest have no words; and a picture has no more text than its markup has
//! bytes, whatever its `use`s repeat.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const memory = @import("../base/memory.zig");
const Budget = @import("../gfx/work_budget.zig").Budget;
const matrix = @import("../pdf/matrix.zig");
const pdf_text = @import("../pdf/text.zig");
const page_work = @import("page_work.zig");
const svg = @import("svg.zig");
const svg_text = @import("svg_text.zig");
const svg_tree = @import("svg_tree.zig");
const svg_walk = @import("svg_walk.zig");
const Box = matrix.Box;
const Matrix = matrix.Matrix;

/// The work a book's pictures are read for their words in: a page's drawing, so a book
/// opens no later for them than a page may take.
const book_work_max: u64 = page_work.page_work_max;
/// The work a byte of an SVG's markup takes to be inflated and looked through for a
/// text, which most pictures don't have.
const markup_byte_work = 60;
/// The work a byte of one with a text takes to be read into its elements, and what it's
/// found to say joined into words: small tags full of attributes take the most.
const parsed_byte_work = 600;

/// Characters one after another whose baselines run the same way, from `first` to the
/// next run's: their boxes are turned by `level`, about the picture's corner, so their
/// baselines run right, as text is joined into words.
const Run = struct { level: Matrix, first: u32 };

/// What a picture's words are found in.
const Reading = struct {
    doc: *const svg_tree.Document,
    budget: *Budget,
    scratch: std.mem.Allocator,
    /// What takes the picture's pixels, y down, to a PDF page's units, y up.
    upright: Matrix,
    characters_max: u32,
    chars: std.ArrayList(pdf_text.Char) = .empty,
    runs: std.ArrayList(Run) = .empty,
    /// What each element entered is clipped to, upright.
    clips: [svg_walk.frames_max]Box = undefined,

    /// The document's characters that are seen, `size` its picture's.
    fn read(reading: *Reading, picture: *const book.Image) error{OutOfMemory}!void {
        const walk = try reading.scratch.create(svg_walk.Walk);
        walk.* = .{ .doc = reading.doc, .budget = reading.budget };
        const root = walk.start(.{ .width = picture.width, .height = picture.height }) orelse
            return;
        assert(root.clipped == null);
        reading.clips[0] = .{
            .x0 = 0,
            .y0 = 0,
            .x1 = @floatFromInt(picture.width),
            .y1 = @floatFromInt(picture.height),
        };
        // Bounded: each step is an element, which spends some of the budget, or its end
        while (walk.next()) |step| switch (step) {
            .entered => |*entered| {
                const at = walk.count - 1;
                assert(at > 0); // In another, the root at least
                reading.clips[at] = reading.clip_of(entered, reading.clips[at - 1]);
            },
            .leaf => |*leaf| {
                if (reading.doc.nodes[leaf.element].kind != .text) continue;
                try reading.text(leaf, reading.clips[walk.count - 1]);
                if (reading.chars.items.len == reading.characters_max) return;
            },
            .ended => {},
        };
    }

    /// What an element entered in the clip `within` is clipped to.
    fn clip_of(reading: *const Reading, entered: *const svg_walk.Entered, within: Box) Box {
        const own = entered.clipped orelse return within;
        assert(own.box.x0 <= own.box.x1);
        assert(own.box.y0 <= own.box.y1);
        const bounds = own.ctm.then(reading.upright).bounds(own.box);
        return .{
            .x0 = @max(within.x0, bounds.x0),
            .y0 = @max(within.y0, bounds.y0),
            .x1 = @min(within.x1, bounds.x1),
            .y1 = @min(within.y1, bounds.y1),
        };
    }

    /// A text's characters kept, those whose middle is in the clip `within`.
    fn text(
        reading: *Reading,
        leaf: *const svg_walk.Leaf,
        within: Box,
    ) error{OutOfMemory}!void {
        const chars = &reading.chars;
        const before = chars.items.len;
        assert(before < reading.characters_max);
        const placed = &leaf.placed;
        const setting: svg_text.Setting = .{
            .doc = reading.doc,
            .budget = reading.budget,
            .scratch = reading.scratch,
            .viewport = placed.viewport,
        };
        const ctm = placed.ctm.then(reading.upright);
        const level = level_of(ctm) orelse return;
        const back = level.inverted() orelse return;
        const levelled = ctm.then(level);
        try svg_text.characters_of(&setting, leaf.element, &placed.style, levelled, chars);
        var kept = before;
        for (chars.items[before..]) |char| {
            if (kept == reading.characters_max) break;
            const x, const y = back.apply((char.x0 + char.x1) / 2, (char.y0 + char.y1) / 2);
            const across = x >= within.x0 and x <= within.x1;
            if (!across or !(y >= within.y0 and y <= within.y1)) continue;
            chars.items[kept] = char;
            kept += 1;
        }
        chars.shrinkRetainingCapacity(kept);
        assert(chars.items.len <= reading.characters_max);
        if (kept == before) return;
        if (reading.runs.getLastOrNull()) |last| {
            if (std.meta.eql(last.level, level)) return; // The run goes on
        }
        try reading.runs.append(reading.scratch, .{ .level = level, .first = @intCast(before) });
    }

    /// The characters joined into the picture's text, a line end between runs, and its
    /// words, `picture`'s: each its bytes of the text and its box.
    fn joined(reading: *const Reading, picture: *const book.Image) error{OutOfMemory}!Found {
        const chars = reading.chars.items;
        const runs = reading.runs.items;
        const scratch = reading.scratch;
        assert((chars.len == 0) == (runs.len == 0));
        var out: std.ArrayList(u8) = .empty;
        var words: std.ArrayList(book.PictureWord) = .empty;
        for (runs, 0..) |run, at| {
            const end = if (at + 1 < runs.len) runs[at + 1].first else chars.len;
            const of_run = chars[run.first..end];
            assert(of_run.len > 0);
            if (at > 0) try out.append(scratch, '\n');
            const start: u32 = @intCast(out.items.len);
            try out.appendSlice(scratch, try pdf_text.page_text(scratch, of_run));
            const found = try scratch.alloc(pdf_text.Word, of_run.len);
            // Each run's was turned by an invertible one, or it has no characters
            const back = run.level.inverted().?;
            for (found[0..pdf_text.words(of_run, found)]) |*word| {
                try words.append(scratch, share_of(word, start, back, picture));
            }
        }
        return .{ .text = out.items, .words = words.items };
    }
};

/// A picture's text and words, in the memory they're found in.
const Found = struct { text: []const u8, words: []const book.PictureWord };

/// What turns text set through `ctm` so its baseline runs right: null when it has none,
/// its letters squeezed to nothing.
fn level_of(ctm: Matrix) ?Matrix {
    const length = std.math.hypot(ctm.a, ctm.b);
    if (!(length > 0) or !std.math.isFinite(length)) return null;
    const right = ctm.a / length;
    const up = ctm.b / length;
    assert(@abs(right) <= 1);
    assert(@abs(up) <= 1);
    return .{ .a = right, .b = -up, .c = up, .d = right };
}

/// The words of each SVG in `paragraphs` read into it: its paragraph's text, and where
/// each is in the picture, in `alloc`, the book's memory; and numbered (model/book.zig
/// `number_picture_words`). Read in `scratch`, let go of after each. A picture whose
/// markup won't read, or that `scratch` can't hold, has none.
pub fn find_all(
    alloc: std.mem.Allocator,
    scratch: *memory.Budget,
    paragraphs: []book.Paragraph,
) error{OutOfMemory}!void {
    assert(paragraphs.len > 0);
    var budget: Budget = .{ .left = book_work_max };
    const each = scratch.mark();
    defer scratch.rewind(each);
    for (paragraphs) |*p| {
        const picture = if (p.image) |*image| image else continue;
        if (!picture.svg or !p.flows()) continue;
        assert(p.text.len == 0); // Read once
        scratch.rewind(each);
        const work = scratch.allocator();
        const found = found_in(work, picture, &budget) catch continue;
        // Its gaps between words may take it past its markup's bytes: then none
        if (found.text.len > picture.stored_size()) continue;
        p.text = try alloc.dupe(u8, found.text);
        picture.words = try alloc.dupe(book.PictureWord, found.words);
    }
    book.number_picture_words(paragraphs);
}

/// The text and words of `picture`, in `work`, read on `budget`: none past it, or for
/// one that names no text.
fn found_in(
    work: std.mem.Allocator,
    picture: *const book.Image,
    budget: *Budget,
) svg.Error!Found {
    assert(picture.svg);
    const size = picture.stored_size();
    if (!budget.spend(@as(u64, size) * markup_byte_work)) return .{ .text = "", .words = &.{} };
    const source: svg.Source = .of(picture);
    const markup = try svg.markup(work, &source);
    if (std.mem.indexOf(u8, markup, "text") == null) return .{ .text = "", .words = &.{} };
    if (!budget.spend(@as(u64, size) * parsed_byte_work)) return .{ .text = "", .words = &.{} };
    const doc = try svg.document(work, markup, source.styles, budget);
    const reading = try work.create(Reading);
    const height: f32 = @floatFromInt(picture.height);
    reading.* = .{
        .doc = &doc,
        .budget = budget,
        .scratch = work,
        .upright = .{ .d = -1, .f = height },
        .characters_max = size,
    };
    try reading.read(picture);
    assert(reading.chars.items.len <= size);
    return reading.joined(picture);
}

/// Word `word` of `picture`, its bytes counted from `start`, the box round it as `back`
/// turns it to where it's drawn, in shares of the picture, y down.
fn share_of(
    word: *const pdf_text.Word,
    start: u32,
    back: Matrix,
    picture: *const book.Image,
) book.PictureWord {
    assert(word.start < word.end);
    const width: f32 = @floatFromInt(picture.width);
    const height: f32 = @floatFromInt(picture.height);
    assert(width > 0);
    const box = back.bounds(.{ .x0 = word.x0, .y0 = word.y0, .x1 = word.x1, .y1 = word.y1 });
    return .{
        .start = start + word.start,
        .end = start + word.end,
        .left = std.math.clamp(box.x0 / width, 0, 1),
        .top = std.math.clamp(1 - box.y1 / height, 0, 1),
        .right = std.math.clamp(box.x1 / width, 0, 1),
        .bottom = std.math.clamp(1 - box.y0 / height, 0, 1),
    };
}

/// The words of an SVG of `width` by `height` in a book of its own, in `arena`.
fn test_found(
    arena: std.mem.Allocator,
    markup: []const u8,
    width: u32,
    height: u32,
) !book.Paragraph {
    assert(width > 0);
    assert(height > 0);
    var region = try memory.Region.reserve("svg words test", .bump, 32 << 20);
    defer region.release();
    var scratch: memory.Budget = .{ .name = "test", .region = &region, .limit = 32 << 20 };
    const picture: book.Image = .{ .data = markup, .width = width, .height = height, .svg = true };
    var paragraphs = [_]book.Paragraph{.{ .text = "", .image = picture }};
    book.number_positions(&paragraphs);
    try find_all(arena, &scratch, &paragraphs);
    return paragraphs[0];
}

test "a drawing's words are found where they're drawn, through its uses and transforms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try test_found(arena.allocator(), "<svg width='200' height='100'>" ++
        "<defs><text id='t'>again</text></defs><text x='10' y='20'>One <tspan>two</tspan>" ++
        "</text><text x='10' y='50' fill='none'>under</text>" ++
        "<g transform='translate(100 0)'><use href='#t' y='90'/></g>" ++
        "<text x='10' y='70' visibility='hidden'>hidden</text>" ++
        "<text display='none' y='70'>none</text><text x='500' y='20'>outside</text>" ++
        "<svg width='50' height='50'><text x='60' y='20'>clipped</text></svg></svg>", 200, 100);
    try std.testing.expectEqualStrings("One two\nunder\nagain", p.text);
    const words = p.image.?.words;
    try std.testing.expectEqual(@as(usize, 4), words.len);
    const again = words[3];
    try std.testing.expectEqualStrings("again", p.text[again.start..again.end]);
    try std.testing.expect(again.left >= 0.5); // Where its `use` puts it
    try std.testing.expect(again.top > 0.7);
    try std.testing.expect(again.bottom <= 1);
    try std.testing.expect(words[0].right <= words[1].left);
}

test "a drawing's label set up the page or along a slope is read in words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try test_found(arena.allocator(), "<svg width='200' height='200'>" ++
        "<text transform='translate(20 180) rotate(-90)'>Temperature axis</text>" ++
        "<text transform='translate(60 180) rotate(-60)'>Rising trend</text>" ++
        "<text transform='translate(180 20) rotate(180)'>Upside down</text>" ++
        "<text x='100' y='190'>Time axis</text></svg>", 200, 200);
    const text = "Temperature axis\nRising trend\nUpside down\nTime axis";
    try std.testing.expectEqualStrings(text, p.text);
    const words = p.image.?.words;
    try std.testing.expectEqual(@as(usize, 8), words.len);
    const first = words[0];
    try std.testing.expect(first.bottom - first.top > first.right - first.left); // Up the page
    try std.testing.expect(words[1].bottom <= first.top); // Its next word above it
    try std.testing.expect(words[5].right <= words[4].left); // Upside down, to its left
}

test "a drawing's text repeated by its uses is bounded by its markup, and its time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var markup: std.ArrayList(u8) = .empty;
    try markup.appendSlice(alloc, "<svg width='9' height='9'><defs><g id='a0'><text y='5' " ++
        "font-size='1'>a b</text></g>");
    for (1..5) |at| {
        try markup.print(alloc, "<g id='a{d}'>", .{at});
        for (0..60) |_| try markup.print(alloc, "<use href='#a{d}'/>", .{at - 1});
        try markup.appendSlice(alloc, "</g>");
    }
    try markup.appendSlice(alloc, "</defs><use href='#a4'/></svg>");
    const p = try test_found(alloc, markup.items, 9, 9);
    try std.testing.expect(p.text.len <= markup.items.len);
}
