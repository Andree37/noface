//! A page's text and where each character sits (ISO 32000-1, 9.4): its content walked
//! (walk.zig) as the renderer walks it, each glyph's characters placed through the text
//! and current transformation matrices, and the page's characters joined into text with
//! spaces and line ends where the gaps between them fall. Boxes are in the page's own
//! units, y up, as the content stream gives them; the reader turns them into screen
//! places. Pictures, paths and colour are the renderer's and are passed over here.
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");
const document = @import("document.zig");
const test_files = @import("test_files.zig");
const text_font = @import("text_font.zig");
const text_state = @import("text_state.zig");
const walk = @import("walk.zig");
const matrix = @import("matrix.zig");
const unicode = @import("../text/unicode.zig");
const work_budget = @import("../gfx/work_budget.zig");
const device = @import("../model/device.zig");
const Budget = work_budget.Budget;
const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;

/// A gap wider than this share of the font size between two characters on a line is a
/// space between words.
const space_gap = 0.25;
/// A baseline moved by more than this share of the font size starts a new line.
const line_gap = 0.5;
/// The most work reading one page's text may do: as much as drawing it may
/// (`device.page_work_max`). The walk charges reading the text what it charges drawing
/// for the same operators (walk.zig `turn_work`, `byte_work`), and drawing also pays for
/// what it draws and the patterns and masks it runs: so a page drawn whole has its text
/// read whole, and a page's characters as it's drawn are the first of its text's. Past
/// it, the rest of the page's text is left out.
pub const text_work_max: u64 = device.page_work_max(device.target);

pub const Matrix = matrix.Matrix;
pub const Char = walk.Char;
/// A page's characters as its content places them: by `chars`, and by the renderer as
/// it draws the page, each through the one walk (walk.zig), so the two agree to the bit.
pub const Collector = walk.Collector;

/// The page's characters in the order the content stream draws them, read in `work`,
/// those its reading reaches within `text_work_max`.
pub fn chars(
    doc: *Document,
    work: std.mem.Allocator,
    page: document.Page,
) document.Error![]const Char {
    assert(doc.pages.len > 0);
    var collector: Collector = .{ .alloc = work };
    try collect(doc, work, page, &collector, null);
    assert(collector.list.items.len <= std.math.maxInt(u32));
    return collector.list.items;
}

/// The page's characters put in `collector`, as `chars` reads them: all of them once it
/// returns, but those past `text_work_max`, some of them when it fails, and the bytes
/// walked for them counted either way. Its fonts found in `kept` when they're there,
/// and kept there when there's room, for a book's pages read one after another
/// (format.zig); null reads each in `work`.
pub fn collect(
    doc: *Document,
    work: std.mem.Allocator,
    page: document.Page,
    collector: *Collector,
    kept: ?*KeptFonts,
) document.Error!void {
    assert(doc.pages.len > 0);
    assert(collector.list.items.len == 0);
    var reading: Reading = .{ .doc = doc, .work = work, .kept = kept };
    var budget: Budget = .{ .left = text_work_max };
    const contents = try walk.page_contents(doc, work, page);
    const start = Reading.start;
    try walk.walk(doc, work, &budget, &reading, collector, contents, page.resources, start);
    assert(budget.left <= text_work_max);
}

