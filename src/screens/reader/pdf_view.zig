//! An open PDF's page drawn for the reader: shown by its view (render/view.zig), in
//! what a page takes to draw, the pages budget, which a book laid out by its file never
//! lays out with, then its words found where they're drawn, for taps and highlights.
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../../app.zig");
const pdf_document = @import("../../pdf/document.zig");
const pdf_text = @import("../../pdf/text.zig");
const book_model = @import("../../model/book.zig");
const layout_text = @import("../../layout/text.zig");
const render_view = @import("../../render/view.zig");
const Page = @import("../../gfx/page.zig").Page;
const style = @import("../../ui/style.zig");
const Matrix = @import("../../render/page.zig").Matrix;
const Held = render_view.Held;
const View = render_view.View;

/// Draws page `index` into `page`, the view's area its top rows (pdf_place.zig): its
/// words found by where they're drawn into `hits`, those `marks` highlight underlined
/// as `underline` says, as on a book's own pages.
pub fn draw(
    view: *View,
    a: *app.App,
    index: u32,
    page: Page,
    hits: *layout_text.Hits,
    marks: []const book_model.Mark,
    underline: layout_text.Underline,
) void {
    assert(index < view.doc.pages.len);
    assert(view.area.height <= page.height);
    const budget = &a.regions.pages_budget;
    const showing = view.show(budget, index, page);
    hits.clear();
    const held = showing.held orelse return; // Nothing drawn: no words to hold
    const drawn = showing.drawn.? catch |err| drawn: {
        // A page that can't be drawn whole shows as far as it got: the rest of the
        // book still opens, its words read again
        const said = "pdf: page {d} not drawn whole: {s}\n";
        std.debug.print(said, .{ index + 1, @errorName(err) });
        break :drawn null;
    };
    const work = budget.allocator();
    const placing: Placing = .{ .device = showing.device, .held = held, .drawn = drawn };
    place_words(view, work, index, placing, page, hits, marks, underline) catch |err| {
        // Drawn all the same: only its words can't be held or highlighted
        const said = "pdf: page {d} words not found: {s}\n";
        std.debug.print(said, .{ index + 1, @errorName(err) });
    };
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
    const bounds = render_view.on_device(device, page_box);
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
