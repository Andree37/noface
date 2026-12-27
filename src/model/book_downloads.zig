//! How the download of a book not on the device is getting on, for its tile and its card:
//! what the device last said of it (sync_health.zig), when noface asked for it, and what
//! the device's catalog lists, in one answer (`Downloads.of`). An overlay on the library
//! as it's shown: nothing of it is saved, and the catalog alone says a book is here.
//!
//! What the device said is timed by the clock its account is written with, whose zone
//! isn't known; what noface asked, and the times a screen shows, are by noface's own.
//! They're joined by the least the two were seen apart as a look caught up with the account
//! (`caught_up`): the last thing said was said some time before it was read, seconds at
//! most while downloads are watched, so the least is the nearest.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("catalog.zig");
const sync_health = @import("sync_health.zig");
const Health = sync_health.Health;

/// How a book's download is getting on. Its times are in seconds since 1970, UTC.
///
/// How much of it is down isn't said, though the device gives a percent: it gave 1, then
/// 98, for a download of two seconds, most are over between two looks, and each step
/// shown would be a refresh of the screen.
pub const Transfer = union(enum) {
    /// Asked for by noface a while ago, how it's doing not known: nothing heard of it, or
    /// not lately.
    asked: Asked,
    /// Coming down, as the device or its catalog says; or, with when noface asked, taken to
    /// be as it was just asked for, the device not having said anything of it yet.
    downloading: ?Asked,
    /// To be tried again `next_s`, if the device said when, and that's still to come.
    waiting: struct { why: sync_health.Why, next_s: ?i64 },
    /// For good: it comes only if it's asked for again.
    failed: sync_health.Reason,
};

/// When noface asked for a book, and when the device next tries those of its downloads that
/// wait on a network that failed them, if it has said.
pub const Asked = struct { at_s: i64, next_s: ?i64 };

/// A book noface asked for, by its catalog key: when the reader asked, and when the store
/// was, null while the ask is held (screens/online.zig `ask_download`).
const Ask = struct { key: catalog.Id, at_s: i64, sent_s: ?i64 = null };

/// The most books asked for that are kept, the one asked for longest ago making room for
/// another: as many as the transfers they're looked for among.
const asks_max = sync_health.transfers_max;
/// How long a book asked for is said to have been: a time of day names one moment for a
/// day.
const asked_s_max = std.time.s_per_day;
/// What two time zones differ by, at least: clocks seen further apart by this much are
/// another zone's, as summer time begins.
const zones_apart_s = 15 * std.time.s_per_min;

