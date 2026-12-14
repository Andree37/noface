//! A PDF page's margins: how much of its crop box its ink leaves bare on each side. The
//! reader crops the whole book by one box (`Book`), so its text stays one size page to
//! page: the text's column on each side's pages (a book's left-hand pages often sit
//! apart from its right-hand ones), found from where its pages' text lies, or from a
//! few pages drawn small when it has no text to read, and widened to the screen's
//! shape round the column. A running head or page number repeated over the book is left
//! off. On each page the box only slides to take in that page's ink, and grows only
//! when the ink is bigger than it, as a cover or a wide table is (`shown`). Where ink
//! lies on a page is read by model/page_ink.zig's rules.
const std = @import("std");
const assert = std.debug.assert;
const Size = @import("../gfx/rows.zig").Size;
const text_draw = @import("text_draw.zig");
const painter_mod = @import("painter.zig");
const Box = @import("../pdf/matrix.zig").Box;
const pdf_document = @import("../pdf/document.zig");
const page_ink = @import("../model/page_ink.zig");
const Page = @import("../gfx/page.zig").Page;
const render = @import("page.zig");
const workspace = @import("../gfx/workspace.zig");
const Kept = @import("picture_kept.zig").Kept;
const pdf_cover = @import("cover.zig");

/// A page is measured drawn this many times smaller than it's shown: its ink found to
/// within a few pixels, which the paper kept round the crop takes in.
pub const measure_shrink = 4;
/// Pages drawn for a book's margins when its text can't give them (a scan): spread
/// through it, a side's pages and the other's in turn, enough for a median on each side
/// that a cover, a blank page or a full-page picture doesn't move. Five proved too few.
pub const samples_max = 9;
/// Lighter than this is paper, not ink: a scan's speckle and a page's faint tint.
pub const ink_below = 0xe0;
/// The most of a page a margin is taken as: two sides together under all of it, the
/// ink between them kept, whatever a damaged page's drawing says.
const margin_share_max = 0.45;

/// The share of the page's crop box left bare on each side, from 0 (ink to its edge)
/// to under a half, as the page is shown (turned as `/Rotate` asks).
const Margins = struct {
    left: f32 = 0,
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,

    /// The margins `box` leaves.
    pub fn of(box: page_ink.Box) Margins {
        assert(box.x0 <= box.x1);
        assert(box.y0 <= box.y1);
        return .{
            .left = share(box.x0),
            .top = share(box.y0),
            .right = share(1 - box.x1),
            .bottom = share(1 - box.y1),
        };
    }

    /// `page` with its crop box cut to these margins, turned back to how the page
    /// lies before `/Rotate` turns it.
    pub fn cropped(margins: Margins, page: pdf_document.Page) pdf_document.Page {
        assert(margins.left + margins.right < 1);
        assert(margins.bottom + margins.top < 1);
        // Each side as the page lies: its left, bottom, right, top
        const lies: [4]f32 = switch (page.rotate) {
            .none => .{ margins.left, margins.bottom, margins.right, margins.top },
            .quarter => .{ margins.top, margins.left, margins.bottom, margins.right },
            .half => .{ margins.right, margins.top, margins.left, margins.bottom },
            .three_quarters => .{ margins.bottom, margins.right, margins.top, margins.left },
        };
        const x0 = page.crop.x0;
        const y0 = page.crop.y0;
        const crop_width = page.crop.width();
        const crop_height = page.crop.height();
        var cut = page;
        // Under a half each side, so the cut box keeps a tenth of the page at least
        cut.crop = .checked(.{
            .x0 = x0 + lies[0] * crop_width,
            .y0 = y0 + lies[1] * crop_height,
            .x1 = x0 + crop_width - lies[2] * crop_width,
            .y1 = y0 + crop_height - lies[3] * crop_height,
        });
        return cut;
    }
};

/// What measuring a page found: where its ink is, no ink at all, or nothing known (it
/// couldn't be drawn), when it's best shown whole.
pub const Measured = union(enum) { ink: page_ink.Shape, blank, failed };

/// Where a band repeated through the book lies, down the page, in shares of it.
const Zone = struct { y0: f32, y1: f32 };

