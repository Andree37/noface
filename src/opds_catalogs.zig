//! The OPDS catalogs noface browses from the Sources page (screens/opds_browse.zig):
//! the web address of each catalog's first page, one a line in `catalogs.txt` in the
//! data folder, with its name after a tab (source_lines.zig), and, after another, the
//! template its search is made from, where the line gives one (`Listed`). Project
//! Gutenberg's is listed until the reader writes the file otherwise: taken out, it
//! stays out. Books got from a catalog are saved in the documents' Catalogs folder, in a
//! folder named after it the first time one is browsed and kept for it by its key from
//! then on (source_lines.zig `Store.folder_of`), however it's retitled. "Catalog" is
//! the screens' word; the code says `opds_`, as the device's own list of its books is its
//! catalog (model/catalog.zig).
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("base/path.zig").path_in;
const file = @import("sys/file.zig");
const url = @import("web/url.zig");
const opensearch = @import("web/opensearch.zig");
const source_lines = @import("source_lines.zig");
const saved_name = @import("model/saved_name.zig");
const linux = @import("sys/calls.zig");
const failed = @import("sys/os.zig").failed;
const test_paths = @import("sys/test_paths.zig");

/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.opds_catalogs);

/// The catalogs browsed, in the data folder: its name says what it is to a reader who
/// opens it over USB.
pub const store: source_lines.Store = .{
    .name = "catalogs.txt",
    .header = header,
    .defaults = gutenberg_line,
    // Version 1, the first: a catalog's key, a tab, its folder's name
    .folders = .{ .name = "catalogs-folders", .version = 1, .older = .read },
};

/// What the file says to a reader who opens it, ahead of the catalogs: the line saying
/// its version follows it (source_lines.zig `version`).
const header =
    \\# The catalogs noface browses from Sources: one OPDS catalog's web address a line,
    \\# its name after a tab, and after another tab, if you like, the address its search
    \\# results are at, {searchTerms} where the words searched for go, used in place of
    \\# the search its pages name. Books got from one are saved in documents/Catalogs,
    \\# in a folder named after it. A line starting with # is a note; the version line
    \\# says how noface reads the file.
    \\
;

/// Project Gutenberg's catalog of its free books (its OPDS 1.2 feed), listed until the
/// reader writes the file otherwise, with the address its search results are at: the
/// search description its pages name isn't there to be read.
const gutenberg_line = "https://www.gutenberg.org/ebooks.opds/\tProject Gutenberg\t" ++
    "https://www.gutenberg.org/ebooks/search.opds/?query={searchTerms}\n";

/// The folder in the documents the books got from catalogs are saved in, a folder of
/// each catalog's in it (`store`'s `folder_of`, article_download.zig `titled_folder`).
pub const folder_name = "Catalogs";

/// The books saved from catalogs, in the data folder (source_lines.zig `Keyed`), one a
/// line: the catalog's key, a tab, the key of the address of the entry the book was
/// saved from (source_lines.zig `key`), each in hex (`key_hex`), another tab, and where
/// the book's file is in the Catalogs folder: its catalog's folder, a slash, its name.
/// An entry's row says Saved by its address (`was_saved`), never by the title its book
/// is named after, which another entry may share, and only while its book is there. A
/// book saved before these were kept has no line: its entry offers Download again,
/// which saves another beside it, numbered.
const saved: source_lines.Keyed = .{
    .name = "catalogs-saved",
    // 4: an entry's key is the address of the entry that offered its file, a book's row
    // never noting a book got from its page of editions (feed.zig `Feed.offered`). 3,
    // which may key a Project Gutenberg book by its row's link to that page, so its
    // edition's row would offer it again, and 2 and 1, read as none saved. 3: where the
    // book is, its catalog's folder before its file's name: two catalogs of one title
    // share a folder, and a file of one may be named as another's taken off. 2, its
    // file's name alone, and 1, which said no version and named none
    .version = 4,
    .older = .none, // Lost, a book saved before offers Download again: nothing worse
};
/// How a line of the saved file starts: two keys, a tab after each.
const saved_keys_bytes = 2 * (source_lines.key_hex_bytes + "\t".len);
/// The longest place of a book in the Catalogs folder: a folder, a slash, a file.
const saved_place_bytes_max = source_lines.folder_bytes_max + "/".len +
    saved_name.file_bytes_max;
/// The longest line of the saved file: its keys, and the longest place.
const saved_line_bytes_max = saved_keys_bytes + saved_place_bytes_max;