pub const Downloads = struct {
    asks: [asks_max]Ask = undefined,
    count: u32 = 0,
    /// How far noface's clock is ahead of the device's account of its downloads; null till
    /// a look has caught up with it, and nothing heard is said of any book till then.
    ahead_s: ?i64 = null,
    /// The last thing said when `ahead_s` was read.
    said_s: i64 = 0,

    /// The reader asked for the book of `key` at `now_unix_s`: the store hears of it then,
    /// or later (`sent`).
    pub fn asked(d: *Downloads, key: []const u8, now_unix_s: u64) void {
        assert(key.len > 0);
        const now_s: i64 = @intCast(now_unix_s);
        d.forget(key);
        const ask: Ask = .{ .key = .of(key), .at_s = now_s };
        if (ask.key.len == 0) return; // Longer than any the catalog names (`Id.of`)
        if (d.count == asks_max) d.forget_at(0);
        d.asks[d.count] = ask;
        d.count += 1;
        assert(d.asked_lately(key, now_s).?.at_s == now_s);
    }

    /// The store asked at `now_unix_s` for the book of `key`, which the reader asked for.
    pub fn sent(d: *Downloads, key: []const u8, now_unix_s: u64) void {
        const i = d.ask_of(key) orelse return; // More asked for since than are kept
        const now_s: i64 = @intCast(now_unix_s);
        assert(now_s >= 0);
        d.asks[i].sent_s = now_s;
    }

    /// The book of `key` isn't waited for any more, as it's here or taken off again.
    pub fn forget(d: *Downloads, key: []const u8) void {
        const i = d.ask_of(key) orelse return;
        d.forget_at(i);
        assert(d.ask_of(key) == null); // One a book
    }

    /// Ask `i` taken out, the rest kept in the order they were asked: the first is the
    /// longest ago.
    fn forget_at(d: *Downloads, i: u32) void {
        assert(i < d.count);
        assert(d.count <= asks_max);
        std.mem.copyForwards(Ask, d.asks[i .. d.count - 1], d.asks[i + 1 .. d.count]);
        d.count -= 1;
    }

    /// A look at `now_unix_s` caught up with what the device said, the last of it at `said_s`
    /// by its account. How far apart the two clocks are stays as it was when nothing new was
    /// said, or what was is only older as it's read.
    pub fn caught_up(d: *Downloads, said_s: i64, now_unix_s: u64) void {
        const now_s: i64 = @intCast(now_unix_s);
        assert(said_s >= 0); // Since 2000 by its account, or 0 with nothing read yet
        if (d.ahead_s != null and d.said_s == said_s) return;
        d.said_s = said_s;
        const apart_s = now_s - said_s;
        const later_s = apart_s - (d.ahead_s orelse apart_s);
        if (d.ahead_s == null or later_s < 0 or later_s >= zones_apart_s) d.ahead_s = apart_s;
        assert(d.ahead_s.? <= apart_s); // Nothing is read before it's said
    }

    /// How book `e`'s download is getting on at `now_unix_s`, by what `h` heard: null for a book
    /// here, and for one in the cloud that nothing is known to be bringing.
    ///
    /// What the device said is told while it's known, and only if it was said since the
    /// store was last asked for the book: nothing, while that's still to be done. Out of
    /// date, or with nothing said, what's left is that the catalog lists the book as
    /// coming, or that noface asked for it: taken to be coming down for as long as a
    /// download not heard of again is (`sync_health.quiet_s_max`), from when the store was
    /// asked, so that asking for it shows at once; then only asked for, for a day.
    pub fn of(
        d: *const Downloads,
        h: *const Health,
        e: *const catalog.Entry,
        now_unix_s: u64,
    ) ?Transfer {
        const now_s: i64 = @intCast(now_unix_s);
        assert(d.count <= asks_max);
        if (e.is_local()) return null; // The catalog has the last word
        const ask = d.asked_lately(e.key, now_s);
        if (d.ahead_s) |ahead_s| {
            if (h.heard_of(e.key, e.guid, now_s - ahead_s)) |heard| {
                const next_s = if (heard.next_s) |s| s + ahead_s else null;
                if (next_s) |s| assert(s > now_s); // Still to come, by noface's clock too
                const said_since = if (ask) |asked_for| since: {
                    const sent_s = asked_for.sent_s orelse break :since false;
                    // The same second is before: no try is over in the one it's asked in
                    break :since heard.at_s + ahead_s > sent_s;
                } else true;
                if (said_since) switch (heard.state) {
                    .asked => {},
                    .downloading => return .{ .downloading = null },
                    .waiting => |w| return .{ .waiting = .{ .why = w.why, .next_s = next_s } },
                    .failed => |reason| return .{ .failed = reason },
                };
            }
        }
        if (e.availability == .downloading) return .{ .downloading = null };
        const asked_for = ask orelse return null;
        const asked_when: Asked = .{ .at_s = asked_for.at_s, .next_s = d.next_try(h, now_s) };
        const sent_s = asked_for.sent_s orelse now_s; // Held: its time not begun
        if (@abs(now_s - sent_s) < sync_health.quiet_s_max) return .{ .downloading = asked_when };
        return .{ .asked = asked_when };
    }

    /// When the device next tries a download waiting on the network, still to come.
    fn next_try(d: *const Downloads, h: *const Health, now_s: i64) ?i64 {
        const ahead_s = d.ahead_s orelse return null;
        const next_s = h.next_try_s(now_s - ahead_s) orelse return null;
        assert(next_s + ahead_s > now_s);
        return next_s + ahead_s;
    }

    /// Noface's ask for the book of `key`, within the day before `now_s`.
    fn asked_lately(d: *const Downloads, key: []const u8, now_s: i64) ?*const Ask {
        const i = d.ask_of(key) orelse return null;
        assert(i < d.count);
        const at_s = d.asks[i].at_s;
        assert(at_s >= 0); // Of `asked`, the wall clock's
        // In the future too, the clock set back since: not a time to show
        return if (@abs(now_s - at_s) < asked_s_max) &d.asks[i] else null;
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

/// Noface's clock in the tests, and the device's account's, an odd way behind it.
const test_now_s = 1_800_000_000;
const test_ahead_s = 3600 + 17;

const quiet_s = sync_health.quiet_s_max;
/// Coming down, by the device's or its catalog's word.
const told: Transfer = .{ .downloading = null };

/// A book of the store's, for the tests.
// Assertions: a record, made as asked.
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

/// `events` said at `now_s` by noface's clock, all read then.
fn hear(d: *Downloads, h: *Health, now_s: u64, events: []const sync_health.Event) void {
    const said_s = @as(i64, @intCast(now_s)) - test_ahead_s;
    for (events) |event| h.hear(event, said_s);
    h.caught_up(said_s);
    d.caught_up(said_s, now_s);
}

fn requested(number: u32, book: []const u8) sync_health.Event {
    return .{ .requested = .{ .id = .{ .run = 1, .number = number }, .book = .of(book) } };
}

fn ended(number: u32, end: sync_health.End) sync_health.Event {
    const id: sync_health.TransferId = .{ .run = 1, .number = number };
    return .{ .ended = .{ .id = id, .end = end, .on_network = true } };
}

fn timed_out(number: u32, after_s: u32) sync_health.Event {
    const retry: sync_health.Retry = .{ .at_s = 0, .after_s = after_s }; // Its zone not known
    return ended(number, .{ .put_off = .{ .why = .{ .network = .timed_out }, .retry = retry } });
}

test "a book's download: asked for, waiting, failed, asked for again, and here" {
    var d: Downloads = .{};
    var h: Health = .{};
    const cloud = test_book(.cloud);
    const t = test_now_s;
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t));
    d.asked("KEY1", t);
    d.sent("KEY1", t);
    const alone: Transfer = .{ .downloading = .{ .at_s = t, .next_s = null } };
    try testing.expectEqual(alone, d.of(&h, &cloud, t + 1).?);
    // Heard of, and still only asked for
    hear(&d, &h, t + 5, &.{ requested(1, "KEY1"), requested(2, "GUID1") });
    try testing.expectEqual(alone, d.of(&h, &cloud, t + 5).?);
    // Failed by the network: when it's next tried, by noface's clock
    hear(&d, &h, t + 10, &.{timed_out(1, 300)});
    const waiting = d.of(&h, &cloud, t + 20).?.waiting;
    try testing.expectEqual(@as(?i64, t + 310), waiting.next_s);
    // Its last try refused
    hear(&d, &h, t + 310, &.{ ended(1, .completed), ended(2, .{ .failed = .refused }) });
    try testing.expectEqual(Transfer{ .failed = .refused }, d.of(&h, &cloud, t + 311).?);
    // Asked for again: that it failed before is old news
    d.asked("KEY1", t + 400);
    const again: Transfer = .{ .downloading = .{ .at_s = t + 400, .next_s = null } };
    try testing.expectEqual(again, d.of(&h, &cloud, t + 400).?);
    // The ask held: what's said till the store hears of it is still old news
    hear(&d, &h, t + 405, &.{ requested(2, "GUID1"), ended(2, .{ .failed = .refused }) });
    try testing.expectEqual(again, d.of(&h, &cloud, t + 405).?);
    // Its time counted from when the store hears of it, however long that takes
    const held_s = t + 400 + 2 * quiet_s;
    try testing.expectEqual(again, d.of(&h, &cloud, held_s).?);
    d.sent("KEY1", held_s);
    try testing.expectEqual(again, d.of(&h, &cloud, held_s + quiet_s - 1).?);
    try testing.expect(d.of(&h, &cloud, held_s + quiet_s).? == .asked);
    d.sent("KEY1", t + 406);
    try testing.expectEqual(again, d.of(&h, &cloud, t + 406).?);
    const progress: sync_health.Event = .{ .progress = .{ .book = .of("KEY1"), .percent = 1 } };
    hear(&d, &h, t + 410, &.{ requested(3, "KEY1"), requested(4, "GUID1"), progress });
    try testing.expectEqual(told, d.of(&h, &cloud, t + 410).?);
    // Here, whatever was last heard
    const here = test_book(.local);
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &here, t + 410));
    // Taken off again: no longer one asked for
    hear(&d, &h, t + 420, &.{ .{ .arrived = .of("KEY1") }, ended(4, .completed) });
    d.forget("KEY1");
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t + 420));
}