/// The box a book's pages are cropped by.
pub const Book = struct {
    /// The margins its text's column leaves, on the pages at even indexes (its first,
    /// third..), then on the others: one height for both.
    sides: [2]Margins = @splat(.{}),
    /// Where a running head and a page number at the foot lie, when the book has them.
    head: ?Zone = null,
    foot: ?Zone = null,

    /// Page ink `shape` as the book keeps it: without a head or foot band where the book's
    /// own lies.
    pub fn kept(book: Book, shape: page_ink.Shape) page_ink.Box {
        assert(shape.middle.y0 < shape.middle.y1);
        const box = shape.ink(!repeats(book.head, shape.head), !repeats(book.foot, shape.foot));
        assert(box.y0 <= shape.middle.y0);
        return box;
    }

    /// The margins outside which page ink `shape` isn't drawn: past the middle of the gap
    /// between a head or foot band left off and the rest. None elsewhere.
    pub fn drawn(book: Book, shape: page_ink.Shape) Margins {
        assert(shape.middle.y0 < shape.middle.y1);
        var margins: Margins = .{};
        if (repeats(book.head, shape.head)) {
            margins.top = (shape.head.?.box.y1 + shape.head.?.rest) / 2;
        }
        if (repeats(book.foot, shape.foot)) {
            margins.bottom = 1 - (shape.foot.?.rest + shape.foot.?.box.y0) / 2;
        }
        assert(margins.top + margins.bottom < 1);
        return margins;
    }
};

/// Whether `band` lies where the book's repeated band `zone` does.
fn repeats(zone: ?Zone, band: ?page_ink.Band) bool {
    const repeated = zone orelse return false;
    const found = band orelse return false;
    assert(repeated.y0 <= repeated.y1);
    assert(found.box.y0 <= found.box.y1);
    return found.box.y0 < repeated.y1 and found.box.y1 > repeated.y0;
}

/// What's read of each page's ink for a book's box.
const Measure = enum { head_y0, head_y1, foot_y0, foot_y1, left, right, top, bottom };

/// The box the book whose pages' ink is `shapes` (null where unknown or none) is
/// cropped by: a band at the top or foot on at least half its pages with ink, at much
/// the same height, is a running head or page number, left off; the rest's column, on
/// each side's pages, leaves its margins. Worked out in `work`.
pub fn book_of(work: std.mem.Allocator, shapes: []const ?page_ink.Shape) error{OutOfMemory}!Book {
    assert(shapes.len > 0);
    assert(shapes.len <= std.math.maxInt(u32));
    var inked: u32 = 0;
    for (shapes) |shape| inked += @intFromBool(shape != null);
    if (inked == 0) return .{};
    const values = try work.alloc(f32, shapes.len);
    var book: Book = .{};
    book.head = zone_of(values, shapes, inked, .head_y0, .head_y1);
    book.foot = zone_of(values, shapes, inked, .foot_y0, .foot_y1);
    const top = median_of(values, shapes, book, .top, null).?;
    const bottom = median_of(values, shapes, book, .bottom, null).?;
    for (&book.sides, 0..) |*side, parity| {
        const side_parity: u32 = @intCast(parity);
        // A side with no page with ink takes the whole book's
        const left = median_of(values, shapes, book, .left, side_parity) orelse
            median_of(values, shapes, book, .left, null).?;
        const right = median_of(values, shapes, book, .right, side_parity) orelse
            median_of(values, shapes, book, .right, null).?;
        side.* = .{ .left = left, .right = right, .top = top, .bottom = bottom };
    }
    assert(book.sides[0].left + book.sides[0].right < 1);
    return book;
}

/// Where the bands `y0` to `y1` lie when at least half the `inked` pages have one;
/// null when fewer do.
fn zone_of(
    values: []f32,
    shapes: []const ?page_ink.Shape,
    inked: u32,
    y0: Measure,
    y1: Measure,
) ?Zone {
    assert(inked > 0);
    assert(values.len == shapes.len);
    const starts = gather(values, shapes, .{}, y0, null);
    if (starts.len * 2 < inked) return null;
    const from = median(starts);
    const to = median(gather(values, shapes, .{}, y1, null));
    return .{ .y0 = from, .y1 = @max(from, to) };
}

/// The median of `what` over the pages of `shapes` with ink, only those at indexes of
/// parity `parity` when it's given; null when there are none.
fn median_of(
    values: []f32,
    shapes: []const ?page_ink.Shape,
    book: Book,
    what: Measure,
    parity: ?u32,
) ?f32 {
    assert(values.len == shapes.len);
    if (parity) |parity_given| assert(parity_given < 2);
    const found = gather(values, shapes, book, what, parity);
    if (found.len == 0) return null;
    return share(median(found));
}

