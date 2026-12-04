//! A PDF page's margins: how much of its crop box its ink leaves bare on each side,
//! found by drawing it small and looking where the ink is. The reader crops the whole
//! book by one box, its pages' median margins (`median`), so its text stays one size
//! page to page: on each page the box only slides to take in that page's ink, and
//! grows only when the ink is bigger than it, as a cover or a wide table is (`shown`).
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const truetype = @import("../gfx/truetype.zig");
const Page = @import("../gfx/page.zig").Page;
const fit = @import("fit.zig");
const Matrix = @import("../pdf/text_state.zig").Matrix;
const render = @import("page.zig");

/// A page is measured drawn this many times smaller than it's shown: its ink found to
/// within a few pixels, which the paper kept round the crop takes in.
pub const measure_shrink = 4;
/// Pages measured for a book's margins, spread through it: enough for a median that a
/// cover, a blank page or a full-page picture doesn't move.
pub const samples_max = 15;
/// Lighter than this is paper, not ink: a scan's speckle and a page's faint tint.
const ink_below = 0xe0;
/// A row or column at the ink's edge holding fewer inked pixels than this is a speck
/// (dust, a scan's shadow), not the page's ink, at the size a page is measured: a
/// millimetre or so on a Kindle's page.
const speck_pixels_max = 3;
/// The most of a page a margin is taken as: two sides together under all of it, the
/// ink between them kept, whatever a damaged page's drawing says.
const margin_share_max = 0.45;

/// The share of the page's crop box left bare on each side, from 0 (ink to its edge)
/// to under a half, as the page lies before it's turned (`/Rotate`), y up.
pub const Margins = struct {
    left: f32 = 0,
    bottom: f32 = 0,
    right: f32 = 0,
    top: f32 = 0,

    /// Page `p` with its crop box cut to these margins.
    pub fn cropped(m: Margins, p: pdf_document.Page) pdf_document.Page {
        assert(m.left + m.right < 1);
        assert(m.bottom + m.top < 1);
        const x0 = @min(p.crop.x0, p.crop.x1);
        const y0 = @min(p.crop.y0, p.crop.y1);
        const w = p.crop.width();
        const h = p.crop.height();
        var cut = p;
        cut.crop = .{
            .x0 = x0 + m.left * w,
            .y0 = y0 + m.bottom * h,
            .x1 = x0 + w - m.right * w,
            .y1 = y0 + h - m.top * h,
        };
        return cut;
    }
};

/// What measuring a page found: its ink's margins, no ink at all, or nothing known (it
/// couldn't be drawn), when it's best shown whole.
pub const Measured = union(enum) { ink: Margins, blank, failed };

/// The margins page `page` is shown with in a book cropped by `book`: the book's box,
/// slid to take in the page's ink, or grown where the ink is bigger than it. `slack` is
/// how far ink may pass the box before it moves, as a share of the page: what the
/// measure can't tell apart (a measured pixel), which the paper round the page shows.
pub fn shown(book: Margins, page: Measured, slack: f32) Margins {
    assert(slack >= 0);
    const ink = switch (page) {
        .failed => return .{}, // Whole: what it does draw is never cut
        .blank => return book,
        .ink => |m| m,
    };
    const across = span(book.left, book.right, ink.left, ink.right, slack);
    const up = span(book.bottom, book.top, ink.bottom, ink.top, slack);
    return .{ .left = across[0], .right = across[1], .bottom = up[0], .top = up[1] };
}

