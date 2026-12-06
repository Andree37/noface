//! A book's highlights and bookmarks on a Kindle, in its annotation database: read as
//! the book opens, and queued as the stock reader queues them, so stock's sync sends
//! them to Amazon and the Kindle apps. Every book Amazon names keeps its notes here; an
//! EPUB copied over the cable it names none of, so noface keeps its own
//! (screens/reader/note_store.zig). Conforms to platform/contracts.zig `Notes`.
const std = @import("std");
const assert = std.debug.assert;
const annotations = @import("annotations.zig");
const annotation_db = @import("annotation_db.zig");
const cloud_sync = @import("cloud_sync.zig");
const safe = @import("safe.zig");
const os = @import("../sys/os.zig");
const catalog = @import("../model/catalog.zig");
const notes = @import("../model/notes.zig");
const Note = @import("../model/highlights.zig").Note;

/// Each kind's ids, as the stock reader makes them.
pub const highlight_prefix: []const u8 = annotations.prefix(.highlight);
pub const bookmark_prefix: []const u8 = annotations.prefix(.bookmark);

/// One of a book's ids, copied: empty when it's longer than any the database could
/// name, which no SQL then takes (`safe.safe_id` refuses an empty one).
const Id = struct {
    bytes: [safe.id_size_max]u8 = undefined,
    len: u8 = 0,

    fn of(text: []const u8) Id {
        var id: Id = .{};
        if (text.len > id.bytes.len) return id;
        @memcpy(id.bytes[0..text.len], text);
        id.len = @intCast(text.len);
        return id;
    }

    fn slice(id: *const Id) []const u8 {
        assert(id.len <= id.bytes.len);
        return id.bytes[0..id.len];
    }
};

/// A book as the database names it, copied as it opens, so nothing of the library's is
/// borrowed while it's open: its key, type and GUID, whether the reader owns it, and
/// whether all of them can go into SQL, as a note is written by all of them.
pub const Book = struct {
    key: Id,
    content_type: Id,
    guid: Id,
    owned: bool,
    named_safely: bool,

    fn named(b: *const Book) annotations.BookName {
        assert(b.named_safely);
        assert(b.key.len > 0); // A safe id is never empty
        return .{
            .key = b.key.slice(),
            .content_type = b.content_type.slice(),
            .guid = b.guid.slice(),
            .owned = b.owned,
        };
    }
};

/// The book whose notes the database keeps: every one the Kindle lists, never one
/// noface found itself (an EPUB or a PDF copied over the cable), which Amazon names
/// none of.
pub fn name(entry: *const catalog.Entry) ?Book {
    if (entry.origin == .walked) return null;
    const named = annotations.name_of(entry);
    const book: Book = .{
        .key = .of(named.key),
        .content_type = .of(named.content_type),
        .guid = .of(named.guid),
        .owned = named.owned,
        .named_safely = named.is_safe(),
    };
    // Safe ids fit: the copies are whole
    if (book.named_safely) assert(book.key.len == named.key.len);
    assert(book.owned != entry.sideloaded);
    return book;
}

/// The book's notes of `kind`, their ids in `alloc`: `NotKept` when the Kindle has no
/// notes database at all, `Unavailable` when the database
/// gave no whole answer.
pub fn read(
    alloc: std.mem.Allocator,
    book: *const Book,
    kind: notes.Kind,
) notes.ReadError![]const Note {
    assert(book.key.len <= safe.id_size_max);
    const found = try annotation_db.read_notes(alloc, book.key.slice(), kind) orelse
        return error.Unavailable;
    for (found) |note| assert(note.id.len > 0); // The database's reader keeps none without
    return found;
}

/// Queues a note for sync, replacing any with the same id. True when the database took it.
pub fn put(
    book: *const Book,
    kind: notes.Kind,
    id: []const u8,
    start: notes.Point,
    end: notes.Point,
) bool {
    assert(id.len > 0);
    if (!book.named_safely or !safe.safe_id(id)) return false;
    var buffer: [1200]u8 = undefined;
    const sql = annotations.insert_sql(&buffer, .{
        .kind = kind,
        .id = id,
        .book = book.named(),
        .start = start,
        .end = end,
        .now_ms = os.unix_time() * std.time.ms_per_s,
    }) catch return false;
    assert(std.mem.endsWith(u8, sql, ";")); // A whole statement
    return annotation_db.run_annotation_sql(sql);
}

/// Removes a note the way stock does. True when the database took it.
pub fn remove(book: *const Book, kind: notes.Kind, id: []const u8) bool {
    assert(id.len > 0);
    const key = book.key.slice();
    if (!safe.safe_id(id) or !safe.safe_id(key)) return false;
    var buffer: [900]u8 = undefined;
    const now_ms = os.unix_time() * std.time.ms_per_s;
    const sql = annotations.delete_sql(&buffer, kind, id, key, now_ms) catch return false;
    assert(std.mem.endsWith(u8, sql, ";")); // A whole transaction, through its commit
    return annotation_db.run_annotation_sql(sql);
}

/// Asks the Kindle to send what was just written.
pub fn send() void {
    cloud_sync.sync_now();
}

test "a book Amazon names keeps its notes in the database, copied; one noface found doesn't" {
    var key = "B000TEST01".*;
    const entry: catalog.Entry = .{
        .path = "/mnt/us/documents/a.azw3",
        .title = "A",
        .author = "B",
        .percent = 0,
        .last = 0,
        .key = &key,
        .kind = "EBOK",
        .guid = "CR!0000",
    };
    const book = name(&entry).?;
    key[0] = 'X'; // The library's bytes change: the book's own copy doesn't
    try std.testing.expectEqualStrings("B000TEST01", book.key.slice());
    try std.testing.expect(book.named_safely and book.owned);
    var found = entry;
    found.path = "/mnt/us/documents/a.pdf";
    found.origin = .{ .walked = .pdf }; // An EPUB or a PDF copied over the cable
    try std.testing.expect(name(&found) == null);
}

test "a book named by an id too long for SQL is copied as none, and nothing is written" {
    const long: [safe.id_size_max + 1]u8 = @splat('A');
    const entry: catalog.Entry = .{
        .path = "/mnt/us/documents/a.azw3",
        .title = "A",
        .author = "B",
        .percent = 0,
        .last = 0,
        .key = &long,
        .kind = "EBOK",
    };
    const book = name(&entry).?;
    try std.testing.expect(!book.named_safely);
    try std.testing.expectEqual(0, book.key.len);
    const at: notes.Point = .{ .element = 1, .offset = 0, .short = 1 };
    try std.testing.expect(!put(&book, .highlight, "kindle.highlight-1", at, at));
    try std.testing.expect(!remove(&book, .highlight, "kindle.highlight-1"));
}
