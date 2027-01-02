//! An open PDF's page drawn for the reader, by its view (render/view.zig) in the pages
//! budget, or put back as it was last shown (shown_store.zig), then its words found where
//! they're drawn, for taps and highlights.
const std = @import("std");
const assert = std.debug.assert;
const Box = @import("../../pdf/matrix.zig").Box;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.pdf_view);
const pdf_text = @import("../../pdf/text.zig");
const book_model = @import("../../model/book.zig");
const hits_mod = @import("../../layout/hits.zig");
const lines = @import("../../layout/lines.zig");
const render_view = @import("../../render/view.zig");
const Page = @import("../../gfx/page.zig").Page;
const style = @import("../../ui/style.zig");
const Matrix = @import("../../pdf/matrix.zig").Matrix;
const memory = @import("../../base/memory.zig");
const shown_store = @import("shown_store.zig");
const worker = @import("../../sys/worker.zig");
const workspace = @import("../../gfx/workspace.zig");
const pdf_document = @import("../../pdf/document.zig");
const page_ink = @import("../../model/page_ink.zig");
const stand_in_faces = @import("../../render/stand_in.zig");
const Held = render_view.Held;
const View = render_view.View;

/// A page drawn by the worker (sys/worker.zig), beside the event loop: what `draw` takes,
/// lent to it alone until it's taken back, and `marks`, unchanged meanwhile.
pub const Job = struct {
    view: *View,
    budget: *memory.Budget,
    index: u32,
    page: Page,
    saved: ?shown_store.Shown,
    hits: *hits_mod.Hits,
    marks: []const book_model.Mark,
    underline: lines.Underline,

    pub fn job(j: *Job) worker.Job {
        assert(j.index < j.view.doc.pages.len);
        return .{ .context = j, .run = run };
    }

    /// Draws the page, on the worker's thread where it runs beside.
    fn run(context: *anyopaque) void {
        const j: *Job = @ptrCast(@alignCast(context));
        draw(j.view, j.budget, j.index, j.page, j.saved, j.hits, j.marks, j.underline);
    }
};

/// Draws page `index` into the top rows of `page`, or puts it there as `saved` holds it: its
/// words into `hits`, those `marks` highlight underlined. Without its words, it still shows.
pub fn draw(
    view: *View,
    budget: *memory.Budget,
    index: u32,
    page: Page,
    saved: ?shown_store.Shown,
    hits: *hits_mod.Hits,
    marks: []const book_model.Mark,
    underline: lines.Underline,
) void {
    assert(index < view.doc.pages.len);
    assert(view.area.height <= page.height);
    hits.clear();
    const placing = put_saved(view, budget, index, page, saved) orelse
        shown_now(view, budget, index, page) orelse return;
    const work = budget.allocator();
    place_words(view, work, index, placing, page, hits, marks, underline) catch |err| {
        log.info("pdf: page {d} words not found: {s}", .{ index + 1, @errorName(err) });
    };
}

/// Page `index` drawn into `page` by the view, in `budget`, as far as it could be, and
/// where: null when nothing of it is on the screen.
fn shown_now(view: *View, budget: *memory.Budget, index: u32, page: Page) ?Placing {
    assert(index < view.doc.pages.len);
    const showing = view.show(budget, index, page);
    const held = showing.held orelse return null;
    const drawn = showing.drawn.? catch |err| drawn: {
        log.info("pdf: page {d} not drawn whole: {s}", .{ index + 1, @errorName(err) });
        break :drawn null;
    };
    assert(held.x0 < held.x1);
    return .{ .device = showing.device, .held = held, .drawn = drawn };
}

/// Page `index` put into `page` as `saved` holds it, and where: null when `saved` is none,
/// or isn't this page as it's placed now, for it to be drawn.
fn put_saved(
    view: *View,
    budget: *memory.Budget,
    index: u32,
    page: Page,
    saved: ?shown_store.Shown,
) ?Placing {
    assert(index < view.doc.pages.len);
    const shown = saved orelse return null;
    const placed = shown_store.put(shown, view, budget, index, page) orelse return null;
    const held = placed.held.?;
    assert(held.x0 < held.x1);
    return .{ .device = placed.device, .held = held, .drawn = null };
}

/// How a page was drawn, for its words: by `device` within `held`, its characters as
/// collected meanwhile, or null for them to be read again.
const Placing = struct {
    device: Matrix,
    held: Held,
    drawn: ?[]const pdf_text.Char,
};

