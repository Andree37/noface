//! How the download of a book not on the device is getting on, for its tile and its card
//! (`Downloads.of`), by what the device said of it, when noface asked for it, and its catalog,
//! which alone says a book is here. And how the last sync went. Nothing of it is saved. Every
//! time is in seconds since the device booted.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("catalog.zig");
const sync_health = @import("sync_health.zig");
const Health = sync_health.Health;

/// How a book's download is getting on. Not how much of it is down: most are over between two
/// looks, and each step shown would be a refresh of the screen.
pub const Transfer = union(enum) {
    /// Asked for by noface a while ago, with nothing heard of it, or not lately.
    asked: Asked,
    /// Coming down, as the device or its catalog says; or, with when noface asked, taken to
    /// be, as the device hasn't said anything of it yet.
    downloading: ?Asked,
    /// All down, the device says, for as long as its catalog may take to list it.
    here,
    /// To be tried again `next_s`, if the device said when, and that's still to come.
    waiting: struct { why: sync_health.Why, next_s: ?u64 },
    /// For good, or never asked of the store for want of Wi-Fi: only asked for again does it
    /// come.
    failed: sync_health.Reason,
};

/// When noface asked for a book, and when the device next tries its downloads that a network
/// failed, if it has said.
pub const Asked = struct { at_s: u64, next_s: ?u64 };

/// How the last sync known of is doing, or went.
pub const Sync = union(enum) {
    /// None asked, and nothing heard of any.
    unknown,
    /// Asked for then, its end not heard yet.
    under_way: u64,
    /// Asked for then, its time over with no end heard.
    unheard: u64,
    /// Wanted, and never asked for: Wi-Fi didn't connect.
    unconnected,
    /// When it ended.
    worked: u64,
    failed: struct { reason: sync_health.Reason, at_s: u64 },
};

/// A book noface asked for, by its catalog key, with its GUID: when the reader asked, and
/// whether the store was (screens/online.zig `ask_download`).
const Ask = struct { key: catalog.Id, guid: catalog.Id, at_s: u64, sent: Sent = .held };

/// Whether the store was asked for a book the reader asked for, and when.
const Sent = union(enum) {
    /// Not yet: Wi-Fi is waited for, or the sync services' restart.
    held,
    at: u64,
    /// Given up on then, never asked: Wi-Fi didn't connect.
    unconnected: u64,

    /// When the store was asked, or `now_s` while it's still to be: a book's time to come
    /// down starts then. Null when it won't be.
    fn time_starts_s(sent: Sent, now_s: u64) ?u64 {
        return switch (sent) {
            .held => now_s,
            .at => |s| s,
            .unconnected => null,
        };
    }
};

