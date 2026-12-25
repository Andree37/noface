//! Device tests' switch: while its file is there (sys/paths.zig `dry_run`), noface
//! writes nothing into the device's own records (notes, reading places) and asks no
//! sync of them; it reads them all the same. Its own files, a test folder's, are kept as
//! ever. The launcher sets it as each run starts (src/launch.zig `start`): on for a
//! test's books (`noface-launch e2e`), off for the reader's own, so a switch a test run
//! left behind never outlasts the next start.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("calls.zig");
const os = @import("os.zig");
const own_paths = @import("paths.zig");
const file = @import("file.zig");

comptime {
    assert(own_paths.dry_run[0] == '/'); // Found wherever noface was started from
}

/// Where the switch is: the device's (sys/paths.zig `dry_run`), or a scenario's own
/// folder while it runs (scenarios/harness.zig), so a run on this computer never sees
/// another's.
pub var at: [:0]const u8 = own_paths.dry_run;

/// Whether writes to the device's own records are switched off.
pub fn on() bool {
    const result = linux.open(at, .{ .ACCMODE = .RDONLY }, 0);
    if (os.failed(result)) return false;
    // Ignored: the file was only looked for; closing it can lose nothing.
    _ = linux.close(@intCast(result));
    return true;
}

/// The switch on or off, as a run starts: true when it's as asked. The file in /tmp,
/// which is in RAM, goes at the next boot whatever this does.
pub fn set(switched_on: bool) bool {
    assert(at[0] == '/'); // Found wherever noface was started from
    assert(at.len < file.own_path_bytes_max);
    if (switched_on) {
        // One that can't be written is told by `on` below
        _ = file.write_small(at, "1\n");
    } else {
        // Ignored: a file already gone is what switching off wants
        _ = linux.unlink(at);
    }
    return on() == switched_on;
}

test "writes are switched off exactly while the switch's file is there" {
    try std.testing.expectEqual(file.exists(at), on());
}
