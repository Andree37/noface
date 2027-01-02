//! The layout of a page of paragraphs, and its drawing in 8-bit gray.
const std = @import("std");
const assert = std.debug.assert;
const Font = @import("../gfx/font.zig").Font;
const Page = @import("../gfx/page.zig").Page;
const rows = @import("../gfx/rows.zig");
const book_model = @import("../model/book.zig");
const table_model = @import("../model/table.zig");
const hits_mod = @import("hits.zig");
const hyphen = @import("hyphen.zig");
const lines = @import("lines.zig");
const table_rows = @import("table_rows.zig");
const list_marker = @import("../text/list_marker.zig");
const Above = lines.Above;
const Column = lines.Column;
const Hits = hits_mod.Hits;
const Layout = lines.Layout;
const Link = book_model.Link;
const Paragraph = book_model.Paragraph;
const Pen = lines.Pen;
const Pos = book_model.Pos;
const Row = table_model.Row;
const Source = lines.Source;
const Table = table_model.Table;
const TestFaces = lines.TestFaces;
const test_font = lines.test_font;
const test_layout = lines.test_layout;

/// Half a line is left below a picture, before the text goes on.
const picture_gap_parts = 2;

/// Whether `para`, `byte` has reached the stop position.
fn at_stop(layout: *const Layout, para: u32, byte: u32) bool {
    const stop = layout.stop orelse return false;
    const here = book_model.Pos{ .para = para, .byte = byte };
    return !here.is_before(stop);
}

/// A picture's size on the page, in pixels.
const PictureSize = struct { width: i32, height: i32 };

/// A picture's size on the page: as large as fits in the whole pixels of `width_max` by
/// `height_max`, and at most `picture_scale_max` times its own.
fn image_size(picture: book_model.Image, width_max: f32, height_max: f32) PictureSize {
    assert(width_max > 0);
    assert(height_max > 0);
    assert(picture.width > 0);
    assert(picture.height > 0);
    const own: rows.Size = .{ .width = picture.width, .height = picture.height };
    const box: rows.Size = .{
        .width = @intCast(@min(whole_px(width_max), @as(u64, own.width) * picture_scale_max)),
        .height = @intCast(@min(whole_px(height_max), @as(u64, own.height) * picture_scale_max)),
    };
    const fit = rows.fitted(own, box);
    assert(fit.width <= @as(u64, own.width) * picture_scale_max);
    assert(fit.height <= @as(u64, own.height) * picture_scale_max);
    return .{ .width = @intCast(fit.width), .height = @intCast(fit.height) };
}

/// The most times its own size a picture is drawn at, so small ornaments aren't blocks.
const picture_scale_max = 2;

/// The whole pixels in `length`, one at least.
fn whole_px(length: f32) u32 {
    assert(length > 0);
    return @max(1, @as(u32, @intFromFloat(length)));
}

/// Lays out one page from `start`, drawing it into `target` when given (else only
/// measuring, to find where pages break), and returns where the next page starts.
pub fn layout_page(
    font: *Font,
    target: ?Page,
    geometry: Page,
    paras: []const Paragraph,
    start: book_model.Pos,
    layout: *const Layout,
    hits: ?*Hits,
) !book_model.Pos {
    assert(start.para < paras.len);
    if (target) |page| @memset(page.buf, 0xff);
    var sheet: Sheet = .of(font, target, geometry, paras, layout, hits);
    sheet.filled.opened_by_book = start.byte == 0 and paras[start.para].page_start;
    const next = try sheet.set(start);
    assert(!next.is_before(start));
    return next;
}

/// Where the page that's to show `at` from its top starts: there, or in a table with the first
/// of the rows that stay together on a page.
pub fn page_start(
    font: *Font,
    geometry: Page,
    paras: []const Paragraph,
    at: Pos,
    layout: *const Layout,
) !Pos {
    assert(at.para <= paras.len);
    if (at.para == paras.len) return at;
    var sheet: Sheet = .of(font, null, geometry, paras, layout, null);
    const start = try sheet.rows.page_start(at.para) orelse return at;
    assert(!at.is_before(start));
    return start;
}

