//! What noface asks of the Kindle itself: Wi-Fi while reading, airplane mode, Bluetooth, the
//! quick panel's controls, and the clock the library's status strip reads, which only the
//! Kindle's fake moves on.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("../../sys/file.zig");
const state = @import("../../sys/state.zig");
const catalog = @import("../../model/catalog.zig");
const input_mod = @import("../../input/action.zig");
const menu_ui = @import("../../ui/menu.zig");
const card_ui = @import("../../ui/card.zig");
const panel = @import("../../screens/panel.zig");
const wifi_pause = @import("../../model/wifi_pause.zig");
const Feature = @import("../../model/offers.zig").Feature;
const harness = @import("../harness.zig");
const library_ui = @import("../../ui/library.zig");
const Scenario = harness.Scenario;
const expect = harness.expect;
const FakeKindle = @import("../../testing/kindle/fake.zig").FakeKindle;
const levels_set = FakeKindle.light_levels_set;
const play = harness.play;
const play_on = harness.play_on;
const World = harness.World;
const same_place = harness.same_place;
const taps = @import("../taps.zig");
const Step = taps.Step;
const forward = taps.forward;
const lift = taps.lift;
const pull_down = taps.pull_down;
const tap_on = taps.tap_on;
const settle = taps.settle;
const past_wifi_pause = taps.past_wifi_pause;
const past_sync_downloads = taps.past_sync_downloads;
const quick_look = taps.quick_look;
const lock_it = taps.lock_it;
const lock_shown = taps.lock_shown;
const wake = taps.wake;

/// A tap on the control `h` of the panel showing `set`, one the scenario's family offers
/// (its `needs`).
fn on_panel(comptime set: menu_ui.Set, h: menu_ui.Hit) Step {
    return tap_on(menu_ui.place(set, h).?);
}

/// What a scenario needs of the family: `features`, each offered.
pub fn needs(comptime features: []const Feature) std.EnumSet(Feature) {
    return .initMany(features);
}

/// The radio off, as in airplane mode.
const radio_off: World.Device = .{ .radio = .{ .off = true } };
/// The radio unanswered for a while once switched, as it can be going down.
const radio_slow: World.Device = .{ .radio = .{ .slow = true } };
/// No network in reach: a sync asked for on waking waits for Wi-Fi till it's given up on.
const unconnected: World.Device = .{ .radio = .{ .connects = .never } };
/// Locked and woken: a sync is wanted, once Wi-Fi is connected.
pub const locked_and_woken = [_]Step{ lock_it, lock_shown, wake, settle };
/// The sync's looks at Wi-Fi, a few of them, with Wi-Fi given its time to connect still.
const sync_looked_at = taps.wait(wifi_pause.connect_us_max / 2 / std.time.us_per_ms);
/// Past when a sync waiting for Wi-Fi is given up on.
const sync_given_up = taps.wait(wifi_pause.connect_us_max / std.time.us_per_ms);
/// On Wi-Fi in the library, its log saying `said` after a sync.
fn library_with(said: []const Said) World {
    return .{ .library = true, .device = .{ .sync_health = .{ .said = said } } };
}
/// Woken in the library, where a sync is asked for, then left past the end of the time
/// its downloads are watched.
const woken_and_watched = locked_and_woken ++ [_]Step{past_sync_downloads};
const watched_us = taps.past_sync_downloads_ms * std.time.us_per_ms;
const bluetooth_on: World.Device = .{ .bluetooth = .{ .on = true } };
/// The job a sync needs stopped, as after the device restarted it.
const sync_stopped: World.Device = .{ .cloud_sync = .{ .stopped = true } };
/// The same, with what that job runs on stopped too.
const sync_base_stopped: World.Device = .{
    .cloud_sync = .{ .stopped = true, .base_stopped = true },
};
/// The same, and the device refuses to start the job.
const sync_start_refused: World.Device = .{
    .cloud_sync = .{ .stopped = true, .start_refused = true },
};

pub const Said = @FieldType(World.Device, "sync_health").Said;
const SyncServices = @FieldType(World.Device, "sync_services");

/// Pages turned a second apart, over half a minute: a sync's failure 20 s in, and the
/// restart after it, are both among them.
const turns_through_restart = 30;
const a_turn_apart = taps.wait(std.time.ms_per_s);

/// `text` said by `program` `at_s` seconds after a sync is asked for, as a line of the
/// Kindle's log: the sync asked at noon, that day.
pub fn line(
    comptime at_s: u32,
    comptime program: []const u8,
    comptime text: []const u8,
) []const u8 {
    const noon = 12;
    comptime assert(at_s < noon * std.time.s_per_hour);
    const clock = .{
        noon + at_s / std.time.s_per_hour,
        at_s / std.time.s_per_min % 60,
        at_s % std.time.s_per_min,
    };
    return std.fmt.comptimePrint("260101:{d:0>2}{d:0>2}{d:0>2}.000 ", clock) ++ program ++ ": " ++
        text ++ "\n";
}

/// `lines`, said `at_s` seconds after a sync is asked for.
pub fn said_at(comptime at_s: u32, comptime lines: []const u8) Said {
    return .{ .after_sync_us = @as(u64, at_s) * std.time.us_per_s, .lines = lines };
}

pub const tmd = "tmd[812]";
const archive = "archive[640]";

/// A made-up book asked for, its two transfers named.
const book_asked_for = said_at(10, asked_for(10, "TESTKEY0001.tmp_manifest", "41") ++
    asked_for(10, "CR!TESTGUID0001.temp_content", "42"));

/// The file `name` asked for, its transfer `number`.
pub fn asked_for(
    comptime at_s: u32,
    comptime name: []const u8,
    comptime number: []const u8,
) []const u8 {
    return line(at_s, tmd, "I TMD download request:received:client uid = 9000:" ++
        "download file path = /mnt/us/documents/Downloads/Items01/" ++ name) ++
        line(at_s, tmd, "I request_download:received:id=" ++ number ++ ",pri=605,net=wan");
}

/// A try at transfer `number`, on Wi-Fi, ended as `how`, with `rest` of its fields.
pub fn try_ended(
    comptime at_s: u32,
    comptime how: []const u8,
    comptime number: []const u8,
    comptime rest: []const u8,
) []const u8 {
    return line(at_s, tmd, "I end_transfer:" ++ how ++ ":id=" ++ number ++ ",on=wifi," ++ rest);
}

/// Timed out, to be tried again after `wait`, which grows as a transfer keeps failing.
pub fn network_failed(
    comptime at_s: u32,
    comptime number: []const u8,
    comptime wait: []const u8,
) []const u8 {
    return try_ended(at_s, "DEFERRED", number, "curl=28,err=0,srv=0,defby=NETWORK_ERROR," ++
        "retry=@120540.50,intvl=" ++ wait);
}