/// One axis of `shown`: the book's margins `lo` and `hi`, as the ink's `ink_lo` and
/// `ink_hi` move them.
fn span(lo: f32, hi: f32, ink_lo: f32, ink_hi: f32, slack: f32) [2]f32 {
    const box = 1 - lo - hi;
    const ink = 1 - ink_lo - ink_hi;
    assert(box > 0);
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
/// by the caller), its pictures decoded no bigger than they're drawn.
pub fn measure(
    doc: *pdf_document.Document,
    work: std.mem.Allocator,
    index: u32,
    width: u32,
    height: u32,
    stand_in: ?truetype.Info,
) Measured {
    assert(index < doc.pages.len);
    assert(width > 0);
    assert(height > 0);
    // The page's content and fonts read into `work` too, let go of with it
    const kept = doc.work;
    doc.work = work;
    defer doc.work = kept;
    const p = doc.pages[index];
    const size = fit.size(p, width, height);
    const pixels = work.alloc(u8, size.w * size.h) catch return .failed; // Small: in 32 bits
    const page: Page = .{ .buf = pixels, .width = size.w, .height = size.h, .stride = size.w };
    const device = fit.into(p, size.w, size.h);
    render.draw(doc, work, index, page, device, stand_in) catch |err| {
        // Run out of memory, it may have stopped short of ink it has: not known
        if (err == error.OutOfMemory) return .failed;
    };
    const ink = ink_box(work, page) orelse return .blank;
    const back = device.inverted() orelse return .failed;
    return .{ .ink = margins_of(p.crop, back, ink) };
}

/// The pixels with ink: the first and one past the last column and row.
const Ink = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// Where `page`'s ink is, its edges past specks (`speck_pixels_max`); null for none.
fn ink_box(work: std.mem.Allocator, page: Page) ?Ink {
    assert(page.holds_rows());
    const rows = work.alloc(u32, page.height) catch return whole(page);
    const columns = work.alloc(u32, page.width) catch return whole(page);
    @memset(rows, 0);
    @memset(columns, 0);
    for (0..page.height) |y| {
        const row = page.buf[y * page.stride ..][0..page.width];
        for (row, 0..) |pixel, x| {
            if (pixel >= ink_below) continue;
            rows[y] += 1;
            columns[x] += 1;
        }
    }
    const across = inked(columns) orelse return null;
    const down = inked(rows) orelse return null;
    assert(across[0] < across[1]);
    return .{ .x0 = across[0], .x1 = across[1], .y0 = down[0], .y1 = down[1] };
}

/// The whole page as its ink: when the counts can't be made, nothing is cropped.
fn whole(page: Page) Ink {
    assert(page.width > 0);
    assert(page.height > 0);
    return .{ .x0 = 0, .y0 = 0, .x1 = page.width, .y1 = page.height };
}

/// The first and one past the last of `counts` that's more than a speck, the specks
/// at each end passed over; null when there's no ink at all. A page of specks alone
/// keeps them.
fn inked(counts: []const u32) ?[2]u32 {
    assert(counts.len > 0);
    var any = false;
    for (counts) |c| any = any or c > 0;
    if (!any) return null;
    var first: u32 = 0;
    while (first < counts.len and counts[first] < speck_pixels_max) first += 1;
    var end: u32 = @intCast(counts.len);
    while (end > first and counts[end - 1] < speck_pixels_max) end -= 1;
    if (first < end) return .{ first, end };
    // Only specks: all the ink there is
    first = 0;
    while (counts[first] == 0) first += 1;
    end = @intCast(counts.len);
    while (counts[end - 1] == 0) end -= 1;
    assert(first < end);
    return .{ first, end };
}

/// The margins crop box `crop` leaves round `ink`, its pixels taken back to the page's
/// units by `back`.
fn margins_of(crop: pdf_document.Box, back: Matrix, ink: Ink) Margins {
    assert(ink.x0 < ink.x1);
    assert(ink.y0 < ink.y1);
    const corners = [4][2]f32{
        back.apply(@floatFromInt(ink.x0), @floatFromInt(ink.y0)),
        back.apply(@floatFromInt(ink.x1), @floatFromInt(ink.y0)),
        back.apply(@floatFromInt(ink.x0), @floatFromInt(ink.y1)),
        back.apply(@floatFromInt(ink.x1), @floatFromInt(ink.y1)),
    };
    var low = corners[0];
    var high = corners[0];
    for (corners[1..]) |c| {
        low = .{ @min(low[0], c[0]), @min(low[1], c[1]) };
        high = .{ @max(high[0], c[0]), @max(high[1], c[1]) };
    }
    const x0 = @min(crop.x0, crop.x1);
    const y0 = @min(crop.y0, crop.y1);
    const w = crop.width();
    const h = crop.height();
    if (!(w > 0 and h > 0)) return .{}; // A page of no size: nothing to crop
    return .{
        .left = share(low[0] - x0, w),
        .bottom = share(low[1] - y0, h),
        .right = share(x0 + w - high[0], w),
        .top = share(y0 + h - high[1], h),
    };
}

/// `part` of `length` as a margin: never below none, and never all of it, as the other
/// side's margin and the ink between need room.
fn share(part: f32, length: f32) f32 {
    assert(length > 0);
    return std.math.clamp(part / length, 0, margin_share_max);
}

/// The median of `values` (sorted in place): what the book's pages mostly leave.
pub fn median(values: []f32) f32 {
    assert(values.len > 0);
    std.mem.sort(f32, values, {}, std.sort.asc(f32));
    return values[values.len / 2];
}

/// The page of `count` measured `k`th, spread evenly through a book of `pages`.
pub fn sample_page(k: u32, count: u32, pages: u32) u32 {
    assert(count > 0);
    assert(count <= pages);
    assert(k < count);
    // Each from the middle of its share of the book, so the first page, often a cover,
    // is only measured in a short book
    const page: u32 = @intCast((@as(u64, 2 * k + 1) * pages) / (2 * count));
    assert(page < pages);
    return page;
}

test "a page's margins are what its ink leaves bare, as shares of its box" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var doc = try pdf_document.Document.open(alloc, @embedFile("../testdata/pages.pdf"), "");
    // Drawn without a face for its text, the page's ink is its gray box alone: from 30
    // to 270 across its 300, and 40 to 60 up its 400
    const m = switch (measure(&doc, alloc, 0, 300, 400, null)) {
        .ink => |m| m,
        .blank, .failed => return error.NoInk,
    };
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), m.left, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), m.right, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), m.bottom, 0.01);
    try std.testing.expectEqual(margin_share_max, m.top); // Most of it, but never all
    const cut = m.cropped(doc.pages[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 240), cut.crop.width(), 1);
}

