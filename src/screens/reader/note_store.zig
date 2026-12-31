//! Where an open book's highlights and bookmarks are kept, chosen once as it opens: the
//! device's own, a file of noface's beside the book's state, or nowhere. The file has a
//! line a note: "<kind> <id> <start> <end>", its places in the book's own character
//! positions.
const std = @import("std");
const assert = std.debug.assert;
const notes_model = @import("../../model/notes.zig");
const app = @import("../../app.zig");
const online = @import("../online.zig");
const platform = @import("../../platform.zig");
const dry_run = @import("../../sys/dry_run.zig");
const catalog = @import("../../model/catalog.zig");
const book_model = @import("../../model/book.zig");
const state = @import("../../sys/state.zig");
const file = @import("../../sys/file.zig");
const os = @import("../../sys/os.zig");
const files = @import("../../library/files.zig");
const calls = @import("../../sys/calls.zig");
const test_paths = @import("../../sys/test_paths.zig");
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.notes);

const highlights = @import("../../model/highlights.zig");
pub const Note = highlights.Note;

/// The device's notes, or their stand-in.
const device_notes = platform.notes;

/// The longest note id made here, of either kind.
const id_bytes_max = @max(
    highlights.id_bytes_max(device_notes.highlight_prefix),
    highlights.id_bytes_max(device_notes.bookmark_prefix),
);

/// The longest kind's word in the file.
const word_bytes_max = word_max: {
    var longest: u32 = 0;
    for (std.enums.values(notes_model.Kind)) |k| longest = @max(longest, k.file_word().len);
    break :word_max longest;
};

/// The longest number a place in the file is.
const place_bytes_max = std.fmt.count("{d}", .{std.math.maxInt(u32)});

/// The longest line the file is written with: a kind's word, an id and two places, apart by
/// spaces, and its end.
const line_bytes_max = word_bytes_max + id_bytes_max + 2 * place_bytes_max + "   \n".len;

/// Where a book's own files are, and whether 0.2.0's are settled (`state.adopt_by_name`):
/// while they aren't, no notes file is written.
pub const Files = struct { state_path: [:0]const u8, settled: bool };

