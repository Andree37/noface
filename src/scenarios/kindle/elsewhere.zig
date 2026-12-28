//! A book the device's own software knows, sent to the Kindle: its place there and on
//! the reader's other devices. One the stock reader left later on this Kindle is opened
//! at; another device's later one is offered on a card; noface's own is kept there as
//! the book closes, and a sync asked for. An EPUB copied over the cable is never asked
//! about.
const std = @import("std");
const assert = std.debug.assert;
const kfx_book = @import("../../testing/kindle/kfx_book.zig");
const harness = @import("../harness.zig");
const FakeKindle = @import("../../testing/kindle/fake.zig").FakeKindle;
const Scenario = harness.Scenario;
const Snapshot = harness.Snapshot;
const expect = harness.expect;
const play_on = harness.play_on;
const taps = @import("../taps.zig");
const card_row = taps.card_row;
const settle = taps.settle;
const library_ui = @import("../../ui/library.zig");
const toolbar = @import("../../ui/toolbar.zig");
const catalog = @import("../../model/catalog.zig");
const device_book = @import("device_book.zig");
const world_model = @import("../../testing/world.zig");

/// The sent book, as the scenarios name it.
const sent = [_][]const u8{"book.kfx"};
/// The offer card's rows: Go there, then Stay here (screens/reader/outside_place.zig).
const offer_rows = 2;
const go_there = card_row(offer_rows, 0);
const stay_here = card_row(offer_rows, 1);
/// Long after any run: a place made then is always the later one.
const later_ms = 4_000_000_000_000;
/// The paragraph the places outside noface are at, well into the book.
const there_para = 20;

/// A database row: `dataset` (4 Amazon's latest, 8 this Kindle's own), the position of
/// paragraph `there_para`'s start, a later time, and the device that made it.
fn place_row(alloc: std.mem.Allocator, dataset: u32, device: []const u8) ![]const u8 {
    assert(dataset == 4 or dataset == 8);
    const texts = try kfx_book.paragraphs(alloc);
    const position = kfx_book.position_of(&texts, there_para);
    return std.fmt.allocPrint(alloc, "{d}|{d}|{d}|{s}\n", .{ dataset, position, later_ms, device });
}

/// The sent book, its places outside noface as `places` says.
fn sent_with(places: []const u8) harness.World {
    assert(places.len > 0);
    return .{
        .books = &sent,
        .book = .device_own,
        .device = .{ .reading_place = .{ .places = places } },
    };
}

/// The sent book as the Kindle's own list names it, in the scenario's folder, so the
/// library lists it as the device's, with the name its places are kept by.
const sent_listed = [_]catalog.Entry{.{
    .path = FakeKindle.run_book ++ sent[0],
    .title = "Sent",
    .author = "Sender",
    .percent = 0,
    .last = 0,
    .key = device_book.key,
    .kind = device_book.kind,
    .guid = device_book.guid,
}};

/// The library with the sent book in it, Wi-Fi connecting as `connects` says.
fn library_with_sent(alloc: std.mem.Allocator, connects: world_model.Connects) harness.World {
    return .{
        .library = true,
        .books = &sent,
        .book = .device_own,
        .device = .{ .catalog = .{ .books = &sent_listed }, .radio = .{ .connects = connects } },
        .sets_into = alloc,
    };
}

