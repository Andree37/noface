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
const places = @import("../screens/places.zig");
const placed = @import("../screens/placed.zig");
const made_book = @import("made_book.zig");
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
const hold = taps.hold;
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

/// A minute, in seconds: what a reading time counted under a sheet or the quick panel
/// would come to (`taps.a_minute`).
const a_minute_s = std.time.s_per_min;

/// A minute with something over the page, then, once it's gone, a minute on the page
/// (`covered_then_read`): read for the second and not the first, the reading time is
/// one minute, under half of it past or short of that.
fn counted_once(seconds: u64) bool {
    return seconds >= a_minute_s / 2 and seconds < a_minute_s * 3 / 2;
}
/// The paragraphs before a made book's last, pages of them on any screen.
const paragraphs_before_last = 40;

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
                const close = tap_on(goto_ui.lines.place(.close));
                const went = set ++ [_]Step{ top, tool(.goto), close };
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
    .{
        .name = "locking and waking mid-book keeps the place and the screen",
        .run = struct {
            fn run() !void {
                const plain = try play(&.{ forward, forward });
                const locked = try play(&.{ forward, lock_it, lock_shown, wake, forward });
                try expect(same_place(plain.saved, locked.saved), "the place moved");
                try expect(locked.updates > plain.updates, "the lock screen wasn't drawn");
                // Woken at once, on a panel whose refreshes and driver's waits take their
                // time: the page shown with no wait for the driver, nothing drawn over it
                const timed: World = .{ .panel_takes_time = true };
                const woke = try play_on(timed, &.{ forward, lock_it, wake, taps.settle });
                try expect(woke.woke_ms_max.? < taps.woke_shown_ms_max, "the wake waited");
            }
        }.run,
    },
    .{
        .name = "after jumping to a chapter, Back returns to the page being read",
        .run = struct {
            fn run() !void {
                const read_on = try play(&.{ forward, forward, forward });
                const contents = tool(.goto);
                const first_chapter = tap_on(goto_ui.lines.place(.{ .row = 0 }));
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
    .{
        .name = "a lock in the middle of every reader action, then reading on",
        .run = struct {
            fn run() !void {
                const a_word = try word_held(.{ .dictionary = true }, &.{forward});
                const w = a_word.act.hold;
                const middle = places.page.middle; // Below the word, near the page's top
                const dragged_on: Step = .{ .act = .{ .drag = .{ .x = middle.x, .y = middle.y } } };
                const interrupt = [_]Step{ lock_it, lock_shown, wake, settle };
                const scrub = tap_on(toolbar.scrub_place(1, 2));
                const cases = [_][]const Step{
                    &.{ forward, a_word }, // A hold, the finger still down
                    &.{ forward, a_word, dragged_on },
                    &.{ forward, a_word, lift }, // The definition
                    &.{ forward, top, scrub }, // The scrubber followed
                    &.{ forward, top, tool(.text), taps.size_step(1) }, // A slider followed
                    &.{ forward, top, tool(.more), tap_on(more.place(.go_to_page)) },
                    &.{ forward, top, tool(.search) },
                    &.{ forward, top, tool(.goto) },
                    &.{ forward, top, tool(.more), tap_on(more.place(.details)) },
                    &.{ forward, a_word, lift, taps.highlight_button, tap(w.x, w.y) }, // Selected
                };
                const after = [_]Step{
                    page_middle, settle, forward, forward, top, page_middle, forward,
                };
                for (cases) |case| {
                    var steps: std.ArrayList(Step) = .empty;
                    defer steps.deinit(std.heap.smp_allocator);
                    try steps.appendSlice(std.heap.smp_allocator, case);
                    try steps.appendSlice(std.heap.smp_allocator, &interrupt);
                    try steps.appendSlice(std.heap.smp_allocator, &after);
                    _ = try play_on(.{ .dictionary = true }, steps.items);
                }
            }
        }.run,
    },
    .{
        .name = "a book of one page stays unread, opened, and marked read then unread",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const book = try made_book.one_paragraph(arena.allocator());
                const world: World = .{ .custom_epub = book };
                const opened = try play_on(world, &.{settle});
                try expect(!opened.finished[0], "opening it marked it finished");
                // Read, as the menu's last row says, then unread, as it says once it's read
                const read_row = tap_on(more.place(.finished));
                const twice = [_]Step{ top, tool(.more), read_row, tool(.more), read_row };
                const r = try play_on(world, &twice);
                try expect(!r.finished[0], "it's still marked finished");
            }
        }.run,
    },
    .{
        .name = "a turn on past the last page marks a book read, being there doesn't, " ++
            "and Mark as unread stays",
        .run = struct {
            fn run() !void {
                const to_last = tap_on(toolbar.scrub_place(1, 1));
                const last_page = [_]Step{ top, to_last, lift, page_middle };
                const there = try play(&last_page);
                try expect(!there.finished[0], "the last page alone marked it read");
                const turned_on = try play(&(last_page ++ .{forward}));
                try expect(turned_on.finished[0], "the turn on past the last page didn't mark it");
                // Unread from the menu, which starts it again, then to the last page again
                const unread = [_]Step{ top, tool(.more), tap_on(more.place(.unread)) };
                const r = try play(&(last_page ++ .{forward} ++ unread ++ last_page));
                try expect(!r.finished[0], "Mark as unread didn't stay");
            }
        }.run,
    },
    .{
        .name = "a book of one page is marked read by a turn on past it",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const book = try made_book.one_paragraph(arena.allocator());
                const r = try play_on(.{ .custom_epub = book }, &.{ settle, forward });
                try expect(r.finished[0], "the turn on past its one page didn't mark it");
            }
        }.run,
    },
    .{
        .name = "turns taken together mark a book read by where their sum goes: two on " ++
            "from the page before the last do, on then back at the last don't",
        .run = struct {
            fn run() !void {
                const to_last = tap_on(toolbar.scrub_place(1, 1));
                const last_page = [_]Step{ top, to_last, lift, page_middle };
                const twice = [_]Step{ back, settle, forward, queued(forward) };
                const two_on = try play(&(last_page ++ twice));
                try expect(two_on.finished[0], "two turns on past the last page didn't mark it");
                const on_back = try play(&(last_page ++ .{ forward, queued(back) }));
                try expect(!on_back.finished[0], "on then back at the last page marked it");
            }
        }.run,
    },
    .{
        .name = "running on past the last phrase marks a book read, running partway doesn't",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const book = try made_book.epub(
                    arena.allocator(),
                    &.{made_book.long_paragraph},
                    made_book.one_entry,
                );
                const world: World = .{ .custom_epub = book };
                const partway = try play_on(world, &(taps.start_running ++ .{settle}));
                try expect(!partway.finished[0], "running partway marked it");
                const through = try play_on(world, &(taps.start_running ++ .{a_minute}));
                try expect(through.finished[0], "running on past the last phrase didn't mark it");
            }
        }.run,
    },
    .{
        .name = "the toolbar's chapter skip goes to the next chapter of the contents, " ++
            "in a book whose chapters share one file",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                // Three chapters in one file, each many pages long
                var body: std.ArrayList(u8) = .empty;
                for (0..3) |c| {
                    try body.print(alloc, "<h2 id=\"ch{d}\">Chapter {d}</h2>", .{ c, c + 1 });
                    for (0..40) |_| try body.appendSlice(alloc, made_book.long_paragraph);
                }
                const nav = "<li><a href=\"c0.xhtml#ch0\">Chapter 1</a></li>" ++
                    "<li><a href=\"c0.xhtml#ch1\">Chapter 2</a></li>" ++
                    "<li><a href=\"c0.xhtml#ch2\">Chapter 3</a></li>";
                const book = try made_book.epub(alloc, &.{body.items}, nav);
                const world: World = .{ .custom_epub = book };
                // Chapter 2 from the contents
                const contents = try play_on(world, &.{
                    top, tool(.goto), tap_on(goto_ui.lines.place(.{ .row = 1 })),
                });
                const start = try play_on(world, &.{});
                try expect(!same_place(contents.saved, start.saved), "the contents didn't move");
                // Chapter 2 from the toolbar's skip, from the first page, and back
                const skipped = try play_on(world, &.{ top, tool(.chapter_next), page_middle });
                const to_two = same_place(skipped.saved, contents.saved);
                try expect(to_two, "the skip didn't go to chapter 2");
                const back_again = try play_on(world, &.{
                    top, tool(.chapter_next), tool(.chapter_prev), page_middle,
                });
                const to_one = same_place(back_again.saved, start.saved);
                try expect(to_one, "the skip back didn't go to chapter 1");
            }
        }.run,
    },
    .{
        .name = "reading time stops while the dictionary's sheet covers the page, and " ++
            "counts again once it's closed",
        .run = struct {
            fn run() !void {
                const a_word = try word_held(.{ .dictionary = true }, &.{});
                // The definition open for a minute, closed above it, then a minute read
                const looked = try play_on(.{ .dictionary = true }, &.{
                    a_word, lift, a_minute, above_sheet, settle, a_minute,
                });
                try expect(looked.looked_up, "the dictionary wasn't opened");
                const once = counted_once(looked.saved.seconds);
                try expect(once, "the minute under the sheet counted, or the one after didn't");
            }
        }.run,
    },
    .{
        .name = "reading time stops while the quick panel covers the page, and counts " ++
            "again once it's closed",
        .run = struct {
            fn run() !void {
                const plain = try play(&.{settle});
                const open = try play(&.{ taps.pull_down, settle });
                try expect(open.screen_hash != plain.screen_hash, "the panel didn't open");
                const closed = try play(&.{ taps.pull_down, settle, taps.panel_close, settle });
                try expect(closed.screen_hash == plain.screen_hash, "the panel didn't close");
                const pulled = try play(&.{
                    taps.pull_down, a_minute, taps.panel_close, settle, a_minute,
                });
                const once = counted_once(pulled.saved.seconds);
                try expect(once, "the minute under the panel counted, or the one after didn't");
            }
        }.run,
    },
    .{
        .name = "powers, lists, quotations and formulas are set as the book's tags mark them, " ++
            "and what it hides isn't shown",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const book = try made_book.epub(
                    arena.allocator(),
                    &.{made_book.text_marks},
                    made_book.one_entry,
                );
                const marked: World = .{ .custom_epub = book, .snapshot = .@"text-marks" };
                const page = try play_on(marked, &.{});
                try expect(page.looks_right, "the page of marks looks different");
            }
        }.run,
    },
    .{
        .name = "a book is set as its style sheet says, at the reader's own size and margins",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const book = try made_book.epub(
                    arena.allocator(),
                    &.{made_book.styled},
                    made_book.one_entry,
                );
                const styled: World = .{ .custom_epub = book, .snapshot = .styled };
                const page = try play_on(styled, &.{});
                try expect(page.looks_right, "the styled page looks different");
            }
        }.run,
    },
    .{
        .name = "reading time stops while the device is locked or a picture is shown whole, " ++
            "and counts again once the page is back",
        .run = struct {
            fn run() !void {
                const locked = try play(&.{
                    lock_it, lock_shown, a_minute, wake, settle, a_minute,
                });
                const once_locked = counted_once(locked.saved.seconds);
                try expect(once_locked, "the minute locked counted, or the one after didn't");
                // The picture follows the note's mark on the first page, or is on the next
                const first = try play_on(.{ .book = .notes }, &.{});
                const picture_kind = @backingInt(placed.What.picture);
                const on_first = first.placed[picture_kind] != null;
                const next = if (on_first) first else try play_on(.{ .book = .notes }, &.{forward});
                const picture = next.placed[picture_kind] orelse return error.PictureNotPlaced;
                const close = tap_on(places.find("picture.close").?);
                const shown_from_start = [_]Step{
                    forward,  hold(picture.x, picture.y), lift, a_minute, close, lift, settle,
                    a_minute,
                };
                const shown = shown_from_start[@intFromBool(on_first)..];
                const pictured = try play_on(.{ .book = .notes }, shown);
                const once_pictured = counted_once(pictured.saved.seconds);
                const pictured_says = "the minute on the picture counted, or the one after didn't";
                try expect(once_pictured, pictured_says);
            }
        }.run,
    },
    .{
        .name = "a book whose place was saved after its last word opens on a page " ++
            "with words on it",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                // Pages of paragraphs, then a last one, its end where running once left
                // the place at the book's end
                const last = "The end.";
                var body: std.ArrayList(u8) = .empty;
                for (0..paragraphs_before_last) |_| {
                    try body.appendSlice(alloc, made_book.long_paragraph);
                }
                try body.print(alloc, "<p>{s}</p>", .{last});
                const book = try made_book.epub(alloc, &.{body.items}, made_book.one_entry);
                const at_end: World = .{
                    .custom_epub = book,
                    .read_before = .{ .para = paragraphs_before_last, .byte = last.len },
                    .pages_into = alloc,
                };
                const opened = try play_on(at_end, &.{settle});
                const blank = harness.blank_page_shown(opened.shown);
                try expect(!blank, "a page with no words was shown");
                var last_shown = false;
                for (opened.shown) |slot| {
                    const one = slot orelse continue;
                    for (one.words) |w| last_shown = last_shown or w.para == paragraphs_before_last;
                }
                try expect(last_shown, "the book's last words weren't shown");
            }
        }.run,
    },
};
