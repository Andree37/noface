//! The Sync & downloads page, opened by holding the quick panel's Sync tile
//! (screens/sync_page.zig): what it says of what the Kindle's services say in its system
//! log, and what each of its buttons asks of the Kindle, over the library and a book.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("../../model/catalog.zig");
const file = @import("../../sys/file.zig");
const hidden = @import("../../model/hidden.zig");
const goto_ui = @import("../../ui/goto.zig");
const library_ui = @import("../../ui/library.zig");
const menu_ui = @import("../../ui/menu.zig");
const page_ui = @import("../../ui/sync_page.zig");
const style = @import("../../ui/style.zig");
const panel = @import("../../screens/panel.zig");
const touch_zones = @import("../../input/touch.zig");
const sync_health = @import("../../model/sync_health.zig");
const wifi_pause = @import("../../model/wifi_pause.zig");
const FakeKindle = @import("../../testing/kindle/fake.zig").FakeKindle;
const harness = @import("../harness.zig");
const kindle = @import("kindle.zig");
const downloads = @import("book_downloads.zig");
const taps = @import("../taps.zig");
const Scenario = harness.Scenario;
const Outcome = harness.Outcome;
const World = harness.World;
const Said = kindle.Said;
const Step = taps.Step;
const expect = harness.expect;
const play_on = harness.play_on;
const said_at = kindle.said_at;
const settle = taps.settle;
const tap_on = taps.tap_on;

const Connects = @FieldType(@FieldType(World.Device, "radio"), "connects");

const needs = kindle.needs(&.{ .catalog, .store, .radio, .sync_services });

/// Sync's middle on the panel showing `set`, where it's held or tapped.
fn sync_tile(comptime set: menu_ui.Set) style.Point {
    return menu_ui.place(set, .sync).?; // Offered: the scenarios need it
}

/// The panel pulled down over the library or a book, and Sync held on it.
fn opened_over(comptime set: menu_ui.Set) [5]Step {
    const at = sync_tile(set);
    return .{ taps.pull_down, settle, taps.hold(at.x, at.y), taps.lift, settle };
}
pub const over_library = opened_over(panel.over_library);
const over_book = opened_over(panel.over_book);
const open_steps = over_library.len;

fn opened(library: bool) [open_steps]Step {
    return if (library) over_library else over_book;
}

fn button(b: page_ui.Button) Step {
    return tap_on(page_ui.place(b));
}
pub const close = tap_on(goto_ui.two_lines.place(.close));
/// The row of the card that asks before a restart, either one, that answers `choice`.
fn answer(comptime choice: page_ui.Ask.Choice) Step {
    const row = std.mem.indexOfScalar(page_ui.Ask.Choice, &page_ui.Ask.choices, choice).?;
    return taps.card_row(page_ui.Ask.choices.len, @intCast(row));
}
/// Restart, or Retry, tapped, and the card that asks answered.
pub fn restart_and(comptime choice: page_ui.Ask.Choice) [4]Step {
    return .{ button(.restart), settle, answer(choice), settle };
}
fn retry_and(comptime choice: page_ui.Ask.Choice) [4]Step {
    return .{ button(.retry), settle, answer(choice), settle };
}

/// A sync asked for by the wake, and the library left half a minute: long enough for what's
/// said in the first 25 seconds to be read.
const half_a_minute = taps.wait(30 * std.time.ms_per_s);
const woken = kindle.locked_and_woken ++ [_]Step{half_a_minute};
/// Past the page's own looks at the log, and the next minute.
const minutes_later = taps.wait(wifi_pause.download_watch_us / std.time.us_per_ms +
    2 * std.time.ms_per_min);

/// The library listing `books`, the Kindle's log saying `said`, its sync services started
/// too lately for noface to restart them by itself.
fn library_of(books: []const catalog.Entry, said: []const Said) World {
    return downloads.library_of(books, said);
}

/// The sync that works, and says so just after a look, so when it did is known.
const log_goes_on = said_at(8, kindle.line(8, "powerd[401]", "I def:state::active"));
const all_well = [_]Said{ log_goes_on, said_at(20, kindle.list_taken_in(20)) };
/// Two files of a book the library doesn't list, beside a book each way a download can be,
/// and the sync's list timed out too.
const problems = [_]Said{
    downloads.each_way_said[0],
    log_goes_on_after,
    said_at(18, downloads.each_way_said[1].lines ++
        downloads.book_asked_for(18, "SENT", 71) ++
        kindle.network_failed(18, "71", "5m") ++ kindle.network_failed(18, "72", "7m") ++
        kindle.list_timed_out(18)),
};
const log_goes_on_after = said_at(14, kindle.line(14, "powerd[401]", "I def:state::active"));

/// The middle of the row `below` the page's own three, a book's or the others'.
fn row_tapped(below: u32) Step {
    const own: u32 = std.enums.values(page_ui.Button).len; // The sync's row, and the two buttons'
    return tap_on(goto_ui.two_lines.place(.{ .row = own + below }));
}
/// The rows of a card offering a book again, Hide the last; and of one waiting.
const again_rows = 3;
const waiting_rows = 2;
/// The question whether to hide: Hide it, then Cancel.
const hide_rows = 2;

/// The page over the book to continue, Wi-Fi paused for reading.
const page_in_a_book = woken ++ [_]Step{
    taps.tap_in(library_ui.hero_rect(taps.width)),
    taps.past_sync_downloads,
} ++ over_book;
/// Download on the card of the book of row `below`, one that failed.
fn again_there(below: u32) [3]Step {
    return .{ row_tapped(below), settle, taps.card_row(again_rows, 0) };
}

