//! Building the library's index (index.zig) from what's on the device: its own list of
//! books (a `catalog.Source`, the family's catalog), a line per book; the EPUBs and PDFs
//! under the documents folder; and the series set by hand. Every book is written one at
//! a time, through fixed buffers, so a build takes the same memory for ten books or
//! millions; finding books again (a walked book in the last build, a book by its state
//! file) sorts their ids in memory, 8 bytes a book, and looks them up by halves.
//!
//! What noface keeps of each book it has opened (its state file: place, time read) is
//! merged into the records at every load, from one listing of the data folder.
const std = @import("std");

const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.library);
const catalog = @import("../model/catalog.zig");
const stats = @import("../model/stats.zig");
const overrides = @import("../model/series_override.zig");
const hidden = @import("../model/hidden.zig");
const memory = @import("../base/memory.zig");
const calls = @import("../sys/calls.zig");
const test_paths = @import("../sys/test_paths.zig");
const file = @import("../sys/file.zig");
const os = @import("../sys/os.zig");
const state = @import("../sys/state.zig");
const dir = @import("../sys/dir.zig");
const epub_package = @import("../epub/package.zig");
const picture_header = @import("../gfx/picture_header.zig");
const pdf_info = @import("../pdf/info.zig");
const pdf_cover = @import("../render/cover.zig");
const book_model = @import("../model/book.zig");
const heartbeat = @import("../sys/heartbeat.zig");
const files = @import("files.zig");
const index = @import("index.zig");
const saved_file = @import("../base/saved_file.zig");

const Item = index.Item;

/// The files noface's walk of the documents folder lists: those named as EPUBs and
/// PDFs, the books it reads itself. Only their listing goes by name: each is read by
/// what its bytes say it is (formats.zig `kind`).
const walked_extensions = [_][]const u8{ ".epub", ".pdf" };

/// The seeds of a build's hashes of a book's path, each its own, so two paths sharing a
/// number in one almost never share it in another: the walk's sum (`WalkedHash`), the
/// device's list's keys (`Given`) and the last build's (`LastBuild`). Each the ASCII
/// letter of what it's for, 'e' for each book summed, 'g' for given, 'p' for its path;
/// the walk's is in every index's header (`index.Sources`), so changing it builds every
/// library again, once.
const path_seeds = struct {
    const walked: u64 = 'e';
    const given: u64 = 'g';
    const last_build: u64 = 'p';
};

comptime {
    assert(path_seeds.walked != path_seeds.given);
    assert(path_seeds.given != path_seeds.last_build);
    assert(path_seeds.walked != path_seeds.last_build);
}

/// The buffers a build writes and reads its files through: taken once, at startup, and
/// the same for any number of books.
pub const Buffers = struct {
    records: []u8,
    text: []u8,
    lines: []u8, // The device's list and the series file, a line at a time
    row: []u8, // One row's texts, as parsed
    blob: *[index.blob_bytes_max]u8, // One book's texts, as written

    const stream_bytes: u32 = 64 << 10;

    /// What `init` takes, at most, its blocks rounded up to whole units of the region.
    pub const bytes_max: u64 = 7 * stream_bytes + index.blob_bytes_max + 5 * memory.unit_bytes;

    // Assertions: it takes blocks of the budget, each of a size fixed above.
    pub fn init(budget: *memory.Budget) !Buffers {
        const buffers: Buffers = .{
            .records = try budget.untouched(u8, stream_bytes),
            .text = try budget.untouched(u8, stream_bytes),
            .lines = try budget.untouched(u8, stream_bytes),
            .row = try budget.untouched(u8, 4 * stream_bytes),
            .blob = try budget.untouched_one([index.blob_bytes_max]u8),
        };
        assert(buffers.row.len > buffers.lines.len); // A row's texts, from a line
        return buffers;
    }
};

/// Where the books are, and where their index is kept.
pub const Places = struct {
    source: catalog.Source, // The device's own list of books, and how it's read
    documents: []const u8, // Where noface's walk finds EPUBs and PDFs
    /// The device's own folders beside its books, by how their names end, which the
    /// walk passes over (the family's storage says them).
    skipped_folders: []const []const u8,
    state_dir: []const u8, // Each book's place and cover, and the series set by hand
    dir: []const u8, // The index's folder
    /// The launcher's watchdog's heartbeat, beaten as books are added and merged: a
    /// build of thousands outlasts its two minutes before noface's loop first turns.
    /// Null in the tests, which leave the watchdog's file alone.
    heartbeat: ?[*:0]const u8,
    /// The size covers are shown at, at most, in pixels: a PDF's first page is drawn at
    /// it as its cover. The screen's to say.
    cover: CoverSize,
    /// What tells a book's kind from its bytes (formats.zig `kind`), which the library
    /// may not reach itself, as it knows the device's own formats.
    kind_of: *const book_model.KindOf,
};

/// What an index built now would be built from: the device's list's and the series file's
/// size and change time, and the books noface's walk finds, by their paths: one listing
/// of the folders, no file opened or looked at. Their files' sizes and times are left
/// out on purpose: looking at each on the user drive's FUSE file system, at every load,
/// would cost a library of thousands a second or more each time. So a book copied over
/// one of the same name is read again at the next build that happens for any other
/// reason (`LastBuild.file_changed` sees its file changed, and its cover is made again);
/// the reader opens it by its new bytes either way.
pub fn sources_now(scratch: *memory.Budget, places: Places) index.Sources {
    assert(places.dir.len > 0);
    assert(scratch.region.?.kind == .bump); // Its listing goes, rewound, as it ends
    const start = scratch.mark();
    defer scratch.rewind(start);
    const catalog_facts = file.facts_of(places.source.path);
    var series_buffer: [files.path_bytes_max]u8 = undefined;
    // A path too long to make: no overrides file to read
    const series_facts = if (overrides.file_path(&series_buffer, places.state_dir)) |p|
        file.facts_of(p)
    else |_|
        null;
    var hidden_buffer: [files.path_bytes_max]u8 = undefined;
    // Likewise: no hidden books to read
    const hidden_facts = if (hidden.file_path(&hidden_buffer, places.state_dir)) |p|
        file.facts_of(p)
    else |_|
        null;
    var hash: WalkedHash = .{};
    const documents = places.documents;
    const add = WalkedHash.add;
    const skipped = places.skipped_folders;
    const alloc = scratch.allocator();
    const walked = dir.walk(alloc, documents, &walked_extensions, skipped, &hash, add) catch
        dir.Walked{ .cut_short = true };
    // Each book found summed, whatever stopped the walk after
    if (!walked.cut_short) assert(hash.count == walked.files);
    // A walk stopped for want of memory never matches, so the next build tries again.
    // A folder that can't be listed is summed as what was listed of it, the same at
    // every load while it stays so, so it builds again only once it can be listed
    if (walked.cut_short) hash.sum +%= os.now_us();
    if (walked.unreadable > 0) {
        const format = "library: {d} folders under {s} can't be listed";
        log.info(format, .{ walked.unreadable, documents });
    }
    const sources: index.Sources = .{
        .catalog_size = if (catalog_facts) |f| f.size else 0,
        .catalog_modified = if (catalog_facts) |f| f.modified_s else 0,
        .overrides_size = if (series_facts) |f| f.size else 0,
        .overrides_modified = if (series_facts) |f| f.modified_s else 0,
        .hidden_size = if (hidden_facts) |f| f.size else 0,
        .hidden_modified = if (hidden_facts) |f| f.modified_s else 0,
        .walked = hash.sum,
        .places = places_hash(places),
    };
    return sources;
}

/// The books noface's walk found, as one number however they're listed: a sum of their
/// paths' hashes.
const WalkedHash = struct {
    sum: u64 = 0,
    count: u32 = 0, // Paths summed: every one the walk found (`dir.Walked.files`)

    fn add(h: *WalkedHash, path: [:0]const u8) void {
        assert(path.len > 0);
        assert(h.count < std.math.maxInt(u32));
        h.sum +%= std.hash.Wyhash.hash(path_seeds.walked, path);
        h.count += 1;
    }
};

/// Where the books are: a different folder builds the index again. How the index is
/// written is its version's to say (index.zig `file_format`), never this.
fn places_hash(places: Places) u64 {
    assert(places.documents.len > 0);
    var hasher = std.hash.Wyhash.init(0);
    assert(places.source.path[0] == '/'); // Never relative to where noface runs
    hasher.update(places.source.path);
    hasher.update("\x00");
    hasher.update(places.documents);
    return hasher.final();
}