/// A page being set: what all of it is set by, and how far down it has got.
const Sheet = struct {
    font: *Font,
    target: ?Page,
    paras: []const Paragraph,
    layout: *const Layout,
    hits: ?*Hits,
    column: Column,
    bottom: i32,
    filled: lines.Filled,
    rows: table_rows.Rows,

    fn of(
        font: *Font,
        target: ?Page,
        geometry: Page,
        paras: []const Paragraph,
        layout: *const Layout,
        hits: ?*Hits,
    ) Sheet {
        const bottom = @as(i32, @intCast(geometry.height)) - layout.margin_bottom;
        assert(bottom > layout.margin_top);
        assert(geometry.width > 2 * layout.margin_x);
        const column: Column = .of_page(geometry, layout);
        return .{
            .font = font,
            .target = target,
            .paras = paras,
            .layout = layout,
            .hits = hits,
            .column = column,
            .bottom = bottom,
            .filled = .{ .top = layout.margin_top },
            .rows = .{
                .font = font,
                .paras = paras,
                .layout = layout,
                .hits = hits,
                .column = column,
                .bottom = bottom,
            },
        };
    }

    /// Sets what's from `start` until the page is full, or the stop or the end is reached, and
    /// returns where that is.
    fn set(sheet: *Sheet, start: book_model.Pos) !book_model.Pos {
        assert(!sheet.filled.inked);
        assert(sheet.filled.top == sheet.layout.margin_top);
        var pos = start;
        while (pos.para < sheet.paras.len) {
            if (at_stop(sheet.layout, pos.para, pos.byte)) return pos;
            if (try sheet.rows.row_at(pos.para)) |placed| {
                const next = try sheet.rows.set(&placed, pos, &sheet.filled, sheet.target);
                if (next) |elsewhere| return elsewhere;
                pos = placed.row.end();
            } else {
                if (try sheet.set_paragraph(pos)) |next| return next;
                pos = .{ .para = pos.para + 1, .byte = 0 };
            }
        }
        return pos;
    }

    /// Sets the paragraph at `pos`, from there on: where the next page starts, or null when
    /// there's room for more.
    fn set_paragraph(sheet: *Sheet, pos: book_model.Pos) !?book_model.Pos {
        assert(pos.para < sheet.paras.len);
        assert(sheet.filled.top >= sheet.layout.margin_top);
        const para = &sheet.paras[pos.para];
        if (!para.flows()) return null;
        if (para.page_start and sheet.filled.inked) return .{ .para = pos.para, .byte = 0 };
        if (para.image) |picture| return sheet.set_picture(pos.para, picture);
        const blank = book_model.is_blank(para.text);
        if (blank and sheet.filled.carries_over(&para.look)) return null;
        const source: Source = .whole(sheet.layout, sheet.font, sheet.paras, pos.para);
        const starts = pos.byte == 0;
        const until = if (sheet.stop_in(pos.para)) |byte| @min(byte, source.to) else source.to;
        var pen: Pen = .{ .top = sheet.filled.top };
        const left_off = try lines.set_lines(&.{
            .source = source,
            .look = para.look,
            .target = sheet.target,
            .byte = pos.byte,
            .until = until,
            .hits = sheet.hits,
            .column = sheet.column,
            .bottom = sheet.bottom,
            .above = if (starts) .of(&para.look, sheet.font, sheet.filled.inked) else .none,
        }, &pen);
        sheet.filled.top = pen.top;
        if (left_off) |byte| return .{ .para = pos.para, .byte = byte };
        if (!blank or para.look.rule_before) sheet.filled.inked = true;
        return null;
    }

    /// The byte of paragraph `para` the page stops at, if it stops in it.
    fn stop_in(sheet: *const Sheet, para: u32) ?u32 {
        const stop = sheet.layout.stop orelse return null;
        assert(stop.para >= para);
        return if (stop.para == para) stop.byte else null;
    }

    /// Sets the picture that's paragraph `index`, on the next page where there's no room.
    fn set_picture(sheet: *Sheet, index: u32, picture: book_model.Image) ?book_model.Pos {
        assert(picture.width > 0);
        assert(picture.height > 0);
        const look = &sheet.paras[index].look;
        const font = sheet.font;
        const above: Above = .of(look, font, sheet.filled.inked);
        const page_top = Above.top_of_page(look, font, sheet.layout);
        const room: f32 = @floatFromInt(sheet.bottom - page_top);
        const size = image_size(picture, sheet.column.width, room);
        const foot = sheet.filled.top + above.height + size.height;
        const fits = foot <= sheet.bottom + font.ascent;
        if (sheet.filled.inked and !fits) return .{ .para = index, .byte = 0 };
        sheet.filled.top = if (fits) sheet.filled.top + above.height else page_top;
        if (sheet.target) |page| {
            if (above.rule) above.draw(page, font, sheet.layout, &sheet.column, sheet.filled.top);
            const left = sheet.column.centred(size.width);
            const top = sheet.filled.top;
            draw_picture(page, sheet.layout, picture, left, size, top, index, sheet.hits);
        }
        sheet.filled.top += size.height + @divTrunc(font.line_height, picture_gap_parts);
        sheet.filled.inked = true;
        assert(sheet.filled.top > page_top);
        return null;
    }
};

fn draw_picture(
    page: Page,
    layout: *const Layout,
    picture: book_model.Image,
    x: u32,
    size: PictureSize,
    top: i32,
    para_index: u32,
    hits: ?*Hits,
) void {
    assert(size.width > 0);
    assert(size.height > 0);
    if (layout.images) |images| {
        const width: u32 = @intCast(size.width);
        const height: u32 = @intCast(size.height);
        images.draw(images.ctx, page, picture, x, @intCast(top), width, height);
    }
    if (hits) |hits_kept| hits_kept.add_picture(.{
        .x = @intCast(x),
        .y = @intCast(top),
        .w = size.width,
        .h = size.height,
        .target = para_index,
    });
    const rect: PictureRect = .{ .x = @intCast(x), .y = top, .size = size };
    for (picture.words) |*word| {
        const placed = rect.word_at(word, para_index) orelse continue;
        if (lines.any_marked(layout.marks, para_index, word.start, word.end)) {
            layout.underline.draw_in(page, &placed);
        }
        if (hits) |hits_kept| hits_kept.add_word(placed);
    }
}

/// Where a picture is on the page.
const PictureRect = struct {
    x: i32,
    y: i32,
    size: PictureSize,

    /// A word in the picture as a word of the page: null for one less than a pixel.
    fn word_at(
        rect: *const PictureRect,
        word: *const book_model.PictureWord,
        para_index: u32,
    ) ?book_model.Word {
        assert(word.start < word.end);
        const width: f32 = @floatFromInt(rect.size.width);
        const height: f32 = @floatFromInt(rect.size.height);
        const left: i32 = @intFromFloat(word.left * width);
        const top: i32 = @intFromFloat(word.top * height);
        const right: i32 = @intFromFloat(word.right * width);
        const bottom: i32 = @intFromFloat(word.bottom * height);
        if (right <= left or bottom <= top) return null;
        assert(right <= rect.size.width);
        assert(bottom <= rect.size.height);
        return .{
            .x = rect.x + left,
            .y = rect.y + top,
            .w = right - left,
            .h = bottom - top,
            .para = para_index,
            .start = word.start,
            .end = word.end,
            .box_is_line = false,
        };
    }
};

pub fn render_page(
    font: *Font,
    page: Page,
    paras: []const Paragraph,
    start: book_model.Pos,
    layout: *const Layout,
    hits: ?*Hits,
) !book_model.Pos {
    assert(page.buf.len > 0);
    assert(page.width <= page.stride);
    return layout_page(font, page, page, paras, start, layout, hits);
}

test "pictures fit the page and small ones stay small" {
    const big = image_size(.{ .data = "", .width = 2000, .height = 1000 }, 1000, 1400);
    try std.testing.expectEqual(@as(i32, 1000), big.width);
    try std.testing.expectEqual(@as(i32, 500), big.height);
    const tall = image_size(.{ .data = "", .width = 500, .height = 3000 }, 1000, 1400);
    try std.testing.expectEqual(@as(i32, 1400), tall.height);
    const ornament = image_size(.{ .data = "", .width = 50, .height = 16 }, 1000, 1400);
    try std.testing.expectEqual(@as(i32, 100), ornament.width);
}

