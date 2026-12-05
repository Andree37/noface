//! An open PDF's pages drawn for the reader: the document kept while the book is open,
//! and each page drawn by the page renderer (src/render/) above the footer, inside the
//! reading margins under the clock, turned as the page asks. Pages are cropped by the
//! book's box (render/crop.zig), found from its text's ink as it opens (or from a few
//! pages drawn small, for a book without text), each page measured once, and drawing
//! is held to the page's own crop box, less a running head left off, and the paper
//! round what's shown. What a page takes to draw
//! lives in the pages budget, which a book laid out by its file never lays out with,
//! emptied before each page.
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../../app.zig");
const pdf_document = @import("../../pdf/document.zig");
const pdf_text = @import("../../pdf/text.zig");
const book_model = @import("../../model/book.zig");
const layout_text = @import("../../layout/text.zig");
const render = @import("../../render/page.zig");
const fit = @import("../../render/fit.zig");
const crop = @import("../../render/crop.zig");
const page_ink = @import("../../model/page_ink.zig");
const memory = @import("../../base/memory.zig");
const settings_model = @import("../../model/settings.zig");
const truetype = @import("../../gfx/truetype.zig");
const Page = @import("../../gfx/page.zig").Page;
const style = @import("../../ui/style.zig");
const Matrix = render.Matrix;

pub const View = struct {
    doc: pdf_document.Document,
    /// The fonts every page is measured and drawn in, kept from page to page in the
    /// book's memory, apart from the pages budget, and let go of with the book. Fonts
    /// noface can't draw yet are drawn in the reader's own book font.
    fonts: render.Fonts,
    /// The book's box, cropped to on every page: found from its text's ink as it opens,
    /// or, when it has too little text, measured as its first page is drawn.
    book: ?crop.Book,
    /// Each page as measured, once: null until it is.
    measured: []?crop.Measured,
    /// The raster every page's shapes are filled in, measured or drawn: made once, as
    /// wide as the screen, the most a page is drawn on, a band of its rows at a time,
    /// and kept while the book is open, as it's left empty after each shape.
    raster: render.Raster,

    /// The PDF `doc`, opened in the book's memory `alloc`, kept for drawing its pages
    /// there, its box found from `ink`, its pages' ink as their text lays it out (the
    /// parse's), in `work`. Its pages as `saved` has them measured
    /// (reader/fixed_store.zig), copied, are never measured again; none saved is none
    /// measured.
    pub fn open(
        alloc: std.mem.Allocator,
        doc: pdf_document.Document,
        stand_in: ?truetype.Info,
        ink: []const ?page_ink.Shape,
        saved: []const ?crop.Measured,
        work: *memory.Budget,
    ) pdf_document.Error!View {
        assert(doc.data.len > 0);
        assert(doc.work.ptr == doc.alloc.ptr); // Between pages: no page's memory held
        assert(doc.pages.len > 0);
        assert(ink.len == 0 or ink.len == doc.pages.len); // Read from the same file
        assert(saved.len == 0 or saved.len == doc.pages.len); // Saved for the same file
        const pages = try alloc.alloc(?crop.Measured, doc.pages.len);
        if (saved.len > 0) @memcpy(pages, saved) else @memset(pages, null);
        const r = try render.Raster.init(alloc, style.screen_width, render.raster_rows);
        const fonts = try render.Fonts.init(alloc, stand_in);
        const book = try book_from_text(work, ink);
        return .{ .doc = doc, .fonts = fonts, .book = book, .measured = pages, .raster = r };
    }

    /// Draws page `index` into `page`, in its top `area_height` rows: its words found by
    /// where they're drawn into `hits`, those `marks` highlight underlined as
    /// `underline` says, as on a book's own pages.
    pub fn draw(
        v: *View,
        a: *app.App,
        index: u32,
        page: Page,
        area_height: u32,
        hits: *layout_text.Hits,
        marks: []const book_model.Mark,
        underline: layout_text.Underline,
    ) !void {
        assert(index < v.doc.pages.len);
        assert(area_height <= page.height);
        assert(v.measured.len == v.doc.pages.len);
        const budget = &a.regions.pages_budget;
        budget.reset(.keep);
        v.doc.work = budget.allocator();
        defer v.doc.work = v.doc.alloc; // Never left pointing at memory emptied next time
        const p = v.doc.pages[index];
        const how = shown_as(v, budget, index, page.width, area_height);
        const shown = how.margins.cropped(p);
        const device = placed(shown, page.width, area_height);
        const held = clip(device, how.drawn.cropped(p), shown, page.width, area_height);
        // Paper all round, the footer's band too, as on any book's page: what's held
        // the renderer puts on white itself, so each pixel is whitened once
        fill_around(page, held);
        const work = budget.allocator();
        const drawn = draw_held(v, work, index, page, held, device);
        hits.clear();
        const placing: Placing = .{ .device = device, .held = held, .drawn = drawn };
        place_words(v, work, index, placing, page, hits, marks, underline) catch |err| {
            // Drawn all the same: only its words can't be held or highlighted
            const said = "pdf: page {d} words not found: {s}\n";
            std.debug.print(said, .{ index + 1, @errorName(err) });
        };
    }
};