/// The fonts a book's pages are read in, kept from page to page while they're read one
/// after another (format.zig), each read once, by its object's number, in memory of
/// its own: a book sets the same few fonts on every page, and reading a font's
/// `ToUnicode` map was a third of reading a page's text. A font's text never changes
/// once read, so a kept one reads every page as one read for it would. Past its room,
/// or its table's, fonts are read in each page's memory, as before.
pub const KeptFonts = struct {
    memory: std.heap.FixedBufferAllocator,
    map: std.AutoHashMapUnmanaged(u32, *Reading.Font),
    /// The room or the table ran out: no more kept.
    full: bool = false,

    /// The most fonts kept: the table is made once, at its full size.
    const fonts_max = 256;
    /// The memory fonts are kept in, a book's few dozen's room several times over: a
    /// simple font's text is two kilobytes, its `ToUnicode` map a few more.
    pub const bytes: u32 = 256 << 10;

    /// Fonts kept in `buffer`, `bytes` long, which lasts as long as they're read.
    pub fn init(buffer: []u8) error{OutOfMemory}!KeptFonts {
        assert(buffer.len == bytes);
        var kept: KeptFonts = .{ .memory = .init(buffer), .map = .empty };
        try kept.map.ensureTotalCapacity(kept.memory.allocator(), fonts_max);
        assert(kept.map.count() == 0);
        return kept;
    }

    /// Font `read`, object `num`, copied into the kept memory: null when it's full.
    fn keep(kept: *KeptFonts, num: u32, read: *const text_font.Font) ?*Reading.Font {
        assert(!kept.map.contains(num)); // Kept once, else found
        if (kept.full) return null;
        if (kept.map.count() == fonts_max) return kept.filled();
        const alloc = kept.memory.allocator();
        const font = alloc.create(Reading.Font) catch return kept.filled();
        font.* = .{ .text = read.copy(alloc) catch return kept.filled() };
        kept.map.putAssumeCapacityNoClobber(num, font);
        assert(kept.map.count() <= fonts_max);
        return font;
    }

    fn filled(kept: *KeptFonts) ?*Reading.Font {
        assert(kept.map.count() <= fonts_max);
        kept.full = true;
        return null;
    }
};

/// The walk's sink for a page's text: it reads the fonts' text and draws nothing, the
/// characters collected by the walk itself.
const Reading = struct {
    doc: *Document,
    /// The page's memory, its fonts read into it.
    work: std.mem.Allocator,
    /// Each font the page names, made once, by reference or in place alike.
    fonts: std.AutoHashMapUnmanaged(walk.FontName, *Font) = .empty,
    /// The fonts kept from page to page, when there are: those named by reference.
    kept: ?*KeptFonts,

    /// A font as text is read in: its text's alone.
    const Font = struct { text: text_font.Font };
    /// Nothing is painted, so no state of its own beside the walk's.
    const State = walk.Graphics(Font, void);
    /// A page's state as its text is read: in its own units, through a device that
    /// leaves them as they are.
    const start: State = .{ .ctm = .{}, .paint = {} };

    /// The font `named` gives, made the first time it's named: once a page, however
    /// many `Tf`s name it, as each made would be kept in the page's memory.
    pub fn font(reading: *Reading, named: Object) document.Error!?*Font {
        assert(reading.fonts.count() <= std.math.maxInt(u32));
        const name = walk.FontName.of(named) orelse return null;
        if (reading.fonts.get(name)) |found| return found;
        const font_made = try reading.font_of(named) orelse return null;
        assert(!reading.fonts.contains(name)); // Made once, else found above
        try reading.fonts.putNoClobber(reading.work, name, font_made);
        return font_made;
    }

    /// The font `named` gives, from the fonts kept when it's there, else read in the
    /// page's memory and kept when there's room: null for no font.
    fn font_of(reading: *Reading, named: Object) document.Error!?*Font {
        const number: ?u32 = if (named == .ref) named.ref.num else null;
        if (reading.kept) |kept| assert(kept.map.count() <= KeptFonts.fonts_max);
        if (reading.kept) |kept| {
            if (number) |num| if (kept.map.get(num)) |found| return found;
        }
        const dict = try reading.doc.dict_of(named) orelse return null;
        const read = try text_font.Font.of(reading.doc, reading.work, dict);
        if (reading.kept) |kept| {
            if (number) |num| if (kept.keep(num, &read)) |kept_font| return kept_font;
        }
        const page_font = try reading.work.create(Font);
        page_font.* = .{ .text = read };
        assert(page_font.text.kind == std.meta.activeTag(read.kind));
        return page_font;
    }

    /// The walk has collected the glyph's characters, all that's read of it: a Type 3
    /// glyph's description draws, so isn't run.
    pub fn glyph(
        _: *Reading,
        _: *const State,
        _: text_state.Placed,
    ) document.Error!?walk.GlyphDescription {
        return null;
    }

    /// Paths, colours and pictures are the renderer's: passed over.
    pub fn command(_: *Reading, _: *State, _: Dict, _: walk.Command) document.Error!void {}

    /// Colours are the renderer's: passed over.
    pub fn color(_: *Reading, _: *State, _: Dict, _: walk.Color) document.Error!void {}

    /// A pattern's cell draws, none of its text the page's characters: never run.
    pub fn ink_ready(_: *Reading, _: *State) document.Error!?walk.Cell {
        return null;
    }

    /// No cell is handed back (`ink_ready`), so none begins.
    pub fn cell_begun(_: *Reading, _: *State) document.Error!void {
        unreachable;
    }

    /// No cell is handed back (`ink_ready`), so none ends.
    pub fn cell_ended(_: *Reading) document.Error!?walk.Cell {
        unreachable;
    }

    /// A graphics state's line and paint are the renderer's, and a soft mask's group
    /// draws, none of its text the page's characters: never run. Its font the walk sets.
    pub fn graphics_state(_: *Reading, _: *State, _: Dict) document.Error!?object.Ref {
        return null;
    }

    /// No mask's group is handed back (`graphics_state`), so none begins.
    pub fn mask_begun(_: *Reading, _: *State) document.Error!void {
        unreachable;
    }

    /// No mask's group is handed back (`graphics_state`), so none ends.
    pub fn mask_ended(_: *Reading, _: *State) document.Error!void {
        unreachable;
    }

    /// A transparency group's text is the page's, read as any form's: nothing to begin.
    pub fn group_begun(_: *Reading, _: *State, _: Dict) document.Error!void {}

    /// Nothing begun, nothing to end.
    pub fn group_ended(_: *Reading, _: *State) document.Error!void {}
};