/// A test page's own size: any that holds the few lines set in it.
const test_page_size: rows.Size = .{ .width = 600, .height = 420 };

/// One page drawn from `start` on a fresh page, its words' places and where it ends.
const TestPage = struct {
    pixels: [test_page_size.width * test_page_size.height]u8 = undefined,
    hits: Hits = .{},
    next: book_model.Pos = .{},

    fn create() !*TestPage {
        const made = try std.testing.allocator.create(TestPage);
        made.* = .{};
        return made;
    }

    fn destroy(out: *TestPage) void {
        std.testing.allocator.destroy(out);
    }

    fn draw(
        out: *TestPage,
        font: *Font,
        paras: []const Paragraph,
        start: book_model.Pos,
        layout: Layout,
    ) !void {
        const page = Page{
            .buf = &out.pixels,
            .width = test_page_size.width,
            .height = test_page_size.height,
            .stride = test_page_size.width,
        };
        assert(start.para < paras.len);
        out.hits.clear();
        out.next = try render_page(font, page, paras, start, &layout, &out.hits);
        assert(!out.next.is_before(start));
    }

    fn expect_same(a: *const TestPage, b: *const TestPage) !void {
        assert(a.hits.word_count <= hits_mod.hit_words_max);
        assert(b.hits.word_count <= hits_mod.hit_words_max);
        try std.testing.expectEqual(a.next, b.next);
        try std.testing.expectEqualSlices(u8, &a.pixels, &b.pixels);
        try std.testing.expectEqual(a.hits.word_count, b.hits.word_count);
        const count = a.hits.word_count;
        const Word = book_model.Word;
        try std.testing.expectEqualSlices(Word, a.hits.words[0..count], b.hits.words[0..count]);
    }
};

/// Long words, so that pages often end on a word broken across them.
const test_text =
    "Notwithstanding the extraordinary circumstances, the international " ++
    "representatives demonstrated unquestionable responsibility, understanding " ++
    "the incomprehensible characteristics of their constitutional arrangements. " ++
    "Nevertheless, communication between neighbourhoods remained uncharacteristically " ++
    "straightforward, and the administration acknowledged its disproportionate " ++
    "contributions to the establishment of interdisciplinary institutions.";

