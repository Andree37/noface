//! Turning pages and keeping the reader's place: taps, swipes, Back, the layout's page breaks,
//! locking, and a book marked read.
const std = @import("std");
const assert = std.debug.assert;
const stats = @import("../model/stats.zig");
const library_ui = @import("../ui/library.zig");
const card = @import("../ui/card.zig");
const toolbar = @import("../ui/toolbar.zig");
const goto_ui = @import("../ui/goto.zig");
const back_button_ui = @import("../screens/reader/back_button.zig");
const more = @import("../screens/reader/more.zig");
const reader = @import("../screens/reader.zig");
const paginate = @import("../screens/reader/paginate.zig");
const harness = @import("harness.zig");
const World = harness.World;
const Scenario = harness.Scenario;
const adjacent_pages = harness.adjacent_pages;
const breaks_digest = harness.breaks_digest;
const expect = harness.expect;
const play = harness.play;
const play_on = harness.play_on;
const same_place = harness.same_place;
const word_held = harness.word_held;
const word_shown_twice = harness.word_shown_twice;
const taps = @import("taps.zig");
const above_sheet = taps.above_sheet;
const back = taps.back;
const forward = taps.forward;
const height = taps.height;
const lift = taps.lift;
const lock_it = taps.lock_it;
const page_middle = taps.page_middle;
const queued = taps.queued;
const Step = taps.Step;
const swipe = taps.swipe;
const tap = taps.tap;
const tap_in = taps.tap_in;
const tap_on = taps.tap_on;
const tool = taps.tool;
const top = taps.top;
const wait = taps.wait;
const a_minute = taps.a_minute;
const lock_shown = taps.lock_shown;
const past_wifi_pause = taps.past_wifi_pause;
const settle = taps.settle;
const wake = taps.wake;
const width = taps.width;

/// How long the speed scenarios' reader looks at a page: a page read through, a third of
/// the time before Wi-Fi pauses (`wifi_pause.after_us`), so a scenario's pages, read and
/// read again, stay clear of it, which they aren't about; then one read again, quicker,
/// one partly read before going back from it, and a glance at one gone back to. Each is
/// a page's time that counts, past flicking by and short of stepping away.
const read_page = wait(read_page_ms);
const reread_page = wait(read_page_ms / 2);
const partly_read_page = wait(read_page_ms * 3 / 4);
const glance_page = wait(glance_page_ms);
const read_page_ms = taps.wifi_pause_ms / 3;
const glance_page_ms = read_page_ms / 8;
/// Pages read quick and slow in turn, each looking like reading whatever a page of the
/// layout holds: 45 s and 2 min keep the largest screen's words under the fastest speed
/// counted, and the smallest's over the slowest.
const quick_page = wait(quick_page_ms);
const slow_page = wait(slow_page_ms);
const quick_page_ms = 45 * std.time.ms_per_s;
const slow_page_ms = 2 * std.time.ms_per_min;

/// Long enough for the scenario book, opened at a place of the reader's own, to be laid
/// out whole in idle moments: the page shown settled and those either side drawn
/// (`taps.settle_ms`), then a layout step a tick (screens/reader.zig `layout_tick_us`),
/// `paginate.Progressive.step_pages` pages a step, forward from the place, then back
/// before it, each at most `book_pages_max`'s steps. That it was, and in that many
/// pages, the log says (`harness.Outcome.laid_out_pages`), which `expect_laid_out`
/// checks. A book never opened is laid out whole as it opens instead: it opens at the
/// device's place, a percent of every page (sys/state.zig `prefer_outside`).
const laid_out = wait(laid_out_ms);
const laid_out_ms = taps.settle_ms + 2 * layout_steps_max * layout_tick_ms;
const layout_steps_max = book_pages_max / paginate.Progressive.step_pages + 1;
const layout_tick_ms = reader.layout_tick_us / std.time.us_per_ms;
/// The most pages the scenario book takes on any layout's screen: its three chapters,
/// about 45 KB of text, lay out in far fewer; checked as each scenario laid it out.
const book_pages_max = 400;