/// A build under way: its files, and what it has counted.
const Build = struct {
    buffers: *const Buffers,
    scratch: *memory.Budget,
    places: Places,
    records: file.Beside,
    text: file.Beside,
    last: ?LastBuild, // What the last build kept of each book
    /// The paths the device's list gave that its walk would find too, sorted once the
    /// list is read: its books, never listed twice.
    given: Given = .{},
    /// The device's list, open while the walk looks a listed path up in it (`given_by`).
    list: ?files.Reader = null,
    /// The books hidden, read as the books are added (`add_books`).
    hidden: ?*const Hidden = null,
    /// The books a walk of the documents folder adds: those listed, or those hidden.
    walking: index.Part = .listed,
    beat_us: u64, // When it last beat, or started
    count: u32 = 0,
    local: u32 = 0,
    downloading: u32 = 0,
    past_books_max: u32 = 0, // Books past `index.books_max`, left out
    past_text_max: u32 = 0, // Books past the text file's most, left out
    /// Something there couldn't be read this time (not a book that isn't one): the
    /// index is kept, but built again at the next load (`build`).
    incomplete: bool = false,

    /// Adds book `e` to the index, as the next id. A book noface's walk found comes with
    /// its file's facts (`catalog.Entry.file_size`), so the next build reads it only if
    /// its file changed; a book of the device's list has none, its catalog describing it.
    fn add(b: *Build, e: *const catalog.Entry) void {
        assert(b.count <= index.books_max);
        if (e.origin == .device) assert(e.file_size == 0);
        if (e.origin == .device) assert(e.file_modified == 0);
        if (b.count == index.books_max) {
            b.past_books_max += 1;
            return;
        }
        const len = index.write_blob(b.buffers.blob, e);
        if (b.text.writer.size + len > index.text_file_bytes_max) {
            b.past_text_max += 1;
            return;
        }
        const r = index.record_of(e, b.text.writer.size, len);
        b.text.writer.write(b.buffers.blob[0..len]);
        b.records.writer.write(std.mem.asBytes(&r));
        b.count += 1;
        if (e.is_local()) b.local += 1;
        if (e.availability == .downloading) b.downloading += 1;
        assert(b.local <= b.count);
    }

    /// Says in the log how many books were left out, and why: never silently.
    fn log_left_out(b: *const Build) void {
        if (b.past_books_max > 0) {
            assert(b.count == index.books_max);
            const format = "library: {d} books left out, past the {d} an index mapped " ++
                "whole in a 32-bit address space holds";
            log.info(format, .{ b.past_books_max, index.books_max });
        }
        if (b.past_text_max > 0) {
            log.info("library: {d} books left out, the text file full", .{b.past_text_max});
        }
    }
};

/// Builds the index in `places.dir` from the sources, afresh, and opens it: every file
/// written beside the old, and put in its place only once all are whole, the header
/// last. `last`, the index built before, is read for the walked books it has, then
/// closed.
pub fn build(
    buffers: *const Buffers,
    items: []Item,
    scratch: *memory.Budget,
    places: Places,
    sources: index.Sources,
    last: ?*index.Index,
) !index.Index {
    assert(scratch.region.?.kind == .bump);
    assert(places.dir.len > 0);
    const generation = std.hash.Wyhash.hash(os.now_us(), std.mem.asBytes(&sources)) | 1;
    var b: Build = .{
        .buffers = buffers,
        .scratch = scratch,
        .places = places,
        .records = undefined,
        .text = undefined,
        .last = if (last) |ix| LastBuild.sort(ix, items) else null,
        .beat_us = os.now_us(),
    };
    // Closed before the new files are put in place (a mapped file renamed over faults),
    // or on the way out if the build fails first: null once closed
    var last_open = last;
    defer if (last_open) |ix| ix.close();
    // A build that fails leaves no part of a new file (up to a gigabyte and more) on
    // the drive
    try create_data(&b.records, places.dir, "records", generation, buffers.records);
    defer b.records.abandon();
    try create_data(&b.text, places.dir, "text", generation, buffers.text);
    defer b.text.abandon();
    const listed = try add_books(&b);
    assert(b.count >= listed);
    b.log_left_out();
    _ = try b.records.finish();
    const text_size = try b.text.finish();
    if (last_open) |ix| ix.close();
    last_open = null;
    try b.records.replace();
    try b.text.replace();
    const built: index.Header.Built = .{
        .count = listed,
        .local = b.local,
        .downloading = b.downloading,
        .hidden = b.count - listed,
        .text_size = text_size,
    };
    // Built from less than is there: never matches, so the next load builds again
    const built_from = if (b.incomplete) never_matching(sources) else sources;
    const header: index.Header = .of_build(generation, built, built_from);
    var ix = try index.Index.open_as(places.dir, header);
    errdefer ix.close();
    // A series that can't be set leaves the book as it is: the rest of the index stands,
    // marked built from less than is there, so the next load builds and tries again
    apply_overrides(&ix, buffers, items, places) catch |err| {
        log.info("library: series set by hand not applied ({s})", .{@errorName(err)});
        ix.header.sources = never_matching(sources);
    };
    try ix.write_header();
    return ix;
}

/// `sources` changed so no index built from what's there matches it: the next load
/// builds again, as `sources_now` does for a folder not wholly listed.
fn never_matching(sources: index.Sources) index.Sources {
    var changed = sources;
    changed.walked +%= os.now_us() | 1; // Never 0: always another sum
    assert(!std.meta.eql(changed, sources));
    return changed;
}

/// A new data file beside the one named `name` in `folder`, its head written.
fn create_data(
    out: *file.Beside,
    folder: []const u8,
    name: []const u8,
    generation: u64,
    buffer: []u8,
) !void {
    assert(generation != 0);
    var path_buffer: [files.path_bytes_max]u8 = undefined;
    try out.create(try path_in(&path_buffer, folder, name), buffer);
    const head = index.file_format.head(generation);
    out.writer.write(std.mem.asBytes(&head));
    assert(out.writer.size == index.file_head_bytes);
}

/// Every book, as ids: those listed, the device's then the EPUBs and PDFs walked to,
/// then those hidden, in the same order, last, so the books listed are the ids from 0,
/// as every look through them takes them, and only the list of hidden books ever meets
/// one. How many are listed. A hidden books' file there that can't be read fails the
/// build, never listing the books it hides: the last index stays, or none.
fn add_books(b: *Build) !u32 {
    assert(b.count == 0);
    assert(b.places.state_dir.len > 0); // Where the hidden books are listed
    // In the scratch for the whole build, below each walked book read: the hidden
    // books' names, needed again for the hidden after the walk, and the keys of the
    // paths the list gave that the walk finds too, 8 bytes each, needed by the walk. A
    // bump allocator can't free the first under the second, so both stay; setup.zig
    // sizes the scratch for them beside one book's read
    const start = b.scratch.mark();
    defer b.scratch.rewind(start);
    // Read whole first, as the list reads through the same buffer
    const books_hidden = try read_hidden(b);
    b.hidden = &books_hidden;
    defer b.hidden = null;
    add_catalog(b, .listed);
    b.given.sort();
    add_walked_books(b, .listed);
    const listed = b.count;
    // None hidden: the list isn't read a second time, nor the folder walked
    if (books_hidden.names.len > 0) add_catalog(b, .hidden);
    if (books_hidden.paths > 0) add_walked_books(b, .hidden);
    assert(b.count >= listed);
    return listed;
}

/// `Given`'s key of a path, for tests that make two paths share one.
pub const test_given_key = Given.key;

/// The paths of the device's books that noface's own walk would find too, as a list
/// listing an EPUB would give: each the device's, and passed by the walk. Kept in the
/// build's scratch as each path's 32-bit hash (`key`) beside where its line starts in
/// the list, 8 bytes a book however long its path, sorted once the list is read, to
/// look up by halves. A walked path whose key is there is read back from the list at
/// each such line and compared whole (`given_by`): two paths of one key are told apart,
/// and only a walked path the list didn't give, though its key is there, is said.
const Given = struct {
    listed: std.ArrayList(Listed) = .empty,
    keys: ?PathKeys(Listed) = null, // Once the list is read and sorted

    /// A listed path's key, and where its line in the device's list starts.
    const Listed = extern struct { key: u32, line_at: u32 };

    comptime {
        assert(@sizeOf(Listed) == 8); // As setup.zig sizes the build's scratch for them
    }

    /// Notes `e`'s path, read from the list's line at `line_at`, if the walk finds it
    /// too. A line past 4 GB into the list, which no device makes, isn't noted.
    fn note(g: *Given, alloc: std.mem.Allocator, e: *const catalog.Entry, line_at: u64) !void {
        assert(g.keys == null); // Noted only while the listed books are read
        if (!walk_finds(e.path)) return;
        const at = std.math.cast(u32, line_at) orelse return error.ListTooLong;
        try g.listed.append(alloc, .{ .key = key(e.path), .line_at = at });
        assert(g.listed.items.len > 0);
    }

    fn sort(g: *Given) void {
        assert(g.keys == null);
        g.keys = .sort(g.listed.items);
    }

    /// The listed lines whose paths have `path`'s key: none for a path the list didn't
    /// give, and one (or a few sharing its key) for one it may have.
    fn with_key(g: *const Given, path: []const u8) []const Listed {
        assert(path.len > 0);
        return g.keys.?.with(key(path)); // Sorted once the list is read
    }

    fn key(path: []const u8) u32 {
        return path_key(path_seeds.given, path);
    }

    /// Whether noface's walk of the documents folder finds a book at `path`.
    fn walk_finds(path: []const u8) bool {
        for (walked_extensions) |extension| {
            if (std.ascii.endsWithIgnoreCase(path, extension)) return true;
        }
        return false;
    }
};

/// The books hidden, by name (`hidden.name_of`), sorted, in the build's scratch, and
/// how many of them are named by a path, which the walk of the documents folder finds.
const Hidden = struct {
    names: []const []const u8,
    paths: u32,

    /// Whether book `e`, wherever it is, is hidden: its name is listed. One no line can
    /// name never is.
    fn hides(h: *const Hidden, e: *const catalog.Entry) bool {
        assert(h.paths <= h.names.len);
        var buffer: [hidden_name_bytes_max]u8 = undefined;
        const book = hidden.name_of(&buffer, e) orelse return false;
        return h.names_book(book);
    }

    /// Whether the walked book at `path`, which the store doesn't know, is hidden: as
    /// `hides` names it, asked before the book is read.
    fn hides_path(h: *const Hidden, path: []const u8) bool {
        assert(path.len > 0);
        const book = catalog.line_path(path) orelse return false;
        return h.names_book(book);
    }

    fn names_book(h: *const Hidden, book: []const u8) bool {
        assert(book.len > 0);
        const at = std.sort.binarySearch([]const u8, h.names, book, name_order) orelse
            return false;
        assert(std.mem.eql(u8, h.names[at], book));
        return true;
    }
};

