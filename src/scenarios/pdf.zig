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
const forward = taps.forward;
const tap_on = taps.tap_on;
const typed = taps.typed;
const wait = taps.wait;

/// The test PDF, as the scenarios name its file.
const pdf_books = [_][]const u8{"pages.pdf"};
const pdf_world: World = .{ .books = &pdf_books, .book = .pdf };

pub const all = [_]Scenario{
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
        .name = "the library lists a PDF by the title it gives itself, and opens it",
        .run = struct {
            // Assertions: one thing to know, whether the PDF found by its title opened
            fn run() !void {
                var world = pdf_world;
                world.library = true;
                const search_books = tap_on(library_ui.place(.search));
                const first_found = tap_on(search_sheet.place_row(0));
                const r = try play_on(world, &(.{search_books} ++
                    typed("three pages") ++ .{ first_found, wait(2_000) }));
                try expect(r.opened[0], "the PDF found by its title wasn't opened");
            }
        }.run,
    },
};