/// `what` of each page of `shapes` that has it (of parity `parity` when it's given),
/// into `values`.
fn gather(
    values: []f32,
    shapes: []const ?page_ink.Shape,
    book: Book,
    what: Measure,
    parity: ?u32,
) []f32 {
    assert(values.len == shapes.len);
    const none = std.math.nan(f32);
    for (values, shapes) |*page_value, shape| {
        const page_shape = shape orelse {
            page_value.* = none;
            continue;
        };
        page_value.* = value(book, page_shape, what) orelse none;
    }
    return measured_of(values, parity);
}

/// The pages' `values` that were measured, not NaN, of those at indexes of parity
/// `parity` when it's given, moved to its start in their order: those, the rest of
/// `values` left as it may be.
pub fn measured_of(values: []f32, parity: ?u32) []f32 {
    if (parity) |parity_given| assert(parity_given < 2);
    var count: u32 = 0;
    for (0..values.len) |i| {
        const page_value = values[i];
        if (std.math.isNan(page_value)) continue;
        if (parity) |parity_given| if (i % 2 != parity_given) continue;
        // Never past the page read: each kept takes the place of one before or its own
        assert(count <= i);
        values[count] = page_value;
        count += 1;
    }
    assert(count <= values.len);
    for (values[0..count]) |kept| assert(!std.math.isNan(kept));
    return values[0..count];
}

/// `what` of page ink `shape`, in a book `book`: null for a band it hasn't.
// Assertions: reads fields every value of which is valid
fn value(book: Book, shape: page_ink.Shape, what: Measure) ?f32 {
    return switch (what) {
        .head_y0 => if (shape.head) |head| head.box.y0 else null,
        .head_y1 => if (shape.head) |head| head.box.y1 else null,
        .foot_y0 => if (shape.foot) |foot| foot.box.y0 else null,
        .foot_y1 => if (shape.foot) |foot| foot.box.y1 else null,
        .left => shape.column[0],
        .right => 1 - shape.column[1],
        .top => book.kept(shape).y0,
        .bottom => 1 - book.kept(shape).y1,
    };
}

/// Pixels a page is fitted within, and the paper kept round it.
pub const Area = struct { width: f32, height: f32, side: f32 };

/// How a page is shown: the margins cropped off it, and those outside which nothing of
/// it is drawn, even in the paper round what's shown.
pub const Shown = struct { margins: Margins, drawn: Margins = .{} };

/// How page `pdf_page`, at `index`, measured as `page`, is shown in a book cropped by `book`,
/// fitted within `area`: the box of its side's pages widened to the area's shape round
/// the column, slid to take in the page's ink or grown where the ink is bigger than
/// it. Ink may pass the box by the paper round it before the box moves.
pub fn shown(
    book: Book,
    index: u32,
    page: Measured,
    pdf_page: pdf_document.Page,
    area: Area,
) Shown {
    assert(area.width > 0);
    assert(area.height > 0);
    const size = pdf_page.shown_size();
    const box = widened(book.sides[index % 2], size, area);
    const ink_shape = switch (page) {
        .failed => return .{ .margins = .{} }, // Whole: what it does draw is never cut
        .blank => return .{ .margins = box },
        .ink => |ink_shape| ink_shape,
    };
    const ink = Margins.of(book.kept(ink_shape));
    const slack = slack_of(box, size, area);
    const across = span(box.left, box.right, ink.left, ink.right, slack[0]);
    const down = span(box.top, box.bottom, ink.top, ink.bottom, slack[1]);
    return .{
        .margins = .{ .left = across[0], .right = across[1], .top = down[0], .bottom = down[1] },
        .drawn = book.drawn(ink_shape),
    };
}

/// Box `margins` of a page shown `size` points, widened to the shape of `area`: as much as
/// it takes on each side, as far as the page goes, so it fills the area round the
/// same middle.
fn widened(margins: Margins, size: [2]f32, area: Area) Margins {
    assert(area.width > 0);
    assert(area.height > 0);
    const width = (1 - margins.left - margins.right) * size[0];
    const height = (1 - margins.top - margins.bottom) * size[1];
    assert(width > 0); // A page's box has room, and the margins leave some of it
    assert(height > 0);
    const scale = @min(area.width / width, area.height / height);
    const across = spread(margins.left, margins.right, (area.width / scale - width) / size[0]);
    const down = spread(margins.top, margins.bottom, (area.height / scale - height) / size[1]);
    return .{ .left = across[0], .right = across[1], .top = down[0], .bottom = down[1] };
}

