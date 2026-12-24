//! The catalogs on the Sources page: listed below the reading lists, one removed, and
//! one browsed, its sections, its pages of books, a book saved from its card or its
//! row, or from the page of its editions it leads to, and its search; and one found
//! from its address typed in the library's search, a book of it got from its complete
//! entry, and a section of it offering no Download. The web they reach is the
//! scenario's own, written here: a catalog served at Project Gutenberg's address, which
//! Sources lists until it's removed, with books and words of its own,
//! never Gutenberg's.
const std = @import("std");
const harness = @import("harness.zig");
const World = harness.World;
const Scenario = harness.Scenario;
const expect = harness.expect;
const play_on = harness.play_on;
const taps = @import("taps.zig");
const Step = taps.Step;
const settle = taps.settle;
const hold = taps.hold;
const lift = taps.lift;
const card_row = taps.card_row;
const tap_on = taps.tap_on;
const wait = taps.wait;
const goto_ui = @import("../ui/goto.zig");
const opds_browse = @import("../screens/opds_browse.zig");
const keyboard = @import("../ui/keyboard.zig");
const library_ui = @import("../ui/library.zig");
const search_sheet = @import("../ui/search_sheet.zig");
const test_books = @import("../testdata/books.zig");
const opds_catalogs = @import("../opds_catalogs.zig");
const source_lines = @import("../source_lines.zig");
const file = @import("../sys/file.zig");
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const path_in = @import("../base/path.zig").path_in;

/// Time for a page of a catalog to come: Wi-Fi on the first tick, the page read on the
/// next, a second each, and room to spare.
const page_ms = 4 * std.time.ms_per_s;

/// Row `index` of the catalog's page shown tapped, and its page waited for.
fn opened(index: u32) [4]Step {
    return .{ tap_on(goto_ui.two_lines.place(.{ .row = index })), settle, wait(page_ms), settle };
}

/// The catalog on row `index` of Sources tapped, and its first page waited for.
fn browsed(index: u32) [4]Step {
    return .{ tap_on(goto_ui.lines.place(.{ .row = index })), settle, wait(page_ms), settle };
}

/// Entry row `index` of the catalog's page shown, its Download tapped, and its book
/// waited for: its complete entry first, where that's what it gives.
fn downloaded(index: u32) [4]Step {
    return .{ tap_on(goto_ui.row_button.place(index)), settle, wait(2 * page_ms), settle };
}

/// Entry row `index` of the page shown tapped: its card.
fn card_of(index: u32) [2]Step {
    return .{ tap_on(goto_ui.two_lines.place(.{ .row = index })), settle };
}

/// A book's card's Download, its first row, under what it's said to be about.
const download = card_row(opds_browse.card_rows_count, 0);

/// The back link tapped, and the page it goes back to waited for.
const back = [_]Step{ taps.list_back_to_library, settle, wait(page_ms), settle };
/// From the catalog's sections, back to Sources, which it was opened from, then the
/// library.
const leave_sources = [_]Step{ taps.list_back_to_library, settle } ++
    .{ taps.list_back_to_library, settle };

/// Sources opened and its first row, the catalog listed, browsed: following nothing, the
/// catalog is that row. Its root's rows: its search, then Popular and Poetry.
const root = taps.open_sources ++ browsed(0);
/// The Popular section, its first page: three books, then its next page.
/// The Search row, the first of a page of the catalog whose line gives its search.
const search_row = tap_on(goto_ui.two_lines.place(.{ .row = 0 }));
const popular = root ++ opened(1);
/// The rows of Popular's first page, under the Search row its line's search gives every
/// page: a book, one only sold, one leading to the page of its editions, as Project
/// Gutenberg lists its books, then Next page; of its next page, under Search and
/// Previous page, a book offered only as a PDF, then three whose complete entries give
/// no file: one only sold, one a web page, one a feed of two books; and of the page of
/// its editions, under Search, the one given freely, the one only sold having nowhere to
/// go.
const popular_rows = .{ .novel = 1, .sold = 2, .editions = 3, .next = 4 };
const next_rows = .{ .pdf = 2, .kept = 3, .page = 4, .two = 5 };
const edition_rows = .{ .free = 1 };

/// The world the catalog is reached in.
const online: World = .{
    .library = true,
    .device = .{ .radio = .{ .online = true } },
    .web = .{ .pages = &catalog_web },
};

