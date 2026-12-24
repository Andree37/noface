//! Running mode: moving on by itself, its taps, its pause, and holding the device awake.
const std = @import("std");
const settings_model = @import("../model/settings.zig");
const assert = std.debug.assert;
const running_model = @import("../model/running.zig");
const phrases = @import("../model/phrases.zig");
const toolbar = @import("../ui/toolbar.zig");
const aa = @import("../ui/aa.zig");
const made_book = @import("made_book.zig");
const harness = @import("harness.zig");
const World = harness.World;
const Scenario = harness.Scenario;
const expect = harness.expect;
const play = harness.play;
const play_on = harness.play_on;
const same_place = harness.same_place;
const word_held = harness.word_held;
const taps = @import("taps.zig");
const Step = taps.Step;
const back = taps.back;
const forward = taps.forward;
const lift = taps.lift;
const lock_it = taps.lock_it;
const pause_button = taps.pause_button;
const pause_resume = taps.pause_resume;
const pause_stop = taps.pause_stop;
const pause_tap = taps.pause_tap;
const pause_text_settings = taps.pause_text_settings;
const tap_on = taps.tap_on;
const running_middle = taps.running_middle;
const start_running = taps.start_running;
const wait = taps.wait;
const settle = taps.settle;
const wake = taps.wake;

/// Running on for `count` phrases at least, whatever the pace: each the longest a phrase
/// stays (`phrases.phrase_us_max`).
fn phrases_on(comptime count: u32) Step {
    assert(count > 0);
    return wait(count * phrase_ms_max);
}
const phrase_ms_max = phrases.phrase_us_max / std.time.us_per_ms;

/// A tap after one that acted: past the guard against a bump (`running.touch_gap_us`),
/// and within the shortest phrase (`phrases.phrase_us_min`), so it lands on the phrase
/// the first moved to, or on the first since running began.
const tap_after = wait((running_model.touch_gap_us + phrases.phrase_us_min) / 2 /
    std.time.us_per_ms);

comptime {
    assert(running_model.touch_gap_us < phrases.phrase_us_min);
}

