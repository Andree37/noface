//! What the pretend reader's status bar shows: what it showed before, as its own
//! software says nothing. Conforms to platform/contracts.zig `Status`.
const std = @import("std");
const assert = std.debug.assert;
const quick_model = @import("../model/quick.zig");
const control = @import("control.zig");

/// As long as a reading would wait: as long as any command to it.
pub const answer_us: u64 = control.answer_us;

/// Nothing new: every value as `previous` had it.
pub fn read(previous: quick_model.Quick) quick_model.Quick {
    assert(previous.clock_len <= previous.clock.len);
    return previous;
}

/// A reading begun and ended (contracts.zig `Status`): nothing to wait for here.
pub const Reading = struct { previous: quick_model.Quick };

pub fn begin(r: *Reading, previous: quick_model.Quick) void {
    assert(previous.clock_len <= previous.clock.len);
    r.previous = previous;
}

pub fn ended(r: *Reading) ?quick_model.Quick {
    assert(r.previous.clock_len <= r.previous.clock.len);
    return read(r.previous);
}

/// Nothing new of the offset either: as `previous` had it, whenever it's asked.
pub fn read_offset(previous: quick_model.Quick, unix_s: u64) quick_model.Quick {
    assert(previous.clock_len <= previous.clock.len);
    assert(unix_s > 0);
    return previous;
}

/// No network it names: empty.
pub fn network_name(out: []u8) []const u8 {
    assert(out.len > 0);
    return out[0..0];
}

/// It can't be asked.
pub fn wifi_connected() ?bool {
    return null;
}

test "the pretend reader's status says nothing new" {
    const before: quick_model.Quick = .{ .battery = 50 };
    try std.testing.expectEqual(before.battery, read(before).battery);
    try std.testing.expectEqual(before.utc_offset_s, read_offset(before, 1).utc_offset_s);
    var name: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), network_name(&name).len);
    try std.testing.expectEqual(@as(?bool, null), wifi_connected());
}