/// Margins `lo` and `hi` less `free` between them: half from each, the rest from the
/// other where one runs out.
fn spread(lo: f32, hi: f32, free: f32) [2]f32 {
    assert(lo >= 0);
    assert(hi >= 0);
    const room = @max(free, 0);
    const from_hi = @min(hi, room - @min(lo, room / 2));
    const from_lo = @min(lo, room - from_hi);
    return .{ lo - from_lo, hi - from_hi };
}

/// The paper kept round `area`, as shares of a page shown `size` points cropped to
/// `box`: across, then down.
fn slack_of(box: Margins, size: [2]f32, area: Area) [2]f32 {
    assert(area.side >= 0);
    assert(area.width > 0);
    const box_width = (1 - box.left - box.right) * size[0];
    const box_height = (1 - box.top - box.bottom) * size[1];
    assert(box_width > 0); // A page's box has room, and the margins leave some of it
    assert(box_height > 0);
    const scale = @min(area.width / box_width, area.height / box_height); // Pixels a point
    return .{ area.side / (scale * size[0]), area.side / (scale * size[1]) };
}

/// One axis of `shown`: the book's margins `lo` and `hi`, as the ink's `ink_lo` and
/// `ink_hi` move them.
fn span(lo: f32, hi: f32, ink_lo: f32, ink_hi: f32, slack: f32) [2]f32 {
    const box = 1 - lo - hi;
    const ink = 1 - ink_lo - ink_hi;
    assert(box > 0);
    assert(slack >= 0);
    // Bigger than the box: the box grown to take in both, the page drawn smaller
    if (ink > box + slack) return .{ @min(lo, ink_lo), @min(hi, ink_hi) };
    // Past the box on one side by more than the slack: slid that way, its size kept
    if (ink_lo < lo - slack) {
        const by = lo - ink_lo;
        return .{ lo - by, hi + by };
    }
    if (ink_hi < hi - slack) {
        const by = hi - ink_hi;
        return .{ lo + by, hi - by };
    }
    return .{ lo, hi };
}

/// Page `index`, measured: drawn in `work` within `width` by `height` (already shrunk
/// by the caller), its pictures decoded no bigger than they're drawn, its text in the
/// caller's `fonts`, its JBIG2 pictures found in and kept in the caller's `pictures`
/// for the page drawn after, its shapes filled in the caller's `raster`, its pictures
/// decoded in `decoders`.
pub fn measure(
    doc: *pdf_document.Document,
    work: std.mem.Allocator,
    decoders: workspace.Memory,
    index: u32,
    width: u32,
    height: u32,
    fonts: *text_draw.Fonts,
    pictures: *Kept,
    raster: *painter_mod.Raster,
) Measured {
    assert(index < doc.pages.len);
    assert(width > 0);
    assert(height > 0);
    const size: Size = .{ .width = width, .height = height };
    // Run out of memory, it may have stopped short of ink it has: not known
    const drawn = render.draw_fitted(doc, work, decoders, index, size, fonts, pictures, raster);
    const page = drawn catch return .failed;
    // Counts it can't make: nothing known, so nothing cropped
    const shape = shape_of(work, page) catch return .failed;
    return if (shape) |ink_shape| .{ .ink = ink_shape } else .blank;
}

/// Where `page`'s ink is, counted in `work`: null for none.
fn shape_of(work: std.mem.Allocator, page: Page) error{OutOfMemory}!?page_ink.Shape {
    assert(page.holds_rows());
    assert(page.width > 0);
    const rows = try work.alloc(u32, page.height);
    @memset(rows, 0);
    for (rows, 0..) |*count, y| {
        const row = page.buf[y * page.stride ..][0..page.width];
        for (row) |pixel| count.* += @intFromBool(pixel < ink_below);
    }
    const split = page_ink.rows_of(rows) orelse return null;
    const counts = try work.alloc(u32, 3 * page.width);
    @memset(counts, 0);
    const width = page.width;
    const parts = [3][]u32{ counts[0..width], counts[width..][0..width], counts[2 * width ..] };
    for (0..page.height) |y| {
        const part = parts[@backingInt(split.part(@intCast(y)))];
        count_columns(page.buf[y * page.stride ..][0..page.width], part);
    }
    const columns: page_ink.Columns = .{
        .head = parts[0],
        .middle = parts[1],
        .foot = parts[2],
        .counted = .drawn,
    };
    return page_ink.shape_of(split, rows, columns);
}

