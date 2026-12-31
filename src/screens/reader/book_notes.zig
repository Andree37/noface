//! An open book's highlights and bookmarks: the lists the reader shows, where they're kept
//! (note_store.zig), and the marks layout shades. Read once as the book opens;
//! highlight.zig and bookmark.zig change them after.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.book_notes);
const book_model = @import("../../model/book.zig");
const bookmarks = @import("../../model/bookmarks.zig");
const catalog = @import("../../model/catalog.zig");
const highlights = @import("../../model/highlights.zig");
const note_store = @import("note_store.zig");

pub const BookNotes = struct {
    /// Where highlights and bookmarks are kept, chosen as the book opens.
    store: note_store.NoteStore = .off,
    highlights: std.ArrayList(highlights.Highlight) = .empty,
    /// The ID of every highlight stored for the book as it opened, those its text couldn't
    /// place too: a new highlight never takes one (`highlights.free_id`).
    stored_highlight_ids: []const []const u8 = &.{},
    bookmarks: std.ArrayList(bookmarks.Bookmark) = .empty,
    /// What layout shades, rebuilt from highlights.
    marks: std.ArrayList(book_model.Mark) = .empty,

    /// Chooses where the book's notes are kept and reads them, placed in its text, all in
    /// `alloc`, the open book's memory. A device keeping none leaves them to noface's own file.
    pub fn load(
        n: *BookNotes,
        alloc: std.mem.Allocator,
        entry: *const catalog.Entry,
        files: note_store.Files,
        paragraphs: []const book_model.Paragraph,
    ) !void {
        assert(n.highlights.items.len == 0);
        assert(n.bookmarks.items.len == 0);
        n.store = try .choose(alloc, entry, files);
        n.store.renumber(paragraphs);
        const highlight_notes = n.store.read(alloc, .highlight) catch |err| switch (err) {
            error.NotKept => kept_here: {
                log.info("notes: the device keeps none, so noface's own file", .{});
                n.store = try .own(alloc, files);
                assert(n.store != .device);
                n.store.renumber(paragraphs);
                break :kept_here try n.store.read(alloc, .highlight);
            },
            else => return err,
        };
        const highlights_read = try highlights.parse(alloc, paragraphs, highlight_notes);
        try n.highlights.appendSlice(alloc, highlights_read);
        const ids = try alloc.alloc([]const u8, highlight_notes.len);
        for (ids, highlight_notes) |*id, note| id.* = try alloc.dupe(u8, note.id);
        n.stored_highlight_ids = ids;
        const bookmark_notes = n.store.read(alloc, .bookmark) catch |err| switch (err) {
            error.NotKept => gone: {
                log.info("notes: the device stopped keeping them, off till the book opens", .{});
                n.store = .unreadable;
                break :gone &.{};
            },
            else => return err,
        };
        const bookmarks_read = try bookmarks.parse(alloc, paragraphs, bookmark_notes);
        try n.bookmarks.appendSlice(alloc, bookmarks_read);
        log.info("{d} bookmarks loaded", .{n.bookmarks.items.len});
        log.info("{d} highlights loaded", .{n.highlights.items.len});
    }

    /// Rebuilds the marks layout shades after highlights change, in the one list each page
    /// drawn reads.
    pub fn rebuild_marks(n: *BookNotes, alloc: std.mem.Allocator) !void {
        n.marks.clearRetainingCapacity();
        for (n.highlights.items) |h| try n.marks.append(alloc, h.mark);
        assert(n.marks.items.len == n.highlights.items.len);
    }
};
