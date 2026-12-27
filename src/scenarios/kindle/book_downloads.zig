//! How each book's download is getting on, shown on its tile and its card from what the
//! Kindle's services say in its system log (model/book_downloads.zig): the log here is a
//! scenario's, its lines written so long after a sync is asked for, on waking.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("../../model/catalog.zig");
const platform = @import("../../platform.zig");
const card = @import("../../ui/card.zig");
const library_ui = @import("../../ui/library.zig");
const harness = @import("../harness.zig");
const kindle = @import("kindle.zig");
const taps = @import("../taps.zig");
const Scenario = harness.Scenario;
const World = harness.World;
const Said = kindle.Said;
const Step = taps.Step;
const expect = harness.expect;
const play_on = harness.play_on;
const asked_for = kindle.asked_for;
const line = kindle.line;
const network_failed = kindle.network_failed;
const said_at = kindle.said_at;
const try_ended = kindle.try_ended;
const card_row = taps.card_row;
const settle = taps.settle;
const tap_in = taps.tap_in;

const needs = kindle.needs(&.{ .catalog, .store, .radio, .sync_health });

/// A title longer than a card's line, which cuts it.
const long_title = "A Coming Book with a Title Longer than Any Card Has Room for on One Line, " ++
    "However Wide the Screen, and Then Some More of It";

/// A book the catalog lists in the cloud, its transfers named by "KEY" and "GUID" and
/// `letter`.
pub fn in_cloud(comptime letter: []const u8, comptime title: []const u8) catalog.Entry {
    return .{
        .path = "",
        .title = title,
        .author = "Some Author",
        .percent = 0,
        .last = 0,
        .availability = .cloud,
        .key = "KEY" ++ letter,
        .kind = "PDOC",
        .guid = "GUID" ++ letter,
    };
}

/// Both of book `letter`'s transfers asked for, the second numbered after the first.
pub fn book_asked_for(
    comptime at_s: u32,
    comptime letter: []const u8,
    comptime first: u32,
) []const u8 {
    return asked_for(at_s, "KEY" ++ letter ++ ".tmp_manifest", number(first)) ++
        asked_for(at_s, "GUID" ++ letter ++ ".temp_content", number(first + 1));
}

fn number(comptime n: u32) []const u8 {
    return std.fmt.comptimePrint("{d}", .{n});
}

fn refused(comptime at_s: u32, comptime id: u32) []const u8 {
    return try_ended(at_s, "FAILED", number(id), "curl=0,err=5,srv=403,try=2");
}

/// Both of a book's transfers given up, having waited too long for their turn: no answer
/// carried, which would say the network is well.
fn given_up(comptime at_s: u32, comptime first: u32) []const u8 {
    const fields = "curl=0,err=10,srv=-1,try=0";
    return try_ended(at_s, "FAILED", number(first), fields) ++
        try_ended(at_s, "FAILED", number(first + 1), fields);
}

pub fn progress(comptime at_s: u32, comptime letter: []const u8, comptime percent: u32) []const u8 {
    return line(at_s, "KPPMainApp", "[8642:9024] [KSDKLibraryDownloadState:INFO] " ++
        "Publish Download Progress:DownloadState[KEY" ++ letter ++ "|PDOC] " ++
        "Status:IN_PROGRESS Percent:" ++ number(percent) ++ " File Location: ");
}

pub fn all_down(comptime at_s: u32, comptime letter: []const u8) []const u8 {
    return line(at_s, "KPPMainApp", "[8642:9024] [KSDKLibraryDownloadState:INFO] " ++
        "Publish Download Progress:DownloadState[KEY" ++ letter ++ "|PDOC] " ++
        "Status:COMPLETED Percent:98 File Location: ");
}

/// The library listing `books`, its log saying `said`, the Kindle's sync services started
/// too lately for noface to restart them.
pub fn library_of(books: []const catalog.Entry, said: []const Said) World {
    return .{
        .library = true,
        .device = .{
            .catalog = .{ .books = books },
            .sync_health = .{ .said = said },
            .sync_services = .{ .running_s = std.time.s_per_hour },
        },
    };
}

/// The grid's first book, of a library sorted by title where none was opened.
const first_book = tap_in(library_ui.book_rect(0, 0));
/// The library woken, a sync asked for, and the book in the cloud asked for: tapped, and
/// Download on the card that asks.
const book_tapped = kindle.locked_and_woken ++ [_]Step{
    first_book,
    settle,
    card_row(card.download_rows.len, 0),
    settle,
};
/// Till all said in the first half minute after the sync is read, and shown; and till
/// what's said in the half minute after is.
const half_a_minute = taps.wait(30 * std.time.ms_per_s);