/// The most books asked for that are kept, the one asked for longest ago making room: as many
/// as the transfers they're looked for among.
const asks_max = sync_health.transfers_max;
/// How long a book asked for is said to have been: a time of day names one moment for a
/// day.
const asked_s_max = std.time.s_per_day;
pub const Downloads = struct {
    asks: [asks_max]Ask = undefined,
    count: u32 = 0,
    /// When a sync was last wanted and not asked for, as Wi-Fi didn't connect: null once one
    /// is asked for.
    sync_unconnected_s: ?u64 = null,

    /// The reader asked for book `e` at `now_s`: the store hears of it then, or later
    /// (`sent`), and what `h` heard of its download before is over.
    pub fn asked(
        d: *Downloads,
        h: *Health,
        e: *const catalog.Entry,
        now_s: u64,
    ) void {
        assert(e.in_store());
        h.asked_afresh(e.key, e.guid, now_s);
        d.forget(e.key);
        const ask: Ask = .{ .key = .of(e.key), .guid = .of(e.guid), .at_s = now_s };
        const key_too_long = ask.key.len == 0;
        if (key_too_long) return;
        if (d.count == asks_max) d.forget_at(0);
        d.asks[d.count] = ask;
        d.count += 1;
        assert(d.asked_lately(e.key, now_s).?.at_s == now_s);
    }

    /// Noface asked the device to sync at `now_s`, which `h` listens for the end of.
    pub fn sync_asked(d: *Downloads, h: *Health, now_s: u64) void {
        assert(d.count <= asks_max);
        d.sync_unconnected_s = null;
        h.sync_asked(now_s);
        assert(h.ask != .none);
    }

    /// A sync was wanted, and isn't asked for at `now_s`: Wi-Fi didn't connect.
    pub fn sync_unconnected(d: *Downloads, now_s: u64) void {
        assert(d.count <= asks_max);
        d.sync_unconnected_s = now_s;
    }

    /// How the last sync is doing or went, as `h` heard, at `now_s`: the one noface asked for
    /// while no end is heard, or the last heard to end, which may be the device's own.
    pub fn sync_of(d: *const Downloads, h: *const Health, now_s: u64) Sync {
        if (d.sync_unconnected_s) |at_s| {
            assert(at_s <= now_s);
            const ended_s = switch (h.sync) {
                .unknown => 0,
                .worked => |w| w.at_s,
                .failed => |f| f.at_s,
            };
            const ended_since = ended_s > at_s;
            if (!ended_since) return .unconnected;
        } else switch (h.ask) {
            .none => {},
            .unheard => |at_s| {
                assert(at_s <= now_s);
                return .{ .unheard = at_s };
            },
            .asked, .under_way => |at_s| {
                assert(at_s <= now_s);
                const open = sync_health.sync_in_time(at_s, now_s);
                return if (open) .{ .under_way = at_s } else .{ .unheard = at_s };
            },
        }
        return switch (h.sync) {
            .unknown => .unknown,
            .worked => |w| .{ .worked = w.at_s },
            .failed => |f| .{ .failed = .{ .reason = f.reason, .at_s = f.at_s } },
        };
    }

    /// A print of what `of` tells every book's download by, `h`'s part among it: the same
    /// while only time passing would change what one reads.
    pub fn print(d: *const Downloads, h: *const Health) u64 {
        assert(d.count <= asks_max);
        var hasher: std.hash.Wyhash = .init(h.books_print());
        for (d.asks[0..d.count]) |*ask| {
            assert(ask.key.len > 0);
            hasher.update(ask.key.slice());
            hasher.update(std.mem.asBytes(&ask.at_s));
            hasher.update(@tagName(ask.sent));
            const sent_s: u64 = switch (ask.sent) {
                .held => 0,
                .at, .unconnected => |s| s,
            };
            hasher.update(std.mem.asBytes(&sent_s));
        }
        return hasher.final();
    }

    /// The store asked at `now_s` for the book of `key`, which the reader asked for: nothing
    /// to note when more were asked for since than are kept.
    pub fn sent(d: *Downloads, h: *Health, key: []const u8, now_s: u64) void {
        const i = d.ask_of(key) orelse return;
        const ask = &d.asks[i];
        assert(now_s >= ask.at_s);
        ask.sent = .{ .at = now_s };
        h.asked_afresh(key, ask.guid.slice(), now_s);
    }

    /// The store isn't asked for the book of `key`, which the reader asked for: given up on at
    /// `now_s`, as Wi-Fi didn't connect. Nothing to note for one no longer kept.
    pub fn unconnected(d: *Downloads, key: []const u8, now_s: u64) void {
        const i = d.ask_of(key) orelse return;
        const ask = &d.asks[i];
        assert(now_s >= ask.at_s);
        assert(ask.sent == .held);
        ask.sent = .{ .unconnected = now_s };
    }

    /// Book `e` is here, or was just taken off: neither the ask for it nor what `h` heard of
    /// its download says anything of it any more.
    pub fn over(d: *Downloads, h: *Health, e: *const catalog.Entry) void {
        const here_or_just_was = e.is_local();
        assert(here_or_just_was);
        d.forget(e.key);
        h.over(e.key, e.guid);
    }

    fn forget(d: *Downloads, key: []const u8) void {
        const i = d.ask_of(key) orelse return;
        d.forget_at(i);
        const was_its_only_ask = d.ask_of(key) == null;
        assert(was_its_only_ask);
    }

    /// Ask `i` taken out, the rest kept in the order they were asked: the first is the
    /// longest ago.
    fn forget_at(d: *Downloads, i: u32) void {
        assert(i < d.count);
        assert(d.count <= asks_max);
        std.mem.copyForwards(Ask, d.asks[i .. d.count - 1], d.asks[i + 1 .. d.count]);
        d.count -= 1;
    }

    /// A look at `now_s` was taken into `h`: what it heard of a book up to the second the store
    /// was asked for it is over, as no try is over in the one it's asked in.
    pub fn looked(d: *Downloads, h: *Health, now_s: u64) void {
        assert(d.count <= asks_max);
        var i = d.count;
        while (i > 0) {
            i -= 1;
            const ask = &d.asks[i];
            assert(ask.key.len > 0);
            const before_s = switch (ask.sent) {
                .held => now_s,
                .at, .unconnected => |s| s,
            };
            h.asked_afresh(ask.key.slice(), ask.guid.slice(), before_s);
            if (h.heard_here(ask.key.slice(), ask.guid.slice())) d.forget_at(i);
        }
    }

    /// How book `e`'s download is getting on at `now_s`, by what `h` heard since the store was
    /// asked for it: null for a book here, and for one nothing is known to be bringing.
    pub fn of(
        d: *const Downloads,
        h: *const Health,
        e: *const catalog.Entry,
        now_s: u64,
    ) ?Transfer {
        assert(d.count <= asks_max);
        if (e.is_local()) return null;
        const heard = h.heard_of(e.key, e.guid, now_s) orelse return d.unheard_of(h, e, now_s);
        return switch (heard.state) {
            .asked => d.unheard_of(h, e, now_s),
            .downloading => .{ .downloading = null },
            .here => {
                const catalog_may_be_behind = now_s -| heard.at_s < sync_health.quiet_s_max;
                return if (catalog_may_be_behind) .here else null;
            },
            .waiting => |w| .{ .waiting = .{ .why = w.why, .next_s = heard.next_s } },
            .failed => |reason| .{ .failed = reason },
        };
    }

    /// How the download of a book `h` says nothing of is getting on: coming if the catalog
    /// lists it so; or, asked for by noface, taken to be for a while, then only asked for.
    fn unheard_of(
        d: *const Downloads,
        h: *const Health,
        e: *const catalog.Entry,
        now_s: u64,
    ) ?Transfer {
        const listed_coming: ?Transfer =
            if (e.availability == .downloading) .{ .downloading = null } else null;
        const ask = d.asked_lately(e.key, now_s) orelse return listed_coming;
        const starts_s = ask.sent.time_starts_s(now_s) orelse return .{ .failed = .unconnected };
        if (listed_coming) |coming| return coming;
        assert(starts_s >= ask.at_s);
        const next_s = h.waiting_on_network(now_s).next_s;
        const asked_when: Asked = .{ .at_s = ask.at_s, .next_s = next_s };
        const may_be_heard_yet = now_s -| starts_s < sync_health.quiet_s_max;
        return if (may_be_heard_yet) .{ .downloading = asked_when } else .{ .asked = asked_when };
    }

    /// Noface's ask for the book of `key`, within the day before `now_s`.
    fn asked_lately(d: *const Downloads, key: []const u8, now_s: u64) ?*const Ask {
        const i = d.ask_of(key) orelse return null;
        assert(i < d.count);
        const at_s = d.asks[i].at_s;
        return if (now_s -| at_s < asked_s_max) &d.asks[i] else null;
    }

    fn ask_of(d: *const Downloads, key: []const u8) ?u32 {
        assert(d.count <= asks_max);
        for (d.asks[0..d.count], 0..) |*ask, i| {
            assert(ask.key.len > 0);
            if (std.mem.eql(u8, ask.key.slice(), key)) return @intCast(i);
        }
        return null;
    }
};

