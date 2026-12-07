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
    /// (reader/fixed_store.zig), copied, are never measured again; none saved (null) is
    /// none measured.
    pub fn open(
        alloc: std.mem.Allocator,
        doc: pdf_document.Document,
        stand_in: ?truetype.Info,
        ink: []const ?page_ink.Shape,
        saved: ?[]const ?crop.Measured,
        work: *memory.Budget,
    ) pdf_document.Error!View {
        assert(doc.data.len > 0);
        assert(doc.pages.len > 0);
        assert(ink.len == doc.pages.len); // Read from the same file, a page's each
        const pages = try alloc.alloc(?crop.Measured, doc.pages.len);
        if (saved) |measured| {
            assert(measured.len == doc.pages.len); // Saved for the same file
            @memcpy(pages, measured);
        } else {
            @memset(pages, null);
        }
        const shape_raster = try render.Raster.init(alloc, style.screen_width, render.raster_rows);
        const fonts = try render.Fonts.init(alloc, stand_in);
        const book = try place.book_from_text(work, ink);
        return .{
            .doc = doc,
            .fonts = fonts,
            .book = book,
            .measured = pages,
            .raster = shape_raster,
        };
    }

    /// Draws page `index` into `page`, in `area`, its top rows (pdf_place.zig): its
    /// words found by where they're drawn into `hits`, those `marks` highlight
    /// underlined as `underline` says, as on a book's own pages.
    pub fn draw(
        view: *View,
        a: *app.App,
        index: u32,
        page: Page,
        area: Area,
        hits: *layout_text.Hits,
        marks: []const book_model.Mark,
        underline: layout_text.Underline,
    ) !void {
        assert(index < view.doc.pages.len);
        assert(area.height <= page.height);
        assert(area.width == page.width);
        assert(view.measured.len == view.doc.pages.len);
        const budget = &a.regions.pages_budget;
        budget.reset(.keep);
        const pdf_page = view.doc.pages[index];
        const how = shown_as(view, budget, index, area);
        const shown = how.margins.cropped(pdf_page);
        const device = place.placed(shown, area);
        const held = place.clip(device, how.drawn.cropped(pdf_page), shown, area);
        // Paper all round, the footer's band too, as on any book's page: what's held
        // the renderer puts on white itself, so each pixel is whitened once
        place.fill_around(page, held);
        const work = budget.allocator();
        const drawn = draw_held(view, work, index, page, held, device);
        hits.clear();
        const placing: Placing = .{ .device = device, .held = held, .drawn = drawn };
        place_words(view, work, index, placing, page, hits, marks, underline) catch |err| {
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
    view: *View,
    work: std.mem.Allocator,
    index: u32,
    page: Page,
    held: ?Held,
    device: Matrix,
) ?[]const pdf_text.Char {
    assert(index < view.doc.pages.len);
    const shown = held orelse return null; // Nothing of it on the screen
    assert(shown.x0 < shown.x1);
    assert(shown.y0 < shown.y1);
    const target = place.target_of(page, shown, device);
    var collector: pdf_text.Collector = .{ .alloc = work };
    const shape_raster = &view.raster;
    const fonts = &view.fonts;
    const doc = &view.doc;
    const into = target.page;
    const at = target.device;
    render.draw_shown(doc, work, index, into, at, fonts, shape_raster, &collector) catch |err| {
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
fn shown_as(view: *View, budget: *memory.Budget, index: u32, area: Area) crop.Shown {
    assert(index < view.doc.pages.len);
    assert(view.measured.len == view.doc.pages.len);
    const book = view.book orelse measure_book(view, budget, area);
    view.book = book;
    const page = measure_page(view, budget, index, area);
    return crop.shown(book, index, page, view.doc.pages[index], place.crop_area(area));
}

/// Page `index` as measured, once: drawn small in `budget`, emptied after.
fn measure_page(view: *View, budget: *memory.Budget, index: u32, area: Area) crop.Measured {
    assert(index < view.measured.len);
    if (view.measured[index]) |measured| return measured;
    budget.reset(.keep);
    const work = budget.allocator();
    const shape_raster = &view.raster;
    const small = area.measured();
    const fonts = &view.fonts;
    const measured =
        crop.measure(&view.doc, work, index, small.width, small.height, fonts, shape_raster);
    budget.reset(.keep);
    view.measured[index] = measured;
    assert(view.measured[index] != null);
    return measured;
}

/// The book's box from a few pages drawn, each side's in turn, each measured once:
/// none cropped when no page measured has ink.
fn measure_book(view: *View, budget: *memory.Budget, area: Area) crop.Book {
    assert(view.doc.pages.len > 0);
    const pages: u32 = @intCast(view.doc.pages.len);
    const count = @min(pages, crop.samples_max);
    for (0..count) |sample| {
        _ = measure_page(view, budget, crop.sample_page(@intCast(sample), count, pages), area);
    }
    return place.book_from_samples(budget, view.measured);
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
    view: *View,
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
    const held = how.held orelse return; // Nothing drawn: no words to hold
    const chars = how.drawn orelse try pdf_text.chars(&view.doc, work, view.doc.pages[index]);
    const device = how.device;
    const found = try work.alloc(pdf_text.Word, hits.words.len);
    const count = pdf_text.words(chars, found);
    for (found[0..count]) |found_word| {
        const box = on_screen(device, found_word, held) orelse continue;
        const word: book_model.Word = .{
            .x = box.x,
            .y = box.y,
            .w = box.width,
            .h = box.height,
            .para = index,
            .start = found_word.start,
            .end = found_word.end,
        };
        if (marked(marks, word)) draw_underline(page, box, underline);
        hits.add_word(word);
    }
    assert(hits.word_count <= count);
}

const Box = struct { x: i32, y: i32, width: i32, height: i32 };

/// The pixels word `word` covers, `device` taking it there, within `held`: null when
/// none of it is drawn there.
fn on_screen(device: Matrix, word: pdf_text.Word, held: Held) ?Box {
    assert(held.x0 < held.x1);
    assert(held.y0 < held.y1);
    const page_box: pdf_document.Box = .{
        .x0 = word.x0,
        .y0 = word.y0,
        .x1 = word.x1,
        .y1 = word.y1,
    };
    const bounds = place.on_device(device, page_box);
    const x0 = @max(bounds[0], @as(f32, @floatFromInt(held.x0)));
    const y0 = @max(bounds[1], @as(f32, @floatFromInt(held.y0)));
    const x1 = @min(bounds[2], @as(f32, @floatFromInt(held.x1)));
    const y1 = @min(bounds[3], @as(f32, @floatFromInt(held.y1)));
    // A NaN or a word outside what's drawn: not found by a tap
    if (!(x0 < x1 and y0 < y1)) return null;
    const box: Box = .{
        .x = @intFromFloat(x0),
        .y = @intFromFloat(y0),
        .width = @as(i32, @intFromFloat(x1)) - @as(i32, @intFromFloat(x0)),
        .height = @as(i32, @intFromFloat(y1)) - @as(i32, @intFromFloat(y0)),
    };
    if (box.width <= 0 or box.height <= 0) return null;
    return box;
}

fn marked(marks: []const book_model.Mark, word: book_model.Word) bool {
    assert(word.start < word.end);
    for (marks) |mark| {
        if (mark.para == word.para and word.start < mark.end and word.end > mark.start) {
            return true;
        }
    }
    return false;
}

/// A highlight's line under a word, inside its box's foot so it stays on the page.
fn draw_underline(page: Page, box: Box, underline: layout_text.Underline) void {
    assert(box.width > 0);
    assert(box.height > 0);
    const thick: i32 = @intCast(underline.thick_px);
    const top = @max(box.y, box.y + box.height - thick);
    const rows: u32 = @intCast(box.y + box.height - top);
    page.fill_rect(@intCast(box.x), @intCast(top), @intCast(box.width), rows, style.black);
}