/// The pixels a page may draw on: a rectangle of the screen, from its first to one past
/// its last column and row.
const Held = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// Paper on `page` outside `held`, all of it when nothing is held: inside it, the
/// page renderer draws on white of its own (render.draw).
fn fill_around(page: Page, held: ?Held) void {
    const h = held orelse return page.fill_rect(0, 0, page.width, page.height, style.white);
    assert(h.x1 <= page.width);
    assert(h.y1 <= page.height);
    const rows = h.y1 - h.y0;
    page.fill_rect(0, 0, page.width, h.y0, style.white); // Above
    page.fill_rect(0, h.y1, page.width, page.height - h.y1, style.white); // Below
    page.fill_rect(0, h.y0, h.x0, rows, style.white); // Left
    page.fill_rect(h.x1, h.y0, page.width - h.x1, rows, style.white); // Right
}

/// Page `index` drawn by `device` within `held` alone: what lies outside isn't drawn.
/// Its characters, collected in `work` as it's drawn, as `pdf_text.chars` reads them:
/// null when it isn't drawn whole, as some may be missing.
fn draw_held(
    v: *View,
    work: std.mem.Allocator,
    index: u32,
    page: Page,
    held: ?Held,
    device: Matrix,
) ?[]const pdf_text.Char {
    assert(index < v.doc.pages.len);
    const h = held orelse return null; // Nothing of it on the screen
    assert(h.x0 < h.x1);
    assert(h.y0 < h.y1);
    const target: Page = .{
        .buf = page.buf[h.y0 * page.stride + h.x0 ..],
        .width = h.x1 - h.x0,
        .height = h.y1 - h.y0,
        .stride = page.stride,
    };
    const corner_x: f32 = @floatFromInt(h.x0);
    const corner_y: f32 = @floatFromInt(h.y0);
    const from_corner: Matrix = .{ .e = -corner_x, .f = -corner_y };
    const device_held = device.then(from_corner);
    var collector: pdf_text.Collector = .{ .alloc = work };
    const r = &v.raster;
    render.draw(&v.doc, work, index, target, device_held, &v.fonts, r, &collector) catch |err| {
        // A page that can't be drawn whole shows as far as it got: the rest of the
        // book still opens
        const said = "pdf: page {d} not drawn whole: {s}\n";
        std.debug.print(said, .{ index + 1, @errorName(err) });
        return null;
    };
    return collector.list.items;
}

/// Where page `p` (its crop box less a band left off), shown cropped as `shown`, may
/// draw: inside its own crop box, as the PDF asks, and inside the paper kept round
/// what's shown, held to the `width` by `height` area above the footer; null when that
/// leaves nothing.
fn clip(
    device: Matrix,
    p: pdf_document.Page,
    shown: pdf_document.Page,
    width: u32,
    height: u32,
) ?Held {
    assert(width > 0);
    assert(height > 0);
    const side: f32 = @floatFromInt(paper_side());
    const own = on_device(device, p.crop);
    const kept = on_device(device, shown.crop);
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const x0 = @max(@max(own[0], kept[0] - side), 0);
    const y0 = @max(@max(own[1], kept[1] - side), 0);
    const x1 = @min(@min(own[2], kept[2] + side), w);
    const y1 = @min(@min(own[3], kept[3] + side), h);
    // A NaN, or nothing left: nothing drawn
    if (!(x0 < x1 and y0 < y1)) return null;
    const held: Held = .{
        .x0 = @intFromFloat(@floor(x0)),
        .y0 = @intFromFloat(@floor(y0)),
        .x1 = @intFromFloat(@ceil(x1)),
        .y1 = @intFromFloat(@ceil(y1)),
    };
    if (held.x0 >= held.x1 or held.y0 >= held.y1) return null;
    assert(held.x1 <= width);
    assert(held.y1 <= height);
    return held;
}