/// What a run asked of the Kindle: its syncs, and how often its services were restarted.
const Asked = struct { r: Outcome, syncs: u32, restarts: u32, whole: u32 };

fn asked(world: World, steps: []const Step) !Asked {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var kept = world;
    kept.sets_into = arena.allocator();
    var r = try play_on(kept, steps);
    var syncs: u32 = 0;
    for (try FakeKindle.wifi_steps_in(arena.allocator(), r.seen.sets)) |step| {
        if (step == .sync) syncs += 1;
    }
    r.seen.sets = &.{}; // The arena's
    const seen = r.seen.sync_services;
    assert(seen.whole_restarts <= seen.restarts);
    return .{
        .r = r,
        .syncs = syncs,
        .restarts = seen.restarts,
        .whole = seen.whole_restarts,
    };
}

/// The books listed, each asked for by the Kindle itself and waiting, on more than one page.
const many_books = books: {
    @setEvalBranchQuota(100_000);
    var books: [2 * page_ui.list.rows]catalog.Entry = undefined;
    for (&books, 0..) |*b, i| {
        const number = std.fmt.comptimePrint("{d}", .{i});
        b.* = downloads.in_cloud(number, "Book " ++ number);
    }
    break :books books;
};
const many_said = said: {
    @setEvalBranchQuota(1_000_000);
    var lines: []const u8 = "";
    for (0..many_books.len) |i| {
        const id = 100 + 2 * i;
        lines = lines ++ downloads.book_asked_for(10, std.fmt.comptimePrint("{d}", .{i}), id) ++
            kindle.network_failed(10, std.fmt.comptimePrint("{d}", .{id}), "5m");
    }
    break :said [_]Said{said_at(10, lines)};
};