/// Page `index`'s words put into `hits` where `how` drew them, those within what's held,
/// and those `marks` highlight underlined across their foot.
fn place_words(
    view: *View,
    work: std.mem.Allocator,
    index: u32,
    how: Placing,
    page: Page,
    hits: *hits_mod.Hits,
    marks: []const book_model.Mark,
    underline: lines.Underline,
) !void {
    assert(hits.word_count == 0);
    assert(how.held.x0 < how.held.x1);
    const chars = how.drawn orelse try pdf_text.chars(&view.doc, work, view.doc.pages[index]);
    const device = how.device;
    const found = try work.alloc(pdf_text.Word, hits.words.len);
    const count = pdf_text.words(chars, found);
    for (found[0..count]) |found_word| {
        const box = on_screen(device, found_word, how.held) orelse continue;
        const word: book_model.Word = .{
            .x = @intCast(box.x),
            .y = @intCast(box.y),
            .w = @intCast(box.w),
            .h = @intCast(box.h),
            .para = index,
            .start = found_word.start,
            .end = found_word.end,
            .box_is_line = false,
        };
        if (lines.any_marked(marks, index, word.start, word.end)) {
            underline.draw_in(page, &word);
        }
        hits.add_word(word);
    }
    assert(hits.word_count <= count);
}

/// The pixels word `word` covers, `device` taking it there, within `held`: null when it
/// covers none, or its place isn't a number.
fn on_screen(device: Matrix, word: pdf_text.Word, held: Held) ?style.Rect {
    assert(held.x0 < held.x1);
    assert(held.y0 < held.y1);
    const page_box: Box = .{
        .x0 = word.x0,
        .y0 = word.y0,
        .x1 = word.x1,
        .y1 = word.y1,
    };
    const bounds = device.bounds(page_box);
    const x0 = @max(bounds.x0, @as(f32, @floatFromInt(held.x0)));
    const y0 = @max(bounds.y0, @as(f32, @floatFromInt(held.y0)));
    const x1 = @min(bounds.x1, @as(f32, @floatFromInt(held.x1)));
    const y1 = @min(bounds.y1, @as(f32, @floatFromInt(held.y1)));
    const covers_some = x0 < x1 and y0 < y1;
    if (!covers_some) return null;
    const left: u32 = @intFromFloat(x0);
    const top: u32 = @intFromFloat(y0);
    const right: u32 = @intFromFloat(x1);
    const bottom: u32 = @intFromFloat(y1);
    const less_than_a_pixel = right <= left or bottom <= top;
    if (less_than_a_pixel) return null;
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
}

/// The area a test's page is shown in, no device's, so every layout's tests agree.
const test_area: render_view.Area = .{ .width = 300, .height = 400, .side = 8, .top = 24 };

/// What a test's page is drawn by, as the reader draws it: decoders with as large a
/// workspace as the app's, and the reading underline.
const test_decoders: workspace.Memory = .{
    .parent = std.testing.allocator,
    .limit = workspace.bytes_max,
};
const test_underline: lines.Underline = .{
    .thick_px = style.reading.underline_thick,
    .above_foot_px = style.reading.underline_above_foot,
};

test "a page drawn by the worker beside the event loop is the page drawn in turn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var region = try memory.Region.reserve("pdf view test", .bump, 8 << 20);
    defer region.release();
    var budget: memory.Budget = .{ .name = "pdf view test", .region = &region, .limit = 8 << 20 };
    const doc = try pdf_document.Document.open(alloc, @embedFile("../../testdata/pages.pdf"), "");
    const ink = try alloc.alloc(?page_ink.Shape, doc.pages.len);
    @memset(ink, null);
    const faces: stand_in_faces.Faces = .{ .cjk = null };
    var view = try View.open(alloc, test_decoders, doc, faces, ink, null, test_area, &budget);
    var drawn: [2]struct { pixels: []u8, hits: *hits_mod.Hits } = undefined;
    for ([_]worker.Runs{ .beside, .in_turn }, &drawn) |runs, *d| {
        var w: worker.Worker = .{ .runs = runs };
        try w.start();
        defer w.stop();
        d.pixels = try alloc.alloc(u8, test_area.width * test_area.height);
        d.hits = try alloc.create(hits_mod.Hits);
        d.hits.* = .{};
        var job: Job = .{
            .view = &view,
            .budget = &budget,
            .index = 0,
            .page = .{
                .buf = d.pixels,
                .width = test_area.width,
                .height = test_area.height,
                .stride = test_area.width,
            },
            .saved = null,
            .hits = d.hits,
            .marks = &.{},
            .underline = test_underline,
        };
        w.post(job.job());
        w.finish();
    }
    try std.testing.expectEqualSlices(u8, drawn[1].pixels, drawn[0].pixels);
    try std.testing.expect(drawn[0].hits.word_count > 0);
    try std.testing.expectEqual(drawn[1].hits.word_count, drawn[0].hits.word_count);
}