/// The pixels box `b` covers through `device`: its corners' least and most x and y.
// Assertions: arithmetic on the file's own numbers, which may be anything finite.
fn on_device(device: Matrix, b: pdf_document.Box) [4]f32 {
    const corners = [4][2]f32{
        device.apply(b.x0, b.y0), device.apply(b.x1, b.y0),
        device.apply(b.x0, b.y1), device.apply(b.x1, b.y1),
    };
    var low = corners[0];
    var high = corners[0];
    for (corners[1..]) |c| {
        low = .{ @min(low[0], c[0]), @min(low[1], c[1]) };
        high = .{ @max(high[0], c[0]), @max(high[1], c[1]) };
    }
    return .{ low[0], low[1], high[0], high[1] };
}

/// How page `index` is shown within `width` by `height`: the book's box, slid or
/// grown for this page's ink (crop.shown). Measured in `budget`.
fn shown_as(
    v: *View,
    budget: *memory.Budget,
    index: u32,
    width: u32,
    height: u32,
) crop.Shown {
    assert(index < v.doc.pages.len);
    assert(v.measured.len == v.doc.pages.len);
    const book = v.book orelse measure_book(v, budget, width, height);
    v.book = book;
    const page = measure_page(v, budget, index, width, height);
    return crop.shown(book, index, page, v.doc.pages[index], area(width, height));
}

/// Page `index` as measured, once: drawn small in `budget`, emptied after.
fn measure_page(
    v: *View,
    budget: *memory.Budget,
    index: u32,
    width: u32,
    height: u32,
) crop.Measured {
    assert(index < v.measured.len);
    if (v.measured[index]) |m| return m;
    budget.reset(.keep);
    const work = budget.allocator();
    const r = &v.raster;
    const m = crop.measure(&v.doc, work, index, small(width), small(height), &v.fonts, r);
    budget.reset(.keep);
    v.measured[index] = m;
    assert(v.measured[index] != null);
    return m;
}

/// The book's box from `ink`, its pages' ink as their text lays it out, worked out in
/// `work` and emptied after: null when too few of its pages have text to tell (a scan,
/// a book of pictures), which are drawn to find it instead.
fn book_from_text(work: *memory.Budget, ink: []const ?page_ink.Shape) !?crop.Book {
    assert(work.region.?.kind == .bump);
    var with_text: u32 = 0;
    for (ink) |s| with_text += @intFromBool(s != null);
    assert(with_text <= ink.len);
    // Most of its pages have text: their column is the book's
    if (with_text == 0 or with_text * 2 < ink.len) return null;
    work.reset(.keep);
    defer work.reset(.keep);
    return try crop.book_of(work.allocator(), ink);
}

/// The book's box from a few pages drawn, each side's in turn, each measured once:
/// none cropped when no page measured has ink.
fn measure_book(v: *View, budget: *memory.Budget, width: u32, height: u32) crop.Book {
    assert(v.doc.pages.len > 0);
    const pages: u32 = @intCast(v.doc.pages.len);
    const count = @min(pages, crop.samples_max);
    for (0..count) |k| {
        _ = measure_page(v, budget, crop.sample_page(@intCast(k), count, pages), width, height);
    }
    budget.reset(.keep);
    defer budget.reset(.keep);
    const work = budget.allocator();
    // The pages drawn, by index: those not drawn left out
    const shapes = work.alloc(?page_ink.Shape, pages) catch return .{};
    @memset(shapes, null);
    for (0..count) |k| {
        const index = crop.sample_page(@intCast(k), count, pages);
        switch (v.measured[index].?) {
            .ink => |s| shapes[index] = s,
            .blank, .failed => {},
        }
    }
    return crop.book_of(work, shapes) catch .{}; // Nothing cropped, as with no ink
}

/// The area a page is fitted in within `width` by `height` (`placed`), and the paper
/// kept round it, as crop.shown takes them.
fn area(width: u32, height: u32) crop.Area {
    const side = paper_side();
    const top: u32 = style.reading.top;
    assert(width > 2 * side);
    assert(height > top + side);
    return .{
        .width = @floatFromInt(width - 2 * side),
        .height = @floatFromInt(height - top - side),
        .side = @floatFromInt(side),
    };
}

/// A size as a page is measured at: shrunk, and a pixel at least.
fn small(px: u32) u32 {
    assert(px > 0);
    return @max(1, px / crop.measure_shrink);
}

