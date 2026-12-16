//! A file noface ships in its folder and keeps a copy of elsewhere on the Kindle: the
//! startup file in /etc/upstart (start_at_boot.zig), and the shell file that opens
//! noface, in the books' folder and KPM's packages (launch_host.zig). How the copy
//! stands against the shipped file, and the one way it's copied over.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("../sys/file.zig");
const test_paths = @import("../sys/test_paths.zig");

/// The shipped files are small: the startup file a few lines, the shell file a header
/// with its icon. One this long or longer is read as no file noface ships.
const bytes_max = 32 << 10;

pub const Kept = struct {
    /// The file in noface's folder, which an update brings.
    shipped: [:0]const u8,
    /// Where its copy goes.
    copy: [:0]const u8,

    /// How the copy stands against the shipped file.
    pub const State = enum {
        /// The same bytes.
        current,
        /// There, but different: an older version's.
        outdated,
        /// Not there.
        missing,
        /// The shipped file can't be read, or is too long to be one: nothing to copy.
        unshipped,
    };

    pub fn state(k: *const Kept) State {
        assert(k.shipped[0] == '/');
        assert(!std.mem.eql(u8, k.shipped, k.copy));
        var want_buffer: [bytes_max]u8 = undefined;
        var have_buffer: [bytes_max]u8 = undefined;
        const want = file.read_system(k.shipped, &want_buffer);
        if (want.len == 0 or want.len == want_buffer.len) return .unshipped;
        const have = file.read_system(k.copy, &have_buffer);
        if (have.len == 0) return .missing;
        return if (std.mem.eql(u8, want, have)) .current else .outdated;
    }

    /// Copies the shipped file over the copy, written beside it and renamed over it, so
    /// a power cut leaves the old copy or the new one whole, never a starter cut short;
    /// the startup file's folder needs it remounted first, which the caller does.
    /// Whether the copy is current afterwards, which is what counts.
    pub fn copy_over(k: *const Kept) bool {
        assert(k.shipped[0] == '/');
        assert(k.copy[0] == '/');
        assert(!std.mem.eql(u8, k.shipped, k.copy)); // Never written beside itself
        if (!file.copy_file(k.shipped, k.copy)) return false;
        return k.state() == .current;
    }
};

test "a copy is current, outdated or missing against what's shipped" {
    var buffers: [2][64]u8 = undefined;
    const shipped = try test_paths.file_path(&buffers[0], "kept-shipped");
    const copy = try test_paths.file_path(&buffers[1], "kept-copy");
    const kept: Kept = .{ .shipped = shipped, .copy = copy };
    try std.testing.expectEqual(Kept.State.unshipped, kept.state());
    try std.testing.expect(file.write_small(shipped, "#!/bin/sh\nexec x\n"));
    try std.testing.expectEqual(Kept.State.missing, kept.state());
    try std.testing.expect(file.write_small(copy, "#!/bin/sh\nexec old\n"));
    try std.testing.expectEqual(Kept.State.outdated, kept.state());
    try std.testing.expect(kept.copy_over());
    try std.testing.expectEqual(Kept.State.current, kept.state());
    // Written beside the copy and renamed over it: nothing is left beside it
    var beside_buffer: [80]u8 = undefined;
    try std.testing.expect(!file.exists(try file.Beside.path_of(&beside_buffer, copy)));
}
