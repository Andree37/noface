//! An open PDF's pages shown as the reader shows them: each measured once (crop.zig),
//! cropped by the book's box, fitted in an area with paper kept round it, and drawn there
//! (page.zig `draw_shown`). The reader's view, the PDF benchmark, the conformance tool and
//! the PDF fuzzer all show pages through it, so each has what the reader draws.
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

/// How a page was shown.
pub const Showing = struct {
    /// The matrix taking its units to the screen's pixels.
    device: Matrix,
    /// The part of the screen it was held to: null when none of it is on the screen.
    held: ?Held,
    /// Its characters, collected as it was drawn (as `pdf_text.chars` reads them), or why
    /// it wasn't drawn whole: null with nothing drawn.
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
    /// The fonts every page is measured and drawn in, in the book's memory, with the
    /// stand-in faces for those the book doesn't carry.
    fonts: text_draw.Fonts,
    /// The book's box, cropped to on every page: found from its text's ink as it opens,
    /// or, when it has too little text, measured as its first page is shown.
    book: ?crop.Book,
    /// Each page as measured, once: null until it is.
    measured: []?crop.Measured,
    /// The raster every page's shapes are filled in, measured or drawn: as wide as the
    /// area, and left empty after each shape.
    raster: painter_mod.Raster,
    /// The JBIG2 pictures decoded whole, kept from a page measured to the page shown, and
    /// as it's shown again.
    pictures: Kept,
    /// Where pages are shown.
    area: Area,
    /// Where its pages' pictures are decoded, lent by whoever opened it.
    decoders: workspace.Memory,

    /// The PDF `doc`, opened in the book's memory `alloc`, its box found in `work` from
    /// `ink`, its pages' ink as text, its pages measured before as `saved`, copied, has them.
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
        assert(ink.len == doc.pages.len);
        area.invariants();
        const pages = try alloc.alloc(?crop.Measured, doc.pages.len);
        if (saved) |measured| {
            assert(measured.len == doc.pages.len);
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
            .pictures = .{ .room = try memory.untouched_in(alloc, u8, kept_bytes) },
            .area = area,
            .decoders = decoders,
        };
    }

    /// Page `index` shown on `page`, the area its top rows, in `budget`, emptied first:
    /// placed (`place`), drawn in what it's held to, and paper put all round that.
    pub fn show(view: *View, budget: *memory.Budget, index: u32, page: Page) Showing {
        assert(index < view.doc.pages.len);
        assert(page.width == view.area.width);
        assert(page.height >= view.area.height);
        const at = view.place(budget, index);
        fill_around(page, at.held);
        const held = at.held orelse return .{ .device = at.device, .held = null, .drawn = null };
        const drawn = draw_held(view, budget.allocator(), index, page, held, at.device);
        return .{ .device = at.device, .held = held, .drawn = drawn };
    }

    /// Where page `index` is shown, as `show` shows it, without drawing it: measured
    /// (once), cropped and placed, in `budget`, emptied first.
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

    /// Finds the book's box for one whose text didn't give it: from a few pages drawn,
    /// each side's in turn, each measured once, in `budget`, emptied after.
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

/// The pixels page `p` may draw on, placed by `device` and shown cropped as `shown`: in its
/// own crop box, `area` and the paper round what's shown. Null when that leaves nothing.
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
    if (!(x0 < x1 and y0 < y1)) return null;
    const held: Held = .{
        .x0 = @intFromFloat(@floor(x0)),
        .y0 = @intFromFloat(@floor(y0)),
        .x1 = @intFromFloat(@ceil(x1)),
        .y1 = @intFromFloat(@ceil(y1)),
    };
    assert(held.x0 < held.x1);
    assert(held.y0 < held.y1);
    assert(held.x1 <= area.width);
    assert(held.y1 <= area.height);
    return held;
}

/// Paper on `page` outside `held`, all of it when nothing is held: inside it, the page
/// renderer draws on white of its own (page.zig `draw_shown`).
fn fill_around(page: Page, held: ?Held) void {
    const h = held orelse return page.fill_rect(0, 0, page.width, page.height, paper);
    assert(h.x1 <= page.width);
    assert(h.y1 <= page.height);
    const rows = h.y1 - h.y0;
    page.fill_rect(0, 0, page.width, h.y0, paper);
    page.fill_rect(0, h.y1, page.width, page.height - h.y1, paper);
    page.fill_rect(0, h.y0, h.x0, rows, paper);
    page.fill_rect(h.x1, h.y0, page.width - h.x1, rows, paper);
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
/// `work`, emptied after: null when fewer than half its pages have text.
fn book_from_text(work: *memory.Budget, ink: []const ?page_ink.Shape) !?crop.Book {
    assert(work.region.?.kind == .bump);
    assert(ink.len > 0);
    var with_text: u32 = 0;
    for (ink) |s| with_text += @intFromBool(s != null);
    assert(with_text <= ink.len);
    if (with_text * 2 < ink.len) return null;
    work.reset(.keep);
    defer work.reset(.keep);
    return try crop.book_of(work.allocator(), ink);
}

/// The book's box from its sample pages (crop.sample_page), all measured already, worked
/// out in `work`, emptied after: none cropped with no ink on them, or no memory for it.
fn book_from_samples(work: *memory.Budget, measured: []const ?crop.Measured) crop.Book {
    assert(work.region.?.kind == .bump);
    assert(measured.len > 0);
    const pages: u32 = @intCast(measured.len);
    const count = @min(pages, crop.samples_max);
    work.reset(.keep);
    defer work.reset(.keep);
    const drawn = work.allocator().alloc(?page_ink.Shape, pages) catch return .{};
    @memset(drawn, null);
    for (0..count) |k| {
        const index = crop.sample_page(@intCast(k), count, pages);
        switch (measured[index].?) {
            .ink => |s| drawn[index] = s,
            .blank, .failed => {},
        }
    }
    return crop.book_of(work.allocator(), drawn) catch .{};
}