pub const all = [_]Scenario{
    .{
        .name = "running moves on through the book by itself, and stopping leaves the " ++
            "reader's settings as they were, at the place it reached",
        .run = struct {
            fn run() !void {
                const start = try play(&.{});
                // A few minutes on the treadmill, then stopped from the pause card
                const steps = start_running ++ [_]Step{ phrases_on(6), pause_tap, pause_stop };
                const ran = try play(&steps);
                try expect(!same_place(start.saved, ran.saved), "the place didn't move on");
                try expect(!ran.awake_at_end, "the device was still held awake after Stop");
                const own: settings_model.Settings = .{};
                const back_as_were = std.meta.eql(ran.settings, own);
                try expect(back_as_were, "the reader's settings came back changed");
                const saved_as_were = std.meta.eql(ran.saved_settings, own);
                try expect(saved_as_were, "the reader's settings were saved changed");
                // Pages gone past at the running pace say nothing of the speed in the hand
                try expect(ran.speed_pages == 0, "running taught the reader's speed");
                try expect(ran.running_pace != null, "running had no pace");
                // Leaving the book while running ends it too
                const left = try play(&(start_running ++ [_]Step{phrases_on(2)}));
                const left_own = std.meta.eql(left.saved_settings, own);
                try expect(left_own, "leaving running changed the reader's settings");
            }
        }.run,
    },
    .{
        .name = "while running, a tap goes on at once and quickens the pace, going back " ++
            "slows it, and a second touch right after the first is let go",
        .run = struct {
            fn run() !void {
                const first = running_model.first_pace(.{});
                const turned = start_running ++ [_]Step{ settle, forward };
                const on = try play(&turned);
                const on_pace = on.running_pace orelse
                    return expect(false, "no pace after going on");
                try expect(on_pace > first, "going on early didn't quicken the pace");
                const went_back = try play(&(turned ++ [_]Step{ tap_after, back }));
                const back_pace = went_back.running_pace orelse
                    return expect(false, "no pace after going back");
                try expect(back_pace < on_pace, "going back didn't slow it");
                // Two taps a second apart, and two a moment apart, of which one counts
                const two = try play(&(turned ++ [_]Step{ tap_after, forward }));
                const bumped = try play(&(turned ++ [_]Step{forward}));
                try expect(same_place(bumped.saved, on.saved), "a bump right after a tap acted");
                const second = !same_place(two.saved, on.saved);
                try expect(second, "a second tap a second later didn't go on");
            }
        }.run,
    },
    .{
        .name = "while running, holding a word neither looks it up nor highlights it",
        .run = struct {
            fn run() !void {
                const a_word = try word_held(.{ .dictionary = true }, &.{});
                const steps = start_running ++ [_]Step{ settle, a_word, lift };
                const held = try play_on(.{ .dictionary = true }, &steps);
                try expect(!held.looked_up, "a hold looked a word up");
                try expect(held.highlights == 0, "a hold highlighted");
            }
        }.run,
    },
    .{
        .name = "the card, the pause button and the middle column stop the phrase's " ++
            "timer, and each carries on",
        .run = struct {
            fn run() !void {
                // Paused long enough to have gone through many phrases: the place stays
                const paused = [_]Step{ tap_after, pause_tap, phrases_on(8) };
                const held = try play(&(start_running ++ paused));
                const still = try play(&(start_running ++ [_]Step{tap_after}));
                try expect(same_place(held.saved, still.saved), "the place moved on while paused");
                const resumed = try play(&(start_running ++ [_]Step{
                    tap_after, pause_tap, pause_resume, phrases_on(6),
                }));
                try expect(!same_place(resumed.saved, still.saved), "Resume didn't carry on");
                // The pause button stops the phrase where it is, and again carries on
                const tapped = [_]Step{ settle, pause_button };
                const just_paused = try play(&(start_running ++ tapped));
                const stopped = tapped ++ [_]Step{phrases_on(8)};
                const button_held = try play(&(start_running ++ stopped));
                const held_there = same_place(button_held.saved, just_paused.saved);
                try expect(held_there, "the place moved on when paused");
                const going = [_]Step{ tap_after, pause_button, phrases_on(6) };
                const button_resumed = try play(&(start_running ++ stopped ++ going));
                const went_on = !same_place(button_resumed.saved, button_held.saved);
                try expect(went_on, "the pause button didn't carry on");
                // The middle column, the screen's height, pauses as the button does
                const middle = [_]Step{ settle, running_middle, phrases_on(8) };
                const middle_held = try play(&(start_running ++ middle));
                const tapped_middle = [_]Step{ settle, running_middle };
                const middle_tapped = try play(&(start_running ++ tapped_middle));
                const middle_there = same_place(middle_held.saved, middle_tapped.saved);
                try expect(middle_there, "the place moved on when paused from the middle");
            }
        }.run,
    },
    .{
        .name = "running holds the device awake only while it goes on: not paused, nor at " ++
            "the book's end, where it stays after a lock",
        .run = struct {
            fn run() !void {
                const going = try play_on(.{ .read_before = .{ .para = 120 } }, &(start_running ++
                    [_]Step{settle}));
                try expect(going.awake_at_end, "the device wasn't held awake while running");
                const paused = try play(&(start_running ++ [_]Step{ settle, running_middle }));
                try expect(!paused.awake_at_end, "the device was held awake while paused");
                // Near the book's end: run past its last phrase, then lock and wake
                const ending: World = .{ .read_before = near_end };
                const to_end = start_running ++ [_]Step{phrases_on(near_end_phrases)};
                const ended = try play_on(ending, &to_end);
                try expect(!ended.awake_at_end, "the device was held awake at the book's end");
                const relocked = try play_on(ending, &(to_end ++
                    [_]Step{ lock_it, wake, phrases_on(2) }));
                try expect(same_place(relocked.saved, ended.saved), "the end moved after a lock");
            }
        }.run,
    },
    .{
        .name = "locking while the pause card is up leaves running paused, and the device " ++
            "free to sleep under the lock",
        .run = struct {
            fn run() !void {
                const card_up = start_running ++ [_]Step{ settle, pause_tap };
                const locked = try play(&(card_up ++ [_]Step{lock_it}));
                try expect(!locked.awake_at_end, "the device was held awake under the lock");
                // Unlocked a while later: still where the card stopped it
                const before = try play(&card_up);
                const unlocked = try play(&(card_up ++ [_]Step{ lock_it, wake, phrases_on(3) }));
                const kept = same_place(unlocked.saved, before.saved);
                try expect(kept, "running went on after the lock");
                try expect(!unlocked.awake_at_end, "the device was held awake while paused");
            }
        }.run,
    },
    .{
        .name = "locking while running lets the device sleep, and it's held awake again " ++
            "once unlocked",
        .run = struct {
            fn run() !void {
                const going = start_running ++ [_]Step{settle};
                const locked = try play(&(going ++ [_]Step{lock_it}));
                try expect(!locked.awake_at_end, "the device was held awake under the lock");
                const unlocked = try play(&(going ++ [_]Step{ lock_it, wake, settle }));
                try expect(unlocked.awake_at_end, "running after unlocking let the device sleep");
            }
        }.run,
    },
    .{
        .name = "the card's Resume carries on after the pause button stopped, and a tap " ++
            "back with nothing before leaves the pace",
        .run = struct {
            fn run() !void {
                const stopped = start_running ++ [_]Step{ settle, pause_button };
                const held = try play(&stopped);
                const resumed = try play(&(stopped ++ [_]Step{
                    tap_after, pause_tap, pause_resume, phrases_on(3),
                }));
                try expect(!same_place(resumed.saved, held.saved), "Resume didn't carry on");
                try expect(resumed.awake_at_end, "Resume left the device free to sleep");
                // The first phrase since running began has none before it to go back to
                const first = running_model.first_pace(.{});
                const backed = try play(&(start_running ++ [_]Step{ tap_after, back }));
                const backed_pace = backed.running_pace orelse
                    return expect(false, "no pace after a back tap");
                try expect(backed_pace == first, "a back tap with nothing before slowed");
            }
        }.run,
    },
    .{ .name = "running through a book of one short paragraph", .run = struct {
        fn run() !void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const book = try made_book.one_paragraph(arena.allocator());
            _ = try play_on(.{ .custom_epub = book }, &taps.running_through);
        }
    }.run },
    .{ .name = "running through a book of only pictures", .run = struct {
        fn run() !void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const pictures = &.{ made_book.picture, made_book.picture };
            const book = try made_book.epub(arena.allocator(), pictures, made_book.one_entry);
            _ = try play_on(.{ .custom_epub = book }, &taps.running_through);
        }
    }.run },
    .{
        .name = "a text size changed from running's pause card at the book's end " ++
            "shows the book's last words, not a blank page after them",
        .run = struct {
            fn run() !void {
                // Near the book's end: run past its last phrase, then the text settings
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const close = tap_on(toolbar.close_under_sheet());
                const steps = start_running ++ [_]Step{
                    phrases_on(near_end_phrases), pause_tap,         pause_text_settings,
                    taps.font_tab,                taps.largest_size, lift,
                    settle,                       close,             settle,
                };
                const looked: World = .{ .read_before = near_end, .pages_into = arena.allocator() };
                const r = try play_on(looked, &steps);
                try expect(r.settings.size == aa.size_row.steps - 1, "the size didn't change");
                try expect(!harness.blank_page_shown(r.shown), "a page with no words was shown");
            }
        }.run,
    },
};

/// A place near the scenario book's end: its last three paragraphs, of some sixty words
/// each, which running at its first pace goes through within `near_end_phrases` of
/// the longest a phrase may stay, on any screen.
const near_end: harness.ReadBefore = .{ .para = 120 };
const near_end_phrases = 15;
