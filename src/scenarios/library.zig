//! The library: opening a book, searching, series, stats, and finishing one.
const std = @import("std");
const assert = std.debug.assert;
const library_ui = @import("../ui/library.zig");
const card = @import("../ui/card.zig");
const pin_pad = @import("../ui/pin_pad.zig");
const more = @import("../screens/reader/more.zig");
const search_sheet = @import("../ui/search_sheet.zig");
const harness = @import("harness.zig");
const World = harness.World;
const offers_model = @import("../model/offers.zig");
const Feature = offers_model.Feature;
const Scenario = harness.Scenario;
const expect = harness.expect;
const play_on = harness.play_on;
const taps = @import("taps.zig");
const backspace = taps.backspace;
const book_series = taps.book_series;
const card_row = taps.card_row;
const hold_in = taps.hold_in;
const lift = taps.lift;
const above_sheet = taps.above_sheet;
const list_back_to_library = taps.list_back_to_library;
const page_middle = taps.page_middle;
const tap_in = taps.tap_in;
const tap_on = taps.tap_on;
const tool = taps.tool;
const top = taps.top;
const forward = taps.forward;
const Step = taps.Step;
const typed = taps.typed;
const hold = taps.hold;
const keyboard = @import("../ui/keyboard.zig");
const menu = @import("../ui/menu.zig");
const goto_ui = @import("../ui/goto.zig");
const sources_ui = @import("../ui/sources.zig");
const stats_ui = @import("../ui/stats.zig");
const wait = taps.wait;
const library_screen = @import("../screens/library.zig");
const panel = @import("../screens/panel.zig");
const catalog = @import("../model/catalog.zig");
const platform = @import("../platform.zig");
const lock_it = taps.lock_it;
const lock_shown = taps.lock_shown;
const wake = taps.wake;
const state = @import("../sys/state.zig");
const file = @import("../sys/file.zig");
const path_in = @import("../base/path.zig").path_in;
const hidden_list = @import("../model/hidden.zig");
const woken_at_once = taps.woken_at_once;

/// A wait past the library's idle tick, its clock's, by `taps.settle_ms`: the pages
/// either side are looked at again on it.
const minute_on_ms = library_screen.idle_tick_us / std.time.us_per_ms + taps.settle_ms;

/// The minutes a library is left alone for, each a new one on its clock.
const idle_minutes = 3;
const settle = taps.settle;
const width = taps.width;
const queued = taps.queued;
const swipe = taps.swipe;

/// What a book in the cloud needs of the device: its list, and a store it's kept in.
const cloud_needs: std.EnumSet(Feature) = .initMany(&.{ .catalog, .store });

/// The filter's button, which drops the list of what to show and how to sort.
const filter_button = tap_on(library_ui.place(.filter));

/// Filter `f`'s row in the list the filter's button drops: tapped only in a scenario
/// that needs what the family must offer for it (`library_ui.filters_offered`).
fn filter_row(f: catalog.Filter) Step {
    const choice: library_ui.Choice = .{ .filter = f };
    const offered = library_ui.list_place(platform.offers, choice) orelse unreachable;
    return tap_on(offered);
}

/// The list's Sort by tab, which shows the orders in place of the filters.
const sort_tab = tap_on(library_ui.tab_place(platform.offers, .sort));

/// Order `o`'s row in the list the filter's button drops, its Sort by tab shown: every
/// one is offered.
fn sort_row(o: catalog.Order) Step {
    const choice: library_ui.Choice = .{ .order = o };
    const p = library_ui.list_place(platform.offers, choice) orelse unreachable;
    return tap_on(p);
}

/// On the card of the reader's own book, held in the grid: its first row, and its last,
/// which hides it, or shows it again among the hidden books.
const mark_as_read = card_row(3, 0);
const hide_from_library = card_row(3, 2);
const unhide = card_row(3, 2);
/// On a web article's card, held in the grid: its last row.
const delete_article = card_row(3, 2);
/// On the card asking whether to hide a book: its first row.
const hide_it = card_row(2, 0);
/// On the card asking whether to download a cloud book: its first row.
const download_it = card_row(card.download_rows.len, 0);
/// On the card offering the next of a series, Up next: its first row.
const read_it_now = card_row(1, 0);
/// In the ⋮ menu of a book open.
const mark_finished = tap_on(more.place(.finished));
/// The grid's first book: with `cloud`, the one in the cloud; among the hidden, the first.
const first_in_grid = library_ui.book_rect(0, 0);

/// The book to continue, the test book on the device, hidden from its card (from its
/// dots), then the hidden books asked for from the filters' list: their PIN's sheet.
fn to_hidden() [7 + to_pin_steps]Step {
    return [_]Step{
        settle,
        tap_on(library_ui.place(.hero_dots)),
        settle,
        hide_from_library,
        settle,
        hide_it,
        settle,
    } ++ to_pin();
}

/// The hidden books asked for from the filters' list: their PIN's sheet.
fn to_pin() [to_pin_steps]Step {
    return .{ filter_button, settle, filter_row(.hidden), settle };
}
const to_pin_steps = 4;

/// Taps on the PIN's pad typing `digits`.
fn pin_typed(comptime digits: []const u8) [digits.len]Step {
    var steps: [digits.len]Step = undefined;
    for (digits, &steps) |char, *step| {
        assert(std.ascii.isDigit(char));
        step.* = tap_on(pin_pad.place(.{ .digit = char - '0' }));
    }
    return steps;
}

/// `to_hidden`, then "1234" chosen as their PIN, typed twice: the hidden books shown.
fn unlocked() [7 + to_pin_steps + pin_chosen.len]Step {
    return to_hidden() ++ pin_chosen;
}
const pin_chosen = pin_typed("1234") ++ [_]Step{settle} ++ pin_typed("1234") ++ [_]Step{settle};
/// The hidden books shown, none hidden and no PIN chosen before.
pub const none_hidden = to_pin() ++ pin_chosen;

/// A device whose catalog lists one book in the cloud, not on it.
const cloud: World.Device = .{ .catalog = .{ .books = &.{.{
    .path = "",
    .title = "Away Book",
    .author = "Some Author",
    .percent = 0,
    .last = 0,
    .availability = .cloud,
    .key = "KEYAWAY",
    .kind = "PDOC",
    .guid = "g",
}} } };