test "a stop at a page's own end leaves its last line justified and hyphenated as without" {
    var font = try test_font();
    var english = try hyphen.Hyphenator.init(std.testing.allocator, .english);
    defer english.deinit();
    const paras = [_]Paragraph{
        .{ .text = test_text ++ " " ++ test_text },
        .{ .text = test_text },
    };
    const plain = lines.test_layout_indented(&english);
    const free: *TestPage = try .create();
    defer free.destroy();
    const stopped: *TestPage = try .create();
    defer stopped.destroy();
    var start = book_model.Pos{};
    var ended_inside_word: u32 = 0;
    var mid_paragraph: u32 = 0;
    for (0..64) |_| {
        if (start.para >= paras.len) break;
        try free.draw(&font, &paras, start, plain);
        var with_stop = plain;
        with_stop.stop = free.next;
        try stopped.draw(&font, &paras, start, with_stop);
        try TestPage.expect_same(free, stopped);
        const next = free.next;
        if (next.para < paras.len and next.byte > 0) {
            mid_paragraph += 1;
            if (paras[next.para].text[next.byte - 1] != ' ') ended_inside_word += 1;
        }
        start = next;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(mid_paragraph > 0);
    try std.testing.expect(ended_inside_word > 0);
}

test "a stop inside a page ends it exactly there, the lines above as they were" {
    var font = try test_font();
    var english = try hyphen.Hyphenator.init(std.testing.allocator, .english);
    defer english.deinit();
    const paras = [_]Paragraph{.{ .text = test_text }};
    const plain = lines.test_layout_indented(&english);
    const free: *TestPage = try .create();
    defer free.destroy();
    const stopped: *TestPage = try .create();
    defer stopped.destroy();
    try free.draw(&font, &paras, .{}, plain);
    const count = free.hits.word_count;
    try std.testing.expect(count > 8);
    const middle = free.hits.words[count / 2];
    const word_start = middle.start;
    const inside_word = middle.start + 3;
    for ([_]u32{ word_start, inside_word }) |byte| {
        var with_stop = plain;
        with_stop.stop = .{ .para = 0, .byte = byte };
        try stopped.draw(&font, &paras, .{}, with_stop);
        try std.testing.expectEqual(book_model.Pos{ .para = 0, .byte = byte }, stopped.next);
        const words = stopped.hits.words[0..stopped.hits.word_count];
        try std.testing.expect(words.len > 0);
        for (words) |word| try std.testing.expect(word.end <= byte);
        for (words, free.hits.words[0..words.len]) |word, free_word| {
            if (word.y < middle.y) try std.testing.expectEqual(free_word, word);
        }
    }
}

test "a highlight's line spans the gap between its words, and none after its last" {
    var font = try test_font();
    const paras = [_]Paragraph{.{ .text = test_text }};
    const out: *TestPage = try .create();
    defer out.destroy();
    const first_word = "Notwithstanding".len;
    const both_words = "Notwithstanding the".len;
    for ([_]u32{ first_word, both_words }, [_]u8{ 0xff, 0x00 }) |mark_end, in_gap| {
        const marks = [_]book_model.Mark{.{ .para = 0, .start = 0, .end = mark_end }};
        var layout = test_layout;
        layout.marks = &marks;
        try out.draw(&font, &paras, .{}, layout);
        const first = out.hits.words[0];
        const second = out.hits.words[1];
        try std.testing.expectEqual(@as(u32, first_word), first.end);
        const gap_px: i32 = second.x - (first.x + first.w);
        try std.testing.expect(gap_px > 4);
        const y: u32 = @intCast(first.y + first.h - lines.test_underline.above_foot_px + 2);
        const x: u32 = @intCast(first.x + first.w + 2);
        try std.testing.expectEqual(in_gap, out.pixels[y * test_page_size.width + x]);
    }
}

test "two notes' marks run together in a word stand side by side, each opening its own" {
    var font = try test_font();
    const text = "A noted word12 here.";
    const marks_at: u32 = comptime std.mem.indexOf(u8, text, "12").?;
    const links = [_]Link{
        .{ .start = marks_at, .end = marks_at + 1, .target = 1 },
        .{ .start = marks_at + 1, .end = marks_at + 2, .target = 2 },
    };
    const paras = [_]Paragraph{
        .{ .text = text, .links = &links },
        .{ .text = "The first note.", .note = true, .note_start = true },
        .{ .text = "The second note.", .note = true, .note_start = true },
    };
    const out: *TestPage = try .create();
    defer out.destroy();
    const layout = test_layout;
    try out.draw(&font, &paras, .{}, layout);
    try std.testing.expectEqual(@as(u32, 2), out.hits.len);
    const first = out.hits.items[0];
    const second = out.hits.items[1];
    try std.testing.expectEqual(@as(u32, 1), first.target);
    try std.testing.expectEqual(@as(u32, 2), second.target);
    try std.testing.expect(second.x >= first.x + first.w);
    const y = first.y + @divTrunc(first.h, 2);
    const no_reach = 0;
    const first_x = first.x + @divTrunc(first.w, 2);
    const second_x = second.x + @divTrunc(second.w, 2);
    try std.testing.expectEqual(@as(u32, 1), out.hits.find(first_x, y, no_reach).?);
    try std.testing.expectEqual(@as(u32, 2), out.hits.find(second_x, y, no_reach).?);
}

/// Where the first word of each of `count` paragraphs on `page` starts: null for none.
fn first_word_lefts(comptime count: u32, page: *const TestPage) [count]?i32 {
    var lefts: [count]?i32 = @splat(null);
    for (page.hits.words[0..page.hits.word_count]) |word| {
        if (lefts[word.para] == null) lefts[word.para] = word.x;
    }
    return lefts;
}

/// Whether anything is drawn left of the first word of paragraph `para` on `page`.
fn inked_before(page: *const TestPage, para: u32) bool {
    const first = for (page.hits.words[0..page.hits.word_count]) |word| {
        if (word.para == para) break word;
    } else unreachable;
    const top: u32 = @intCast(first.y);
    for (top..top + @as(u32, @intCast(first.h))) |y| {
        const line = page.pixels[y * test_page_size.width ..][0..@intCast(first.x)];
        for (line) |pixel| if (pixel < 0x80) return true;
    }
    return false;
}

const test_bullet: list_marker.Marker = .{ .style = .bullet, .number = 1 };

test "a list's text is set in, its marker beside its first line, and hidden text nowhere" {
    var faces: TestFaces = try .init();
    const layout = faces.layout();
    const paras = [_]Paragraph{
        .{ .text = "Body." },
        .{ .text = "Item one.", .marker = test_bullet, .list_depth = 1 },
        .{ .text = "Hidden.", .hidden = true },
        .{ .text = "Its second paragraph.", .list_depth = 1 },
        .{ .text = "Inner.", .marker = test_bullet, .list_depth = 2 },
    };
    const out: *TestPage = try .create();
    defer out.destroy();
    try out.draw(&faces.regular, &paras, .{}, layout);
    try std.testing.expectEqual(@as(u32, paras.len), out.next.para);
    const lefts = first_word_lefts(paras.len, out);
    try std.testing.expectEqual(@as(?i32, layout.margin_x), lefts[0]);
    try std.testing.expect(lefts[1].? > layout.margin_x);
    try std.testing.expectEqual(@as(?i32, null), lefts[2]);
    try std.testing.expectEqual(lefts[1], lefts[3]);
    try std.testing.expect(lefts[4].? > lefts[1].?);
    try std.testing.expect(inked_before(out, 1));
    try std.testing.expect(!inked_before(out, 3));
}

test "a long marker moves its item's text over, never past two thirds of the line" {
    var faces: TestFaces = try .init();
    const layout = faces.layout();
    const long: list_marker.Marker = .{ .style = .decimal, .number = 1234567 };
    const longest: list_marker.Marker = .{ .style = .upper_roman, .number = 3888 };
    const paras = [_]Paragraph{
        .{ .text = "Item one.", .marker = test_bullet, .list_depth = 1 },
        .{ .text = "Far.", .marker = long, .list_depth = 1 },
        .{ .text = "Deepest.", .list_depth = 200 },
        .{ .text = "Longest.", .marker = longest, .list_depth = 1, .look = .{ .size = 4 } },
    };
    const out: *TestPage = try .create();
    defer out.destroy();
    try out.draw(&faces.regular, &paras, .{}, layout);
    try std.testing.expectEqual(@as(u32, paras.len), out.next.para);
    const lefts = first_word_lefts(paras.len, out);
    try std.testing.expect(lefts[1].? > lefts[0].?);
    const line_width = @as(i32, test_page_size.width) - 2 * layout.margin_x;
    const third = @divTrunc(line_width, lines.list_inset_parts);
    try std.testing.expect(lefts[2].? <= layout.margin_x + third);
    try std.testing.expect(lefts[3].? <= layout.margin_x + 2 * third + 1);
}

/// A chapter's last spacer, spilt onto the page the next chapter starts.
const test_spacer: Paragraph = .{ .text = "\u{a0}" };

/// Where the page after the one `paras` start ends, only measured.
fn measured_page(font: *Font, paras: []const Paragraph) !book_model.Pos {
    assert(paras.len > 0);
    assert(font.line_height > 0);
    var unread: [1]u8 = undefined;
    const geometry: Page = .{
        .buf = &unread,
        .width = test_page_size.width,
        .height = test_page_size.height,
        .stride = test_page_size.width,
    };
    return layout_page(font, null, geometry, paras, .{}, &test_layout, null);
}

/// As tall as a page's text once it's fitted to one.
const test_tall: book_model.Image = .{ .data = "", .width = 520, .height = 2000 };

test "a blank line carried onto a page keeps neither a picture nor a new page's title off it" {
    var font = try test_font();
    const picture: Paragraph = .{ .text = "", .image = test_tall, .page_start = true };
    const title: Paragraph = .{ .text = "Two", .page_start = true };
    const after_both: book_model.Pos = .{ .para = 2, .byte = 0 };
    for ([_]Paragraph{ picture, title }) |opener| {
        const ended = try measured_page(&font, &.{ test_spacer, opener });
        try std.testing.expectEqual(after_both, ended);
    }
}

test "a book's space is left between paragraphs, not atop a page, where its rule still is" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    const line = font.line_height;
    const two_lines = 20;
    const spaced: book_model.Look = .{ .space_before = two_lines };
    var ruled = spaced;
    ruled.rule_before = true;
    const cases = [_]struct { book_model.Look, i32, i32, bool }{
        .{ .{}, 0, line, false },
        .{ spaced, 0, 3 * line, false },
        .{ ruled, line, 3 * line, true },
    };
    for (cases) |case| {
        const paras = [_]Paragraph{
            .{ .text = "one", .look = case[0] },
            .{ .text = "two", .look = case[0] },
        };
        try out.draw(&font, &paras, .{}, test_layout);
        const words = out.hits.words[0..2];
        try std.testing.expectEqual(test_layout.margin_top + case[1], words[0].y);
        try std.testing.expectEqual(case[2], words[1].y - words[0].y);
        const middle: u32 = @intCast(words[1].y - line);
        const centre = middle * test_page_size.width + test_page_size.width / 2;
        try std.testing.expectEqual(case[3], out.pixels[centre] == 0);
    }
}