/// How the saved file's line for the entry of key `entry_key` saved from catalog
/// `catalog_key` starts, into `buffer`.
fn saved_keys(buffer: *[saved_keys_bytes]u8, catalog_key: u64, entry_key: u64) []const u8 {
    var catalog_hex: [source_lines.key_hex_bytes]u8 = undefined;
    var entry_hex: [source_lines.key_hex_bytes]u8 = undefined;
    const parts = .{
        source_lines.key_hex(&catalog_hex, catalog_key),
        source_lines.key_hex(&entry_hex, entry_key),
    };
    // Ignored: sized for two keys and their tabs
    const keys = std.fmt.bufPrint(buffer, "{s}\t{s}\t", parts) catch unreachable;
    assert(keys.len == saved_keys_bytes);
    assert(std.mem.endsWith(u8, keys, "\t"));
    return keys;
}

/// The entry at `entry_address` noted as saved from catalog `catalog_key` in `data_dir`,
/// once its book is, as `file_name` in `folder`, the catalog's folder in the Catalogs
/// folder (`store`'s `folder_of`): not noted when it can't be written, or its address
/// is past any fetched, and then its row offers Download again.
pub fn note_saved(
    data_dir: []const u8,
    catalog_key: u64,
    entry_address: []const u8,
    folder: []const u8,
    file_name: []const u8,
) void {
    assert(data_dir.len > 0);
    assert(entry_address.len > 0);
    if (entry_address.len > url.address_bytes_max) return; // Past any fetched
    var line_buffer: [saved_line_bytes_max]u8 = undefined;
    const entry_key = source_lines.key(entry_address);
    const keys = saved_keys(line_buffer[0..saved_keys_bytes], catalog_key, entry_key);
    const after_keys = line_buffer[keys.len..];
    const parts = .{ folder, file_name };
    // Ignored: sized for the longest folder and the longest file
    const place = std.fmt.bufPrint(after_keys, "{s}/{s}", parts) catch unreachable;
    assert(one_place(place)); // As article_download.zig and `folder_of` name them
    const line = line_buffer[0 .. keys.len + place.len];
    const read = saved.pass(data_dir);
    read.done(); // Only what it was read as is wanted: where the line goes
    const noted = read.from.growable() and saved.add(data_dir, read.from, line);
    if (!noted) log.info("saved book not noted", .{});
}

/// Whether the entry at `entry_address` was saved from catalog `catalog_key` in
/// `data_dir` (`note_saved`) and its book is still in `catalogs`, the Catalogs folder:
/// the file its last saving named there (`last_saved`). The saved file read through, a
/// line at a time, so it takes no memory however many books were saved.
pub fn was_saved(
    data_dir: []const u8,
    catalog_key: u64,
    entry_address: []const u8,
    catalogs: []const u8,
) bool {
    assert(data_dir.len > 0);
    assert(catalogs.len > 0);
    if (entry_address.len > url.address_bytes_max) return false; // Never noted
    const read = saved.pass(data_dir);
    defer read.done();
    const place = last_saved(read.data, catalog_key, source_lines.key(entry_address)) orelse
        return false;
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = path_in(&path_buffer, catalogs, place) catch return false; // Never there
    return file.exists(path);
}

/// Where in the Catalogs folder the entry of key `entry_key` from catalog `catalog_key`
/// was last saved, in `data`, the saved file's bytes: null for none, or one any entry,
/// of any catalog, was saved as since, the first's taken off the device and its name
/// free again (article_download.zig `free_name`) in a folder catalogs of one title
/// share. A line damaged, or naming anything but a file in a catalog's folder, is
/// passed over.
fn last_saved(data: []const u8, catalog_key: u64, entry_key: u64) ?[]const u8 {
    var wanted_buffer: [saved_keys_bytes]u8 = undefined;
    const wanted = saved_keys(&wanted_buffer, catalog_key, entry_key);
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len <= saved_keys_bytes) continue; // A note, or no place
        const place = line[saved_keys_bytes..];
        if (!one_place(place)) continue;
        if (std.mem.startsWith(u8, line, wanted)) {
            found = place;
        } else if (found) |last| {
            if (std.mem.eql(u8, last, place)) found = null; // Another's now
        }
    }
    if (found) |place| assert(one_place(place));
    return found;
}