/// The page's text from its characters: a space where the gap to the next character
/// on the line is wider than a word's, a line end where the baseline moves, as the
/// content stream's order gives them.
pub fn page_text(alloc: std.mem.Allocator, page_chars: []const Char) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var joiner: Joiner = .{};
    assert(page_chars.len <= std.math.maxInt(u32));
    for (page_chars) |char| {
        const joined = joiner.next(char) orelse continue;
        try out.appendSlice(alloc, joined.gap);
        try out.appendSlice(alloc, joined.char());
    }
    assert(out.items.len == joiner.bytes);
    return out.items;
}

/// A word of a page's text: its bytes in what `page_text` makes of the same characters,
/// and the box round its characters, in the page's units, y up.
pub const Word = struct {
    start: u32,
    end: u32,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    /// A word starting with `char`, its bytes from `start` to `end`.
    fn of(char: Char, start: u32, end: u32) Word {
        assert(start < end);
        assert(char.size > 0); // As the walk places a character, at a size
        return .{
            .start = start,
            .end = end,
            .x0 = char.x0,
            .y0 = char.y0,
            .x1 = char.x1,
            .y1 = char.y1,
        };
    }

    /// The word gone on to `char`, its bytes now ending at `end`.
    fn grow(word: *Word, char: Char, end: u32) void {
        assert(end > word.end);
        word.end = end;
        word.x0 = @min(word.x0, char.x0);
        word.y0 = @min(word.y0, char.y0);
        word.x1 = @max(word.x1, char.x1);
        word.y1 = @max(word.y1, char.y1);
        assert(word.start < word.end);
    }
};

/// The words of `page_chars` as `page_text` joins them, into `out`: as many as it
/// holds, those past it left out. Says how many.
pub fn words(page_chars: []const Char, out: []Word) u32 {
    assert(page_chars.len <= std.math.maxInt(u32));
    var joiner: Joiner = .{};
    var count: u32 = 0;
    var open: ?Word = null; // The word being read, until a gap or a space ends it
    for (page_chars) |char| {
        const joined = joiner.next(char) orelse continue;
        const ends = joined.gap.len > 0 or is_space(char.code_point);
        if (ends) {
            if (open) |word| count = put(out, count, word);
            open = null;
        }
        if (is_space(char.code_point)) continue;
        if (open) |*word| {
            word.grow(char, joiner.bytes);
        } else {
            open = .of(char, joiner.bytes - @as(u32, joined.len), joiner.bytes);
        }
    }
    if (open) |word| count = put(out, count, word);
    assert(count <= out.len);
    return count;
}