const hidden_name_bytes_max = hidden.name_bytes_max(files.path_bytes_max);

/// The books hidden, as `Hidden` keeps them: none without a file.
fn read_hidden(b: *Build) !Hidden {
    var path_buffer: [files.path_bytes_max]u8 = undefined;
    const path = try hidden.file_path(&path_buffer, b.places.state_dir);
    var lines: files.Lines = .{
        .reader = files.Reader.open(path, b.buffers.lines) catch |err| switch (err) {
            error.NotFound => return .{ .names = &.{}, .paths = 0 }, // None hidden
            else => return err,
        },
    };
    defer lines.close();
    assert(lines.at == 0);
    const alloc = b.scratch.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var paths: u32 = 0;
    for (0..lines.left_max()) |_| {
        const line = (try lines.next()) orelse break;
        const book = hidden.named(line) orelse continue;
        try names.append(alloc, try alloc.dupe(u8, book));
        if (catalog.line_path(book) != null) paths += 1;
    }
    std.mem.sort([]const u8, names.items, {}, name_less);
    assert(lines.at <= lines.reader.size);
    assert(paths <= names.items.len);
    return .{ .names = names.items, .paths = paths };
}

fn name_less(_: void, a: []const u8, b: []const u8) bool {
    assert(a.len > 0); // `hidden.named` keeps no empty name
    assert(b.len > 0);
    return std.mem.lessThan(u8, a, b);
}

fn name_order(book: []const u8, item: []const u8) std.math.Order {
    assert(book.len > 0); // `Hidden.hides` looks for none empty
    assert(item.len > 0);
    return std.mem.order(u8, book, item);
}

/// The device's books in `part`, a line of its list each: those the hidden books' file
/// doesn't hide, or those it does. The paths the walk finds too are noted as the books
/// listed are read, hidden or not, so the walk lists none of them again.
fn add_catalog(b: *Build, part: index.Part) void {
    const books_hidden = b.hidden.?; // Read as the build began
    const source = b.places.source;
    const reader = files.Reader.open(source.path, b.buffers.lines) catch |err| {
        // No list: none of the device's books. One there that can't be read: some, later
        if (err != error.NotFound) b.incomplete = true;
        return;
    };
    var lines: files.Lines = .{ .reader = reader };
    defer lines.close();
    for (0..lines.left_max()) |_| {
        if (b.places.heartbeat) |beat| heartbeat.beat_when_due(beat, &b.beat_us);
        const line = (lines.next() catch {
            b.incomplete = true; // The rest of the list, next time
            break;
        }) orelse break;
        if (line.len == 0) continue;
        var row_memory = std.heap.FixedBufferAllocator.init(b.buffers.row);
        // A row whose texts don't fit (longer than the line, many times over) is passed
        var e = (source.parse_row(row_memory.allocator(), line) catch continue) orelse
            continue;
        assert(e.title.len > 0); // `catalog.ParseRow`'s
        e.origin = .device;
        if (part == .listed) {
            // Without room to note it, the walk lists it too, this time
            b.given.note(b.scratch.allocator(), &e, lines.line_at) catch {
                b.incomplete = true;
            };
        }
        // By its name alone, wherever it is: hidden in the cloud, it stays hidden once
        // downloaded
        if (books_hidden.hides(&e) != (part == .hidden)) continue;
        // The list's flag can stay set long after a download ended: the file decides
        if (e.availability == .downloading and source.downloaded(e.path)) {
            e.availability = .local;
        }
        if (b.last) |*last| {
            if (has_path(e)) {
                if (last.find(e.path)) |id| kept_reading(&e, last.reading(id));
            }
        }
        b.add(&e);
    }
    if (lines.skipped > 0) log.info("library: {d} catalog lines too long", .{lines.skipped});
    assert(lines.at <= lines.reader.size);
}

/// EPUBs and PDFs copied over the cable in `part`: found under the documents folder,
/// and read (or what the last build read of them kept) one at a time; but those the
/// device's list gave, and those of the other part, passed over unread.
fn add_walked_books(b: *Build, part: index.Part) void {
    assert(b.places.documents.len > 0);
    assert(b.given.keys != null);
    b.walking = part;
    const start = b.scratch.mark();
    defer b.scratch.rewind(start);
    const documents = b.places.documents;
    const alloc = b.scratch.allocator();
    // The list read again where a walked path's key is in it: gone since, or unread,
    // every path whose key is there is taken for listed, as the key says, till next time
    assert(b.list == null);
    if (b.given.listed.items.len > 0) {
        b.list = files.Reader.open(b.places.source.path, b.buffers.lines) catch null;
    }
    defer if (b.list) |*list| {
        list.close();
        b.list = null;
    };
    const skipped = b.places.skipped_folders;
    const walked = dir.walk(alloc, documents, &walked_extensions, skipped, b, add_walked) catch
        dir.Walked{ .cut_short = true };
    // For want of memory: built again at the next load, which may have it. A folder that
    // can't be listed is built from what was listed of it, as `sources_now` sums it
    if (walked.cut_short) {
        log.info("library: {s} only partly listed", .{b.places.documents});
        b.incomplete = true;
    }
    assert(b.count <= index.books_max);
}

/// Adds the book at `path`, found by the walk: listed whatever can be read of it, and
/// left out only when its bytes say it's no book noface reads (`read_walked`), or when
/// it's gone or unreadable for now, which the next load tries again.
fn add_walked(b: *Build, path: [:0]const u8) void {
    assert(b.count <= index.books_max);
    assert(path.len > 0);
    if (given_by(b, path)) return; // The device's, listed already
    // The other part's, added by its own walk
    if (b.hidden.?.hides_path(path) != (b.walking == .hidden)) return;
    // Each book, read or not: thousands, or a few slow to read, outlast the watchdog
    if (b.places.heartbeat) |beat_path| heartbeat.beat_when_due(beat_path, &b.beat_us);
    // Listed, then not there to look at: gone meanwhile, or the drive failed
    const facts = file.facts_of(path) orelse {
        b.incomplete = true;
        return;
    };
    var state_buffer: [files.path_bytes_max]u8 = undefined;
    var cover_buffer: [files.path_bytes_max]u8 = undefined;
    // A data folder whose path leaves no room for a book's file names: none can be kept
    const state_dir = b.places.state_dir;
    const cover_path = cover_path_for(&state_buffer, &cover_buffer, state_dir, path) catch {
        log.info("library: no room for a book's files in {s}", .{b.places.state_dir});
        b.incomplete = true;
        return;
    };
    const each = b.scratch.mark();
    defer b.scratch.rewind(each);
    // The last build's record of it: what the book says of itself, if its file is as it
    // was, and how far the reader is, whatever: kept, so a place that can't be read as
    // it's merged leaves the book as it was, never shown unread
    var known: ?Known = null;
    var reading: catalog.Progress = .none;
    if (b.last) |*last| {
        if (last.find(path)) |id| {
            // Its file replaced since, under the same name: the cover made from the one
            // before goes with it, so it's made from this one as it's first shown
            // (`cover_state`), never the old one shown
            if (last.file_changed(id, facts)) files.remove(cover_path);
            known = last.known_if(id, facts, b.places.cover);
            reading = last.reading(id).progress;
        }
    }
    var title_buffer: [files.path_bytes_max]u8 = undefined;
    const about = walked_about(b, path, cover_path, known, &title_buffer) orelse return;
    const e = walked_entry(path, &about, cover_path, reading, facts);
    b.add(&e);
}

/// Whether the device's list gave `path`: a line whose key is `path`'s, read back from
/// the list, names it. One that can't be read back is taken for it, as its key says,
/// and the next load builds again; a key shared with a path the list gave is said in the
/// log, and the walked book listed.
fn given_by(b: *Build, path: []const u8) bool {
    assert(path.len > 0);
    const listed = b.given.with_key(path);
    if (listed.len == 0) return false;
    const list = if (b.list) |*list| list else {
        b.incomplete = true;
        return true;
    };
    for (listed) |line| {
        const listed_path = path_in_line(b, list, line.line_at) orelse {
            b.incomplete = true;
            return true;
        };
        if (std.mem.eql(u8, listed_path, path)) return true;
    }
    log.info("library: {s} shares its key with a path the device lists, and is walked", .{path});
    return false;
}

/// The path in the device's list's line at `line_at`, as the list was read (`add_catalog`),
/// in the build's row buffer until the next; null when it can't be read back.
fn path_in_line(b: *Build, list: *files.Reader, line_at: u64) ?[]const u8 {
    assert(list.fd >= 0);
    assert(line_at <= std.math.maxInt(u32)); // As `Given.note` noted it
    if (line_at >= list.size) return null; // The list shorter since
    const want: u32 = @intCast(@min(list.buffer.len, list.size - line_at));
    const chunk = list.read_at(line_at, want) catch return null;
    // A line read whole when noted: within the buffer, ending at its break or the end
    const end = std.mem.indexOfScalar(u8, chunk, '\n') orelse chunk.len;
    if (end == 0) return null;
    var row_memory = std.heap.FixedBufferAllocator.init(b.buffers.row);
    const parsed = b.places.source.parse_row(row_memory.allocator(), chunk[0..end]);
    const e = (parsed catch return null) orelse return null;
    return e.path;
}

