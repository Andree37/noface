//! An open PDF's pages drawn for the reader: the document kept while the book is open,
//! and each page drawn by the page renderer (src/render/) fitted whole into the screen
//! above the footer, centred, turned as the page asks. What a page takes to draw lives
//! in the pages budget, which a book laid out by its file never lays out with, emptied
//! before each page.
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../../app.zig");
const pdf_document = @import("../../pdf/document.zig");
const pdf_text = @import("../../pdf/text.zig");
const book_model = @import("../../model/book.zig");
const layout_text = @import("../../layout/text.zig");
const render = @import("../../render/page.zig");
const truetype = @import("../../gfx/truetype.zig");
const Page = @import("../../gfx/page.zig").Page;
const style = @import("../../ui/style.zig");
const Matrix = render.Matrix;

pub const View = struct {
    doc: pdf_document.Document,
    /// The face for fonts noface can't draw yet: the reader's own book font.
    stand_in: ?truetype.Info,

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
        return .{ .doc = doc, .stand_in = stand_in };
    }

    /// Draws page `index` into `page`, fitted into its top `area_height` rows: its
    /// words found by where they're drawn into `hits`, those `marks` highlight
    /// underlined as `underline` says, as on a book's own pages.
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
        const budget = &a.regions.pages_budget;
        budget.reset(.keep);
        v.doc.work = budget.allocator();
        defer v.doc.work = v.doc.alloc; // Never left pointing at memory emptied next time
        const area: Page = .{
            .buf = page.buf,
            .width = page.width,
            .height = area_height,
            .stride = page.stride,
        };
        const device = fit(v.doc.pages[index], page.width, area_height);
        // The footer's band under it on white, as on any book's page
        const band = page.height - area_height;
        if (band > 0) page.fill_rect(0, area_height, page.width, band, style.white);
        render.draw(&v.doc, budget.allocator(), index, area, device, v.stand_in) catch |err| {
            // A page that can't be drawn whole shows as far as it got: the rest of the
            // book still opens
            const said = "pdf: page {d} not drawn whole: {s}\n";
            std.debug.print(said, .{ index + 1, @errorName(err) });
        };
        hits.clear();
        const work = budget.allocator();
        place_words(v, work, index, device, page, hits, marks, underline) catch |err| {
            // Drawn all the same: only its words can't be held or highlighted
            const said = "pdf: page {d} words not found: {s}\n";
            std.debug.print(said, .{ index + 1, @errorName(err) });
        };
    }
};

/// Page `index`'s words put into `hits` where `device` draws them, and those `marks`
/// highlight underlined across their foot.
fn place_words(
    v: *View,
    work: std.mem.Allocator,
    index: u32,
    device: Matrix,
    page: Page,
    hits: *layout_text.Hits,
    marks: []const book_model.Mark,
    underline: layout_text.Underline,
) !void {
    assert(hits.word_count == 0);
    const chars = try pdf_text.chars(&v.doc, v.doc.pages[index]);
    const found = try work.alloc(pdf_text.Word, hits.words.len);
    const count = pdf_text.words(chars, found);
    for (found[0..count]) |w| {
        const box = on_screen(device, w, page.width, page.height) orelse continue;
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

/// The pixels word `w` covers, `device` taking it there: null when none of it falls
/// on a `width` by `height` page.
fn on_screen(device: Matrix, w: pdf_text.Word, width: u32, height: u32) ?Box {
    assert(width > 0);
    assert(height > 0);
    const corners = [4][2]f32{
        device.apply(w.x0, w.y0), device.apply(w.x1, w.y0),
        device.apply(w.x0, w.y1), device.apply(w.x1, w.y1),
    };
    var low = corners[0];
    var high = corners[0];
    for (corners[1..]) |c| {
        low = .{ @min(low[0], c[0]), @min(low[1], c[1]) };
        high = .{ @max(high[0], c[0]), @max(high[1], c[1]) };
    }
    const w_px: f32 = @floatFromInt(width);
    const h_px: f32 = @floatFromInt(height);
    // A NaN or a word off the page: not found by a tap
    if (!(low[0] < w_px and low[1] < h_px and high[0] > 0 and high[1] > 0)) return null;
    const x0: i32 = @intFromFloat(@max(low[0], 0));
    const y0: i32 = @intFromFloat(@max(low[1], 0));
    const x1: i32 = @intFromFloat(@min(high[0], w_px));
    const y1: i32 = @intFromFloat(@min(high[1], h_px));
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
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

/// The matrix taking the page's units to pixels: its crop box turned as `/Rotate` asks,
/// scaled to fit `width` by `height` whole, and centred.
pub fn fit(p: pdf_document.Page, width: u32, height: u32) Matrix {
    assert(width > 0);
    assert(height > 0);
    const w = p.crop.width();
    const h = p.crop.height();
    const turned = p.rotate == 90 or p.rotate == 270;
    const shown_w = if (turned) h else w;
    const shown_h = if (turned) w else h;
    const w_px: f32 = @floatFromInt(width);
    const h_px: f32 = @floatFromInt(height);
    const s = @min(w_px / shown_w, h_px / shown_h);
    const ox = (w_px - shown_w * s) / 2;
    const oy = (h_px - shown_h * s) / 2;
    const turn: Matrix = switch (p.rotate) {
        90 => .{ .a = 0, .b = s, .c = s, .d = 0, .e = ox, .f = oy },
        180 => .{ .a = -s, .b = 0, .c = 0, .d = s, .e = ox + s * w, .f = oy },
        270 => .{ .a = 0, .b = -s, .c = -s, .d = 0, .e = ox + s * h, .f = oy + s * w },
        else => .{ .a = s, .b = 0, .c = 0, .d = -s, .e = ox, .f = oy + s * h },
    };
    const to_origin: Matrix = .{ .e = -p.crop.x0, .f = -p.crop.y0 };
    return to_origin.then(turn);
}

test "a page is fitted whole and centred, turned as it asks" {
    const box: pdf_document.Box = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 200 };
    const upright: pdf_document.Page = .{
        .dict = .{},
        .media = box,
        .crop = box,
        .rotate = 0,
        .resources = .{},
    };
    const m = fit(upright, 100, 100);
    // Half the height fits: 50 wide, centred, its top-left corner at (25, 0)
    const top_left = m.apply(0, 200);
    try std.testing.expectApproxEqAbs(@as(f32, 25), top_left[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), top_left[1], 0.01);
    var turned = upright;
    turned.rotate = 90;
    const t = fit(turned, 200, 100);
    // Turned: 200 wide, 100 high, filling the area; the page's bottom-left at the top-left
    const corner = t.apply(0, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0), corner[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), corner[1], 0.01);
}
