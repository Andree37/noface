//! A sent book's highlights on a Kindle that keeps notes, and on one that keeps none (never
//! signed in to an account, so it has no notes database): the first's go to the Kindle's
//! own notes, for its own reader and Amazon's sync; the second's to noface's own file,
//! as an EPUB's do, never switched off for want of a database.
const harness = @import("../harness.zig");
const Scenario = harness.Scenario;
const World = harness.World;
const expect = harness.expect;
const play_on = harness.play_on;
const word_held = harness.word_held;
const taps = @import("../taps.zig");
const away_from_word = taps.away_from_word;
const highlight_button = taps.highlight_button;
const lift = taps.lift;
const settle = taps.settle;

/// The sent book, as the scenarios name it.
const sent = [_][]const u8{"book.kfx"};

pub const all = [_]Scenario{
    .{
        .name = "a sent book's highlight goes to the Kindle's own notes, or to noface's " ++
            "own file on a Kindle that keeps none",
        .run = struct {
            fn run() !void {
                // A dictionary there, so holding a word opens its sheet straight away
                const kept: World = .{ .books = &sent, .book = .device_own, .dictionary = true };
                var none = kept;
                none.device.notes.absent = true;
                // Held once the book has opened, as a sent book takes a moment longer
                const opened = settle;
                const a_word = try word_held(kept, &.{opened});
                const highlight = [_]taps.Step{
                    opened, a_word, lift, highlight_button, away_from_word,
                };
                const plain = try play_on(kept, &.{});
                const on_kindle = try play_on(kept, &highlight);
                try expect(on_kindle.seen.writes > plain.seen.writes, "the Kindle wasn't given it");
                const in_file = on_kindle.highlights > 0;
                try expect(!in_file, "a highlight the Kindle keeps went to a file");
                const own = try play_on(none, &highlight);
                try expect(own.highlights == 1, "the highlight wasn't kept without a database");
            }
        }.run,
    },
};
