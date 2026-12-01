//! The note noface keeps while it has the radio off for reading (src/wifi_saver.zig):
//! a file in its data folder, so the radio is put back even after a crash or a reboot.
//! Only the path is here; what it means is the Wi-Fi saver's.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("file.zig");
const own_paths = @import("paths.zig");

/// Where the note is kept: in the data folder noface was started with, a test's own, or
/// the reader's own, where the launcher looks. Owned by whoever acts on the radio (the
/// app, the launcher, a test), and handed to each verb of the Wi-Fi saver: noface keeps
/// no note of its own in a global.
pub const NotePath = struct {
    buffer: [bytes_max]u8,
    len: u32,

    /// Room for the note in any data folder noface takes, and its closing zero.
    const bytes_max = file.own_path_bytes_max + 1 + own_paths.data.wifi_paused.len + 1;

    /// The note in folder `dir`. A folder longer than any noface takes is refused, never
    /// quietly left pointing at another folder's note (the reader's, while a test runs).
    pub fn in(dir: []const u8) error{PathTooLong}!NotePath {
        assert(dir.len > 0);
        var note: NotePath = .{ .buffer = undefined, .len = 0 };
        const format = "{s}/" ++ own_paths.data.wifi_paused;
        const made = std.fmt.bufPrintSentinel(&note.buffer, format, .{dir}, 0) catch
            return error.PathTooLong;
        note.len = @intCast(made.len);
        note.invariants();
        return note;
    }

    pub fn path(n: *const NotePath) [*:0]const u8 {
        n.invariants();
        return n.buffer[0..n.len :0];
    }

    /// It names the note, after the last slash, with its closing zero.
    pub fn invariants(n: *const NotePath) void {
        assert(n.len > own_paths.data.wifi_paused.len);
        assert(n.len < n.buffer.len);
        assert(n.buffer[n.len] == 0);
        assert(std.mem.endsWith(u8, n.buffer[0..n.len], "/" ++ own_paths.data.wifi_paused));
    }
};

comptime {
    // A file's name, not a path: `NotePath` finds it after the last slash
    assert(own_paths.data.wifi_paused.len > 0);
    assert(std.mem.indexOfScalar(u8, own_paths.data.wifi_paused, '/') == null);
}

test "the note goes in any data folder noface takes, and a longer one is refused" {
    const longest: [file.own_path_bytes_max]u8 = @splat('d');
    const note = try NotePath.in(&longest);
    try std.testing.expect(std.mem.startsWith(u8, std.mem.span(note.path()), &longest));
    const longer: [file.own_path_bytes_max + NotePath.bytes_max]u8 = @splat('d');
    try std.testing.expectError(error.PathTooLong, NotePath.in(&longer));
}
