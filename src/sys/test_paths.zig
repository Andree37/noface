//! Where the tests keep their own files and folders: in /tmp, each named for its test
//! and this run's process, so two runs at once never share one, and nothing a run
//! before left is taken for this one's. Only the tests use it.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
const linux = @import("calls.zig");
const process = @import("process.zig");
const failed = @import("os.zig").failed;

/// How every path here starts, and so all `remove_folder` removes.
const prefix = "/tmp/noface-";

/// "/tmp/noface-<name>-<pid>" in `buffer`, for a test's file: none there, a file a run
/// before left removed.
pub fn file_path(buffer: []u8, name: []const u8) ![:0]u8 {
    const path = try named(buffer, name);
    _ = linux.unlink(path); // Ignored: only there after a run that stopped
    return path;
}

/// "/tmp/noface-<name>-<pid>" in `buffer`, for a test's folder: made afresh, empty,
/// whatever a run before left in it removed. Removed with `remove_folder`.
pub fn folder_path(buffer: []u8, name: []const u8) ![:0]u8 {
    const path = try named(buffer, name);
    remove_folder(path);
    if (failed(linux.mkdir(path, 0o755))) return error.CantMakeFolder;
    return path;
}

/// Removes a test's folder (`folder_path`) and all in it.
pub fn remove_folder(path: [:0]const u8) void {
    // Never anything but a test's own folder: this removes it whole
    assert(std.mem.startsWith(u8, path, prefix));
    assert(std.mem.indexOf(u8, path, "..") == null);
    var out: [64]u8 = undefined;
    const argv = [_:null]?[*:0]const u8{ "/bin/rm", "-rf", path };
    _ = process.run(&argv, &out); // Ignored: only /tmp is left fuller
}

/// The file at `path` last changed at `modified_s`, since 1970, whatever the time is.
pub fn date_file(path: [:0]const u8, modified_s: u64) error{CantDate}!void {
    assert(path[0] == '/');
    const at: std.c.timespec = .{ .sec = @intCast(modified_s), .nsec = 0 };
    const times = [2]std.c.timespec{ at, at }; // Read, and changed
    if (std.c.utimensat(std.c.AT.FDCWD, path, &times, 0) != 0) return error.CantDate;
}

fn named(buffer: []u8, name: []const u8) ![:0]u8 {
    assert(name.len > 0);
    assert(std.mem.indexOfScalar(u8, name, '/') == null); // One name, in /tmp itself
    const path = try std.fmt.bufPrintSentinel(buffer, prefix ++ "{s}-{d}", .{
        name,
        linux.getpid(),
    }, 0);
    assert(std.mem.startsWith(u8, path, prefix));
    return path;
}

test "a test's folder is made empty, whatever a run before left, and removed whole" {
    var buffer: [64]u8 = undefined;
    const folder = try folder_path(&buffer, "test-paths");
    var inside_buffer: [96]u8 = undefined;
    const inside = try path_in(&inside_buffer, folder, "left");
    try std.testing.expect(!failed(linux.mkdir(inside, 0o755)));
    try std.testing.expectEqualStrings(folder, try folder_path(&buffer, "test-paths"));
    try std.testing.expect(!failed(linux.mkdir(inside, 0o755))); // Gone with the first
    remove_folder(folder);
    try std.testing.expect(!failed(linux.mkdir(folder, 0o755))); // Gone whole
    remove_folder(folder);
}