test "a book whose transfer isn't known says when the device tries those waiting" {
    var d: Downloads = .{};
    var h: Health = .{};
    const cloud = test_book(.cloud);
    const t = test_now_s;
    d.asked("KEY1", t);
    d.sent("KEY1", t);
    hear(&d, &h, t + 5, &.{ requested(7, "OTHER"), timed_out(7, 600) });
    // Taken to be coming down at first: that others wait says nothing of it
    const first = d.of(&h, &cloud, t + 6).?.downloading.?;
    try testing.expectEqual(@as(?i64, t + 605), first.next_s);
    const asked = d.of(&h, &cloud, t + quiet_s).?.asked;
    try testing.expectEqual(@as(i64, t), asked.at_s);
    try testing.expectEqual(@as(?i64, t + 605), asked.next_s);
    // Past, it says nothing of now; and a day on, nor does when it was asked
    try testing.expectEqual(@as(?i64, null), d.of(&h, &cloud, t + 605).?.asked.next_s);
    try testing.expect(d.of(&h, &cloud, t + asked_s_max - 1) != null);
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t + asked_s_max));
}

test "out of date, what was heard gives way to what the catalog lists, with no look made" {
    var d: Downloads = .{};
    var h: Health = .{};
    const cloud = test_book(.cloud);
    const coming = test_book(.downloading);
    const t = test_now_s;
    // The catalog's alone, nothing heard
    try testing.expectEqual(told, d.of(&h, &coming, t).?);
    // One the device asked for by itself, in a sync
    hear(&d, &h, t, &.{ requested(1, "KEY1"), timed_out(1, 300) });
    try testing.expect(d.of(&h, &cloud, t).? == .waiting);
    try testing.expect(d.of(&h, &coming, t).? == .waiting);
    const night = 8 * std.time.s_per_hour;
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t + night));
    try testing.expectEqual(told, d.of(&h, &coming, t + night).?);
}