/// The first catalog on Sources held, following nothing, its card asking what to do: its
/// rows Search address, Remove catalog and Cancel.
const held_first = taps.open_sources ++ [_]Step{ hold(first_row.x, first_row.y), lift, settle };
const first_row = goto_ui.lines.place(.{ .row = 0 });
const search_address_row = card_row(3, 0);
const remove_row = card_row(3, 1);
const cancel_row = card_row(3, 2);
/// How long the place a search address gives its words is, to take it out.
const words_place_len = "{searchTerms}".len;

pub const all = [_]Scenario{
    .{
        .name = "a catalog's search address set on Sources is typed from its line's, refused " ++
            "without the words' place, and searched by once it's saved",
        .run = struct {
            fn run() !void {
                const typing = held_first ++ .{ search_address_row, settle };
                var typing_world = online;
                typing_world.snapshot = .@"catalog-search-address";
                const typed = try play_on(typing_world, &typing);
                try expect(typed.looks_right, "the search address typed looks different");
                // Its words' place taken out: refused, said under the bar, still typing
                const cut: [words_place_len]Step = @splat(taps.backspace);
                const refused = try play_on(online, &(typing ++ cut ++ .{ taps.enter, settle }));
                const unfinished = try play_on(online, &(typing ++ cut));
                try expect(refused.screen_hash != unfinished.screen_hash, "it wasn't refused");
                // Changed and saved: the catalog searched by it from then on
                const saved = typing ++ taps.typed("x") ++ .{ taps.enter, settle };
                const sources = try play_on(online, &saved);
                const listed = try play_on(online, &taps.open_sources);
                try expect(sources.screen_hash == listed.screen_hash, "Sources wasn't back");
                const searched = saved ++ browsed(0) ++ .{ search_row, settle } ++
                    taps.typed("novel") ++ .{ taps.enter, settle, wait(page_ms), settle };
                const found = try play_on(online, &searched);
                var unserved_world = online;
                unserved_world.web = .{ .pages = &unchanged_web };
                const unserved = try play_on(unserved_world, &searched);
                try expect(found.screen_hash != unserved.screen_hash, "its old address was used");
            }
        }.run,
    },
    .{
        .name = "a catalog held on Sources asks first, then is removed, and stays removed",
        .run = struct {
            fn run() !void {
                const world: World = .{ .library = true };
                // Following nothing, the catalog listed until it's removed is the first row
                const row = goto_ui.lines.place(.{ .row = 0 });
                const held = taps.open_sources ++ .{ hold(row.x, row.y), lift, settle };
                var asking_world = world;
                asking_world.snapshot = .@"catalog-remove";
                const asking = try play_on(asking_world, &held);
                try expect(asking.looks_right, "the question to remove a catalog looks different");
                const listed = try play_on(world, &taps.open_sources);
                const removed = try play_on(world, &(held ++ .{ remove_row, settle }));
                try expect(removed.screen_hash != listed.screen_hash, "the catalog stayed");
                const cancelled = try play_on(world, &(held ++ .{ cancel_row, settle }));
                try expect(cancelled.screen_hash == listed.screen_hash, "Cancel removed it");
                // Sources opened again: still gone
                const library = .{ taps.list_back_to_library, settle };
                const again = held ++ .{ remove_row, settle } ++ library ++ taps.open_sources;
                const reopened = try play_on(world, &again);
                try expect(reopened.screen_hash == removed.screen_hash, "the catalog came back");
            }
        }.run,
    },
    .{
        .name = "a catalog tapped on Sources lists its sections, a section its books; Next " ++
            "page shows the next of them, and Back the sections again",
        .run = struct {
            fn run() !void {
                var root_world = online;
                root_world.snapshot = .catalog;
                const sections = try play_on(root_world, &root);
                try expect(sections.looks_right, "the catalog's sections look different");
                try expect(!sections.opened[0], "a book opened for the catalog");
                var books_world = online;
                books_world.snapshot = .@"catalog-books";
                const books = try play_on(books_world, &popular);
                try expect(books.looks_right, "a section's books look different");
                const next = try play_on(online, &(popular ++ opened(popular_rows.next)));
                try expect(next.screen_hash != books.screen_hash, "Next page showed no other");
                const up = try play_on(online, &(popular ++ opened(popular_rows.next) ++ back));
                try expect(up.screen_hash == sections.screen_hash, "Back didn't go up");
            }
        }.run,
    },
    .{
        .name = "a catalog that can't be reached says why, and its back link goes back to " ++
            "Sources, which it was opened from",
        .run = struct {
            fn run() !void {
                const world: World = .{
                    .library = true,
                    .device = .{ .radio = .{ .online = true } },
                };
                const failed = try play_on(world, &root);
                const reached = try play_on(online, &root);
                try expect(failed.screen_hash != reached.screen_hash, "it said nothing");
                const left = try play_on(world, &(root ++ .{ taps.list_back_to_library, settle }));
                const sources = try play_on(world, &taps.open_sources);
                try expect(left.screen_hash == sources.screen_hash, "Sources wasn't back");
            }
        }.run,
    },
    .{
        .name = "a book's card shows its cover once it's come, its author and what it's " ++
            "about, with Download for a book given freely, and none for one only sold",
        .run = struct {
            fn run() !void {
                var card_world = online;
                card_world.snapshot = .@"catalog-book";
                const novel = try play_on(card_world, &(popular ++ card_of(popular_rows.novel)));
                try expect(novel.looks_right, "a book's card looks different");
                // A cover that's no picture: the card shows without one
                var coverless_world = online;
                coverless_world.web = .{ .pages = &coverless_web };
                const coverless = popular ++ card_of(popular_rows.novel);
                const plain = try play_on(coverless_world, &coverless);
                try expect(plain.screen_hash != novel.screen_hash, "its cover wasn't drawn");
                // Download keeps its place, its book saved as from a card without a cover
                const got = coverless ++ .{ download, settle, wait(page_ms), settle };
                const plain_got = try play_on(coverless_world, &got);
                const covered = popular ++ card_of(popular_rows.novel) ++
                    .{ download, settle, wait(page_ms), settle };
                const covered_got = try play_on(online, &covered);
                try expect(plain_got.screen_hash == covered_got.screen_hash, "Download moved");
                const sold = try play_on(online, &(popular ++ card_of(popular_rows.sold)));
                try expect(sold.screen_hash != novel.screen_hash, "Only Sold offers Download");
                // Its row in Download's place says why, and closes the card, nothing got
                const sold_tapped = popular ++ card_of(popular_rows.sold) ++ .{ download, settle };
                const tapped = try play_on(online, &sold_tapped);
                const page = try play_on(online, &popular);
                try expect(tapped.screen_hash == page.screen_hash, "a book only sold came");
            }
        }.run,
    },
    .{
        .name = "Download saves a book in the catalog's folder in Catalogs, an EPUB, or a " ++
            "PDF for one offered only as that, and the library shows it once the catalog's left",
        .run = struct {
            fn run() !void {
                const leave = back ++ leave_sources;
                const got = popular ++ card_of(popular_rows.novel) ++
                    .{ download, settle, wait(page_ms), settle };
                var saved_world = online;
                saved_world.snapshot = .@"catalog-saved";
                const saved = try play_on(saved_world, &(got ++ leave));
                try expect(saved.looks_right, "the library with the book saved looks different");
                const none = try play_on(online, &(popular ++ leave));
                try expect(saved.screen_hash != none.screen_hash, "no book was saved");
                // The next page's book, a PDF alone, after Previous page's row
                const pdf = popular ++ opened(popular_rows.next) ++ card_of(next_rows.pdf) ++
                    .{ download, settle, wait(page_ms), settle };
                const pdf_saved = try play_on(online, &(pdf ++ leave));
                try expect(pdf_saved.screen_hash != none.screen_hash, "no PDF was saved");
                try expect(pdf_saved.screen_hash != saved.screen_hash, "the PDF saved an EPUB");
            }
        }.run,
    },
    .{
        .name = "Download on a book's row saves it without its card, then says Saved; one " ++
            "leading to its editions offers none, its row's end opening its editions, whose " ++
            "edition given freely its own row's Download saves",
        .run = struct {
            fn run() !void {
                const leave = back ++ leave_sources;
                const carded = popular ++ card_of(popular_rows.novel) ++
                    .{ download, settle, wait(page_ms), settle } ++ leave;
                const by_card = try play_on(online, &carded);
                const by_row = popular ++ downloaded(popular_rows.novel) ++ leave;
                const row_saved = try play_on(online, &by_row);
                try expect(row_saved.screen_hash == by_card.screen_hash, "the row saved another");
                // Saved, its row says so: its button's place opens its card, nothing got
                const once = popular ++ downloaded(popular_rows.novel);
                const again = try play_on(online, &(once ++ downloaded(popular_rows.novel)));
                const carded_again = try play_on(online, &(once ++ card_of(popular_rows.novel)));
                try expect(again.screen_hash == carded_again.screen_hash, "it was got again");
                // Its editions' row's end opens them, as its row does
                const editions_page = popular ++ opened(popular_rows.editions);
                const editions_shown = try play_on(online, &editions_page);
                const at_end = try play_on(online, &(popular ++ downloaded(popular_rows.editions)));
                try expect(at_end.screen_hash == editions_shown.screen_hash, "it offered Download");
                const editions = editions_page ++ downloaded(edition_rows.free);
                var editions_world = online;
                editions_world.snapshot = .@"catalog-row-saved";
                const said = try play_on(editions_world, &editions);
                try expect(said.looks_right, "a row's book saved looks different");
                try expect(!said.opened[0], "a book opened for the catalog");
                const none = try play_on(online, &(popular ++ leave));
                const edition_saved = try play_on(online, &(editions ++ back ++ leave));
                try expect(edition_saved.screen_hash != none.screen_hash, "no edition was saved");
                try expect(edition_saved.screen_hash != by_card.screen_hash, "it saved the novel");
            }
        }.run,
    },
    .{
        .name = "a book whose file is only in its complete entry opens its card, never a " ++
            "page, and Download on its row or its card saves the file that entry gives",
        .run = struct {
            fn run() !void {
                const leave = back ++ leave_sources;
                // Its New section, under the root's Search row; the book its one row, the
                // section naming no search
                const new = other_root ++ opened(1);
                const page = try play_on(online, &new);
                // Its row tapped: its card, never a page fetched
                const carded = try play_on(online, &(new ++ card_of(0)));
                try expect(carded.screen_hash != page.screen_hash, "no card opened");
                const none = try play_on(online, &(new ++ leave));
                const by_row = try play_on(online, &(new ++ downloaded(0) ++ leave));
                try expect(by_row.screen_hash != none.screen_hash, "no book was saved");
                const by_card = new ++ card_of(0) ++
                    .{ download, settle, wait(2 * page_ms), settle } ++ leave;
                const card_saved = try play_on(online, &by_card);
                try expect(card_saved.screen_hash == by_row.screen_hash, "the card saved another");
            }
        }.run,
    },
    .{
        .name = "Download on a book whose complete entry gives no file says the catalog " ++
            "doesn't give it freely, nothing got: an entry only sold, a page, several books",
        .run = struct {
            fn run() !void {
                const leave = back ++ leave_sources;
                const next_page = popular ++ opened(popular_rows.next);
                const page = try play_on(online, &next_page);
                const none = try play_on(online, &(next_page ++ leave));
                inline for (.{ next_rows.kept, next_rows.page, next_rows.two }) |row| {
                    const said = try play_on(online, &(next_page ++ downloaded(row)));
                    try expect(said.screen_hash != page.screen_hash, "it said nothing");
                    try expect(!said.opened[0], "a book opened for the catalog");
                    const left = try play_on(online, &(next_page ++ downloaded(row) ++ leave));
                    try expect(left.screen_hash == none.screen_hash, "a book was saved");
                }
            }
        }.run,
    },
    .{
        .name = "a section below a catalog's root, its link naming no kind, offers no " ++
            "Download: its row's end opens its page, as its row does, nothing got",
        .run = struct {
            fn run() !void {
                const leave = back ++ leave_sources;
                const new = other_root ++ opened(1);
                const section = 1; // Under the book in its complete entry
                const page = try play_on(online, &new);
                const opened_page = try play_on(online, &(new ++ opened(section)));
                try expect(opened_page.screen_hash != page.screen_hash, "its page didn't open");
                const at_end = try play_on(online, &(new ++ downloaded(section)));
                try expect(at_end.screen_hash == opened_page.screen_hash, "it offered Download");
                // Nothing saved: the library as after its page opened by its row, as long
                const by_row = new ++ opened(section) ++ .{wait(page_ms)} ++ back ++ leave;
                const none = try play_on(online, &by_row);
                const after = new ++ downloaded(section) ++ back ++ leave;
                const left = try play_on(online, &after);
                try expect(left.screen_hash == none.screen_hash, "a book was saved");
            }
        }.run,
    },
    .{
        .name = "A book saved is noted by its entry's address and its file: the catalog " ++
            "browsed again says Saved on its row, got from its card, its row, or its row on " ++
            "the page of its editions",
        .run = struct {
            fn run() !void {
                const leave = back ++ leave_sources;
                const by_card = popular ++ card_of(popular_rows.novel) ++
                    .{ download, settle, wait(page_ms), settle } ++ leave;
                const by_row = popular ++ downloaded(popular_rows.novel) ++ leave;
                const editions = popular ++ opened(popular_rows.editions);
                const by_editions = editions ++ downloaded(edition_rows.free) ++ back ++ leave;
                // How it's got, the page it's then shown on, and its row there
                const ways = .{
                    .{ by_card, popular, popular_rows.novel },
                    .{ by_row, popular, popular_rows.novel },
                    .{ by_editions, editions, edition_rows.free },
                };
                inline for (ways) |way| {
                    const page = way[1];
                    const fresh = try play_on(online, &page);
                    // Browsed again, by a new browsing that reads what was noted
                    const again = way[0] ++ way[1];
                    const shown = try play_on(online, &again);
                    try expect(shown.screen_hash != fresh.screen_hash, "its row offers Download");
                    // Its button's place opens its card: nothing got again
                    const tapped = try play_on(online, &(again ++ downloaded(way[2])));
                    const carded = try play_on(online, &(again ++ card_of(way[2])));
                    try expect(tapped.screen_hash == carded.screen_hash, "it was got again");
                }
            }
        }.run,
    },
    .{
        .name = "A book saved from a catalog and taken off the device since offers Download " ++
            "again, and gets it; one still there says Saved",
        .run = struct {
            fn run() !void {
                const fresh = try play_on(online, &popular);
                var gone_world = online;
                gone_world.left_before = novel_noted;
                const gone = try play_on(gone_world, &popular);
                try expect(gone.screen_hash == fresh.screen_hash, "its row says Saved");
                // Its Download gets it, as the first did
                const got = popular ++ downloaded(popular_rows.novel);
                const got_again = try play_on(gone_world, &got);
                const got_first = try play_on(online, &got);
                try expect(got_again.screen_hash == got_first.screen_hash, "it wasn't got");
                // Its book still there: Saved, its button's place opening its card
                var kept_world = online;
                kept_world.left_before = novel_kept;
                const kept = try play_on(kept_world, &popular);
                try expect(kept.screen_hash != fresh.screen_hash, "its row offers Download");
                const tapped = popular ++ downloaded(popular_rows.novel);
                const tapped_kept = try play_on(kept_world, &tapped);
                const carded = try play_on(kept_world, &(popular ++ card_of(popular_rows.novel)));
                try expect(tapped_kept.screen_hash == carded.screen_hash, "it was got again");
            }
        }.run,
    },
    .{
        .name = "Search on a catalog's page takes the words typed, and its results are found " ++
            "where the template its line gives says, a book among them",
        .run = struct {
            fn run() !void {
                const typing = root ++ .{ search_row, settle } ++
                    taps.typed("novel");
                var typing_world = online;
                typing_world.snapshot = .@"catalog-search";
                const typed = try play_on(typing_world, &typing);
                try expect(typed.looks_right, "the search's words look different");
                // Its results, a page, never the description its pages name
                const found = typing ++ .{ taps.enter, settle, wait(page_ms), settle };
                var results_world = online;
                results_world.snapshot = .@"catalog-results";
                const results = try play_on(results_world, &found);
                try expect(results.looks_right, "the search's results look different");
                // Back goes up to the page searched from
                const sections = try play_on(online, &root);
                const up = try play_on(online, &(found ++ back));
                try expect(up.screen_hash == sections.screen_hash, "Back didn't go up");
            }
        }.run,
    },
    .{
        .name = "a catalog whose line gives no search is searched where its OpenSearch " ++
            "description says, and one that can't be read says so, the page kept",
        .run = struct {
            fn run() !void {
                const searched = other_root ++ .{ search_row, settle } ++
                    taps.typed("novel") ++ .{ taps.enter, settle, wait(2 * page_ms), settle };
                const results = try play_on(online, &searched);
                const page = try play_on(online, &other_root);
                try expect(results.screen_hash != page.screen_hash, "no results came");
                // A page where its description should be, the web's last
                const broken = catalog_web[0 .. catalog_web.len - 1].* ++ [_]World.Web.Page{.{
                    .address = other_description,
                    .body = "<html><body>Moved</body></html>",
                }};
                var world = online;
                world.web = .{ .pages = &broken };
                const unread = try play_on(world, &searched);
                try expect(unread.screen_hash != page.screen_hash, "it said nothing");
                try expect(unread.screen_hash != results.screen_hash, "it found something");
            }
        }.run,
    },
    .{
        .name = "a catalog's address typed in the library's search is found as a catalog, " ++
            "and Add catalog lists it on Sources",
        .run = struct {
            fn run() !void {
                var found_world = online;
                found_world.snapshot = .@"catalog-found";
                const found = try play_on(found_world, &catalog_found);
                try expect(found.looks_right, "the catalog found looks different");
                // Its one entry shown, then Add catalog and Cancel
                const added = catalog_found ++ .{ card_row(3, 1), settle } ++ taps.open_sources;
                const listed = try play_on(online, &added);
                const before = try play_on(online, &taps.open_sources);
                try expect(listed.screen_hash != before.screen_hash, "no catalog was added");
                try expect(!listed.opened[0], "a book opened for the catalog");
            }
        }.run,
    },
};

