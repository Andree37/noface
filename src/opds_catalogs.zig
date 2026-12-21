//! The OPDS catalogs noface browses from the Sources page (screens/opds_browse.zig):
//! the web address of each catalog's first page, one a line in `catalogs.txt` in the
//! data folder, with its name after a tab (source_lines.zig). Project Gutenberg's is
//! listed until the reader writes the file otherwise: taken out, it stays out. Books got
//! from a catalog are saved in the documents' Catalogs folder, in a folder named after
//! it. "Catalog" is the screens' word; the code says `opds_`, as the device's own list of
//! its books is its catalog (model/catalog.zig).
const std = @import("std");
const assert = std.debug.assert;
const file = @import("sys/file.zig");
const url = @import("web/url.zig");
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
};

/// What the file says to a reader who opens it, ahead of the catalogs: the line saying
/// its version follows it (source_lines.zig `version`).
const header =
    \\# The catalogs noface browses from Sources: one OPDS catalog's web address a line,
    \\# its name after a tab. Books got from one are saved in documents/Catalogs, in a
    \\# folder named after it. A line starting with # is a note; the version line says
    \\# how noface reads the file.
    \\
;

/// Project Gutenberg's catalog of its free books (its OPDS 1.2 feed), listed until the
/// reader writes the file otherwise.
const gutenberg_line = "https://www.gutenberg.org/ebooks.opds/\tProject Gutenberg\n";

/// The folder in the documents the books got from catalogs are saved in, a folder of
/// each catalog's in it (article_download.zig `titled_folder`).
pub const folder_name = "Catalogs";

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

/// The address of the catalog of key `key` in `data_dir`, copied into `buffer`: null
/// for one listed no more, or past what the buffer holds.
pub fn address_of(data_dir: []const u8, key: u64, buffer: []u8) ?[]const u8 {
    assert(data_dir.len > 0);
    assert(buffer.len > 0);
    const m = store.mapped(data_dir) orelse return null;
    defer m.done();
    var lines = std.mem.splitScalar(u8, m.data, '\n');
    while (lines.next()) |text| {
        const line = source_lines.line_in(text) orelse continue;
        if (source_lines.key(line.address) != key) continue;
        if (line.address.len > buffer.len) return null; // Past any fetched
        @memcpy(buffer[0..line.address.len], line.address);
        const address = buffer[0..line.address.len];
        assert(url.fetchable(address));
        return address;
    }
    return null;
}

comptime {
    // Gutenberg's line is one the file reads: an address, its name after a tab
    assert(std.mem.startsWith(u8, gutenberg_line, "https://"));
    assert(std.mem.endsWith(u8, gutenberg_line, "\n"));
}

test "with no file, Gutenberg is listed and nothing is written" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "opds-catalogs");
    defer test_paths.remove_folder(dir);
    var out: [2]Catalog = undefined;
    const shown = store.page(dir, 0, &out);
    try std.testing.expectEqual(source_lines.Shown{ .filled = 1, .count = 1 }, shown);
    try std.testing.expectEqualStrings("Project Gutenberg", out[0].name());
    var buffer: [url.address_bytes_max]u8 = undefined;
    const address = address_of(dir, out[0].key, &buffer).?;
    try std.testing.expectEqualStrings("https://www.gutenberg.org/ebooks.opds/", address);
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
    var buffer: [url.address_bytes_max]u8 = undefined;
    const gone = source_lines.key("https://gone.example/");
    try std.testing.expectEqual(null, address_of(dir, gone, &buffer));
}