const testing = std.testing;

/// Now, in the tests: a few days since the device booted.
const test_now_s = 300_000;
const quiet_s = sync_health.quiet_s_max;
/// Coming down, by the device's or its catalog's word.
const told: Transfer = .{ .downloading = null };

/// A book of the store's, for the tests.
fn test_book(availability: catalog.Availability) catalog.Entry {
    return .{
        .path = "",
        .title = "T",
        .author = "",
        .percent = 0,
        .last = 0,
        .availability = availability,
        .key = "KEY1",
        .guid = "GUID1",
    };
}

/// `events` said at `now_s`, all read then.
fn hear(d: *Downloads, h: *Health, now_s: u64, events: []const sync_health.Event) void {
    for (events) |event| h.hear(event, now_s);
    h.caught_up(now_s);
    d.looked(h, now_s);
}

fn requested(number: u32, book: []const u8) sync_health.Event {
    return .{ .requested = .{ .id = .{ .run = 1, .number = number }, .book = .of(book) } };
}

fn ended(number: u32, end: sync_health.End) sync_health.Event {
    const id: sync_health.TransferId = .{ .run = 1, .number = number };
    return .{ .ended = .{ .id = id, .end = end, .on_network = true } };
}

fn timed_out(number: u32, after_s: u32) sync_health.Event {
    const retry: sync_health.Retry = .{ .after_s = after_s };
    return ended(number, .{ .put_off = .{ .why = .{ .network = .timed_out }, .retry = retry } });
}

