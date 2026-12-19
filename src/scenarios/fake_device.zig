//! What a family's fake device has for the harness (scenarios/harness.zig): it answers
//! every program noface starts in a scenario, in its family's place (`process.fake`),
//! starts as the scenario's world says (`start`), and tells what it saw (`seen`, its
//! transcript `calls`, whether it's held awake). Checked with `conforms` for the family
//! built, in scenarios/family.zig, so a fake missing one fails the build.
const std = @import("std");
const assert = std.debug.assert;
const world = @import("../testing/world.zig");
const harness = @import("harness.zig");

pub fn FakeDevice(comptime F: type) type {
    comptime assert(@typeInfo(F) == .@"struct");
    comptime assert(@typeInfo(F).@"struct".field_names.len > 0); // It keeps what it saw
    return struct {
        /// A healthy device, nothing asked of it yet.
        pub const init = fn (std.mem.Allocator) error{OutOfMemory}!F;
        /// As the scenario's world says, its device and the web its fetches reach (each
        /// answered at once by `world.Web.ran`), the scenario's folder written `$RUN` in
        /// its transcript, as it differs every run.
        pub const start = fn (
            *F,
            *const world.Device,
            world.Web,
            []const u8,
        ) world.StartError!void;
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

/// Why the device's own books couldn't be listed for the self-test.
pub const ListError = error{ OutOfMemory, OpenFailed, SeekFailed, MmapFailed };

/// What a family's self-test has for `noface selftest` (src/scenarios.zig): the
/// device's own books, beside the EPUBs every device has, each opened on its fake
/// with what the device keeps of it. `kind` names them in the report.
pub fn SelfTest(comptime S: type) type {
    comptime assert(@typeInfo(S) == .@"struct");
    comptime assert(@typeInfo(S).@"struct".decl_names.len >= 2); // Its kind and its books
    return struct {
        pub const kind = []const u8;
        /// Up to `harness.selftest_books_tried_max` of them, the caller's arena owning
        /// the slice and its strings.
        pub const books = fn (std.mem.Allocator) ListError![]const harness.RealBook;
        /// Whether an error opening one says it's a book noface doesn't open (protected,
        /// or a form of its format it doesn't read), passed over rather than failed.
        pub const refused = fn (anyerror) bool;
    };
}

/// A book of the device's own for the scenarios: its bytes, in its family's format, the
/// caller's allocator owning them unless they're the test data's; and how its own
/// software names it, as its catalog would list it.
pub fn DeviceBook(comptime B: type) type {
    comptime assert(@typeInfo(B) == .@"struct");
    comptime assert(B.key.len > 0); // Named by the device, as no book noface finds is
    comptime assert(B.kind.len > 0);
    return struct {
        pub const bytes = fn (std.mem.Allocator) anyerror![]const u8;
        pub const key = []const u8;
        pub const kind = []const u8;
        pub const guid = []const u8;
    };
}
