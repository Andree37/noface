//! An open PDF's pages shown as the reader shows them: the document kept while the book
//! is open, each page measured once (crop.zig), cropped by the book's box (found from
//! its text's ink as it opens, or from a few pages drawn small, for a book without
//! text), fitted in the area a page is drawn in with paper kept round it, and drawn by
//! the page renderer (page.zig `draw_shown`) held to the page's own crop box, less a
//! running head left off, and the paper round what's shown. The reader's view
//! (screens/reader/pdf_view.zig), the PDF benchmark, the conformance tool and the PDF
//! fuzzer all show pages through it, so what those measure, compare and break is what
//! the reader draws. Where the area is on the screen is the reader's
//! (screens/reader/pdf_place.zig).
const std = @import("std");
const assert = std.debug.assert;
const Size = @import("../gfx/rows.zig").Size;
const text_draw = @import("text_draw.zig");
const painter_mod = @import("painter.zig");
const pdf_document = @import("../pdf/document.zig");
const pdf_text = @import("../pdf/text.zig");
const page_ink = @import("../model/page_ink.zig");
const memory = @import("../base/memory.zig");
const Page = @import("../gfx/page.zig").Page;
const render = @import("page.zig");
const workspace = @import("../gfx/workspace.zig");
const fit = @import("fit.zig");
const stand_in_faces = @import("stand_in.zig");
const crop = @import("crop.zig");
const Kept = @import("picture_kept.zig").Kept;
const page_work = @import("page_work.zig");
const raster = @import("../gfx/raster.zig");
const Document = pdf_document.Document;
const Matrix = @import("../pdf/matrix.zig").Matrix;

/// The gray of the paper round a page, as the renderer puts a page on (page.zig `draw_shown`).
const paper = std.math.maxInt(u8);

/// The part of the screen a page is drawn in, its top-left corner the screen's, and the
/// paper kept round what's shown in it: `side` at its sides and foot, `top` above.
pub const Area = struct {
    width: u32,
    height: u32,
    side: u32,
    top: u32,

    /// The size a page is measured at (crop.measure): the area shrunk, a pixel at least
    /// each way.
    pub fn measured(area: Area) Size {
        assert(area.width > 0);
        assert(area.height > 0);
        return .{
            .width = @max(1, area.width / crop.measure_shrink),
            .height = @max(1, area.height / crop.measure_shrink),
        };
    }

    /// The area a page is fitted in, and the paper kept round it, as crop.shown takes
    /// them.
    fn crop_area(area: Area) crop.Area {
        area.invariants();
        return .{
            .width = @floatFromInt(area.width - 2 * area.side),
            .height = @floatFromInt(area.height - area.top - area.side),
            .side = @floatFromInt(area.side),
        };
    }

    fn invariants(area: Area) void {
        assert(area.side > 0);
        assert(area.width > 2 * area.side);
        assert(area.height > area.top + area.side);
    }
};

/// The pixels a page may draw on: a rectangle of the area, from its first to one past
/// its last column and row, the box the raster fills in (gfx/raster.zig `Box`).
pub const Held = raster.Box;

/// How a page was shown: the matrix taking its units to the screen's pixels, the part
/// of the screen it was held to (null when none of it is on the screen, nothing drawn),
/// and, when it was drawn, its characters collected as it was (as `pdf_text.chars`
/// reads them), or why it wasn't drawn whole.
pub const Showing = struct {
    device: Matrix,
    held: ?Held,
    drawn: ?(render.Error![]const pdf_text.Char),
};

/// Where a page is shown: the matrix taking its units to the screen's pixels, and the
/// part of the screen it's held to (null when none of it is on the screen).
pub const Placed = struct { device: Matrix, held: ?Held };

/// The room a view keeps decoded JBIG2 pictures in: the most one picture's samples may
/// unpack to on a page, so any picture a page decodes may be kept.
const kept_bytes = page_work.picture_unpacked_bytes_max;