/// A library's downloads as they're heard of, for the tests: one book of the store's.
const TestBook = struct {
    h: Health = .{},
    d: Downloads = .{},

    fn asked(b: *TestBook, now_s: u64) void {
        b.d.asked(&b.h, &test_book(.cloud), now_s);
    }

    fn sent(b: *TestBook, now_s: u64) void {
        b.d.sent(&b.h, "KEY1", now_s);
    }

    fn hears(b: *TestBook, now_s: u64, events: []const sync_health.Event) void {
        hear(&b.d, &b.h, now_s, events);
    }

    fn listed(b: *const TestBook, availability: catalog.Availability, now_s: u64) ?Transfer {
        return b.d.of(&b.h, &test_book(availability), now_s);
    }

    fn in_cloud(b: *const TestBook, now_s: u64) ?Transfer {
        return b.listed(.cloud, now_s);
    }
};

/// Taken to be coming down, as noface asked for it at `at_s`.
fn just_asked(at_s: u64) Transfer {
    return .{ .downloading = .{ .at_s = at_s, .next_s = null } };
}

test "a book asked for is taken to be coming, heard of or not, till the device says otherwise" {
    var b: TestBook = .{};
    const t = test_now_s;
    try testing.expectEqual(@as(?Transfer, null), b.in_cloud(t));
    b.asked(t);
    b.sent(t);
    try testing.expectEqual(just_asked(t), b.in_cloud(t + 1).?);
    b.hears(t + 5, &.{ requested(1, "KEY1"), requested(2, "GUID1") });
    try testing.expectEqual(just_asked(t), b.in_cloud(t + 5).?);
}

test "a download the network failed waits for its next try, and one refused has failed" {
    var b: TestBook = .{};
    const t = test_now_s;
    b.asked(t);
    b.sent(t);
    b.hears(t + 5, &.{ requested(1, "KEY1"), requested(2, "GUID1") });
    b.hears(t + 10, &.{timed_out(1, 300)});
    try testing.expectEqual(@as(?u64, t + 310), b.in_cloud(t + 20).?.waiting.next_s);
    b.hears(t + 310, &.{ ended(1, .completed), ended(2, .{ .failed = .refused }) });
    try testing.expectEqual(Transfer{ .failed = .refused }, b.in_cloud(t + 311).?);
}

