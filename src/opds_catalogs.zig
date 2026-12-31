//! The OPDS catalogs noface browses from the Sources page (screens/opds_browse.zig), and
//! which books were saved from them. What their files hold is in docs/SAVED_DATA.md.
//! "Catalog" is the screens' word; the code says `opds_`, as the device's own list of its
//! books is its catalog (model/catalog.zig).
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

const log = std.log.scoped(.opds_catalogs);

/// The catalogs browsed.
pub const store: source_lines.Store = .{
    .name = "catalogs.txt",
    .header = header,
    .defaults = gutenberg_line,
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

/// Project Gutenberg's catalog of its free books, with the address its search results are at:
/// the search description its pages name isn't there to be read.
const gutenberg_line = "https://www.gutenberg.org/ebooks.opds/\tProject Gutenberg\t" ++
    "https://www.gutenberg.org/ebooks/search.opds/?query={searchTerms}\n";

/// The folder in the documents the books got from catalogs are saved in, a folder of
/// each catalog's in it (`store`'s `folder_of`, article_download.zig `titled_folder`).
pub const folder_name = "Catalogs";

/// The books saved from catalogs, one a line: the catalog's key, the key of the address of
/// the entry it was saved from, and where its file is in the Catalogs folder.
const saved: source_lines.Keyed = .{
    .name = "catalogs-saved",
    .version = 4,
    .older = .none,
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
    const digits = source_lines.key_hex_bytes;
    const half = saved_keys_bytes / 2;
    for ([_]u64{ catalog_key, entry_key }, [_]u32{ 0, half }) |key, at| {
        const hex = source_lines.key_hex(buffer[at..][0..digits], key);
        assert(hex.len == digits);
        buffer[at + digits] = '\t';
    }
    assert(buffer[saved_keys_bytes - 1] == '\t');
    return buffer;
}

/// The entry at `entry_address` noted as saved from catalog `catalog_key` in `data_dir`, once
/// its book is, as `file_name` in `folder`, the catalog's: its row offers it again if not.
pub fn note_saved(
    data_dir: []const u8,
    catalog_key: u64,
    entry_address: []const u8,
    folder: []const u8,
    file_name: []const u8,
) void {
    assert(data_dir.len > 0);
    assert(entry_address.len > 0);
    if (entry_address.len > url.address_bytes_max) return;
    var line_buffer: [saved_line_bytes_max]u8 = undefined;
    const entry_key = source_lines.key(entry_address);
    const keys = saved_keys(line_buffer[0..saved_keys_bytes], catalog_key, entry_key);
    const after_keys = line_buffer[keys.len..];
    const parts = .{ folder, file_name };
    const place = std.fmt.bufPrint(after_keys, "{s}/{s}", parts) catch "";
    assert(one_place(place));
    const line = line_buffer[0 .. keys.len + place.len];
    const from = saved.read_as(data_dir);
    const noted = from.growable() and saved.add(data_dir, from, line);
    if (!noted) log.info("saved book not noted", .{});
}

/// Whether the entry at `entry_address` was saved from catalog `catalog_key` in `data_dir`
/// (`note_saved`), and the file its last saving named is still in `catalogs`, their folder.
pub fn was_saved(
    data_dir: []const u8,
    catalog_key: u64,
    entry_address: []const u8,
    catalogs: []const u8,
) bool {
    assert(data_dir.len > 0);
    assert(catalogs.len > 0);
    if (entry_address.len > url.address_bytes_max) return false;
    const read = saved.pass(data_dir);
    defer read.done();
    const place = last_saved(read.data, catalog_key, source_lines.key(entry_address)) orelse
        return false;
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = path_in(&path_buffer, catalogs, place) catch return false;
    return file.exists(path);
}

/// Where in the Catalogs folder the entry of key `entry_key` from catalog `catalog_key` was
/// last saved, by `data`, the saved file's bytes: null for none, or where another was since.
fn last_saved(data: []const u8, catalog_key: u64, entry_key: u64) ?[]const u8 {
    var wanted_buffer: [saved_keys_bytes]u8 = undefined;
    const wanted = saved_keys(&wanted_buffer, catalog_key, entry_key);
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len <= saved_keys_bytes) continue;
        const place = line[saved_keys_bytes..];
        if (!one_place(place)) continue;
        if (std.mem.startsWith(u8, line, wanted)) {
            found = place;
        } else if (found) |last| {
            const anothers_now = std.mem.eql(u8, last, place);
            if (anothers_now) found = null;
        }
    }
    if (found) |place| assert(one_place(place));
    return found;
}

/// Whether `place` names a file in a folder of the Catalogs folder, as a saved book's is: a
/// folder, a slash, a file, neither hidden, never a path past them.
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

/// A catalog's line as browsing it takes it: its first page's address, and the template of
/// its search's results' address, empty for none noface searches by (`searchable`).
pub const Listed = struct { address: []const u8, search: []const u8 };

/// The catalog of key `key` in `data_dir`, its address and search copied into the buffers:
/// null for one listed no more, or an address past any fetched.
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
        if (line.address.len > address_buffer.len) return null;
        @memcpy(address_buffer[0..line.address.len], line.address);
        var fields_after_the_title = std.mem.splitScalar(u8, line.rest, '\t');
        const given = fields_after_the_title.first();
        const kept = if (opensearch.searchable(given)) given else "";
        assert(kept.len <= search_buffer.len);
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

