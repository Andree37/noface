//! Laying out a whole book into pages. Kept apart from the rest of the reader because
//! saved page breaks are only valid for this code: a change that moves them raises
//! page_store's `layout_version` (a scenario says when).
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../../app.zig");
const book_model = @import("../../model/book.zig");
const check = @import("../../base/check.zig");
const text = @import("../../layout/text.zig");
const hyphen = @import("../../layout/hyphen.zig");

/// What's laid out: a book's paragraphs, and the hyphenation of its language, or none
/// to break only at spaces and dashes. Both the open book's: the App's layout holds
/// neither.
pub const Text = struct {
    paragraphs: []const book_model.Paragraph,
    hyphenator: ?*const hyphen.Hyphenator,
};

/// The most pages a book may have: page indexes and counts are u32.
const book_pages_max = std.math.maxInt(u32);

/// Lays out the whole book so going backwards is exact.
pub fn book(a: *app.App, alloc: std.mem.Allocator, book_text: Text) ![]const book_model.Pos {
    assert(book_text.paragraphs.len > 0); // Parsing refuses a book without any
    var pages: std.ArrayList(book_model.Pos) = .empty;
    const rest = try run(a, alloc, book_text, .{}, null, &pages, book_pages_max);
    // With no stop and no page limit worth the name, only the book's end stops it
    assert(rest == null);
    assert(std.meta.eql(pages.items[0], book_model.Pos{})); // A book's first page starts it
    return pages.items;
}

/// Lays out up to `pages_max` pages from `from`, adding where each starts to `out`. A
/// page breaks at `stop` if it's reached. Returns where to carry on, or null once the
/// book or the stop is reached.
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
    var layout = a.layout;
    layout.hyphenator = book_text.hyphenator;
    layout.stop = stop;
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
        // A page that fits nothing would repeat forever; layout always places something.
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

/// A first open, laid out a little at a time so the reader's page shows at once.
/// Pages start at the reader's place and run forward; the pages before it follow,
/// with a break forced at that place so nothing already shown moves. While it runs,
/// `pages()` is the forward part alone, so page indexes count from the reader's place.
pub const Progressive = struct {
    alloc: std.mem.Allocator,
    book_text: Text,
    anchor: book_model.Pos,
    forward: std.ArrayList(book_model.Pos) = .empty, // From the place on: never empty
    before: std.ArrayList(book_model.Pos) = .empty, // From the book's start to the place
    phase: Phase,

    /// Where the layout carries on: forward from the place first, so turning on never
    /// waits, then the pages before it, then nothing.
    const Phase = union(enum) { forward: book_model.Pos, before: book_model.Pos, done };

    /// Pages laid out at the start: the reader's page and a few to turn to.
    const first_pages = 4;
    /// Pages per step, so a tap waits no longer than a step: measured at 18 to 21 ms
    /// on a Paperwhite 12 (ReleaseSafe), a page taking as long in a novel as in a book
    /// with pictures, as pictures are only measured here, never decoded.
    pub const step_pages = 50;

    comptime {
        assert(first_pages > 0);
        assert(step_pages >= first_pages);
    }

    /// The first few pages from `anchor`, or null when there's nothing to show from it:
    /// the book ends there, or nothing after it puts ink on a page (past its last
    /// word, as a place saved outside this layout may be), where a page from it would
    /// be blank. The book is then laid out whole, and opens at the page holding it,
    /// its last (`book`).
    pub fn start(
        a: *app.App,
        alloc: std.mem.Allocator,
        book_text: Text,
        anchor: book_model.Pos,
    ) !?Progressive {
        assert(anchor.para <= book_text.paragraphs.len);
        if (!book_model.inked_after(book_text.paragraphs, anchor)) return null;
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

    /// What follows a forward step that left off at `rest`: more forward, or the
    /// pages before the place, or nothing when the place is the book's start.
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

    /// Lays out one step: forward first, so turning on never waits, then before.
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

    /// The pages so far: the forward part while running, the whole book once done.
    pub fn pages(p: *const Progressive) []const book_model.Pos {
        assert(std.meta.eql(p.forward.items[0], p.anchor));
        return p.forward.items;
    }

    /// The whole book's pages as they'd fall with no break forced at the reader's
    /// place: what's saved, so a later open shows none of this one's forced break.
    /// `whole`'s last page before the place laid out afresh, page by page, until one
    /// starts where a page after the place does; those then as they were. In `alloc`;
    /// `whole` itself when nothing was before the place.
    pub fn unforced(
        p: *const Progressive,
        a: *app.App,
        whole: []const book_model.Pos,
        before: u32,
    ) ![]const book_model.Pos {
        assert(before < whole.len);
        if (before == 0) return whole; // The place is the book's start: nothing forced
        const forward = whole[before..];
        var out: std.ArrayList(book_model.Pos) = .empty;
        try out.appendSlice(p.alloc, whole[0 .. before - 1]);
        var position = whole[before - 1];
        var at: u32 = 0; // The first page after the place not yet passed
        // Bounded: each page moves on (run checks it), and the book ends
        for (0..whole.len + 1) |_| {
            const next = try run(a, p.alloc, p.book_text, position, null, &out, 1) orelse
                return out.items; // The book ended first: every page is laid out
            while (at < forward.len and forward[at].is_before(next)) at += 1;
            if (at < forward.len and std.meta.eql(forward[at], next)) {
                try out.appendSlice(p.alloc, forward[at..]); // Met: the rest as they were
                assert(std.meta.eql(out.items[0], book_model.Pos{}));
                return out.items;
            }
            position = next;
        }
        return error.PagesNeverMet; // More pages than the book has: a layout fault
    }

    /// The whole book's pages, once done, and how many come before the reader's place.
    pub fn joined(p: *Progressive) !struct { pages: []const book_model.Pos, before: u32 } {
        check.that(p.done(), "joined only once laid out");
        const count_before = p.before.items.len;
        try p.before.appendSlice(p.alloc, p.forward.items);
        assert(std.meta.eql(p.before.items[0], book_model.Pos{})); // The book's start
        assert(p.before.items.len == count_before + p.forward.items.len);
        return .{ .pages = p.before.items, .before = @intCast(count_before) };
    }
};