test "asked for again, what failed before is old news, till the store hears of it too" {
    var b: TestBook = .{};
    const t = test_now_s;
    const failed = [_]sync_health.Event{
        requested(2, "GUID1"),
        ended(2, .{ .failed = .refused }),
    };
    b.hears(t, &failed);
    b.asked(t + 400);
    try testing.expectEqual(just_asked(t + 400), b.in_cloud(t + 400).?);
    b.hears(t + 405, &failed);
    try testing.expectEqual(just_asked(t + 400), b.in_cloud(t + 405).?);
    b.sent(t + 406);
    try testing.expectEqual(just_asked(t + 400), b.in_cloud(t + 406).?);
    const progress: sync_health.Event = .{ .progress = .{ .book = .of("KEY1"), .percent = 1 } };
    b.hears(t + 410, &.{ requested(3, "KEY1"), requested(4, "GUID1"), progress });
    try testing.expectEqual(told, b.in_cloud(t + 410).?);
}

test "a book's time to come down starts as the store hears of it, however long that takes" {
    var b: TestBook = .{};
    const t = test_now_s;
    b.asked(t);
    const held_s = t + 2 * quiet_s;
    try testing.expectEqual(just_asked(t), b.in_cloud(held_s).?);
    b.sent(held_s);
    try testing.expectEqual(just_asked(t), b.in_cloud(held_s + quiet_s - 1).?);
    try testing.expect(b.in_cloud(held_s + quiet_s).? == .asked);
}

test "a book all down is here till its catalog lists it, never coming again by an old listing" {
    var b: TestBook = .{};
    const t = test_now_s;
    b.asked(t);
    b.sent(t);
    b.hears(t + 15, &.{.{ .arrived = .of("KEY1") }});
    try testing.expectEqual(@as(?Transfer, null), b.listed(.local, t + 15));
    try testing.expectEqual(Transfer.here, b.in_cloud(t + 15).?);
    try testing.expectEqual(Transfer.here, b.listed(.downloading, t + 15).?);
    try testing.expectEqual(@as(u32, 0), b.d.count);
    try testing.expectEqual(@as(?Transfer, null), b.in_cloud(t + 15 + quiet_s));
    b.hears(t + 15 + quiet_s, &.{});
    const long_after = t + 15 + 9 * quiet_s;
    try testing.expectEqual(@as(?Transfer, null), b.listed(.downloading, long_after));
}

test "a book taken off again has nothing left said of its download" {
    var b: TestBook = .{};
    const t = test_now_s;
    b.hears(t, &.{ requested(4, "GUID1"), .{ .arrived = .of("KEY1") }, ended(4, .completed) });
    b.d.over(&b.h, &test_book(.local));
    try testing.expectEqual(@as(?Transfer, null), b.in_cloud(t));
}

test "a book the store was never asked for, Wi-Fi not connecting, says so till asked again" {
    var h: Health = .{};
    var d: Downloads = .{};
    const cloud = test_book(.cloud);
    const t = test_now_s;
    d.asked(&h, &cloud, t);
    const waiting = d.print(&h);
    const while_held = d.of(&h, &cloud, t + 30).?;
    try testing.expect(while_held == .downloading);
    d.unconnected("KEY1", t + 30);
    try testing.expect(d.print(&h) != waiting);
    const failed: Transfer = .{ .failed = .unconnected };
    try testing.expectEqual(failed, d.of(&h, &cloud, t + 30).?);
    try testing.expectEqual(failed, d.of(&h, &test_book(.downloading), t + 30).?);
}