pub fn list_timed_out(comptime at_s: u32) []const u8 {
    return line(at_s, archive, "E archive_sync_metadata:DownloadArchiveItemsFailed:" ++
        "reason=timeout,error=110:");
}

pub fn list_taken_in(comptime at_s: u32) []const u8 {
    return line(at_s, archive, "I archive:ProcessArchivedItems:status=success:" ++
        "Processed archive items");
}

/// A sync's list timed out, another transfer done on Wi-Fi just before.
pub fn list_failed_at(comptime at_s: u32) Said {
    return said_at(at_s, comptime try_ended(at_s, "COMPLETED", "43", "srv=304") ++
        list_timed_out(at_s));
}

/// Both of the book's transfers down.
const both_down = said_at(170, try_ended(170, "COMPLETED", "41", "curl=0,srv=200") ++
    try_ended(170, "COMPLETED", "42", "curl=0,srv=200"));

/// What the services say when nothing they ask for is reached: both of the book's
/// transfers and the list of books timing out, then one of them again later.
const timing_out: []const Said = &.{
    book_asked_for,
    said_at(20, network_failed(20, "41", "2m") ++ network_failed(20, "42", "2m") ++
        list_timed_out(20)),
    said_at(150, network_failed(150, "42", "5m")),
};

/// What they say when all is well: both transfers behind others for a moment, then
/// failed by a moment without Wi-Fi, then down.
const healthy: []const Said = &.{
    book_asked_for,
    said_at(20, try_ended(20, "DEFERRED", "41", behind_others) ++
        try_ended(20, "DEFERRED", "42", behind_others) ++ list_taken_in(20)),
    said_at(40, network_failed(40, "41", "0m10s") ++ network_failed(40, "42", "0m10s")),
    both_down,
};
const behind_others = "curl=0,srv=0,defby=HIGHER_PRIORITY_REQUEST,retry=@031407.214,intvl=0m";

/// A sync's list timed out, as every transfer does, tried again after a short wait: the
/// sync failed, its downloads not yet known to be stuck.
pub fn all_failed_at(comptime at_s: u32) Said {
    return said_at(at_s, comptime network_failed(at_s, "43", "0m10s") ++ list_timed_out(at_s));
}

/// The log there from the start, as a Kindle's is.
const log_there = said_at(0, line(0, "powerd[401]", "I def:state::active"));

/// A sync failed 20 s after it's asked.
const failed_soon: []const Said = &.{
    log_there,
    all_failed_at(20),
};

/// Wakes an hour apart.
const wakes = 6;
const woken_an_hour = locked_and_woken ++ [_]Step{
    taps.wait(std.time.ms_per_hour - taps.settle_ms - taps.lock_shown_ms),
};

/// What the services say through `wakes`: soon after each, one transfer done, then another
/// timed out as it has long been, left for half an hour.
const one_bad: [1 + 2 * wakes]Said = said: {
    var said: [1 + 2 * wakes]Said = undefined;
    said[0] = log_there;
    for (0..wakes) |i| {
        const at_s = i * std.time.s_per_hour;
        const good_s = at_s + 20;
        const bad_s = good_s + 130; // Not in the time a moment without Wi-Fi is told by
        said[1 + 2 * i] =
            said_at(good_s, try_ended(good_s, "COMPLETED", "44", "curl=0,srv=200"));
        said[2 + 2 * i] = said_at(bad_s, network_failed(bad_s, "43", "30m"));
    }
    break :said said;
};

/// The moments the device is locked at, from before a sync's failure is heard till after
/// the restart is over.
const first_lock_ms = 21 * std.time.ms_per_s;
const lock_moment_ms = 200;
const lock_moments = 20;

/// The moments Download is tapped at, its card open, from before the restart till after.
const first_download_ms = 20 * std.time.ms_per_s;
const download_moment_ms = 100;
const download_moments = 15;

/// A book in the cloud, first in the library's grid; and tapped, its card asking whether
/// to download it.
const cloud_book: []const catalog.Entry = &.{.{
    .path = "",
    .title = "Away Book",
    .author = "Some Author",
    .percent = 0,
    .last = 0,
    .availability = .cloud,
    .key = "KEYAWAY",
    .kind = "PDOC",
    .guid = "g",
}};
const cloud_book_asked = [_]Step{ taps.tap_in(library_ui.book_rect(0, 0)), settle };

/// A run of `steps` in `world`: how often it asked for the services' restart, and how
/// many syncs it asked for, and whether all of them ran at the end.
const Repaired = struct { restarts: u32, syncs: u32, all_run: bool };

fn repaired(world: World, steps: []const Step) !Repaired {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var kept = world;
    kept.sets_into = arena.allocator();
    const r = try play_on(kept, steps);
    var syncs: u32 = 0;
    for (try FakeKindle.wifi_steps_in(arena.allocator(), r.seen.sets)) |step| {
        if (step == .sync) syncs += 1;
    }
    const seen = r.seen.sync_services;
    return .{ .restarts = seen.restarts, .syncs = syncs, .all_run = seen.all_run };
}

