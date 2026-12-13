//! How the launcher (src/launch.zig) starts noface on the pretend reader: it only
//! waits, with nothing of its own to stop first or to show a notice with. Conforms to
//! platform/contracts.zig `Launch`.
const std = @import("std");
const assert = std.debug.assert;
const contracts = @import("../platform/contracts.zig");

/// Its launcher draws nothing over noface: started at once.
pub const start_wait_ms: u32 = 0;

/// Nothing competes for the screen.
pub fn before_start() void {}

/// The tests' device asks nothing of the user it runs as.
pub fn with_rights() contracts.Rights {
    return .here;
}

/// No screen of its own to show it on: the launcher's log says it.
pub fn notice(lines: []const [:0]const u8) void {
    assert(lines.len > 0);
}
