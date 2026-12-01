//! What a family's fake device has for the harness (scenarios/harness.zig): it answers
//! every program noface starts in a scenario, in its family's place (`process.fake`),
//! starts as the scenario's world says (`start`), and tells what it saw (`seen`, its
//! transcript `calls`, whether it's held awake). Checked with `conforms` for the family
//! built, in scenarios/family.zig, so a fake missing one fails the build.
const std = @import("std");
const assert = std.debug.assert;
const world = @import("../testing/world.zig");

pub fn FakeDevice(comptime F: type) type {
    comptime assert(@typeInfo(F) == .@"struct");
    comptime assert(@typeInfo(F).@"struct".field_names.len > 0); // It keeps what it saw
    return struct {
        /// A healthy device, nothing asked of it yet.
        pub const init = fn (std.mem.Allocator) error{OutOfMemory}!F;
        /// As the scenario's world says, the scenario's folder written `$RUN` in its
        /// transcript, as it differs every run.
        pub const start = fn (*F, *const world.Device, []const u8) error{OutOfMemory}!void;
        /// Answers every program noface starts, until `release`.
        pub const install = fn (*F) void;
        pub const release = fn (*F) void;
        /// Every command asked of it, a line each: null once more was asked than
        /// `calls_bytes_max` holds, never a transcript cut short.
        pub const calls = fn (*const F) ?[]const u8;
        pub const calls_bytes_max = u32;
        pub const held_awake = fn (*const F) bool;
        pub const seen = fn (*const F) world.Seen;
    };
}
