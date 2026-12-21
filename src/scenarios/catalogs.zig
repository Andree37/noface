//! The catalogs on the Sources page: listed below the reading lists, one removed, and
//! one browsed, its sections and its pages of books. The web they reach is the
//! scenario's own, written here: a catalog served at Project Gutenberg's address, which
//! Sources lists until it's removed, with books and words of its own, never Gutenberg's.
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
const test_books = @import("../testdata/books.zig");

/// Time for a page of a catalog to come: Wi-Fi on the first tick, the page read on the
/// next, a second each, and room to spare.
const page_ms = 4 * std.time.ms_per_s;

/// Row `index` of the page shown tapped, and its page waited for.
fn opened(index: u32) [4]Step {
    return .{ tap_on(goto_ui.place(.{ .row = index })), settle, wait(page_ms), settle };
}

/// The back link tapped, and the page it goes back to waited for.
const back = [_]Step{ taps.list_back_to_library, settle, wait(page_ms), settle };

/// Sources opened and its first row, the catalog listed, browsed: following nothing, the
/// catalog is that row. Its root's rows: its search, then Popular and Poetry.
const root = taps.open_sources ++ opened(0);
/// The Popular section, its first page: two books, then its next page.
const popular = root ++ opened(1);

/// The world the catalog is reached in.
const online: World = .{
    .library = true,
    .device = .{ .radio = .{ .online = true } },
    .web = .{ .pages = &catalog_web },
};

pub const all = [_]Scenario{
    .{
        .name = "a catalog held on Sources asks first, then is removed, and stays removed",
        .run = struct {
            fn run() !void {
                const world: World = .{ .library = true };
                // Following nothing, the catalog listed until it's removed is the first row
                const row = goto_ui.place(.{ .row = 0 });
                const held = taps.open_sources ++ .{ hold(row.x, row.y), lift, settle };
                var asking_world = world;
                asking_world.snapshot = .@"catalog-remove";
                const asking = try play_on(asking_world, &held);
                try expect(asking.looks_right, "the question to remove a catalog looks different");
                const listed = try play_on(world, &taps.open_sources);
                const removed = try play_on(world, &(held ++ .{ card_row(2, 0), settle }));
                try expect(removed.screen_hash != listed.screen_hash, "the catalog stayed");
                const cancelled = try play_on(world, &(held ++ .{ card_row(2, 1), settle }));
                try expect(cancelled.screen_hash == listed.screen_hash, "Cancel removed it");
                // Sources opened again: still gone
                const library = .{ taps.list_back_to_library, settle };
                const again = held ++ .{ card_row(2, 0), settle } ++ library ++ taps.open_sources;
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
                const next = try play_on(online, &(popular ++ opened(2)));
                try expect(next.screen_hash != books.screen_hash, "Next page showed no other");
                const up = try play_on(online, &(popular ++ opened(2) ++ back));
                try expect(up.screen_hash == sections.screen_hash, "Back didn't go up");
            }
        }.run,
    },
    .{
        .name = "a catalog that can't be reached says why, and its back link leaves it",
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
                const closed = try play_on(world, &(taps.open_sources ++ .{
                    taps.list_back_to_library,
                    settle,
                }));
                try expect(left.screen_hash == closed.screen_hash, "Library didn't leave it");
            }
        }.run,
    },
};

/// The catalog Sources lists until it's removed (opds_catalogs.zig), at its address.
const root_address = "https://www.gutenberg.org/ebooks.opds/";

/// The scenario's catalog: its root, two sections, the first two pages long, a book on
/// each page and one only sold, its search, and its books' files; and another catalog.
const catalog_web = [_]World.Web.Page{
    .{ .address = root_address, .body =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Scenario Library</title>
    \\<link rel="self" type="application/atom+xml;profile=opds-catalog;kind=navigation"
    \\ href="/ebooks.opds/"/>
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
    \\<summary>A reader finds a lamp that lights only the pages still to be read, and
    \\follows its glow through three plain chapters to the last line of the book.</summary>
    \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
    \\ href="/files/novel.epub"/>
    \\<link rel="http://opds-spec.org/acquisition/buy" type="application/epub+zip"
    \\ href="/buy/novel.epub"/></entry>
    \\<entry><title>Only Sold</title><author><name>Bea Seller</name></author>
    \\<link rel="http://opds-spec.org/acquisition/buy" type="application/epub+zip"
    \\ href="/buy/sold.epub"/><link rel="alternate" type="text/html" href="/sold"/></entry>
    \\</feed>
    },
    .{ .address = root_address ++ "popular?page=2", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Popular</title>
    \\<link rel="prev" href="/ebooks.opds/popular"/>
    \\<entry><title>Three Pages</title><author><name>Cy Printer</name></author>
    \\<link rel="http://opds-spec.org/acquisition/open-access" type="application/pdf"
    \\ href="/files/pages.pdf"/></entry></feed>
    },
    .{ .address = "https://www.gutenberg.org/osd.xml", .body =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
    \\<ShortName>Scenario Library</ShortName>
    \\<Url type="application/atom+xml;profile=opds-catalog"
    \\ template="https://www.gutenberg.org/search?q={searchTerms}&amp;p={startPage?}"/>
    \\</OpenSearchDescription>
    },
    .{ .address = "https://www.gutenberg.org/search?q=novel&p=1", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Found: novel</title>
    \\<entry><title>A Short Novel</title><author><name>Ann Writer</name></author>
    \\<link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
    \\ href="/files/novel.epub"/></entry></feed>
    },
    .{ .address = "https://www.gutenberg.org/files/novel.epub", .body = test_books.scenario },
    .{ .address = "https://www.gutenberg.org/files/pages.pdf", .body = test_books.pages },
    // Another catalog, found from its address typed in the library's search
    .{ .address = "https://books.example/opds", .body =
    \\<feed xmlns="http://www.w3.org/2005/Atom"><title>Books Example</title>
    \\<entry><title>New</title><link rel="subsection"
    \\ type="application/atom+xml;profile=opds-catalog" href="/opds/new"/></entry></feed>
    },
};
