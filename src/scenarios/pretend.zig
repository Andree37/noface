//! The pretend reader's own scenarios: what a family with none of the features a family
//! may have does, each answered by its stand-in (src/platform/absent/).
const std = @import("std");
const harness = @import("harness.zig");
const fake_device = @import("fake_device.zig");
const taps = @import("taps.zig");
const Scenario = harness.Scenario;
const expect = harness.expect;
const play = harness.play;
const same_place = harness.same_place;
const forward = taps.forward;

pub const all = [_]Scenario{
    .{
        .name = "a book opens and keeps its own place where the device keeps none",
        .run = struct {
            fn run() !void {
                const opened = try play(&.{});
                const turned = try play(&.{ forward, forward });
                try expect(!same_place(opened.saved, turned.saved), "the place didn't move");
            }
        }.run,
    },
};

/// The self-test's books of the device's own: it keeps no list of them (no catalog), so
/// only the EPUBs every device has are opened.
pub const selftest = struct {
    pub const kind: []const u8 = "listed";

    pub fn books(alloc: std.mem.Allocator) fake_device.ListError![]const harness.RealBook {
        _ = alloc;
        return &.{};
    }
};
