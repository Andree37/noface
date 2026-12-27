//! The library's notice that the Kindle's syncs fail or its downloads are stuck
//! (model/sync_notice.zig), from what the Kindle's services say in its system log: when it
//! shows, when it doesn't, and what a tap on it does. A run with nothing wrong, its touches
//! the same, says what the library looks like without it.
const std = @import("std");
const catalog = @import("../../model/catalog.zig");
const sync_notice = @import("../../model/sync_notice.zig");
const platform = @import("../../platform.zig");
const card = @import("../../ui/card.zig");
const draw = @import("../../ui/draw.zig");
const library_ui = @import("../../ui/library.zig");
const style = @import("../../ui/style.zig");
const harness = @import("../harness.zig");
const library = @import("../library.zig");
const kindle = @import("kindle.zig");
const downloads = @import("book_downloads.zig");
const sync_page = @import("sync_page.zig");
const taps = @import("../taps.zig");
const Scenario = harness.Scenario;
const World = harness.World;
const Said = kindle.Said;
const Step = taps.Step;
const expect = harness.expect;
const play_on = harness.play_on;
const said_at = kindle.said_at;
const settle = taps.settle;
const tap_on = taps.tap_on;

const needs = kindle.needs(&.{ .catalog, .store, .radio, .sync_services });

const minute_ms = std.time.ms_per_min;
/// How long after a problem is heard it's said, at the latest: the time it's given to pass,
/// the look that heard it, and the library's next tick.
const said_within_ms = sync_notice.wait_us / std.time.us_per_ms + 2 * minute_ms;
const long_enough = taps.wait(said_within_ms);
/// Heard, but not for long enough to be said.
const too_soon = taps.wait(sync_notice.wait_us / std.time.us_per_ms - minute_ms / 2);

const notice = tap_on(library_ui.place(.problem));
const put_away = tap_on(library_ui.place(.problem_close));
const pager_count = taps.pager_count;
/// In a run without the notice, in place of a tap on it.
const no_tap = tap_on(pager_count);
const next_page = tap_on(library_ui.place(.next));
const previous_page = tap_on(library_ui.place(.prev));
const woken = kindle.locked_and_woken;

/// The book to continue and two pages of books, both full, on the Kindle and in the cloud,
/// their titles' letters hanging under the line.
const full_grids = books: {
    @setEvalBranchQuota(100_000);
    const grids = library_ui.grid_size(true) + library_ui.grid_size(false);
    var books: [1 + grids]catalog.Entry = undefined;
    for (&books, 0..) |*b, i| {
        const name = std.fmt.comptimePrint("Jolly Puppy Page {d:0>2}", .{i});
        b.* = downloads.in_cloud(name[name.len - 2 ..], name);
        if (i % 3 == 2) continue; // One in three stays in the cloud
        b.path = "/mnt/us/documents/" ++ name ++ ".kfx";
        b.availability = .local;
    }
    break :books books;
};

const log_there = said_at(0, kindle.line(0, "powerd[401]", "I def:state::active"));

/// A download failed by the network as it has long been, `at_s` after the first sync.
fn stuck_at(comptime at_s: u32) Said {
    return said_at(at_s, kindle.network_failed(at_s, "43", "5m"));
}
/// All of it through: a download, and the sync's list.
fn well_at(comptime at_s: u32) Said {
    return said_at(at_s, kindle.try_ended(at_s, "COMPLETED", "43", "curl=0,srv=200") ++
        kindle.list_taken_in(at_s));
}
const stuck = [_]Said{ log_there, stuck_at(20) };
const sync_fails = [_]Said{ log_there, kindle.list_failed_at(20) };

/// `full_grids` in the library, its log saying `said`, the services too lately started for
/// noface to restart them.
fn world_of(said: []const Said) World {
    return downloads.library_of(&full_grids, said);
}
/// The same, the services having run for days.
fn old_world_of(said: []const Said) World {
    var world = world_of(said);
    world.device.sync_services = .{};
    return world;
}

/// How long after the first sync a wake's comes, once the first's problem has been said, at
/// the soonest.
const second_wake_s = (said_within_ms + taps.settle_ms) / std.time.ms_per_s;

