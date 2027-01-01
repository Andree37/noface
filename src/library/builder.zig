//! Building the library's index (index.zig) from the device's own list of books, the EPUBs
//! and PDFs under the documents folder, and what was set by hand, a book at a time through
//! fixed buffers; and merging into it, at every load, what noface keeps of each book it has
//! opened. docs/ARCHITECTURE.md, "The library's index".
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
const Sorter = @import("sorter.zig").Sorter;
const element_bytes = @import("sorter.zig").element_bytes;
const saved_file = @import("../base/saved_file.zig");

const Item = index.Item;

/// The files noface's walk of the documents folder lists, by their names' ends: what each is
/// goes by its bytes (formats.zig `kind`).
const walked_extensions = [_][]const u8{ ".epub", ".pdf" };

/// The seeds of a build's hashes of a book's path, so that two paths sharing a number in one
/// almost never share it in another. `walked`'s sums are in every index's header.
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
    /// The device's list and the series file, a line at a time.
    lines: []u8,
    /// One row's texts, as parsed.
    row: []u8,
    /// One book's texts, as written.
    blob: *[index.blob_bytes_max]u8,

    const stream_bytes: u32 = 64 << 10;

    /// What `init` takes, at most, its blocks rounded up to whole units of the region.
    pub const bytes_max: u64 = 7 * stream_bytes + index.blob_bytes_max + 5 * memory.unit_bytes;

    pub fn init(budget: *memory.Budget) !Buffers {
        const buffers: Buffers = .{
            .records = try budget.untouched(u8, stream_bytes),
            .text = try budget.untouched(u8, stream_bytes),
            .lines = try budget.untouched(u8, stream_bytes),
            .row = try budget.untouched(u8, 4 * stream_bytes),
            .blob = try budget.untouched_one([index.blob_bytes_max]u8),
        };
        assert(buffers.row.len > buffers.lines.len);
        return buffers;
    }
};

/// Where the books are, and where their index is kept.
pub const Places = struct {
    /// The device's own list of books, and how it's read.
    source: catalog.Source,
    /// Where noface's walk finds EPUBs and PDFs.
    documents: []const u8,
    /// The device's own folders beside its books, by how their names end, which the walk
    /// passes over (the family's storage says them).
    skipped_folders: []const []const u8,
    /// Where each book's place and cover are, and the series set by hand.
    state_dir: []const u8,
    /// The index's folder.
    dir: []const u8,
    /// The heartbeat of the launcher's watchdog, beaten through a build that may outlast its
    /// two minutes; null leaves it alone, as in the tests.
    heartbeat: ?[*:0]const u8,
    /// The size covers are shown at, at most, in pixels, which a PDF's first page is drawn at.
    cover: CoverSize,
    /// Tells a book's kind from its bytes, the device's own formats among them (formats.zig
    /// `kind`).
    kind_of: *const book_model.KindOf,
};