/// A book each way a download can be, in the order of their titles.
pub const each_way = [_]catalog.Entry{
    in_cloud("A", long_title),
    in_cloud("B", "Broken Book"),
    in_cloud("C", "Crossing Book"),
    in_cloud("D", "Distant Book"),
};
pub const each_way_said = [_]Said{
    said_at(10, book_asked_for(10, "A", 41) ++ book_asked_for(10, "B", 51) ++
        book_asked_for(10, "C", 61)),
    said_at(20, network_failed(20, "41", "5m") ++ refused(20, 51) ++ progress(20, "C", 1)),
};
/// The rows of a card for a book that can be asked for again: Download, Mark as read and
/// Hide.
const again_rows = 3;

/// The look after `sync_fails_s` hears the sync's failure and begins the services' restart,
/// over in a second or so: Download is tapped within it, `asked_again_ms` after the sync
/// was asked, and the book's failure said again after that, before the restart is over.
/// Something is said just before a look, `fresh_s` after the sync, as a Kindle's log goes
/// on, so the two clocks are told apart to the second.
const sync_fails_s = 16;
const restart_begins_us = 4 * platform.sync_health.look_us;
const asked_again_ms = 19_600;
const failed_again_s = 20;
const fresh_s = 14;
comptime {
    assert(sync_fails_s * std.time.us_per_s < restart_begins_us);
    assert(asked_again_ms * std.time.us_per_ms > restart_begins_us);
    assert(asked_again_ms < failed_again_s * std.time.ms_per_s);
}
/// The card offering the book again opened once its first failure is shown.
const card_opened_ms = 15_000;

const one_book = [_]catalog.Entry{in_cloud("A", "Awaited Book")};
/// The same, landed.
const one_landed = landed: {
    var book = one_book[0];
    book.path = "/mnt/us/documents/Awaited Book.kfx";
    book.availability = .local;
    break :landed [_]catalog.Entry{book};
};
/// Asked for and failed by the network, tried again in five minutes.
const one_waiting = [_]Said{
    said_at(15, book_asked_for(15, "A", 41)),
    said_at(20, network_failed(20, "41", "5m")),
};