test "a book never asked for that the device brings by itself is coming, and may be asked for" {
    var h: Health = .{};
    var d: Downloads = .{};
    const cloud = test_book(.cloud);
    const t = test_now_s;
    d.asked(&h, &cloud, t);
    d.unconnected("KEY1", t + 30);
    const progress: sync_health.Event = .{ .progress = .{ .book = .of("KEY1"), .percent = 1 } };
    hear(&d, &h, t + 60, &.{progress});
    try testing.expectEqual(told, d.of(&h, &cloud, t + 60).?);
    d.asked(&h, &cloud, t + 70);
    d.sent(&h, "KEY1", t + 70);
    try testing.expect(d.of(&h, &cloud, t + 70).?.downloading != null);
}

test "a sync is under way till one is heard to end, or its time is over" {
    var h: Health = .{};
    var d: Downloads = .{};
    const t = test_now_s;
    try testing.expectEqual(Sync.unknown, d.sync_of(&h, t));
    d.sync_asked(&h, t);
    hear(&d, &h, t + 1, &.{});
    try testing.expectEqual(Sync{ .under_way = t }, d.sync_of(&h, t + quiet_s - 1));
    const slept_through = t + quiet_s;
    try testing.expectEqual(Sync{ .unheard = t }, d.sync_of(&h, slept_through));
    h.sync_waited(t + quiet_s);
    try testing.expectEqual(Sync{ .unheard = t }, d.sync_of(&h, t + quiet_s));
    hear(&d, &h, t + quiet_s + 10, &.{.sync_worked});
    const worked: Sync = .{ .worked = t + quiet_s + 10 };
    try testing.expectEqual(worked, d.sync_of(&h, t + quiet_s + 10));
}

test "a sync that fails says why and when" {
    var h: Health = .{};
    var d: Downloads = .{};
    const again = test_now_s;
    d.sync_asked(&h, again);
    hear(&d, &h, again + 1, &.{});
    hear(&d, &h, again + 5, &.{ ended(1, .completed), .{ .sync_failed = .timed_out } });
    const failed = d.sync_of(&h, again + 10).failed;
    try testing.expectEqual(sync_health.Reason.timed_out, failed.reason);
    try testing.expectEqual(again + 5, failed.at_s);
}

test "a sync never asked for, for want of Wi-Fi, gives way to the device's own since" {
    var h: Health = .{};
    var d: Downloads = .{};
    const t = test_now_s;
    d.sync_unconnected(t);
    try testing.expectEqual(Sync.unconnected, d.sync_of(&h, t));
    hear(&d, &h, t + 100, &.{.sync_worked});
    try testing.expectEqual(Sync{ .worked = t + 100 }, d.sync_of(&h, t + 101));
}

test "the first look tells a book that failed, and the print moves only as one would read anew" {
    var h: Health = .{};
    var d: Downloads = .{};
    const cloud = test_book(.cloud);
    hear(&d, &h, test_now_s, &.{ requested(1, "KEY1"), ended(1, .{ .failed = .refused }) });
    try testing.expectEqual(Transfer{ .failed = .refused }, d.of(&h, &cloud, test_now_s).?);
    const before = d.print(&h);
    hear(&d, &h, test_now_s + 5, &.{});
    try testing.expectEqual(before, d.print(&h));
    hear(&d, &h, test_now_s + 9, &.{timed_out(1, 300)});
    try testing.expect(d.print(&h) != before);
}

test "a book whose transfer isn't known says when the device tries those waiting" {
    var h: Health = .{};
    var d: Downloads = .{};
    const cloud = test_book(.cloud);
    const t = test_now_s;
    d.asked(&h, &cloud, t);
    d.sent(&h, "KEY1", t);
    hear(&d, &h, t + 5, &.{ requested(7, "OTHER"), timed_out(7, 600) });
    const other_books_wait: ?u64 = t + 605;
    const first = d.of(&h, &cloud, t + 6).?.downloading.?;
    try testing.expectEqual(other_books_wait, first.next_s);
    const asked = d.of(&h, &cloud, t + quiet_s).?.asked;
    try testing.expectEqual(@as(u64, t), asked.at_s);
    try testing.expectEqual(other_books_wait, asked.next_s);
    const past = d.of(&h, &cloud, t + 605).?.asked;
    try testing.expectEqual(@as(?u64, null), past.next_s);
}