/// `out` with `word` put at `count`, when there's room: the count after.
fn put(out: []Word, count: u32, word: Word) u32 {
    assert(count <= out.len);
    assert(word.start < word.end);
    if (count == out.len) return count;
    out[count] = word;
    return count + 1;
}

/// Whether a page's character `code_point` is a space, which ends a word and has no ink:
/// ASCII's white space, and the space that doesn't break.
pub fn is_space(code_point: u21) bool {
    if (code_point < 0x80) return std.ascii.isWhitespace(@intCast(code_point));
    return code_point == 0xa0;
}

/// Joins a page's characters one at a time as its text: what goes before each, and
/// its bytes, the text's length kept as it grows.
const Joiner = struct {
    previous: ?Char = null,
    bytes: u32 = 0,

    const Joined = struct {
        gap: []const u8,
        encoded: [4]u8,
        len: u3,

        fn char(joined: *const Joined) []const u8 {
            return joined.encoded[0..joined.len];
        }
    };

    /// What `char` adds to the text, or null for a character that can't be written.
    fn next(joiner: *Joiner, char: Char) ?Joined {
        assert(joiner.bytes <= std.math.maxInt(u32) - 8); // Room for a gap and a character
        var joined: Joined = .{ .gap = "", .encoded = undefined, .len = 0 };
        const encoded = unicode.encode(char.code_point, &joined.encoded) orelse return null;
        joined.len = @intCast(encoded.len);
        assert(joined.len >= 1);
        if (joiner.previous) |previous| joined.gap = separator(previous, char);
        joiner.previous = char;
        joiner.bytes += @intCast(joined.gap.len + joined.len);
        return joined;
    }
};

/// What goes between two characters drawn one after the other: a line end when the
/// baseline moved, a space for a word's gap, else nothing (one already drawn counts).
/// Lines run the way their characters are set: across or down (9.7.4.3), so text set in
/// columns is read down each.
fn separator(before: Char, after: Char) []const u8 {
    const size = @max(before.size, after.size);
    assert(before.size >= 0);
    assert(after.size >= 0);
    if (size == 0) return "";
    if (before.writing != after.writing) return "\n"; // A line of the other way
    const previous = course(before);
    const next = course(after);
    if (@abs(next.line - previous.line) > size * line_gap) return "\n";
    if (before.code_point == ' ' or after.code_point == ' ') return "";
    if (next.start - previous.end > size * space_gap) return " ";
    if (next.end < previous.start) return " "; // Moved back on the same line: a new run of words
    return "";
}

/// Where a character is on its line, read the way it's set: from its start to its end
/// along it, as reading goes on (right across, down when set down), and the line's place
/// across it.
const Course = struct { start: f32, end: f32, line: f32 };

fn course(char: Char) Course {
    return switch (char.writing) {
        .horizontal => .{ .start = char.x0, .end = char.x1, .line = char.y0 },
        .vertical => .{ .start = -char.y1, .end = -char.y0, .line = char.x0 },
    };
}

fn text_of(alloc: std.mem.Allocator, page_content: []const u8) ![]const u8 {
    assert(page_content.len > 0);
    const stream = try std.fmt.allocPrint(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{
        page_content.len, page_content,
    });
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> /XObject << /X1 6 0 R >> >> >>",
        stream,
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 100 100] /Length 33 >>\nstream\n" ++
            "BT /F1 10 Tf 0 0 Td (form) Tj ET\nendstream",
    });
    var doc = try Document.open(alloc, pdf, "");
    assert(doc.pages.len == 1);
    return page_text(alloc, try chars(&doc, alloc, doc.pages[0]));
}