test "a picture that doesn't fit under text starts the next page, never splitting" {
    var font = try test_font();
    const picture: Paragraph = .{ .text = "", .image = test_tall };
    const ended = try measured_page(&font, &.{ .{ .text = "Text." }, picture });
    try std.testing.expectEqual(book_model.Pos{ .para = 1, .byte = 0 }, ended);
}

test "blank lines that open a page leave a picture all it needs, and no page without ink" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    var opening = test_spacer;
    opening.page_start = true;
    const far_below: book_model.Look = .{ .space_before = std.math.maxInt(u8) };
    const picture: Paragraph = .{ .text = "", .image = test_tall, .look = far_below };
    try out.draw(&font, &.{ opening, picture }, .{}, test_layout);
    const drawn = out.hits.pictures[0];
    try std.testing.expectEqual(test_layout.margin_top, drawn.y);
    const bottom: i32 = test_page_size.height - test_layout.margin_bottom;
    try std.testing.expectEqual(bottom, drawn.y + drawn.h);

    try out.draw(&font, &.{ opening, .{ .text = "Two", .look = far_below } }, .{}, test_layout);
    const text_top = out.hits.words[out.hits.word_count - 1].y;
    try std.testing.expectEqual(test_layout.margin_top + font.line_height, text_top);
}

test "a first line starts where its book says, never out of the text, the rest at its margin" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    const layout = lines.test_layout_indented(null);
    const inset: i32 = @intFromFloat(font.em());
    const reader_indent: i32 = @intFromFloat(layout.indent);
    const cases = [_]struct { ?i16, u16, i32, i32 }{
        .{ null, 0, reader_indent, 0 }, .{ 0, 0, 0, 0 },        .{ 10, 0, inset, 0 },
        .{ -10, 10, 0, inset },         .{ -30, 10, 0, inset },
    };
    for (cases) |case| {
        const look: book_model.Look = .{ .left = case[1], .first_line = case[0] };
        try out.draw(&font, &.{.{ .text = test_text, .look = look }}, .{}, layout);
        const words = out.hits.words[0..out.hits.word_count];
        const second = for (words) |*word| {
            if (word.y > words[0].y) break word;
        } else return error.TestUnexpectedResult;
        const edge: i32 = layout.margin_x;
        try std.testing.expect(@abs(words[0].x - edge - case[2]) <= 1);
        try std.testing.expect(@abs(second.x - edge - case[3]) <= 1);
    }
}

test "a picture after a rule is as tall as the page leaves it" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    const ruled: book_model.Look = .{ .rule_before = true };
    const picture: Paragraph = .{ .text = "", .image = test_tall, .look = ruled };
    try out.draw(&font, &.{picture}, .{}, test_layout);
    const drawn = out.hits.pictures[0];
    try std.testing.expectEqual(test_layout.margin_top + font.line_height, drawn.y);
    const bottom: i32 = test_page_size.height - test_layout.margin_bottom;
    try std.testing.expectEqual(bottom, drawn.y + drawn.h);
}

test "a blank line takes room on a page the book starts, and none carried onto another" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    var spacer_starting_page = test_spacer;
    spacer_starting_page.page_start = true;
    var tops: [2]i32 = undefined;
    for ([_]Paragraph{ test_spacer, spacer_starting_page }, &tops) |spacer, *top| {
        try out.draw(&font, &.{ spacer, .{ .text = "Two" } }, .{}, test_layout);
        top.* = out.hits.words[out.hits.word_count - 1].y;
    }
    try std.testing.expectEqual(test_layout.margin_top, tops[0]);
    try std.testing.expectEqual(test_layout.margin_top + font.line_height, tops[1]);
}

test "a block the book sets in keeps clear of both edges, however far in it asks" {
    var faces = try TestFaces.init();
    const layout = faces.layout();
    const part = "a letter set in from the text round it ";
    const text = part ++ part ++ part ++ part ++ part ++ part;
    const paras = [_]Paragraph{
        .{ .text = text, .look = .{ .alignment = .left } },
        .{ .text = text, .look = .{ .left = 10, .right = 20, .alignment = .left } },
        .{ .text = text, .look = .{ .left = 300, .right = 300, .alignment = .left } },
    };
    const out: *TestPage = try .create();
    defer out.destroy();
    const line_width = @as(i32, test_page_size.width) - 2 * layout.margin_x;

    const em = faces.regular.em();
    const most = @as(f32, @floatFromInt(line_width)) / lines.block_inset_parts;
    const lefts = [_]f32{ 0, em, most };
    const rights = [_]f32{ 0, 2 * em, most };
    for (lefts, rights, 0..) |left, right, para| {
        out.* = .{};
        try out.draw(&faces.regular, &paras, .{ .para = @intCast(para) }, layout);
        for (out.hits.words[0..out.hits.word_count]) |word| {
            if (word.para != para) break;
            const start = @as(f32, @floatFromInt(layout.margin_x)) + left;
            const end = @as(f32, @floatFromInt(layout.margin_x + line_width)) - right;
            try std.testing.expect(@as(f32, @floatFromInt(word.x)) >= @floor(start));
            try std.testing.expect(@as(f32, @floatFromInt(word.x + word.w)) <= end);
        }
    }
}