/// Whether `place` names a file in a folder of the Catalogs folder, as a saved book's
/// and its catalog's folder are named (model/saved_name.zig): a folder, a slash, a
/// file, neither hidden, never a path past them.
fn one_place(place: []const u8) bool {
    if (place.len > saved_place_bytes_max) return false;
    const slash = std.mem.indexOfScalar(u8, place, '/') orelse return false;
    const folder = place[0..slash];
    const name = place[slash + 1 ..];
    if (folder.len == 0 or folder.len > source_lines.folder_bytes_max) return false;
    if (name.len == 0 or name.len > saved_name.file_bytes_max) return false;
    if (folder[0] == '.' or name[0] == '.') return false;
    return std.mem.indexOfScalar(u8, name, '/') == null;
}

/// A catalog as Sources lists it: its key and its name.
pub const Catalog = source_lines.Named;

/// The catalog of key `key` taken out of `data_dir`'s file, the books got from it kept.
/// Whether it was.
pub fn remove(data_dir: []const u8, key: u64) bool {
    assert(data_dir.len > 0);
    const done = store.rewrite(data_dir, key, null);
    log.info("catalog removed: {}", .{done});
    return done;
}

/// A catalog's line as browsing it takes it: its first page's address, and the template
/// of its search's results' address (OpenSearch 1.1, "OpenSearch URL template syntax"),
/// empty where the line gives none, or one noface doesn't search by
/// (`opensearch.searchable`), as a line written by hand may.
pub const Listed = struct { address: []const u8, search: []const u8 };

/// The catalog of key `key` in `data_dir`, its address and search copied into
/// `address_buffer` and `search_buffer`: null for one listed no more, or an address past
/// what the buffer holds.
pub fn listed(
    data_dir: []const u8,
    key: u64,
    address_buffer: *[url.address_bytes_max]u8,
    search_buffer: *[url.address_bytes_max]u8,
) ?Listed {
    assert(data_dir.len > 0);
    const m = store.mapped(data_dir) orelse return null;
    defer m.done();
    var lines = std.mem.splitScalar(u8, m.data, '\n');
    while (lines.next()) |text| {
        const line = source_lines.line_in(text) orelse continue;
        if (source_lines.key(line.address) != key) continue;
        if (line.address.len > address_buffer.len) return null; // Past any fetched
        @memcpy(address_buffer[0..line.address.len], line.address);
        // Its first field after the title, to the next tab
        const given = line.rest[0 .. std.mem.indexOfScalar(u8, line.rest, '\t') orelse
            line.rest.len];
        const kept = if (opensearch.searchable(given)) given else "";
        assert(kept.len <= search_buffer.len); // Never past any fetched
        @memcpy(search_buffer[0..kept.len], kept);
        const found: Listed = .{
            .address = address_buffer[0..line.address.len],
            .search = search_buffer[0..kept.len],
        };
        assert(url.fetchable(found.address));
        return found;
    }
    return null;
}

/// The catalog of key `key` in `data_dir` searched by `template` from now on: its line
/// written again with it after its name (`opensearch.typed_template` says what one is).
/// Whether it was: never for a catalog listed no more.
pub fn set_search(data_dir: []const u8, key: u64, template: []const u8) bool {
    assert(opensearch.searchable(template)); // As `listed` reads it back
    assert(std.mem.indexOfAny(u8, template, "\t\n") == null); // One field
    var line_buffer: [line_bytes_max]u8 = undefined;
    const searched = found: {
        const m = store.mapped(data_dir) orelse return false;
        defer m.done();
        var lines = std.mem.splitScalar(u8, m.data, '\n');
        while (lines.next()) |text| {
            const line = source_lines.line_in(text) orelse continue;
            if (source_lines.key(line.address) != key) continue;
            if (line.address.len > url.address_bytes_max) return false; // Past any fetched
            const parts = .{ line.address, source_lines.title_kept(line.title), template };
            const written = std.fmt.bufPrint(&line_buffer, "{s}\t{s}\t{s}", parts);
            break :found written catch return false; // Ignored: sized for the longest
        }
        return false; // Listed no more
    };
    const done = store.rewrite(data_dir, key, searched);
    log.info("catalog search set: {}", .{done});
    return done;
}

/// The longest line `set_search` writes: an address, a name and a template, tabs apart.
const line_bytes_max = 2 * url.address_bytes_max + source_lines.title_bytes_max + 2;

