//! The pretend reader's own books for `noface selftest` (src/scenarios.zig): it keeps no
//! list of them (no catalog), so only the EPUBs every device has are opened. Reached
//! through scenarios/family.zig `selftest`.
const std = @import("std");
const harness = @import("../harness.zig");
const fake_device = @import("../fake_device.zig");

/// What the books are, as the report names them.
pub const kind: []const u8 = "listed";

pub fn books(alloc: std.mem.Allocator) fake_device.ListError![]const harness.RealBook {
    _ = alloc;
    return &.{};
}