test "a page's text comes out in words and lines, with kerning and forms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A Q with no q before it restores nothing, as a careless file has it
    const lines = "Q BT /F1 12 Tf 72 700 Td (Hello) Tj ( world) Tj 0 -14 Td " ++
        "[(Ke) -20 (rned) -1000 (gap)] TJ T* ET q 1 0 0 1 300 300 cm /X1 Do Q";
    const text = try text_of(alloc, lines);
    try std.testing.expectEqualStrings("Hello world\nKerned gap\nform", text);
}

test "text set down is read down each column, a column a line" {
    // Identity-V: once each glyph went on across, and read as a line of its own
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const show = "BT /F1 10 Tf 100 700 Td <00410042> Tj 0 -30 Td <0043> Tj " ++
        "-20 10 Td <0044> Tj ET";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try std.fmt.allocPrint(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{
            show.len, show,
        }),
        "<< /Type /Font /Subtype /Type0 /Encoding /Identity-V /ToUnicode /Identity-V " ++
            "/DescendantFonts [6 0 R] >>",
        "<< /Type /Font /Subtype /CIDFontType2 >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const page_chars = try chars(&doc, alloc, doc.pages[0]);
    try std.testing.expectEqualStrings("AB C\nD", try page_text(alloc, page_chars));
    // Each a font size under the last, from where it's set
    try std.testing.expectEqual(page_chars[0].y0 - 10, page_chars[1].y0);
    try std.testing.expectEqual(page_chars[0].x0, page_chars[1].x0);
    try std.testing.expectEqual(@as(f32, 700), page_chars[0].y1);
}

test "a page's words are where its text has them, each boxed round its characters" {
    const at = struct {
        fn char(code_point: u21, x: f32, y: f32) Char {
            return .{
                .code_point = code_point,
                .x0 = x,
                .y0 = y,
                .x1 = x + 6,
                .y1 = y + 10,
                .size = 10,
            };
        }
    }.char;
    // "ab cd" on a line, a space drawn between them, then "ef" a line under
    const page = [_]Char{
        at('a', 0, 100),  at('b', 6, 100), at(' ', 12, 100), at('c', 18, 100),
        at('d', 24, 100), at('e', 0, 80),  at('f', 6, 80),
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const joined = try page_text(arena.allocator(), &page);
    var out: [8]Word = undefined;
    const count = words(&page, &out);
    try std.testing.expectEqual(@as(u32, 3), count);
    const want = [_][]const u8{ "ab", "cd", "ef" };
    for (out[0..count], want) |word, text| {
        try std.testing.expectEqualStrings(text, joined[word.start..word.end]);
    }
    try std.testing.expectEqual(@as(f32, 30), out[1].x1);
    try std.testing.expectEqual(@as(f32, 80), out[2].y0);
    // Past the room given, the rest are left out
    try std.testing.expectEqual(@as(u32, 1), words(&page, out[0..1]));
}

/// The text of a page showing `abc` in font `font`, with `extra` as object 6.
fn text_in_font(alloc: std.mem.Allocator, font: []const u8, extra: []const u8) ![]const u8 {
    assert(font.len > 0);
    assert(extra.len > 0);
    const show = "BT /F1 12 Tf (abc) Tj ET";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try std.fmt.allocPrint(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{
            show.len, show,
        }),
        font,
        extra,
    });
    var doc = try Document.open(alloc, pdf, "");
    return page_text(alloc, try chars(&doc, alloc, doc.pages[0]));
}

test "a font's numbers of any size, and a font of nothing, are read without a crash" {
    // `/Differences` from most of an i64 once overflowed as each name counted it up, and
    // a font of an empty dictionary tripped an assertion it had `/Subtype`: each as the
    // book opened
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fonts = [_][]const u8{
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding " ++
            "<< /Differences [9223372036854775807 /a /b -9223372036854775807 /c] >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar " ++
            "9223372036854775807 /Widths [1 2 3] >>",
        "<< >>",
    };
    for (fonts) |font| {
        try std.testing.expectEqualStrings("abc", try text_in_font(alloc, font, "null"));
    }
}