/// The book was laid out whole in idle moments, within the wait for it (`laid_out`).
fn expect_laid_out(r: harness.Outcome) !void {
    const pages = r.laid_out_pages orelse return expect(false, "the book wasn't laid out");
    try expect(pages <= book_pages_max, "the book took more pages than its wait allows");
}

comptime {
    assert(layout_tick_ms > 0);
    assert(laid_out_ms > taps.settle_ms);
    assert(glance_page_ms > stats.min_page_seconds * std.time.ms_per_s);
    assert(slow_page_ms < stats.max_page_seconds * std.time.ms_per_s);
    assert(quick_page_ms < slow_page_ms);
    // A page read, one partly read and gone back from, glanced at, then read again:
    // the longest of them, clear of the Wi-Fi pause
    assert(read_page_ms + read_page_ms * 3 / 4 + glance_page_ms + read_page_ms / 2 <
        taps.wifi_pause_ms);
}

pub const all = [_]Scenario{
    .{ .name = "three pages on and one back is two pages on", .run = struct {
        fn run() !void {
            const there_and_back = try play(&.{ forward, forward, forward, swipe(-1) });
            const two_on = try play(&.{ forward, forward });
            const start = try play(&.{});
            try expect(same_place(there_and_back.saved, two_on.saved), "the places differ");
            try expect(!same_place(two_on.saved, start.saved), "turning didn't move the place");
        }
    }.run },
    .{
        .name = "the layout breaks pages where page_store.layout_version says it does",
        .run = struct {
            fn run() !void {
                // Never opened: laid out whole as it opens, its breaks saved as it closes
                const plain = try play(&.{});
                try expect(plain.breaks != 0, "no page breaks were saved");
                // Bold word starts lay words out at their own widths, and break there
                const bold = try play_on(.{ .bold_starts = true }, &.{});
                try expect(bold.breaks != 0, "no page breaks were saved with bold word starts");
                // Compared with those recorded for this model's screen
                const want = harness.recorded_breaks;
                if (plain.breaks != want.plain or bold.breaks != want.bold_starts) {
                    std.debug.print(
                        "page breaks moved: {x}, with bold word starts {x}. If the layout " ++
                            "changed on purpose, raise layout_version in page_store.zig " ++
                            "and write these to src/testdata/recorded/{s}/breaks.txt, so " ++
                            "saved breaks are laid out again.\n",
                        .{ plain.breaks, bold.breaks, harness.layout_model },
                    );
                }
                try expect(plain.breaks == want.plain, "page breaks moved");
                const bold_same = bold.breaks == want.bold_starts;
                try expect(bold_same, "page breaks with bold word starts moved");
            }
        }.run,
    },
    .{ .name = "going back from the first page stays there", .run = struct {
        fn run() !void {
            const start = try play(&.{});
            const tried = try play(&.{ back, swipe(-1) });
            try expect(same_place(start.saved, tried.saved), "moved before the first page");
        }
    }.run },
    .{
        .name = "a tap waiting behind a page turn, aimed at the page turned from, is " ++
            "dropped, never played on the page turned to",
        .run = struct {
            fn run() !void {
                const three_on = try play(&.{ forward, forward, forward });
                // The toolbar's edge touched as the first page showed: played after the
                // turn, it would open the toolbar, which the turns after it would close
                const burst = try play(&.{ forward, queued(top), settle, forward, forward });
                try expect(same_place(three_on.saved, burst.saved), "the tap was played after");
            }
        }.run,
    },
    .{
        .name = "turns made while the panel refreshes the page before are summed, and only " ++
            "the page they lead to is shown, once the panel is free",
        .run = struct {
            fn run() !void {
                const slow: World = .{ .panel_takes_time = true };
                const start = try play_on(slow, &.{settle});
                // One at a time, each once the page before is shown
                const apart = try play_on(slow, &.{ forward, settle, forward, settle, forward });
                // The second and third touched as the first's refresh runs, read at once
                const burst = try play_on(slow, &.{ forward, forward, forward, settle });
                try expect(apart.updates == start.updates + 3, "a turn wasn't shown");
                try expect(burst.updates == start.updates + 2, "the burst showed each turn");
                try expect(same_place(apart.saved, burst.saved), "the burst ended elsewhere");
                try expect(burst.screen_hash == apart.screen_hash, "the burst shows elsewhere");
                // On and back again while the first refreshes: nothing more to show
                const there_and_back = try play_on(slow, &.{ forward, forward, back, settle });
                const one_on = try play_on(slow, &.{ forward, settle });
                try expect(there_and_back.updates == one_on.updates, "a turn back was shown");
                try expect(same_place(there_and_back.saved, one_on.saved), "it moved on");
            }
        }.run,
    },
    .{
        .name = "a tap touched while a turn waits for the panel, aimed at the page shown, " ++
            "is dropped, never played on the page turned to",
        .run = struct {
            fn run() !void {
                const slow: World = .{ .panel_takes_time = true };
                const two_on = try play_on(slow, &.{ forward, settle, forward, settle });
                // The toolbar's edge touched as the second turn waits: dropped, as the
                // page it was aimed at moves
                const burst = try play_on(slow, &.{ forward, forward, top, settle });
                try expect(burst.screen_hash == two_on.screen_hash, "the tap was played");
                // Touched as a turn's refresh runs, none waiting: played on the page shown
                const shown = try play_on(slow, &.{ forward, settle, top, settle });
                const at_once = try play_on(slow, &.{ forward, top, settle });
                try expect(at_once.screen_hash == shown.screen_hash, "the tap was dropped");
                try expect(shown.screen_hash != two_on.screen_hash, "the toolbar didn't open");
            }
        }.run,
    },
    .{
        .name = "a tap waiting behind a page turn that moves nothing, at the first page, is " ++
            "played on the page it was aimed at",
        .run = struct {
            fn run() !void {
                const opened = try play(&.{ top, settle });
                const start = try play(&.{settle});
                try expect(opened.screen_hash != start.screen_hash, "the toolbar didn't open");
                // Back at the first page, the toolbar's edge touched as it was answered
                const burst = try play(&.{ back, queued(top), settle });
                try expect(burst.screen_hash == opened.screen_hash, "the tap was dropped");
            }
        }.run,
    },
    .{ .name = "a swipe turns like a tap", .run = struct {
        fn run() !void {
            const tapped = try play(&.{forward});
            const swiped = try play(&.{swipe(1)});
            try expect(same_place(tapped.saved, swiped.saved), "a swipe went somewhere else");
        }
    }.run },
    .{
        .name = "reading time counts only while the page shows",
        .run = struct {
            fn run() !void {
                // A minute on the page, then a minute with the toolbar open
                const r = try play(&.{ a_minute, forward, top, a_minute, page_middle });
                try expect(r.saved.seconds >= 55, "reading time too short");
                try expect(r.saved.seconds <= 70, "reading time counted the toolbar");
            }
        }.run,
    },
    .{
        .name = "only a page read through the first time, from its top, teaches the " ++
            "speed: not one read again after going back, nor a page flicked past then " ++
            "read; and the book keeps its own speed and the words read with its place",
        .run = struct {
            // Waits clear of the Wi-Fi pause (`wifi_pause.after_us`), which this isn't about
            fn run() !void {
                const once = try play(&.{ read_page, forward });
                try expect(once.speed_pages == 1, "a page read didn't teach the speed");
                try expect(once.saved.speed_pages == 1, "the book's speed wasn't saved");
                try expect(once.saved.read_spans[0][1] > 0, "the words read weren't saved");
                // The first page again, quicker the second time, then on past it
                const again = try play(&.{
                    read_page, forward, reread_page, back, reread_page, forward,
                });
                try expect(again.speed_pages == 1, "a page read again taught the speed");
                try expect(again.saved.speed_pages == 1, "a page read again taught the book's");
                try expect(again.saved.speed_ms == once.saved.speed_ms, "the book's time moved");
                // Three pages flicked past and back, then two read: both teach
                const flicked = try play(&.{
                    forward,   forward, forward,   back,    back, back,
                    read_page, forward, read_page, forward,
                });
                try expect(flicked.speed_pages == 2, "a page flicked past taught nothing after");
                // The second page read, gone back from, then turned to again: read
                const left_back = try play(&.{
                    read_page,   forward, partly_read_page, back,
                    glance_page, forward, reread_page,      forward,
                });
                try expect(left_back.speed_pages == 1, "a page gone back from taught again");
            }
        }.run,
    },
    .{
        .name = "while reading on, the time left only falls, however unevenly the pages " ++
            "are read, the book's own speed learned on the way",
        .run = struct {
            // Pages quick and slow in turn, each looking like reading whatever a page of
            // the layout holds: 45 s and 2 min keep the largest screen's words under the
            // fastest speed counted, and the smallest's over the slowest
            fn run() !void {
                const quick = [_]Step{ quick_page, forward };
                const slow = [_]Step{ slow_page, forward };
                const turns = quick ++ slow;
                const uneven = turns ++ turns ++ turns ++ turns ++ turns ++ turns;
                const r = try play(&uneven);
                try expect(r.saved.speed_pages >= 8, "the pages didn't teach the speed");
                try expect(!r.time_left_rose, "the time left rose while reading on");
            }
        }.run,
    },
    .{
        .name = "common actions on a page run and leave the place alone",
        .run = struct {
            fn run() !void {
                const a_word = try word_held(.{}, &.{forward});
                const plain = try play(&.{forward});
                // The dictionary question, then the definition, each closed above it
                const defined = [_]Step{ forward, a_word, lift, above_sheet, above_sheet };
                // The text settings, closed under the sheet
                const set = defined ++ [_]Step{
                    top, tool(.text), tap_on(toolbar.close_under_sheet()),
                };
                // Contents, closed above it
                const went = set ++ [_]Step{ top, tool(.goto), tap_on(goto_ui.place(.close)) };
                // The menu, closed above the card
                const busy_steps = went ++ [_]Step{
                    top, tool(.more), tap_on(card.place_above()),
                    past_wifi_pause, // Past the Wi-Fi pause
                };
                // Each step on draws more: every screen opened, none landed on another
                var updates = plain.updates;
                inline for (.{ &defined, &set, &went, &busy_steps }) |steps| {
                    const r = try play(steps);
                    try expect(same_place(plain.saved, r.saved), "the place moved");
                    try expect(r.updates > updates, "a screen didn't open");
                    updates = r.updates;
                }
            }
        }.run,
    },
    .{ .name = "locking and waking mid-book keeps the place and the screen", .run = struct {
        fn run() !void {
            const plain = try play(&.{ forward, forward });
            const locked = try play(&.{ forward, lock_it, lock_shown, wake, forward });
            try expect(same_place(plain.saved, locked.saved), "the place moved");
            try expect(locked.updates > plain.updates, "the lock screen wasn't drawn");
        }
    }.run },
    .{
        .name = "after jumping to a chapter, Back returns to the page being read",
        .run = struct {
            fn run() !void {
                const read_on = try play(&.{ forward, forward, forward });
                const contents = tool(.goto);
                const first_chapter = tap_on(goto_ui.place(.{ .row = 0 }));
                const back_button = tap_on(back_button_ui.place(height));
                // Back sits in the toolbar's lower part, under the scrubber
                assert(back_button.act.tap.y >= toolbar.scrub_top);
                const jumped = try play(&.{
                    forward, forward, forward, top, contents, first_chapter,
                });
                try expect(
                    !same_place(read_on.saved, jumped.saved),
                    "the chapter didn't move the place",
                );
                const returned = try play(&.{
                    forward, forward, forward, top, contents, first_chapter, back_button,
                });
                try expect(
                    same_place(read_on.saved, returned.saved),
                    "Back didn't return to the page",
                );
                // The toolbar's chapter skip is a jump too
                const chapter_back = tool(.chapter_prev);
                // In the toolbar's lower part, above the scrubber
                assert(chapter_back.act.tap.y >= toolbar.bottom_top);
                assert(chapter_back.act.tap.y < toolbar.scrub_top);
                const moved = try play(&.{
                    forward, forward, forward, top, chapter_back, page_middle,
                });
                try expect(
                    !same_place(read_on.saved, moved.saved),
                    "the chapter skip didn't move the place",
                );
                const skipped = try play(&.{
                    forward, forward, forward, top, chapter_back, page_middle, back_button,
                });
                try expect(
                    same_place(read_on.saved, skipped.saved),
                    "Back didn't follow a chapter skip",
                );
                // The ⋮ menu's Go to beginning is a jump too, so it can be undone
                const menu = tool(.more);
                const beginning = tap_on(more.place(.beginning));
                const started_over = try play(&.{
                    forward, forward, forward, top, menu, beginning,
                });
                try expect(
                    !same_place(read_on.saved, started_over.saved),
                    "Go to beginning didn't move the place",
                );
                const undone = try play(&.{
                    forward, forward, forward, top, menu, beginning, back_button,
                });
                try expect(
                    same_place(read_on.saved, undone.saved),
                    "Back didn't follow Go to beginning",
                );
            }
        }.run,
    },
    .{
        .name = "after Go to beginning, Back is still there when the book is opened again",
        .run = struct {
            fn run() !void {
                const menu = tool(.more);
                const beginning = tap_on(more.place(.beginning));
                const back_button = tap_on(back_button_ui.place(height));
                const home = tool(.home);
                const hero = tap_in(library_ui.hero_rect(width));
                const library: World = .{ .library = true, .read_before = .{} };
                const kept_on = try play_on(library, &.{
                    hero, settle, forward, forward, forward, top, home,
                });
                const reopened = try play_on(library, &.{
                    hero, settle, forward, forward, forward,     top, menu, beginning,
                    top,  home,   hero,    settle,  back_button,
                });
                try expect(
                    same_place(kept_on.saved, reopened.saved),
                    "Back didn't last through closing the book",
                );
            }
        }.run,
    },
    .{
        .name = "a book marked finished then unread starts again, and stays unread",
        .run = struct {
            fn run() !void {
                const read_row = tap_on(more.place(.finished)); // Finished, or unread once it is
                // Marking it finished leaves the toolbar open: its ⋮ is tapped again
                const r = try play(&.{
                    forward,     forward,     forward,
                    top,         tool(.more), read_row,
                    tool(.more), read_row,
                });
                try expect(!r.finished[0], "it's still marked finished");
                try expect(r.saved.para == 0, "it didn't start again");
                try expect(r.saved.byte == 0, "it didn't start again");
                try expect((r.saved.percent orelse 0) < 99, "it's saved as read by its percent");
            }
        }.run,
    },
    .{
        .name = "the page before a place mid-page ends where that place's page starts",
        .run = struct {
            fn run() !void {
                // A place a page doesn't start at by itself: the page before it is cut
                // short there, and must be drawn so, or its last lines show twice
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const r = try play_on(.{
                    .read_before = .{ .para = 6, .byte = 120 },
                    .pages_into = arena.allocator(),
                }, &.{back});
                try expect(adjacent_pages(r.shown), "the two pages weren't both drawn");
                try expect(!word_shown_twice(r.shown), "a word showed on two pages");
            }
        }.run,
    },
    .{
        .name = "a book opened at a place mid-page saves its page breaks as the book falls, " ++
            "not the one forced at the place",
        .run = struct {
            fn run() !void {
                // Never opened: laid out whole as it opens, its breaks saved as it closes
                const from_start = try play(&.{});
                // Opened at its own place: laid out in idle moments, then saved
                const mid_page = try play_on(.{ .read_before = .{ .para = 6, .byte = 120 } }, &.{
                    laid_out,
                });
                try expect_laid_out(mid_page);
                try expect(mid_page.breaks != 0, "no page breaks were saved");
                try expect(mid_page.breaks == from_start.breaks, "the forced break was saved");
            }
        }.run,
    },
};