pub const all = [_]Scenario{
    .{
        .name = "a sync that fails, or downloads stuck, restart the Kindle's sync services " ++
            "once they've run a day, and ask one sync, however often it fails after",
        .run = struct {
            fn run() !void {
                const next_s = watched_us / std.time.us_per_s + 30;
                const cases = [_][]const Said{
                    &.{ all_failed_at(20), all_failed_at(60), all_failed_at(next_s) },
                    &.{
                        said_at(20, network_failed(20, "43", "5m")),
                        said_at(60, network_failed(60, "43", "5m")),
                        said_at(next_s, network_failed(next_s, "43", "5m")),
                    },
                };
                for (cases) |said| {
                    const r = try repaired(
                        library_with(said),
                        &(woken_and_watched ++ woken_and_watched),
                    );
                    try expect(r.restarts == 1, "not restarted once");
                    try expect(r.syncs == 3, "not a sync a wake, and one after the restart");
                    var young = library_with(said);
                    young.device.sync_services.running_s = std.time.s_per_day / 2;
                    const left = try repaired(young, &woken_and_watched);
                    try expect(left.restarts == 0, "restarted though started half a day ago");
                }
                // Its list behind transfers being carried: the services work
                const behind = library_with(&.{list_failed_at(60)});
                const waited = try repaired(behind, &woken_and_watched);
                try expect(waited.restarts == 0, "restarted though transfers were carried");
                try expect(waited.syncs == 1, "asked again though transfers were carried");
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_services }),
    },
    .{
        .name = "the Kindle's sync services aren't restarted in the reader's airplane mode, " ++
            "without Wi-Fi, or in a device test",
        .run = struct {
            fn run() !void {
                const world = library_with(failed_soon);
                const flying = locked_and_woken ++ [_]Step{
                    pull_down,           settle, on_panel(panel.over_library, .airplane),
                    past_sync_downloads,
                };
                const airplane = try repaired(world, &flying);
                try expect(airplane.syncs == 1, "no sync was asked on waking");
                try expect(airplane.restarts == 0, "restarted in airplane mode");
                // Its sync asked on waking, then Wi-Fi off and on again, never to reconnect
                var nowhere = world;
                nowhere.device.radio = .{
                    .connects = .after_a_while,
                    .lag_us = std.time.us_per_hour,
                };
                const wifi = on_panel(panel.over_library, .wifi);
                const lost = locked_and_woken ++ [_]Step{
                    pull_down, settle, wifi, settle, wifi, past_sync_downloads,
                };
                const alone = try repaired(nowhere, &lost);
                try expect(alone.syncs == 1, "no sync was asked on waking");
                try expect(alone.restarts == 0, "restarted without Wi-Fi");
                var testing = world;
                testing.device_tests = true;
                const tested = try repaired(testing, &woken_and_watched);
                try expect(tested.restarts == 0, "restarted in a device test");
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_services }),
    },
    .{
        .name = "however a restart of the Kindle's sync services goes, refused, never ending " ++
            "or leaving them stopped or not answering, all run after it, and a sync is asked",
        .run = struct {
            fn run() !void {
                for (std.enums.values(SyncServices.Restart)) |how| {
                    var world = library_with(failed_soon);
                    world.device.sync_services.restart = how;
                    const r = try repaired(world, &woken_and_watched);
                    try expect(r.restarts == 1, "not restarted once");
                    try expect(r.syncs == 2, "no sync was asked after the restart");
                    try expect(r.all_run, "a service was left stopped");
                }
                var asker = library_with(failed_soon);
                asker.device.sync_services.asker_stopped = true;
                const found = try repaired(asker, &woken_and_watched);
                try expect(found.all_run, "todo, found stopped, was left so");
                try expect(found.syncs == 2, "no sync was asked after, todo found stopped");
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_services }),
    },
    .{
        .name = "one transfer that never gets through among others that do restarts the " ++
            "Kindle's sync services once in a day of wakes, an hour apart",
        .run = struct {
            fn run() !void {
                var steps: [wakes][woken_an_hour.len]Step = @splat(woken_an_hour);
                const all_steps: []const Step = @ptrCast(&steps);
                const r = try repaired(library_with(&one_bad), all_steps);
                try expect(r.restarts == 1, "not restarted once");
                try expect(r.syncs == wakes + 1, "not a sync a wake, and one after the restart");
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_services }),
    },
    .{
        .name = "a failure hours old in the Kindle's log, read by noface just started, " ++
            "restarts nothing under the sync just asked",
        .run = struct {
            fn run() !void {
                const hours_ago = "260101:070000.000 " ++ tmd ++ ": I end_transfer:DEFERRED:" ++
                    "id=43,on=wifi,curl=28,err=0,srv=0,defby=NETWORK_ERROR," ++
                    "retry=@073000.00,intvl=30m\n";
                const world = library_with(&.{comptime said_at(0, hours_ago)});
                const r = try repaired(world, &woken_and_watched);
                try expect(r.restarts == 0, "restarted for an old failure");
                try expect(r.syncs == 1, "not the wake's sync alone");
                // Failing still since the sync asked: that calls for it
                const since = library_with(&.{ comptime said_at(0, hours_ago), all_failed_at(20) });
                const now = try repaired(since, &woken_and_watched);
                try expect(now.restarts == 1, "not restarted for a failure since");
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_services }),
    },
    .{
        .name = "locked at any moment of a restart of the Kindle's sync services, noface goes " ++
            "on with it as it wakes, and asks one sync after",
        .run = struct {
            fn run() !void {
                var cut_short: u32 = 0;
                for (0..lock_moments) |moment| {
                    const at_ms = first_lock_ms + moment * lock_moment_ms;
                    const steps = locked_and_woken ++ [_]Step{taps.wait(at_ms)} ++
                        [_]Step{ lock_it, lock_shown, wake, settle, sync_looked_at };
                    var world = library_with(failed_soon);
                    world.device.sync_services.restart = .unanswered; // As long as it can take
                    const r = try repaired(world, &steps);
                    try expect(r.all_run, "a service was left stopped");
                    if (r.restarts == 0) continue; // Locked before the failure was heard
                    try expect(r.restarts == 1, "restarted again on the wake");
                    // Its sync asked before the lock too, or once, after the wake
                    try expect(r.syncs == 2 or r.syncs == 3, "not one sync after");
                    if (r.syncs == 2) cut_short += 1;
                }
                try expect(cut_short > 0, "never locked during the restart");
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_services }),
    },
    .{
        .name = "Download tapped at any moment of a restart of the Kindle's sync services asks " ++
            "the store for the book once, never while they're down, locked meanwhile, left " ++
            "for a book or not",
        .run = struct {
            fn run() !void {
                var world = library_with(failed_soon);
                world.device.catalog.books = cloud_book;
                const book_opened = [_]Step{
                    settle,
                    taps.tap_in(library_ui.book_rect(1, 0)),
                    settle,
                    sync_looked_at,
                };
                const ways = [_][]const Step{
                    &.{ settle, sync_looked_at },
                    &.{ lock_it, lock_shown, wake, settle, sync_looked_at },
                    &book_opened,
                };
                for (0..download_moments) |moment| {
                    const at_ms = first_download_ms + moment * download_moment_ms;
                    const tapped = locked_and_woken ++ cloud_book_asked ++
                        [_]Step{ taps.wait(at_ms), taps.card_row(card_ui.download_rows.len, 0) };
                    const way = ways[moment % ways.len];
                    var steps: [tapped.len + 5]Step = undefined;
                    @memcpy(steps[0..tapped.len], &tapped);
                    @memcpy(steps[tapped.len..][0..way.len], way);
                    const r = try play_on(world, steps[0 .. tapped.len + way.len]);
                    try expect(r.seen.sync_services.restarts <= 1, "restarted twice");
                    try expect(r.seen.store.downloads_asked == 1, "not asked for once");
                    const lost = r.seen.sync_services.download_meanwhile;
                    try expect(!lost, "asked of services being restarted");
                    // Noface leaving then can't hold it: asked for all the same
                    const left = try play_on(world, &tapped);
                    try expect(left.seen.store.downloads_asked == 1, "dropped as noface left");
                }
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_services, .store }),
    },
    .{
        .name = "pages turn as ever while the Kindle's sync services are restarted, Wi-Fi " ++
            "staying on till the sync after it has had its time",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                var steps: std.ArrayList(Step) = .empty;
                try steps.appendSlice(arena.allocator(), &locked_and_woken);
                // Page after page, from before the sync fails till after the restart
                for (0..turns_through_restart) |_| {
                    try steps.appendSlice(arena.allocator(), &.{ forward, a_turn_apart });
                }
                try steps.append(arena.allocator(), past_wifi_pause);
                const well = try play_on(.{}, steps.items);
                var world = library_with(failed_soon);
                world.library = false;
                world.device.sync_services.restart = .unanswered; // As long as it can take
                world.sets_into = arena.allocator();
                const r = try play_on(world, steps.items);
                try expect(r.seen.sync_services.restarts == 1, "not restarted once");
                try expect(same_place(r.saved, well.saved), "the pages turned are others");
                try expect(r.screen_hash == well.screen_hash, "the page looks different");
                const asked = try FakeKindle.wifi_steps_in(arena.allocator(), r.seen.sets);
                // Off as it locked and back on waking, and not off again
                const kept: []const FakeKindle.WifiStep =
                    &.{ .radio_off, .radio_on, .sync, .sync };
                try expect(std.mem.eql(FakeKindle.WifiStep, asked, kept), "Wi-Fi went off");
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_services }),
    },
    .{
        .name = "after a sync asked on waking, a sync failing and downloads stuck are each " ++
            "said in the log once, and the sync again once the downloads come down",
        .run = struct {
            fn run() !void {
                const stuck = try play_on(library_with(timing_out), &woken_and_watched);
                // The list fails before the second transfer times out
                try expect(stuck.health_said.get(.sync_failing) == 1, "the sync wasn't said");
                try expect(stuck.health_said.get(.downloads_stuck) == 1, "stuck not said once");
                try expect(stuck.health_said.get(.none) == 0, "said well while stuck");
                const down = timing_out ++ [_]Said{both_down};
                const over = try play_on(library_with(down), &woken_and_watched);
                try expect(over.health_said.get(.downloads_stuck) == 1, "stuck not said once");
                // Downloads well, the sync that failed is what's left to say
                try expect(over.health_said.get(.sync_failing) == 2, "the failed sync was lost");
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_health }),
    },
    .{
        .name = "after a sync asked on waking, transfers waiting behind others, then " ++
            "failed by one moment without Wi-Fi, then down, say nothing in the log; " ++
            "nor does a device test, which leaves the Kindle's alone",
        .run = struct {
            fn run() !void {
                const well = try play_on(library_with(healthy), &woken_and_watched);
                var testing = library_with(timing_out);
                testing.device_tests = true;
                const tested = try play_on(testing, &woken_and_watched);
                for (std.enums.values(harness.HealthSaid.Key)) |problem| {
                    try expect(well.health_said.get(problem) == 0, "a healthy queue was logged");
                    try expect(tested.health_said.get(problem) == 0, "a device test looked");
                }
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_health }),
    },
    .{
        .name = "the quick panel left open while downloads are watched, over the library or " ++
            "a book, stays as it is, and what's wrong is still said in the log",
        .run = struct {
            fn run() !void {
                const opened = locked_and_woken ++ [_]Step{ pull_down, settle };
                for ([_]bool{ true, false }) |library| {
                    var world = library_with(timing_out);
                    world.library = library;
                    const at_first = try play_on(world, &opened);
                    const left = try play_on(world, &(opened ++ [_]Step{past_sync_downloads}));
                    try expect(left.health_said.get(.downloads_stuck) == 1, "never looked at");
                    try expect(left.updates == at_first.updates, "drawn again with nothing new");
                    try expect(left.screen_hash == at_first.screen_hash, "the panel changed");
                }
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_health }),
    },
    .{
        .name = "a slider held while downloads are looked at sets the light where it's lifted",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const row = menu_ui.brightness_row;
                const end = menu_ui.level_place(panel.over_library, row, row.max);
                var world = library_with(timing_out);
                world.sets_into = arena.allocator();
                const r = try play_on(world, &(locked_and_woken ++ [_]Step{
                    pull_down,
                    settle,
                    tap_on(menu_ui.level_place(panel.over_library, row, 0)),
                    sync_looked_at,
                    .{ .act = .{ .drag = .{ .x = end.x, .y = end.y } } },
                    past_sync_downloads,
                    lift,
                }));
                const levels = try levels_set(arena.allocator(), r.seen.sets, "flIntensity");
                try expect(levels.len > 0, "the slider set no level");
                try expect(levels[levels.len - 1] == row.max, "not where it was lifted");
                try expect(r.health_said.get(.downloads_stuck) == 1, "never looked at, held");
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_health }),
    },
    .{
        .name = "a sync that failed once its watch was over is said in the log on the next " ++
            "wake if the sync asked then says nothing; and one that works, its log moved " ++
            "aside meanwhile, clears one that failed",
        .run = struct {
            fn run() !void {
                const late_s = 200; // Past the first sync's watch, before the next wake
                comptime assert(late_s * std.time.us_per_s > wifi_pause.download_watch_us);
                comptime assert(late_s * std.time.us_per_s < watched_us);
                const next_s = watched_us / std.time.us_per_s + 60;
                const twice = woken_and_watched ++ woken_and_watched;
                var worked = said_at(next_s, list_taken_in(next_s));
                worked.log_afresh = true;
                const cases = [_]struct { said: []const Said, failing: u32, none: u32 }{
                    .{ .said = &.{list_failed_at(late_s)}, .failing = 1, .none = 0 },
                    // Never news once the next one works
                    .{ .said = &.{ list_failed_at(late_s), worked }, .failing = 0, .none = 0 },
                    .{ .said = &.{ list_failed_at(60), worked }, .failing = 1, .none = 1 },
                };
                for (cases, 0..) |case, i| {
                    var world = library_with(case.said);
                    // The first with a Kindle that takes a while to answer as it's asked
                    if (i == 0) world.device.cloud_sync.answers_us = std.time.us_per_s;
                    const r = try play_on(world, &twice);
                    const failing = r.health_said.get(.sync_failing);
                    try expect(failing == case.failing, "the failure said, or not, wrongly");
                    const none = r.health_said.get(.none);
                    try expect(none == case.none, "the sync that worked said, or not, wrongly");
                }
            }
        }.run,
        .needs = needs(&.{ .radio, .sync_health }),
    },
    .{
        .name = "Sync starts the Kindle's archive service first when it has stopped, " ++
            "and leaves it alone when it runs",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const sync = [_]Step{ pull_down, settle, on_panel(panel.over_book, .sync) };
                const alloc = arena.allocator();
                const stopped: World = .{ .device = sync_stopped, .sets_into = alloc };
                const restarted = try play_on(stopped, &sync);
                try expect(restarted.seen.cloud_sync.restarted, "archive wasn't started again");
                try expect(restarted.seen.sets.len > 0, "no sync was asked for");
                const running = try play_on(.{}, &sync);
                try expect(!running.seen.cloud_sync.restarted, "archive was started though it ran");
            }
        }.run,
        .needs = needs(&.{.cloud_sync}),
    },
    .{
        .name = "Sync leaves the Kindle's archive service stopped while dpmd is, and still asks " ++
            "the sync",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const sync = [_]Step{ pull_down, settle, on_panel(panel.over_book, .sync) };
                const alloc = arena.allocator();
                const world: World = .{ .device = sync_base_stopped, .sets_into = alloc };
                const r = try play_on(world, &sync);
                try expect(!r.seen.cloud_sync.restarted, "archive was started without dpmd");
                try expect(FakeKindle.sync_asked_in(r.seen.sets), "no sync was asked for");
            }
        }.run,
        .needs = needs(&.{.cloud_sync}),
    },
    .{
        .name = "Sync is still asked when the Kindle refuses to start its archive service",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const sync = [_]Step{ pull_down, settle, on_panel(panel.over_book, .sync) };
                const alloc = arena.allocator();
                const world: World = .{ .device = sync_start_refused, .sets_into = alloc };
                const r = try play_on(world, &sync);
                try expect(!r.seen.cloud_sync.restarted, "a refused start started archive");
                try expect(FakeKindle.sync_asked_in(r.seen.sets), "no sync was asked for");
            }
        }.run,
        .needs = needs(&.{.cloud_sync}),
    },
    .{
        .name = "Sync tapped on a panel open a while is given all its looks' time from the " ++
            "tap, its tile showing the sync till then",
        .run = struct {
            const look_ms = panel.sync_check_us / std.time.us_per_ms;
            const looks_ms = panel.sync_checks_max * look_ms;

            fn run() !void {
                // Open for longer than a look's time, with nothing to tick for, then tapped.
                // The fake Kindle never says its sync began, so the last look gives it up
                comptime std.debug.assert(taps.settle_ms > look_ms);
                const tapped = [_]Step{
                    pull_down, settle, on_panel(panel.over_book, .sync),
                };
                const before = try play(&(tapped ++ [_]Step{taps.wait(looks_ms - look_ms / 2)}));
                const after = try play(&(tapped ++ [_]Step{taps.wait(looks_ms)}));
                try expect(after.updates == before.updates + 1, "a look came before its time");
                try expect(after.screen_hash != before.screen_hash, "the tile didn't turn back");
            }
        }.run,
        .needs = needs(&.{.cloud_sync}),
    },
    .{
        .name = "leaving noface from the quick panel mid-book keeps the place",
        .run = struct {
            fn run() !void {
                const panel_home = taps.panel_home.?; // Offered: the scenario needs it
                const plain = try play(&.{ forward, forward });
                const left = try play(&.{ forward, forward, pull_down, panel_home });
                try expect(same_place(plain.saved, left.saved), "the place was lost");
            }
        }.run,
        .needs = needs(&.{.home}),
    },
    .{
        .name = "a couple of minutes into a book Wi-Fi goes off, and comes back on leaving",
        .run = struct {
            fn run() !void {
                const r = try play(&.{ past_wifi_pause, forward });
                try expect(r.seen.radio.asked_off, "airplane mode wasn't turned on");
                try expect(!r.seen.radio.off_at_end, "Wi-Fi wasn't put back");
                try expect(!r.wifi_note_left, "the note was left behind");
            }
        }.run,
        .needs = needs(&.{.radio}),
    },
    .{
        .name = "Wi-Fi comes back even when the Kindle was slow to say it went off",
        .run = struct {
            fn run() !void {
                const r = try play_on(.{ .device = radio_slow }, &.{ past_wifi_pause, forward });
                try expect(r.seen.radio.asked_off, "airplane mode wasn't turned on");
                try expect(!r.seen.radio.off_at_end, "Wi-Fi was left off");
                // The note may stay, as Wi-Fi coming back went unconfirmed too: the
                // launcher or the next start checks again, so it's kept until Wi-Fi is seen on
            }
        }.run,
        .needs = needs(&.{.radio}),
    },
    .{
        .name = "waking in a book, Wi-Fi noface turned off comes back, a sync is asked once " ++
            "it's connected, and Wi-Fi goes off again once the sync's downloads have had " ++
            "their time",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                // Wi-Fi connected once the radio is back on, as the fake Kindle says
                const world: World = .{ .sets_into = alloc };
                const woken = [_]Step{ past_wifi_pause, lock_it, lock_shown, wake, settle };
                const r = try play_on(world, &woken);
                const steps = try FakeKindle.wifi_steps_in(alloc, r.seen.sets);
                const back: []const FakeKindle.WifiStep = &.{ .radio_off, .radio_on, .sync };
                try expect(std.mem.eql(FakeKindle.WifiStep, steps, back), "not off, on, sync");
                // Past when the book would pause it again: on still, for the downloads
                const reading = try play_on(world, &(woken ++ [_]Step{ past_wifi_pause, forward }));
                const kept = try FakeKindle.wifi_steps_in(alloc, reading.seen.sets);
                try expect(std.mem.eql(FakeKindle.WifiStep, kept, back), "a download was cut");
                // Their time over: off again, and back on as the book closes at the end
                const downloaded = woken ++ [_]Step{ past_sync_downloads, forward };
                const later = try play_on(world, &downloaded);
                const again = try FakeKindle.wifi_steps_in(alloc, later.seen.sets);
                const paused_again = back ++ [_]FakeKindle.WifiStep{ .radio_off, .radio_on };
                try expect(std.mem.eql(FakeKindle.WifiStep, again, paused_again), "not off again");
                try expect(!later.wifi_note_left, "the note was left behind");
            }
        }.run,
        .needs = needs(&.{ .radio, .cloud_sync }),
    },
    .{
        .name = "locked again soon after waking in a book, Wi-Fi goes off under the lock",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                const r = try play_on(.{ .sets_into = alloc }, &.{
                    past_wifi_pause, lock_it, lock_shown, wake, settle, lock_it, lock_shown,
                });
                const steps = try FakeKindle.wifi_steps_in(alloc, r.seen.sets);
                // Off, back on and synced on waking, off again under the second lock, and
                // back on as the book closes at the end
                const expected: []const FakeKindle.WifiStep =
                    &.{ .radio_off, .radio_on, .sync, .radio_off, .radio_on };
                try expect(std.mem.eql(FakeKindle.WifiStep, steps, expected), "on under the lock");
                try expect(!r.wifi_note_left, "the note was left behind");
            }
        }.run,
        .needs = needs(&.{ .radio, .cloud_sync }),
    },
    .{
        .name = "waking in a book where Wi-Fi never connects asks no sync, and Wi-Fi goes " ++
            "off again at its time",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                const nowhere: World = .{
                    .device = .{ .radio = .{ .connects = .never } },
                    .sets_into = alloc,
                };
                const r = try play_on(nowhere, &.{
                    past_wifi_pause, lock_it, lock_shown, wake, past_wifi_pause, forward,
                });
                const steps = try FakeKindle.wifi_steps_in(alloc, r.seen.sets);
                // Given up on: no sync, nor its downloads' time, so off again at the pause's
                const expected: []const FakeKindle.WifiStep =
                    &.{ .radio_off, .radio_on, .radio_off, .radio_on };
                try expect(std.mem.eql(FakeKindle.WifiStep, steps, expected), "not given up");
            }
        }.run,
        .needs = needs(&.{ .radio, .cloud_sync }),
    },
    .{
        .name = "a device test's wake asks no sync of Amazon, and puts back only the Wi-Fi " ++
            "noface turned off",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                const testing: World = .{ .device_tests = true, .sets_into = alloc };
                const r = try play_on(testing, &.{
                    past_wifi_pause, lock_it, lock_shown, wake, settle,
                });
                const steps = try FakeKindle.wifi_steps_in(alloc, r.seen.sets);
                const expected: []const FakeKindle.WifiStep = &.{ .radio_off, .radio_on };
                try expect(std.mem.eql(FakeKindle.WifiStep, steps, expected), "a sync was asked");
            }
        }.run,
        .needs = needs(&.{ .radio, .cloud_sync }),
    },
    .{
        .name = "waking in the library asks a sync, Wi-Fi on already; airplane mode the " ++
            "reader turned on is left on, and no sync asked",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                const woken = [_]Step{ lock_it, lock_shown, wake, settle };
                const library: World = .{ .library = true, .sets_into = alloc };
                const r = try play_on(library, &woken);
                const steps = try FakeKindle.wifi_steps_in(alloc, r.seen.sets);
                const synced: []const FakeKindle.WifiStep = &.{.sync};
                try expect(std.mem.eql(FakeKindle.WifiStep, steps, synced), "no sync alone");
                var theirs = library;
                theirs.device.radio.off = true;
                const left = try play_on(theirs, &woken);
                const none = try FakeKindle.wifi_steps_in(alloc, left.seen.sets);
                try expect(none.len == 0, "the reader's airplane mode was touched, or synced");
                try expect(left.seen.radio.off_at_end, "the reader's airplane mode was turned off");
            }
        }.run,
        .needs = needs(&.{ .radio, .cloud_sync }),
    },
    .{
        .name = "the quick panel left open after a wake, over the library or a book, stays as " ++
            "it is while the sync waits for Wi-Fi and is given up on",
        .run = struct {
            fn run() !void {
                const opened = locked_and_woken ++ [_]Step{ pull_down, settle };
                for ([_]bool{ true, false }) |library| {
                    const world: World = .{ .library = library, .device = unconnected };
                    const at_first = try play_on(world, &opened);
                    const left = try play_on(world, &(opened ++ [_]Step{sync_given_up}));
                    try expect(left.updates == at_first.updates, "drawn again with nothing new");
                    try expect(left.screen_hash == at_first.screen_hash, "the panel changed");
                }
            }
        }.run,
        .needs = needs(&.{ .radio, .cloud_sync }),
    },
    .{
        .name = "a slider touched, held and lifted after a wake, while the sync waits for " ++
            "Wi-Fi, sets the light as ever",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const row = menu_ui.brightness_row;
                const start = tap_on(menu_ui.level_place(panel.over_library, row, 0));
                const end = menu_ui.level_place(panel.over_library, row, row.max);
                const along: Step = .{ .act = .{ .drag = .{ .x = end.x, .y = end.y } } };
                const opened = locked_and_woken ++ [_]Step{ pull_down, settle };
                const world: World = .{
                    .library = true,
                    .device = unconnected,
                    .sets_into = arena.allocator(),
                };
                const cases = [_]struct { steps: []const Step, level: u32 }{
                    .{ .steps = &(opened ++ [_]Step{ start, lift }), .level = 0 },
                    .{
                        .steps = &(opened ++ [_]Step{ start, sync_looked_at, along, lift }),
                        .level = row.max,
                    },
                };
                for (cases) |case| {
                    const r = try play_on(world, case.steps);
                    const levels = try levels_set(arena.allocator(), r.seen.sets, "flIntensity");
                    try expect(levels.len > 0, "the slider set no level");
                    try expect(levels[levels.len - 1] == case.level, "not where it was lifted");
                }
            }
        }.run,
        .needs = needs(&.{ .radio, .cloud_sync }),
    },
    .{
        .name = "a highlight dragged after a wake, while the sync waits for Wi-Fi, is the one " ++
            "dragged with Wi-Fi connected",
        .run = struct {
            fn run() !void {
                const a_word = try harness.word_held(.{}, &.{});
                const middle = taps.page_middle.act.tap;
                const along: Step = .{ .act = .{ .drag = .{ .x = middle.x, .y = middle.y } } };
                const dragged = [_]Step{ a_word, sync_looked_at, along, lift, settle };
                const steps = locked_and_woken ++ dragged;
                const connected = try play_on(.{}, &steps);
                const waiting = try play_on(.{ .device = unconnected }, &steps);
                try expect(connected.highlights == 1, "the words weren't highlighted");
                try expect(waiting.highlights == 1, "the words weren't highlighted, unconnected");
                try expect(waiting.notes == connected.notes, "other words were highlighted");
                const same = waiting.screen_hash == connected.screen_hash;
                try expect(same, "the page looks different");
                try expect(waiting.updates == connected.updates, "drawn again as it was dragged");
            }
        }.run,
        .needs = needs(&.{ .radio, .cloud_sync }),
    },
    .{ .name = "a quick look into a book leaves Wi-Fi alone", .run = struct {
        fn run() !void {
            const r = try play(&.{ quick_look, forward });
            try expect(!r.seen.radio.asked_off, "airplane mode was turned on");
        }
    }.run, .needs = needs(&.{.radio}) },
    .{ .name = "airplane mode the reader turned on stays on", .run = struct {
        fn run() !void {
            const r = try play_on(.{ .device = radio_off }, &.{ past_wifi_pause, forward });
            try expect(r.seen.radio.off_at_end, "noface turned the reader's airplane mode off");
            try expect(!r.wifi_note_left, "noface claimed the reader's airplane mode");
        }
    }.run, .needs = needs(&.{.radio}) },
    .{ .name = "with Bluetooth on, Wi-Fi is left alone", .run = struct {
        fn run() !void {
            const r = try play_on(.{ .device = bluetooth_on }, &.{ past_wifi_pause, forward });
            try expect(!r.seen.radio.asked_off, "airplane mode could cut Bluetooth off");
        }
    }.run, .needs = needs(&.{ .radio, .bluetooth }) },
    .{
        .name = "the quick panel's sliders, each dragged from its start to its end, set " ++
            "the Kindle's brightness and warmth to their highest",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const r = try play_on(.{ .sets_into = arena.allocator() }, &(.{pull_down} ++
                    along(menu_ui.brightness_row) ++ along(menu_ui.warmth_row.?) ++
                    .{on_panel(panel.over_book, .close)}));
                const rows = [_]struct { []const u8, menu_ui.Row }{
                    .{ "flIntensity", menu_ui.brightness_row },
                    .{ "currentAmberLevel", menu_ui.warmth_row.? },
                };
                for (rows) |row| {
                    const levels = try levels_set(arena.allocator(), r.seen.sets, row[0]);
                    try expect(levels.len > 0, "a slider set no level");
                    try expect(levels[levels.len - 1] == row[1].max, "a drag stopped short");
                }
            }

            /// A finger down at a slider's start, moved along to its end, and lifted.
            fn along(row: menu_ui.Row) [3]Step {
                const end = menu_ui.level_place(panel.over_book, row, row.max);
                const to: input_mod.Point = .{ .x = end.x, .y = end.y };
                const start = tap_on(menu_ui.level_place(panel.over_book, row, 0));
                return .{ start, .{ .act = .{ .drag = to } }, lift };
            }
        }.run,
    },
    .{
        .name = "the panel's Wi-Fi tile turns the radio on where it is, noface staying, and " ++
            "it stays on through a book, as the reader chose",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                // In airplane mode, as noface leaves it a while into a book
                const kindle: World = .{ .device = radio_off, .sets_into = arena.allocator() };
                const r = try play_on(kindle, &.{
                    pull_down,
                    settle, // Seen, and its status read, before a finger reaches it
                    on_panel(panel.over_book, .wifi),
                    on_panel(panel.over_book, .close),
                    past_wifi_pause, // Past when noface would turn Wi-Fi off while reading
                    forward,
                });
                var turned_on = false;
                for (r.seen.sets) |set| {
                    // Only noface's own screens: the Kindle's settings never asked for
                    try expect(std.mem.indexOf(u8, set, "appmgrd") == null, "noface left");
                    if (std.mem.eql(u8, set, "com.lab126.cmd wirelessEnable 1")) turned_on = true;
                }
                try expect(turned_on, "the Wi-Fi tile didn't turn the radio on");
                try expect(!r.seen.radio.off_at_end, "Wi-Fi was turned off again while reading");
                try expect(!r.wifi_note_left, "noface took the reader's choice for its own");
            }
        }.run,
        .needs = needs(&.{.radio}),
    },
    .{
        .name = "Wi-Fi noface paused while reading comes back with one tap on its tile, and " ++
            "stays on; airplane mode tapped then is the reader's own",
        .run = struct {
            fn run() !void {
                // A couple of minutes into the book: noface has paused Wi-Fi
                const paused = [_]Step{ past_wifi_pause, forward, pull_down, settle };
                const close = on_panel(panel.over_book, .close);
                const later = [_]Step{ close, past_wifi_pause, forward };
                const back_on = try play(&(paused ++ .{on_panel(panel.over_book, .wifi)} ++ later));
                try expect(back_on.seen.radio.asked_off, "noface didn't pause Wi-Fi to begin with");
                const off = back_on.seen.radio.off_at_end;
                try expect(!off, "Wi-Fi didn't come back on, or didn't stay");
                try expect(!back_on.wifi_note_left, "noface still counts it as its own pause");
                // Airplane mode, shown off while paused: tapped, it's on, and the reader's
                const plane_tapped = paused ++ .{on_panel(panel.over_book, .airplane)} ++ later;
                const kept_off = try play(&plane_tapped);
                try expect(kept_off.seen.radio.off_at_end, "the airplane tile turned the radio on");
                try expect(!kept_off.wifi_note_left, "noface would turn the reader's airplane " ++
                    "mode off on leaving the book");
            }
        }.run,
        .needs = needs(&.{.radio}),
    },
    .{
        .name = "the library's status strip, put back as the quick panel closes, is drawn " ++
            "again as the status moved on under it, the panel having read it first",
        .run = struct {
            fn run() !void {
                // Airplane mode turned on in the panel over the library, then the status
                // read again once a minute has passed: the strip as if it had been on
                // all along, with no Wi-Fi shown
                // Past the status's minute, and settled once it's drawn
                const minute_on = [_]Step{ taps.a_minute, settle };
                const close = on_panel(panel.over_library, .close);
                const library: World = .{ .library = true };
                const turned = try play_on(library, &([_]Step{
                    pull_down, settle, on_panel(panel.over_library, .airplane), close,
                } ++ minute_on));
                var off_world = library;
                off_world.device = radio_off;
                const steps = [_]Step{ pull_down, settle, close } ++ minute_on;
                const all_along = try play_on(off_world, &steps);
                const same = turned.screen_hash == all_along.screen_hash;
                try expect(same, "the strip kept the Wi-Fi the panel turned off");
            }
        }.run,
        .needs = needs(&.{.radio}),
    },
    .{
        .name = "the library's clock goes on in its status strip while its search is open " ++
            "over it, and is never drawn over a book's card, which covers the strip",
        .run = struct {
            fn run() !void {
                const library: World = .{ .library = true };
                const search = [_]Step{ tap_on(library_ui.place(.search)), settle };
                // Minutes on, each a new one on the Kindle's clock, settled once it's drawn
                const minutes_on = [_]Step{ taps.a_minute, taps.a_minute, settle };
                const opened = try play_on(library, &search);
                const open_on = try play_on(library, &(search ++ minutes_on));
                try expect(open_on.screen_hash != opened.screen_hash, "the clock stood still");
                try expect(open_on.updates > opened.updates, "the clock moved on wasn't shown");
                // As the search opened once the minutes had passed: the strip as the library
                // in front drew it, the rest as the search draws it
                const opened_later = try play_on(library, &(minutes_on ++ search));
                const same = open_on.screen_hash == opened_later.screen_hash;
                try expect(same, "the strip under the search isn't the library's");
                // A book's card dims the whole screen, the strip with it: nothing drawn on it
                const hero = library_ui.hero_rect(taps.width);
                const card = [_]Step{ taps.hold_in(hero), lift, settle };
                const carded = try play_on(library, &card);
                const card_on = try play_on(library, &(card ++ minutes_on));
                try expect(card_on.screen_hash == carded.screen_hash, "drawn over the card");
                try expect(card_on.updates == carded.updates, "shown over the card");
            }
        }.run,
    },
    .{
        .name = "with Bluetooth on, turning Wi-Fi off warns first, and a second tap does it",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const kindle: World = .{ .device = bluetooth_on, .sets_into = arena.allocator() };
                const wifi = on_panel(panel.over_book, .wifi);
                const once = try play_on(kindle, &.{ pull_down, settle, wifi });
                try expect(!once.seen.radio.asked_off, "the radio went off without a warning");
                const twice = try play_on(kindle, &.{ pull_down, settle, wifi, wifi });
                try expect(twice.seen.radio.asked_off, "the second tap didn't turn the radio off");
            }
        }.run,
        .needs = needs(&.{ .radio, .bluetooth }),
    },
    .{
        .name = "the quick panel's controls each ask the Kindle for what they show: a " ++
            "step of brightness and of warmth, the warmth's schedule, airplane mode, " ++
            "Bluetooth and a sync",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const tile = struct {
                    fn tap_panel(h: menu_ui.Hit) Step {
                        return on_panel(panel.over_book, h);
                    }
                }.tap_panel;
                const r = try play_on(.{ .sets_into = arena.allocator() }, &.{
                    pull_down,
                    tile(.brighter),
                    tile(.dimmer),
                    tile(.warmer),
                    tile(.cooler),
                    tile(.schedule),
                    tile(.airplane),
                    tile(.airplane),
                    tile(.bluetooth),
                    tile(.sync),
                    on_panel(panel.over_book, .close),
                });
                // Brightness and warmth a step up, then back down, each
                for ([_][]const u8{ "flIntensity", "currentAmberLevel" }) |level| {
                    const steps = try levels_set(arena.allocator(), r.seen.sets, level);
                    try expect(steps.len == 2, "a level wasn't stepped twice");
                    try expect(steps[0] > steps[1], "a level didn't step up, then down");
                }
                // The rest in order, from the pretend Kindle's readings: the schedule off,
                // Wi-Fi on, Bluetooth off
                const asked = [_][]const u8{
                    "com.lab126.powerd amberSchedEnable 1",
                    "com.lab126.cmd wirelessEnable 0",
                    "com.lab126.cmd wirelessEnable 1",
                    "com.lab126.btfd BTenable 1:2",
                    "com.lab126.quickactions syncAndCheck 1",
                };
                var at: u32 = 0;
                for (r.seen.sets) |set| {
                    if (at < asked.len and std.mem.eql(u8, set, asked[at])) at += 1;
                }
                try expect(at == asked.len, "a control didn't ask the Kindle, or not in turn");
            }
        }.run,
        .needs = needs(&.{ .radio, .bluetooth, .cloud_sync, .warmth_schedule }),
    },
    .{
        .name = "a book the Kindle's store marks, read to its end by noface 0.5.9 or " ++
            "before, is marked read in the store once, and one marked unread since stays",
        .run = struct {
            fn run() !void {
                // Read to its end in noface when 99% counted as read: marked in the store
                // (calls.txt), shown as the store's mark shows it
                const stepped = try play_on(.{
                    .library = true,
                    .device = read_kept(false),
                    .left_before = read_by_0_5_9,
                }, &.{settle});
                const store_marked = try play_on(.{
                    .library = true,
                    .device = read_kept(true),
                    .left_before = read_by_0_5_9,
                }, &.{settle});
                const asked_once = stepped.seen.store.marks_read_asked == 1;
                try expect(asked_once, "the store wasn't asked once");
                const shown_read = stepped.screen_hash == store_marked.screen_hash;
                try expect(shown_read, "it isn't shown read as the store's mark shows it");
                const marked_asked = store_marked.seen.store.marks_read_asked;
                try expect(marked_asked == 0, "a book the store marked was asked");
                // Its file saved since by this noface (marked unread, say): left as it is
                const unread = try play_on(.{
                    .library = true,
                    .device = read_kept(false),
                    .left_before = unread_since,
                }, &.{settle});
                try expect(unread.seen.store.marks_read_asked == 0, "it was marked read again");
            }
        }.run,
        .needs = needs(&.{.store}),
    },
};