/// Where the cover of the book at `path` is kept, beside its state in `state_dir`.
fn cover_path_for(
    state_buffer: []u8,
    cover_buffer: []u8,
    state_dir: []const u8,
    path: []const u8,
) ![:0]const u8 {
    assert(state_dir.len > 0);
    assert(path.len > 0);
    const state_path = try state.path_for(state_buffer, state_dir, path);
    return state.sibling(cover_buffer, state_path, .cover);
}

/// What the library keeps of a book noface found, read from the book or the last build.
const About = struct {
    title: []const u8,
    author: []const u8,
    series: ?catalog.Series,
    format: catalog.Format,
    cover: catalog.CoverState,
};

/// What the last build kept of a book whose file is as it was then
/// (`LastBuild.known_if`).
const Known = struct {
    about: About,
    /// Its texts are what the book says of itself, read whole: it wasn't listed by its
    /// name alone (`catalog.Format.by_name`), and its series isn't one set by hand over
    /// its own, which the record no longer has.
    whole: bool,
};

/// What the walked book at `path` says of itself: as the last build read it, when its
/// file is as it was and that was read whole (`known`); else read again, its cover as
/// the last build left it when its file is the same. Null as `read_walked` says.
fn walked_about(
    b: *Build,
    path: [:0]const u8,
    cover_path: [:0]const u8,
    known: ?Known,
    title_buffer: *[files.path_bytes_max]u8,
) ?About {
    assert(path.len > 0);
    assert(cover_path.len > 0);
    const kept = known orelse return read_walked(b, path, cover_path, title_buffer);
    if (kept.whole) return kept.about;
    // Its file as it was, unreadable now: listed as the last build listed it
    var about = read_walked(b, path, cover_path, title_buffer) orelse return kept.about;
    // Its file as it was, so its cover as made or found unmakeable, never tried again
    // after every build; but for a book read whole only now, which finds it afresh
    const first_whole = kept.about.format == .by_name and about.format != .by_name;
    if (!first_whole) about.cover = kept.about.cover;
    return about;
}

/// What the book at `path` says of itself, read by what its bytes say it is, its title
/// and series from its file's name (`catalog.file_name`, its title into `title_buffer`)
/// where it gives none. Null for a file whose bytes say it's no book noface reads, or
/// one gone or unreadable for now (the build is then marked as missing some).
fn read_walked(
    b: *Build,
    path: [:0]const u8,
    cover_path: [:0]const u8,
    title_buffer: *[files.path_bytes_max]u8,
) ?About {
    assert(path.len > 0);
    assert(cover_path.len > 0);
    const own = read_own(b, path, cover_path) orelse return null;
    const name = catalog.file_name(path);
    var about = own;
    if (own.title.len == 0) about.title = name.title_into(title_buffer);
    if (own.series == null) about.series = name.series;
    assert(about.title.len > 0); // Its own, or its file's name (`catalog.file_name`)
    return about;
}

/// What the book at `path` says of itself, by its format: its title empty where it
/// gives none.
fn read_own(b: *Build, path: [:0]const u8, cover_path: [:0]const u8) ?About {
    assert(path.len > 0);
    const data = file.map(path) catch |err| switch (err) {
        // Not read this time (gone since listed, or the drive failed): read at the next
        // load, which this one marks as built from less than is there
        error.NotFound, error.OpenFailed, error.SeekFailed => {
            b.incomplete = true;
            return null;
        },
        error.EmptyFile => return null, // No bytes: no book of any format
        // Too large to map now: listed by its name, read again at the next build, and
        // opening it says why it won't. Never mapped: no cover to make
        error.MmapFailed => return by_name_about(.none),
    };
    defer file.unmap(data);
    const kind = b.places.kind_of(data) orelse return null; // Its bytes say it's no book
    return switch (kind) {
        // One of the device's own: its catalog lists those, not noface's walk
        .device => null,
        .pdf => read_pdf(b, data, cover_path),
        .epub => read_epub(b, data, cover_path),
    };
}

/// A book listed by its name alone, nothing read of it (`catalog.Format.by_name`).
fn by_name_about(cover: catalog.CoverState) About {
    assert(cover != .failed); // Found unmakeable only once it's been tried
    return .{ .title = "", .author = "", .series = null, .format = .by_name, .cover = cover };
}

/// A PDF's title and author, from its own information; its cover, its first page, is
/// drawn as the library first shows it (`make_cover`), as an EPUB's picture is made.
/// One locked with a password is listed by its file name, without a cover, and kept as
/// locked (`catalog.Format.locked_pdf`), so opening it asks for its password straight
/// away; one damaged past reading,
/// or too large to read in the build's memory, by its name alone, read again at the
/// next build. Either way its cover is found as it's first shown.
fn read_pdf(b: *Build, data: []const u8, cover_path: [:0]const u8) About {
    assert(data.len > 0);
    const cover = cover_state(cover_path, b.places.cover);
    const text_bytes_max = index.text_bytes_max;
    const read = pdf_info.about(b.scratch.allocator(), data, text_bytes_max) catch |err|
        switch (err) {
            error.OutOfMemory => null, // No room to read it: by its name, this time
        };
    // Damaged past reading, or no room: listed by its name all the same
    const about = read orelse return by_name_about(cover);
    assert(about.title.len <= text_bytes_max); // As `about` cuts it
    if (about.locked) assert(about.title.len == 0);
    if (about.locked) assert(about.author.len == 0);
    return .{
        .title = about.title,
        .author = about.author,
        .series = null,
        .format = if (about.locked) .locked_pdf else .pdf,
        // A locked one's first page can't be drawn without its password, never kept
        .cover = if (about.locked) .none else cover,
    };
}

/// What an EPUB says of itself, read from the book without its cover's picture: a
/// cover not yet saved at the library's size is made as the library first shows it
/// (`make_cover`), so a build of thousands never decodes thousands of pictures. Null for
/// a zip that isn't an EPUB; one damaged, or too large to read in the build's memory,
/// is listed by its name alone, read again at the next build, its cover found as it's
/// first shown.
fn read_epub(b: *Build, data: []const u8, cover_path: [:0]const u8) ?About {
    assert(data.len > 0);
    assert(b.scratch.region.?.kind == .bump);
    const about = epub_package.info(b.scratch.allocator(), data, false) catch |err| switch (err) {
        // A zip that's no EPUB: no container naming a package, or none noface reads
        error.NotZip, error.NoContainer, error.NoPackage => return null,
        // An EPUB damaged, or too large to read here: listed, never dropped
        error.OutOfMemory,
        error.Truncated,
        error.Corrupt,
        error.Unsupported,
        error.MissingFile,
        error.NoSpine,
        => return by_name_about(cover_state(cover_path, b.places.cover)),
    };
    assert(about.cover == null); // Not read: made later, if it's a picture at all
    return .{
        .title = about.title,
        .author = about.author,
        .series = about.series,
        .format = .epub,
        .cover = if (about.names_cover) cover_state(cover_path, b.places.cover) else .none,
    };
}

/// A walked book's cover as the build finds it: saved, when the picture at `path` is
/// the library's own at `size` (`cover_saved`), else to be made as it's first shown.
fn cover_state(path: [:0]const u8, size: CoverSize) catalog.CoverState {
    assert(path.len > 0);
    return if (cover_saved(path, size)) .saved else .unmade;
}

/// What became of making a book's cover (`make_cover`): saved, the book has none after
/// all, it can't be made (`catalog.CoverState.failed`), or it couldn't be made now (no
/// memory, the book or the drive unreadable or full), to try again later.
pub const Made = enum { saved, none, failed, later };

/// Makes the library's cover of the book at `book`, by what its bytes say it is: an
/// EPUB's picture, or a PDF's first page, saved at `cover_path` at `size`, over any
/// saved before, made in `scratch` and its pictures decoded in `decoders`, both let go
/// of after: memory of its own, so it can be made on any thread. For a book whose cover
/// is made as it's first shown (`catalog.CoverState.unmade`).
pub fn make_cover(
    scratch: *memory.Budget,
    decoders: *memory.Budget,
    book: [:0]const u8,
    cover_path: [:0]const u8,
    size: CoverSize,
    kind_of: *const book_model.KindOf,
) Made {
    assert(book.len > 0);
    assert(cover_path.len > 0);
    assert(scratch.region.?.kind == .bump);
    assert(decoders.region.?.kind == .bump);
    const at = scratch.mark();
    defer scratch.rewind(at);
    const decoders_at = decoders.mark();
    defer {
        decoders.rewind(decoders_at);
        // A large picture's pages handed back: the next cover may need none of them
        decoders.region.?.give_back_past_end();
    }
    const lent = pdf_cover.decoders_in(decoders);
    const data = file.map(book) catch return .later;
    defer file.unmap(data);
    const kind = kind_of(data) orelse return .failed; // Not a book any more
    const alloc = scratch.allocator();
    const png = switch (kind) {
        .epub => if (epub_picture(alloc, data)) |picture|
            pdf_cover.of_picture(alloc, lent, picture, size.width, size.height)
        else |err|
            err,
        .pdf => pdf_cover.first_page(alloc, lent, data, size.width, size.height),
        .device => return .failed, // The device's own: its catalog gives its cover
    } catch |err| return switch (err) {
        error.OutOfMemory => .later,
        error.NotAPicture, error.NotDrawn => .failed,
        error.NoCover => .none,
    };
    assert(png.len > 0);
    if (file.write_small(cover_path, png)) return .saved;
    log.info("library: a cover not saved", .{});
    return .later;
}

