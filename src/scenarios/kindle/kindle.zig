//! What noface asks of the Kindle itself: Wi-Fi while reading, airplane mode, Bluetooth, the
//! quick panel's controls, and the clock the library's status strip reads, which only the
//! Kindle's fake moves on.
const std = @import("std");
const file = @import("../../sys/file.zig");
const state = @import("../../sys/state.zig");
const catalog = @import("../../model/catalog.zig");
const input_mod = @import("../../input/action.zig");
const menu_ui = @import("../../ui/menu.zig");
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
fn needs(comptime features: []const Feature) std.EnumSet(Feature) {
    return .initMany(features);
}

/// The radio off, as in airplane mode.
const radio_off: World.Device = .{ .radio = .{ .off = true } };
/// The radio unanswered for a while once switched, as it can be going down.
const radio_slow: World.Device = .{ .radio = .{ .slow = true } };
/// No network in reach: a sync asked for on waking waits for Wi-Fi till it's given up on.
const unconnected: World.Device = .{ .radio = .{ .connects = .never } };
/// Locked and woken: a sync is wanted, once Wi-Fi is connected.
const locked_and_woken = [_]Step{ lock_it, lock_shown, wake, settle };
/// The sync's looks at Wi-Fi, a few of them, with Wi-Fi given its time to connect still.
const sync_looked_at = taps.wait(wifi_pause.connect_us_max / 2 / std.time.us_per_ms);
/// Past when a sync waiting for Wi-Fi is given up on.
const sync_given_up = taps.wait(wifi_pause.connect_us_max / std.time.us_per_ms);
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

pub const all = [_]Scenario{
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