test "a book asked for a day ago and not heard of is no longer said to be" {
    var h: Health = .{};
    var d: Downloads = .{};
    const cloud = test_book(.cloud);
    const t = test_now_s;
    d.asked(&h, &cloud, t);
    d.sent(&h, "KEY1", t);
    try testing.expect(d.of(&h, &cloud, t + asked_s_max - 1) != null);
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t + asked_s_max));
}

test "out of date, what was heard gives way to what the catalog lists, with no look made" {
    var h: Health = .{};
    var d: Downloads = .{};
    const cloud = test_book(.cloud);
    const coming = test_book(.downloading);
    const t = test_now_s;
    try testing.expectEqual(told, d.of(&h, &coming, t).?);
    hear(&d, &h, t, &.{ requested(1, "KEY1"), timed_out(1, 300) });
    try testing.expect(d.of(&h, &cloud, t).? == .waiting);
    try testing.expect(d.of(&h, &coming, t).? == .waiting);
    const night = 8 * std.time.s_per_hour;
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t + night));
    try testing.expectEqual(told, d.of(&h, &coming, t + night).?);
}

/// The book's download refused, for the tests.
const test_refused = [_]sync_health.Event{
    requested(1, "KEY1"),
    requested(2, "GUID1"),
    ended(2, .{ .failed = .refused }),
};

test "a failure from before stays over the day after the book was asked for again" {
    var b: TestBook = .{};
    const t = test_now_s;
    b.hears(t, &test_refused);
    try testing.expect(b.in_cloud(t).? == .failed);
    b.asked(t + 390);
    b.sent(t + 390);
    try testing.expectEqual(@as(?Transfer, null), b.in_cloud(t + 390 + asked_s_max));
    const news = ended(2, .{ .failed = .other });
    b.hears(t + 500, &.{news});
    try testing.expectEqual(Transfer{ .failed = .other }, b.in_cloud(t + 500).?);
}

test "a failure from before stays over once the book came down unheard and was taken off" {
    var b: TestBook = .{};
    b.hears(test_now_s, &test_refused);
    b.d.over(&b.h, &test_book(.local));
    try testing.expectEqual(@as(?Transfer, null), b.in_cloud(test_now_s + 1));
}

test "a failure from before stays over once more books were asked for since than are kept" {
    var b: TestBook = .{};
    const t = test_now_s;
    b.hears(t, &test_refused);
    b.asked(t + 100);
    b.sent(t + 100);
    for (0..asks_max) |i| {
        var name: [8]u8 = undefined;
        var other = test_book(.cloud);
        other.key = try std.fmt.bufPrint(&name, "K{d}", .{i});
        other.guid = "";
        b.d.asked(&b.h, &other, t + 101);
    }
    try testing.expectEqual(@as(?Transfer, null), b.in_cloud(t + 102));
}

test "more books asked for than are kept: the ones asked for last are" {
    var h: Health = .{};
    var d: Downloads = .{};
    for (0..asks_max + 2) |i| {
        var name: [8]u8 = undefined;
        var other = test_book(.cloud);
        other.key = try std.fmt.bufPrint(&name, "K{d}", .{i});
        d.asked(&h, &other, test_now_s);
    }
    try testing.expectEqual(@as(u32, asks_max), d.count);
    var book = test_book(.cloud);
    book.key = "K1";
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &book, test_now_s));
    book.key = "K2";
    try testing.expect(d.of(&h, &book, test_now_s) != null);
}