/// A device whose catalog lists a book coming down, one in the cloud, two being read and one
/// finished: every badge of a cover in the grid, each over an author or title crossing it.
const coming: World.Device = .{
    .catalog = .{
        .books = &.{
            .{
                .path = "/mnt/us/documents/Kept Book -- Some Author -- Beacon Saga #2.kfx",
                .title = "Beacon Almanac of the Lighthouse Keeper's Long Quiet Watch",
                .author = long_author,
                .percent = 100,
                .last = 0,
                .finished = true,
                .key = "KEYKEPT",
                .kind = "PDOC",
                .guid = "k",
            },
            .{
                .path = "",
                .title = "Yonder Book",
                .author = long_author,
                .percent = 0,
                .last = 0,
                .availability = .cloud,
                .key = "KEYAWAY",
                .kind = "PDOC",
                .guid = "g",
            },
            .{
                .path = "/mnt/us/documents/Coming Book.kfx",
                .title = "Coming Book",
                .author = long_author,
                .percent = 0,
                .last = 0,
                .availability = .downloading,
                .key = "KEYCOMING",
                .kind = "PDOC",
                .guid = "h",
            },
            .{
                .path = "/mnt/us/documents/Started Book.kfx",
                .title = "Started Book",
                .author = long_author,
                .percent = 30,
                .last = 5,
                .key = "KEYSTARTED",
                .kind = "PDOC",
                .guid = "i",
            },
            .{
                .path = "/mnt/us/documents/Going Book.kfx",
                .title = "Going Book",
                .author = long_author,
                .percent = 60,
                .last = 9,
                .key = "KEYGOING",
                .kind = "PDOC",
                .guid = "j",
            },
        },
    },
};

/// An author's name wider than a cover, which a cover set in type cuts at its side.
const long_author = "Someone With A Rather Long Name";

/// The hero, a first page of the library full under it, a second full, and one over.
const paged_books = names: {
    var list: [harness.three_pages_books][]const u8 = undefined;
    for (&list, 0..) |*name, i| {
        name.* = std.fmt.comptimePrint("Paged {d:0>2}.epub", .{i});
    }
    const named = list;
    break :names named;
};

