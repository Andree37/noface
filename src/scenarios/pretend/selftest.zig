//! The pretend reader's own books for `noface selftest` (src/scenarios.zig): it keeps no
//! list of them (no catalog), so only the EPUBs every device has are opened. Reached
//! through scenarios/family.zig `selftest`.
const std = @import("std");
const harness = @import("../harness.zig");
const fake_device = @import("../fake_device.zig");

/// What the books are, as the report names them.
pub const kind: []const u8 = "listed";

/// None: it has no books of its own to open.
pub fn refused(err: anyerror) bool {
    std.debug.assert(@errorName(err).len > 0); // Whichever it is, a failure here
    return false;
}

pub fn books(alloc: std.mem.Allocator) fake_device.ListError![]const harness.RealBook {
    _ = alloc;
    return &.{};
}