/// The paper kept at a page's sides and foot: the narrowest of a book's margins.
fn paper_side() u32 {
    const side: u32 = @intCast(settings_model.margins[0]);
    assert(side > 0);
    return side;
}

/// The matrix drawing `shown` (its crop box cut to the margins kept) fitted within
/// `width` by `height`, paper kept round it as round a book's text: the narrowest of
/// a book's margins at its sides and foot, and room for the clock over it.
fn placed(shown: pdf_document.Page, width: u32, height: u32) Matrix {
    const side = paper_side();
    const top: u32 = style.reading.top;
    assert(width > 2 * side);
    assert(height > top + side);
    const inside = fit.into(shown, width - 2 * side, height - top - side);
    const moved: Matrix = .{ .e = @floatFromInt(side), .f = @floatFromInt(top) };
    return inside.then(moved);
}

/// How a page was drawn, for its words: by `device` within `held`, its characters
/// collected as it was (`draw_held`), null when it wasn't drawn whole.
const Placing = struct {
    device: Matrix,
    held: ?Held,
    drawn: ?[]const pdf_text.Char,
};

/// Page `index`'s words put into `hits` where `how` drew them, those inside what's
/// held alone (what's drawn), and those `marks` highlight underlined across their
/// foot. Its characters as collected while it was drawn, else read again: either way
/// as `pdf_text.chars` gives them, which a highlight's places count in.
fn place_words(
    v: *View,
    work: std.mem.Allocator,
    index: u32,
    how: Placing,
    page: Page,
    hits: *layout_text.Hits,
    marks: []const book_model.Mark,
    underline: layout_text.Underline,
) !void {
    assert(hits.word_count == 0);
    assert(how.drawn == null or how.held != null); // Collected only as it was drawn
    const h = how.held orelse return; // Nothing drawn: no words to hold
    const chars = how.drawn orelse try pdf_text.chars(&v.doc, v.doc.pages[index]);
    const device = how.device;
    const found = try work.alloc(pdf_text.Word, hits.words.len);
    const count = pdf_text.words(chars, found);
    for (found[0..count]) |w| {
        const box = on_screen(device, w, h) orelse continue;
        const word: book_model.Word = .{
            .x = box.x,
            .y = box.y,
            .w = box.w,
            .h = box.h,
            .para = index,
            .start = w.start,
            .end = w.end,
        };
        if (marked(marks, word)) draw_underline(page, box, underline);
        hits.add_word(word);
    }
    assert(hits.word_count <= count);
}

const Box = struct { x: i32, y: i32, w: i32, h: i32 };

/// The pixels word `w` covers, `device` taking it there, within `held`: null when none
/// of it is drawn there.
fn on_screen(device: Matrix, w: pdf_text.Word, held: Held) ?Box {
    assert(held.x0 < held.x1);
    assert(held.y0 < held.y1);
    const b = on_device(device, .{ .x0 = w.x0, .y0 = w.y0, .x1 = w.x1, .y1 = w.y1 });
    const x0 = @max(b[0], @as(f32, @floatFromInt(held.x0)));
    const y0 = @max(b[1], @as(f32, @floatFromInt(held.y0)));
    const x1 = @min(b[2], @as(f32, @floatFromInt(held.x1)));
    const y1 = @min(b[3], @as(f32, @floatFromInt(held.y1)));
    // A NaN or a word outside what's drawn: not found by a tap
    if (!(x0 < x1 and y0 < y1)) return null;
    const box: Box = .{
        .x = @intFromFloat(x0),
        .y = @intFromFloat(y0),
        .w = @as(i32, @intFromFloat(x1)) - @as(i32, @intFromFloat(x0)),
        .h = @as(i32, @intFromFloat(y1)) - @as(i32, @intFromFloat(y0)),
    };
    if (box.w <= 0 or box.h <= 0) return null;
    return box;
}

fn marked(marks: []const book_model.Mark, w: book_model.Word) bool {
    assert(w.start < w.end);
    for (marks) |m| {
        if (m.para == w.para and w.start < m.end and w.end > m.start) return true;
    }
    return false;
}

/// A highlight's line under a word, inside its box's foot so it stays on the page.
fn draw_underline(page: Page, box: Box, underline: layout_text.Underline) void {
    assert(box.w > 0);
    assert(box.h > 0);
    const thick: i32 = @intCast(underline.thick_px);
    const top = @max(box.y, box.y + box.h - thick);
    const rows: u32 = @intCast(box.y + box.h - top);
    page.fill_rect(@intCast(box.x), @intCast(top), @intCast(box.w), rows, style.black);
}