pub const View = struct {
    doc: Document,
    /// The fonts every page is measured and drawn in, kept from page to page in the
    /// book's memory, apart from any page's, and let go of with the book. Fonts noface
    /// can't draw yet are drawn in the stand-in faces it's opened with.
    fonts: text_draw.Fonts,
    /// The book's box, cropped to on every page: found from its text's ink as it opens,
    /// or, when it has too little text, measured as its first page is shown.
    book: ?crop.Book,
    /// Each page as measured, once: null until it is.
    measured: []?crop.Measured,
    /// The raster every page's shapes are filled in, measured or drawn: made once, as
    /// wide as the area, the most a page is drawn on, a band of its rows at a time, and
    /// kept while the book is open, as it's left empty after each shape.
    raster: painter_mod.Raster,
    /// The JBIG2 pictures decoded whole, kept from a page measured to the page shown, and
    /// as it's shown again: room for one picture's samples at the most a page may unpack
    /// (page_work.zig), so a scan's page is decoded once.
    pictures: Kept,
    /// Where pages are shown.
    area: Area,
    /// Where its pages' pictures are decoded, lent by whoever opened it.
    decoders: workspace.Memory,

    /// The PDF `doc`, opened in the book's memory `alloc`, kept there for showing its
    /// pages in `area`, its pictures decoded in `decoders`, in the stand-in faces
    /// `stand_in` where its fonts need them, its
    /// box found from `ink`, its pages' ink as their text lays it out (the parse's), in
    /// `work`. Its pages as `saved` has them measured
    /// (screens/reader/fixed_store.zig), copied, are never measured again; none saved
    /// (null) is none measured.
    pub fn open(
        alloc: std.mem.Allocator,
        decoders: workspace.Memory,
        doc: Document,
        stand_in: stand_in_faces.Faces,
        ink: []const ?page_ink.Shape,
        saved: ?[]const ?crop.Measured,
        area: Area,
        work: *memory.Budget,
    ) pdf_document.Error!View {
        assert(doc.data.len > 0);
        assert(doc.pages.len > 0);
        assert(ink.len == doc.pages.len); // Read from the same file, a page's each
        area.invariants();
        const pages = try alloc.alloc(?crop.Measured, doc.pages.len);
        if (saved) |measured| {
            assert(measured.len == doc.pages.len); // Saved for the same file
            @memcpy(pages, measured);
        } else {
            @memset(pages, null);
        }
        return .{
            .doc = doc,
            .fonts = try text_draw.Fonts.init(alloc, stand_in),
            .book = try book_from_text(work, ink),
            .measured = pages,
            .raster = try painter_mod.Raster.init(alloc, area.width, painter_mod.raster_rows),
            // Taken as they come, never written: a picture kept is copied in whole
            .pictures = .{ .room = try memory.untouched_in(alloc, u8, kept_bytes) },
            .area = area,
            .decoders = decoders,
        };
    }

    /// Page `index` shown on `page`, the area's top rows of it: measured (once),
    /// cropped, placed, paper all round what it may draw on, and drawn there alone, in
    /// `budget`, emptied first, what it collects kept there.
    pub fn show(view: *View, budget: *memory.Budget, index: u32, page: Page) Showing {
        assert(index < view.doc.pages.len);
        assert(page.width == view.area.width);
        assert(page.height >= view.area.height);
        const at = view.place(budget, index);
        // Paper all round, the rows below the area too: what's held the renderer puts
        // on white itself, so each pixel is whitened once
        fill_around(page, at.held);
        const held = at.held orelse return .{ .device = at.device, .held = null, .drawn = null };
        const drawn = draw_held(view, budget.allocator(), index, page, held, at.device);
        return .{ .device = at.device, .held = held, .drawn = drawn };
    }

    /// Where page `index` is shown, as `show` shows it, without drawing it: measured
    /// (once), cropped and placed, in `budget`, emptied first. For a page whose pixels
    /// are already had, as `show` drew them (the reader's saved page), to find its
    /// words by.
    pub fn place(view: *View, budget: *memory.Budget, index: u32) Placed {
        assert(index < view.doc.pages.len);
        assert(view.measured.len == view.doc.pages.len);
        budget.reset(.keep);
        if (view.book == null) view.find_book(budget);
        const measured = view.measure(budget, index);
        const pdf_page = view.doc.pages[index];
        const how = crop.shown(view.book.?, index, measured, pdf_page, view.area.crop_area());
        const shown = how.margins.cropped(pdf_page);
        const device = placed(shown, view.area);
        const held = clip(device, how.drawn.cropped(pdf_page), shown, view.area);
        return .{ .device = device, .held = held };
    }

    /// Page `index` as measured, once: drawn small in `budget`, emptied after.
    pub fn measure(view: *View, budget: *memory.Budget, index: u32) crop.Measured {
        assert(index < view.measured.len);
        assert(view.measured.len == view.doc.pages.len);
        if (view.measured[index]) |measured| return measured;
        budget.reset(.keep);
        const work = budget.allocator();
        const small = view.area.measured();
        const doc = &view.doc;
        const fonts = &view.fonts;
        const pictures = &view.pictures;
        const raster_lent = &view.raster;
        const decoders = view.decoders;
        const w = small.width;
        const h = small.height;
        const measured = crop.measure(
            doc,
            work,
            decoders,
            index,
            w,
            h,
            fonts,
            pictures,
            raster_lent,
        );
        budget.reset(.keep);
        view.measured[index] = measured;
        return measured;
    }

    /// The book's box, its text not having given it as it opened: found from a few
    /// pages drawn, each side's in turn, each measured once, in `budget`, emptied
    /// after; none cropped when no page measured has ink.
    pub fn find_book(view: *View, budget: *memory.Budget) void {
        assert(view.doc.pages.len > 0);
        assert(view.book == null);
        const pages: u32 = @intCast(view.doc.pages.len);
        const count = @min(pages, crop.samples_max);
        for (0..count) |sample| {
            _ = view.measure(budget, crop.sample_page(@intCast(sample), count, pages));
        }
        view.book = book_from_samples(budget, view.measured);
        assert(view.book != null);
    }
};