/// The EPUB in `data`'s cover picture, its bytes as the book keeps them, read in
/// `alloc`: `NoCover` for one it hasn't, or can't be found in a damaged book.
fn epub_picture(
    alloc: std.mem.Allocator,
    data: []const u8,
) error{ OutOfMemory, NoCover }![]const u8 {
    assert(data.len > 0);
    const picture = epub_package.cover_of(alloc, data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoCover, // Damaged past finding it: none to show
    } orelse return error.NoCover;
    assert(picture.len > 0);
    return picture;
}

/// The size covers are saved at (`Places.cover`).
pub const CoverSize = struct { width: u32, height: u32 };

/// Whether the cover saved at `path` is the library's own: as large as fits `size`, in
/// its shape, as `make_cover` makes them, by the drawing it would be made by now
/// (render/cover.zig `drawn_by`). Any other is made again over it: a cover saved by an
/// older noface at another size or drawn otherwise, or made for another screen's size.
fn cover_saved(path: [:0]const u8, size: CoverSize) bool {
    assert(size.width > 0);
    assert(size.height > 0);
    const data = file.map(path) catch return false;
    defer file.unmap(data);
    const saved = picture_header.size(data) orelse return false;
    const within = saved.width <= size.width and saved.height <= size.height;
    const fitted = within and (saved.width == size.width or saved.height == size.height);
    return fitted and pdf_cover.drawn_now(data);
}

/// A device book's row with how far noface had it, as the last build kept it: its time
/// read, and its percent, date and time left while they were noface's and the stock
/// reader hasn't read it since. A place merged after replaces them all; one that can't
/// be read leaves them, never the book shown unread.
fn kept_reading(e: *catalog.Entry, last: Kept) void {
    assert(e.origin == .device);
    assert(last.progress.percent <= 100);
    e.seconds_read = last.progress.seconds_read;
    e.wpm = last.progress.wpm; // The book's own speed, whoever's the place is
    // The record's date the device's own then: the list's numbers are the newer
    if (!state.outside_newer(last.progress.last, last.device_last)) return;
    // The stock reader read it since
    if (state.outside_newer(e.device_last, last.progress.last)) return;
    e.percent = last.progress.percent;
    e.last = last.progress.last;
    e.words_left = last.progress.words_left;
}

/// What the last build's record kept of a book: how far the reader was, and the
/// device's own date then, to tell whose that was.
const Kept = struct { progress: catalog.Progress, device_last: u64 };

/// A found book's entry, as `about` says it, its file as `facts` say.
fn walked_entry(
    path: [:0]const u8,
    about: *const About,
    cover_path: [:0]const u8,
    reading: catalog.Progress,
    facts: calls.Facts,
) catalog.Entry {
    assert(path.len > 0);
    assert(reading.percent <= 100);
    // Added when its file was put here: its change time, none before 1970
    const added: u64 = @intCast(@max(facts.modified_s, 0));
    const e: catalog.Entry = .{
        .path = path,
        .title = about.title,
        .author = about.author,
        .percent = reading.percent,
        .last = reading.last,
        .finished = reading.finished,
        .seconds_read = reading.seconds_read,
        .words_left = reading.words_left,
        .wpm = reading.wpm,
        // Where its picture is kept or to be, whatever its state: made there later
        .thumbnail = cover_path,
        .cover = about.cover,
        .file_size = facts.size,
        .file_modified = facts.modified_s,
        .added = added,
        .series = about.series,
        .origin = .{ .walked = about.format },
    };
    assert(e.origin == .walked);
    e.cover_invariants();
    return e;
}

/// The books of the last build, their ids sorted by their path's hash, to find each by
/// halves: what was read of a walked book whose file hasn't changed needn't be read
/// again, and how far the reader is in every book is kept, should their place not merge.
const LastBuild = struct {
    ix: *const index.Index,
    keys: PathKeys(Item),

    fn sort(ix: *const index.Index, items: []Item) LastBuild {
        const keys = by_path_key(ix, items, key);
        assert(keys.sorted.len <= ix.header.records());
        return .{ .ix = ix, .keys = keys };
    }

    /// The last build's record of the book at `path`, if it had one.
    fn find(read: *const LastBuild, path: []const u8) ?u32 {
        assert(path.len > 0);
        assert(read.keys.sorted.len <= read.ix.header.records());
        for (read.keys.with(key(path))) |item| {
            if (std.mem.eql(u8, read.ix.entry(item.id).path, path)) return item.id;
        }
        return null;
    }

    /// Whether record `id`'s book, walked to then, has had its file changed since, now
    /// `facts`: copied over, or replaced by another under the same name.
    fn file_changed(read: *const LastBuild, id: u32, facts: calls.Facts) bool {
        assert(id < read.ix.header.records());
        const r = read.ix.record(id);
        if (r.flags.origin == .device) return false; // No file of its own kept
        if (r.file_size != facts.size) return true;
        return r.file_modified != facts.modified_s;
    }

    /// What record `id` kept of its book, if the file is as it was then: its cover as
    /// made since, if it was, and still there as made at `size`.
    fn known_if(read: *const LastBuild, id: u32, facts: calls.Facts, size: CoverSize) ?Known {
        assert(id < read.ix.header.records());
        const r = read.ix.record(id);
        if (r.flags.origin == .device) return null; // Not walked to then
        if (read.file_changed(id, facts)) return null;
        const e = read.ix.entry(id);
        const format = e.origin.walked; // Walked to, as its record says
        // A picture removed behind noface's back, or saved at another size, is made
        // again as the library first shows it, never a missing file shown or mapped
        const cover = if (e.cover == .saved) cover_state(e.thumbnail.?, size) else e.cover;
        return .{
            .about = .{
                .title = e.title,
                .author = e.author,
                .series = e.series,
                .format = format,
                .cover = cover,
            },
            .whole = format != .by_name and !r.flags.series_by_hand,
        };
    }

    /// What record `id` kept of its book's reading.
    fn reading(read: *const LastBuild, id: u32) Kept {
        assert(id < read.ix.header.records());
        const e = read.ix.entry(id);
        assert(e.percent <= 100); // The record's, checked as the index opened
        return .{ .progress = .of(e), .device_last = e.device_last };
    }

    fn key(path: []const u8) u32 {
        return path_key(path_seeds.last_build, path);
    }
};

/// Books' paths held as 32-bit keys, each in an `Entry` beside what it's for (a book's
/// id, where a line of the device's list starts), sorted by key so a path's are found
/// by halves, 8 bytes a book however long its path. Two paths may share a key: whoever
/// looks one up compares each found whole.
fn PathKeys(comptime Entry: type) type {
    comptime assert(@FieldType(Entry, "key") == u32);
    comptime assert(@sizeOf(Entry) == 8);
    return struct {
        sorted: []const Entry,

        const Keys = @This();

        /// `entries`, sorted by key in place, to look up.
        fn sort(entries: []Entry) Keys {
            assert(entries.len <= std.math.maxInt(u32)); // Books, or a list's lines
            std.mem.sort(Entry, entries, {}, less);
            assert(std.sort.isSorted(Entry, entries, {}, less));
            return .{ .sorted = entries };
        }

        /// The entries with `key`: none, one, or the few sharing it.
        fn with(keys: Keys, key: u32) []const Entry {
            const range = std.sort.equalRange(Entry, keys.sorted, key, order);
            assert(range[0] <= range[1]);
            const found = keys.sorted[range[0]..range[1]];
            if (found.len > 0) assert(found[0].key == key);
            if (found.len > 0) assert(found[found.len - 1].key == key);
            return found;
        }

        fn less(_: void, a: Entry, b: Entry) bool {
            return a.key < b.key;
        }

        fn order(key: u32, entry: Entry) std.math.Order {
            return std.math.order(key, entry.key);
        }
    };
}

/// `path`'s key under `seed` (`path_seeds`), as `PathKeys` holds it.
fn path_key(seed: u64, path: []const u8) u32 {
    assert(path.len > 0);
    return @truncate(std.hash.Wyhash.hash(seed, path));
}

/// A state file's key (`state.key_for`, `state.key_by_name`) as `PathKeys` holds it: its
/// high half.
fn high_half(key: u64) u32 {
    return @truncate(key >> 32);
}

/// The books on this device, their ids sorted by their state file's key's high half, at
/// `items`' start, to find each by halves. Only those on the device: a book downloading
/// has no place to merge, nor a series to set, until it's here.
fn by_state_key(ix: *const index.Index, items: []Item) PathKeys(Item) {
    assert(items.len >= ix.header.records());
    var count: u32 = 0;
    for (0..ix.header.records()) |i| {
        const id: u32 = @intCast(i);
        const e = ix.entry(id);
        if (!e.is_local() or !has_path(e)) continue;
        items[count] = .{ .id = id, .key = high_half(state.key_for(e.path)) };
        count += 1;
    }
    assert(count <= ix.header.local);
    return .sort(items[0..count]);
}