pub const NoteStore = union(enum) {
    /// The device's own, by the book as its notes name it, copied as it opens.
    device: device_notes.Book,
    /// The file noface keeps beside the book's state, at this path.
    own_file: [:0]const u8,
    /// Nowhere, and nothing is read: a book the device's notes name, while device tests
    /// switch writes to its records off (sys/dry_run.zig).
    off,
    /// The notes are there but couldn't be read, or 0.2.0's aren't settled: none is shown,
    /// saved or removed till the book opens again, so none is lost.
    unreadable,

    /// The store for `entry`, whose state file is at `state_path`.
    pub fn choose(
        alloc: std.mem.Allocator,
        entry: *const catalog.Entry,
        book_files: Files,
    ) !NoteStore {
        assert(book_files.state_path.len > 0);
        assert(entry.path.len > 0);
        if (device_notes.name(entry)) |book| {
            return if (dry_run.on()) .off else .{ .device = book };
        }
        return own(alloc, book_files);
    }

    /// The own file beside the book's state: for a book the device's notes don't name, or
    /// one they would but the device keeps none (`notes_model.ReadError`).
    pub fn own(alloc: std.mem.Allocator, book_files: Files) !NoteStore {
        assert(book_files.state_path.len > 0);
        if (!book_files.settled) return .unreadable;
        var buffer: [files.path_bytes_max]u8 = undefined;
        const path = try state.sibling(&buffer, book_files.state_path, .notes);
        assert(path.len > 0);
        return .{ .own_file = try alloc.dupeSentinel(u8, path, 0) };
    }

    /// The notes of one kind, their ids in `alloc`. Notes that can't be read make the store
    /// `.unreadable`, with none. `NotKept` says the device keeps none (`own`).
    pub fn read(
        store: *NoteStore,
        alloc: std.mem.Allocator,
        kind: notes_model.Kind,
    ) ![]const Note {
        const found: ?[]const Note = switch (store.*) {
            .device => |*book| device_notes.read(alloc, book, kind) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotKept => return error.NotKept,
                error.Unavailable => null,
            },
            .own_file => |path| try read_file(alloc, path, kind),
            .off, .unreadable => &.{},
        };
        const notes = found orelse unreadable: {
            log.info("notes can't be read: off till the book opens again", .{});
            store.* = .unreadable;
            break :unreadable &.{};
        };
        for (notes) |note| assert(note.id.len > 0);
        assert(store.* != .unreadable or notes.len == 0);
        return notes;
    }

    /// Renumbers a notes file 0.2.0 wrote, once, as its book opens, its places as now
    /// (book.zig `position_from_0_2`): written whole and marked, or left as it was.
    pub fn renumber(store: *const NoteStore, paragraphs: []const book_model.Paragraph) void {
        assert(paragraphs.len > 0);
        const path = switch (store.*) {
            .own_file => |p| p,
            .device, .off, .unreadable => return,
        };
        if (!book_model.numbered_otherwise_by_0_2(paragraphs)) return;
        assert(path[0] == '/');
        const old = file.map(path) catch return;
        defer file.unmap(old);
        if (numbered_now(old)) return;
        var write_buffer: [4096]u8 = undefined;
        var out: file.Beside = undefined;
        out.create(path, &write_buffer) catch return;
        defer out.abandon();
        out.writer.write(numbering_line);
        var lines = std.mem.tokenizeScalar(u8, old, '\n');
        while (lines.next()) |text| renumber_line(&out.writer, text, paragraphs);
        _ = out.finish() catch return;
        out.replace() catch return;
        log.info("notes renumbered as now, from 0.2.0's", .{});
    }

    /// Saves a note, replacing any with the same id. True when it was kept.
    pub fn put(
        store: NoteStore,
        kind: notes_model.Kind,
        id: []const u8,
        start: notes_model.Point,
        end: notes_model.Point,
    ) bool {
        if (kind == .bookmark) assert(start.short == end.short);
        assert(id.len > 0);
        return switch (store) {
            .device => |*book| device_notes.put(book, kind, id, start, end),
            .own_file => |path| rewrite(path, id, .{
                .kind = kind,
                .start = start.short,
                .end = end.short,
            }),
            .off => true,
            .unreadable => false,
        };
    }

    /// Removes a note. True when none has its id now.
    pub fn remove(store: NoteStore, kind: notes_model.Kind, id: []const u8) bool {
        assert(id.len > 0);
        if (store == .own_file) assert(store.own_file[0] == '/');
        return switch (store) {
            .device => |*book| device_notes.remove(book, kind, id),
            .own_file => |path| rewrite(path, id, null),
            .off => true,
            .unreadable => false,
        };
    }

    /// Has the device send what was just written, by its sync: only its own notes go
    /// anywhere.
    pub fn sync(store: NoteStore, a: *app.App) void {
        switch (store) {
            .device => online.ask_sync(a),
            .own_file, .off, .unreadable => {},
        }
    }
};

/// A note as the file keeps it.
const Line = struct { kind: notes_model.Kind, start: u32, end: u32 };

/// The file's first line since 0.2.0: how its notes' places are numbered. It's one word, so
/// no reader of notes takes it for one.
const numbering_line = std.fmt.comptimePrint("numbering-{d}\n", .{state.numbering_now});

/// Whether a notes file says it numbers as now.
fn numbered_now(data: []const u8) bool {
    return std.mem.startsWith(u8, data, numbering_line);
}

/// The file's notes of `kind`, none for a file not there or empty. Null when it's there but
/// can't be read, so it's never taken for none and written over.
fn read_file(
    alloc: std.mem.Allocator,
    path: [*:0]const u8,
    kind: notes_model.Kind,
) !?[]const Note {
    assert(path[0] == '/');
    const data = file.map(path) catch |err| switch (err) {
        error.NotFound, error.EmptyFile => return &.{},
        error.OpenFailed, error.SeekFailed, error.MmapFailed => return null,
    };
    defer file.unmap(data);
    var out: std.ArrayList(Note) = .empty;
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |text| {
        var words = std.mem.tokenizeScalar(u8, text, ' ');
        const named = notes_model.Kind.from_file_word(words.next() orelse continue);
        if (named != kind) continue;
        const id = words.next() orelse continue;
        const start = std.fmt.parseInt(u32, words.next() orelse continue, 10) catch continue;
        const end = std.fmt.parseInt(u32, words.next() orelse continue, 10) catch continue;
        try out.append(alloc, .{ .id = try alloc.dupe(u8, id), .start = start, .end = end });
    }
    assert(out.items.len <= data.len);
    return try out.toOwnedSlice(alloc);
}