/// Characters that take no room on a line.
const test_unseen = [_][]const u8{ "\u{200b}", "\u{ad}", "\u{200d}", "\u{200e}", "\u{feff}" };

/// Random rows of words in cells, a paragraph of text before and after them.
const TestRows = struct {
    paras: std.ArrayList(Paragraph) = .empty,
    rows: std.ArrayList(Row) = .empty,
    needs: std.ArrayList(table_model.Need) = .empty,
    alloc: std.mem.Allocator,

    header_rows: u32 = 0,

    const columns_count = 3;

    fn add_text(t: *TestRows, text: []const u8) !void {
        assert(text.len > 0);
        try t.paras.append(t.alloc, .{ .text = text });
    }

    /// A row of up to `words_max` words a cell, all in one paragraph or the last in its own.
    fn add_row(t: *TestRows, random: std.Random, words_max: u32) !void {
        assert(words_max > 0);
        assert(t.paras.items.len > 0);
        const from: u32 = @intCast(t.paras.items.len);
        const wide = random.uintLessThan(u8, 4) == 0;
        const starts = if (wide) &[_]u8{ 0, 2 } else &[_]u8{ 0, 1, 2 };
        const cells = try t.alloc.alloc(table_model.Cell, starts.len);
        var text: std.ArrayList(u8) = .empty;
        for (starts, cells, 0..) |column, *cell, index| {
            const own = index + 1 == starts.len and random.boolean();
            if (own) {
                try t.add_text(try text.toOwnedSlice(t.alloc));
            }
            const para: u32 = @intCast(t.paras.items.len);
            const start: u32 = @intCast(text.items.len);
            const end_column = if (index + 1 < starts.len) starts[index + 1] else columns_count;
            cell.* = .{
                .from = .{ .para = para, .byte = start },
                .column = column,
                .span = end_column - column,
                .alignment = random.enumValue(book_model.Look.Alignment),
            };
            for (0..random.intRangeAtMost(u32, 1, words_max)) |_| {
                const length = random.intRangeAtMost(u32, 1, 9);
                const word_start: u32 = @intCast(text.items.len);
                const seen = random.uintLessThan(u8, 8) > 0;
                for (0..length) |_| {
                    const unseen = test_unseen[random.uintLessThan(u32, test_unseen.len)];
                    const letter = [_]u8{random.intRangeAtMost(u8, 'a', 'z')};
                    try text.appendSlice(t.alloc, if (seen) &letter else unseen);
                }
                const word_end: u32 = @intCast(text.items.len);
                const words = try t.alloc.alloc(table_model.Words, 1);
                words[0] = .{
                    .para = para,
                    .from = start,
                    .to = word_end,
                    .start = word_start,
                    .end = word_end,
                };
                const whole = try t.alloc.dupe(table_model.Words, words);
                whole[0].start = start;
                try t.needs.append(t.alloc, .{
                    .column = cell.column,
                    .span = cell.span,
                    .words = words,
                    .lines = whole,
                });
                try text.append(t.alloc, ' ');
            }
        }
        try t.add_text(try text.toOwnedSlice(t.alloc));
        const to: u32 = @intCast(t.paras.items.len);
        try t.rows.append(t.alloc, .{ .from = from, .to = to, .cells = cells });
    }

    fn table(t: *const TestRows) Table {
        assert(t.rows.items.len > 0);
        return .{
            .rows = t.rows.items,
            .columns = columns_count,
            .header_rows = t.header_rows,
            .needs = t.needs.items,
        };
    }
};

/// Counts in `drawn` the bytes of each paragraph that `page` has a word over, all of them
/// inside its margins.
fn count_drawn(page: *const TestPage, drawn: []const []u8) !void {
    assert(page.hits.word_count < hits_mod.hit_words_max);
    assert(page.hits.word_count > 0);
    for (page.hits.words[0..page.hits.word_count]) |word| {
        try std.testing.expect(word.x >= test_layout.margin_x);
        const right = word.x + @as(i32, @intCast(word.w));
        try std.testing.expect(right <= test_page_size.width - test_layout.margin_x + 1);
        for (drawn[word.para][word.start..word.end]) |*count| count.* += 1;
    }
}

test "a table's words are each drawn once over its pages, each the same drawn on its own" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    const again: *TestPage = try .create();
    defer again.destroy();
    var prng = std.Random.DefaultPrng.init(0x726f7773);
    const random = prng.random();
    for (0..60) |round| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var t: TestRows = .{ .alloc = arena.allocator() };
        try t.add_text(test_text);
        const words_max: u32 = if (round % 3 == 0) 60 else 8;
        for (0..random.intRangeAtMost(u32, 1, 12)) |_| try t.add_row(random, words_max);
        t.header_rows = @intFromBool(t.rows.items.len > 1);
        try t.add_text(test_text);
        const paras = t.paras.items;
        const tables = [_]Table{t.table()};
        tables[0].check(paras);
        var layout = test_layout;
        layout.tables = &tables;
        const drawn = try t.alloc.alloc([]u8, paras.len);
        for (drawn, paras) |*counts, para| {
            counts.* = try t.alloc.alloc(u8, para.text.len);
            @memset(counts.*, 0);
        }
        var at: Pos = .{};
        for (0..paras.len * test_text.len) |_| {
            if (at.para == paras.len) break;
            try out.draw(&font, paras, at, layout);
            try std.testing.expect(at.is_before(out.next));
            try count_drawn(out, drawn);
            var stopped = layout;
            stopped.stop = out.next;
            try again.draw(&font, paras, at, stopped);
            try out.expect_same(again);
            at = out.next;
        } else return error.NeverEnds;
        for (drawn, paras) |counts, para| for (counts, para.text) |count, byte| {
            const want: u8 = if (std.ascii.isAlphabetic(byte)) 1 else count;
            try std.testing.expectEqual(want, count);
        };
    }
}