pub const all = [_]Scenario{
    .{
        .name = "a tap on a book in the cloud asks first whether to download it, and its " ++
            "Download asks the store for it, as the sheet's Download does",
        .needs = cloud_needs,
        .run = struct {
            fn run() !void {
                const asked_steps = [_]Step{
                    settle,
                    tap_in(first_in_grid),
                    settle,
                };
                const asking: World = .{
                    .library = true,
                    .device = cloud,
                    .snapshot = .@"download-ask",
                };
                const asked = try play_on(asking, &asked_steps);
                try expect(asked.looks_right, "the card asking to download looks different");
                try expect(asked.seen.store.downloads_asked == 0, "it was asked for at the tap");
                const r = try play_on(.{ .library = true, .device = cloud }, &(asked_steps ++
                    [_]Step{
                        download_it,
                        settle,
                    }));
                try expect(r.seen.store.downloads_asked == 1, "Download didn't ask for the book");
                try expect(!r.opened[0], "a book not here was opened");
            }
        }.run,
    },
    .{
        .name = "Not now on the card a tap on a book in the cloud opens, a tap above it, " ++
            "or a lock and wake, each leaves the book in the cloud, the library as it was",
        .needs = cloud_needs,
        .run = struct {
            fn run() !void {
                const shown: World = .{ .library = true, .device = cloud };
                const before = try play_on(shown, &.{settle});
                const asked = [_]Step{
                    settle,
                    tap_in(first_in_grid),
                    settle,
                };
                const not_now = [_]Step{ card_row(card.download_rows.len, 1), settle };
                const above = [_]Step{ above_sheet, settle };
                const locked = [_]Step{ lock_it, lock_shown, wake, settle };
                inline for (.{ not_now, above, locked }) |way_out| {
                    const r = try play_on(shown, &(asked ++ way_out));
                    try expect(r.seen.store.downloads_asked == 0, "the book was asked for");
                    try expect(r.screen_hash == before.screen_hash, "the library wasn't as it was");
                    try expect(!r.opened[0], "a book not here was opened");
                }
            }
        }.run,
    },
    .{
        .name = "a book coming down is badged as downloading where it was, its title under " ++
            "it, and a tap on it opens its card, which says it's downloading and asks nothing",
        .needs = cloud_needs,
        .run = struct {
            fn run() !void {
                const shown: World = .{
                    .library = true,
                    .device = coming,
                    .snapshot = .downloading,
                };
                const badged = try play_on(shown, &.{settle});
                try expect(badged.looks_right, "a book coming down looks different");
                const tapped: World = .{
                    .library = true,
                    .device = coming,
                    .snapshot = .@"download-coming",
                };
                const third_in_grid = library_ui.book_rect(2, 0);
                const r = try play_on(tapped, &.{
                    settle,
                    tap_in(third_in_grid),
                    settle,
                });
                try expect(r.looks_right, "a book coming down's card looks different");
                try expect(r.seen.store.downloads_asked == 0, "a book coming was asked for again");
                try expect(!r.opened[0], "a book not here yet was opened");
            }
        }.run,
    },
    .{
        .name = "a book in the cloud is hidden from its card, which asks first and says " ++
            "deleting it is the device's own screens', and the library no longer lists it",
        .needs = cloud_needs,
        .run = struct {
            fn run() !void {
                const asked_steps = [_]Step{
                    settle,
                    hold_in(first_in_grid),
                    lift,
                    settle,
                    hide_from_library,
                    settle,
                };
                const asking: World = .{ .library = true, .device = cloud, .snapshot = .hide };
                const asked = try play_on(asking, &asked_steps);
                try expect(asked.looks_right, "the question to hide looks different");
                try expect(asked.hidden == 0, "it was hidden before it was asked");
                const hiding: World = .{ .library = true, .device = cloud };
                const hidden = try play_on(hiding, &(asked_steps ++ [_]Step{
                    hide_it,
                    settle,
                }));
                try expect(hidden.hidden == 1, "the book wasn't hidden");
            }
        }.run,
    },
    .{
        .name = "the filter's button drops the list of the filters the family offers and " ++
            "the orders, those in use marked; a tap off it closes it, one on Unread shows " ++
            "those, and one on Author sorts by it, marked when the list drops again",
        .run = struct {
            fn run() !void {
                const open_list = [_]Step{ settle, filter_button, settle };
                const listed = try play_on(.{ .library = true, .snapshot = .filters }, &open_list);
                try expect(listed.looks_right, "the filters' list looks different");
                const plain = try play_on(.{ .library = true }, &.{settle});
                const closed = try play_on(.{ .library = true }, &(open_list ++ [_]Step{
                    tap_on(library_ui.place(.hero)),
                    settle,
                }));
                try expect(closed.screen_hash == plain.screen_hash, "the list left a mark");
                const unread = try play_on(.{ .library = true }, &(open_list ++ [_]Step{
                    filter_row(.unread),
                    settle,
                }));
                try expect(unread.screen_hash != plain.screen_hash, "Unread wasn't shown");
                const orders = open_list ++ [_]Step{ sort_tab, settle };
                const sorts = try play_on(.{ .library = true }, &orders);
                try expect(sorts.screen_hash != listed.screen_hash, "the orders didn't show");
                const by_author = orders ++ [_]Step{ sort_row(.author), settle };
                const sorted = try play_on(.{ .library = true }, &by_author);
                try expect(sorted.screen_hash != plain.screen_hash, "Author wasn't said");
                const again = try play_on(.{ .library = true }, &(by_author ++ orders));
                try expect(again.screen_hash != sorts.screen_hash, "Author wasn't marked");
                const articles_world: World = .{ .library = true, .snapshot = .articles };
                const articles = try play_on(articles_world, &(open_list ++ [_]Step{
                    filter_row(.articles),
                    settle,
                }));
                try expect(articles.looks_right, "the Articles' heading looks different");
            }
        }.run,
    },
    .{
        .name = "a book on the device is hidden from its card; the hidden books ask for a " ++
            "PIN, chosen on the first visit and typed twice, show on their own under a " ++
            "heading, open from there, and one is shown in the library again",
        .run = struct {
            fn run() !void {
                const asking: World = .{ .library = true, .snapshot = .pin };
                const asked = try play_on(asking, &to_hidden());
                try expect(asked.looks_right, "the PIN sheet looks different");
                try expect(asked.hidden == 1, "the book wasn't hidden");
                const listing: World = .{ .library = true, .snapshot = .@"hidden-books" };
                const listed = try play_on(listing, &unlocked());
                try expect(listed.looks_right, "the hidden books look different");
                const differ = try play_on(.{ .library = true }, &(to_hidden() ++
                    pin_typed("1234") ++ [_]Step{settle} ++ pin_typed("4321") ++ [_]Step{settle}));
                try expect(differ.screen_hash != listed.screen_hash, "a PIN unsure was taken");
                const delete = tap_on(pin_pad.place(.delete));
                const mended = try play_on(listing, &(to_hidden() ++ pin_typed("19") ++
                    [_]Step{delete} ++ pin_typed("234") ++ [_]Step{settle} ++
                    pin_typed("1234") ++ [_]Step{settle}));
                try expect(mended.looks_right, "a digit deleted was kept");
                const read = unlocked() ++ [_]Step{
                    tap_in(library_ui.book_rect(0, 0)),
                    settle,
                    top,
                    tool(.home),
                    settle,
                };
                const back = try play_on(.{ .library = true }, &read);
                try expect(back.opened[0], "the hidden book didn't open");
                const to_all = [_]Step{ filter_button, settle, filter_row(.all), settle };
                const every = try play_on(.{ .library = true }, &(read ++ to_all));
                try expect(back.screen_hash != every.screen_hash, "back behind their PIN");
                const shown = try play_on(.{ .library = true }, &(unlocked() ++ [_]Step{
                    hold_in(first_in_grid),
                    lift,
                    settle,
                    unhide,
                    settle,
                }));
                try expect(shown.hidden == 0, "the book wasn't shown again");
            }
        }.run,
    },
    .{
        .name = "another filter, a search and locking, under a book opened from them too, " ++
            "each put the hidden books behind their PIN again; a wrong PIN is tried again, " ++
            "and the right one shows them",
        .run = struct {
            /// A lock and its wake told at once, a sheet open over the hidden books: the sheet
            /// closed, and every book shown (`every`), none of the hidden, by one redraw.
            fn woken_at_once_relocks(world: World, every: u64) !void {
                const sheet_open = unlocked() ++ [_]Step{ filter_button, settle };
                const before = try play_on(world, &sheet_open);
                const at_once = [_]Step{ lock_it, woken_at_once, settle };
                const woke = try play_on(world, &(sheet_open ++ at_once));
                try expect(woke.screen_hash == every, "they showed past a wake");
                try expect(woke.updates == before.updates + 1, "not drawn again once");
                var slow_panel = world;
                slow_panel.panel_takes_time = true;
                const quick = try play_on(slow_panel, &[_]Step{ lock_it, wake, settle });
                try expect(quick.woke_ms_max.? < taps.woke_shown_ms_max, "the wake waited");
            }

            fn run() !void {
                const world: World = .{ .library = true };
                const listed = try play_on(world, &unlocked());
                const to_all = [_]Step{ filter_button, settle, filter_row(.all), settle };
                const relocked = unlocked() ++ to_all;
                const every = try play_on(world, &relocked);
                try expect(every.hidden == 1, "the book wasn't hidden still");
                const asked = try play_on(world, &(relocked ++ to_pin()));
                try expect(asked.screen_hash != listed.screen_hash, "shown without the PIN");
                const wrong = try play_on(world, &(relocked ++ to_pin() ++ pin_typed("9999") ++
                    [_]Step{settle}));
                try expect(wrong.screen_hash != listed.screen_hash, "a wrong PIN showed them");
                const right = try play_on(world, &(relocked ++ to_pin() ++ pin_typed("9999") ++
                    [_]Step{settle} ++ pin_typed("1234") ++ [_]Step{settle}));
                try expect(right.screen_hash == listed.screen_hash, "the right PIN didn't");
                const locked = [_]Step{ lock_it, lock_shown, wake, settle };
                const woken = try play_on(world, &(unlocked() ++ locked));
                try expect(woken.screen_hash == every.screen_hash, "they showed past a lock");
                try woken_at_once_relocks(world, every.screen_hash);
                const first_book = tap_in(library_ui.book_rect(0, 0));
                const book_open = unlocked() ++ [_]Step{ first_book, settle };
                const read = try play_on(world, &book_open);
                const asked_awake = try play_on(world, &(book_open ++ locked));
                const page_hidden = asked_awake.screen_hash != read.screen_hash;
                try expect(page_hidden, "its page showed on waking");
                const pin_right = book_open ++ locked ++ pin_typed("1234") ++ [_]Step{settle};
                const page_again = try play_on(world, &pin_right);
                try expect(page_again.screen_hash != asked_awake.screen_hash, "the PIN stayed");
                try expect(page_again.screen_hash != every.screen_hash, "the book closed");
                const closed = pin_right ++ [_]Step{ top, tool(.home), settle };
                const read_locked = try play_on(world, &closed);
                try expect(read_locked.opened[0], "the hidden book didn't open");
                const after_book = read_locked.screen_hash == every.screen_hash;
                try expect(after_book, "they showed past a lock under a book");
                const twice = book_open ++ locked ++ locked ++ pin_typed("1234") ++ [_]Step{settle};
                const page_twice = try play_on(world, &twice);
                try expect(page_twice.screen_hash == page_again.screen_hash, "the pad came back");
                const cancel = tap_on(pin_pad.place(.cancel));
                const cancelled = book_open ++ locked ++ [_]Step{ cancel, settle };
                const left = try play_on(world, &cancelled);
                try expect(left.screen_hash == every.screen_hash, "cancelling kept the book open");
                const asleep = [_]Step{ lock_it, lock_shown };
                const lock_listed = try play_on(world, &(unlocked() ++ asleep));
                const lock_read = try play_on(world, &(unlocked() ++ [_]Step{
                    tap_in(library_ui.book_rect(0, 0)),
                    settle,
                } ++ asleep));
                const no_book = lock_read.screen_hash == lock_listed.screen_hash;
                try expect(no_book, "a hidden book showed on the lock under it");
                const searched = try play_on(world, &(unlocked() ++ [_]Step{
                    tap_on(library_ui.place(.search)),
                    settle,
                    tap_on(search_sheet.place_cancel()),
                    settle,
                }));
                try expect(searched.screen_hash == every.screen_hash, "they showed past a search");
            }
        }.run,
    },
    .{
        .name = "every key typed in the library's search shows, a space at the end too",
        .run = struct {
            fn run() !void {
                const search_books = tap_on(library_ui.place(.search));
                const word = try play_on(.{ .library = true }, &(.{search_books} ++ typed("o")));
                const spaced = try play_on(.{ .library = true }, &(.{search_books} ++ typed("o ")));
                try expect(word.screen_hash != spaced.screen_hash, "the space didn't show");
            }
        }.run,
    },
    .{
        .name = "keys typed while the panel still shows the last are drawn at once, and the " ++
            "newest text shown in one refresh after it, never two at once",
        .run = struct {
            fn run() !void {
                const search_books = tap_on(library_ui.place(.search));
                const word = "gard";
                var apart: [2 * word.len]Step = undefined;
                for (typed(word), 0..) |key, i| {
                    apart[2 * i] = key;
                    apart[2 * i + 1] = settle;
                }
                var burst = typed(word);
                for (burst[1..]) |*key| key.* = queued(key.*);
                const slow: World = .{ .library = true, .panel_takes_time = true };
                const one_by_one = try play_on(slow, &(.{search_books} ++ apart));
                const at_once = try play_on(slow, &(.{search_books} ++ burst ++ .{settle}));
                try expect(at_once.screen_hash == one_by_one.screen_hash, "a key typed was lost");
                const saved = one_by_one.updates - at_once.updates;
                const first_and_rest = 2;
                const joined = saved == word.len - first_and_rest;
                try expect(joined, "the keys kept weren't sent as one");
            }
        }.run,
    },
    .{
        .name = "the library's search finds a book by its title as it's typed, and opens it",
        .run = struct {
            fn run() !void {
                const search_books = tap_on(library_ui.place(.search));
                const first_found = tap_on(search_sheet.place_row(0));
                const r = try play_on(.{ .library = true }, &(.{search_books} ++
                    typed("scenario") ++ .{ first_found, settle }));
                try expect(r.opened[0], "the book found wasn't opened");
                const slipped = typed("scenarix") ++ .{backspace} ++ typed("o book");
                const fixed = try play_on(.{ .library = true }, &(.{search_books} ++
                    slipped ++ .{ first_found, settle }));
                try expect(fixed.opened[0], "the book typed with a slip wasn't opened");
            }
        }.run,
    },
    .{
        .name = "an address typed in the library's search offers to save its article, which " ++
            "fetches the page there, no book opened",
        .run = struct {
            fn run() !void {
                const search_books = tap_on(library_ui.place(.search));
                const symbols = tap_on(keyboard.place(.{ .layer = .symbols }));
                const letters = tap_on(keyboard.place(.{ .layer = .letters }));
                const dot = tap_on(keyboard.place(.{ .char = '.' }));
                const address = typed("example") ++ .{ symbols, dot, letters } ++ typed("org");
                const offered = try play_on(.{ .library = true }, &(.{search_books} ++
                    address ++ .{settle}));
                const words = try play_on(.{ .library = true }, &(.{search_books} ++
                    typed("example") ++ .{settle}));
                try expect(offered.screen_hash != words.screen_hash, "no article offered");
                const save = tap_on(search_sheet.place_row(0));
                const saving = try play_on(.{ .library = true }, &(.{search_books} ++
                    address ++ .{ save, settle }));
                try expect(!saving.opened[0], "a book opened for the article");
                try expect(saving.screen_hash != offered.screen_hash, "the search stayed");
            }
        }.run,
    },
    .{
        .name = "a site's name typed in the library's search finds the feed its page names, " ++
            "shown with its newest posts before Follow, which follows it",
        .run = struct {
            fn run() !void {
                const world: World = .{
                    .library = true,
                    .device = .{ .radio = .{ .online = true } },
                    .web = .{ .pages = &blog_web },
                    .snapshot = .follow,
                };
                const found = try play_on(world, &blog_found);
                try expect(found.looks_right, "the feed found looks different");
                var plain = world;
                plain.snapshot = null;
                const followed = try play_on(plain, &follow_blog);
                try expect(followed.screen_hash != found.screen_hash, "Follow did nothing");
                try expect(!followed.opened[0], "a book opened for the feed");
            }
        }.run,
    },
    .{
        .name = "a list followed is checked at once, its new posts waiting under Articles " ++
            "till its button gets them, each saved as a book there",
        .run = struct {
            fn run() !void {
                const world: World = .{
                    .library = true,
                    .device = .{ .radio = .{ .online = true } },
                    .web = .{ .pages = &blog_web },
                };
                const followed = follow_blog ++ .{ taps.wait(check_ms), settle };
                const to_articles = .{ filter_button, settle, filter_row(.articles), settle };
                var waiting_world = world;
                waiting_world.snapshot = .@"articles-waiting";
                const waiting = try play_on(waiting_world, &(followed ++ to_articles));
                try expect(waiting.looks_right, "the posts waiting look different");
                const get = tap_on(library_ui.place(.heading_button));
                const got_steps = followed ++ to_articles ++ .{ get, taps.wait(get_ms), settle };
                var got_world = world;
                got_world.snapshot = .@"articles-got";
                const got = try play_on(got_world, &got_steps);
                try expect(got.looks_right, "the posts got look different");
                try expect(!got.opened[0], "a book opened for a post");
                const ask_delete = got_steps ++ .{
                    hold_in(library_ui.book_rect(0, 0)),
                    lift,
                    settle,
                    delete_article,
                    settle,
                };
                var asking_world = world;
                asking_world.snapshot = .delete;
                const asking = try play_on(asking_world, &ask_delete);
                try expect(asking.looks_right, "the question to delete looks different");
                const deleted = try play_on(world, &(ask_delete ++ .{ card_row(2, 0), settle }));
                try expect(deleted.screen_hash != got.screen_hash, "the article wasn't deleted");
            }
        }.run,
    },
    .{
        .name = "Sync in the library's panel checks the reading lists too, and says what it " ++
            "found, which opening and closing the panel doesn't",
        .needs = .initOne(.cloud_sync),
        .run = struct {
            fn run() !void {
                const world: World = .{
                    .library = true,
                    .device = .{ .radio = .{ .online = true } },
                    .web = .{ .pages = &blog_web },
                };
                const open_panel = tap_on(library_ui.place(.menu));
                const sync = tap_on(menu.place(panel.over_library, .sync).?);
                const close_panel = tap_on(menu.place(panel.over_library, .close).?);
                const checked = follow_blog ++ .{ taps.wait(check_ms), settle };
                const synced = try play_on(world, &(checked ++ .{
                    open_panel,          settle, sync, settle, close_panel, settle,
                    taps.wait(check_ms), settle,
                }));
                const closed = try play_on(world, &(checked ++ .{
                    open_panel, settle, close_panel, settle, taps.wait(check_ms), settle,
                }));
                try expect(synced.screen_hash != closed.screen_hash, "Sync didn't check");
            }
        }.run,
    },
    .{
        .name = "Sources, from the library's panel alone, lists the reading lists followed " ++
            "with their posts waiting, and one tapped shows its articles alone, named",
        .run = struct {
            fn run() !void {
                const world: World = .{
                    .library = true,
                    .device = .{ .radio = .{ .online = true } },
                    .web = .{ .pages = &blog_web },
                };
                const checked = follow_blog ++ .{ taps.wait(check_ms), settle };
                var panel_world = world;
                panel_world.snapshot = .@"panel-library";
                const open_panel = .{ tap_on(library_ui.place(.menu)), settle };
                const panel_shown = try play_on(panel_world, &(checked ++ open_panel));
                try expect(panel_shown.looks_right, "the library's panel looks different");
                var sources_world = world;
                sources_world.snapshot = .sources;
                const listed = try play_on(sources_world, &(checked ++ taps.open_sources));
                try expect(listed.looks_right, "the lists followed look different");
                var list_world = world;
                list_world.snapshot = .@"articles-list";
                const one = .{ taps.sources_first, settle };
                const shown = try play_on(list_world, &(checked ++ taps.open_sources ++ one));
                try expect(shown.looks_right, "a list's articles look different");
                try expect(!shown.opened[0], "a book opened for the list");
            }
        }.run,
    },
    .{
        .name = "a list held on Sources asks first, then stops being followed, its posts " ++
            "waiting gone with it; Check now checks, and Add opens the search",
        .run = struct {
            fn run() !void {
                const world: World = .{
                    .library = true,
                    .device = .{ .radio = .{ .online = true } },
                    .web = .{ .pages = &blog_web },
                };
                const listed = follow_blog ++ .{ taps.wait(check_ms), settle } ++ taps.open_sources;
                const row = goto_ui.lines.place(.{ .row = 0 });
                const held = .{ hold(row.x, row.y), lift, settle };
                var asking_world = world;
                asking_world.snapshot = .@"sources-remove";
                const asking = try play_on(asking_world, &(listed ++ held));
                try expect(asking.looks_right, "the question to stop following looks different");
                const kept = try play_on(world, &listed);
                const stop = .{ card_row(2, 0), settle };
                const removed = try play_on(world, &(listed ++ held ++ stop));
                try expect(removed.screen_hash != kept.screen_hash, "the list stayed followed");
                const cancel = .{ card_row(2, 1), settle };
                const cancelled = try play_on(world, &(listed ++ held ++ cancel));
                try expect(cancelled.screen_hash == kept.screen_hash, "Cancel changed the lists");
                const after = .{ settle, taps.wait(check_ms), settle };
                const check = tap_on(sources_ui.place(.check));
                const checked = try play_on(world, &(listed ++ .{check} ++ after));
                const back = taps.list_back_to_library;
                const closed = try play_on(world, &(listed ++ .{back} ++ after));
                try expect(checked.screen_hash != closed.screen_hash, "Check now didn't check");
                const add = tap_on(sources_ui.place(.add));
                const added = try play_on(world, &(listed ++ .{ add, settle }));
                try expect(added.screen_hash != closed.screen_hash, "Add opened no search");
            }
        }.run,
    },
    .{
        .name = "the library's search takes a capital with shift and an accent held on its " ++
            "letter, and finds the book written without them",
        .run = struct {
            fn run() !void {
                const search_books = tap_on(library_ui.place(.search));
                const first_found = tap_on(search_sheet.place_row(0));
                const a = keyboard.place(.{ .char = 'a' });
                const held_a = keyboard.held_letter(.{}, a.x, a.y).?;
                const acute = tap_on(keyboard.accent_place(held_a, 1));
                const steps = .{ search_books, tap_on(keyboard.place(.shift)) } ++
                    typed("scen") ++ .{ hold(a.x, a.y), acute } ++
                    typed("rio") ++ .{ first_found, settle };
                const r = try play_on(.{ .library = true }, &steps);
                try expect(r.opened[0], "the book typed with a capital and an accent wasn't found");
            }
        }.run,
    },
    .{
        .name = "after a book's series list is left, the library's next tap opens a book",
        .run = struct {
            fn run() !void {
                const hold_hero = hold_in(library_ui.hero_rect(width));
                const hero = tap_on(library_ui.place(.hero));
                const r = try play_on(.{ .library = true }, &.{
                    hold_hero,
                    lift,
                    book_series,
                    list_back_to_library,
                    settle,
                    hero,
                    settle,
                });
                try expect(r.opened[0], "the tap after the series list was dropped");
            }
        }.run,
    },
    .{
        .name = "a book opens from the library, and Home goes back",
        .run = struct {
            fn run() !void {
                const r = try play_on(.{ .library = true }, &.{
                    tap_in(library_ui.book_rect(0, 0)),
                    settle,
                    top,
                    tool(.home),
                });
                try expect(r.opened[0], "the book didn't open");
            }
        }.run,
    },
    .{
        .name = "a book's place keeps the words left from it, fewer the further in, " ++
            "and the library shows the time they take unless time left is off",
        .run = struct {
            fn run() !void {
                const hero = tap_in(library_ui.hero_rect(width));
                const home = [_]Step{ settle, top, tool(.home) };
                const opened = try play_on(.{ .library = true }, &(.{hero} ++ home));
                const at_start = opened.saved.words_left orelse return error.WordsNotSaved;
                const further = [_]Step{ hero, settle, forward, forward } ++ home;
                const read_on = try play_on(.{ .library = true }, &further);
                const words_left = read_on.saved.words_left orelse return error.WordsNotSaved;
                try expect(words_left < at_start, "the words left didn't go down");
                const plain = try play_on(.{ .library = true, .read_before = .{} }, &.{});
                const before: harness.ReadBefore = .{ .words_left = at_start };
                const learning = try play_on(.{ .library = true, .read_before = before }, &.{});
                try expect(learning.screen_hash != plain.screen_hash, "learning not said");
                var learned = before;
                learned.speed = .of(10, 3000, 600_000);
                const timed: World = .{ .library = true, .read_before = learned };
                const shown = try play_on(timed, &.{});
                try expect(learning.screen_hash != shown.screen_hash, "no time left shown");
                var off = timed;
                off.time_left = false;
                const hidden = try play_on(off, &.{});
                try expect(plain.screen_hash == hidden.screen_hash, "time left shown while off");
            }
        }.run,
    },
    .{
        .name = "the stats open on the book being read, how far and how long, and their " ++
            "Reading tab shows the days read as a calendar",
        .run = struct {
            fn run() !void {
                const read_days = comptime days: {
                    var days: [120]harness.ReadDay = undefined;
                    for (&days, 0..) |*d, ago| {
                        const missed = ago % 7 == 3 or ago % 11 == 5;
                        const minutes = if (missed) 0 else 5 + (ago * 37) % 70;
                        d.* = .{ .days_ago = ago, .minutes = minutes };
                    }
                    break :days days;
                };
                const world: World = .{
                    .library = true,
                    .read_before = .{ .words_left = 42_000, .speed = .of(40, 12_000, 30 * 60_000) },
                    .read_days = &read_days,
                    .speed = .{ .words = 12_000, .seconds = 30 * 60, .pages = 40 },
                };
                const open = .{ tap_on(library_ui.place(.stats)), settle };
                var book_world = world;
                book_world.snapshot = .@"stats-book";
                const book = try play_on(book_world, &open);
                try expect(book.looks_right, "Current book looks different");
                var reading_world = world;
                reading_world.snapshot = .@"stats-reading";
                const reading_tab = tap_on(stats_ui.place(.{ .tab = .reading }));
                const reading = try play_on(reading_world, &(open ++ .{ reading_tab, settle }));
                try expect(reading.looks_right, "Reading looks different");
            }
        }.run,
    },
    .{
        .name = "a tap made while the stats were up, on their way back, closes them and " ++
            "never reaches the library",
        .run = struct {
            fn run() !void {
                const stats_button = tap_on(library_ui.place(.stats));
                const hero = tap_in(library_ui.hero_rect(width));
                const world: World = .{ .library = true, .read_before = .{} };
                const back = tap_on(stats_ui.place(.back));
                const twice = try play_on(world, &.{
                    stats_button, back, .{ .act_queued = hero.act }, settle,
                });
                try expect(!twice.opened[0], "a tap meant for the stats opened the book");
                const after = try play_on(world, &.{
                    stats_button, back, hero, settle,
                });
                try expect(after.opened[0], "the book didn't open from the library");
            }
        }.run,
    },
    .{
        .name = "the one book on the Unread tab's last page marked read leaves a page there " ++
            "is, never one past the last",
        .run = struct {
            fn run() !void {
                const last = library_ui.grid_size(true);
                const r = try play_on(.{ .library = true, .books = &unread_books }, &.{
                    filter_button,
                    settle,
                    filter_row(.unread),
                    settle,
                    tap_on(library_ui.place(.next)),
                    settle,
                    hold_in(library_ui.book_rect(last, 1)),
                    lift,
                    settle,
                    mark_as_read,
                    settle,
                });
                try expect(r.updates > 0, "the library wasn't drawn again");
            }

            /// The hero, the first page full under it, and one over.
            const unread_books = names: {
                var list: [1 + library_ui.grid_size(true) + 1][]const u8 = undefined;
                for (&list, 0..) |*name, i| {
                    name.* = std.fmt.comptimePrint("Unread {d:0>2}.epub", .{i});
                }
                const named = list;
                break :names named;
            };
        }.run,
    },
    .{
        .name = "the one book on the Unread tab's last page finished offers the next of its " ++
            "series, and the library is back on a page there is",
        .run = struct {
            fn run() !void {
                const last = library_ui.grid_size(true);
                const world: World = .{
                    .library = true,
                    .books = &unread_books,
                    .read_before = .{},
                };
                const r = try play_on(world, &.{
                    filter_button,
                    settle,
                    filter_row(.unread),
                    settle,
                    tap_on(library_ui.place(.next)),
                    settle,
                    tap_in(library_ui.book_rect(last, 1)),
                    settle,
                    top,
                    tool(.more),
                    mark_finished,
                    tool(.home),
                    read_it_now,
                    settle,
                    top,
                    tool(.home),
                    settle,
                });
                try expect(r.opened[1], "the first of the series didn't open");
                try expect(r.finished[1], "the first of the series wasn't marked finished");
                try expect(r.opened[0], "the next one didn't open");
            }

            /// The second of a series the hero, read a little already, and its first the one
            /// over the first page, where a series comes after the books outside one.
            const unread_books = names: {
                var list: [1 + library_ui.grid_size(true) + 1][]const u8 = undefined;
                list[0] = "Scenario Book -- noface tests -- Unread Saga #2.epub";
                list[1] = "Scenario Book -- noface tests -- Unread Saga #1.epub";
                for (list[2..], 0..) |*name, i| {
                    name.* = std.fmt.comptimePrint("Unread {d:0>2}.epub", .{i});
                }
                const named = list;
                break :names named;
            };
        }.run,
    },
    .{
        .name = "a burst of library page turns, on the pager and by swipes alike, turns " ++
            "once, to where they lead",
        .run = struct {
            fn run() !void {
                const world: World = .{ .library = true, .books = &paged_books };
                const next = tap_on(library_ui.place(.next));
                const prev = tap_on(library_ui.place(.prev));
                const shown = try play_on(world, &.{settle});
                const apart = try play_on(world, &.{ next, settle, next, settle });
                const burst = try play_on(world, &.{
                    next, queued(swipe(1)), queued(prev), queued(next), settle,
                });
                try expect(apart.updates == shown.updates + 2, "a turn wasn't drawn");
                try expect(burst.updates == shown.updates + 1, "the burst drew each turn");
                try expect(burst.screen_hash == apart.screen_hash, "the burst ended elsewhere");
                try expect(burst.screen_hash != shown.screen_hash, "the burst didn't turn");
                try expect(apart.library_turns.drawn == 1, "the first turn wasn't drawn");
                try expect(apart.library_turns.copied == 1, "the second turn wasn't a copy");
                try expect(burst.library_turns.drawn == 1, "the burst's page wasn't drawn");
            }
        }.run,
    },
    .{
        .name = "a tap waiting behind a library page turn, aimed at the page turned from, " ++
            "is dropped, never played on the page turned to",
        .run = struct {
            fn run() !void {
                const world: World = .{ .library = true, .books = &paged_books };
                const next = tap_on(library_ui.place(.next));
                const second_page_first = library_ui.grid_size(true);
                const cover = tap_in(library_ui.book_rect(second_page_first, 1));
                const turned = try play_on(world, &.{ next, settle });
                const burst = try play_on(world, &.{ next, queued(cover), settle });
                try expect(burst.screen_hash == turned.screen_hash, "the tap was played after");
                const after = try play_on(world, &.{ next, settle, cover, settle });
                try expect(after.screen_hash != turned.screen_hash, "the cover opened nothing");
            }
        }.run,
    },
    .{
        .name = "a tap waiting behind a library page turn that moves nothing, at the last " ++
            "page, is played on the page it was aimed at",
        .run = struct {
            fn run() !void {
                const world: World = .{ .library = true, .books = &paged_books };
                const next = tap_on(library_ui.place(.next));
                const last_page = comptime library_ui.page_count(paged_books.len) - 1;
                comptime assert(last_page == 2);
                const last_first = library_ui.grid_size(true) +
                    (last_page - 1) * library_ui.grid_size(false);
                const cover = tap_in(library_ui.book_rect(last_first, last_page));
                const at_last = try play_on(world, &.{ next, settle, next, settle });
                const opened = try play_on(world, &.{
                    next, settle, next, settle, cover, settle,
                });
                try expect(opened.screen_hash != at_last.screen_hash, "the cover opened nothing");
                const burst = try play_on(world, &.{
                    next, settle, next, settle, swipe(1), queued(cover), settle,
                });
                try expect(burst.screen_hash == opened.screen_hash, "the tap was dropped");
            }
        }.run,
    },
    .{
        .name = "a library page turned to either way is a copy of one drawn ahead, the same " ++
            "as one drawn fresh, a minute on too",
        .run = struct {
            fn run() !void {
                const world: World = .{ .library = true, .books = &paged_books };
                const next = tap_on(library_ui.place(.next));
                const prev = tap_on(library_ui.place(.prev));
                const r = try play_on(world, &.{
                    settle,             next, settle, next, settle,
                    wait(minute_on_ms), prev, settle, prev, settle,
                });
                const turns = r.library_turns;
                try expect(turns.copied == 4, "a page turned to wasn't a copy");
                try expect(turns.drawn == 0, "a page turned to was drawn as it was turned to");
                try expect(turns.copies_unlike == 0, "a page copied isn't as a fresh drawing");
                try expect(turns.copies_same == turns.copied, "a page copied wasn't checked");
                try expect(turns.copies_unchecked == 0, "a page copied couldn't be checked");
            }
        }.run,
    },
    .{
        .name = "the library left alone draws no page again as the minutes pass: its " ++
            "clock's strip alone is drawn, as the page is shown",
        .run = struct {
            fn run() !void {
                const world: World = .{ .library = true, .books = &paged_books };
                const shown = try play_on(world, &.{ settle, wait(minute_on_ms) });
                const idle: [idle_minutes]Step = @splat(wait(minute_on_ms));
                const later = try play_on(world, &(.{ settle, wait(minute_on_ms) } ++ idle));
                const drawn = shown.library_turns.pages_drawn;
                try expect(drawn > 0, "the library's pages weren't drawn");
                const again = later.library_turns.pages_drawn - drawn;
                try expect(again == 0, "a page was drawn again with nothing to change it");
            }
        }.run,
    },
    .{
        .name = "finishing a book of a series offers the next, and it opens",
        .run = struct {
            fn run() !void {
                const r = try play_on(.{
                    .library = true,
                    .books = &.{
                        "Scenario Book -- noface tests -- Scenario Saga #1.epub",
                        "Scenario Book -- noface tests -- Scenario Saga #2.epub",
                    },
                    .read_before = .{},
                }, &.{
                    tap_in(library_ui.hero_rect(width)), settle,
                    top,                                 tool(.more),
                    mark_finished,                       tool(.home),
                    read_it_now,                         settle,
                    top,                                 tool(.home),
                });
                try expect(r.finished[0], "the first wasn't marked finished");
                try expect(r.opened[1], "the next one didn't open");
            }
        }.run,
    },
    .{
        .name = "a hidden book is put in a new series from its card among the hidden books",
        .run = struct {
            fn run() !void {
                const new_series = tap_on(goto_ui.lines.place(.{ .row = 0 }));
                const add_first_book = tap_on(goto_ui.lines.place(.{ .row = 0 }));
                const r = try play_on(.{ .library = true }, &(unlocked() ++ [_]Step{
                    hold_in(first_in_grid),
                    lift,
                    settle,
                    book_series,
                    settle,
                    new_series,
                    settle,
                } ++ typed("saga") ++ [_]Step{
                    taps.enter,
                    settle,
                    add_first_book,
                    settle,
                    list_back_to_library,
                    settle,
                }));
                try expect(r.hidden == 1, "the book wasn't hidden still");
            }
        }.run,
    },
    .{
        .name = "a book of the device's with no title, being read, shows in the stats by " ++
            "its file's name",
        .needs = .initOne(.catalog),
        .run = struct {
            fn run() !void {
                const untitled: World.Device = .{
                    .catalog = .{
                        .books = &.{.{
                            .path = "/mnt/us/documents/Untitled.kfx",
                            .title = "",
                            .author = "Some Author",
                            .percent = 30,
                            .last = 5,
                            .key = "KEYUNTITLED",
                            .kind = "PDOC",
                            .guid = "u",
                        }},
                    },
                };
                const r = try play_on(.{ .library = true, .device = untitled }, &.{
                    settle,
                    tap_on(library_ui.place(.stats)),
                    settle,
                });
                try expect(r.updates > 0, "the stats weren't drawn");
            }
        }.run,
    },
    .{
        .name = "finishing the hero of a series, with another book under way, still " ++
            "offers the next of its series",
        .run = struct {
            fn run() !void {
                const r = try play_on(.{
                    .library = true,
                    .books = &.{
                        "Scenario Book -- noface tests -- Scenario Saga #1.epub",
                        "Scenario Book -- noface tests -- Scenario Saga #2.epub",
                        other_book,
                    },
                    .read_before = .{},
                    .left_before = other_under_way,
                }, &.{
                    tap_in(library_ui.hero_rect(width)), settle,
                    top,                                 tool(.more),
                    mark_finished,                       tool(.home),
                    read_it_now,                         settle,
                    top,                                 tool(.home),
                });
                try expect(r.finished[0], "the first wasn't marked finished");
                try expect(r.opened[1], "the next of the series wasn't offered");
            }

            const other_book = "Other Book.epub";

            /// Another book read to 5% before the first was (read_before), so the hero
            /// is the first until it's finished, then this one.
            fn other_under_way(dir: [:0]const u8) !void {
                var book_buffer: [file.own_path_bytes_max]u8 = undefined;
                const book = try path_in(&book_buffer, dir, other_book);
                var state_buffer: [file.own_path_bytes_max]u8 = undefined;
                const at = try state.path_for(&state_buffer, dir, book);
                const saved = state.save(&file.Kept.at(at), .{
                    .para = 0,
                    .byte = 0,
                    .percent = 5,
                    .opened = 1_600_000_000,
                    .seconds = 600,
                });
                if (!saved) return error.CantWrite;
            }
        }.run,
    },
    .{
        .name = "finishing a hidden book of a series offers the next of it among the hidden " ++
            "books, never a listed book of the same series",
        .run = struct {
            fn run() !void {
                const r = try play_on(.{
                    .library = true,
                    .books = &.{ saga_first, saga_third, saga_listed },
                    .read_before = .{},
                    .left_before = hide_first_and_third,
                }, &([_]Step{settle} ++ to_pin() ++ pin_typed("1234") ++ [_]Step{settle} ++
                    pin_typed("1234") ++ [_]Step{
                    settle,
                    tap_in(first_in_grid),
                    settle,
                    top,
                    tool(.more),
                    mark_finished,
                    tool(.home),
                    read_it_now,
                    settle,
                    top,
                    tool(.home),
                }));
                try expect(r.finished[0], "the first wasn't marked finished");
                try expect(r.opened[1], "the hidden next of the series wasn't offered");
            }

            const saga_first = "Scenario Book -- noface tests -- Scenario Saga #1.epub";
            const saga_listed = "Scenario Book -- noface tests -- Scenario Saga #2.epub";
            const saga_third = "Scenario Book -- noface tests -- Scenario Saga #3.epub";

            /// The first and third of the series hidden, by their paths, the second listed.
            fn hide_first_and_third(dir: [:0]const u8) !void {
                var first_buffer: [file.own_path_bytes_max]u8 = undefined;
                const first = try path_in(&first_buffer, dir, saga_first);
                var third_buffer: [file.own_path_bytes_max]u8 = undefined;
                const third = try path_in(&third_buffer, dir, saga_third);
                var lines_buffer: [2 * file.own_path_bytes_max + 2]u8 = undefined;
                const lines = try std.fmt.bufPrint(&lines_buffer, "{s}\n{s}\n", .{ first, third });
                var hidden_buffer: [file.own_path_bytes_max]u8 = undefined;
                const at = try hidden_list.file_path(&hidden_buffer, dir);
                if (!file.write_small(at, lines)) return error.CantWrite;
            }
        }.run,
    },
    .{
        .name = "a tap on the library's strip over a locked PDF's password leaves it asking, " ++
            "as over the library's search",
        .run = struct {
            fn run() !void {
                const r = try play_on(.{
                    .books = &.{"locked.pdf"},
                    .book = .locked_pdf,
                    .library = true,
                }, &(.{
                    tap_in(library_ui.hero_rect(width)), settle,
                    tap_on(library_ui.place(.menu)),     settle,
                } ++ typed("user") ++ .{ taps.enter, settle }));
                try expect(r.opened[0], "the password wasn't asked still");
            }
        }.run,
    },
    .{
        .name = "a book of a series that stops once finished says so then, never as the " ++
            "next one, read straight on, closes",
        .run = struct {
            fn run() !void {
                const saga: World = .{
                    .library = true,
                    .books = &.{
                        "Scenario Book -- noface tests -- Scenario Saga #1.epub",
                        "Scenario Book -- noface tests -- Scenario Saga #2.epub",
                    },
                    .read_before = .{},
                    .dictionary = true,
                };
                const opened = [_]Step{ tap_in(library_ui.hero_rect(width)), settle };
                const a_word = try harness.word_held(saga, &opened);
                var starved = saga;
                starved.app_bytes_spare = 0;
                const r = try play_on(starved, &(opened ++ [_]Step{
                    top,          tool(.more), mark_finished,
                    tool(.close), a_word,      lift,
                    settle,       read_it_now, settle,
                    top,          tool(.home), settle,
                }));
                try expect(r.opened[1], "the next one didn't open");
                const said = r.library_notices;
                try expect(said.at_once == 1, "the first stopping wasn't said as it closed");
                try expect(said.drawn == 0, "the first's notice was said as the next closed");
            }
        }.run,
    },
    .{
        .name = "no refresh is sent while another is in flight: turning in bursts, drawing " ++
            "ahead, opening a book and its toolbar",
        .run = struct {
            fn run() !void {
                const world: World = .{
                    .library = true,
                    .books = &paged_books,
                    .read_before = .{},
                };
                const next = tap_on(library_ui.place(.next));
                const r = try play_on(world, &.{
                    next,                                queued(next),      settle,
                    swipe(-1),                           queued(swipe(-1)), settle,
                    tap_in(library_ui.hero_rect(width)), settle,            forward,
                    queued(forward),                     queued(top),       settle,
                    forward,                             settle,            top,
                    settle,                              tool(.home),       settle,
                });
                try expect(r.opened[0], "the book didn't open");
                try expect(r.updates > 6, "too few refreshes to have sent one over another");
            }
        }.run,
    },
};