pub const all = [_]Scenario{
    .{
        .name = "Sync held on the quick panel opens the page of syncs and downloads and asks " ++
            "nothing, over the library or a book, which is back as it closes; tapped, it " ++
            "asks a sync as ever",
        .needs = needs,
        .run = struct {
            fn run() !void {
                for ([_]bool{ true, false }) |library| {
                    const world: World = .{ .library = library };
                    const held = opened(library);
                    const before = try asked(world, &.{ settle, settle });
                    const shown = try asked(world, &held);
                    try expect(shown.syncs == 0, "a hold asked a sync");
                    try expect(shown.r.screen_hash != before.r.screen_hash, "nothing opened");
                    const back = over: {
                        var steps: [open_steps + 2]Step = undefined;
                        steps[0..open_steps].* = held;
                        steps[open_steps..].* = .{ close, settle };
                        break :over try asked(world, &steps);
                    };
                    const same = back.r.screen_hash == before.r.screen_hash;
                    try expect(same, "what was under it isn't back");
                    const at = if (library)
                        sync_tile(panel.over_library)
                    else
                        sync_tile(panel.over_book);
                    const tapped = try asked(world, &[_]Step{ taps.pull_down, settle, tap_on(at) });
                    try expect(tapped.syncs == 1, "a tap asked no sync");
                }
            }
        }.run,
    },
    .{
        .name = "the page of syncs and downloads says all is well, once drawn stays as it is, " ++
            "and names what isn't: the sync that failed, each book, and files of no book listed",
        .needs = needs,
        .run = struct {
            fn run() !void {
                var well = library_of(&.{}, &all_well);
                well.snapshot = .@"sync-page";
                const shown = try play_on(well, &(woken ++ over_library));
                try expect(shown.looks_right, "the page looks different with all well");
                const left = try play_on(well, &(woken ++ over_library ++ .{minutes_later}));
                try expect(left.updates == shown.updates, "drawn again with nothing new");
                var wrong = library_of(&downloads.each_way, &problems);
                wrong.snapshot = .@"sync-page-problems";
                const told = try play_on(wrong, &(woken ++ over_library));
                try expect(told.looks_right, "the page looks different with problems");
                // Nothing known, as noface just started: said, and no other
                var unseen = library_of(&.{}, &.{});
                unseen.snapshot = .@"sync-page-unseen";
                const unknown = try play_on(unseen, &over_library);
                try expect(unknown.looks_right, "the page looks different with no sync seen");
            }
        }.run,
    },
    .{
        .name = "the page of syncs and downloads follows a sync under way to its end, one " ++
            "refresh for it, whoever asked, and what's said once no one else is looking",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const world = library_of(&.{}, &all_well);
                const open = kindle.locked_and_woken ++ over_library;
                const under_way = try play_on(world, &open);
                const over = try play_on(world, &(open ++ .{half_a_minute}));
                try expect(over.screen_hash != under_way.screen_hash, "its end isn't shown");
                try expect(over.updates == under_way.updates + 1, "not one refresh for it");
                // Said after the sync's time was over: read as the page opens
                const late_s = 400;
                const late = [_]Said{said_at(late_s, kindle.list_taken_in(late_s))};
                const long_after = kindle.locked_and_woken ++ .{taps.wait(late_s * 1000)};
                const unheard = library_of(&.{}, &.{});
                const read = try play_on(library_of(&.{}, &late), &(long_after ++ over_library));
                const never = try play_on(unheard, &(long_after ++ over_library));
                try expect(read.screen_hash != never.screen_hash, "what was said isn't read");
            }
        }.run,
    },
    .{
        .name = "a hidden book's title never shows on the page of syncs and downloads",
        .needs = needs,
        .run = struct {
            fn run() !void {
                var other = downloads.each_way;
                other[1].title = "Another Title Altogether";
                var hashes: [2][2]u64 = undefined;
                const hides = [_]?*const fn ([:0]const u8) anyerror!void{ null, hide_second };
                for (hides, &hashes) |hide, *seen| {
                    for ([_][]const catalog.Entry{ &downloads.each_way, &other }, seen) |b, *h| {
                        var world = library_of(b, &problems);
                        world.left_before = hide;
                        h.* = (try play_on(world, &(woken ++ over_library))).screen_hash;
                    }
                }
                try expect(hashes[0][0] != hashes[0][1], "a book listed isn't named");
                try expect(hashes[1][0] == hashes[1][1], "a hidden book is named");
                try expect(hashes[0][0] != hashes[1][0], "nothing was hidden");
            }

            fn hide_second(dir: [:0]const u8) !void {
                var buffer: [file.own_path_bytes_max]u8 = undefined;
                const path = try hidden.file_path(&buffer, dir);
                const book = &downloads.each_way[1];
                var line: [64]u8 = undefined;
                const named = try std.fmt.bufPrint(&line, "{s}\t{s}\n", .{ book.key, book.kind });
                if (!file.write_small(path, named)) return error.CantWrite;
            }
        }.run,
    },
    .{
        .name = "Sync now asks one sync; once agreed to, Retry downloads restarts the Kindle's " ++
            "download service alone, and Restart them all, each then asking a sync",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const cases = [_]struct { steps: []const Step, syncs: u32, one: u32, all: u32 }{
                    .{ .steps = &.{ button(.sync), settle }, .syncs = 1, .one = 0, .all = 0 },
                    .{ .steps = &retry_and(.agree), .syncs = 1, .one = 1, .all = 0 },
                    .{ .steps = &retry_and(.cancel), .syncs = 0, .one = 0, .all = 0 },
                    .{ .steps = &restart_and(.agree), .syncs = 1, .one = 1, .all = 1 },
                    .{ .steps = &restart_and(.cancel), .syncs = 0, .one = 0, .all = 0 },
                    // Again at once: the first under way still, or its sync
                    .{
                        .steps = &.{
                            button(.retry), settle,        answer(.agree),
                            button(.retry), button(.sync), settle,
                        },
                        .syncs = 1,
                        .one = 1,
                        .all = 0,
                    },
                    // Again the same day, as the reader may
                    .{
                        .steps = &(retry_and(.agree) ++ restart_and(.agree)),
                        .syncs = 2,
                        .one = 2,
                        .all = 1,
                    },
                };
                for ([_]bool{ true, false }) |library| {
                    var world = library_of(&.{}, &.{});
                    world.library = library;
                    const held = opened(library);
                    for (cases) |case| {
                        var steps: [open_steps + 8]Step = undefined;
                        steps[0..open_steps].* = held;
                        @memcpy(steps[open_steps..][0..case.steps.len], case.steps);
                        const r = try asked(world, steps[0 .. open_steps + case.steps.len]);
                        try expect(r.syncs == case.syncs, "other syncs were asked");
                        try expect(r.restarts == case.one, "restarted otherwise");
                        try expect(r.whole == case.all, "the wrong services restarted");
                        try expect(r.r.seen.sync_services.all_run, "a service was left stopped");
                    }
                }
                // Not agreed to, the page is as it was
                var world = library_of(&.{}, &.{});
                const before = try play_on(world, &over_library);
                const cards = [_]struct { harness.Snapshot, page_ui.Button, [4]Step }{
                    .{ .@"sync-page-ask", .restart, restart_and(.cancel) },
                    .{ .@"sync-page-ask-retry", .retry, retry_and(.cancel) },
                };
                for (cards) |card| {
                    world.snapshot = card[0];
                    const steps = over_library ++ .{ button(card[1]), settle };
                    const asks = try play_on(world, &steps);
                    try expect(asks.looks_right, "the card that asks looks different");
                    world.snapshot = null;
                    const cancelled = try play_on(world, &(over_library ++ card[2]));
                    try expect(cancelled.screen_hash == before.screen_hash, "not back as it was");
                }
            }
        }.run,
    },
    .{
        .name = "what the page of syncs and downloads can't do in the reader's airplane mode " ++
            "it says, and asks nothing; without Wi-Fi it restarts what's asked, waits to " ++
            "sync, and says it didn't",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const taps_each = [_][]const Step{
                    &.{ button(.sync), settle },
                    &retry_and(.agree),
                    &restart_and(.agree),
                };
                for (taps_each, 0..) |tapped, i| {
                    var steps: [over_library.len + 5]Step = undefined;
                    steps[0..over_library.len].* = over_library;
                    @memcpy(steps[over_library.len..][0..tapped.len], tapped);
                    const count = over_library.len + tapped.len;
                    steps[count] = half_a_minute;
                    var world = library_of(&.{}, &.{});
                    world.device.radio = .{ .off = true };
                    const before = try play_on(world, &over_library);
                    const refused = try asked(world, steps[0..count]);
                    try expect(refused.syncs == 0, "a sync was asked in airplane mode");
                    try expect(refused.restarts == 0, "restarted in airplane mode");
                    try expect(refused.r.screen_hash != before.screen_hash, "nothing said");
                    try expect(refused.r.seen.radio.off_at_end, "airplane mode was switched");
                    world.device.radio = .{ .connects = .never };
                    const waits = try asked(world, steps[0..count]);
                    const over = try asked(world, steps[0 .. count + 1]);
                    try expect(over.syncs == 0, "a sync was asked without Wi-Fi");
                    // The first is a sync alone, the others a restart before it
                    const restarts: u32 = if (i == 0) 0 else 1;
                    try expect(over.restarts == restarts, "restarted, or not, otherwise");
                    const said = over.r.screen_hash != waits.r.screen_hash;
                    try expect(said, "not waited for, or not said to be over");
                }
            }
        }.run,
    },
    .{
        .name = "a sync tapped in a book with Wi-Fi off for reading, on the panel or the page, " ++
            "or a retry, has it back on for it, and off again after, but where the reader " ++
            "turned Wi-Fi on by its own tile, for the book",
        .needs = needs,
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                // Off, on for the sync, off again after it, and back on as the book closes
                const back: []const FakeKindle.WifiStep =
                    &.{ .radio_off, .radio_on, .sync, .radio_off, .radio_on };
                const by_tile: []const FakeKindle.WifiStep = &.{ .radio_off, .radio_on, .sync };
                const wifi_tile = tap_on(menu_ui.place(panel.over_book, .wifi).?);
                const sync_tapped = tap_on(sync_tile(panel.over_book));
                const on_panel = [_]Step{ taps.pull_down, settle, sync_tapped };
                const outside = tap_on(menu_ui.place(panel.over_book, .close).?);
                const long_after = [_]Step{ half_a_minute, taps.past_sync_downloads };
                const syncs = [_][]const Step{
                    &(on_panel ++ .{ settle, outside } ++ long_after),
                    &(over_book ++ .{ button(.sync), settle, close } ++ long_after),
                    &(over_book ++ retry_and(.agree) ++ .{close} ++ long_after),
                };
                for (syncs) |sync| {
                    const paused = [_]Step{taps.past_wifi_pause};
                    const tile_tapped = [_]Step{ taps.pull_down, settle, wifi_tile, settle };
                    const turned_on = paused ++ tile_tapped ++
                        .{ outside, half_a_minute }; // Connected by then
                    for ([_]Connects{ .at_once, .after_a_while }) |how| {
                        const world: World = .{
                            .device = .{ .radio = .{ .connects = how } },
                            .sets_into = arena.allocator(),
                        };
                        const alloc = arena.allocator();
                        const steps = try std.mem.concat(alloc, Step, &.{ &paused, sync });
                        const r = try play_on(world, steps);
                        const seen = try FakeKindle.wifi_steps_in(alloc, r.seen.sets);
                        try expect(std.mem.eql(FakeKindle.WifiStep, seen, back), "left on, or off");
                        const theirs = try std.mem.concat(alloc, Step, &.{ &turned_on, sync });
                        const kept = try play_on(world, theirs);
                        const on = try FakeKindle.wifi_steps_in(alloc, kept.seen.sets);
                        const same = std.mem.eql(FakeKindle.WifiStep, on, by_tile);
                        try expect(same, "Wi-Fi the reader turned on went off");
                    }
                }
            }
        }.run,
    },
    .{
        .name = "Sync tapped on the panel in a book with Wi-Fi off for reading is asked once, " ++
            "when Wi-Fi has connected, its tile showing it till it's over, or till Wi-Fi " ++
            "is given up on",
        .needs = needs,
        .run = struct {
            const second_ms = std.time.ms_per_s;
            const looks_ms = panel.sync_checks_max * panel.sync_check_us / std.time.us_per_ms;
            const given_up_ms = wifi_pause.connect_us_max / std.time.us_per_ms;
            /// Longer than the tile's looks at a sync asked for, and not given up on.
            const lag_ms = 2 * looks_ms;
            const tapped = [_]Step{
                taps.past_wifi_pause,               taps.pull_down, settle,
                tap_on(sync_tile(panel.over_book)), settle,
            };

            fn run() !void {
                comptime std.debug.assert(lag_ms + taps.settle_ms < given_up_ms);
                var world: World = .{};
                world.device.radio.connects = .after_a_while;
                world.device.radio.lag_us = lag_ms * std.time.us_per_ms;
                const at_once = try asked(world, &tapped);
                try expect(at_once.syncs == 0, "asked before Wi-Fi connected");
                const again = [_]Step{ tap_on(sync_tile(panel.over_book)), settle };
                for ([_][]const Step{ &.{}, &again }) |more| {
                    const waiting = try after(world, more, lag_ms - 2 * taps.settle_ms - second_ms);
                    try expect(waiting.syncs == 0, "asked before Wi-Fi connected");
                    try expect(same(waiting, at_once), "turned back before it was asked");
                    const over = try after(world, more, given_up_ms + looks_ms);
                    try expect(over.syncs == 1, "not asked once");
                    try expect(!same(over, at_once), "the tile didn't turn back");
                }
                world.device.radio.lag_us = std.time.us_per_hour; // Never, as far as it waits
                const trying = try after(world, &.{}, given_up_ms - taps.settle_ms - second_ms);
                try expect(same(trying, at_once), "turned back while Wi-Fi was waited for");
                const never = try after(world, &.{}, given_up_ms);
                try expect(never.syncs == 0, "asked without Wi-Fi");
                try expect(!same(never, at_once), "left turning though Wi-Fi never came");
            }

            fn after(world: World, more: []const Step, ms: u32) !Asked {
                var steps: [tapped.len + 3]Step = undefined;
                steps[0..tapped.len].* = tapped;
                @memcpy(steps[tapped.len..][0..more.len], more);
                steps[tapped.len + more.len] = taps.wait(ms);
                return asked(world, steps[0 .. tapped.len + more.len + 1]);
            }

            fn same(a: Asked, b: Asked) bool {
                return a.r.screen_hash == b.r.screen_hash;
            }
        }.run,
    },
    .{
        .name = "Sync tapped on the panel in the reader's airplane mode asks nothing, and its " ++
            "tile shows none under way; just after the Wi-Fi tile, it's asked once Wi-Fi " ++
            "has connected",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const opened_panel = [_]Step{ taps.pull_down, settle };
                const tapped = opened_panel ++
                    [_]Step{ tap_on(sync_tile(panel.over_book)), settle };
                var world: World = .{ .device = .{ .radio = .{ .off = true } } };
                const before = try play_on(world, &opened_panel);
                const r = try asked(world, &tapped);
                try expect(r.syncs == 0, "a sync was asked");
                try expect(r.r.screen_hash == before.screen_hash, "shown as under way");
                try expect(r.r.seen.radio.off_at_end, "airplane mode was switched");
                // Turned on by the reader, and still to connect
                world.device.radio.connects = .after_a_while;
                const wifi_tile = tap_on(menu_ui.place(panel.over_book, .wifi).?);
                const sync = tap_on(sync_tile(panel.over_book));
                for ([_]u32{ 1, 5 }) |after_s| {
                    const later = taps.wait(after_s * std.time.ms_per_s);
                    const both = opened_panel ++ [_]Step{ wifi_tile, later, sync, settle };
                    const soon = try asked(world, &both);
                    try expect(soon.syncs == 0, "asked before Wi-Fi connected");
                    const connected = try asked(world, &(both ++ [_]Step{half_a_minute}));
                    try expect(connected.syncs == 1, "not asked once connected");
                }
            }
        }.run,
    },
    .{
        .name = "Wi-Fi put back in a book for a sync, the tile's or a wake's, stays on for a " ++
            "download of ten minutes, and goes off once the book lands, or isn't heard " ++
            "of any more",
        .needs = needs,
        .run = struct {
            const every_s = 20; // How often the Kindle says how far down it is
            const quiet_s = sync_health.quiet_s_max;
            const landed_s = 10 * std.time.s_per_min;
            const silent_s = 2 * quiet_s; // Past the time any sync is given
            const forgotten_s = silent_s + quiet_s;
            /// Past the pause's next try once nothing's coming, and its looks.
            const off_after_ms = taps.past_sync_downloads_ms - quiet_s * std.time.ms_per_s;

            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                const tile = [_]Step{
                    taps.pull_down,                                   settle,
                    tap_on(sync_tile(panel.over_book)),               settle,
                    tap_on(menu_ui.place(panel.over_book, .close).?),
                };
                const cases = [_]struct { said: []const Said, over_s: u32 }{
                    .{ .said = &lands, .over_s = landed_s },
                    .{ .said = &goes_silent, .over_s = forgotten_s },
                };
                const on: []const FakeKindle.WifiStep = &.{ .radio_off, .radio_on, .sync };
                const off: []const FakeKindle.WifiStep =
                    &.{ .radio_off, .radio_on, .sync, .radio_off, .radio_on };
                for ([_][]const Step{ &tile, &kindle.locked_and_woken }) |ask| {
                    for (cases) |case| {
                        var world = library_of(&.{}, case.said);
                        world.library = false;
                        world.sets_into = alloc;
                        const over_ms = case.over_s * std.time.ms_per_s;
                        // The steps of asking take less than `every_s`
                        const before = taps.wait(over_ms - 2 * every_s * std.time.ms_per_s);
                        const after = taps.wait(over_ms + off_after_ms);
                        for ([_]Step{ before, after }, [_]@TypeOf(on){ on, off }) |till, wanted| {
                            const paused = [_]Step{taps.past_wifi_pause};
                            const parts = [_][]const Step{ &paused, ask, &.{till} };
                            const steps = try std.mem.concat(alloc, Step, &parts);
                            const r = try play_on(world, steps);
                            const seen = try FakeKindle.wifi_steps_in(alloc, r.seen.sets);
                            const right = std.mem.eql(FakeKindle.WifiStep, seen, wanted);
                            try expect(right, "off while it came down, or left on after");
                        }
                    }
                }
            }

            /// Coming down from soon after the sync, and heard of up to `till_s`.
            fn coming(comptime till_s: u32) [till_s / every_s]Said {
                var said: [till_s / every_s]Said = undefined;
                said[0] = log_there;
                for (said[1..], 1..) |*s, i| {
                    const at_s = i * every_s;
                    s.* = said_at(at_s, downloads.progress(at_s, "A", 100 * at_s / landed_s));
                }
                return said;
            }
            const log_there = said_at(0, kindle.line(0, "powerd[401]", "I def:state::active"));
            const lands = coming(landed_s) ++
                [_]Said{said_at(landed_s, downloads.all_down(landed_s, "A"))};
            const goes_silent = coming(silent_s + every_s); // Last heard of at `silent_s`
        }.run,
    },
    .{
        .name = "a restart asked on the page is shown under way, and goes on to its sync with " ++
            "the page closed, a book opened or the Kindle locked",
        .needs = needs,
        .run = struct {
            fn run() !void {
                var world = library_of(&.{}, &.{});
                world.device.sync_services.restart = .unanswered; // As long as it can take
                const agreed = over_library ++ .{
                    button(.restart),
                    settle,
                    answer(.agree),
                };
                world.snapshot = .@"sync-page-restarting";
                const moment = taps.wait(std.time.ms_per_s / 2);
                const shown = try asked(world, &(agreed ++ .{moment}));
                try expect(shown.r.looks_right, "the page looks different restarting");
                try expect(shown.syncs == 0, "a sync asked before the restart is over");
                // Left open, it says how that ended
                world.snapshot = .@"sync-page-restarted";
                const over = try asked(world, &(agreed ++ .{half_a_minute}));
                try expect(over.r.looks_right, "the page looks different once restarted");
                try expect(over.syncs == 1, "not one sync after it");
                world.snapshot = null;
                const ways = [_][]const Step{
                    &.{ close, half_a_minute },
                    &.{ close, settle, tap_in_hero, half_a_minute },
                    &.{ taps.lock_it, taps.lock_shown, taps.wake, half_a_minute },
                };
                for (ways) |way| {
                    var steps: [agreed.len + 4]Step = undefined;
                    steps[0..agreed.len].* = agreed;
                    @memcpy(steps[agreed.len..][0..way.len], way);
                    const r = try asked(world, steps[0 .. agreed.len + way.len]);
                    try expect(r.whole == 1, "not restarted once");
                    try expect(r.r.seen.sync_services.all_run, "a service was left stopped");
                    try expect(r.syncs == 1, "not one sync after it");
                }
            }

            const tap_in_hero = taps.tap_in(library_ui.book_rect(0, 0));
        }.run,
    },
    .{
        .name = "locked, or plugged into a computer, with the page of syncs and downloads open " ++
            "or its card, the library or the book is what's back, or noface leaves",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const asking = [_]Step{ button(.restart), settle };
                const wake = kindle.locked_and_woken;
                for ([_]bool{ true, false }) |library| {
                    const world: World = .{ .library = library };
                    const held = opened(library);
                    const plain = try play_on(world, &(.{ settle, settle } ++ wake));
                    var steps: [open_steps + asking.len + wake.len]Step = undefined;
                    steps[0..open_steps].* = held;
                    for ([_][]const Step{ &.{}, &asking }) |over| {
                        const open = open_steps + over.len;
                        @memcpy(steps[open_steps..open], over);
                        @memcpy(steps[open..][0..wake.len], &wake);
                        const locked = try play_on(world, steps[0 .. open + wake.len]);
                        const back = locked.screen_hash == plain.screen_hash;
                        try expect(back, "not back as after any lock");
                        steps[open] = .{ .act = .computer };
                        const plugged = try asked(world, steps[0 .. open + 1]);
                        try expect(plugged.restarts == 0, "restarted, though not agreed to");
                    }
                }
            }
        }.run,
    },
    .{
        .name = "more books coming than fit are on pages of their own, turned on and back",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const world = library_of(&many_books, &many_said);
                const open = woken ++ over_library;
                const first = try play_on(world, &open);
                const next = tap_on(goto_ui.two_lines.place(.next));
                const prev = tap_on(goto_ui.two_lines.place(.prev));
                const second = try play_on(world, &(open ++ .{ next, settle }));
                try expect(second.screen_hash != first.screen_hash, "not turned on");
                const back = try play_on(world, &(open ++ .{ next, settle, prev, settle }));
                try expect(back.screen_hash == first.screen_hash, "not turned back");
                // Where Retry was is a book's row there, like the rest of that row
                const retry = page_ui.place(.retry);
                const title = tap_on(.{ .x = style.margin, .y = retry.y });
                const there = open ++ .{ next, settle };
                const tapped = try play_on(world, &(there ++ .{ button(.retry), settle }));
                const card = try play_on(world, &(there ++ .{ title, settle }));
                try expect(card.screen_hash != second.screen_hash, "a book's row opened nothing");
                try expect(tapped.screen_hash == card.screen_hash, "not that book's card");
            }
        }.run,
    },
    .{
        .name = "a book's row on the page of syncs and downloads opens the card its cover " ++
            "does, which asks for one that failed again, the page saying so as it's back; " ++
            "no other row does anything",
        .needs = needs,
        .run = struct {
            fn run() !void {
                var world = library_of(&downloads.each_way, &problems);
                const open = woken ++ over_library;
                const before = try play_on(world, &open);
                world.snapshot = .@"sync-page-book";
                const card = open ++ .{ row_tapped(1), settle }; // The one that failed
                const shown = try play_on(world, &card);
                try expect(shown.looks_right, "a book's card looks different over the page");
                world.snapshot = null;
                const closed = try play_on(world, &(card ++ .{ taps.above_sheet, settle }));
                try expect(closed.screen_hash == before.screen_hash, "the page isn't back");
                const again = card ++ .{ taps.card_row(again_rows, 0), settle };
                const asked_again = try play_on(world, &again);
                try expect(asked_again.seen.store.downloads_asked == 1, "not asked for again");
                try expect(asked_again.screen_hash != before.screen_hash, "still said to fail");
                // The library then shows it coming, as when asked for from its cover
                const back = try play_on(world, &(again ++ .{ close, settle }));
                const cover = woken ++ .{
                    settle,
                    taps.tap_in(library_ui.book_rect(1, 0)),
                    settle,
                    taps.card_row(again_rows, 0),
                    settle,
                };
                const from_cover = try play_on(world, &cover);
                try expect(back.screen_hash == from_cover.screen_hash, "not as from its cover");
                // The files of others, and the page's own first row
                const first = tap_on(goto_ui.two_lines.place(.{ .row = 0 }));
                const same = try play_on(world, &(open ++ .{ first, settle }));
                try expect(same.screen_hash == before.screen_hash, "a row of no book opened");
                const alone = library_of(&.{}, &problems); // Every file of no book listed
                const files = try play_on(alone, &open);
                const tapped = try play_on(alone, &(open ++ .{ row_tapped(0), settle }));
                try expect(tapped.screen_hash == files.screen_hash, "others' files opened");
            }
        }.run,
    },
    .{
        .name = "a book asked for again on the page over a book with Wi-Fi off for reading " ++
            "has it back on, and one hidden there leaves the page, and the library after",
        .needs = needs,
        .run = struct {
            fn run() !void {
                var other = downloads.each_way;
                other[0].title = "Another Title Altogether";
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                var reading = library_of(&downloads.each_way, &problems);
                reading.sets_into = arena.allocator();
                reading.read_before = .{}; // The book to continue
                const asked_there = page_in_a_book ++ again_there(1) ++ .{half_a_minute};
                reading.device.radio.connects = .after_a_while; // Once it's back on
                const r = try play_on(reading, &asked_there);
                try expect(r.opened[0], "no book was opened");
                try expect(r.seen.store.asked_unconnected == 0, "asked before Wi-Fi was back");
                try expect(r.seen.store.downloads_asked == 1, "not asked for over a book");
                const back_on: []const FakeKindle.WifiStep = &.{ .sync, .radio_off, .radio_on };
                const seen_steps = try FakeKindle.wifi_steps_in(arena.allocator(), r.seen.sets);
                const same = std.mem.startsWith(FakeKindle.WifiStep, seen_steps, back_on);
                try expect(same, "Wi-Fi not back on for it");
                const hidden_there = woken ++ over_library ++ .{
                    row_tapped(0), // The one waiting
                    settle,
                    taps.card_row(waiting_rows, waiting_rows - 1),
                    settle,
                    taps.card_row(hide_rows, 0),
                    settle,
                };
                var hashes: [2][2]u64 = undefined;
                for ([_][]const catalog.Entry{ &downloads.each_way, &other }, &hashes) |b, *seen| {
                    const world = library_of(b, &problems);
                    const page = try play_on(world, &hidden_there);
                    try expect(page.hidden == 1, "it wasn't hidden");
                    const back = try play_on(world, &(hidden_there ++ .{ close, settle }));
                    seen.* = .{ page.screen_hash, back.screen_hash };
                }
                try expect(hashes[0][0] == hashes[1][0], "a book hidden there is still named");
                try expect(hashes[0][1] == hashes[1][1], "the library still lists it");
            }
        }.run,
    },
    .{
        .name = "with one finger resting on Sync, another sets a slider or closes the panel as " ++
            "ever, nothing held for the first; alone, it opens the page once held, where " ++
            "nothing is drawn till it lifts",
        .needs = needs,
        .run = struct {
            const on_sync = sync_tile(panel.over_library);
            const held = taps.wait(2 * touch_zones.hold_ms);
            const down = taps.finger(0, .down, on_sync);
            const up = taps.finger(0, .up, on_sync);

            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const opened_panel = [_]Step{ taps.pull_down, settle };
                const row = menu_ui.brightness_row;
                const start = menu_ui.level_place(panel.over_library, row, 0);
                const end = menu_ui.level_place(panel.over_library, row, row.max);
                var world = library_of(&.{}, &all_well);
                world.sets_into = arena.allocator();
                const r = try play_on(world, &(opened_panel ++ .{
                    down,                       taps.finger(1, .down, start), held,
                    taps.finger(1, .move, end), taps.finger(1, .up, end),     up,
                    settle,
                }));
                const levels = try FakeKindle.light_levels_set(
                    arena.allocator(),
                    r.seen.sets,
                    "flIntensity",
                );
                try expect(levels.len > 0, "the slider set no level");
                try expect(levels[levels.len - 1] == row.max, "it didn't follow its finger");
                world.sets_into = null;
                // Closed under it: neither the library nor a book hears a hold
                const outside = menu_ui.place(panel.over_library, .close).?;
                const closing = opened_panel ++ .{
                    down, taps.finger(1, .down, outside), taps.finger(1, .up, outside),
                };
                const before = try play_on(world, &.{ settle, settle });
                const closed = try play_on(world, &(closing ++ .{ held, up, settle }));
                try expect(closed.screen_hash == before.screen_hash, "held on the library");
                // A hold read late, touched before the panel closed
                const late = taps.queued(taps.hold(on_sync.x, on_sync.y));
                const after = try play_on(world, &(opened_panel ++ .{
                    tap_on(outside), late, taps.lift, settle,
                }));
                try expect(after.screen_hash == before.screen_hash, "a late hold was taken");
                // Alone: the sync's end isn't drawn under it, and is once it lifts
                const alone = kindle.locked_and_woken ++ opened_panel ++ .{ down, held };
                const at_first = try play_on(world, &alone);
                const rested = try play_on(world, &(alone ++ .{half_a_minute}));
                try expect(rested.updates == at_first.updates, "drawn under a finger");
                const lifted = try play_on(world, &(alone ++ .{ half_a_minute, up, settle }));
                try expect(lifted.updates == rested.updates + 1, "not drawn as it lifted");
            }
        }.run,
    },
    .{
        .name = "the page of syncs and downloads left open goes on following a download, and " ++
            "says why a tap wasn't done only till something else is known",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const world = library_of(&one_coming, &long_coming);
                const open = woken ++ over_library;
                const shown = try play_on(world, &open);
                const ten_minutes = taps.wait(10 * std.time.ms_per_min);
                const left = try play_on(world, &(open ++ .{ten_minutes}));
                try expect(left.screen_hash == shown.screen_hash, "the download was lost");
                try expect(left.updates == shown.updates, "drawn again with nothing new");
                // Then down, as the page left open says; the library lists it once back
                const over = try play_on(world, &(open ++ .{ ten_minutes, minutes_later }));
                try expect(over.screen_hash != shown.screen_hash, "still said to be coming");
                // Listed as coming by the catalog, and down: the flag is old news from then on
                const flagged = library_of(&one_flagged, &flagged_coming);
                const coming = try play_on(flagged, &open);
                const down = try play_on(flagged, &(open ++ .{half_a_minute}));
                try expect(down.screen_hash != coming.screen_hash, "not seen to be down");
                const long_down = try play_on(flagged, &(open ++ .{ten_minutes}));
                try expect(long_down.screen_hash == down.screen_hash, "coming again");
                var alone = library_of(&.{}, &.{});
                alone.device.radio.off = true;
                const refused = over_library ++ .{ button(.sync), settle };
                const before = try play_on(alone, &over_library);
                const said = try play_on(alone, &refused);
                try expect(said.screen_hash != before.screen_hash, "nothing said");
                const later = try play_on(alone, &(refused ++ .{minutes_later}));
                try expect(later.screen_hash == before.screen_hash, "still said minutes later");
            }

            /// The catalog's flag for it set, as it stays while the page is open.
            const one_flagged = flagged: {
                var book = downloads.in_cloud("C", "Crossing Book");
                book.availability = .downloading;
                break :flagged [_]catalog.Entry{book};
            };
            const flagged_coming = [_]Said{
                log_goes_on,
                said_at(14, kindle.list_taken_in(14) ++ downloads.progress(14, "C", 1)),
                said_at(50, downloads.all_down(50, "C")),
            };
            const one_coming = [_]catalog.Entry{downloads.in_cloud("C", "Crossing Book")};
            /// Down after 11 minutes, a little more of it said each minute till then.
            const long_coming = coming: {
                const minutes = 11;
                var said: [minutes + 2]Said = undefined;
                said[0] = log_goes_on;
                for (1..minutes + 1) |i| {
                    const at_s = if (i == 1) 14 else (i - 1) * std.time.s_per_min;
                    const sync = if (i == 1) kindle.list_taken_in(at_s) else ""; // Its sync over
                    said[i] = said_at(at_s, sync ++ downloads.progress(at_s, "C", i));
                }
                const here_s = minutes * std.time.s_per_min;
                said[minutes + 1] = said_at(here_s, downloads.all_down(here_s, "C"));
                break :coming said;
            };
        }.run,
    },
    .{
        .name = "downloads asked for over a book with Wi-Fi off for reading are each asked of " ++
            "the store once it's back, never in the middle of a restart agreed to meanwhile, " ++
            "and it's off again after, connected or not",
        .needs = needs,
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                var world = library_of(downloads.each_way[0..2], &both_refused);
                world.read_before = .{}; // The book to continue
                world.device.radio.connects = .after_a_while;
                // Connected between two looks at Wi-Fi, by the time a restart is agreed to
                world.device.radio.lag_us = lag_ms * std.time.us_per_ms;
                var restarts: u32 = 0;
                for (0..moments) |i| {
                    const agreed_ms = first_ms + i * moment_ms;
                    const r = try asked(world, &(page_in_a_book ++ again_there(0) ++ .{
                        settle,               button(.restart), settle,
                        taps.wait(agreed_ms), answer(.agree),   half_a_minute,
                    }));
                    restarts += r.restarts;
                    const meanwhile = r.r.seen.sync_services.download_meanwhile;
                    try expect(!meanwhile, "asked of services being restarted");
                    try expect(r.r.seen.store.downloads_asked == 1, "not asked for once");
                    try expect(r.r.seen.store.asked_unconnected == 0, "asked unconnected");
                }
                try expect(restarts == moments, "refused though Wi-Fi was on its way");
                // Two of them; then off again, as for a book; and with no Wi-Fi to be had
                const both = page_in_a_book ++ again_there(0) ++ .{settle} ++ again_there(1) ++
                    .{ half_a_minute, close, taps.past_sync_downloads };
                world.sets_into = arena.allocator();
                const r = try play_on(world, &both);
                try expect(r.seen.store.downloads_asked == 2, "not both asked for");
                try expect(r.seen.store.asked_unconnected == 0, "asked unconnected");
                const Wifi = FakeKindle.WifiStep;
                const paused_again: []const Wifi =
                    &.{ .sync, .radio_off, .radio_on, .radio_off, .radio_on };
                const steps = try FakeKindle.wifi_steps_in(arena.allocator(), r.seen.sets);
                try expect(std.mem.eql(Wifi, steps, paused_again), "not off again after");
                world.device.radio.lag_us = std.time.us_per_hour; // Never, as far as it waits
                const without = try play_on(world, &both);
                const left = try FakeKindle.wifi_steps_in(arena.allocator(), without.seen.sets);
                try expect(std.mem.eql(Wifi, left, paused_again), "left on for nothing");
            }

            const lag_ms = 13 * std.time.ms_per_s;
            /// Agreed to from before Wi-Fi is back till after the look that sees it is, from
            /// Download on: the two settles the taps between take come off.
            const first_ms = lag_ms - 2 * taps.settle_ms - std.time.ms_per_s;
            const moment_ms = 250;
            const moments = 20;

            /// Both books' transfers refused, soon after a look.
            const both_refused = [_]Said{
                downloads.each_way_said[0],
                log_goes_on_after,
                said_at(18, downloads.refused(18, 41) ++ downloads.refused(18, 51)),
            };
        }.run,
    },
};