/// Draws the pages of `paras` from `from` up to where `layout` stops, or the end, each to start
/// where `page_start` says one does, adding what they show to `drawn`.
fn draw_pages(
    font: *Font,
    out: *TestPage,
    paras: []const Paragraph,
    from: Pos,
    layout: *const Layout,
    drawn: []const []u8,
) !void {
    assert(paras.len == drawn.len);
    const end = layout.stop orelse Pos{ .para = @intCast(paras.len) };
    assert(!end.is_before(from));
    const geometry: Page = .{
        .buf = &out.pixels,
        .width = test_page_size.width,
        .height = test_page_size.height,
        .stride = test_page_size.width,
    };
    var unstopped = layout.*;
    unstopped.stop = null;
    var at = from;
    for (0..paras.len * test_text.len) |_| {
        if (!at.is_before(end)) break;
        try std.testing.expectEqual(at, try page_start(font, geometry, paras, at, &unstopped));
        try out.draw(font, paras, at, layout.*);
        try count_drawn(out, drawn);
        at = out.next;
    } else return error.NeverEnds;
    try std.testing.expectEqual(end, at);
}

test "pages before a place in a table and from it on show all there is once, its header kept" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    var prng = std.Random.DefaultPrng.init(0x68656164);
    const random = prng.random();
    var moved_to_header: [2]u32 = @splat(0);
    for (0..60) |round| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var t: TestRows = .{ .alloc = arena.allocator() };
        for (0..random.intRangeAtMost(u32, 1, 30)) |_| try t.add_text("Above.");
        t.header_rows = random.intRangeAtMost(u32, 1, 4);
        const words_max: u32 = if (round % 3 == 0) 60 else 6;
        for (0..t.header_rows + 2) |_| try t.add_row(random, words_max);
        try t.add_text(test_text);
        const paras = t.paras.items;
        var layout = test_layout;
        layout.tables = &.{t.table()};
        const geometry: Page = .{
            .buf = &out.pixels,
            .width = test_page_size.width,
            .height = test_page_size.height,
            .stride = test_page_size.width,
        };
        for (t.rows.items) |*row| {
            const place = row.cells[row.cells.len - 1].from;
            const start = try page_start(&font, geometry, paras, place, &layout);
            const drawn = try t.alloc.alloc([]u8, paras.len);
            for (drawn, paras) |*counts, para| {
                counts.* = try t.alloc.alloc(u8, para.text.len);
                @memset(counts.*, 0);
            }
            var before = layout;
            before.stop = start;
            try draw_pages(&font, out, paras, .{}, &before, drawn);
            try draw_pages(&font, out, paras, start, &layout, drawn);
            for (drawn, paras) |counts, para| for (counts, para.text) |count, byte| {
                const want: u8 = if (std.ascii.isAlphabetic(byte)) 1 else count;
                try std.testing.expectEqual(want, count);
            };
            if (row != &t.rows.items[t.header_rows]) continue;
            moved_to_header[@intFromBool(start.is_before(row.start()))] += 1;
        }
    }
    for (moved_to_header) |rounds| try std.testing.expect(rounds > 0);
}

/// Two columns of a name and what it is, each row a paragraph.
const test_table = struct {
    const paras = [_]Paragraph{
        .{ .text = "Above." },
        .{ .text = "Name What" },
        .{ .text = "ant small and busy" },
        .{ .text = "Below." },
    };
    const header = cells_at(1, 5);
    const body = cells_at(2, 4);
    const rows_made = [_]Row{
        .{ .from = 1, .to = 2, .cells = &header },
        .{ .from = 2, .to = 3, .cells = &body },
    };

    fn cells_at(para: u32, second: u32) [2]table_model.Cell {
        const first: Pos = .{ .para = para };
        const next: Pos = .{ .para = para, .byte = second };
        return .{
            .{ .from = first, .column = 0, .span = 1, .alignment = .auto },
            .{ .from = next, .column = 1, .span = 1, .alignment = .justify },
        };
    }

    fn with_needs(needs: []const table_model.Need) Table {
        assert(needs.len > 0);
        return .{ .rows = &rows_made, .columns = 2, .header_rows = 1, .needs = needs };
    }
};

const test_needs = [_]table_model.Need{
    .{
        .column = 0,
        .span = 1,
        .words = &.{.{ .para = 1, .from = 0, .to = 5, .start = 0, .end = 4 }},
        .lines = &.{},
    },
    .{
        .column = 1,
        .span = 1,
        .words = &.{.{ .para = 2, .from = 4, .to = 18, .start = 4, .end = 9 }},
        .lines = &.{.{ .para = 2, .from = 4, .to = 18, .start = 4, .end = 18 }},
    },
};

test "a row's cells start at one height, each column at one place, a line under the header" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    var layout = test_layout;
    layout.tables = &.{test_table.with_needs(&test_needs)};
    try out.draw(&font, &test_table.paras, .{}, layout);
    try std.testing.expectEqual(@as(u32, test_table.paras.len), out.next.para);
    const words = out.hits.words[1..out.hits.word_count];
    const name, const what, const ant, const small = words[0..4].*;
    try std.testing.expectEqual(name.y, what.y);
    try std.testing.expectEqual(ant.y, small.y);
    try std.testing.expectEqual(name.x, ant.x);
    try std.testing.expectEqual(what.x, small.x);
    try std.testing.expect(what.x > name.x + @as(i32, @intCast(name.w)));
    const between: u32 = @intCast(@divTrunc(name.x + @as(i32, @intCast(name.w)) + what.x, 2));
    var rules: u32 = 0;
    for (0..@intCast(ant.y)) |y| {
        const is_ink = out.pixels[y * test_page_size.width + between] == 0;
        const above_is = out.pixels[(y -| 1) * test_page_size.width + between] == 0;
        if (is_ink and !above_is) rules += 1;
    }
    try std.testing.expectEqual(@as(u32, 1), rules);
}

