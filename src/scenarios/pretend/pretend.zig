//! The pretend reader's own scenarios: what a family with none of the features a family
//! may have does, each answered by its stand-in (src/platform/absent/).
const harness = @import("../harness.zig");
const taps = @import("../taps.zig");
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
