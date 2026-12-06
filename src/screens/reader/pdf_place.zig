//! Where the reader puts a PDF's page on the screen: the area above the footer, the
//! paper kept round a page, the matrix fitting the page's shown part inside it, and the
//! pixels the page may draw on. Pure functions of the screen's size and the settings,
//! with no view or document of their own, so the reader's view (pdf_view.zig), the PDF
//! benchmark (tools/pdf_bench.zig) and the conformance tool (tools/conformance/
//! pdf_suite.zig) place a page the one way: what those two measure is what the reader
//! draws.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../../pdf/document.zig");
const render = @import("../../render/page.zig");
const fit = @import("../../render/fit.zig");
const crop = @import("../../render/crop.zig");
const page_ink = @import("../../model/page_ink.zig");
const memory = @import("../../base/memory.zig");
const settings_model = @import("../../model/settings.zig");
const Page = @import("../../gfx/page.zig").Page;
const style = @import("../../ui/style.zig");
const session = @import("session.zig");
const Matrix = render.Matrix;

/// The part of the screen a page is drawn in: its whole width, and its rows above the
/// footer.
pub const Area = struct {
    width: u32,
    height: u32,

    /// The area on a screen `width` by `height`, above the reader's footer.
    pub fn of_screen(width: u32, height: u32) Area {
        assert(height > session.footer_height_px);
        assert(width > 0);
        return .{ .width = width, .height = height - session.footer_height_px };
    }

    /// The area as a page is measured in (crop.measure): shrunk, a pixel at least each
    /// way.
    pub fn measured(area: Area) Area {
        assert(area.width > 0);
        assert(area.height > 0);
        return .{
            .width = @max(1, area.width / crop.measure_shrink),
            .height = @max(1, area.height / crop.measure_shrink),
        };
    }
};

/// The paper kept at a page's sides and foot: the narrowest of a book's margins.
pub fn paper_side() u32 {
    const side: u32 = @intCast(settings_model.margins[0]);
    assert(side > 0);
    return side;
}

/// The area a page is fitted in within `area` (`placed`), and the paper kept round it,
/// as crop.shown takes them.
pub fn crop_area(area: Area) crop.Area {
    const side = paper_side();
    const top: u32 = style.reading.top;
    assert(area.width > 2 * side);
    assert(area.height > top + side);
    return .{
        .width = @floatFromInt(area.width - 2 * side),
        .height = @floatFromInt(area.height - top - side),
        .side = @floatFromInt(side),
    };
}

/// The matrix drawing `shown` (its crop box cut to the margins kept) fitted within
/// `area`, paper kept round it as round a book's text: the narrowest of a book's
/// margins at its sides and foot, and room for the clock over it.
pub fn placed(shown: pdf_document.Page, area: Area) Matrix {
    const side = paper_side();
    const top: u32 = style.reading.top;
    assert(area.width > 2 * side);
    assert(area.height > top + side);
    const inside = fit.into(shown, area.width - 2 * side, area.height - top - side);
    const moved: Matrix = .{ .e = @floatFromInt(side), .f = @floatFromInt(top) };
    return inside.then(moved);
}

/// The pixels a page may draw on: a rectangle of the screen, from its first to one past
/// its last column and row.
pub const Held = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// Where page `p` (its crop box less a band left off), shown cropped as `shown`, may
/// draw: inside its own crop box, as the PDF asks, and inside the paper kept round
/// what's shown, held to `area`; null when that leaves nothing.
pub fn clip(device: Matrix, p: pdf_document.Page, shown: pdf_document.Page, area: Area) ?Held {
    assert(area.width > 0);
    assert(area.height > 0);
    const side: f32 = @floatFromInt(paper_side());
    const own = on_device(device, p.crop);
    const kept = on_device(device, shown.crop);
    const w: f32 = @floatFromInt(area.width);
    const h: f32 = @floatFromInt(area.height);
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
    assert(held.x1 <= area.width);
    assert(held.y1 <= area.height);
    return held;
}

/// The pixels box `b` covers through `device`: its corners' least and most x and y.
// Assertions: arithmetic on the file's own numbers, which may be anything finite.
pub fn on_device(device: Matrix, b: pdf_document.Box) [4]f32 {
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

/// Paper on `page` outside `held`, all of it when nothing is held: inside it, the
/// page renderer draws on white of its own (render.draw).
pub fn fill_around(page: Page, held: ?Held) void {
    const h = held orelse return page.fill_rect(0, 0, page.width, page.height, style.white);
    assert(h.x1 <= page.width);
    assert(h.y1 <= page.height);
    const rows = h.y1 - h.y0;
    page.fill_rect(0, 0, page.width, h.y0, style.white); // Above
    page.fill_rect(0, h.y1, page.width, page.height - h.y1, style.white); // Below
    page.fill_rect(0, h.y0, h.x0, rows, style.white); // Left
    page.fill_rect(h.x1, h.y0, page.width - h.x1, rows, style.white); // Right
}

/// What a page is drawn into, held to `held`: the part of `page` it covers, and
/// `device` moved to start at its corner.
pub const Target = struct { page: Page, device: Matrix };

/// `page`'s part within `held`, and `device` drawing into it.
pub fn target_of(page: Page, held: Held, device: Matrix) Target {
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
pub fn book_from_text(work: *memory.Budget, ink: []const ?page_ink.Shape) !?crop.Book {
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
pub fn book_from_samples(work: *memory.Budget, measured: []const ?crop.Measured) crop.Book {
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