/// A book the store keeps the mark of, on the device, at 40% in the stock reader a
/// while ago, and marked read in the store or not.
fn read_kept(store_marked: bool) World.Device {
    return .{ .catalog = .{ .books = if (store_marked) &kept_marked else &kept_unmarked } };
}

const kept_book: catalog.Entry = .{
    .path = "/mnt/us/documents/Read Book.kfx",
    .title = "Read Book",
    .author = "Some Author",
    .percent = 40,
    .last = 5,
    .key = "KEYREAD",
    .kind = "PDOC",
    .guid = "r",
};
const kept_unmarked = [_]catalog.Entry{kept_book};
const kept_marked = [_]catalog.Entry{marked: {
    var e = kept_book;
    e.finished = true;
    break :marked e;
}};

/// The book's place as noface 0.5.9 saved it on reaching its end, since the stock
/// reader's: at 100%, which counted it read then, its file not saying how it marks.
fn read_by_0_5_9(dir: [:0]const u8) !void {
    try place_left(dir, "para 4\nbyte 0\npercent 100\nopened 1800000000\n");
}

/// The same place saved by this noface since, marked unread: its file says so.
fn unread_since(dir: [:0]const u8) !void {
    try place_left(dir, "para 0\nbyte 0\npercent 100\nopened 1800000000\nmarks 2\n");
}

fn place_left(dir: [:0]const u8, text: []const u8) !void {
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try state.path_for(&path_buffer, dir, kept_book.path);
    if (!file.write_small(path, text)) return error.CantWrite;
}