/// A blog whose page names its feed in its head, and the feed, two posts in it.
const blog_web = [_]harness.World.Web.Page{
    .{
        .address = "https://blog.example",
        .body = "<html><head><title>A blog</title><link rel=\"alternate\" " ++
            "type=\"application/rss+xml\" href=\"/feed.xml\"></head><body>Hi</body></html>",
    },
    .{
        .address = "https://blog.example/feed.xml",
        .body = "<rss><channel><title>A Blog About Things</title>" ++
            "<item><title>The newest post</title><link>https://blog.example/2</link></item>" ++
            "<item><title>An older post</title><link>https://blog.example/1</link></item>" ++
            "</channel></rss>",
    },
    .{ .address = "https://blog.example/2", .body = blog_post("The newest post") },
    .{ .address = "https://blog.example/1", .body = blog_post("An older post") },
};

/// A post's page on the blog, titled `title`: a few paragraphs, as an article is.
fn blog_post(comptime title: []const u8) []const u8 {
    const paragraph = "<p>A paragraph of the post, long enough to read as its text, " ++
        "with a sentence after the first, and a third to make it plainly prose.</p>";
    return "<html><head><title>" ++ title ++ "</title></head><body><article><h1>" ++
        title ++ "</h1>" ++ paragraph ++ paragraph ++ paragraph ++ "</article></body></html>";
}