/// The catalog Sources lists until it's removed (opds_catalogs.zig), at its address.
const root_address = "https://www.gutenberg.org/ebooks.opds/";

/// The novel on Popular's first page as a download of it saves it: its entry's address,
/// its file's, which it has no other; its catalog's folder, named after its title; and
/// its file's name, its title's.
const novel_address = "https://www.gutenberg.org/files/novel.epub";
const novel_folder = "Project Gutenberg";
const novel_file = "A Short Novel.epub";

/// The novel noted as saved from the catalog by an earlier run in `dir`, its book taken
/// off the device since.
fn novel_noted(dir: [:0]const u8) !void {
    const catalog_key = source_lines.key(root_address);
    opds_catalogs.note_saved(dir, catalog_key, novel_address, novel_folder, novel_file);
}

/// The novel noted as saved by an earlier run in `dir`, and its book there still.
fn novel_kept(dir: [:0]const u8) !void {
    try novel_noted(dir);
    var catalogs_buffer: [file.own_path_bytes_max]u8 = undefined;
    const catalogs = try path_in(&catalogs_buffer, dir, opds_catalogs.folder_name);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try path_in(&folder_buffer, catalogs, novel_folder);
    for ([_][:0]const u8{ catalogs, folder }) |made| {
        if (os.failed(linux.mkdir(made, 0o755))) return error.CantWrite;
    }
    var book_buffer: [file.own_path_bytes_max]u8 = undefined;
    const book = try path_in(&book_buffer, folder, novel_file);
    if (!file.write_small(book, test_books.novel)) return error.CantWrite;
}

