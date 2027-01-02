//! Laying out a whole book into pages. Kept apart from the rest of the reader, as saved
//! page breaks are only valid for this code: a change that moves them raises page_store's
//! `layout_version`.
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../../app.zig");
const book_model = @import("../../model/book.zig");
const Table = @import("../../model/table.zig").Table;
const check = @import("../../base/check.zig");
const lines = @import("../../layout/lines.zig");
const text = @import("../../layout/text.zig");
const hyphen = @import("../../layout/hyphen.zig");

/// What's laid out, the open book's: its paragraphs and tables, and the hyphenation of its
/// language, or none to break only at spaces and dashes.
pub const Text = struct {
    paragraphs: []const book_model.Paragraph,
    tables: []const Table,
    hyphenator: ?*const hyphen.Hyphenator,

    /// `a`'s layout for it, its page ending at `stop` at the latest.
    pub fn layout(t: *const Text, a: *const app.App, stop: ?book_model.Pos) lines.Layout {
        assert(a.layout.hyphenator == null);
        assert(a.layout.tables.len == 0);
        var own = a.layout;
        own.tables = t.tables;
        own.hyphenator = t.hyphenator;
        own.stop = stop;
        return own;
    }
};

/// The most pages a book may have: page indexes and counts are u32.
const book_pages_max = std.math.maxInt(u32);

/// Lays out the whole book, from its start to its end.
pub fn book(a: *app.App, alloc: std.mem.Allocator, book_text: Text) ![]const book_model.Pos {
    assert(book_text.paragraphs.len > 0);
    var pages: std.ArrayList(book_model.Pos) = .empty;
    const rest = try run(a, alloc, book_text, .{}, null, &pages, book_pages_max);
    assert(rest == null);
    assert(std.meta.eql(pages.items[0], book_model.Pos{}));
    return pages.items;
}

/// Lays out up to `pages_max` pages from `from`, adding where each starts to `out`, the
/// last cut at `stop`. Where to carry on, or null once the book or the stop is reached.
fn run(
    a: *app.App,
    alloc: std.mem.Allocator,
    book_text: Text,
    from: book_model.Pos,
    stop: ?book_model.Pos,
    out: *std.ArrayList(book_model.Pos),
    pages_max: u32,
) !?book_model.Pos {
    assert(pages_max > 0);
    const paragraphs = book_text.paragraphs;
    assert(from.para <= paragraphs.len);
    const geometry = a.display.page(&.{});
    const layout = book_text.layout(a, stop);
    var position = from;
    for (0..pages_max) |_| {
        if (!run_continues(paragraphs, position, stop)) return null;
        try out.append(alloc, position);
        const next = try text.layout_page(
            a.body,
            null,
            geometry,
            paragraphs,
            position,
            &layout,
            null,
        );
        check.thatf(position.is_before(next), "page at {d}:{d} moves forward", .{
            position.para,
            position.byte,
        });
        position = next;
    }
    if (!run_continues(paragraphs, position, stop)) return null;
    return position;
}

/// Whether a page starts at `position`: the book hasn't ended, nor the stop come.
fn run_continues(
    paragraphs: []const book_model.Paragraph,
    position: book_model.Pos,
    stop: ?book_model.Pos,
) bool {
    if (position.para >= paragraphs.len) return false;
    const stop_position = stop orelse return true;
    return position.is_before(stop_position);
}