/// Time for the Follow card to find a feed named by a page: Wi-Fi, the page, the feed,
/// each a tick of its second, and one to spare.
const feed_found_ms = 4 * std.time.ms_per_s;
/// Time for a check, started at the next look after following: the list's fetch and
/// its reading, a tick of a second each, and room to spare.
const check_ms = 5 * std.time.ms_per_s;
/// Time for getting the posts waiting: each post's page and its pictures, a tick of a
/// second each, two posts, and room to spare.
const get_ms = 8 * std.time.ms_per_s;

/// The blog's site typed into the library's search, and Follow as reading list tapped:
/// the card finds the feed its page names, Wi-Fi, the page and the feed a second each.
const blog_found = steps: {
    @setEvalBranchQuota(100_000);
    break :steps [_]Step{
        tap_on(library_ui.place(.search)),
    } ++ typed("blog") ++ [_]Step{
        tap_on(keyboard.place(.{ .layer = .symbols })),
        tap_on(keyboard.place(.{ .char = '.' })),
        tap_on(keyboard.place(.{ .layer = .letters })),
    } ++ typed("example") ++ [_]Step{
        tap_on(search_sheet.place_row(1)),
        settle,
        wait(feed_found_ms),
        settle,
    };
};

/// The blog found, then Follow, under its two posts.
const follow_blog = blog_found ++ [_]Step{ card_row(4, 2), settle };