/// The scenario's catalog: its root, two sections, the first two pages long, a book on
/// each page and one only sold, its search, and its books' files; and another catalog.
const catalog_web = [_]World.Web.Page{
    .{ .address = root_address, .body =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Scenario Library</title>
    \\<link rel="self" type="application/atom+xml;profile=opds-catalog;kind=navigation"
    \\ href="/ebooks.opds/"/><link rel="start" href="/ebooks.opds/"/>
    \\<link rel="search" type="application/opensearchdescription+xml" href="/osd.xml"/>
    \\<entry><title>Popular</title><link rel="subsection"
    \\ type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="popular"/>
    \\</entry>
    \\<entry><title>Poetry</title><link rel="subsection"
    \\ type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="poetry"/>
    \\</entry></feed>
    },
    .{ .address = root_address ++ "popular", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Popular</title>
    \\<link rel="next" href="/ebooks.opds/popular?page=2"/>
    \\<entry><title>A Short Novel</title><author><name>Ann Writer</name></author>
    \\<dc:identifier>urn:isbn:978-0-306-40615-7</dc:identifier>
    \\<summary>A reader finds a lamp that lights only the pages still to be read, and
    \\follows its glow through three plain chapters to the last line of the book.</summary>
    \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
    \\ href="/files/novel.epub" title="EPUB, no images"/>
    \\<link rel="http://opds-spec.org/acquisition/buy" type="application/epub+zip"
    \\ href="/buy/novel.epub"/><link rel="http://opds-spec.org/image/thumbnail"
    \\ type="image/png" href="/covers/novel.png"/></entry>
    \\<entry><title>Only Sold</title><author><name>Bea Seller</name></author>
    \\<link rel="http://opds-spec.org/acquisition/buy" type="application/epub+zip"
    \\ href="/buy/sold.epub"/><link rel="alternate" type="text/html" href="/sold"/></entry>
    \\<entry><title>Notes and Pictures</title><content type="text">Di Editor</content>
    \\<link type="application/atom+xml;profile=opds-catalog" rel="subsection"
    \\ href="/ebooks/notes.opds"/></entry>
    \\</feed>
    },
    // A book's page of its editions, as Gutenberg's are: one only sold, then its EPUB
    .{ .address = "https://www.gutenberg.org/ebooks/notes.opds", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Notes and Pictures</title>
    \\<entry><title>Notes and Pictures</title>
    \\<link rel="http://opds-spec.org/acquisition/buy" type="application/epub+zip"
    \\ href="/buy/notes.epub"/></entry>
    \\<entry><title>Notes and Pictures</title>
    \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
    \\ href="/files/notes.epub"/></entry></feed>
    },
    .{ .address = "https://www.gutenberg.org/files/notes.epub", .body = test_books.notes },
    .{ .address = "https://www.gutenberg.org/covers/novel.png", .body = test_books.cover },
    // Complete entries (OPDS 1.2, 5.1) that give no file freely: an entry document only
    // sold, a web page where one was named, and a feed of two books, not one entry
    .{ .address = "https://www.gutenberg.org/ebooks/unfree.opds", .body =
    \\<entry xmlns="http://www.w3.org/2005/Atom"><title>Kept Back</title>
    \\<link rel="http://opds-spec.org/acquisition/buy" type="application/epub+zip"
    \\ href="/buy/kept.epub"/></entry>
    },
    .{ .address = "https://www.gutenberg.org/ebooks/page.opds", .body =
    \\<!DOCTYPE html><html><head><title>Only a Page</title></head><body>
    \\<a href="/files/novel.epub">A Short Novel</a></body></html>
    },
    .{ .address = "https://www.gutenberg.org/ebooks/two.opds", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Two in One</title>
    \\<entry><title>A Short Novel</title>
    \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
    \\ href="/files/novel.epub"/></entry>
    \\<entry><title>Notes and Pictures</title>
    \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
    \\ href="/files/notes.epub"/></entry></feed>
    },
    .{ .address = root_address ++ "popular?page=2", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Popular</title>
    \\<link rel="prev" href="/ebooks.opds/popular"/>
    \\<entry><title>Three Pages</title><author><name>Cy Printer</name></author>
    \\<link rel="http://opds-spec.org/acquisition/open-access" type="application/pdf"
    \\ href="/files/pages.pdf"/></entry>
    \\<entry><title>Kept Back</title><author><name>Kay Keeper</name></author>
    \\<link rel="alternate" type="application/atom+xml;type=entry;profile=opds-catalog"
    \\ href="/ebooks/unfree.opds"/></entry>
    \\<entry><title>Only a Page</title>
    \\<link rel="alternate" type="application/atom+xml;type=entry;profile=opds-catalog"
    \\ href="/ebooks/page.opds"/></entry>
    \\<entry><title>Two in One</title>
    \\<link rel="alternate" type="application/atom+xml;type=entry;profile=opds-catalog"
    \\ href="/ebooks/two.opds"/></entry></feed>
    },
    // Its results at the template its line gives (opds_catalogs.zig), never the
    // description its pages name
    .{ .address = "https://www.gutenberg.org/ebooks/search.opds/?query=novel", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Found: novel</title>
    \\<entry><title>A Short Novel</title><author><name>Ann Writer</name></author>
    \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
    \\ href="/files/novel.epub"/></entry></feed>
    },
    // Its results at a search address set on Sources, its words with an x after them
    .{ .address = "https://www.gutenberg.org/ebooks/search.opds/?query=novelx", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Found: novel, x</title>
    \\<entry><title>A Short Novel</title><author><name>Ann Writer</name></author>
    \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
    \\ href="/files/novel.epub"/></entry></feed>
    },
    .{ .address = "https://www.gutenberg.org/files/novel.epub", .body = test_books.novel },
    .{ .address = "https://www.gutenberg.org/files/pages.pdf", .body = test_books.pages },
    // Another catalog, found from its address typed in the library's search, searched
    // where its description says
    .{ .address = "https://books.example/opds", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Books Example</title>
    \\<link rel="search" type="application/opensearchdescription+xml" href="/osd.xml"/>
    \\<entry><title>New</title><link rel="subsection"
    \\ type="application/atom+xml;profile=opds-catalog" href="/opds/new"/></entry></feed>
    },
    .{ .address = "https://books.example/search?q=novel&p=1", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Found: novel</title>
    \\<entry><title>An Example Novel</title><author><name>Ex Ample</name></author>
    \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
    \\ href="/files/novel.epub"/></entry></feed>
    },
    // Its New section: a book whose acquisitions are only in its complete entry (OPDS
    // 1.2, 5.1), an entry document of its own, then a section of its author's books
    .{ .address = "https://books.example/opds/new", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>New</title>
    \\<entry><title>A Complete Novel</title><author><name>Ex Ample</name></author>
    \\<link rel="alternate" type="application/atom+xml;type=entry;profile=opds-catalog"
    \\ href="/opds/entry/1"/></entry>
    \\<entry><title>Ann Writer</title><content type="text">1 book</content>
    \\<link type="application/atom+xml;type=feed;profile=opds-catalog"
    \\ href="/opds/authors/1"/></entry></feed>
    },
    // An author's section, as Calibre's are, its link naming no kind
    .{ .address = "https://books.example/opds/authors/1", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Ann Writer</title>
    \\<entry><title>An Author's Novel</title><author><name>Ann Writer</name></author>
    \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
    \\ href="/files/novel.epub"/></entry></feed>
    },
    .{ .address = "https://books.example/opds/entry/1", .body =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<entry xmlns="http://www.w3.org/2005/Atom"><title>A Complete Novel</title>
    \\<author><name>Ex Ample</name></author>
    \\<link rel="self" type="application/atom+xml;type=entry;profile=opds-catalog"
    \\ href="/opds/entry/1"/>
    \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
    \\ href="/files/complete.epub"/></entry>
    },
    .{ .address = "https://books.example/files/complete.epub", .body = test_books.novel },
    // Last, as a scenario puts a broken one in its place
    .{ .address = other_description, .body =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
    \\<ShortName>Books Example</ShortName>
    \\<Url type="application/atom+xml;profile=opds-catalog"
    \\ template="https://books.example/search?q={searchTerms}&amp;p={startPage?}"/>
    \\</OpenSearchDescription>
    },
};

