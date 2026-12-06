//! An open PDF's pages drawn for the reader: the document kept while the book is open,
//! and each page drawn by the page renderer (src/render/) above the footer, inside the
//! reading margins under the clock, turned as the page asks. Pages are cropped by the
//! book's box (render/crop.zig), found from its text's ink as it opens (or from a few
//! pages drawn small, for a book without text), each page measured once, and drawing
//! is held to the page's own crop box, less a running head left off, and the paper
//! round what's shown. What a page takes to draw
//! lives in the pages budget, which a book laid out by its file never lays out with,
//! emptied before each page. Where a page goes on the screen is pdf_place.zig's, which
//! the PDF benchmark and the conformance tool place pages by too.
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../../app.zig");
const pdf_document = @import("../../pdf/document.zig");
const pdf_text = @import("../../pdf/text.zig");
const book_model = @import("../../model/book.zig");
const layout_text = @import("../../layout/text.zig");
const render = @import("../../render/page.zig");
const crop = @import("../../render/crop.zig");
const page_ink = @import("../../model/page_ink.zig");
const memory = @import("../../base/memory.zig");
const truetype = @import("../../gfx/truetype.zig");
const Page = @import("../../gfx/page.zig").Page;
const place = @import("pdf_place.zig");
const style = @import("../../ui/style.zig");
const Matrix = render.Matrix;
const Held = place.Held;
const Area = place.Area;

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
        const book = try place.book_from_text(work, ink);
        return .{ .doc = doc, .fonts = fonts, .book = book, .measured = pages, .raster = r };
    }

    /// Draws page `index` into `page`, in `area`, its top rows (pdf_place.zig): its
    /// words found by where they're drawn into `hits`, those `marks` highlight
    /// underlined as `underline` says, as on a book's own pages.
    pub fn draw(
        v: *View,
        a: *app.App,
        index: u32,
        page: Page,
        area: Area,
        hits: *layout_text.Hits,
        marks: []const book_model.Mark,
        underline: layout_text.Underline,
    ) !void {
        assert(index < v.doc.pages.len);
        assert(area.height <= page.height);
        assert(area.width == page.width);
        assert(v.measured.len == v.doc.pages.len);
        const budget = &a.regions.pages_budget;
        budget.reset(.keep);
        v.doc.work = budget.allocator();
        defer v.doc.work = v.doc.alloc; // Never left pointing at memory emptied next time
        const p = v.doc.pages[index];
        const how = shown_as(v, budget, index, area);
        const shown = how.margins.cropped(p);
        const device = place.placed(shown, area);
        const held = place.clip(device, how.drawn.cropped(p), shown, area);
        // Paper all round, the footer's band too, as on any book's page: what's held
        // the renderer puts on white itself, so each pixel is whitened once
        place.fill_around(page, held);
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
    const target = place.target_of(page, h, device);
    var collector: pdf_text.Collector = .{ .alloc = work };
    const r = &v.raster;
    const fonts = &v.fonts;
    render.draw(&v.doc, work, index, target.page, target.device, fonts, r, &collector) catch |err| {
        // A page that can't be drawn whole shows as far as it got: the rest of the
        // book still opens
        const said = "pdf: page {d} not drawn whole: {s}\n";
        std.debug.print(said, .{ index + 1, @errorName(err) });
        return null;
    };
    return collector.list.items;
}

/// How page `index` is shown within `area`: the book's box, slid or grown for this
/// page's ink (crop.shown). Measured in `budget`.
fn shown_as(v: *View, budget: *memory.Budget, index: u32, area: Area) crop.Shown {
    assert(index < v.doc.pages.len);
    assert(v.measured.len == v.doc.pages.len);
    const book = v.book orelse measure_book(v, budget, area);
    v.book = book;
    const page = measure_page(v, budget, index, area);
    return crop.shown(book, index, page, v.doc.pages[index], place.crop_area(area));
}

/// Page `index` as measured, once: drawn small in `budget`, emptied after.
fn measure_page(v: *View, budget: *memory.Budget, index: u32, area: Area) crop.Measured {
    assert(index < v.measured.len);
    if (v.measured[index]) |m| return m;
    budget.reset(.keep);
    const work = budget.allocator();
    const r = &v.raster;
    const small = area.measured();
    const m = crop.measure(&v.doc, work, index, small.width, small.height, &v.fonts, r);
    budget.reset(.keep);
    v.measured[index] = m;
    assert(v.measured[index] != null);
    return m;
}

/// The book's box from a few pages drawn, each side's in turn, each measured once:
/// none cropped when no page measured has ink.
fn measure_book(v: *View, budget: *memory.Budget, area: Area) crop.Book {
    assert(v.doc.pages.len > 0);
    const pages: u32 = @intCast(v.doc.pages.len);
    const count = @min(pages, crop.samples_max);
    for (0..count) |k| {
        _ = measure_page(v, budget, crop.sample_page(@intCast(k), count, pages), area);
    }
    return place.book_from_samples(budget, v.measured);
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
    const b = place.on_device(device, .{ .x0 = w.x0, .y0 = w.y0, .x1 = w.x1, .y1 = w.y1 });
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