/// Adds each pixel of `row` darker than paper (`ink_below`) to its column's count in
/// `columns`.
pub fn count_columns(row: []const u8, columns: []u32) void {
    assert(row.len == columns.len);
    for (row, columns) |pixel, *column| column.* += @intFromBool(pixel < ink_below);
}

/// `part` of the page as a margin: never below none, and never all of it, as the other
/// side's margin and the ink between need room.
fn share(part: f32) f32 {
    assert(!std.math.isNan(part));
    assert(margin_share_max < 0.5);
    return std.math.clamp(part, 0, margin_share_max);
}

/// The median of `values` (sorted in place): what the book's pages mostly leave.
pub fn median(values: []f32) f32 {
    assert(values.len > 0);
    std.mem.sort(f32, values, {}, std.sort.asc(f32));
    return values[values.len / 2];
}

/// Sample `sample` of `count`: its page, spread evenly through a book of `pages`, of
/// one side and the other in turn, so each side's margins are found.
pub fn sample_page(sample: u32, count: u32, pages: u32) u32 {
    assert(count > 0);
    assert(count <= pages);
    assert(sample < count);
    // Each from the middle of its share of the book, so the first page, often a cover,
    // is only measured in a short book
    const middle: u32 = @intCast((@as(u64, 2 * sample + 1) * pages) / (2 * count));
    const page = if (middle % 2 != sample % 2 and middle + 1 < pages) middle + 1 else middle;
    assert(page < pages);
    return page;
}

/// The tests' decoders: the testing allocator, as large a workspace as the app's.
const test_decoders: workspace.Memory = .{
    .parent = std.testing.allocator,
    .limit = workspace.bytes_max,
};

test "a page's margins are what its ink leaves bare, as shares of its box" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var doc = try pdf_document.Document.open(alloc, @embedFile("../testdata/pages.pdf"), "");
    // Drawn without a face for its text, the page's ink is its gray box alone: from 30
    // to 270 across its 300, and 40 to 60 up its 400
    var raster = try painter_mod.Raster.init(alloc, 300, 400);
    var fonts = try text_draw.Fonts.init(alloc, null);
    var kept_none: Kept = .none;
    const ink_shape = switch (measure(
        &doc,
        alloc,
        test_decoders,
        0,
        300,
        400,
        &fonts,
        &kept_none,
        &raster,
    )) {
        .ink => |ink_shape| ink_shape,
        .blank, .failed => return error.NoInk,
    };
    const margins = Margins.of(ink_shape.middle);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), margins.left, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), margins.right, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), margins.bottom, 0.01);
    try std.testing.expectEqual(margin_share_max, margins.top); // Most of it, but never all
    const cut = margins.cropped(doc.pages[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 240), cut.crop.width(), 1);
}

test "a page measured short of memory for its picture failed, never cropped to the rest" {
    // Once a picture memory couldn't hold was passed over: a scanned page measured
    // blank, and cropped as one
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const scan = try pdf_cover.test_wide_picture_pdf(alloc); // Rows of 3 MB samples
    var doc = try pdf_document.Document.open(alloc, scan, "");
    var raster = try painter_mod.Raster.init(alloc, 300, 400);
    var fonts = try text_draw.Fonts.init(alloc, null);
    var kept_none: Kept = .none;
    // Less than the picture's row and its grays
    const work = try alloc.alloc(u8, 4 << 20);
    var fixed = std.heap.FixedBufferAllocator.init(work);
    const measured = measure(
        &doc,
        fixed.allocator(),
        test_decoders,
        0,
        300,
        400,
        &fonts,
        &kept_none,
        &raster,
    );
    try std.testing.expectEqual(Measured.failed, measured);
}

/// A page 100 points square.
fn square() pdf_document.Page {
    const box: Box = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 100 };
    return .{ .dict = .{}, .media = box, .crop = box, .rotate = .none, .resources = .{} };
}

/// Page ink with its middle `middle`, its column the middle's width.
fn ink_in(middle: page_ink.Box) Measured {
    return .{ .ink = .{ .middle = middle, .column = .{ middle.x0, middle.x1 } } };
}