/// A first open, laid out a little at a time so the reader's page shows at once: from their
/// place on, then the pages before it, a break forced at the place.
pub const Progressive = struct {
    alloc: std.mem.Allocator,
    book_text: Text,
    anchor: book_model.Pos,
    /// From the place on: never empty.
    forward: std.ArrayList(book_model.Pos) = .empty,
    /// From the book's start to the place.
    before: std.ArrayList(book_model.Pos) = .empty,
    phase: Phase,

    /// Where the layout carries on: forward from the place first, so turning on never
    /// waits, then the pages before it, then nothing.
    const Phase = union(enum) { forward: book_model.Pos, before: book_model.Pos, done };

    /// Pages laid out at the start: the reader's page and a few to turn to.
    const first_pages = 4;
    /// Pages per step, which a tap may wait for: about 20 ms on a Paperwhite 12, pictures
    /// being only measured here, never decoded.
    pub const step_pages = 50;

    comptime {
        assert(first_pages > 0);
        assert(step_pages >= first_pages);
    }

    /// The first few pages from the reader's `place`, a table's rows that stay with it whole, or
    /// null when nothing after it has ink: the book is then laid out whole (`book`).
    pub fn start(
        a: *app.App,
        alloc: std.mem.Allocator,
        book_text: Text,
        place: book_model.Pos,
    ) !?Progressive {
        const paragraphs = book_text.paragraphs;
        assert(place.para <= paragraphs.len);
        if (!book_model.inked_after(paragraphs, place)) return null;
        const layout = book_text.layout(a, null);
        const geometry = a.display.page(&.{});
        const anchor = try text.page_start(a.body, geometry, paragraphs, place, &layout);
        var p = Progressive{
            .alloc = alloc,
            .book_text = book_text,
            .anchor = anchor,
            .phase = .done,
        };
        const rest = try run(a, alloc, book_text, anchor, null, &p.forward, first_pages);
        if (p.forward.items.len == 0) return null;
        p.phase = p.after_forward(rest);
        assert(p.forward.items.len <= first_pages);
        assert(std.meta.eql(p.forward.items[0], anchor));
        return p;
    }

    /// What follows a forward step that left off at `rest`: more forward, or the pages
    /// before the place, or nothing when the place is the book's start.
    fn after_forward(p: *const Progressive, rest: ?book_model.Pos) Phase {
        if (rest) |from| return .{ .forward = from };
        if (std.meta.eql(p.anchor, book_model.Pos{})) return .done;
        return .{ .before = .{} };
    }

    pub fn done(p: *const Progressive) bool {
        return p.phase == .done;
    }

    /// Whether every page from the place on is laid out.
    pub fn forward_done(p: *const Progressive) bool {
        return p.phase != .forward;
    }

    /// Lays out one step.
    pub fn step(p: *Progressive, a: *app.App) !void {
        const count_before = p.forward.items.len + p.before.items.len;
        switch (p.phase) {
            .forward => |from| {
                const rest = try run(a, p.alloc, p.book_text, from, null, &p.forward, step_pages);
                p.phase = p.after_forward(rest);
            },
            .before => |from| {
                const stop = p.anchor;
                const rest = try run(a, p.alloc, p.book_text, from, stop, &p.before, step_pages);
                p.phase = if (rest) |at| .{ .before = at } else .done;
            },
            .done => {},
        }
        const count_after = p.forward.items.len + p.before.items.len;
        assert(count_after >= count_before);
        assert(count_after - count_before <= step_pages);
    }

    /// The pages so far, counted from the reader's place: the forward part alone while
    /// running, the whole book once done.
    pub fn pages(p: *const Progressive) []const book_model.Pos {
        assert(std.meta.eql(p.forward.items[0], p.anchor));
        return p.forward.items;
    }

    /// `whole`'s pages as they'd fall with no break forced at the reader's place, to save: laid
    /// out afresh from the last before it until one starts where one of `whole`'s does.
    pub fn unforced(
        p: *const Progressive,
        a: *app.App,
        whole: []const book_model.Pos,
        before: u32,
    ) ![]const book_model.Pos {
        assert(before < whole.len);
        if (before == 0) return whole;
        const forward = whole[before..];
        var out: std.ArrayList(book_model.Pos) = .empty;
        try out.appendSlice(p.alloc, whole[0 .. before - 1]);
        var position = whole[before - 1];
        var at: u32 = 0;
        for (0..whole.len + 1) |_| {
            const next = try run(a, p.alloc, p.book_text, position, null, &out, 1) orelse
                return out.items;
            while (at < forward.len and forward[at].is_before(next)) at += 1;
            const meets = at < forward.len and std.meta.eql(forward[at], next);
            if (meets) {
                try out.appendSlice(p.alloc, forward[at..]);
                assert(std.meta.eql(out.items[0], book_model.Pos{}));
                return out.items;
            }
            position = next;
        }
        return error.PagesNeverMet;
    }

    /// The whole book's pages, once done, and how many come before the reader's place.
    pub fn joined(p: *Progressive) !struct { pages: []const book_model.Pos, before: u32 } {
        check.that(p.done(), "joined only once laid out");
        const count_before = p.before.items.len;
        try p.before.appendSlice(p.alloc, p.forward.items);
        assert(std.meta.eql(p.before.items[0], book_model.Pos{}));
        assert(p.before.items.len == count_before + p.forward.items.len);
        return .{ .pages = p.before.items, .before = @intCast(count_before) };
    }
};