comptime {
    // Gutenberg's line is one the file reads: an address, its name and its search,
    // tabs apart
    assert(std.mem.startsWith(u8, gutenberg_line, "https://"));
    assert(std.mem.endsWith(u8, gutenberg_line, "\n"));
    assert(std.mem.count(u8, gutenberg_line, "\t") == 2);
}

test "with no file, Gutenberg is listed with its search, and nothing is written" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "opds-catalogs");
    defer test_paths.remove_folder(dir);
    var out: [2]Catalog = undefined;
    const shown = store.page(dir, 0, &out);
    try std.testing.expectEqual(source_lines.Shown{ .filled = 1, .count = 1 }, shown);
    try std.testing.expectEqualStrings("Project Gutenberg", out[0].name());
    var address_buffer: [url.address_bytes_max]u8 = undefined;
    var search_buffer: [url.address_bytes_max]u8 = undefined;
    const line = listed(dir, out[0].key, &address_buffer, &search_buffer).?;
    try std.testing.expectEqualStrings("https://www.gutenberg.org/ebooks.opds/", line.address);
    const search = "https://www.gutenberg.org/ebooks/search.opds/?query={searchTerms}";
    try std.testing.expectEqualStrings(search, line.search);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}", .{ dir, store.name }, 0);
    try std.testing.expect(!file.exists(path));
}

test "Gutenberg removed stays gone, its note and version written; one added twice is one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "opds-removed");
    defer test_paths.remove_folder(dir);
    var out: [2]Catalog = undefined;
    _ = store.page(dir, 0, &out);
    try std.testing.expect(remove(dir, out[0].key));
    try std.testing.expectEqual(@as(u32, 0), store.page(dir, 0, &out).count);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}", .{ dir, store.name }, 0);
    const written = try file.read_whole(alloc, path);
    try std.testing.expect(std.mem.startsWith(u8, written, header));
    try std.testing.expect(std.mem.endsWith(u8, written, "# version 1\n"));
    try std.testing.expect(try store.add(alloc, dir, "https://books.example/opds", "Books"));
    try std.testing.expect(try store.add(alloc, dir, "https://books.example/opds", "Again"));
    const one: source_lines.Shown = .{ .filled = 1, .count = 1 };
    try std.testing.expectEqual(one, store.page(dir, 0, &out));
    try std.testing.expectEqualStrings("Books", out[0].name());
    var address_buffer: [url.address_bytes_max]u8 = undefined;
    var search_buffer: [url.address_bytes_max]u8 = undefined;
    // A line without a search gives none
    const books = listed(dir, out[0].key, &address_buffer, &search_buffer).?;
    try std.testing.expectEqualStrings("", books.search);
    const gone = source_lines.key("https://gone.example/");
    try std.testing.expectEqual(null, listed(dir, gone, &address_buffer, &search_buffer));
}

test "a catalog's search set keeps its name, and is set again over the last" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "opds-search-set");
    defer test_paths.remove_folder(dir);
    try std.testing.expect(try store.add(alloc, dir, "https://books.example/opds", "Books"));
    const key = source_lines.key("https://books.example/opds");
    try std.testing.expect(set_search(dir, key, "https://books.example/s?q={searchTerms}"));
    try std.testing.expect(set_search(dir, key, "https://books.example/f?w={searchTerms}"));
    var address_buffer: [url.address_bytes_max]u8 = undefined;
    var search_buffer: [url.address_bytes_max]u8 = undefined;
    const line = listed(dir, key, &address_buffer, &search_buffer).?;
    try std.testing.expectEqualStrings("https://books.example/f?w={searchTerms}", line.search);
    var out: [2]Catalog = undefined;
    _ = store.page(dir, 0, &out);
    try std.testing.expectEqualStrings("Books", out[1].name());
    const gone = source_lines.key("https://gone.example/");
    try std.testing.expect(!set_search(dir, gone, "https://gone.example/?q={searchTerms}"));
}

