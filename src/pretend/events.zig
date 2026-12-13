//! The pretend reader's event sources: none besides its touches, as a device whose own
//! software tells noface nothing. Conforms to platform/contracts.zig `Events`; it lets
//! the tests run every part of noface on a second family (docs/ARCHITECTURE.md).
const std = @import("std");
const assert = std.debug.assert;
const input = @import("../input/input.zig");
const inputs = @import("../sys/inputs.zig");
const linux = @import("../sys/calls.zig");
const device = @import("../model/device.zig");
const Action = input.Action;
const Moment = input.Moment;

/// Nothing is held: whether `open` made them, for `release` to say they're given back.
pub const Sources = struct { opened: bool };

/// One slot, never filled: poll passes over it.
pub const slots: u32 = 1;

/// Its own software never draws over the lock screen.
pub const lock_repaints: input.LockRepaints = .{ .count = 0, .gap_us = 0 };

/// No input device of its own software's to pass over.
const ignored = [_][]const u8{};

pub fn find_inputs() inputs.Found {
    const found = inputs.find_inputs(&ignored);
    if (found.touch) |touch_number| assert(found.power != touch_number);
    return found;
}

/// The touch panel's device file, as found, or the model's own when none is.
pub fn touch_path(buffer: *inputs.InputPath, found: inputs.Found) [:0]const u8 {
    const fallback = device.input_fallback(device.target).touch;
    const path = inputs.input_path(buffer, found.touch, fallback);
    assert(path.len > 0);
    assert(path[0] == '/');
    return path;
}

pub const OpenError = error{};

pub fn open(found: inputs.Found) OpenError!Sources {
    if (found.touch) |touch_number| assert(found.power != touch_number);
    const s: Sources = .{ .opened = true };
    assert(s.opened);
    return s;
}

pub fn scripted() Sources {
    const s: Sources = .{ .opened = false };
    assert(!s.opened);
    return s;
}

pub fn release(s: *Sources) void {
    assert(@intFromPtr(s) != 0);
    s.opened = false;
}

/// The one slot, passed over.
pub fn poll_fds(s: *const Sources, m: Moment, fds: []linux.pollfd) void {
    assert(fds.len == slots);
    assert(m.last_input_us <= m.now_us);
    _ = s;
    fds[0] = .{ .fd = -1, .events = linux.POLL.IN, .revents = 0 };
}

/// Locked, it waits for a touch alone.
pub fn locked_wait_ms(s: *const Sources) i32 {
    assert(@intFromPtr(s) != 0);
    const ms: i32 = -1;
    assert(ms < 0); // Until a touch, however long
    return ms;
}

/// Owes nothing to anyone while it waits.
pub fn before_wait(s: *Sources, m: Moment) void {
    assert(@intFromPtr(s) != 0);
    assert(m.last_input_us <= m.now_us);
}

/// Has nothing to say.
pub fn after_wait(s: *Sources, m: Moment) ?Action {
    assert(@intFromPtr(s) != 0);
    assert(m.last_input_us <= m.now_us);
    return null;
}

pub fn news_waiting(s: *const Sources) bool {
    assert(@intFromPtr(s) != 0);
    assert(slots == 1);
    return false;
}

test "the pretend reader's sources say nothing, opened or scripted" {
    var s = scripted();
    const m: Moment = .{ .now_us = 1, .locked = true, .last_input_us = 0 };
    var fds: [slots]linux.pollfd = undefined;
    poll_fds(&s, m, &fds);
    try std.testing.expectEqual(@as(i32, -1), fds[0].fd);
    try std.testing.expectEqual(@as(?Action, null), after_wait(&s, m));
    try std.testing.expect(!news_waiting(&s));
    release(&s);
}