test "a place in a row opens the row whole under its header, a page from it what's after" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    var layout = test_layout;
    layout.tables = &.{test_table.with_needs(&test_needs)};
    const geometry: Page = .{
        .buf = &out.pixels,
        .width = test_page_size.width,
        .height = test_page_size.height,
        .stride = test_page_size.width,
    };
    const inside: Pos = .{ .para = 2, .byte = 10 };
    const start = try page_start(&font, geometry, &test_table.paras, inside, &layout);
    try std.testing.expectEqual(Pos{ .para = 1 }, start);
    const in_text: Pos = .{ .para = 3, .byte = 2 };
    const same = try page_start(&font, geometry, &test_table.paras, in_text, &layout);
    try std.testing.expectEqual(in_text, same);
    try out.draw(&font, &test_table.paras, inside, layout);
    try std.testing.expectEqual(@as(u32, 10), out.hits.words[0].start);
}

test "a table with a word too long for its columns is set as its paragraphs are" {
    var font = try test_font();
    const plain: *TestPage = try .create();
    defer plain.destroy();
    const out: *TestPage = try .create();
    defer out.destroy();
    var paras = test_table.paras;
    paras[3].text = "incomprehensibleuncharacteristicallyinterdisciplinary";
    const length: u32 = @intCast(paras[3].text.len);
    var needs = test_needs;
    needs[0].words = &.{.{ .para = 3, .from = 0, .to = length, .start = 0, .end = length }};
    var layout = test_layout;
    try plain.draw(&font, &paras, .{}, layout);
    layout.tables = &.{test_table.with_needs(&needs)};
    try out.draw(&font, &paras, .{}, layout);
    try plain.expect_same(out);
}

test "a table none of whose text takes room is set as its paragraphs are" {
    var font = try test_font();
    const plain: *TestPage = try .create();
    defer plain.destroy();
    const out: *TestPage = try .create();
    defer out.destroy();
    for (test_unseen) |unseen| {
        const length: u32 = @intCast(unseen.len);
        var paras = test_table.paras;
        paras[1].text = unseen;
        paras[2].text = unseen;
        const words = [_]table_model.Words{
            .{ .para = 1, .from = 0, .to = length, .start = 0, .end = length },
            .{ .para = 2, .from = 0, .to = length, .start = 0, .end = length },
        };
        const needs = [_]table_model.Need{
            .{ .column = 0, .span = 1, .words = words[0..1], .lines = words[0..1] },
            .{ .column = 1, .span = 1, .words = words[1..], .lines = words[1..] },
        };
        var layout = test_layout;
        out.* = .{};
        plain.* = .{};
        try plain.draw(&font, &paras, .{}, layout);
        layout.tables = &.{test_table.with_needs(&needs)};
        try out.draw(&font, &paras, .{}, layout);
        try plain.expect_same(out);
    }
}

test "a table's header is never left alone at the foot of a page" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    const lines_most = test_page_size.height / @as(u32, @intCast(font.line_height));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var carried: u32 = 0;
    for (1..lines_most) |above| {
        const shift: u32 = @intCast(above);
        const paras = try alloc.alloc(Paragraph, shift + 3);
        @memset(paras, .{ .text = "Above." });
        paras[shift..][0..3].* = test_table.paras[1..4].*;
        var needs = test_needs;
        for (&needs) |*need| {
            const words = try alloc.dupe(table_model.Words, need.words);
            for (words) |*range| range.para += shift - 1;
            need.words = words;
            need.lines = words;
        }
        const header = test_table.cells_at(shift, 5);
        const body = test_table.cells_at(shift + 1, 4);
        const table_rows_made = [_]Row{
            .{ .from = shift, .to = shift + 1, .cells = &header },
            .{ .from = shift + 1, .to = shift + 2, .cells = &body },
        };
        var layout = test_layout;
        layout.tables = &.{.{
            .rows = &table_rows_made,
            .columns = 2,
            .header_rows = 1,
            .needs = &needs,
        }};
        out.* = .{};
        try out.draw(&font, paras, .{}, layout);
        try std.testing.expect(out.next.para != shift + 1);
        if (out.next.para == shift) carried += 1;
    }
    try std.testing.expect(carried > 1);
}

test "a line over a cell's paragraph is drawn in its column, over its first one's too" {
    var font = try test_font();
    const out: *TestPage = try .create();
    defer out.destroy();
    const ruled: book_model.Look = .{ .rule_before = true };
    const paras = [_]Paragraph{
        .{ .text = "a" }, .{ .text = "b", .look = ruled }, .{ .text = "c", .look = ruled },
    };
    const cells = [_]table_model.Cell{
        .{ .from = .{}, .column = 0, .span = 1, .alignment = .left },
        .{ .from = .{ .para = 2 }, .column = 1, .span = 1, .alignment = .left },
    };
    const words = [_]table_model.Words{
        .{ .para = 0, .from = 0, .to = 1, .start = 0, .end = 1 },
        .{ .para = 2, .from = 0, .to = 1, .start = 0, .end = 1 },
    };
    const needs = [_]table_model.Need{
        .{ .column = 0, .span = 1, .words = words[0..1], .lines = words[0..1] },
        .{ .column = 1, .span = 1, .words = words[1..], .lines = words[1..] },
    };
    var layout = test_layout;
    layout.tables = &.{.{
        .rows = &.{.{ .from = 0, .to = 3, .cells = &cells }},
        .columns = 2,
        .header_rows = 0,
        .needs = &needs,
    }};
    try out.draw(&font, &paras, .{}, layout);
    const a, const b, const c = out.hits.words[0..3].*;
    try std.testing.expectEqual(a.y + font.line_height, c.y);
    for ([_]book_model.Word{ b, c }) |under| {
        const top: u32 = @intCast(under.y - font.line_height);
        const middle: u32 = @intCast(under.x + @divTrunc(@as(i32, @intCast(under.w)), 2));
        var inked: u32 = 0;
        for (top..@intCast(under.y)) |y| {
            inked += @intFromBool(out.pixels[y * test_page_size.width + middle] == 0);
        }
        try std.testing.expectEqual(layout.underline.thick_px, inked);
    }
}