test "the two clocks are the least apart they were seen, till one is another zone's" {
    var d: Downloads = .{};
    d.caught_up(100, 1000);
    d.caught_up(100, 1060); // The same line, a minute on
    try testing.expectEqual(@as(?i64, 900), d.ahead_s);
    d.caught_up(170, 1071); // Said a second longer before it was read, then one less
    try testing.expectEqual(@as(?i64, 900), d.ahead_s);
    d.caught_up(180, 1079);
    try testing.expectEqual(@as(?i64, 899), d.ahead_s);
    d.caught_up(200, 1100 + std.time.s_per_hour);
    try testing.expectEqual(@as(?i64, 900 + std.time.s_per_hour), d.ahead_s);
    d.caught_up(210 + std.time.s_per_hour, 1110 + std.time.s_per_hour);
    try testing.expectEqual(@as(?i64, 900), d.ahead_s);
}

test "more books asked for than are kept: the ones asked for last are" {
    var d: Downloads = .{};
    var h: Health = .{};
    for (0..asks_max + 2) |i| {
        var name: [8]u8 = undefined;
        d.asked(try std.fmt.bufPrint(&name, "K{d}", .{i}), test_now_s);
    }
    try testing.expectEqual(@as(u32, asks_max), d.count);
    var book = test_book(.cloud);
    book.key = "K1";
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &book, test_now_s));
    book.key = "K2";
    try testing.expect(d.of(&h, &book, test_now_s) != null);
}
