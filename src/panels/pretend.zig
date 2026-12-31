//! The pretend reader's panel driver, for the tests' second family: a driver that gives
//! its name as "pretend-epd", takes every refresh and has none to wait for. Conforms to
//! platform/contracts.zig `Panel`.
const std = @import("std");
const assert = std.debug.assert;
const epd = @import("../epd/screen.zig");

/// The first marker a refresh is sent with.
pub const marker_first: u32 = 1;

/// The name the pretend driver gives.
const driver_name = "pretend-epd";

/// Whether the framebuffer's driver, by the name it gives, is the pretend one.
pub fn accepts(name: []const u8) bool {
    comptime assert(driver_name.len > 0);
    const mine = std.mem.eql(u8, name, driver_name);
    if (mine) assert(name.len == driver_name.len);
    return mine;
}

/// The framebuffer as noface draws it: the pretend one is a byte a pixel and upright.
pub fn prepare(fd: i32) bool {
    assert(fd >= 0);
    return true;
}

/// A refresh of `area`, taken: there's no panel to send it to.
pub fn send(fd: i32, area: epd.Area, r: epd.Refresh, marker: u32) bool {
    assert(fd >= 0);
    assert(marker >= marker_first);
    assert(area.w > 0);
    _ = r;
    return true;
}

/// Nothing to wait for: every refresh is taken at once.
pub fn wait(fd: i32, marker: u32) epd.Waited {
    assert(fd >= 0);
    assert(marker >= marker_first);
    return .done;
}

/// Nothing refreshing to wait for: every refresh is taken at once.
pub fn wait_idle(fd: i32) epd.Collected {
    assert(fd >= 0);
    return .{};
}

/// The most a collect takes: there's never any to take, but a collect takes one at least.
pub const done_kept_max: u32 = 1;

/// Nothing kept of updates done: there's no queue of them to collect.
pub fn keeps_done(fd: i32) bool {
    assert(fd >= 0);
    return false;
}

pub const CollectError = error{};

/// Never called: `keeps_done` says there's nothing to collect.
pub fn collect(fd: i32) CollectError!u32 {
    assert(fd >= 0);
    unreachable;
}

test "the pretend driver is told by its own name alone" {
    try std.testing.expect(accepts(driver_name));
    try std.testing.expect(!accepts("hwtcon"));
    try std.testing.expect(!accepts(""));
}