/// The catalog of key `key` in `data_dir` searched by `template` from now on, its line
/// written again with it after its name. Whether it was: never for one listed no more.
pub fn set_search(data_dir: []const u8, key: u64, template: []const u8) bool {
    assert(opensearch.searchable(template));
    assert(std.mem.indexOfAny(u8, template, "\t\n") == null);
    var line_buffer: [line_bytes_max]u8 = undefined;
    const searched = found: {
        const m = store.mapped(data_dir) orelse return false;
        defer m.done();
        var lines = std.mem.splitScalar(u8, m.data, '\n');
        while (lines.next()) |text| {
            const line = source_lines.line_in(text) orelse continue;
            if (source_lines.key(line.address) != key) continue;
            if (line.address.len > url.address_bytes_max) return false;
            const parts = .{ line.address, source_lines.title_kept(line.title), template };
            const written = std.fmt.bufPrint(&line_buffer, "{s}\t{s}\t{s}", parts);
            break :found written catch return false;
        }
        return false;
    };
    const done = store.rewrite(data_dir, key, searched);
    log.info("catalog search set: {}", .{done});
    return done;
}

/// The longest line `set_search` writes: an address, a name and a template, tabs apart.
const line_bytes_max = 2 * url.address_bytes_max + source_lines.title_bytes_max + 2;

comptime {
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

test "Gutenberg removed stays gone, the note and version written; one added twice is one" {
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
    const without_a_search = listed(dir, out[0].key, &address_buffer, &search_buffer).?;
    try std.testing.expectEqualStrings("", without_a_search.search);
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
    const first = "https://books.example/poems/1";
    const second = "https://books.example/poems/2";
    var first_buffer: [file.own_path_bytes_max]u8 = undefined;
    const first_book = try path_in(&first_buffer, catalogs, "Books/Poems.epub");
    var second_buffer: [file.own_path_bytes_max]u8 = undefined;
    const second_book = try path_in(&second_buffer, catalogs, "Books/Poems 2.epub");
    try std.testing.expect(!was_saved(dir, catalog, first, catalogs));
    try std.testing.expect(file.write_small(first_book, "book"));
    note_saved(dir, catalog, first, "Books", "Poems.epub");
    try std.testing.expect(was_saved(dir, catalog, first, catalogs));
    try std.testing.expect(!was_saved(dir, catalog, second, catalogs));
    try std.testing.expect(!was_saved(dir, other_catalog, first, catalogs));
    try std.testing.expect(file.write_small(second_book, "book"));
    note_saved(dir, catalog, second, "Books", "Poems 2.epub");
    try std.testing.expect(was_saved(dir, catalog, first, catalogs));
    try std.testing.expect(was_saved(dir, catalog, second, catalogs));
    try std.testing.expect(!failed(linux.unlink(first_book)));
    try std.testing.expect(!was_saved(dir, catalog, first, catalogs));
    try std.testing.expect(was_saved(dir, catalog, second, catalogs));
    const third_by_the_firsts_name = "https://books.example/poems/3";
    try std.testing.expect(file.write_small(first_book, "book"));
    note_saved(dir, catalog, third_by_the_firsts_name, "Books", "Poems.epub");
    try std.testing.expect(was_saved(dir, catalog, third_by_the_firsts_name, catalogs));
    try std.testing.expect(!was_saved(dir, catalog, first, catalogs));
}

test "a name given again in a folder two catalogs share is the later one's book's alone" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "opds-saved-shared");
    defer test_paths.remove_folder(dir);
    var catalogs_buffer: [file.own_path_bytes_max]u8 = undefined;
    const catalogs = try test_paths.folder_path(&catalogs_buffer, "opds-saved-shared-books");
    defer test_paths.remove_folder(catalogs);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const books = try path_in(&folder_buffer, catalogs, "Books");
    try std.testing.expect(!failed(linux.mkdir(books, 0o755)));
    const x = source_lines.key("http://books.example/opds");
    const y = source_lines.key("https://books.example/opds");
    const x_entry = "http://books.example/poems";
    const y_entry = "https://books.example/poems";
    var book_buffer: [file.own_path_bytes_max]u8 = undefined;
    const book = try path_in(&book_buffer, catalogs, "Books/Poems.epub");
    try std.testing.expect(file.write_small(book, "book"));
    note_saved(dir, x, x_entry, "Books", "Poems.epub");
    try std.testing.expect(was_saved(dir, x, x_entry, catalogs));
    try std.testing.expect(!failed(linux.unlink(book)));
    try std.testing.expect(file.write_small(book, "book"));
    note_saved(dir, y, y_entry, "Books", "Poems.epub");
    try std.testing.expect(was_saved(dir, y, y_entry, catalogs));
    try std.testing.expect(!was_saved(dir, x, x_entry, catalogs));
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
    const later_nofaces = std.fmt.comptimePrint("# version {d}\n", .{saved.version + 1});
    const newer = try std.mem.concat(alloc, u8, &.{ later_nofaces, keys, "Books/Poems.epub\n" });
    try std.testing.expect(file.write_small(path, newer));
    try std.testing.expect(!was_saved(dir, catalog, entry, dir));
    note_saved(dir, catalog, entry, "Books", "Poems.epub");
    try std.testing.expectEqualStrings(newer, try file.read_whole(alloc, path));
    const third = try std.mem.concat(alloc, u8, &.{ "# version 3\n", keys, "Books/Poems.epub\n" });
    const second = try std.mem.concat(alloc, u8, &.{ "# version 2\n", keys, "Poems.epub\n" });
    const first = keys[0 .. keys.len - "\t".len];
    for ([_][]const u8{ third, second, first }) |older| {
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