pub const all = [_]Scenario{
    .{
        .name = "a sent book closed back to the library asks a sync at once with Wi-Fi " ++
            "connected, else once it has connected",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                const open = [_]taps.Step{ taps.tap_in(library_ui.hero_rect(taps.width)), settle };
                const close = [_]taps.Step{ taps.top, taps.tool(.home), settle };
                const at_once = try play_on(library_with_sent(alloc, .at_once), &(open ++ close));
                try expect(at_once.seen.writes > 0, "the sent book's place wasn't kept");
                try expect(FakeKindle.sync_asked_in(at_once.seen.sets), "no sync at once");
                // Read past the Wi-Fi pause: closed, Wi-Fi back on but not connected yet
                const slow = library_with_sent(alloc, .after_a_while);
                const paused = open ++ [_]taps.Step{taps.past_wifi_pause} ++ close;
                const closed = try play_on(slow, &paused);
                try expect(closed.seen.radio.asked_off, "Wi-Fi wasn't paused in the book");
                try expect(!FakeKindle.sync_asked_in(closed.seen.sets), "asked unconnected");
                const lag_ms = world_model.connect_lag_us / std.time.us_per_ms;
                const connected = try play_on(slow, &(paused ++ [_]taps.Step{taps.wait(lag_ms)}));
                try expect(FakeKindle.sync_asked_in(connected.seen.sets), "never asked");
            }
        }.run,
    },
    .{
        .name = "a sent book opens at the place the stock reader left later on this Kindle, " ++
            "without asking",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const here = try place_row(arena.allocator(), 8, "Local");
                const kindle = sent_with(here);
                const r = try play_on(kindle, &.{settle});
                const opened_there = r.saved.para == there_para;
                try expect(opened_there, "it didn't open at the stock reader's place");
                try expect(r.saved.byte == 0, "it didn't open at the paragraph's start");
            }
        }.run,
    },
    .{
        .name = "another device's later place is offered as a sent book opens: Go there " ++
            "goes to it, Stay here keeps noface's",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const phone = try place_row(arena.allocator(), 4, "Phone");
                const kindle = sent_with(phone);
                const went = try play_on(kindle, &.{ settle, go_there });
                // At the page holding the phone's place, whose start the place keeps
                try expect(went.saved.para > 0, "Go there didn't go to the phone's place");
                try expect(went.saved.para <= there_para, "Go there went past the phone's place");
                const stayed = try play_on(kindle, &.{ settle, stay_here });
                try expect(stayed.saved.para == 0, "Stay here moved the place");
            }
        }.run,
    },
    .{
        .name = "closing a sent book keeps its place for Amazon and asks a sync; an EPUB " ++
            "copied over is never asked about",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                const kfx: harness.World = .{
                    .books = &sent,
                    .book = .device_own,
                    .sets_into = alloc,
                };
                const closed = try play_on(kfx, &.{settle});
                try expect(closed.seen.writes > 0, "the place wasn't kept for Amazon");
                try expect(FakeKindle.sync_asked_in(closed.seen.sets), "no sync was asked for");
                const epub = try play_on(.{ .sets_into = alloc }, &.{settle});
                try expect(epub.seen.writes == 0, "an EPUB's place was written for Amazon");
                const epub_synced = FakeKindle.sync_asked_in(epub.seen.sets);
                try expect(!epub_synced, "a sync was asked for an EPUB");
            }
        }.run,
    },
    .{
        .name = "the card offering another device's place looks as it should",
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const phone = try place_row(arena.allocator(), 4, "Phone");
                const r = try play_on(.{
                    .books = &sent,
                    .book = .device_own,
                    .device = .{ .reading_place = .{ .places = phone } },
                    .snapshot = Snapshot.offer,
                }, &.{settle});
                try expect(r.looks_right, "the offer card looks different");
            }
        }.run,
    },
    .{
        .name = "a book the Kindle lists without a key of the store's, open, has a menu " ++
            "without Mark as read, which nothing would keep",
        .needs = .initMany(&.{ .catalog, .store }),
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                var keyless = sent_listed;
                keyless[0].key = "";
                keyless[0].kind = "";
                var world = library_with_sent(arena.allocator(), .at_once);
                world.device.catalog.books = &keyless;
                world.snapshot = .@"menu-no-mark";
                const open = [_]taps.Step{ taps.tap_in(library_ui.hero_rect(taps.width)), settle };
                const r = try play_on(world, &(open ++ [_]taps.Step{
                    taps.top,
                    taps.tool(.more),
                    settle,
                }));
                try expect(r.opened[0], "the book wasn't opened");
                try expect(r.looks_right, "the menu without a mark looks different");
            }
        }.run,
    },
    .{
        .name = "a turn on past the last page marks a book the Kindle lists read, and says so, " ++
            "but one it lists without a key of the store's, whose mark nothing would keep",
        .needs = .initMany(&.{ .catalog, .store }),
        .run = struct {
            fn run() !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const last_page = taps.tap_on(toolbar.scrub_place(1, 1));
                const open = [_]taps.Step{ taps.tap_in(library_ui.hero_rect(taps.width)), settle };
                const to_last = open ++
                    [_]taps.Step{ taps.top, last_page, taps.lift, taps.page_middle, settle };
                for ([_]bool{ true, false }) |keyed| {
                    var listed = sent_listed;
                    if (!keyed) {
                        listed[0].key = "";
                        listed[0].kind = "";
                    }
                    var world = library_with_sent(arena.allocator(), .at_once);
                    world.device.catalog.books = &listed;
                    const there = try play_on(world, &to_last);
                    const past = try play_on(world, &(to_last ++ .{ taps.forward, settle }));
                    try expect(past.opened[0], "the book wasn't opened");
                    const said = past.screen_hash != there.screen_hash;
                    try expect(said == keyed, "said to be marked otherwise than it is");
                }
            }
        }.run,
    },
};