/// Writes the file with every note but `id`'s, then `line` if any, put in place whole.
/// False, the old file left, when it couldn't be, or the old one can't be read.
fn rewrite(path: [:0]const u8, id: []const u8, line: ?Line) bool {
    assert(std.mem.indexOfAny(u8, id, " \n") == null);
    assert(path[0] == '/');
    const old: ?[]const u8 = file.map(path) catch |err| switch (err) {
        error.NotFound, error.EmptyFile => null,
        error.OpenFailed, error.SeekFailed, error.MmapFailed => return false,
    };
    defer if (old) |o| file.unmap(o);
    var write_buffer: [4096]u8 = undefined;
    var out: file.Beside = undefined;
    out.create(path, &write_buffer) catch return false;
    defer out.abandon();
    const others = if (old) |o| others_remain(o, id) else false;
    if (others or line != null) out.writer.write(numbering_line);
    if (old) |o| copy_others(&out.writer, o, id);
    if (line) |l| {
        var text: [line_bytes_max]u8 = undefined;
        const word = l.kind.file_word();
        const format = "{s} {s} {d} {d}\n";
        const written = std.fmt.bufPrint(&text, format, .{ word, id, l.start, l.end }) catch
            return false;
        out.writer.write(written);
    }
    _ = out.finish() catch return false;
    out.replace() catch return false;
    return true;
}

/// One line of a 0.2.0 notes file into `out`, its places as now. One that isn't a note is
/// dropped.
fn renumber_line(
    out: *file.Writer,
    text: []const u8,
    paragraphs: []const book_model.Paragraph,
) void {
    assert(text.len > 0);
    assert(paragraphs.len > 0);
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    const kind = words.next() orelse return;
    const id = words.next() orelse return;
    const start = std.fmt.parseInt(u32, words.next() orelse return, 10) catch return;
    const end = std.fmt.parseInt(u32, words.next() orelse return, 10) catch return;
    var line: [line_bytes_max]u8 = undefined;
    const now = .{
        kind,
        id,
        book_model.position_from_0_2(paragraphs, start),
        book_model.position_from_0_2(paragraphs, end),
    };
    out.write(std.fmt.bufPrint(&line, "{s} {s} {d} {d}\n", now) catch return);
}

/// Whether `old` holds a note other than `id`'s.
fn others_remain(old: []const u8, id: []const u8) bool {
    assert(id.len > 0);
    assert(old.len > 0);
    var lines = std.mem.tokenizeScalar(u8, old, '\n');
    while (lines.next()) |text| {
        const its_id = id_in(text) orelse continue;
        if (!std.mem.eql(u8, its_id, id)) return true;
    }
    return false;
}

/// The id of the note a line of the file holds, or null for a line that isn't a note.
fn id_in(text: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    const kind = words.next() orelse return null;
    assert(kind.len > 0);
    return words.next();
}

/// Copies `old`'s notes but `id`'s into `out`, and no other line.
fn copy_others(out: *file.Writer, old: []const u8, id: []const u8) void {
    assert(id.len > 0);
    assert(old.len > 0);
    var lines = std.mem.tokenizeScalar(u8, old, '\n');
    while (lines.next()) |text| {
        const its_id = id_in(text) orelse continue;
        if (std.mem.eql(u8, its_id, id)) continue;
        out.write(text);
        out.write("\n");
    }
}

/// A store of a test's own file, named `name`.
fn test_store(buffer: []u8, name: []const u8) !NoteStore {
    var name_buffer: [32]u8 = undefined;
    const named = try std.fmt.bufPrint(&name_buffer, "notes-{s}", .{name});
    return .{ .own_file = try test_paths.file_path(buffer, named) };
}

fn point(short: u32) notes_model.Point {
    return .{ .element = 1, .offset = 0, .short = short };
}

test "notes come back by kind, put replaces by id, and remove keeps the others" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var buffer: [128]u8 = undefined;
    var store = try test_store(&buffer, "kinds");
    defer files.remove(store.own_file);
    try std.testing.expect(!file.exists(store.own_file));
    try std.testing.expectEqual(@as(usize, 0), (try store.read(alloc, .highlight)).len);
    try std.testing.expect(store.put(.highlight, "h1", point(10), point(20)));
    try std.testing.expect(store.put(.bookmark, "b1", point(30), point(30)));
    try std.testing.expect(store.put(.highlight, "h2", point(40), point(50)));
    try std.testing.expect(store.put(.highlight, "h1", point(11), point(21)));
    const marks = try store.read(alloc, .highlight);
    try std.testing.expectEqual(@as(usize, 2), marks.len);
    try std.testing.expectEqualStrings("h2", marks[0].id);
    try std.testing.expectEqual(@as(u32, 11), marks[1].start);
    try std.testing.expect(store.remove(.highlight, "h2"));
    try std.testing.expect(store.remove(.highlight, "never-there"));
    try std.testing.expectEqual(@as(usize, 1), (try store.read(alloc, .highlight)).len);
    try std.testing.expectEqual(@as(usize, 1), (try store.read(alloc, .bookmark)).len);
}

