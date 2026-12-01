//! Device tests' switch: while its file is there (sys/paths.zig `dry_run`), noface
//! writes nothing into the device's own records (notes, reading places) and asks no
//! sync of them; it reads them all the same.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("calls.zig");
const os = @import("os.zig");
const own_paths = @import("paths.zig");
const file = @import("file.zig");

comptime {
    assert(own_paths.dry_run[0] == '/'); // Found wherever noface was started from
}

/// Whether writes to the device's own records are switched off.
pub fn on() bool {
    const result = linux.open(own_paths.dry_run, .{ .ACCMODE = .RDONLY }, 0);
    if (os.failed(result)) return false;
    // Ignored: the file was only looked for; closing it can lose nothing.
    _ = linux.close(@intCast(result));
    return true;
}

test "writes are switched off exactly while the switch's file is there" {
    try std.testing.expectEqual(file.exists(own_paths.dry_run), on());
}
