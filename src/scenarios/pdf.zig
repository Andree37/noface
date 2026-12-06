//! PDFs copied over the cable: found by the library under their own title, opened, and
//! read a page at a time, each page drawn as the file lays it out, the place kept.
const harness = @import("harness.zig");
const World = harness.World;
const Scenario = harness.Scenario;
const expect = harness.expect;
const play_on = harness.play_on;
const library_ui = @import("../ui/library.zig");
const search_sheet = @import("../ui/search_sheet.zig");
const taps = @import("taps.zig");
const enter = taps.enter;
const forward = taps.forward;
const tap_in = taps.tap_in;
const tap_on = taps.tap_on;
const typed = taps.typed;
const word_held = harness.word_held;
const lift = taps.lift;
const highlight_button = taps.highlight_button;
const away_from_word = taps.away_from_word;
const wait = taps.wait;
const settle = taps.settle;
const lock_it = taps.lock_it;

/// The test PDF, as the scenarios name its file.
const pdf_books = [_][]const u8{"pages.pdf"};
const pdf_world: World = .{ .books = &pdf_books, .book = .pdf };

/// The locked test PDF, the only book: the library's hero.
const locked_books = [_][]const u8{"locked.pdf"};
const locked_world: World = .{ .books = &locked_books, .book = .locked_pdf, .library = true };

pub const all = [_]Scenario{
    .{
        .name = "a locked PDF asks for its password, again after a wrong one, and opens " ++
            "with the right one",
        .run = struct {
            fn run() !void {
                const hero = tap_in(library_ui.hero_rect(taps.width));
                const asked = [_]taps.Step{ hero, wait(1_000) };
                const wrong = typed("nope") ++ .{ enter, wait(1_000) };
                const right = typed("user") ++ .{ enter, settle };
                const refused = try play_on(locked_world, &(asked ++ wrong));
                try expect(!refused.opened[0], "a wrong password opened the book");
                const opened = try play_on(locked_world, &(asked ++ wrong ++ right));
                try expect(opened.opened[0], "the right password didn't open the book");
            }
        }.run,
    },
    .{
        .name = "a PDF opens at its first page, drawn, and its pages turn, the place kept",
        .run = struct {
            fn run() !void {
                const opened = try play_on(pdf_world, &.{wait(500)});
                try expect(opened.saved.para == 0, "it didn't open at its first page");
                const turned = try play_on(pdf_world, &.{ wait(500), forward, forward });
                try expect(turned.saved.para == 2, "two turns didn't reach its third page");
                const changed = turned.screen_hash != opened.screen_hash;
                try expect(changed, "the page drawn didn't change");
            }
        }.run,
    },
    .{
        .name = "a PDF's pages read and measured are saved as the device locks, never as " ++
            "its first page shows, which no tap then waits on",
        .run = struct {
            fn run() !void {
                const opened = try play_on(pdf_world, &.{ wait(500), forward, settle });
                const early = opened.fixed_saved_at_end;
                try expect(!early, "the PDF's reading was saved while it was read");
                const locked = try play_on(pdf_world, &.{ wait(500), forward, lock_it, settle });
                try expect(locked.fixed_saved_at_end, "the PDF's reading wasn't saved at the lock");
            }
        }.run,
    },
    .{
        .name = "a word held on a PDF's page is looked up, and highlighted by its button",
        .run = struct {
            fn run() !void {
                var world = pdf_world;
                world.dictionary = true;
                const a_word = try word_held(world, &.{wait(500)});
                const r = try play_on(world, &.{
                    wait(500), a_word, lift, highlight_button, away_from_word,
                });
                try expect(r.looked_up, "the dictionary wasn't opened");
                try expect(r.highlights == 1, "the word wasn't highlighted");
            }
        }.run,
    },
    .{
        .name = "the library lists a PDF by the title it gives itself, and opens it",
        .run = struct {
            // Assertions: one thing to know, whether the PDF found by its title opened
            fn run() !void {
                var world = pdf_world;
                world.library = true;
                const search_books = tap_on(library_ui.place(.search));
                const first_found = tap_on(search_sheet.place_row(0));
                const r = try play_on(world, &(.{search_books} ++
                    typed("three pages") ++ .{ first_found, settle }));
                try expect(r.opened[0], "the PDF found by its title wasn't opened");
            }
        }.run,
    },
};
