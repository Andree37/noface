//! The catalogs on the Sources page: listed below the reading lists, and one removed.
const harness = @import("harness.zig");
const World = harness.World;
const Scenario = harness.Scenario;
const expect = harness.expect;
const play_on = harness.play_on;
const taps = @import("taps.zig");
const settle = taps.settle;
const hold = taps.hold;
const lift = taps.lift;
const card_row = taps.card_row;
const goto_ui = @import("../ui/goto.zig");

pub const all = [_]Scenario{
    .{
        .name = "a catalog held on Sources asks first, then is removed, and stays removed",
        .run = struct {
            fn run() !void {
                const world: World = .{ .library = true };
                // Following nothing, the catalog listed until it's removed is the first row
                const row = goto_ui.place(.{ .row = 0 });
                const held = taps.open_sources ++ .{ hold(row.x, row.y), lift, settle };
                var asking_world = world;
                asking_world.snapshot = .@"catalog-remove";
                const asking = try play_on(asking_world, &held);
                try expect(asking.looks_right, "the question to remove a catalog looks different");
                const listed = try play_on(world, &taps.open_sources);
                const removed = try play_on(world, &(held ++ .{ card_row(2, 0), settle }));
                try expect(removed.screen_hash != listed.screen_hash, "the catalog stayed");
                const cancelled = try play_on(world, &(held ++ .{ card_row(2, 1), settle }));
                try expect(cancelled.screen_hash == listed.screen_hash, "Cancel removed it");
                // Sources opened again: still gone
                const back = .{ taps.list_back_to_library, settle };
                const again = held ++ .{ card_row(2, 0), settle } ++ back ++ taps.open_sources;
                const reopened = try play_on(world, &again);
                try expect(reopened.screen_hash == removed.screen_hash, "the catalog came back");
            }
        }.run,
    },
};