test "a search written by hand that noface doesn't search by is read as none" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "opds-search-damaged");
    defer test_paths.remove_folder(dir);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}", .{ dir, store.name }, 0);
    const lines = "https://a.example/opds\tA\tsearch here\n" ++
        "https://b.example/opds\tB\tftp://b.example/s?q={searchTerms}\n" ++
        "https://c.example/opds\tC\thttps://c.example/s\n" ++
        "https://d.example/opds\tD\thttps://d.example/s?q={searchTerms}\n";
    try std.testing.expect(file.write_small(path, lines));
    var address_buffer: [url.address_bytes_max]u8 = undefined;
    var search_buffer: [url.address_bytes_max]u8 = undefined;
    for ([_][]const u8{ "https://a.example/opds", "https://b.example/opds" }) |address| {
        const line = listed(dir, source_lines.key(address), &address_buffer, &search_buffer).?;
        try std.testing.expectEqualStrings("", line.search);
    }
    const c = source_lines.key("https://c.example/opds");
    const wordless = listed(dir, c, &address_buffer, &search_buffer).?;
    try std.testing.expectEqualStrings("", wordless.search);
    const d = source_lines.key("https://d.example/opds");
    const searched = listed(dir, d, &address_buffer, &search_buffer).?;
    try std.testing.expectEqualStrings("https://d.example/s?q={searchTerms}", searched.search);
}

test "a catalog's folder is named after it once, and kept for it however it's retitled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "opds-folder");
    defer test_paths.remove_folder(dir);
    const address = "https://books.example/opds";
    try std.testing.expect(try store.add(alloc, dir, address, "Books"));
    const key = source_lines.key(address);
    var name_buffer: [source_lines.folder_bytes_max]u8 = undefined;
    // None kept yet: the folder its title names, as before folders were kept
    try std.testing.expectEqualStrings("Books", store.folder_of(dir, key, "Books", &name_buffer));
    try std.testing.expect(store.rewrite(dir, key, address ++ "\tRenamed"));
    try std.testing.expectEqualStrings("Books", store.folder_of(dir, key, "Renamed", &name_buffer));
}

test "a book saved is known by its entry's address and file, never by a title another shares" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "opds-saved");
    defer test_paths.remove_folder(dir);
    var catalogs_buffer: [file.own_path_bytes_max]u8 = undefined;
    const catalogs = try test_paths.folder_path(&catalogs_buffer, "opds-saved-books");
    defer test_paths.remove_folder(catalogs);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const books = try path_in(&folder_buffer, catalogs, "Books");
    try std.testing.expect(!failed(linux.mkdir(books, 0o755)));
    const catalog = source_lines.key("https://books.example/opds");
    const other_catalog = source_lines.key("https://other.example/opds");
    // Two entries, both "Poems" to a reader, at addresses of their own, saved beside
    const first = "https://books.example/poems/1";
    const second = "https://books.example/poems/2";
    var first_buffer: [file.own_path_bytes_max]u8 = undefined;
    const first_book = try path_in(&first_buffer, catalogs, "Books/Poems.epub");
    var second_buffer: [file.own_path_bytes_max]u8 = undefined;
    const second_book = try path_in(&second_buffer, catalogs, "Books/Poems 2.epub");
    try std.testing.expect(!was_saved(dir, catalog, first, catalogs)); // No file yet
    try std.testing.expect(file.write_small(first_book, "book"));
    note_saved(dir, catalog, first, "Books", "Poems.epub");
    try std.testing.expect(was_saved(dir, catalog, first, catalogs));
    try std.testing.expect(!was_saved(dir, catalog, second, catalogs));
    try std.testing.expect(!was_saved(dir, other_catalog, first, catalogs)); // From another
    try std.testing.expect(file.write_small(second_book, "book"));
    note_saved(dir, catalog, second, "Books", "Poems 2.epub");
    try std.testing.expect(was_saved(dir, catalog, first, catalogs));
    try std.testing.expect(was_saved(dir, catalog, second, catalogs));
    // The first's book taken off the device: it offers Download again, the second not
    try std.testing.expect(!failed(linux.unlink(first_book)));
    try std.testing.expect(!was_saved(dir, catalog, first, catalogs));
    try std.testing.expect(was_saved(dir, catalog, second, catalogs));
    // Its name given to a third saved since: the third's, never the first's again
    const third = "https://books.example/poems/3";
    try std.testing.expect(file.write_small(first_book, "book"));
    note_saved(dir, catalog, third, "Books", "Poems.epub");
    try std.testing.expect(was_saved(dir, catalog, third, catalogs));
    try std.testing.expect(!was_saved(dir, catalog, first, catalogs));
}

