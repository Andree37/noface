//! An open PDF's pages drawn for the reader: the document kept while the book is open,
//! and each page drawn by the page renderer (src/render/) above the footer, inside the
//! reading margins under the clock, turned as the page asks. Pages are cropped by the
//! book's margins (render/crop.zig), each measured once, and drawing is held to the
//! page's own crop box and the paper round what's shown. What a page takes to draw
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
const memory = @import("../../base/memory.zig");
const settings_model = @import("../../model/settings.zig");
const truetype = @import("../../gfx/truetype.zig");
const Page = @import("../../gfx/page.zig").Page;
const style = @import("../../ui/style.zig");
const Matrix = render.Matrix;

pub const View = struct {
    doc: pdf_document.Document,
    /// The face for fonts noface can't draw yet: the reader's own book font.
    stand_in: ?truetype.Info,
    /// The book's margins, cropped off every page: measured as its first page is drawn.
    book: ?crop.Margins = null,
    /// Each page as measured, once: null until it is.
    measured: []?crop.Measured,

    /// The PDF in `data` (the book's mapped file), opened again for drawing into the
    /// book's memory `alloc`, with `password` when it asked for one.
    pub fn open(
        alloc: std.mem.Allocator,
        data: []const u8,
        password: []const u8,
        stand_in: ?truetype.Info,
    ) pdf_document.Error!View {
        assert(data.len > 0);
        const doc = try pdf_document.Document.open(alloc, data, password);
        assert(doc.pages.len > 0);
        const pages = try alloc.alloc(?crop.Measured, doc.pages.len);
        @memset(pages, null);
        return .{ .doc = doc, .stand_in = stand_in, .measured = pages };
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
        const shown = margins_for(v, budget, index, page.width, area_height).cropped(p);
        const device = placed(shown, page.width, area_height);
        const held = clip(device, p, shown, page.width, area_height);
        // Paper all round, the footer's band too, as on any book's page
        page.fill_rect(0, 0, page.width, page.height, style.white);
        const work = budget.allocator();
        draw_held(v, work, index, page, held, device);
        hits.clear();
        place_words(v, work, index, device, held, page, hits, marks, underline) catch |err| {
            // Drawn all the same: only its words can't be held or highlighted
            const said = "pdf: page {d} words not found: {s}\n";
            std.debug.print(said, .{ index + 1, @errorName(err) });
        };
    }
};

/// The pixels a page may draw on: a rectangle of the screen, from its first to one past
/// its last column and row.
const Held = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// Page `index` drawn by `device` within `held` alone: what lies outside isn't drawn.
fn draw_held(
    v: *View,
    work: std.mem.Allocator,
    index: u32,
    page: Page,
    held: ?Held,
    device: Matrix,
) void {
    assert(index < v.doc.pages.len);
    const h = held orelse return; // Nothing of it on the screen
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
    render.draw(&v.doc, work, index, target, device.then(from_corner), v.stand_in) catch |err| {
        // A page that can't be drawn whole shows as far as it got: the rest of the
        // book still opens
        const said = "pdf: page {d} not drawn whole: {s}\n";
        std.debug.print(said, .{ index + 1, @errorName(err) });
    };
}

/// Where page `p`, shown cropped as `shown`, may draw: inside its own crop box, as the
/// PDF asks, and inside the paper kept round what's shown, held to the `width` by
/// `height` area above the footer; null when that leaves nothing.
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

/// The margins page `index` is cropped to, shown within `width` by `height`: the
/// book's, slid or grown for this page's ink (crop.shown). Measured in `budget`.
fn margins_for(
    v: *View,
    budget: *memory.Budget,
    index: u32,
    width: u32,
    height: u32,
) crop.Margins {
    assert(index < v.doc.pages.len);
    assert(v.measured.len == v.doc.pages.len);
    const book = v.book orelse measure_book(v, budget, width, height);
    v.book = book;
    const page = measure_page(v, budget, index, width, height);
    // What one measured pixel is of the page: how far ink may pass the box unseen
    const slack = 1 / @as(f32, @floatFromInt(@min(small(width), small(height))));
    return crop.shown(book, page, slack);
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
    const m = crop.measure(&v.doc, work, index, small(width), small(height), v.stand_in);
    budget.reset(.keep);
    v.measured[index] = m;
    assert(v.measured[index] != null);
    return m;
}

/// The book's margins: the median of a few pages' with ink, each measured once. None
/// cropped when no page measured has ink.
fn measure_book(v: *View, budget: *memory.Budget, width: u32, height: u32) crop.Margins {
    assert(v.doc.pages.len > 0);
    const pages: u32 = @intCast(v.doc.pages.len);
    const count = @min(pages, crop.samples_max);
    var sides: [4][crop.samples_max]f32 = undefined;
    var found: u32 = 0;
    for (0..count) |k| {
        const index = crop.sample_page(@intCast(k), count, pages);
        const m = switch (measure_page(v, budget, index, width, height)) {
            .ink => |m| m,
            .blank, .failed => continue,
        };
        sides[0][found] = m.left;
        sides[1][found] = m.bottom;
        sides[2][found] = m.right;
        sides[3][found] = m.top;
        found += 1;
    }
    assert(found <= count);
    if (found == 0) return .{};
    return .{
        .left = crop.median(sides[0][0..found]),
        .bottom = crop.median(sides[1][0..found]),
        .right = crop.median(sides[2][0..found]),
        .top = crop.median(sides[3][0..found]),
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

/// Page `index`'s words put into `hits` where `device` draws them, those inside `held`
/// alone (what's drawn), and those `marks` highlight underlined across their foot.
fn place_words(
    v: *View,
    work: std.mem.Allocator,
    index: u32,
    device: Matrix,
    held: ?Held,
    page: Page,
    hits: *layout_text.Hits,
    marks: []const book_model.Mark,
    underline: layout_text.Underline,
) !void {
    assert(hits.word_count == 0);
    const h = held orelse return; // Nothing drawn: no words to hold
    const chars = try pdf_text.chars(&v.doc, v.doc.pages[index]);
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