/// What an index built now would be built from: the size and change time of each file that
/// lists or sets books, and the paths of the books the walk finds, none opened or looked at.
pub fn sources_now(scratch: *memory.Budget, places: Places) index.Sources {
    assert(places.dir.len > 0);
    assert(scratch.region.?.kind == .bump);
    const start = scratch.mark();
    defer scratch.rewind(start);
    const catalog_facts = file.facts_of(places.source.path);
    var series_buffer: [files.path_bytes_max]u8 = undefined;
    const series_facts = facts_if_named(overrides.file_path(&series_buffer, places.state_dir));
    var hidden_buffer: [files.path_bytes_max]u8 = undefined;
    const hidden_facts = facts_if_named(hidden.file_path(&hidden_buffer, places.state_dir));
    var hash: WalkedHash = .{};
    const documents = places.documents;
    const add = WalkedHash.add;
    const skipped = places.skipped_folders;
    const alloc = scratch.allocator();
    const walked = dir.walk(alloc, documents, &walked_extensions, skipped, &hash, add) catch
        dir.Walked{ .cut_short = true };
    if (!walked.cut_short) assert(hash.count == walked.files);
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
/// The facts of the file at `path`: null for none there, or a path too long for one to be.
fn facts_if_named(path: error{NoSpaceLeft}![:0]const u8) ?calls.Facts {
    return file.facts_of(path catch return null);
}

/// The books noface's walk found, as one number however they're listed: a sum of their
/// paths' hashes.
const WalkedHash = struct {
    sum: u64 = 0,
    /// Paths summed: every one the walk found (`dir.Walked.files`).
    count: u32 = 0,

    fn add(h: *WalkedHash, path: [:0]const u8) void {
        assert(path.len > 0);
        assert(h.count < std.math.maxInt(u32));
        h.sum +%= std.hash.Wyhash.hash(path_seeds.walked, path);
        h.count += 1;
    }
};

/// Where the books are, as one number: a different folder builds the index again.
fn places_hash(places: Places) u64 {
    assert(places.documents.len > 0);
    var hasher = std.hash.Wyhash.init(0);
    assert(places.source.path[0] == '/');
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
    /// What the last build kept of each book.
    last: ?LastBuild,
    /// The paths the device's list gave that the walk finds too, sorted once it's read.
    given: Given = .{},
    /// The device's list, open while the walk looks a listed path up in it (`given_by`).
    list: ?files.Reader = null,
    /// The books hidden, read as the books are added (`add_books`).
    hidden: ?*const Hidden = null,
    /// The books a walk of the documents folder adds: those listed, or those hidden.
    walking: index.Part = .listed,
    /// When it last beat, or started.
    beat_us: u64,
    count: u32 = 0,
    local: u32 = 0,
    downloading: u32 = 0,
    /// Books past `index.books_max`, and past the text file's most, left out.
    past_books_max: u32 = 0,
    past_text_max: u32 = 0,
    /// Something there couldn't be read this time: the index is kept, and built again at
    /// the next load.
    incomplete: bool = false,

    /// Adds book `e` to the index, as the next id. A book noface's walk found comes with
    /// its file's facts, one of the device's list with none.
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

    /// Says in the log how many books were left out, and why.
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

/// Builds the index in `places.dir` from the sources, afresh, and opens it, its header put in
/// place last. Closes `last`, the index built before, whose books it reads first.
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
    var last_open = last;
    defer if (last_open) |ix| ix.close();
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
    const built_from = if (b.incomplete) never_matching(sources) else sources;
    const header: index.Header = .of_build(generation, built, built_from);
    var ix = try index.Index.open_as(places.dir, header);
    errdefer ix.close();
    apply_overrides(&ix, buffers, items, places) catch |err| {
        log.info("library: series set by hand not applied ({s})", .{@errorName(err)});
        ix.header.sources = never_matching(sources);
    };
    try ix.write_header();
    return ix;
}

/// `sources` changed so no index built from what's there matches it, and the next load
/// builds again.
fn never_matching(sources: index.Sources) index.Sources {
    var changed = sources;
    changed.walked +%= os.now_us() | 1;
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

/// Adds every book, listed ones first and then the hidden, each part's of the device before
/// those walked to: how many are listed. Fails when the hidden books can't be read.
fn add_books(b: *Build) !u32 {
    assert(b.count == 0);
    assert(b.places.state_dir.len > 0);
    const start = b.scratch.mark();
    defer b.scratch.rewind(start);
    const books_hidden = try read_hidden(b);
    b.hidden = &books_hidden;
    defer b.hidden = null;
    add_catalog(b, .listed);
    b.given.sort();
    add_walked_books(b, .listed);
    const listed = b.count;
    if (books_hidden.names.len > 0) add_catalog(b, .hidden);
    if (books_hidden.paths > 0) add_walked_books(b, .hidden);
    assert(b.count >= listed);
    return listed;
}

/// `Given`'s key of a path, for tests that make two paths share one.
pub const test_given_key = Given.key;

/// The paths of the device's list that noface's own walk finds too, each as a 32-bit key
/// beside where its line starts: 8 bytes a book, sorted once the list is read.
const Given = struct {
    listed: std.ArrayList(Listed) = .empty,
    /// Null till the list is read and sorted.
    keys: ?PathKeys(Listed) = null,

    /// A listed path's key, and where its line in the device's list starts.
    const Listed = extern struct { key: u32, line_at: u32 };

    comptime {
        const bytes_a_book_in_setup = 8;
        assert(@sizeOf(Listed) == bytes_a_book_in_setup);
    }

    /// Notes `e`'s path, read from the list's line at `line_at`, if the walk finds it too.
    fn note(g: *Given, alloc: std.mem.Allocator, e: *const catalog.Entry, line_at: u64) !void {
        assert(g.keys == null);
        if (!walk_finds(e.path)) return;
        const at = std.math.cast(u32, line_at) orelse return error.ListTooLong;
        try g.listed.append(alloc, .{ .key = key(e.path), .line_at = at });
        assert(g.listed.items.len > 0);
    }

    fn sort(g: *Given) void {
        assert(g.keys == null);
        g.keys = .sort(g.listed.items);
    }

    /// The listed lines whose paths have `path`'s key, `path`'s own or not.
    fn with_key(g: *const Given, path: []const u8) []const Listed {
        assert(path.len > 0);
        return g.keys.?.with(key(path));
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

/// The books hidden, by name (`hidden.name_of`), sorted, in the build's scratch, and how
/// many of them are named by a path, which the walk finds.
const Hidden = struct {
    names: []const []const u8,
    paths: u32,

    /// Whether book `e`, wherever it is, is hidden: its name is listed.
    fn hides(h: *const Hidden, e: *const catalog.Entry) bool {
        assert(h.paths <= h.names.len);
        var buffer: [hidden_name_bytes_max]u8 = undefined;
        const book = hidden.name_of(&buffer, e) orelse return false;
        return h.names_book(book);
    }

    /// Whether the walked book at `path` is hidden, told before the book is read.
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
            error.NotFound => return .{ .names = &.{}, .paths = 0 },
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
    assert(a.len > 0);
    assert(b.len > 0);
    return std.mem.lessThan(u8, a, b);
}

fn name_order(book: []const u8, item: []const u8) std.math.Order {
    assert(book.len > 0);
    assert(item.len > 0);
    return std.mem.order(u8, book, item);
}

/// Adds the device's books in `part`, a line of its list each, and, as those listed are read,
/// notes which of all of them the walk finds too.
fn add_catalog(b: *Build, part: index.Part) void {
    const books_hidden = b.hidden.?;
    const source = b.places.source;
    const reader = files.Reader.open(source.path, b.buffers.lines) catch |err| {
        if (err != error.NotFound) b.incomplete = true;
        return;
    };
    var lines: files.Lines = .{ .reader = reader };
    defer lines.close();
    for (0..lines.left_max()) |_| {
        if (b.places.heartbeat) |beat| heartbeat.beat_when_due(beat, &b.beat_us);
        const line = lines.next() catch {
            b.incomplete = true;
            break;
        } orelse break;
        if (line.len == 0) continue;
        var row_memory = std.heap.FixedBufferAllocator.init(b.buffers.row);
        var e = (source.parse_row(row_memory.allocator(), line) catch continue) orelse
            continue;
        assert(e.title.len > 0);
        e.origin = .device;
        if (part == .listed) {
            b.given.note(b.scratch.allocator(), &e, lines.line_at) catch {
                b.incomplete = true;
            };
        }
        const e_part: index.Part = if (books_hidden.hides(&e)) .hidden else .listed;
        if (e_part != part) continue;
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

/// Adds the books in `part` found under the documents folder that the device's list didn't
/// give, each read, or as the last build read it.
fn add_walked_books(b: *Build, part: index.Part) void {
    assert(b.places.documents.len > 0);
    assert(b.given.keys != null);
    b.walking = part;
    const start = b.scratch.mark();
    defer b.scratch.rewind(start);
    const documents = b.places.documents;
    const alloc = b.scratch.allocator();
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
    if (walked.cut_short) {
        log.info("library: {s} only partly listed", .{b.places.documents});
        b.incomplete = true;
    }
    assert(b.count <= index.books_max);
}

/// Adds the book at `path`, found by the walk, whatever of it can be read: one whose
/// bytes say it's no book is left out, and one unreadable now tried again at the next load.
fn add_walked(b: *Build, path: [:0]const u8) void {
    assert(b.count <= index.books_max);
    assert(path.len > 0);
    if (given_by(b, path)) return;
    const path_part: index.Part = if (b.hidden.?.hides_path(path)) .hidden else .listed;
    if (path_part != b.walking) return;
    if (b.places.heartbeat) |beat_path| heartbeat.beat_when_due(beat_path, &b.beat_us);
    const facts = file.facts_of(path) orelse {
        b.incomplete = true;
        return;
    };
    var state_buffer: [files.path_bytes_max]u8 = undefined;
    var cover_buffer: [files.path_bytes_max]u8 = undefined;
    const state_dir = b.places.state_dir;
    const cover_path = cover_path_for(&state_buffer, &cover_buffer, state_dir, path) catch {
        log.info("library: no room for a book's files in {s}", .{b.places.state_dir});
        b.incomplete = true;
        return;
    };
    const each = b.scratch.mark();
    defer b.scratch.rewind(each);
    var known: ?Known = null;
    var reading: catalog.Progress = .none;
    if (b.last) |*last| {
        if (last.find(path)) |id| {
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

/// Whether the device's list gave `path`: a line of its key names it, or can't be read back
/// now, which the next load tries again.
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

/// The path in the device's list's line at `line_at`, in the build's row buffer until the
/// next; null when it can't be read back.
fn path_in_line(b: *Build, list: *files.Reader, line_at: u64) ?[]const u8 {
    assert(list.fd >= 0);
    assert(line_at <= std.math.maxInt(u32));
    const shorter_since = line_at >= list.size;
    if (shorter_since) return null;
    const want: u32 = @intCast(@min(list.buffer.len, list.size - line_at));
    const chunk = list.read_at(line_at, want) catch return null;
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

/// What the last build kept of a book whose file is as it was then (`LastBuild.known_if`).
const Known = struct {
    about: About,
    /// Whether its texts are all what the book says of itself: not its file's name alone
    /// (`catalog.Format.by_name`), nor a series set by hand.
    whole: bool,
};

/// What the walked book at `path` says of itself: as the last build read it whole (`known`),
/// or read again. Null as `read_walked` says.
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
    var about = read_walked(b, path, cover_path, title_buffer) orelse return kept.about;
    const first_whole = kept.about.format == .by_name and about.format != .by_name;
    if (!first_whole) about.cover = kept.about.cover;
    return about;
}

/// What the book at `path` says of itself, its title and series from its file's name (in
/// `title_buffer`) where it gives none. Null as `read_own` says.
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
    assert(about.title.len > 0);
    return about;
}

/// What the book at `path` says of itself, by its format, its title empty where it gives
/// none. Null for no book noface lists, or one unreadable now, which the next load tries.
fn read_own(b: *Build, path: [:0]const u8, cover_path: [:0]const u8) ?About {
    assert(path.len > 0);
    const data = file.map(path) catch |err| switch (err) {
        error.NotFound, error.OpenFailed, error.SeekFailed => {
            b.incomplete = true;
            return null;
        },
        error.EmptyFile => return null,
        error.MmapFailed => return by_name_about(.none),
    };
    defer file.unmap(data);
    const kind = b.places.kind_of(data) orelse return null;
    return switch (kind) {
        .device => null,
        .pdf => read_pdf(b, data, cover_path),
        .epub => read_epub(b, data, cover_path),
    };
}

/// A book listed by its name alone, nothing read of it (`catalog.Format.by_name`).
fn by_name_about(cover: catalog.CoverState) About {
    assert(cover != .failed);
    return .{ .title = "", .author = "", .series = null, .format = .by_name, .cover = cover };
}

/// A PDF's title and author, from its own information, or its name alone when damaged or
/// too large to read here. A locked one is kept as locked, without a cover.
fn read_pdf(b: *Build, data: []const u8, cover_path: [:0]const u8) About {
    assert(data.len > 0);
    const cover = cover_state(cover_path, b.places.cover);
    const text_bytes_max = index.text_bytes_max;
    const read = pdf_info.about(b.scratch.allocator(), data, text_bytes_max) catch |err|
        switch (err) {
            error.OutOfMemory => null,
        };
    const about = read orelse return by_name_about(cover);
    assert(about.title.len <= text_bytes_max);
    if (about.locked) assert(about.title.len == 0);
    if (about.locked) assert(about.author.len == 0);
    return .{
        .title = about.title,
        .author = about.author,
        .series = null,
        .format = if (about.locked) .locked_pdf else .pdf,
        .cover = if (about.locked) .none else cover,
    };
}

/// What an EPUB says of itself, or its name alone when damaged or too large to read here.
/// Null for a zip that's no EPUB.
fn read_epub(b: *Build, data: []const u8, cover_path: [:0]const u8) ?About {
    assert(data.len > 0);
    assert(b.scratch.region.?.kind == .bump);
    const about = epub_package.info(b.scratch.allocator(), data, false) catch |err| switch (err) {
        error.NotZip, error.NoContainer, error.NoPackage => return null,
        error.OutOfMemory,
        error.Truncated,
        error.Corrupt,
        error.Unsupported,
        error.MissingFile,
        error.NoSpine,
        => return by_name_about(cover_state(cover_path, b.places.cover)),
    };
    assert(about.cover == null);
    return .{
        .title = about.title,
        .author = about.author,
        .series = about.series,
        .format = .epub,
        .cover = if (about.names_cover) cover_state(cover_path, b.places.cover) else .none,
    };
}

/// A walked book's cover as the build finds it: saved at `path` as the library makes it at
/// `size`, or to be made.
fn cover_state(path: [:0]const u8, size: CoverSize) catalog.CoverState {
    assert(path.len > 0);
    return if (cover_saved(path, size)) .saved else .unmade;
}

/// What became of making a book's cover: saved, the book has none after all, it can't be made
/// (`catalog.CoverState.failed`), or it couldn't be made now, to try again later.
pub const Made = enum { saved, none, failed, later };

/// Makes the library's cover of the book at `book`, saved at `cover_path` at `size`, in
/// `scratch` and `decoders`, both let go of after: memory of its own, for any thread.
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
        decoders.region.?.give_back_past_end();
    }
    const lent = pdf_cover.decoders_in(decoders);
    const data = file.map(book) catch return .later;
    defer file.unmap(data);
    const kind = kind_of(data) orelse return .failed;
    const alloc = scratch.allocator();
    const png = switch (kind) {
        .epub => if (epub_picture(alloc, data)) |picture|
            pdf_cover.of_picture(alloc, lent, picture, size.width, size.height)
        else |err|
            err,
        .pdf => pdf_cover.first_page(alloc, lent, data, size.width, size.height),
        .device => return .failed,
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

/// The EPUB in `data`'s cover picture, its bytes as the book keeps them, read in `alloc`:
/// `NoCover` when none is found.
fn epub_picture(
    alloc: std.mem.Allocator,
    data: []const u8,
) error{ OutOfMemory, NoCover }![]const u8 {
    assert(data.len > 0);
    const picture = epub_package.cover_of(alloc, data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoCover,
    } orelse return error.NoCover;
    assert(picture.len > 0);
    return picture;
}

/// The size covers are saved at (`Places.cover`).
pub const CoverSize = struct { width: u32, height: u32 };

/// Whether the cover saved at `path` is as `make_cover` makes it now: as large as fits
/// `size`, and drawn as render/cover.zig draws today (`drawn_by`).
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

/// Gives a device book's row how far noface had it, as the last build kept it: its time read,
/// and its place where that was noface's and the stock reader hasn't read it since.
fn kept_reading(e: *catalog.Entry, last: Kept) void {
    assert(e.origin == .device);
    assert(last.progress.percent <= 100);
    e.seconds_read = last.progress.seconds_read;
    e.wpm = last.progress.wpm;
    const place_was_noface = state.outside_newer(last.progress.last, last.device_last);
    const stock_read_since = state.outside_newer(e.device_last, last.progress.last);
    if (!place_was_noface or stock_read_since) return;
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
    const added_s: u64 = @intCast(@max(facts.modified_s, 0));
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
        .thumbnail = cover_path,
        .cover = about.cover,
        .file_size = facts.size,
        .file_modified = facts.modified_s,
        .added = added_s,
        .series = about.series,
        .origin = .{ .walked = about.format },
    };
    assert(e.origin == .walked);
    e.cover_invariants();
    return e;
}

/// The books of the last build, their ids sorted by their path's key: what was read of a
/// walked book, and how far the reader is in every one.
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
    /// `facts`.
    fn file_changed(read: *const LastBuild, id: u32, facts: calls.Facts) bool {
        assert(id < read.ix.header.records());
        const r = read.ix.record(id);
        if (r.flags.origin == .device) return false;
        if (r.file_size != facts.size) return true;
        return r.file_modified != facts.modified_s;
    }

    /// What record `id` kept of its book, if it was walked to and its file is as it was then,
    /// a saved cover looked at again for `size`.
    fn known_if(read: *const LastBuild, id: u32, facts: calls.Facts, size: CoverSize) ?Known {
        assert(id < read.ix.header.records());
        const r = read.ix.record(id);
        if (r.flags.origin == .device) return null;
        if (read.file_changed(id, facts)) return null;
        const e = read.ix.entry(id);
        const format = e.origin.walked;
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
        assert(e.percent <= 100);
        return .{ .progress = .of(e), .device_last = e.device_last };
    }

    fn key(path: []const u8) u32 {
        return path_key(path_seeds.last_build, path);
    }
};

/// Books' paths held as 32-bit keys, each in an `Entry` beside what it's for, sorted to look
/// up by halves. Two paths may share a key, so each found is compared whole.
fn PathKeys(comptime Entry: type) type {
    comptime assert(@FieldType(Entry, "key") == u32);
    comptime assert(@sizeOf(Entry) == 8);
    return struct {
        sorted: []const Entry,

        const Keys = @This();

        /// `entries`, sorted by key in place, to look up.
        fn sort(entries: []Entry) Keys {
            assert(entries.len <= std.math.maxInt(u32));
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

/// A state file's key (`state.key_for`, `state.key_by_name`) as `PathKeys` holds it.
fn high_half(key: u64) u32 {
    return @truncate(key >> 32);
}

/// The books on this device, which alone have a place to merge, their ids sorted by their
/// state file's key, at `items`' start.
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
/// their path, at `items`' start.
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

/// Sets each series set by hand over the book it names.
fn apply_overrides(
    ix: *index.Index,
    buffers: *const Buffers,
    items: []Item,
    places: Places,
) !void {
    var series_buffer: [files.path_bytes_max]u8 = undefined;
    const series_path = try overrides.file_path(&series_buffer, places.state_dir);
    var lines: files.Lines = .{
        .reader = files.Reader.open(series_path, buffers.lines) catch |err| switch (err) {
            error.NotFound => return,
            error.CantRead => return err,
        },
    };
    defer lines.close();
    const sorted = by_state_key(ix, items);
    assert(sorted.sorted.len <= ix.header.local);
    for (0..lines.left_max()) |_| {
        const line = (try lines.next()) orelse break;
        var one = std.heap.FixedBufferAllocator.init(buffers.row);
        const list = overrides.parse(one.allocator(), line) catch continue;
        if (list.len != 1) continue;
        try set_series(ix, buffers, sorted, list[0]);
    }
    assert(ix.text_file.len == ix.header.text_size);
}

/// Sets the series of the book at the override's path, if it's here: its texts written again
/// at the text file's end, mapped, and then its record pointed at them.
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
        const in_series = ix.entry(item.id).series != null;
        assert(in_series == (o.series != null));
    }
}

/// Merges each book's place into its record, from one listing of the data folder, then moves
/// the files an older noface named by file name. `complete`: every book here is in `ix`.
pub fn sync_states(
    ix: *const index.Index,
    arena: []align(@alignOf(u32)) u8,
    places: Places,
    scratch: *memory.Budget,
    complete: bool,
) !void {
    assert(places.state_dir.len > 0);
    assert(scratch.region.?.kind == .bump);
    const state_dir = places.state_dir;
    var beats: heartbeat.Beats = .start(places.heartbeat);
    var kept: KeptFiles = .{ .alloc = scratch.allocator(), .beats = &beats };
    var folder_buffer: [files.path_bytes_max]u8 = undefined;
    const folder = try std.fmt.bufPrintSentinel(&folder_buffer, "{s}", .{state_dir}, 0);
    const whole = calls.each_entry(folder.ptr, &kept, KeptFiles.entry) == .whole;
    if (kept.failed) return error.OutOfMemory;
    kept.sort();
    var twins: Sorter = .start(arena, places.dir, "twins", twin_bytes, &beats);
    defer twins.reset();
    var merge_failed = false;
    for (0..ix.header.records()) |i| {
        const id: u32 = @intCast(i);
        const e = ix.entry(id);
        if (!has_path(e)) continue;
        const key_by_name = state.key_by_name(e.path);
        if (kept.with(key_by_name).len > 0) {
            const key_bytes = std.mem.toBytes(std.mem.nativeToBig(u64, key_by_name));
            try twins.push(&key_bytes, std.mem.asBytes(&id));
        }
        if (!e.is_local()) continue;
        const key = state.key_for(e.path);
        if (!kept.has_state(key)) continue;
        var path_buffer: [files.path_bytes_max]u8 = undefined;
        const path = try state.file_path(&path_buffer, state_dir, .state, key);
        merge_at(ix, id, path) catch {
            merge_failed = true;
        };
    }
    try twins.finish();
    try move_named(ix, state_dir, &twins, complete);
    if (merge_failed) return error.CantMerge;
    if (!whole) return error.CantList;
}

/// The files the data folder keeps about books: each one's key, 8 bytes of a name's hash, and
/// its kind, sorted by key once all are listed.
const KeptFiles = struct {
    alloc: std.mem.Allocator,
    beats: *heartbeat.Beats,
    found: std.ArrayList(Found) = .empty,
    /// Out of memory, so what was found isn't all.
    failed: bool = false,

    const Found = struct { key: u64, kind: state.Kind };

    fn entry(kept: *KeptFiles, name: []const u8, is_dir: bool) void {
        assert(name.len > 0);
        kept.beats.when_due();
        if (is_dir or kept.failed) return;
        for (std.enums.values(state.Kind)) |kind| {
            const key = state.key_of_name(name, kind) orelse continue;
            assert(state.key_of_name(name, kind) == key);
            kept.found.append(kept.alloc, .{ .key = key, .kind = kind }) catch {
                kept.failed = true;
            };
            return;
        }
    }

    fn sort(kept: *KeptFiles) void {
        assert(!kept.failed);
        std.mem.sort(Found, kept.found.items, {}, less);
        assert(std.sort.isSorted(Found, kept.found.items, {}, less));
    }

    /// The files of `key`, one of a kind.
    fn with(kept: *const KeptFiles, key: u64) []const Found {
        const range = std.sort.equalRange(Found, kept.found.items, key, order);
        assert(range[0] <= range[1]);
        return kept.found.items[range[0]..range[1]];
    }

    fn has_state(kept: *const KeptFiles, key: u64) bool {
        for (kept.with(key)) |found| {
            if (found.kind == .state) return true;
        }
        return false;
    }

    fn less(_: void, a: Found, b: Found) bool {
        return a.key < b.key;
    }

    fn order(key: u64, found: Found) std.math.Order {
        return std.math.order(key, found.key);
    }
};

/// A book sorted by its file name's key, its id beside.
const twin_bytes = element_bytes(@sizeOf(u64), @sizeOf(u32));

/// Gives the files an older noface named by a book's file name to the books of that name, as
/// `twins` has them, side by side. What can't be moved is logged, and the rest still is.
fn move_named(
    ix: *const index.Index,
    state_dir: []const u8,
    twins: *Sorter,
    complete: bool,
) !void {
    assert(state_dir.len > 0);
    assert(twins.step == .giving);
    var first_error: ?MoveError = null;
    var named: ?Named = null;
    for (0..twins.pushed) |_| {
        const element = (try twins.next()).?;
        const key = std.mem.readInt(u64, element.key[0..@sizeOf(u64)], .big);
        const id = std.mem.bytesToValue(u32, element.body[0..@sizeOf(u32)]);
        if (named) |*n| {
            if (n.key != key) {
                n.end(state_dir, complete);
                first_error = first_error orelse n.failed;
                named = null;
            }
        }
        if (named == null) named = .{ .key = key };
        named.?.give(ix, state_dir, id);
    }
    if (named) |*n| {
        n.end(state_dir, complete);
        first_error = first_error orelse n.failed;
    }
    if (first_error) |err| return err;
}

/// What moving one key's files can fail with.
const MoveError = error{ NoSpaceLeft, NotAStateFile, CantRead, CantCopy, CantRemove, CantWrite };

/// The files named by one file name's key, given to the books of that name one by one, and
/// then removed.
const Named = struct {
    key: u64,
    books: u32 = 0,
    /// Those of them on the device, each given the files.
    here: u32 = 0,
    failed: ?MoveError = null,

    /// Copies the files to book `id`, if it's on the device.
    fn give(n: *Named, ix: *const index.Index, state_dir: []const u8, id: u32) void {
        assert(n.here <= n.books);
        n.books += 1;
        const e = ix.entry(id);
        assert(state.key_by_name(e.path) == n.key);
        if (!e.is_local() or n.failed != null) return;
        n.here += 1;
        for (std.enums.values(state.Kind)) |kind| {
            if (kind.remade()) continue;
            n.copy_to(ix, state_dir, id, kind) catch |err| {
                n.failed = err;
                return;
            };
        }
    }

    /// Copies the file of `kind` to book `id`, if it hasn't one, a place merged into the book's
    /// record as it lands.
    fn copy_to(
        n: *const Named,
        ix: *const index.Index,
        state_dir: []const u8,
        id: u32,
        kind: state.Kind,
    ) MoveError!void {
        assert(!kind.remade());
        var from_buffer: [files.path_bytes_max]u8 = undefined;
        const from = try state.file_path(&from_buffer, state_dir, kind, n.key);
        switch (file.presence(from)) {
            .absent => return,
            .unknown => return error.CantRead,
            .here => {},
        }
        var state_buffer: [files.path_bytes_max]u8 = undefined;
        const own_state = try state.path_for(&state_buffer, state_dir, ix.entry(id).path);
        var to_buffer: [files.path_bytes_max]u8 = undefined;
        const to = try state.sibling(&to_buffer, own_state, kind);
        assert(!std.mem.eql(u8, from, to));
        switch (file.presence(to)) {
            .here => return,
            .unknown => return error.CantRead,
            .absent => {},
        }
        if (!file.copy_file(from, to)) return error.CantCopy;
        if (kind == .state) try merge_at(ix, id, to);
    }

    /// Removes the files once given, those that can't be made again only when every book of the
    /// name is here. Nothing's removed when one couldn't be given.
    fn end(n: *Named, state_dir: []const u8, complete: bool) void {
        assert(n.books > 0);
        assert(n.here <= n.books);
        if (n.failed == null and n.here > 0) {
            const done = complete and n.here == n.books;
            n.remove(state_dir, done) catch |err| {
                n.failed = err;
            };
        }
        const err = n.failed orelse return;
        log.info("library: files of {x:0>16} not moved ({s})", .{ n.key, @errorName(err) });
    }

    fn remove(n: *const Named, state_dir: []const u8, done: bool) MoveError!void {
        assert(n.here > 0);
        const kinds = comptime std.enums.values(state.Kind);
        comptime assert(kinds[kinds.len - 1] == .state);
        for (kinds) |kind| {
            if (!kind.remade() and !done) continue;
            var from_buffer: [files.path_bytes_max]u8 = undefined;
            const from = try state.file_path(&from_buffer, state_dir, kind, n.key);
            switch (file.presence(from)) {
                .absent => {},
                .unknown => return error.CantRead,
                .here => if (os.failed(calls.unlink(from))) return error.CantRemove,
            }
        }
    }
};

/// Merges the place at `path` into book `id`'s record, one there but unreadable left out.
fn merge_at(ix: *const index.Index, id: u32, path: [:0]const u8) MoveError!void {
    assert(id < ix.header.records());
    assert(path.len > 0);
    var kept = file.Kept.at(path);
    const saved = state.load(&kept);
    if (!kept.known) return;
    var r = ix.record(id);
    const before = r;
    merged(&r, saved);
    const same_bytes = std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(&r));
    if (!same_bytes) try ix.write_record(id, &r);
}

/// Merges into a local book's record what noface saved of it: a walked book's place is
/// noface's, a device book's the device's until noface read it since.
fn merged(r: *index.Record, saved: state.State) void {
    r.invariants();
    if (r.flags.availability != @backingInt(catalog.Availability.local)) return;
    r.seconds_read = saved.seconds;
    r.set_words_left(saved.words_left);
    r.set_wpm(book_wpm(saved));
    if (r.flags.origin != .device) {
        r.percent = @intCast(@min(saved.percent orelse 0, 100));
        r.last = saved.opened;
        r.flags.finished = saved.finished;
        return;
    }
    r.percent = r.device_percent;
    r.last = r.device_last;
    if (outside_percent(r, saved)) |percent| {
        r.percent = percent;
        r.last = r.outside_last;
    }
    if (state.prefer_outside(saved, r.last)) {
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

/// How far in the device's latest place from any device is, when it's later than the stock
/// reader's own and noface saved where the book ends in the device's numbering.
fn outside_percent(r: *const index.Record, saved: state.State) ?u8 {
    assert(r.flags.origin == .device);
    if (r.outside_last <= r.device_last) return null;
    const end = saved.outside_end orelse return null;
    const one_place = end == 0;
    if (one_place) return null;
    const percent = @min(@as(u64, r.outside_short) * 100 / end, 100);
    assert(percent <= 100);
    return @intCast(percent);
}

const test_device_book: catalog.Entry = .{
    .path = "/mnt/us/documents/Dune.kfx",
    .title = "Dune",
    .author = "",
    .percent = 10,
    .last = 0,
    .device_percent = 10,
    .device_last = 1_700_000_000,
};

const test_saved: state.State = .{
    .para = 4,
    .percent = 40,
    .opened = 1_800_000_000,
    .words_left = 9000,
    .outside_end = 10_000,
};

/// `book`'s record with `saved` merged into it.
fn test_merged(book: catalog.Entry, saved: state.State) index.Record {
    var r = index.record_of(&book, 0, 0);
    merged(&r, saved);
    return r;
}

test "a place saved since the stock reader read the book is the book's, with its words left" {
    const r = test_merged(test_device_book, test_saved);
    try std.testing.expectEqual(@as(u8, 40), r.percent);
    try std.testing.expect(r.flags.words_known);
    try std.testing.expectEqual(@as(u64, 9000), r.words_left);
}

test "a book the stock reader read since has its place, and no words left from noface's" {
    var read_since = test_device_book;
    read_since.device_last = test_saved.opened + 1;
    const r = test_merged(read_since, test_saved);
    try std.testing.expectEqual(@as(u8, 10), r.percent);
    try std.testing.expect(!r.flags.words_known);
}

test "a walked EPUB's place is noface's, whatever the date of the device's" {
    var epub = test_device_book;
    epub.path = "/mnt/us/documents/Dune.epub";
    epub.origin = .{ .walked = .epub };
    epub.device_last = test_saved.opened + 1;
    const r = test_merged(epub, test_saved);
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
    const marked_unread_since = "para 0\npercent 100\nopened 9\nfinished 0\nmarks 2\n";
    const cases = [_]struct { file: []const u8, read: bool }{
        .{ .file = "para 4\npercent 99\nopened 9\n", .read = true },
        .{ .file = "para 4\npercent 100\nopened 9\n", .read = true },
        .{ .file = "para 4\npercent 98\nopened 9\n", .read = false },
        .{ .file = marked_unread_since, .read = false },
    };
    for (cases) |case| {
        const r = test_merged(book, state.parse(case.file));
        try std.testing.expectEqual(case.read, r.flags.finished);
    }
}

test "a place read on another device since shows how far in it is, by the book's end noface saved" {
    var book = test_device_book;
    book.outside = .{ .short = 6000, .last = test_saved.opened + 1 };
    const r = test_merged(book, test_saved);
    try std.testing.expectEqual(@as(u8, 60), r.percent);
    try std.testing.expectEqual(@as(u64, book.outside.?.last), r.last);
    try std.testing.expect(!r.flags.words_known);
}

test "a place read on another device since is passed over when the book's end isn't known" {
    var book = test_device_book;
    book.outside = .{ .short = 6000, .last = test_saved.opened + 1 };
    var saved = test_saved;
    saved.outside_end = null;
    try std.testing.expectEqual(@as(u8, 40), test_merged(book, saved).percent);
}

test "a place noface kept outside, with its own save's time, is noface's" {
    var book = test_device_book;
    book.outside = .{ .short = 6000, .last = test_saved.opened };
    const r = test_merged(book, test_saved);
    try std.testing.expectEqual(@as(u8, 40), r.percent);
    try std.testing.expect(r.flags.words_known);
}

test "an index is written as its version's recorded print" {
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
    const series_of_name = torn.series.?.name;
    try std.testing.expectEqualStrings("Saga", series_of_name);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try test_print_into(std.testing.allocator, &bytes, &ix, @intCast(root.len));
    const print = saved_file.print(bytes.items);
    try saved_file.expect_print("index", index.made_by_print, print);
}

test "a PDF's cover short of memory for its picture is made later, never saved blank" {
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
    const short_bytes = pdf_cover.test_short_bytes;
    var short = try memory.Region.reserve("library scratch", .bump, short_bytes);
    defer short.release();
    var short_budget: memory.Budget = .{
        .name = "library scratch",
        .region = &short,
        .limit = short.bytes.len,
    };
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
    try std.testing.expectEqual(@as(u64, 0), decoders.live);
}

/// The tests' cover decoders, as large as the app's (setup.zig `cover_decoders`).
const test_decoders_bytes: u32 = pdf_cover.decoders_region_bytes;

/// The books `TestBuild` puts in its documents folder, by name, with their bytes: an
/// EPUB, a PDF, and one damaged, listed by its name.
const test_books = [_][2][]const u8{
    .{ "Book.epub", @embedFile("../testdata/scenario.epub") },
    .{ "Pages.pdf", @embedFile("../testdata/pages.pdf") },
    .{ "Torn -- A Writer -- Saga #2.pdf", "%PDF-1.7\n1 0 obj nothing more" },
};

/// What `ix`'s print is made of, into `out`: a head, each book's record and texts, and the
/// header, without what moves with the folder, `root_len` bytes long, and time of its build.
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
        const cover = e.thumbnail.?;
        const cover_unkeyed = cover[root_len..std.mem.lastIndexOfScalar(u8, cover, '-').?];
        var cover_buffer: [files.path_bytes_max]u8 = undefined;
        e.thumbnail = try std.fmt.bufPrintSentinel(&cover_buffer, "{s}", .{cover_unkeyed}, 0);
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

/// The id of the test book whose file is named `name` in `ix`.
fn test_id_of(ix: *const index.Index, name: []const u8) u32 {
    assert(name.len > 0);
    for (0..ix.header.count) |i| {
        const id: u32 = @intCast(i);
        if (std.mem.endsWith(u8, ix.entry(id).path, name)) return id;
    }
    unreachable;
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

    /// Its folders, under its root (`test_paths.folder_path`), its root first, each made
    /// before those under it.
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
            const rc = calls.mkdir(at.*, 0o755);
            if (os.failed(rc) and os.errno_of(rc) != .EXIST) return error.CantMake;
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
        assert(folders[0].len == 0);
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