test "a book's name given in a folder two catalogs share is the later catalog's book's" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "opds-saved-shared");
    defer test_paths.remove_folder(dir);
    var catalogs_buffer: [file.own_path_bytes_max]u8 = undefined;
    const catalogs = try test_paths.folder_path(&catalogs_buffer, "opds-saved-shared-books");
    defer test_paths.remove_folder(catalogs);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const books = try path_in(&folder_buffer, catalogs, "Books");
    try std.testing.expect(!failed(linux.mkdir(books, 0o755)));
    // Two catalogs of one title, so of one folder, each with a "Poems" of its own
    const x = source_lines.key("http://books.example/opds");
    const y = source_lines.key("https://books.example/opds");
    const x_entry = "http://books.example/poems";
    const y_entry = "https://books.example/poems";
    var book_buffer: [file.own_path_bytes_max]u8 = undefined;
    const book = try path_in(&book_buffer, catalogs, "Books/Poems.epub");
    try std.testing.expect(file.write_small(book, "book"));
    note_saved(dir, x, x_entry, "Books", "Poems.epub");
    try std.testing.expect(was_saved(dir, x, x_entry, catalogs));
    // X's taken off, then Y's saved by the name it had: Y's, never X's
    try std.testing.expect(!failed(linux.unlink(book)));
    try std.testing.expect(file.write_small(book, "book"));
    note_saved(dir, y, y_entry, "Books", "Poems.epub");
    try std.testing.expect(was_saved(dir, y, y_entry, catalogs));
    try std.testing.expect(!was_saved(dir, x, x_entry, catalogs));
    // A file of that name in another catalog's folder is another file
    var other_buffer: [file.own_path_bytes_max]u8 = undefined;
    const other = try path_in(&other_buffer, catalogs, "Other");
    try std.testing.expect(!failed(linux.mkdir(other, 0o755)));
    const z = source_lines.key("https://other.example/opds");
    const z_entry = "https://other.example/poems";
    var other_book_buffer: [file.own_path_bytes_max]u8 = undefined;
    const other_book = try path_in(&other_book_buffer, catalogs, "Other/Poems.epub");
    try std.testing.expect(file.write_small(other_book, "b"));
    note_saved(dir, z, z_entry, "Other", "Poems.epub");
    try std.testing.expect(was_saved(dir, z, z_entry, catalogs));
    try std.testing.expect(was_saved(dir, y, y_entry, catalogs));
}

test "a saved file of another version reads as none saved; an older one is made again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "opds-saved-versions");
    defer test_paths.remove_folder(dir);
    const catalog = source_lines.key("https://books.example/opds");
    const entry = "https://books.example/poems/1";
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    try std.testing.expect(!failed(linux.mkdir(try path_in(&folder_buffer, dir, "Books"), 0o755)));
    var book_buffer: [file.own_path_bytes_max]u8 = undefined;
    const book = try path_in(&book_buffer, dir, "Books/Poems.epub");
    try std.testing.expect(file.write_small(book, "b"));
    var keys_buffer: [saved_keys_bytes]u8 = undefined;
    const keys = saved_keys(&keys_buffer, catalog, source_lines.key(entry));
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try path_in(&path_buffer, dir, saved.name);
    // A later noface's: read as none, and kept as it is
    const later = std.fmt.comptimePrint("# version {d}\n", .{saved.version + 1});
    const newer = try std.mem.concat(alloc, u8, &.{ later, keys, "Books/Poems.epub\n" });
    try std.testing.expect(file.write_small(path, newer));
    try std.testing.expect(!was_saved(dir, catalog, entry, dir));
    note_saved(dir, catalog, entry, "Books", "Poems.epub");
    try std.testing.expectEqualStrings(newer, try file.read_whole(alloc, path));
    // The third, keyed by a row leading to a page of editions, the second, its file's
    // name alone, and the first, which said no version and named no file: read as none,
    // made again
    const third = try std.mem.concat(alloc, u8, &.{ "# version 3\n", keys, "Books/Poems.epub\n" });
    const second = try std.mem.concat(alloc, u8, &.{ "# version 2\n", keys, "Poems.epub\n" });
    for ([_][]const u8{ third, second, keys[0 .. keys.len - 1] }) |older| {
        try std.testing.expect(file.write_small(path, older));
        try std.testing.expect(!was_saved(dir, catalog, entry, dir));
        note_saved(dir, catalog, entry, "Books", "Poems.epub");
        try std.testing.expect(was_saved(dir, catalog, entry, dir));
        const head = std.fmt.comptimePrint("# version {d}\n", .{saved.version});
        const made_parts = .{ head, keys, "Books/Poems.epub\n" };
        const made = try std.mem.concat(alloc, u8, &made_parts);
        try std.testing.expectEqualStrings(made, try file.read_whole(alloc, path));
    }
}