test "the book's box slides to take in a page's ink, and grows only for more ink" {
    const box: Margins = .{ .left = 0.1, .right = 0.1, .bottom = 0.1, .top = 0.1 };
    const book: Book = .{ .sides = @splat(box) };
    // A square box in a square area 10 pixels a point: 10 pixels of paper are 0.01
    const area: Area = .{ .width = 800, .height = 800, .side = 10 };
    const page = square();
    // Ink a hair past the box: as the book's
    const hair = ink_in(.{ .x0 = 0.095, .y0 = 0.2, .x1 = 0.8, .y1 = 0.8 });
    try std.testing.expectEqual(box, shown(book, 0, hair, page, area).margins);
    // A verso page's text block further left: the box slid, its size the same
    const left = ink_in(.{ .x0 = 0.05, .y0 = 0.1, .x1 = 0.85, .y1 = 0.9 });
    const verso = shown(book, 1, left, page, area).margins;
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), verso.left, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.15), verso.right, 0.0001);
    // A full-bleed cover: grown to all of it
    const cover = ink_in(.{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 });
    try std.testing.expectEqual(Margins{}, shown(book, 0, cover, page, area).margins);
    try std.testing.expectEqual(box, shown(book, 0, .blank, page, area).margins);
    try std.testing.expectEqual(Margins{}, shown(book, 0, .failed, page, area).margins);
}

test "a narrow column is widened to the screen's shape round it, as far as the page goes" {
    const area: Area = .{ .width = 800, .height = 800, .side = 0 };
    const size = [2]f32{ 100, 100 };
    // A column 40 wide and 80 high in a square area: 20 more each side
    const centred = widened(.{ .left = 0.3, .right = 0.3, .top = 0.1, .bottom = 0.1 }, size, area);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), centred.left, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), centred.right, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), centred.top, 0.0001);
    // Near the page's left: what the left can't give, the right gives
    const near = widened(.{ .left = 0.1, .right = 0.5, .top = 0.1, .bottom = 0.1 }, size, area);
    try std.testing.expectApproxEqAbs(@as(f32, 0), near.left, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), near.right, 0.0001);
}

test "a head repeated on most pages is left off, each side's column found apart" {
    const band: page_ink.Box = .{ .x0 = 0.1, .y0 = 0.04, .x1 = 0.9, .y1 = 0.055 };
    const head: page_ink.Band = .{ .box = band, .rest = 0.08 };
    const middle: page_ink.Box = .{ .x0 = 0.05, .y0 = 0.08, .x1 = 0.9, .y1 = 0.9 };
    const even: page_ink.Shape = .{ .middle = middle, .head = head, .column = .{ 0.2, 0.8 } };
    const odd: page_ink.Shape = .{ .middle = middle, .head = head, .column = .{ 0.25, 0.85 } };
    var plain = even;
    plain.head = null; // A chapter's first page, with no head
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const book = try book_of(arena.allocator(), &.{ even, odd, plain, odd, null });
    try std.testing.expectEqual(@as(f32, 0.2), book.sides[0].left);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), book.sides[1].left, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.15), book.sides[1].right, 0.0001);
    try std.testing.expectEqual(@as(f32, 0.08), book.sides[0].top); // Under the head
    try std.testing.expect(book.foot == null);
    // Drawn from the middle of the head's gap; a page without one drawn whole
    try std.testing.expectApproxEqAbs(@as(f32, 0.0675), book.drawn(even).top, 0.0001);
    try std.testing.expectEqual(Margins{}, book.drawn(plain));
    // On fewer than half its pages, a band at the top is the page's own: kept
    const rare = try book_of(arena.allocator(), &.{ even, plain, plain });
    try std.testing.expect(rare.head == null);
    try std.testing.expectEqual(@as(f32, 0.04), rare.kept(even).y0);
}

test "a book's margins are its pages' median, and spread through it, side by side" {
    var values = [_]f32{ 0.3, 0, 0.1, 0.12, 0.11 };
    try std.testing.expectEqual(@as(f32, 0.11), median(&values));
    try std.testing.expectEqual(@as(u32, 0), sample_page(0, 1, 1));
    try std.testing.expectEqual(@as(u32, 50), sample_page(0, 1, 100));
    try std.testing.expectEqual(@as(u32, 95), sample_page(9, 10, 100));
    // The third sample, from the middle at 25, moved to the other side's 26
    try std.testing.expectEqual(@as(u32, 26), sample_page(2, 10, 100));
    try std.testing.expectEqual(@as(u32, 1), sample_page(1, 2, 2));
}
