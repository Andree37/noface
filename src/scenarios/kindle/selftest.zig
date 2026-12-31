//! The Kindle's own books for `noface selftest` (src/scenarios.zig): those read last,
//! from the book list the launcher writes, with their notes as Amazon's database has
//! them, those with highlights first. Each is then opened on the fake Kindle, answered
//! with those notes. Reached through scenarios/family.zig `selftest`.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("../../sys/file.zig");
const catalog = @import("../../model/catalog.zig");
const notes_model = @import("../../model/notes.zig");
const kindle_catalog = @import("../../kindle/catalog.zig");
const catalog_export = @import("../../kindle/catalog_export.zig");
const annotation_db = @import("../../kindle/annotation_db.zig");
const safe = @import("../../kindle/safe.zig");
const harness = @import("../harness.zig");
const fake_device = @import("../fake_device.zig");
const RealBook = harness.RealBook;
const tried_max = harness.selftest_books_tried_max;

/// What the books are, as the report names them.
pub const kind: []const u8 = "kfx";

/// A KFX book the Kindle's own reader is left to open: protected by DRM, compressed, or not
/// KFX at all (kindle/kfx.zig).
pub fn refused(err: anyerror) bool {
    return err == error.Encrypted or err == error.Compressed or err == error.NotKfx;
}

/// The Kindle books read last, from the book list, with their notes as the database
/// has them: those with highlights first.
pub fn books(alloc: std.mem.Allocator) fake_device.ListError![]const RealBook {
    const mapped = file.map(catalog_export.library_path) catch |err| switch (err) {
        error.NotFound, error.EmptyFile => return &.{},
        error.OpenFailed, error.SeekFailed, error.MmapFailed => |e| return e,
    };
    const kept_by_entries = try alloc.dupe(u8, mapped);
    file.unmap(mapped);
    const entries = try kindle_catalog.parse(alloc, kept_by_entries);
    std.sort.block(catalog.Entry, entries, {}, read_later);
    var found: std.ArrayList(RealBook) = .empty;
    const page = try alloc.create(annotation_db.Page);
    for (entries) |entry| {
        if (found.items.len == tried_max) break;
        if (!entry.is_local() or entry.origin == .walked) continue;
        if (!file.exists(entry.path)) continue;
        if (!safe.safe_id(entry.key)) continue;
        const highlights = try all_lines(alloc, entry.key, .highlight, page);
        const bookmarks = try all_lines(alloc, entry.key, .bookmark, page);
        try found.append(alloc, .{
            .entry = entry,
            .notes = .{
                .highlights = highlights orelse "",
                .bookmarks = bookmarks orelse "",
                .unreadable = highlights == null or bookmarks == null,
            },
        });
    }
    std.sort.block(RealBook, found.items, {}, more_highlighted);
    assert(found.items.len <= tried_max);
    assert(found.items.len <= entries.len);
    return found.items;
}

/// Every "id|start|end" line the database has of a book's `kind` of notes, read through
/// `page`, as the fake Kindle is to answer them; null when it gave no whole answer.
fn all_lines(
    alloc: std.mem.Allocator,
    key: []const u8,
    kind_of: notes_model.Kind,
    page: *annotation_db.Page,
) error{OutOfMemory}!?[]const u8 {
    assert(annotation_db.page_rows > 0);
    assert(safe.safe_id(key));
    var lines: std.ArrayList(u8) = .empty;
    var after: annotation_db.After = .{};
    for (0..std.math.maxInt(u32)) |_| {
        const read = annotation_db.read_page(key, kind_of, page, &after) catch |err| switch (err) {
            error.NotKept => return "",
        } orelse return null;
        try lines.appendSlice(alloc, read.lines);
        if (read.rows < annotation_db.page_rows) break;
    }
    return lines.items;
}

fn read_later(_: void, a: catalog.Entry, b: catalog.Entry) bool {
    return a.last > b.last;
}

fn more_highlighted(_: void, a: RealBook, b: RealBook) bool {
    return a.notes.highlights.len > 0 and b.notes.highlights.len == 0;
}