pub const all = [_]Scenario{
    .{
        .name = "downloads stuck, or syncs failing, are said at the library's foot once they " ++
            "have gone on for minutes, in one refresh, on every page, over no cover or title",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const soon = woken ++ .{too_soon};
                const shown = woken ++ .{long_enough};
                const quiet = try play_on(world_of(&.{}), &shown);
                var world = world_of(&stuck);
                const hiccup = try play_on(world, &soon);
                const quiet_soon = try play_on(world_of(&.{}), &soon);
                try expect(hiccup.screen_hash == quiet_soon.screen_hash, "said at once");
                world.snapshot = .@"sync-notice";
                const said = try play_on(world, &shown);
                try expect(said.looks_right, "the notice looks different");
                try expect(said.updates == quiet.updates + 1, "not one refresh for it");
                const syncs = try play_on(world_of(&sync_fails), &shown);
                try expect(syncs.screen_hash != quiet.screen_hash, "a sync failing isn't said");
                try expect(syncs.screen_hash != said.screen_hash, "the two are said alike");
                var later = world_of(&sync_fails);
                later.snapshot = .@"sync-notice-later-page";
                const on = try play_on(later, &(shown ++ .{ next_page, settle }));
                try expect(on.looks_right, "the notice looks different on a later page");
                // Among the hidden books too
                const hidden = shown ++ library.none_hidden;
                const quiet_hidden = try play_on(world_of(&.{}), &hidden);
                const said_hidden = try play_on(world_of(&stuck), &hidden);
                const told = said_hidden.screen_hash != quiet_hidden.screen_hash;
                try expect(told, "not said over the hidden books");
            }
        }.run,
    },
    .{
        .name = "with all well, or put right by noface's own restart, nothing is said at the " ++
            "library's foot; a restart that didn't help is followed by the notice",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const steps = woken ++ .{long_enough};
                const quiet = try play_on(world_of(&.{}), &steps);
                const well = try play_on(world_of(&.{ log_there, well_at(20) }), &steps);
                try expect(well.screen_hash == quiet.screen_hash, "said with all well");
                try expect(well.updates == quiet.updates, "drawn again with all well");
                const cured = [_]Said{ log_there, kindle.all_failed_at(20), well_at(60) };
                const mended = try play_on(old_world_of(&cured), &steps);
                try expect(mended.seen.sync_services.restarts == 1, "not restarted");
                try expect(mended.screen_hash == quiet.screen_hash, "said though mended");
                try expect(mended.updates == quiet.updates, "drawn again though mended");
                const failing = [_]Said{
                    log_there,
                    kindle.all_failed_at(20),
                    kindle.all_failed_at(60),
                };
                const uncured = try play_on(old_world_of(&failing), &steps);
                try expect(uncured.seen.sync_services.restarts == 1, "not restarted once");
                const unmended = try play_on(world_of(&failing), &steps);
                try expect(uncured.screen_hash == unmended.screen_hash, "not said, or otherwise");
            }
        }.run,
    },
    .{
        .name = "the notice goes while the Kindle's services are restarted and synced after, " ++
            "and is back once that has come to nothing",
        .needs = needs,
        .run = struct {
            fn run() !void {
                // The page opened from the panel, so a run without the notice does the same
                const restarted = woken ++ .{long_enough} ++ sync_page.over_library ++
                    sync_page.restart_and(.restart) ++ .{ sync_page.close, settle };
                const quiet = try play_on(world_of(&.{}), &restarted);
                const mending = try play_on(world_of(&stuck), &restarted);
                try expect(mending.screen_hash == quiet.screen_hash, "said while restarted");
                const after = restarted ++ .{long_enough};
                const quiet_after = try play_on(world_of(&.{}), &after);
                const back = try play_on(world_of(&stuck), &after);
                try expect(back.screen_hash != quiet_after.screen_hash, "never said again");
                try expect(back.updates == quiet_after.updates + 2, "not once gone, once back");
            }
        }.run,
    },
    .{
        .name = "a book coming down for long after a restart, its sync never heard to end, " ++
            "doesn't keep the notice of what the restart didn't mend away",
        .needs = needs,
        .run = struct {
            /// A little more of a book not listed said each minute, till past the end.
            const coming = said: {
                const minutes = 15;
                var said: [minutes]Said = undefined;
                for (&said, 0..) |*s, i| {
                    const at_s = 30 + i * std.time.s_per_min;
                    s.* = said_at(at_s, downloads.progress(at_s, "SENT", i + 1));
                }
                break :said said;
            };

            fn run() !void {
                const restarted = woken ++ .{long_enough} ++ sync_page.over_library ++
                    sync_page.restart_and(.restart) ++ .{ sync_page.close, settle };
                const after = restarted ++ .{long_enough};
                const well = world_of(&(.{log_there} ++ coming));
                const wrong = world_of(&(stuck ++ coming));
                const quiet = try play_on(well, &restarted);
                const mending = try play_on(wrong, &restarted);
                try expect(mending.screen_hash == quiet.screen_hash, "said while restarted");
                const quiet_after = try play_on(well, &after);
                const back = try play_on(wrong, &after);
                try expect(back.screen_hash != quiet_after.screen_hash, "kept away by the book");
            }
        }.run,
    },
    .{
        .name = "the notice put away stays away over pages turned, wakes and the same problem " ++
            "again, and a different problem is said",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const shown = woken ++ .{long_enough};
                const closed = shown ++ .{ put_away, settle };
                const idle = shown ++ .{ no_tap, settle };
                const again_s = second_wake_s + 60;
                const same = sync_fails ++ .{kindle.list_failed_at(again_s)};
                const other = sync_fails ++ .{stuck_at(again_s)};
                const said = try play_on(world_of(&same), &shown);
                const gone = try play_on(world_of(&same), &closed);
                const quiet = try play_on(world_of(&.{}), &idle);
                try expect(gone.screen_hash == quiet.screen_hash, "still there once put away");
                try expect(gone.updates == said.updates + 1, "not one refresh as it went");
                const on = [_]Step{ next_page, settle };
                const turned = try play_on(world_of(&same), &(closed ++ on));
                const quiet_turned = try play_on(world_of(&.{}), &(idle ++ on));
                try expect(turned.screen_hash == quiet_turned.screen_hash, "back on a page turned");
                const later = on ++ .{ previous_page, settle } ++ woken ++ .{long_enough};
                const quiet_later = try play_on(world_of(&.{}), &(idle ++ later));
                const nagged = try play_on(world_of(&same), &(closed ++ later));
                try expect(nagged.screen_hash == quiet_later.screen_hash, "back at the next wake");
                const new = try play_on(world_of(&other), &(closed ++ later));
                try expect(new.screen_hash != quiet_later.screen_hash, "another problem hidden");
            }
        }.run,
    },
    .{
        .name = "the notice goes by itself, in one refresh, once downloads get through; put " ++
            "away, it's back when they're stuck again after all was well",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const well_s = second_wake_s + 40;
                const over = stuck ++ .{well_at(well_s)};
                const again = woken ++ .{taps.wait(minute_ms * 3 / 2)};
                const shown = woken ++ .{long_enough};
                const quiet = try play_on(world_of(&.{}), &(shown ++ again));
                const still = try play_on(world_of(&stuck), &(shown ++ again));
                try expect(still.screen_hash != quiet.screen_hash, "gone, though stuck still");
                const gone = try play_on(world_of(&over), &(shown ++ again));
                try expect(gone.screen_hash == quiet.screen_hash, "there still with all well");
                try expect(gone.updates == still.updates + 1, "not one refresh as it went");
                // Put away, well for a while, then stuck again
                const waits = woken ++ .{ long_enough, long_enough };
                const third_s = well_s + 2 * second_wake_s + 60;
                const relapsed = over ++ .{stuck_at(third_s)};
                const away = shown ++ .{ put_away, settle } ++ waits ++ waits;
                const idle = shown ++ .{ no_tap, settle } ++ waits ++ waits;
                const back = try play_on(world_of(&relapsed), &away);
                const never = try play_on(world_of(&.{}), &idle);
                try expect(back.screen_hash != never.screen_hash, "the next trouble hidden");
                const kept = try play_on(world_of(&over), &away);
                try expect(kept.screen_hash == never.screen_hash, "said with all well");
            }
        }.run,
    },
    .{
        .name = "with no other sync asked, the notice goes once what was wrong works by " ++
            "itself, and never comes if that was before it would have",
        .needs = needs,
        .run = struct {
            /// Past the time the Kindle's log is read for after a sync, which nothing wrong
            /// ends: before the notice, and after.
            const early_s = 200;
            const late_s = 320;

            fn run() !void {
                const later = woken ++ .{ long_enough, long_enough };
                const quiet = try play_on(world_of(&.{}), &later);
                const list_only = struct {
                    fn worked(comptime at_s: u32) Said {
                        return said_at(at_s, kindle.list_taken_in(at_s));
                    }
                };
                const Case = struct {
                    wrong: []const Said,
                    early: []const Said,
                    late: []const Said,
                };
                const cases = [_]Case{
                    .{
                        .wrong = &stuck,
                        .early = &(stuck ++ .{well_at(early_s)}),
                        .late = &(stuck ++ .{well_at(late_s)}),
                    },
                    .{
                        .wrong = &sync_fails,
                        .early = &(sync_fails ++ .{list_only.worked(early_s)}),
                        .late = &(sync_fails ++ .{list_only.worked(late_s)}),
                    },
                };
                for (cases) |case| {
                    const still = try play_on(world_of(case.wrong), &later);
                    try expect(still.screen_hash != quiet.screen_hash, "gone, though wrong still");
                    try expect(still.updates == quiet.updates + 1, "drawn again though the same");
                    const early = try play_on(world_of(case.early), &later);
                    try expect(early.screen_hash == quiet.screen_hash, "said from old news");
                    try expect(early.updates == quiet.updates, "said, though over by then");
                    const late = try play_on(world_of(case.late), &later);
                    try expect(late.screen_hash == quiet.screen_hash, "there still, though over");
                    try expect(late.updates == quiet.updates + 2, "not once come and once gone");
                }
            }
        }.run,
    },
    .{
        .name = "the notice's cross tapped twice at once puts it away and does nothing to the " ++
            "book under it",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const shown = woken ++ .{long_enough};
                // High on its taps, over the last row's place where the screen is short
                const top = draw.bottom_pager.top - style.fingertip;
                const cross = taps.tap(library_ui.place(.problem_close).x, top);
                const once = try play_on(world_of(&stuck), &(shown ++ .{ cross, settle }));
                const twice = shown ++ .{ cross, taps.queued(cross), settle };
                const both = try play_on(world_of(&stuck), &twice);
                try expect(both.screen_hash == once.screen_hash, "the second tap did something");
                try expect(both.updates == once.updates, "drawn for the second tap");
            }
        }.run,
    },
    .{
        .name = "a tap anywhere on the notice opens the page of syncs and downloads, never a " ++
            "book under it, and the library is back with it as the page closes",
        .needs = needs,
        .run = struct {
            const spot = library_ui.place(.problem);

            fn run() !void {
                const shown = woken ++ .{long_enough};
                const page = try play_on(world_of(&stuck), &(shown ++ sync_page.over_library));
                const said = try play_on(world_of(&stuck), &(shown ++ .{
                    no_tap, settle, no_tap, settle,
                }));
                const rows = [_]i32{
                    spot.y,
                    draw.bottom_pager.top - 1,
                    draw.bottom_pager.top - style.fingertip,
                };
                for (rows) |y| {
                    const tapped = shown ++ .{ taps.tap(spot.x, y), settle };
                    const opened = try play_on(world_of(&stuck), &tapped);
                    try expect(opened.screen_hash == page.screen_hash, "not its page");
                    try expect(!opened.opened[0], "a book was opened");
                    const back_steps = tapped ++ .{ sync_page.close, settle };
                    const back = try play_on(world_of(&stuck), &back_steps);
                    try expect(back.screen_hash == said.screen_hash, "not back as it was");
                }
            }
        }.run,
    },
    .{
        .name = "a line the library says once is read before the notice takes its place, and " ++
            "isn't back once the notice is put away",
        .needs = needs,
        .run = struct {
            const by_author = library_ui.list_place(platform.offers, .{ .order = .author }).?;
            const sorted = [_]Step{
                tap_on(library_ui.place(.filter)),
                settle,
                tap_on(library_ui.tab_place(platform.offers, .sort)),
                settle,
                tap_on(by_author),
                settle,
            };

            fn run() !void {
                const lined = woken ++ .{long_enough} ++ sorted;
                const quiet = try play_on(world_of(&.{}), &lined);
                const line = try play_on(world_of(&stuck), &lined);
                try expect(line.library_notices.drawn > 0, "the order wasn't said");
                try expect(line.screen_hash == quiet.screen_hash, "the line wasn't shown first");
                const later = lined ++ .{taps.wait(2 * minute_ms)};
                const quiet_later = try play_on(world_of(&.{}), &later);
                const said = try play_on(world_of(&stuck), &later);
                try expect(said.screen_hash != quiet_later.screen_hash, "the line hid the notice");
                // A page turned there and back says no line
                const there = [_]Step{ next_page, settle, previous_page, settle };
                const plain = try play_on(world_of(&.{}), &(later ++ there));
                const away = try play_on(world_of(&stuck), &(later ++
                    .{ put_away, settle, no_tap, settle }));
                try expect(away.screen_hash == plain.screen_hash, "the line is back");
            }
        }.run,
    },
    .{
        .name = "a download never asked for, as Wi-Fi didn't connect, isn't said at the " ++
            "library's foot: where the notice would be, a tap does nothing",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const in_cloud = 1; // The grid's second book, the third of all
                comptime std.debug.assert(full_grids[1 + in_cloud].availability == .cloud);
                const asked = [_]Step{
                    settle,
                    taps.tap_in(library_ui.book_rect(in_cloud, 0)),
                    settle,
                    taps.card_row(card.download_rows.len, 0),
                    long_enough,
                };
                var world = world_of(&.{});
                world.device.radio.connects = .never;
                const tapped = try play_on(world, &(asked ++ .{ notice, settle }));
                try expect(tapped.seen.store.downloads_asked == 0, "asked without Wi-Fi");
                const left = try play_on(world, &(asked ++ .{ no_tap, settle }));
                try expect(tapped.screen_hash == left.screen_hash, "said as a problem");
            }
        }.run,
    },
    .{
        .name = "the notice isn't drawn under a finger, only once it lifts; nor over a book, " ++
            "where its time goes on",
        .needs = needs,
        .run = struct {
            fn run() !void {
                const rested = woken ++ .{ taps.finger(0, .down, pager_count), long_enough };
                const quiet = try play_on(world_of(&.{}), &rested);
                const under = try play_on(world_of(&stuck), &rested);
                try expect(under.updates == quiet.updates, "drawn under a finger");
                const up = rested ++ .{ taps.finger(0, .up, pager_count), settle };
                const quiet_up = try play_on(world_of(&.{}), &up);
                const lifted = try play_on(world_of(&stuck), &up);
                try expect(lifted.screen_hash != quiet_up.screen_hash, "not drawn as it lifted");
                const hero = taps.tap_in(library_ui.hero_rect(taps.width));
                const reading = woken ++ .{ hero, long_enough };
                var quiet_world = world_of(&.{});
                quiet_world.read_before = .{}; // The book to continue
                var world = world_of(&stuck);
                world.read_before = .{};
                const quiet_book = try play_on(quiet_world, &reading);
                const book = try play_on(world, &reading);
                try expect(book.opened[0], "no book was opened");
                try expect(book.screen_hash == quiet_book.screen_hash, "said over a book");
                const closed = reading ++ .{ taps.top, settle, taps.tool(.home), settle };
                const quiet_home = try play_on(quiet_world, &closed);
                const home = try play_on(world, &closed);
                try expect(home.screen_hash != quiet_home.screen_hash, "not said after it");
            }
        }.run,
    },
};
