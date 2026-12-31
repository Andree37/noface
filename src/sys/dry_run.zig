//! Device tests' switch: while its file is there (sys/paths.zig `dry_run`), noface
//! writes nothing into the device's own records (notes, reading places) and asks no
//! sync of them; it reads them all the same. The launcher sets it as each run starts
//! (src/launch.zig `start`), on for a test's books, off for the reader's own.
const std = @import("std");
const assert = std.debug.assert;
const os = @import("os.zig");
const own_paths = @import("paths.zig");
const file = @import("file.zig");

comptime {
    assert(std.fs.path.isAbsolutePosix(own_paths.dry_run));
}

/// Where the switch is: the device's (sys/paths.zig `dry_run`), or in a scenario's own
/// folder while it runs (scenarios/harness.zig).
pub var at: [:0]const u8 = own_paths.dry_run;

/// Whether writes to the device's own records are switched off.
pub fn on() bool {
    return file.exists(at);
}

/// The switch on or off, as a run starts: true when it's as asked. Its file is in /tmp, in
/// RAM, so a restart switches it off.
pub fn set(switched_on: bool) bool {
    assert(std.fs.path.isAbsolutePosix(at));
    assert(at.len < file.own_path_bytes_max);
    if (switched_on) return file.write_small(at, "1\n") or on();
    os.remove(at);
    return !on();
}

test "writes are switched off exactly while the switch's file is there" {
    try std.testing.expectEqual(file.exists(at), on());
}