test "the book's box slides to take in a page's ink, and grows only for more ink" {
    const book: Margins = .{ .left = 0.1, .right = 0.1, .bottom = 0.1, .top = 0.1 };
    const slack = 0.01;
    // Ink a hair past the box: as the book's
    const hair: Margins = .{ .left = 0.095, .right = 0.2, .bottom = 0.2, .top = 0.2 };
    try std.testing.expectEqual(book, shown(book, .{ .ink = hair }, slack));
    // A verso page's text block further left: the box slid, its size the same
    const left: Margins = .{ .left = 0.05, .right = 0.15, .bottom = 0.1, .top = 0.1 };
    const verso = shown(book, .{ .ink = left }, slack);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), verso.left, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.15), verso.right, 0.0001);
    // A full-bleed cover: grown to all of it
    try std.testing.expectEqual(Margins{}, shown(book, .{ .ink = .{} }, slack));
    try std.testing.expectEqual(book, shown(book, .blank, slack));
    try std.testing.expectEqual(Margins{}, shown(book, .failed, slack));
}

test "a speck at the ink's edge is passed over, a page of specks kept" {
    const counts = [_]u32{ 0, 1, 0, 0, 9, 12, 8, 0, 2, 0 };
    try std.testing.expectEqual([2]u32{ 4, 7 }, inked(&counts).?);
    const specks = [_]u32{ 0, 1, 0, 2, 0 };
    try std.testing.expectEqual([2]u32{ 1, 4 }, inked(&specks).?);
    try std.testing.expect(inked(&[_]u32{ 0, 0 }) == null);
}

test "a book's margins are its pages' median, and spread through it" {
    var values = [_]f32{ 0.3, 0, 0.1, 0.12, 0.11 };
    try std.testing.expectEqual(@as(f32, 0.11), median(&values));
    try std.testing.expectEqual(@as(u32, 0), sample_page(0, 1, 1));
    try std.testing.expectEqual(@as(u32, 50), sample_page(0, 1, 100));
    try std.testing.expectEqual(@as(u32, 95), sample_page(9, 10, 100));
}