pub const all = [_]Scenario{
    .{
        .name = "each book not here is badged as its download is getting on, as the Kindle " ++
            "says, all of them drawn once, and a tap on one says more of it",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const shown = kindle.locked_and_woken ++ [_]Step{half_a_minute};
                var world = library_of(&each_way, &each_way_said);
                const quiet = try play_on(library_of(&each_way, &.{}), &shown);
                world.snapshot = .downloads;
                const badged = try play_on(world, &shown);
                try expect(badged.looks_right, "the books being downloaded look different");
                try expect(badged.updates == quiet.updates + 1, "not one refresh for them all");
                world.snapshot = .@"download-waiting";
                const waiting = try play_on(world, &(shown ++ [_]Step{ first_book, settle }));
                try expect(waiting.looks_right, "the card of a book waiting looks different");
                world.snapshot = .@"download-failed";
                const second_book = tap_in(library_ui.book_rect(1, 0));
                const failed_tapped = shown ++ [_]Step{ second_book, settle };
                const failed = try play_on(world, &failed_tapped);
                try expect(failed.looks_right, "the card of a book that failed looks different");
                try expect(failed.seen.store.downloads_asked == 0, "asked for again at the tap");
            }
        }.run,
    },
    .{
        .name = "a book tapped and asked for waits, as the Kindle can't reach the store, and " ++
            "once it has landed is a book like any other",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const seen = book_tapped ++ [_]Step{half_a_minute};
                const asked = try play_on(library_of(&one_book, &.{}), &seen);
                try expect(asked.seen.store.downloads_asked == 1, "the book wasn't asked for");
                var world = library_of(&one_book, &one_waiting);
                const waiting = try play_on(world, &seen);
                try expect(waiting.screen_hash != asked.screen_hash, "it isn't shown waiting");
                // Landed, as the library finds once woken again, the catalog's word taken
                // over the log's, which last said it was waiting
                const landed = seen ++ kindle.locked_and_woken;
                const landed_s = 30;
                world.device.catalog.later = .{
                    .after_sync_us = landed_s * std.time.us_per_s,
                    .books = &one_landed,
                };
                const here = try play_on(world, &landed);
                const there = library_of(&one_landed, &.{});
                const always = try play_on(there, &(kindle.locked_and_woken ++
                    [_]Step{half_a_minute} ++ kindle.locked_and_woken));
                try expect(here.screen_hash == always.screen_hash, "not shown as a book here");
            }
        }.run,
    },
    .{
        .name = "a book that couldn't be downloaded is asked for again from its card, and " ++
            "what failed before is no longer said of it",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const failing = [_]Said{
                    said_at(10, book_asked_for(10, "A", 41)),
                    said_at(15, refused(15, 41)),
                };
                const failed_tapped = kindle.locked_and_woken ++ [_]Step{
                    half_a_minute,
                    first_book,
                    settle,
                };
                const again = failed_tapped ++ [_]Step{ card_row(again_rows, 0), settle };
                const r = try play_on(library_of(&one_book, &failing), &again);
                try expect(r.seen.store.downloads_asked == 1, "it wasn't asked for again");
                try expect(!r.opened[0], "a book not here was opened");
                // Shown downloading, as one asked for with nothing heard of it
                const quiet = library_of(&one_book, &.{});
                const never_failed = try play_on(quiet, &(kindle.locked_and_woken ++ [_]Step{
                    half_a_minute,
                    first_book,
                    settle,
                    card_row(card.download_rows.len, 0),
                    settle,
                }));
                try expect(r.screen_hash == never_failed.screen_hash, "still shown as failed");
                // Then waiting, by its new transfers
                const waits = failing ++ [_]Said{
                    said_at(50, book_asked_for(50, "A", 43)),
                    said_at(55, network_failed(55, "44", "5m")),
                };
                const then = again ++ [_]Step{half_a_minute};
                const failed_twice = failing ++ [_]Said{
                    said_at(50, book_asked_for(50, "A", 43)),
                    said_at(55, refused(55, 44)),
                };
                const waiting = try play_on(library_of(&one_book, &waits), &then);
                const failed = try play_on(library_of(&one_book, &failed_twice), &then);
                const nothing_new = try play_on(library_of(&one_book, &failing), &then);
                try expect(waiting.screen_hash != nothing_new.screen_hash, "not shown waiting");
                try expect(failed.screen_hash != nothing_new.screen_hash, "not shown as failed");
                try expect(waiting.screen_hash != failed.screen_hash, "waiting shown as failed");
            }
        }.run,
    },
    .{
        .name = "a book asked for again while the Kindle's sync services are restarted isn't " ++
            "shown as failed for what they say of it before the store is asked",
        .needs = needs.unionWith(kindle.needs(&.{.sync_services})),
        .run = struct {
            fn run() !void {
                const failing = [_]Said{
                    said_at(10, book_asked_for(10, "A", 41)),
                    said_at(12, given_up(12, 41)),
                    said_at(fresh_s, line(fresh_s, "powerd[401]", "I def:state::active")),
                    kindle.all_failed_at(sync_fails_s),
                };
                // Its failure said again, as the Kindle does, once the restart is under way
                const said_twice = failing ++ [_]Said{
                    said_at(failed_again_s, given_up(failed_again_s, 41)),
                };
                const again = kindle.locked_and_woken ++ [_]Step{
                    taps.wait(card_opened_ms - taps.settle_ms),
                    first_book,
                    taps.wait(asked_again_ms - card_opened_ms),
                    card_row(again_rows, 0),
                    half_a_minute,
                };
                var world = library_of(&one_book, &said_twice);
                const at_once = try play_on(world, &again);
                try expect(at_once.seen.sync_services.restarts == 0, "restarted, though young");
                world.device.sync_services = .{ .restart = .unanswered }; // As long as it can take
                const held = try play_on(world, &again);
                try expect(held.seen.sync_services.restarts == 1, "not restarted");
                const meanwhile = held.seen.sync_services.download_meanwhile;
                try expect(!meanwhile, "asked of services being restarted");
                try expect(held.seen.store.downloads_asked == 1, "not asked for once");
                world.device.sync_health.said = &failing;
                const once = try play_on(world, &again);
                try expect(held.screen_hash == once.screen_hash, "shown as failed again");
                // Asked at once, the same words are news
                try expect(held.screen_hash != at_once.screen_hash, "never shown as failed");
            }
        }.run,
    },
    .{
        .name = "a book asked for is shown downloading at once, for the time a download is " ++
            "given, its card saying when it was asked for; then, with nothing heard of it, " ++
            "it's in the cloud, its card saying so and offering it again",
        .needs = needs,
        .run = struct {
            fn run() !void {
                // Others wait: nothing that says this one does
                const others = [_]Said{
                    said_at(10, book_asked_for(10, "Z", 41)),
                    said_at(20, network_failed(20, "41", "10m")),
                };
                var world = library_of(&one_book, &others);
                const seen = book_tapped ++ [_]Step{half_a_minute};
                const tapped = try play_on(world, &book_tapped);
                const never = kindle.locked_and_woken ++ [_]Step{ first_book, settle } ++
                    [_]Step{ card_row(card.download_rows.len, 1), settle };
                const not_now = try play_on(world, &never);
                try expect(tapped.screen_hash != not_now.screen_hash, "nothing shown at once");
                const kept = try play_on(world, &seen);
                try expect(kept.screen_hash == tapped.screen_hash, "its tile says it of others");
                try expect(kept.updates == tapped.updates, "drawn again with nothing new");
                world.snapshot = .@"download-tapped";
                const card_steps = [_]Step{ first_book, settle };
                const coming = try play_on(world, &(seen ++ card_steps));
                try expect(coming.looks_right, "the card of a book just asked for differs");
                // Its time over, with nothing heard
                world.snapshot = null;
                const past = [_]Step{taps.past_sync_downloads};
                const quiet = try play_on(world, &(seen ++ past));
                const cloud = try play_on(world, &(never ++ [_]Step{half_a_minute} ++ past));
                try expect(quiet.screen_hash == cloud.screen_hash, "still shown downloading");
                world.snapshot = .@"download-asked";
                const asked_steps = seen ++ past ++ card_steps;
                const asked = try play_on(world, &asked_steps);
                try expect(asked.looks_right, "the card of a book asked for looks different");
                world.snapshot = null;
                const again = try play_on(world, &(asked_steps ++ [_]Step{
                    card_row(again_rows, 0),
                    settle,
                }));
                try expect(again.seen.store.downloads_asked == 2, "it can't be asked for again");
            }
        }.run,
    },
    .{
        .name = "a book last heard of as waiting is in the cloud again once its next try is " ++
            "long past, nothing read since, and a tap asks whether to download it",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const brought = [_]Said{
                    said_at(10, book_asked_for(10, "A", 41)),
                    said_at(20, network_failed(20, "41", "5m")),
                };
                const world = library_of(&one_book, &brought);
                const quiet = library_of(&one_book, &.{});
                // The watch over, its next try still to come: waiting, as the Kindle said
                const four_minutes = taps.wait(4 * std.time.ms_per_min);
                const watched = kindle.locked_and_woken ++ [_]Step{four_minutes};
                const still = try play_on(world, &watched);
                const cloud = try play_on(quiet, &watched);
                try expect(still.screen_hash != cloud.screen_hash, "not shown waiting till then");
                const long_after = watched ++ [_]Step{taps.wait(6 * std.time.ms_per_min)};
                const stale = try play_on(world, &long_after);
                const never = try play_on(quiet, &long_after);
                try expect(stale.screen_hash == never.screen_hash, "still shown waiting");
                const asked = try play_on(world, &(long_after ++ [_]Step{
                    first_book,
                    settle,
                    card_row(card.download_rows.len, 0),
                    settle,
                }));
                try expect(asked.seen.store.downloads_asked == 1, "it wasn't asked for");
            }
        }.run,
    },
    .{
        .name = "a download asked for without Wi-Fi is never asked of the store: shown coming " ++
            "while Wi-Fi is given its time to connect, then as failed for want of it, its " ++
            "card saying so and offering it again; airplane mode is left on",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const tapped = [_]Step{
                    settle,
                    first_book,
                    settle,
                    card_row(card.download_rows.len, 0),
                    settle,
                };
                const card_steps = [_]Step{ first_book, settle };
                const radios = [_]@FieldType(World.Device, "radio"){
                    .{ .connects = .never },
                    .{ .off = true }, // The reader's airplane mode
                };
                for (radios) |radio| {
                    var world = library_of(&one_book, &.{});
                    world.device.radio = radio;
                    const waiting = try play_on(world, &tapped);
                    const given_up_on = tapped ++ [_]Step{half_a_minute};
                    const failed = try play_on(world, &given_up_on);
                    try expect(failed.screen_hash != waiting.screen_hash, "still shown coming");
                    try expect(failed.seen.radio.off_at_end == radio.off, "airplane mode switched");
                    world.snapshot = .@"download-unconnected";
                    const said = try play_on(world, &(given_up_on ++ card_steps));
                    try expect(said.looks_right, "the card of a book never asked for differs");
                    try expect(said.seen.store.downloads_asked == 0, "the store was asked");
                }
                // Connected in time, it's asked for then, once
                var world = library_of(&one_book, &.{});
                world.device.radio.connects = .after_a_while;
                const in_time = try play_on(world, &(tapped ++ [_]Step{half_a_minute}));
                try expect(in_time.seen.store.downloads_asked == 1, "not asked for once");
                try expect(in_time.seen.store.asked_unconnected == 0, "asked unconnected");
            }
        }.run,
    },
};
