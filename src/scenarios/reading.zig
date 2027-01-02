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

/// A page read through: a third of the time before Wi-Fi pauses, so a scenario's pages, read
/// and read again, stay clear of that.
const read_page = wait(read_page_ms);
/// A page read again, quicker.
const reread_page = wait(reread_page_ms);
/// A page partly read before going back from it.
const partly_read_page = wait(partly_read_page_ms);
/// A glance at a page gone back to.
const glance_page = wait(glance_page_ms);
const read_page_ms = taps.wifi_pause_ms / 3;
const reread_page_ms = read_page_ms / 2;
const partly_read_page_ms = read_page_ms * 3 / 4;
const glance_page_ms = read_page_ms / 8;
/// Pages read quick and slow in turn: the largest screen's words in 45 s stay under the
/// fastest speed counted as reading, and the smallest's in 2 min over the slowest.
const quick_page = wait(quick_page_ms);
const slow_page = wait(slow_page_ms);
const quick_page_ms = 45 * std.time.ms_per_s;
const slow_page_ms = 2 * std.time.ms_per_min;

/// Long enough for the scenario book, opened at a place of the reader's own, to be laid out
/// whole in idle moments, forward from the place, then back before it (`expect_laid_out`).
const laid_out = wait(laid_out_ms);
const laid_out_ms = taps.settle_ms + 2 * layout_steps_max * layout_tick_ms;
const layout_steps_max = book_pages_max / paginate.Progressive.step_pages + 1;
const layout_tick_ms = reader.layout_tick_us / std.time.us_per_ms;
/// The most pages the scenario book takes on any layout's screen, as `expect_laid_out`
/// checks.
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
    const longest_rereading_ms = read_page_ms + partly_read_page_ms + glance_page_ms +
        reread_page_ms;
    assert(longest_rereading_ms < taps.wifi_pause_ms);
}

/// A minute, in seconds: what a reading time counted under a sheet or the quick panel
/// would come to (`taps.a_minute`).
const a_minute_s = std.time.s_per_min;

/// Whether `seconds` read are the one minute on the page after a minute with something over
/// it (`covered_then_read`).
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
                const plain = try play(&.{});
                try expect(plain.breaks != 0, "no page breaks were saved");
                const bold = try play_on(.{ .bold_starts = true }, &.{});
                try expect(bold.breaks != 0, "no page breaks were saved with bold word starts");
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
            fn run() !void {
                const once = try play(&.{ read_page, forward });
                try expect(once.speed_pages == 1, "a page read didn't teach the speed");
                try expect(once.saved.speed_pages == 1, "the book's speed wasn't saved");
                try expect(once.saved.read_spans[0][1] > 0, "the words read weren't saved");
                const again = try play(&.{
                    read_page, forward, reread_page, back, reread_page, forward,
                });
                try expect(again.speed_pages == 1, "a page read again taught the speed");
                try expect(again.saved.speed_pages == 1, "a page read again taught the book's");
                try expect(again.saved.speed_ms == once.saved.speed_ms, "the book's time moved");
                const flicked = try play(&.{
                    forward,   forward, forward,   back,    back, back,
                    read_page, forward, read_page, forward,
                });
                try expect(flicked.speed_pages == 2, "a page flicked past taught nothing after");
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
                const close_question = above_sheet;
                const close_definition = above_sheet;
                const defined = [_]Step{
                    forward, a_word, lift, close_question, close_definition,
                };
                const set = defined ++ [_]Step{
                    top, tool(.text), tap_on(toolbar.close_under_sheet()),
                };
                const close = tap_on(goto_ui.lines.place(.close));
                const went = set ++ [_]Step{ top, tool(.goto), close };
                const busy_steps = went ++ [_]Step{
                    top,             tool(.more), tap_on(card.place_above()),
                    past_wifi_pause,
                };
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
                const slow_panel: World = .{ .panel_takes_time = true };
                const woke = try play_on(slow_panel, &.{ forward, lock_it, wake, taps.settle });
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
                const chapter_back = tool(.chapter_prev);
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
                const read_row = tap_on(more.place(.finished));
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
                const never_opened = try play(&.{});
                const mid_page = try play_on(.{ .read_before = .{ .para = 6, .byte = 120 } }, &.{
                    laid_out,
                });
                try expect_laid_out(mid_page);
                try expect(mid_page.breaks != 0, "no page breaks were saved");
                try expect(mid_page.breaks == never_opened.breaks, "the forced break was saved");
            }
        }.run,
    },
    .{
        .name = "a lock in the middle of every reader action, then reading on",
        .run = struct {
            fn run() !void {
                const a_word = try word_held(.{ .dictionary = true }, &.{forward});
                const w = a_word.act.hold;
                const middle = places.page.middle;
                try expect(middle.y > w.y, "the word isn't above the page's middle");
                const dragged_on: Step = .{ .act = .{ .drag = .{ .x = middle.x, .y = middle.y } } };
                const interrupt = [_]Step{ lock_it, lock_shown, wake, settle };
                const scrub = tap_on(toolbar.scrub_place(1, 2));
                const select_it = tap(w.x, w.y);
                const cases = [_][]const Step{
                    &.{ forward, a_word },
                    &.{ forward, a_word, dragged_on },
                    &.{ forward, a_word, lift },
                    &.{ forward, top, scrub },
                    &.{ forward, top, tool(.text), taps.size_step(1) },
                    &.{ forward, top, tool(.more), tap_on(more.place(.go_to_page)) },
                    &.{ forward, top, tool(.search) },
                    &.{ forward, top, tool(.goto) },
                    &.{ forward, top, tool(.more), tap_on(more.place(.details)) },
                    &.{ forward, a_word, lift, taps.highlight_button, select_it },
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
                const contents = try play_on(world, &.{
                    top, tool(.goto), tap_on(goto_ui.lines.place(.{ .row = 1 })),
                });
                const start = try play_on(world, &.{});
                try expect(!same_place(contents.saved, start.saved), "the contents didn't move");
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
        .name = "a book's tables are set in columns, their header over a line",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const book = try made_book.epub(
                    arena.allocator(),
                    &.{made_book.tables},
                    made_book.one_entry,
                );
                const world: World = .{ .custom_epub = book, .snapshot = .tables };
                const page = try play_on(world, &.{});
                try expect(page.looks_right, "the page of tables looks different");
            }
        }.run,
    },
    .{
        .name = "a book left inside a table's row opens with the whole row on its page",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                const chapters = [_][]const u8{made_book.tables};
                const book = try made_book.epub(alloc, &chapters, made_book.one_entry);
                const january = 3;
                const world: World = .{
                    .custom_epub = book,
                    .read_before = .{ .para = january, .byte = "January11Ice".len },
                    .pages_into = alloc,
                };
                const opened = try play_on(world, &.{settle});
                var row_starts = false;
                for (opened.shown) |slot| {
                    const one = slot orelse continue;
                    for (one.words) |w| {
                        row_starts = row_starts or (w.para == january and w.start == 0);
                    }
                }
                try expect(row_starts, "the row's first cell wasn't shown");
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