test "many notes are kept, however many there are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [128]u8 = undefined;
    var store = try test_store(&buffer, "many");
    defer files.remove(store.own_file);
    var id_buffer: [16]u8 = undefined;
    for (0..2000) |i| {
        const id = try std.fmt.bufPrint(&id_buffer, "h{d}", .{i});
        const at: u32 = @intCast(i * 10);
        try std.testing.expect(store.put(.highlight, id, point(at), point(at + 5)));
    }
    const notes = try store.read(arena.allocator(), .highlight);
    try std.testing.expectEqual(@as(usize, 2000), notes.len);
}

test "notes that are there but can't be read open as none, and are never written over" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [128]u8 = undefined;
    var store = try test_store(&buffer, "unreadable");
    const path = store.own_file;
    defer files.remove(path);
    try std.testing.expect(store.put(.highlight, "h1", point(10), point(20)));
    try std.testing.expect(store.put(.highlight, "h2", point(30), point(40)));
    files.remove(path);
    const linked_to_itself = calls.symlink(path, path);
    try std.testing.expect(!os.failed(linked_to_itself));
    try std.testing.expect(!store.put(.highlight, "h3", point(50), point(60)));
    try std.testing.expect(!store.remove(.highlight, "h1"));
    try std.testing.expectEqual(0, (try store.read(arena.allocator(), .highlight)).len);
    try std.testing.expect(store == .unreadable);
    try std.testing.expectEqual(0, (try store.read(arena.allocator(), .bookmark)).len);
    try std.testing.expect(!store.put(.bookmark, "b1", point(5), point(5)));
    try std.testing.expect(!store.remove(.highlight, "h1"));
    try std.testing.expectError(error.OpenFailed, file.map(path));
    var fresh_buffer: [160]u8 = undefined;
    const fresh = try file.Beside.path_of(&fresh_buffer, path);
    try std.testing.expect(!file.exists(fresh));
}

test "the last note removed leaves an empty file, which takes the next" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [128]u8 = undefined;
    var store = try test_store(&buffer, "emptied");
    defer files.remove(store.own_file);
    try std.testing.expect(store.put(.bookmark, "b1", point(5), point(5)));
    try std.testing.expect(store.remove(.bookmark, "b1"));
    try std.testing.expectError(error.EmptyFile, file.map(store.own_file));
    try std.testing.expectEqual(0, (try store.read(arena.allocator(), .bookmark)).len);
    try std.testing.expect(store.put(.bookmark, "b2", point(7), point(7)));
    const marks = try store.read(arena.allocator(), .bookmark);
    try std.testing.expectEqual(1, marks.len);
}

test "a 0.2.0 notes file is renumbered once, past the chapter 0.2.0 missed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [128]u8 = undefined;
    var store = try test_store(&buffer, "renumbered");
    defer files.remove(store.own_file);
    const missed: book_model.Paragraph =
        .{ .text = "two", .position = 5, .skipped_by_0_2 = true };
    var paras = [_]book_model.Paragraph{
        .{ .text = "one", .position = 1 },
        missed,
        .{ .text = "four", .position = 9 },
    };
    try std.testing.expect(file.write_small(store.own_file, "highlight h1 5 8\n"));
    store.renumber(&paras);
    const once = try store.read(arena.allocator(), .highlight);
    try std.testing.expectEqual(@as(u32, 9), once[0].start);
    try std.testing.expectEqual(@as(u32, 12), once[0].end);
    store.renumber(&paras);
    const twice = try store.read(arena.allocator(), .highlight);
    try std.testing.expectEqual(@as(u32, 9), twice[0].start);
}

test "a store that's off keeps nothing and reads nothing" {
    var store: NoteStore = .off;
    try std.testing.expect(store.put(.highlight, "h1", point(1), point(2)));
    const notes = try store.read(std.testing.allocator, .highlight);
    try std.testing.expectEqual(@as(usize, 0), notes.len);
}
