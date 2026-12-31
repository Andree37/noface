//! An open book's pages, by its kind: one noface lays out (`Flowing`), or one laid out by
//! its file (`Fixed`, a PDF), a page a paragraph. What's derived of the book and not yet
//! saved is kept here alone, till the reader stops (`save`).
const std = @import("std");
const assert = std.debug.assert;
const book_model = @import("../../model/book.zig");
const page_ink = @import("../../model/page_ink.zig");
const page_store = @import("page_store.zig");
const fixed_store = @import("fixed_store.zig");
const shown_store = @import("shown_store.zig");
const memory = @import("../../base/memory.zig");
const paginate = @import("paginate.zig");
const render_view = @import("../../render/view.zig");
const Words = @import("words.zig").Words;
const file = @import("../../sys/file.zig");
const calls = @import("../../sys/calls.zig");
const test_paths = @import("../../sys/test_paths.zig");

/// Page breaks laid out or used and not yet saved, and the key they're saved under: the
/// book's and the settings' they were laid out with.
pub const Unsaved = struct { key: u64, breaks: page_store.Use };

/// What only a book of its kind has.
pub const Kind = union(enum) { flowing: Flowing, fixed: Fixed };

/// A book noface lays out: an EPUB, or one of the device's own.
pub const Flowing = struct {
    /// Where its page breaks are saved.
    pages_path: [:0]const u8,
    /// Its file's print (formats.zig `print`), which they're kept under.
    book_print: u64,
    /// A first open's layout, still running in idle moments: pages count from the reader's
    /// place until it's done.
    progress: ?*paginate.Progressive = null,
    /// Page breaks laid out or used while the book is open and not yet saved.
    unsaved: ?Unsaved = null,

    /// Saves the page breaks laid out or used since they were last saved, if any, with the
    /// book's `words`, encoded in `alloc`.
    fn save(f: *Flowing, alloc: std.mem.Allocator, words: Words) void {
        const unsaved = f.unsaved orelse return;
        switch (unsaved.breaks) {
            .laid_out => |pages| {
                assert(pages.len > 0);
                assert(std.meta.eql(pages[0], book_model.Pos{}));
            },
            .reused => {},
        }
        const book = page_store.book_key(f.book_print);
        page_store.save(alloc, f.pages_path, book, unsaved.key, unsaved.breaks, words);
        f.unsaved = null;
    }
};

/// A book laid out by its file (a PDF): its pages drawn by the page renderer through its
/// view, never laid out by noface.
pub const Fixed = struct {
    view: *render_view.View,
    /// Where what its pages were read to hold is saved, and how much of it is: null for a
    /// book opened with a password.
    store: ?fixed_store.Store,
    /// Its pages' ink as their text lays it out, in the book's memory, saved with it.
    ink: []const ?page_ink.Shape,
    /// Where the page it's left on is saved as shown: null for a book opened with a
    /// password.
    shown_at: ?shown_store.Store,
    /// The page it was left on last, as saved, in the book's memory: put back, not drawn,
    /// when it's shown.
    shown: ?shown_store.Shown,

    /// Saves its pages' text, ink and measures, encoded in `alloc`, when the saved file
    /// holds less: none yet, or fewer pages measured.
    fn save(f: *Fixed, alloc: std.mem.Allocator, paragraphs: []const book_model.Paragraph) void {
        const store = if (f.store) |*s| s else return;
        assert(f.ink.len == paragraphs.len);
        assert(f.view.measured.len == paragraphs.len);
        const stand_in = f.view.fonts.stand_in_drawn;
        fixed_store.save(store, alloc, paragraphs, f.ink, f.view.measured, stand_in);
    }

    /// Saves page `index`, the one it's left on, as its view shows it on a page `size` big,
    /// drawn in `budget` and packed in `alloc`, when the saved page is another.
    pub fn save_shown(
        f: *Fixed,
        alloc: std.mem.Allocator,
        budget: *memory.Budget,
        index: u32,
        size: shown_store.Size,
    ) void {
        assert(index < f.view.doc.pages.len);
        assert(size.width == f.view.area.width);
        const store = if (f.shown_at) |*s| s else return;
        shown_store.save(store, alloc, f.view, budget, index, size);
    }
};

pub const Pagination = struct {
    pages: []const book_model.Pos,
    kind: Kind,

    /// A first open's layout still running, for a book that has one.
    pub fn progress(p: *const Pagination) ?*paginate.Progressive {
        assert(p.pages.len > 0);
        return switch (p.kind) {
            .flowing => |f| f.progress,
            .fixed => null,
        };
    }

    /// The layout of a book noface lays out.
    pub fn flowing(p: *Pagination) *Flowing {
        assert(p.kind == .flowing);
        assert(p.pages.len > 0);
        return &p.kind.flowing;
    }

    /// Where page `index` ends: the next page's start, or null on the last page.
    pub fn page_end(p: *const Pagination, index: u32) ?book_model.Pos {
        assert(index < p.pages.len);
        if (index + 1 >= p.pages.len) return null;
        const end = p.pages[index + 1];
        assert(p.pages[index].is_before(end));
        return end;
    }

    /// Saves what's derived of the book and not saved yet: page breaks, with `words`, or a fixed
    /// book's text, ink and measures. None of it is lost to a crash: it's worked out again.
    pub fn save(
        p: *Pagination,
        alloc: std.mem.Allocator,
        paragraphs: []const book_model.Paragraph,
        words: Words,
    ) void {
        assert(p.pages.len > 0);
        assert(words.before.len == paragraphs.len + 1);
        switch (p.kind) {
            .flowing => |*f| f.save(alloc, words),
            .fixed => |*f| f.save(alloc, paragraphs),
        }
    }
};

test "a flowing book's breaks are saved once where the reader stops" {
    const alloc = std.testing.allocator;
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "pagination-test");
    defer _ = calls.unlink(path);
    const paragraphs = [_]book_model.Paragraph{ .{ .text = "one two" }, .{ .text = "three" } };
    const words: Words = .{ .before = &.{ 0, 2, 3 } };
    const pages = [_]book_model.Pos{ .{}, .{ .para = 1 } };
    var flowing: Pagination = .{ .pages = &pages, .kind = .{ .flowing = .{
        .pages_path = path,
        .book_print = 1,
        .unsaved = .{ .key = 2, .breaks = .{ .laid_out = &pages } },
    } } };
    try std.testing.expectEqual(@as(?*paginate.Progressive, null), flowing.progress());
    flowing.save(alloc, &paragraphs, words);
    try std.testing.expect(file.exists(path));
    try std.testing.expectEqual(@as(?Unsaved, null), flowing.kind.flowing.unsaved);
    _ = calls.unlink(path);
    flowing.save(alloc, &paragraphs, words);
    try std.testing.expect(!file.exists(path));
}

test "a PDF opened with a password has no layout running and nothing to save" {
    const alloc = std.testing.allocator;
    const paragraphs = [_]book_model.Paragraph{ .{ .text = "one two" }, .{ .text = "three" } };
    const words: Words = .{ .before = &.{ 0, 2, 3 } };
    const pages = [_]book_model.Pos{ .{}, .{ .para = 1 } };
    const never_read: *render_view.View = undefined;
    var fixed: Pagination = .{ .pages = &pages, .kind = .{ .fixed = .{
        .view = never_read,
        .store = null,
        .ink = &.{},
        .shown_at = null,
        .shown = null,
    } } };
    try std.testing.expectEqual(@as(?*paginate.Progressive, null), fixed.progress());
    fixed.save(alloc, &paragraphs, words);
}