/// Page `index` drawn by `device` within `held` of `page` alone: what lies outside
/// isn't drawn. Its characters, collected in `work` as it's drawn.
fn draw_held(
    view: *View,
    work: std.mem.Allocator,
    index: u32,
    page: Page,
    held: Held,
    device: Matrix,
) render.Error![]const pdf_text.Char {
    assert(held.x0 < held.x1);
    assert(held.y0 < held.y1);
    const target = target_of(page, held, device);
    var collector: pdf_text.Collector = .{ .alloc = work };
    const into = target.page;
    const at = target.device;
    const fonts = &view.fonts;
    const pictures = &view.pictures;
    const raster_lent = &view.raster;
    const doc = &view.doc;
    const decoders = view.decoders;
    const lent = raster_lent;
    try render.draw_shown(doc, work, decoders, index, into, at, fonts, pictures, lent, &collector);
    return collector.list.items;
}

/// The matrix drawing `shown` (its crop box cut to the margins kept) fitted within
/// `area`, with its paper kept round it.
fn placed(shown: pdf_document.Page, area: Area) Matrix {
    area.invariants();
    const width = area.width - 2 * area.side;
    const height = area.height - area.top - area.side;
    const inside = fit.into(shown, width, height);
    const moved: Matrix = .{ .e = @floatFromInt(area.side), .f = @floatFromInt(area.top) };
    return inside.then(moved);
}