/// The catalog's web with its book's cover no picture.
const coverless_web = served_otherwise("/covers/novel.png", "Not a picture");
/// The catalog's web with no page at the address a search address changed on Sources
/// gives its results at.
const unchanged_web = served_otherwise("?query=novelx", "<html><body>Moved</body></html>");

/// The catalog's web with the page at the address ending `end` saying `body` instead.
fn served_otherwise(
    comptime end: []const u8,
    comptime body: []const u8,
) [catalog_web.len]World.Web.Page {
    var pages = catalog_web;
    var changed = 0;
    for (&pages) |*p| {
        if (!std.mem.endsWith(u8, p.address, end)) continue;
        p.body = body;
        changed += 1;
    }
    if (changed != 1) @compileError("no one page of the catalog's web ends " ++ end);
    return pages;
}

/// Where the other catalog's search description is.
const other_description = "https://books.example/osd.xml";

/// The other catalog added from the library's search (`catalog_found`), then browsed
/// from Sources, its row after the first catalog's.
const other_root = catalog_found ++ .{ card_row(3, 1), settle } ++ taps.open_sources ++
    browsed(1);

/// The other catalog's address typed into the library's search, and its row to follow
/// a list tapped: the card finds a catalog's page there, Wi-Fi and the page a second
/// each.
const catalog_found = steps: {
    // Each key's place is worked out here, a search of the keyboard's every key
    @setEvalBranchQuota(100_000);
    const symbols = tap_on(keyboard.place(.{ .layer = .symbols }));
    const letters = tap_on(keyboard.place(.{ .layer = .letters }));
    break :steps [_]Step{tap_on(library_ui.place(.search))} ++ taps.typed("books") ++
        [_]Step{ symbols, tap_on(keyboard.place(.{ .char = '.' })), letters } ++
        taps.typed("example") ++
        [_]Step{ symbols, tap_on(keyboard.place(.{ .char = '/' })), letters } ++
        taps.typed("opds") ++
        [_]Step{ tap_on(search_sheet.place_row(1)), settle, wait(page_ms), settle };
};