/// The books with a path, on the device or downloading, their ids sorted by `key_of`
/// their path, at `items`' start, to find each by halves.
fn by_path_key(
    ix: *const index.Index,
    items: []Item,
    comptime key_of: fn ([]const u8) u32,
) PathKeys(Item) {
    assert(items.len >= ix.header.records());
    var count: u32 = 0;
    for (0..ix.header.records()) |i| {
        const id: u32 = @intCast(i);
        const e = ix.entry(id);
        if (!has_path(e)) continue;
        items[count] = .{ .id = id, .key = key_of(e.path) };
        count += 1;
    }
    assert(count <= ix.header.records());
    return .sort(items[0..count]);
}

/// Whether book `e` has a path to be found by: a book in the cloud has none.
fn has_path(e: catalog.Entry) bool {
    return e.path.len > 0;
}

/// The series set by hand, each over the book it names: its texts again with the
/// series, at the text file's end, and its record pointing to them.
fn apply_overrides(
    ix: *index.Index,
    buffers: *const Buffers,
    items: []Item,
    places: Places,
) !void {
    var series_buffer: [files.path_bytes_max]u8 = undefined;
    const series_path = try overrides.file_path(&series_buffer, places.state_dir);
    var lines: files.Lines = .{
        .reader = files.Reader.open(series_path, buffers.lines) catch return, // None set
    };
    defer lines.close();
    const sorted = by_state_key(ix, items);
    assert(sorted.sorted.len <= ix.header.local);
    for (0..lines.left_max()) |_| {
        const line = (try lines.next()) orelse break;
        var one = std.heap.FixedBufferAllocator.init(buffers.row);
        const list = overrides.parse(one.allocator(), line) catch continue;
        if (list.len != 1) continue; // Not a line of the file's
        try set_series(ix, buffers, sorted, list[0]);
    }
    assert(ix.text_file.len == ix.header.text_size); // Mapped again for each one set
}

/// Sets the series of the book at the override's path, if it's here: its texts written
/// again at the text file's end, mapped, and then its record pointed at them.
fn set_series(
    ix: *index.Index,
    buffers: *const Buffers,
    sorted: PathKeys(Item),
    o: overrides.Override,
) !void {
    assert(o.path.len > 0);
    for (sorted.with(high_half(state.key_for(o.path)))) |item| {
        var e = ix.entry(item.id);
        if (!std.mem.eql(u8, e.path, o.path)) continue;
        e.series = o.series;
        const len = index.write_blob(buffers.blob, &e);
        // The text file keeps to its most here as in `Build.add`: past it the book keeps
        // the series it has, where growing past it would fail the whole build
        if (ix.header.text_size + len > index.text_file_bytes_max) {
            log.info("library: series of {s} not set, the index is full", .{o.path});
            return;
        }
        var path_buffer: [files.path_bytes_max]u8 = undefined;
        var text = try file.Writer.append(
            try path_in(&path_buffer, ix.dir, "text"),
            buffers.text,
        );
        const offset = text.size;
        text.write(buffers.blob[0..len]);
        try ix.grow_text(try text.finish());
        var r = ix.record(item.id);
        r.text_offset = offset;
        r.text_len = len;
        r.series_index = if (o.series) |s| s.index else 0;
        r.flags.series_by_hand = true;
        try ix.write_record(item.id, &r);
        // Reads back as set: in a series, or not
        assert((ix.entry(item.id).series == null) == (o.series == null));
    }
}

/// What noface keeps of each book, from one walk of the data folder a load: each place
/// is merged into its book's record as it's found, only the books with a state file
/// read and nothing kept of them, so the memory is the books', however many files there
/// are; and the files an older noface named by a book's file name (`state.key_by_name`)
/// are noted, to go to the names its whole path gives (`state.key_for`) once the walk
/// is over (`rename_key`). Every load looks, so a move cut short goes on at the next.
/// `complete` is whether the index holds every book on the device.
pub fn sync_states(
    ix: *const index.Index,
    items: []Item,
    places: Places,
    scratch: *memory.Budget,
    complete: bool,
) !void {
    assert(places.state_dir.len > 0);
    assert(items.len >= ix.header.records()); // Room to sort every book
    var walk: Walk = .{
        .merge = .{ .ix = ix, .sorted = by_state_key(ix, items), .state_dir = places.state_dir },
        .named = try name_keys(scratch.allocator(), ix),
        .alloc = scratch.allocator(),
        .heartbeat = places.heartbeat,
        .beat_us = os.now_us(),
    };
    var folder_buffer: [files.path_bytes_max]u8 = undefined;
    const state_dir = places.state_dir;
    const folder = try std.fmt.bufPrintSentinel(&folder_buffer, "{s}", .{state_dir}, 0);
    // What's listed is merged and moved; a book missed is, at the next load
    const whole = calls.each_entry(folder.ptr, &walk, Walk.entry) == .whole;
    if (walk.failed) return error.OutOfMemory;
    // Each key once, whichever of its kinds were listed
    std.mem.sort(u64, walk.old.items, {}, std.sort.asc(u64));
    const keys = unique(walk.old.items);
    // The merge's order no longer needed: a place copied now is merged by its book
    const by_name = by_path_key(ix, items, name_key);
    walk.merge.sorted = .{ .sorted = &.{} };
    var first_error: ?RenameError = null;
    for (keys) |key| {
        if (places.heartbeat) |path| heartbeat.beat_when_due(path, &walk.beat_us);
        // One key's files failing to move leaves the others to move
        rename_key(ix, state_dir, key, by_name, complete, &walk.merge) catch |err| {
            log.info("library: files of {x:0>16} not moved ({s})", .{ key, @errorName(err) });
            if (first_error == null) first_error = err;
        };
    }
    if (walk.merge_failed) return error.CantMerge;
    if (first_error) |err| return err;
    if (!whole) return error.CantList;
}

/// The data folder walked once: each place merged, each file named by a book's file
/// name noted.
const Walk = struct {
    merge: Merge,
    named: []const u64, // Every book's file-name key, sorted
    alloc: std.mem.Allocator,
    old: std.ArrayList(u64) = .empty,
    heartbeat: ?[*:0]const u8, // As `Places.heartbeat`: thousands of files are slow
    beat_us: u64, // When it last beat, or started
    failed: bool = false, // Out of memory: what was noted isn't all
    merge_failed: bool = false,

    fn entry(w: *Walk, name: []const u8, is_dir: bool) void {
        assert(name.len > 0);
        if (w.heartbeat) |path| heartbeat.beat_when_due(path, &w.beat_us);
        if (is_dir or w.failed) return;
        for (std.enums.values(state.Kind)) |kind| {
            const key = state.key_of_name(name, kind) orelse continue;
            if (kind == .state) {
                w.merge.merge_key(key) catch {
                    w.merge_failed = true;
                };
            }
            if (std.sort.binarySearch(u64, w.named, key, order_u64) != null) {
                const before = w.old.items.len;
                w.old.append(w.alloc, key) catch {
                    w.failed = true;
                    return;
                };
                assert(w.old.items.len == before + 1);
            }
            return;
        }
    }
};

fn order_u64(a: u64, b: u64) std.math.Order {
    return std.math.order(a, b);
}

/// Every book's file-name key (`state.key_by_name`), sorted, each once: of a book on
/// the device or downloading, which has a path.
fn name_keys(alloc: std.mem.Allocator, ix: *const index.Index) ![]const u64 {
    assert(ix.header.records() <= index.books_max);
    var keys: std.ArrayList(u64) = .empty;
    for (0..ix.header.records()) |i| {
        const e = ix.entry(@intCast(i));
        if (e.path.len == 0) continue;
        try keys.append(alloc, state.key_by_name(e.path));
    }
    std.mem.sort(u64, keys.items, {}, std.sort.asc(u64));
    const once = unique(keys.items);
    assert(once.len <= ix.header.records());
    return once;
}

/// A path's file-name key (`state.key_by_name`) as `PathKeys` holds it: its high half.
fn name_key(path: []const u8) u32 {
    assert(path.len > 0);
    return high_half(state.key_by_name(path));
}

/// `sorted`'s values each once, in place: the start of it.
fn unique(sorted: []u64) []u64 {
    if (sorted.len == 0) return sorted;
    var kept: u32 = 1;
    for (sorted[1..]) |value| {
        assert(value >= sorted[kept - 1]); // Sorted, so a repeat is beside its first
        if (value == sorted[kept - 1]) continue;
        sorted[kept] = value;
        kept += 1;
    }
    assert(kept <= sorted.len);
    return sorted[0..kept];
}

/// What moving one key's files can fail with (`rename_key`).
const RenameError = @typeInfo(@typeInfo(@TypeOf(rename_key)).@"fn".return_type.?)
    .error_union.error_set;

/// The files named by file-name key `key` given to the books of that name: each on the
/// device gets a copy of each kind, never over one it has, its place merged; a cover or
/// page breaks, made again anyway, just go. The old files go once every book of that
/// name is here, from an index that's `complete`: till then, one downloading or not yet
/// listed finds them. Its place last, so while it's there, so is the key.
fn rename_key(
    ix: *const index.Index,
    state_dir: []const u8,
    key: u64,
    by_name: PathKeys(Item),
    complete: bool,
    merge: *Merge,
) !void {
    var twins: u32 = 0;
    var here: u32 = 0;
    for (by_name.with(high_half(key))) |item| {
        const e = ix.entry(item.id);
        if (state.key_by_name(e.path) != key) continue; // Same high half, another name
        twins += 1;
        if (e.is_local()) here += 1;
    }
    assert(here <= twins);
    if (here == 0) return; // None of its books here: kept till one is
    const done = complete and here == twins;
    // In `state.Kind`'s order: remade ones, then the notes, then the place
    for (std.enums.values(state.Kind)) |kind| {
        var from_buffer: [files.path_bytes_max]u8 = undefined;
        const from = try state.file_path(&from_buffer, state_dir, kind, key);
        switch (file.presence(from)) {
            .absent => {},
            .unknown => return error.CantRead, // Tried again at the next load
            .here => {
                const remade = kind.remade();
                if (!remade) try copy_to_twins(ix, state_dir, kind, from, key, by_name, merge);
                if (remade or done) {
                    if (os.failed(calls.unlink(from))) return error.CantRemove;
                }
            },
        }
    }
}