/// Where page `p` (its crop box less a band left off), shown cropped as `shown`, may
/// draw: inside its own crop box, as the PDF asks, and inside the paper kept round
/// what's shown, held to `area`; null when that leaves nothing.
fn clip(device: Matrix, p: pdf_document.Page, shown: pdf_document.Page, area: Area) ?Held {
    area.invariants();
    const side: f32 = @floatFromInt(area.side);
    const own = device.bounds(p.crop);
    const kept = device.bounds(shown.crop);
    const w: f32 = @floatFromInt(area.width);
    const h: f32 = @floatFromInt(area.height);
    const x0 = @max(@max(own.x0, kept.x0 - side), 0);
    const y0 = @max(@max(own.y0, kept.y0 - side), 0);
    const x1 = @min(@min(own.x1, kept.x1 + side), w);
    const y1 = @min(@min(own.y1, kept.y1 + side), h);
    // A NaN, or nothing left: nothing drawn
    if (!(x0 < x1 and y0 < y1)) return null;
    const held: Held = .{
        .x0 = @intFromFloat(@floor(x0)),
        .y0 = @intFromFloat(@floor(y0)),
        .x1 = @intFromFloat(@ceil(x1)),
        .y1 = @intFromFloat(@ceil(y1)),
    };
    if (held.x0 >= held.x1 or held.y0 >= held.y1) return null;
    assert(held.x1 <= area.width);
    assert(held.y1 <= area.height);
    return held;
}

/// Paper on `page` outside `held`, all of it when nothing is held: inside it, the
/// page renderer draws on white of its own (page.zig `draw_shown`).
fn fill_around(page: Page, held: ?Held) void {
    const h = held orelse return page.fill_rect(0, 0, page.width, page.height, paper);
    assert(h.x1 <= page.width);
    assert(h.y1 <= page.height);
    const rows = h.y1 - h.y0;
    page.fill_rect(0, 0, page.width, h.y0, paper); // Above
    page.fill_rect(0, h.y1, page.width, page.height - h.y1, paper); // Below
    page.fill_rect(0, h.y0, h.x0, rows, paper); // Left
    page.fill_rect(h.x1, h.y0, page.width - h.x1, rows, paper); // Right
}

/// What a page is drawn into, held to `held`: the part of `page` it covers, and
/// `device` moved to start at its corner.
const Target = struct { page: Page, device: Matrix };

/// `page`'s part within `held`, and `device` drawing into it.
fn target_of(page: Page, held: Held, device: Matrix) Target {
    assert(held.x0 < held.x1);
    assert(held.y0 < held.y1);
    assert(held.x1 <= page.width);
    const corner_x: f32 = @floatFromInt(held.x0);
    const corner_y: f32 = @floatFromInt(held.y0);
    const from_corner: Matrix = .{ .e = -corner_x, .f = -corner_y };
    return .{
        .page = .{
            .buf = page.buf[held.y0 * page.stride + held.x0 ..],
            .width = held.x1 - held.x0,
            .height = held.y1 - held.y0,
            .stride = page.stride,
        },
        .device = device.then(from_corner),
    };
}

/// The book's box from `ink`, its pages' ink as their text lays it out, worked out in
/// `work` and emptied after: null when too few of its pages have text to tell (a scan,
/// a book of pictures), which are drawn to find it instead (`book_from_samples`).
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

/// The book's box from its sample pages (crop.sample_page), each as `measured` has it,
/// every one of them measured already, worked out in `work` and emptied after: none
/// cropped when no page measured has ink.
fn book_from_samples(work: *memory.Budget, measured: []const ?crop.Measured) crop.Book {
    assert(work.region.?.kind == .bump);
    assert(measured.len > 0);
    const pages: u32 = @intCast(measured.len);
    const count = @min(pages, crop.samples_max);
    work.reset(.keep);
    defer work.reset(.keep);
    // The pages drawn, by index: those not drawn left out
    const shapes = work.allocator().alloc(?page_ink.Shape, pages) catch return .{};
    @memset(shapes, null);
    for (0..count) |k| {
        const index = crop.sample_page(@intCast(k), count, pages);
        switch (measured[index].?) {
            .ink => |s| shapes[index] = s,
            .blank, .failed => {},
        }
    }
    return crop.book_of(work.allocator(), shapes) catch .{}; // Nothing cropped, as with no ink
}
