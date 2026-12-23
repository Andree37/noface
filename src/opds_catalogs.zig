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
const test_paths = @import("sys/test_paths.zig");

/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.opds_catalogs);

/// The catalogs browsed, in the data folder: its name says what it is to a reader who
/// opens it over USB.
pub const store: source_lines.Store = .{
    .name = "catalogs.txt",
    .header = header,
    .defaults = gutenberg_line,
    .folders = "catalogs-folders",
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

/// The books saved from catalogs, in the data folder, one a line: the catalog's key, a
/// tab, and the key of the address of the entry the book was saved from
/// (source_lines.zig `key`), each in hex (`key_hex`). An entry's row says Saved by it
/// (`was_saved`), never by the title its book is named after, which another entry may
/// share. A book saved before these were kept has no line: its entry offers Download
/// again, which saves another beside it, numbered.
const saved_name = "catalogs-saved";
/// A line of the saved file: two keys, a tab between.
const saved_line_bytes = 2 * source_lines.key_hex_bytes + "\t".len;

/// The saved file's line for the entry at `entry_address` saved from catalog
/// `catalog_key`, into `buffer`.
fn saved_line(
    buffer: *[saved_line_bytes]u8,
    catalog_key: u64,
    entry_address: []const u8,
) []const u8 {
    assert(entry_address.len > 0);
    assert(entry_address.len <= url.address_bytes_max);
    var catalog_hex: [source_lines.key_hex_bytes]u8 = undefined;
    var entry_hex: [source_lines.key_hex_bytes]u8 = undefined;
    const parts = .{
        source_lines.key_hex(&catalog_hex, catalog_key),
        source_lines.key_hex(&entry_hex, source_lines.key(entry_address)),
    };
    // Ignored: sized for two keys and a tab
    const line = std.fmt.bufPrint(buffer, "{s}\t{s}", parts) catch unreachable;
    assert(line.len == saved_line_bytes);
    return line;
}

/// The entry at `entry_address` noted as saved from catalog `catalog_key` in `data_dir`,
/// once its book is: not noted when it can't be written, or its address is past any
/// fetched, and then its row offers Download again.
pub fn note_saved(data_dir: []const u8, catalog_key: u64, entry_address: []const u8) void {
    assert(data_dir.len > 0);
    assert(entry_address.len > 0);
    if (entry_address.len > url.address_bytes_max) return; // Past any fetched
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = path_in(&path_buffer, data_dir, saved_name) catch return;
    var line_buffer: [saved_line_bytes]u8 = undefined;
    const line = saved_line(&line_buffer, catalog_key, entry_address);
    if (!file.append_line(path, line)) log.info("saved book not noted", .{});
}

/// Whether the entry at `entry_address` was saved from catalog `catalog_key` in
/// `data_dir` (`note_saved`): the saved file read through, a line at a time, so it takes
/// no memory however many books were saved.
pub fn was_saved(data_dir: []const u8, catalog_key: u64, entry_address: []const u8) bool {
    assert(data_dir.len > 0);
    assert(entry_address.len > 0);
    if (entry_address.len > url.address_bytes_max) return false; // Never noted
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = path_in(&path_buffer, data_dir, saved_name) catch return false;
    const data = file.map(path) catch return false; // None saved yet
    defer file.unmap(data);
    var line_buffer: [saved_line_bytes]u8 = undefined;
    const wanted = saved_line(&line_buffer, catalog_key, entry_address);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, wanted)) return true;
    }
    return false;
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

test "a book saved is known by its entry's address, never by a title another shares" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "opds-saved");
    defer test_paths.remove_folder(dir);
    const catalog = source_lines.key("https://books.example/opds");
    const other_catalog = source_lines.key("https://other.example/opds");
    // Two entries, both "Poems" to a reader, at addresses of their own
    const first = "https://books.example/poems/1";
    const second = "https://books.example/poems/2";
    try std.testing.expect(!was_saved(dir, catalog, first)); // No file yet
    note_saved(dir, catalog, first);
    try std.testing.expect(was_saved(dir, catalog, first));
    try std.testing.expect(!was_saved(dir, catalog, second));
    try std.testing.expect(!was_saved(dir, other_catalog, first)); // Saved from another
    note_saved(dir, catalog, second);
    try std.testing.expect(was_saved(dir, catalog, first));
    try std.testing.expect(was_saved(dir, catalog, second));
}