test "a font's map that can't be read is passed over, the font read without it" {
    // A `ToUnicode` stream of a filter noface hasn't: once the whole page's text was lost
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 6 0 R >>";
    const bogus = "<< /Filter /Bogus /Length 2 >>\nstream\nxx\nendstream";
    try std.testing.expectEqualStrings("abc", try text_in_font(alloc, font, bogus));
}

test "a ToUnicode map of every code over and over is read to its most, not for each" {
    // Two hundred ranges of every two-byte code: once thirteen million writes for each
    // page, the book's opening hours long; now as many as one map holds
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var map: std.ArrayList(u8) = .empty;
    try map.appendSlice(alloc, "beginbfrange ");
    for (0..200) |i| try map.print(alloc, "<{X:0>2}0000> <{X:0>2}FFFF> <0041>\n", .{ i, i });
    try map.appendSlice(alloc, "endbfrange");
    const stream = try std.fmt.allocPrint(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{
        map.items.len, map.items,
    });
    const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 6 0 R >>";
    const text = try text_in_font(alloc, font, stream);
    try std.testing.expectEqual(3, try std.unicode.utf8CountCodepoints(text)); // One each
    var doc = try Document.open(alloc, try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "null",
        font,
        stream,
    }), "");
    const dict = (try doc.dict_of(.{ .ref = .{ .num = 5, .gen = 0 } })).?;
    const read = try text_font.Font.of(&doc, alloc, dict);
    try std.testing.expect(read.to_unicode.count() <= 1 << 16);
}

test "a ligature's glyph is one character of the text, which search folds to its letters" {
    // A font without `ToUnicode` naming a glyph `fi` (StandardEncoding's 0xAE, or by
    // `/Differences`), as TeX's Type 1 fonts do: read as U+FB01, one character for its
    // one glyph, so the book's character places stay the glyphs'; search and the
    // dictionary fold it to "fi" (unicode.fold), so "find" matches "\u{FB01}nd"
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding " ++
        "<< /Differences [97 /fi] >> >>";
    try std.testing.expectEqualStrings("\u{FB01}bc", try text_in_font(alloc, font, "null"));
    const folded = unicode.fold(0xFB01);
    try std.testing.expectEqualSlices(u21, &.{ 'f', 'i' }, folded.slice());
}

/// The text of a page of `pairs` `q Q`s between an `a` and a `b`, each shown in Courier.
fn text_around_saves(alloc: std.mem.Allocator, pairs: u32) ![]const u8 {
    const pair = "q Q ";
    const first = "BT /F1 12 Tf (a) Tj ET ";
    const last = "BT /F1 12 Tf (b) Tj ET";
    assert(pairs * pair.len <= walk.content_size_max); // A content stream's
    const content = try alloc.alloc(u8, @intCast(first.len + pairs * pair.len + last.len));
    @memcpy(content[0..first.len], first);
    for (0..pairs) |i| @memcpy(content[first.len + i * pair.len ..][0..pair.len], pair);
    @memcpy(content[content.len - last.len ..], last);
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try std.fmt.allocPrint(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{
            content.len, content,
        }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const text = try page_text(alloc, try chars(&doc, alloc, doc.pages[0]));
    assert(text.len <= first.len + last.len); // No more than its two words
    return text;
}

test "a page's text is read as far as its work pays for, the rest left out" {
    // `q Q`s between two words, more than a page's work pays for: once the text read had
    // no budget, and read every operator however long that took, as the book opened
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pair_work = 2 * walk.turn_work + "q Q ".len * walk.byte_work;
    const pairs_paid = text_work_max / pair_work;
    try std.testing.expectEqualStrings("a", try text_around_saves(alloc, pairs_paid + 1));
    // Half as many are read past, to the word after them
    const both = try text_around_saves(alloc, pairs_paid / 2);
    try std.testing.expectEqualStrings("ab", both);
}
