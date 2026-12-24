//! An open PDF's page drawn for the reader: shown by its view (render/view.zig), in
//! what a page takes to draw, the pages budget, which a book laid out by its file never
//! lays out with, then its words found where they're drawn, for taps and highlights.
//! The page the book was left on, saved as shown (shown_store.zig), is put back as it
//! was when the book opens again, not drawn.
const std = @import("std");
const assert = std.debug.assert;
const Box = @import("../../pdf/matrix.zig").Box;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.pdf_view);
const pdf_text = @import("../../pdf/text.zig");
const book_model = @import("../../model/book.zig");
const layout_text = @import("../../layout/text.zig");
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

/// A page drawn by the worker (sys/worker.zig), beside the event loop: what `draw`
/// takes, lent to it alone until it's taken back. The view, `budget` and the screen's
/// decoders the view decodes in (gfx/decoder_memory.zig) its own meanwhile, and what it
/// draws into (`page`, `hits`), its poster leaving them be, and `marks` unchanged.
pub const Job = struct {
    view: *View,
    budget: *memory.Budget,
    index: u32,
    page: Page,
    saved: ?shown_store.Shown,
    hits: *layout_text.Hits,
    marks: []const book_model.Mark,
    underline: layout_text.Underline,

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

/// Draws page `index` into `page`, the view's area its top rows (pdf_place.zig), in
/// `budget`, the pages budget, or puts it there as `saved` holds it when that's this
/// page (shown_store.zig): its words found by where they're drawn into `hits`, those
/// `marks` highlight underlined as `underline` says, as on a book's own pages.
pub fn draw(
    view: *View,
    budget: *memory.Budget,
    index: u32,
    page: Page,
    saved: ?shown_store.Shown,
    hits: *layout_text.Hits,
    marks: []const book_model.Mark,
    underline: layout_text.Underline,
) void {
    assert(index < view.doc.pages.len);
    assert(view.area.height <= page.height);
    hits.clear();
    const placing = put_saved(view, budget, index, page, saved) orelse
        shown_now(view, budget, index, page) orelse return; // Nothing drawn: no words to hold
    const work = budget.allocator();
    place_words(view, work, index, placing, page, hits, marks, underline) catch |err| {
        // Drawn all the same: only its words can't be held or highlighted
        log.info("pdf: page {d} words not found: {s}", .{ index + 1, @errorName(err) });
    };
}

/// Page `index` drawn into `page` by the view, in `budget`, and where: null when
/// nothing of it is on the screen.
fn shown_now(view: *View, budget: *memory.Budget, index: u32, page: Page) ?Placing {
    assert(index < view.doc.pages.len);
    const showing = view.show(budget, index, page);
    const held = showing.held orelse return null;
    const drawn = showing.drawn.? catch |err| drawn: {
        // A page that can't be drawn whole shows as far as it got: the rest of the
        // book still opens, its words read again
        log.info("pdf: page {d} not drawn whole: {s}", .{ index + 1, @errorName(err) });
        break :drawn null;
    };
    assert(held.x0 < held.x1);
    return .{ .device = showing.device, .held = held, .drawn = drawn };
}

/// Page `index` put into `page` as `saved` holds it, the view's placing worked out in
/// `budget` for its words: null when `saved` is none, another page's or doesn't
/// unpack, or nothing of the page is on the screen, to be drawn instead.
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
    const held = placed.held.?; // As `put` gives it
    assert(held.x0 < held.x1);
    return .{ .device = placed.device, .held = held, .drawn = null }; // Its words read again
}

/// How a page was drawn, for its words: by `device` within `held`, its characters
/// collected as it was, null when it wasn't drawn whole.
const Placing = struct {
    device: Matrix,
    held: Held,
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
            .box_is_line = false, // Its font's size: a letter's tail may reach past it
        };
        if (marked(marks, word)) draw_underline(page, box, underline);
        hits.add_word(word);
    }
    assert(hits.word_count <= count);
}

/// The pixels word `word` covers, `device` taking it there, within `held`: null when
/// none of it is drawn there.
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
    // A NaN or a word outside what's drawn: not found by a tap
    if (!(x0 < x1 and y0 < y1)) return null;
    // Within what's held, so on the screen: never at a negative place
    const left: u32 = @intFromFloat(x0);
    const top: u32 = @intFromFloat(y0);
    const right: u32 = @intFromFloat(x1);
    const bottom: u32 = @intFromFloat(y1);
    if (right <= left or bottom <= top) return null; // Less than a pixel
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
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
fn draw_underline(page: Page, box: style.Rect, underline: layout_text.Underline) void {
    assert(box.w > 0);
    assert(box.h > 0);
    const rows = @min(box.h, underline.thick_px);
    page.fill_rect(box.x, box.y + box.h - rows, box.w, rows, style.black);
}

/// The area a test's page is shown in: of no device in particular, so every layout's
/// tests agree.
const test_area: render_view.Area = .{ .width = 300, .height = 400, .side = 8, .top = 24 };

/// What a test's page is drawn by, as the reader draws it: the testing allocator its
/// decoders' memory, as large a workspace as the app's, and the reading underline.
const test_decoders: workspace.Memory = .{
    .parent = std.testing.allocator,
    .limit = workspace.bytes_max,
};
const test_underline: layout_text.Underline = .{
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
    @memset(ink, null); // None from its text: its box found from its pages drawn
    const faces: stand_in_faces.Faces = .{ .cjk = null };
    var view = try View.open(alloc, test_decoders, doc, faces, ink, null, test_area, &budget);
    var drawn: [2]struct { pixels: []u8, hits: *layout_text.Hits } = undefined;
    for ([_]worker.Runs{ .beside, .in_turn }, &drawn) |runs, *d| {
        var w: worker.Worker = .{ .runs = runs };
        try w.start();
        defer w.stop();
        d.pixels = try alloc.alloc(u8, test_area.width * test_area.height);
        d.hits = try alloc.create(layout_text.Hits);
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
    try std.testing.expect(drawn[0].hits.word_count > 0); // Its words found, as in turn
    try std.testing.expectEqual(drawn[1].hits.word_count, drawn[0].hits.word_count);
}