/// `from` (of `kind`, named by file-name key `key`) copied to each book of that name on
/// the device that hasn't one, a place merged into the book's record as it lands.
fn copy_to_twins(
    ix: *const index.Index,
    state_dir: []const u8,
    kind: state.Kind,
    from: [:0]const u8,
    key: u64,
    by_name: PathKeys(Item),
    merge: *Merge,
) !void {
    assert(state_dir.len > 0);
    assert(by_name.sorted.len <= ix.header.records());
    for (by_name.with(high_half(key))) |item| {
        const e = ix.entry(item.id);
        if (state.key_by_name(e.path) != key or !e.is_local()) continue;
        var state_buffer: [files.path_bytes_max]u8 = undefined;
        const own_state = try state.path_for(&state_buffer, state_dir, e.path);
        var to_buffer: [files.path_bytes_max]u8 = undefined;
        const to = try state.sibling(&to_buffer, own_state, kind);
        assert(!std.mem.eql(u8, from, to)); // A whole path's name is never a file name's
        switch (file.presence(to)) {
            .here => continue, // Saved under its new name already: newer
            .unknown => return error.CantRead, // Maybe there: never written over
            .absent => {},
        }
        if (!file.copy_file(from, to)) return error.CantCopy;
        // Merged now: the walk listed the folder before it was there
        if (kind == .state) try merge.merge_at(item.id, to);
    }
}

const Merge = struct {
    ix: *const index.Index,
    sorted: PathKeys(Item),
    state_dir: []const u8,

    fn merge_key(m: *Merge, key: u64) !void {
        assert(m.state_dir.len > 0);
        var path_buffer: [files.path_bytes_max]u8 = undefined;
        const path = try state.file_path(&path_buffer, m.state_dir, .state, key);
        // Read only for a book here: the drive is slow, and a file may be a deleted book's
        // Books whose keys share a high half: only the one with the whole key is merged
        for (m.sorted.with(high_half(key))) |item| {
            if (state.key_for(m.ix.entry(item.id).path) != key) continue; // Same high half
            try m.merge_at(item.id, path);
        }
    }

    /// The place at `path` merged into book `id`'s record. One there but unreadable is
    /// left out: merged as a fresh place, the record would show the book unread.
    fn merge_at(m: *Merge, id: u32, path: [:0]const u8) !void {
        assert(id < m.ix.header.records());
        assert(path.len > 0);
        var kept = file.Kept.at(path);
        const saved = state.load(&kept);
        if (kept.known) try m.write_merged(id, saved);
    }

    fn write_merged(m: *Merge, id: u32, saved: state.State) !void {
        assert(id < m.ix.header.records());
        var r = m.ix.record(id);
        const before = r;
        merged(&r, saved);
        // By bytes: a series with no number keeps NaN, which no float equals
        const same = std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(&r));
        if (!same) try m.ix.write_record(id, &r);
    }
};

/// A local book's record with what noface saved of it, as the library has always
/// merged them: a walked book's place is noface's; a device book's is the device's
/// unless noface read it since.
fn merged(r: *index.Record, saved: state.State) void {
    r.invariants();
    if (r.flags.availability != @backingInt(catalog.Availability.local)) return;
    r.seconds_read = saved.seconds;
    r.set_words_left(saved.words_left);
    r.set_wpm(book_wpm(saved)); // The book's own, whoever's the place is
    if (r.flags.origin != .device) {
        r.percent = @intCast(@min(saved.percent orelse 0, 100));
        r.last = saved.opened;
        r.flags.finished = saved.finished;
        return;
    }
    r.percent = r.device_percent;
    r.last = r.device_last;
    // Read on another device since the stock reader here: as far in as its place is
    if (outside_percent(r, saved)) |percent| {
        r.percent = percent;
        r.last = r.outside_last;
    }
    if (state.prefer_outside(saved, r.last)) {
        // The place is the stock reader's, so what noface counted from its own is old
        r.set_words_left(null);
        return;
    }
    if (saved.percent) |p| r.percent = @intCast(@min(p, 100));
    r.last = @max(r.last, saved.opened);
    assert(r.percent <= 100);
}

/// The book's own speed saved with its place, once learned.
fn book_wpm(saved: state.State) ?u32 {
    return stats.BookSpeed.of(saved.speed_pages, saved.speed_words, saved.speed_ms).wpm();
}

/// How far in the device's latest place from any device is, when it's later than the
/// stock reader's own and noface saved where the book ends in the device's numbering.
fn outside_percent(r: *const index.Record, saved: state.State) ?u8 {
    assert(r.flags.origin == .device); // A device book's
    if (r.outside_last <= r.device_last) return null; // The stock reader's is as new
    const end = saved.outside_end orelse return null;
    if (end == 0) return null; // A book of one place: nothing to say how far
    const percent = @min(@as(u64, r.outside_short) * 100 / end, 100);
    assert(percent <= 100);
    return @intCast(percent);
}

test "a saved place's words left are kept, unless the stock reader read the book since" {
    const book: catalog.Entry = .{
        .path = "/mnt/us/documents/Dune.kfx",
        .title = "Dune",
        .author = "",
        .percent = 10,
        .last = 0,
        .device_percent = 10,
        .device_last = 1_800_000_000,
    };
    const saved: state.State = .{
        .para = 4,
        .percent = 40,
        .opened = 1_700_000_000,
        .words_left = 9000,
    };
    // The stock reader read it last: its place, and no words left from noface's
    var r = index.record_of(&book, 0, 0);
    merged(&r, saved);
    try std.testing.expectEqual(@as(u8, 10), r.percent);
    try std.testing.expect(!r.flags.words_known);
    // Read in noface last: noface's place, and the words left from it
    var newer = saved;
    newer.opened = 1_900_000_000;
    r = index.record_of(&book, 0, 0);
    merged(&r, newer);
    try std.testing.expectEqual(@as(u8, 40), r.percent);
    try std.testing.expect(r.flags.words_known);
    try std.testing.expectEqual(@as(u64, 9000), r.words_left);
    // An EPUB's place is always noface's
    var an_epub = book;
    an_epub.path = "/mnt/us/documents/Dune.epub";
    an_epub.origin = .{ .walked = .epub };
    r = index.record_of(&an_epub, 0, 0);
    merged(&r, saved);
    try std.testing.expectEqual(@as(u64, 9000), r.words_left);
}

test "a book read by its percent before the mark alone said so shows read, once" {
    const book: catalog.Entry = .{
        .path = "/mnt/us/documents/Dune.epub",
        .title = "Dune",
        .author = "",
        .percent = 0,
        .last = 0,
        .origin = .{ .walked = .epub },
    };
    const cases = [_]struct { file: []const u8, read: bool }{
        .{ .file = "para 4\npercent 99\nopened 9\n", .read = true },
        .{ .file = "para 4\npercent 100\nopened 9\n", .read = true },
        .{ .file = "para 4\npercent 98\nopened 9\n", .read = false },
        // Marked unread since the step: it says how it marks, and stays unread
        .{ .file = "para 0\npercent 100\nopened 9\nfinished 0\nmarks 2\n", .read = false },
    };
    for (cases) |case| {
        var r = index.record_of(&book, 0, 0);
        merged(&r, state.parse(case.file));
        try std.testing.expectEqual(case.read, r.flags.finished);
    }
}

test "a place read on another device since shows how far in it is, by the book's end noface saved" {
    const book: catalog.Entry = .{
        .path = "/mnt/us/documents/Dune.kfx",
        .title = "Dune",
        .author = "",
        .percent = 10,
        .last = 0,
        .device_percent = 10,
        .device_last = 1_700_000_000,
        .outside = .{ .short = 6000, .last = 1_900_000_000 },
    };
    const saved: state.State = .{
        .para = 4,
        .percent = 40,
        .opened = 1_800_000_000,
        .words_left = 9000,
        .outside_end = 10_000,
    };
    // The phone read it last: its place, 60% in, and no words left from noface's
    var r = index.record_of(&book, 0, 0);
    merged(&r, saved);
    try std.testing.expectEqual(@as(u8, 60), r.percent);
    try std.testing.expectEqual(@as(u64, 1_900_000_000), r.last);
    try std.testing.expect(!r.flags.words_known);
    // Without the book's end there's no saying how far: the stock reader's or noface's
    var no_end = saved;
    no_end.outside_end = null;
    r = index.record_of(&book, 0, 0);
    merged(&r, no_end);
    try std.testing.expectEqual(@as(u8, 40), r.percent);
    // The place noface kept outside, with its own save's time, is noface's
    var kept = book;
    kept.outside = .{ .short = 6000, .last = 1_800_000_000 };
    r = index.record_of(&kept, 0, 0);
    merged(&r, saved);
    try std.testing.expectEqual(@as(u8, 40), r.percent);
    try std.testing.expect(r.flags.words_known);
}

