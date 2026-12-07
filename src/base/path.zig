//! A path in a folder, joined one way for every folder of noface: "<dir>/<name>", into
//! the caller's buffer, or into memory a caller keeps it in past the call.
const std = @import("std");
const assert = std.debug.assert;

/// "<dir>/<name>" in `buffer`: the path of `name` in folder `dir`, `name` a file's name
/// or a path under the folder ("documents/Book.epub").
pub fn path_in(buffer: []u8, dir: []const u8, name: []const u8) error{NoSpaceLeft}![:0]u8 {
    assert(dir.len > 0);
    assert(name.len > 0);
    assert(name[0] != '/'); // Under the folder, never a path of its own
    const path = try std.fmt.bufPrintSentinel(buffer, "{s}/{s}", .{ dir, name }, 0);
    assert(path.len == dir.len + 1 + name.len);
    assert(std.mem.endsWith(u8, path, name));
    return path;
}

/// "<dir>/<name>" in memory of `alloc`, the caller's to free: `path_in` for a caller
/// keeping the path past the call, however many it keeps.
pub fn path_in_allocated(
    alloc: std.mem.Allocator,
    dir: []const u8,
    name: []const u8,
) error{OutOfMemory}![:0]u8 {
    assert(dir.len > 0);
    assert(name.len > 0);
    assert(name[0] != '/'); // Under the folder, never a path of its own
    const path = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ dir, name }, 0);
    assert(path.len == dir.len + 1 + name.len);
    assert(std.mem.endsWith(u8, path, name));
    return path;
}

test "a path in a folder is the folder, a slash and the name, in a buffer or kept" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("/mnt/us/a.epub", try path_in(&buffer, "/mnt/us", "a.epub"));
    const sub = try path_in(&buffer, "/r", "documents/b.pdf");
    try std.testing.expectEqualStrings("/r/documents/b.pdf", sub);
    var small: [4]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, path_in(&small, "/r", "long"));
    const kept = try path_in_allocated(std.testing.allocator, "/r", "c");
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("/r/c", kept);
}
