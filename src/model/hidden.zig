//! Books hidden from the library, shown only among the hidden books, behind their PIN
//! (model/hidden_pin.zig): one a line, each by its name (`name_of`). A book the
//! device's store knows is named "<key>\t<kind>", as the device's own software names it
//! (a sample and the book bought have one key, but not one kind), the same whether it's
//! in the cloud or on the device, so it stays hidden through a download and the
//! download's removal; any other book (an EPUB or PDF copied over the cable) by its
//! whole path, as its state is kept by it. Hidden here only: a store's book stays in the
//! reader's store library, and on their other devices. The file's lines written before
//! books on the device could be hidden name store books alone, and read the same.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
const catalog = @import("catalog.zig");

/// The hidden books' file in the data folder `state_dir`. Its name is said only here,
/// so the card that writes it and the library build that reads it never part ways.
pub fn file_path(buffer: []u8, state_dir: []const u8) ![:0]u8 {
    assert(state_dir.len > 0);
    const p = try path_in(buffer, state_dir, "hidden");
    assert(std.mem.endsWith(u8, p, "/hidden"));
    return p;
}

/// The longest name kept: a key and a kind, each as long as the catalog's ids go, or a
/// path as long as `path_bytes_max`, the longest a book's path is read.
pub fn name_bytes_max(comptime path_bytes_max: u32) u32 {
    return @max(2 * catalog.id_bytes_max + 1, path_bytes_max);
}

/// Book `e`'s name, the line that hides it without its end, into `buffer`: by its
/// store's key and kind when the store knows it, else by its whole path. Null for a
/// book no line can hold (`holds`, `path_name`): never hidden, as it can't be named.
pub fn name_of(buffer: []u8, e: *const catalog.Entry) ?[]const u8 {
    if (!e.in_store()) return path_name(e.path);
    if (!holds(e.key, e.kind)) return null;
    const line = std.fmt.bufPrint(buffer, "{s}\t{s}", .{ e.key, e.kind }) catch return null;
    assert(line.len > e.key.len);
    assert(named(line) != null);
    return line;
}

/// A book's whole `path` as its name, or null for one no line can hold: one not from
/// the root, or with a line's end or a tab in it, which would read back as another.
pub fn path_name(path: []const u8) ?[]const u8 {
    if (path.len == 0 or path[0] != '/') return null;
    if (std.mem.indexOfAny(u8, path, "\t\r\n") != null) return null;
    assert(named(path) != null);
    return path;
}

/// Whether a line holds a book's `key` and `kind` whole, and reads back as them: each
/// one word of visible characters, as long as the catalog's ids go at most.
fn holds(key: []const u8, kind: []const u8) bool {
    for ([_][]const u8{ key, kind }) |id| {
        if (id.len == 0 or id.len > catalog.id_bytes_max) return false;
        for (id) |c| {
            if (!std.ascii.isPrint(c) or c == ' ') return false;
        }
    }
    assert(key.len > 0);
    assert(kind.len > 0);
    return true;
}

/// What a line of the file names, or null for a line that names no book: a store's
/// "<key>\t<kind>", or a path.
pub fn named(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, line, "\r");
    if (trimmed.len == 0) return null;
    const by_path = trimmed[0] == '/';
    if (!by_path and std.mem.indexOfScalar(u8, trimmed, '\t') == null) return null;
    assert(trimmed.len <= line.len);
    assert(std.mem.indexOfScalar(u8, trimmed, '\n') == null); // A line, as split
    return trimmed;
}

test "a store's book is named by key and kind, any other by its whole path" {
    var buffer: [64]u8 = undefined;
    var e: catalog.Entry = .{
        .path = "/mnt/us/documents/A Book.epub",
        .title = "A Book",
        .author = "",
        .percent = 0,
        .last = 0,
    };
    try std.testing.expectEqualStrings("/mnt/us/documents/A Book.epub", name_of(&buffer, &e).?);
    e.key = "B0ABC";
    e.kind = "EBOK";
    try std.testing.expectEqualStrings("B0ABC\tEBOK", name_of(&buffer, &e).?);
    // In the cloud, or on the device: one name
    e.availability = .cloud;
    try std.testing.expectEqualStrings("B0ABC\tEBOK", name_of(&buffer, &e).?);
    e.kind = "EB OK";
    try std.testing.expect(name_of(&buffer, &e) == null);
}

test "a line names a book by key and kind, or by path; any other names none" {
    try std.testing.expectEqualStrings("B0ABC\tEBOK", named("B0ABC\tEBOK\r").?);
    try std.testing.expectEqualStrings("/a b/c.pdf", named("/a b/c.pdf").?);
    try std.testing.expect(named("B0ABC") == null);
    try std.testing.expect(named("  ") == null);
    try std.testing.expect(named("") == null);
    try std.testing.expect(path_name("relative.epub") == null);
    try std.testing.expect(path_name("/a\tb.epub") == null);
    try std.testing.expect(path_name("/a\nb.epub") == null);
}

test "a line holds a book's ids only when each is one plain word that fits" {
    try std.testing.expect(holds("B0ABC", "EBOK"));
    try std.testing.expect(!holds("", "EBOK"));
    try std.testing.expect(!holds("B0ABC", ""));
    try std.testing.expect(!holds("B0\tABC", "EBOK"));
    try std.testing.expect(!holds("B0ABC", "EB OK"));
    try std.testing.expect(!holds("B0ABC\n", "EBOK"));
    const long: [catalog.id_bytes_max + 1]u8 = @splat('a');
    try std.testing.expect(!holds(&long, "EBOK"));
    try std.testing.expect(holds(long[0..catalog.id_bytes_max], "EBOK"));
}