test "an index is written as its version's recorded print" {
    // A change to how a record, a blob or the header is written, or to what a build
    // works out of a book (its title, author, series, format, cover, file), changes
    // this: raise `index.file_format`'s version, so every reader's index is built again,
    // and record the new print in `index.made_by_print`. Built from a folder of an EPUB,
    // a PDF and a book listed by its name; what moves with where and when it's built
    // (its folder, its files' times, the build) is left out
    var root_buffer: [64]u8 = undefined;
    const root = try test_paths.folder_path(&root_buffer, "print");
    var t: TestBuild = undefined;
    try t.init(root);
    defer t.deinit();
    var ix = try build(&t.buffers, &t.items, &t.scratch_budget, t.places, .{}, null);
    defer ix.close();
    try std.testing.expectEqual(@as(u32, test_books.len), ix.header.count);
    const torn = ix.entry(test_id_of(&ix, test_books[2][0]));
    try std.testing.expectEqual(catalog.Origin{ .walked = .by_name }, torn.origin);
    try std.testing.expectEqualStrings("Saga", torn.series.?.name); // From its name
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try test_print_into(std.testing.allocator, &bytes, &ix, @intCast(root.len));
    const print = saved_file.print(bytes.items);
    try saved_file.expect_print("index", index.made_by_print, print);
}

test "a PDF's cover short of memory for its picture is made later, never saved blank" {
    // Once a picture memory couldn't hold was passed over and the page drawn without
    // it, so a scanned book's cover was saved white, never made again
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var paths: [2][64]u8 = undefined;
    const book = try test_paths.file_path(&paths[0], "scan-book");
    const cover = try test_paths.file_path(&paths[1], "scan-cover");
    const scanned = try pdf_cover.test_wide_picture_pdf(alloc);
    try std.testing.expect(file.write_small(book, scanned));
    defer files.remove(book);
    defer files.remove(cover);
    const size: CoverSize = .{ .width = 270, .height = 360 };
    // Room for the cover's document, rooms and fonts, not its picture's row and grays
    const short_bytes = pdf_cover.test_short_bytes;
    var short = try memory.Region.reserve("library scratch", .bump, short_bytes);
    defer short.release();
    var short_budget: memory.Budget = .{
        .name = "library scratch",
        .region = &short,
        .limit = short.bytes.len,
    };
    // The cover's own decoders, as the library lends them (setup.zig `cover_decoders`)
    var decoders_region = try memory.Region.reserve("cover decoders", .bump, test_decoders_bytes);
    defer decoders_region.release();
    var decoders: memory.Budget = .{
        .name = "cover decoders",
        .region = &decoders_region,
        .limit = test_decoders_bytes,
    };
    const made_short = make_cover(&short_budget, &decoders, book, cover, size, test_kind);
    try std.testing.expectEqual(Made.later, made_short);
    try std.testing.expect(!file.exists(cover));
    // In the room a cover's drawing takes, it's made
    var whole = try memory.Region.reserve("library scratch", .bump, pdf_cover.first_page_bytes);
    defer whole.release();
    var budget: memory.Budget = .{
        .name = "library scratch",
        .region = &whole,
        .limit = whole.bytes.len,
    };
    const made = make_cover(&budget, &decoders, book, cover, size, test_kind);
    try std.testing.expectEqual(Made.saved, made);
    try std.testing.expect(file.exists(cover));
    try std.testing.expectEqual(@as(u64, 0), decoders.live); // Let go of after each
}

/// The tests' cover decoders: a picture's whole workspace, as the app's.
const test_decoders_bytes: u32 = pdf_cover.decoders_region_bytes;

/// The books `TestBuild` puts in its documents folder, by name, with their bytes: an
/// EPUB, a PDF, and one damaged, listed by its name.
const test_books = [_][2][]const u8{
    .{ "Book.epub", @embedFile("../testdata/scenario.epub") },
    .{ "Pages.pdf", @embedFile("../testdata/pages.pdf") },
    .{ "Torn -- A Writer -- Saga #2.pdf", "%PDF-1.7\n1 0 obj nothing more" },
};

/// What `ix`'s print is made of, into `out`: a head, then each book's record and
/// texts, in `test_books`' order, and the header, each without what moves with the
/// folder it was built in (the first `root_len` bytes of each path), its files' times
/// and the build.
fn test_print_into(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    ix: *const index.Index,
    root_len: u32,
) !void {
    assert(ix.header.count == test_books.len);
    try out.appendSlice(alloc, std.mem.asBytes(&index.file_format.head(1)));
    for (test_books) |book| {
        const id = test_id_of(ix, book[0]);
        var e = ix.entry(id);
        e.path = e.path[root_len..];
        // Its cover's name is keyed by its whole path's hash (`state.key_for`): its
        // folder's, then, without the key
        const cover = e.thumbnail.?;
        const unkeyed = cover[root_len..std.mem.lastIndexOfScalar(u8, cover, '-').?];
        var cover_buffer: [files.path_bytes_max]u8 = undefined;
        e.thumbnail = try std.fmt.bufPrintSentinel(&cover_buffer, "{s}", .{unkeyed}, 0);
        var blob: [index.blob_bytes_max]u8 = undefined;
        const len = index.write_blob(&blob, &e);
        var r = ix.record(id);
        r.text_offset = 0;
        r.text_len = 0;
        r.added = 0;
        r.file_modified = 0;
        r.checksum = 0;
        try out.appendSlice(alloc, std.mem.asBytes(&r));
        try out.appendSlice(alloc, blob[0..len]);
    }
    var header = ix.header;
    header.head = index.file_format.head(1);
    header.sources.walked = 0;
    header.sources.places = 0;
    header.text_size = 0;
    header.checksum = 0;
    try out.appendSlice(alloc, std.mem.asBytes(&header));
}

/// The id of the book whose file is named `name` in `ix`.
fn test_id_of(ix: *const index.Index, name: []const u8) u32 {
    assert(name.len > 0);
    for (0..ix.header.count) |i| {
        const id: u32 = @intCast(i);
        if (std.mem.endsWith(u8, ix.entry(id).path, name)) return id;
    }
    unreachable; // Each test book is listed
}

/// A build's memory and places, over a folder of `test_books` in /tmp.
const TestBuild = struct {
    region: memory.Region,
    budget: memory.Budget,
    scratch: memory.Region,
    scratch_budget: memory.Budget,
    buffers: Buffers,
    items: [test_books.len]Item,
    paths: [folders.len][files.path_bytes_max]u8,
    places: Places,

    /// Its folders, under its root (`test_paths.folder_path`), each made before those
    /// under it.
    const folders = [_][]const u8{ "", "/documents", "/state", "/state/library" };

    fn init(t: *TestBuild, root: [:0]const u8) !void {
        assert(root.len > 0);
        const unit = memory.unit_bytes;
        const bytes: u32 = @intCast(std.mem.alignForward(u64, Buffers.bytes_max, unit));
        t.region = try .reserve("test build", .heap, bytes);
        t.budget = .{ .name = "test build", .region = &t.region, .limit = t.region.bytes.len };
        t.buffers = try .init(&t.budget);
        t.scratch = try .reserve("test build scratch", .bump, test_scratch_bytes);
        t.scratch_budget = .{
            .name = "test build scratch",
            .region = &t.scratch,
            .limit = t.scratch.bytes.len,
        };
        var made: [folders.len][:0]const u8 = undefined;
        for (folders, &t.paths, &made) |folder, *path, *at| {
            at.* = try std.fmt.bufPrintSentinel(path, "{s}{s}", .{ root, folder }, 0);
            _ = calls.mkdir(at.*, 0o755); // Ignored: the writes below say if it's missing
        }
        for (test_books) |book| {
            var path: [files.path_bytes_max]u8 = undefined;
            const at = try path_in(&path, made[1], book[0]);
            if (!file.write_small(at, book[1])) return error.CantWrite;
        }
        const source: catalog.Source = .{
            .path = test_catalog,
            .parse_row = test_no_row,
            .downloaded = test_never,
        };
        t.places = .{
            .source = source,
            .documents = made[1],
            .skipped_folders = &.{},
            .state_dir = made[2],
            .dir = made[3],
            .heartbeat = null,
            .cover = .{ .width = test_cover_side, .height = test_cover_side },
            .kind_of = test_kind,
        };
    }

    fn deinit(t: *TestBuild) void {
        assert(folders[0].len == 0); // The first is the root
        const root = std.mem.sliceTo(&t.paths[0], 0);
        test_paths.remove_folder(t.paths[0][0..root.len :0]);
        t.scratch.release();
        t.region.release();
    }
};

/// A build's scratch in the tests: one small book read at a time.
const test_scratch_bytes = 4 << 20;
/// No device list: its path is never there.
const test_catalog = "/nonexistent/noface-test-catalog";
/// No cover is saved by a build: any size is the library's.
const test_cover_side = 1;

fn test_no_row(_: std.mem.Allocator, _: []const u8) error{OutOfMemory}!?catalog.Entry {
    return null;
}

fn test_never(_: [:0]const u8) bool {
    return false;
}

/// A book's kind by its first bytes, as formats.zig `kind` tells the test books.
fn test_kind(data: []const u8) ?book_model.Kind {
    if (std.mem.startsWith(u8, data, "%PDF-")) return .pdf;
    if (std.mem.startsWith(u8, data, &std.zip.local_file_header_sig)) return .epub;
    return null;
}
