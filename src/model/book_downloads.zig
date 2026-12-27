//! How the download of a book not on the device is getting on, for its tile and its card:
//! what the device last said of it (sync_health.zig), when noface asked for it, and what
//! the device's catalog lists, in one answer (`Downloads.of`). An overlay on the library
//! as it's shown: nothing of it is saved, and the catalog alone says a book is here.
//!
//! Every time here is in seconds since the device booted, as sync_health.zig's are.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("catalog.zig");
const sync_health = @import("sync_health.zig");
const Health = sync_health.Health;

/// How a book's download is getting on.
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
    waiting: struct { why: sync_health.Why, next_s: ?u64 },
    /// For good: it comes only if it's asked for again.
    failed: sync_health.Reason,
};

/// When noface asked for a book, and when the device next tries those of its downloads that
/// wait on a network that failed them, if it has said.
pub const Asked = struct { at_s: u64, next_s: ?u64 };

/// A book noface asked for, by its catalog key, with its GUID: when the reader asked, and
/// when the store was, null while the ask is held (screens/online.zig `ask_download`).
const Ask = struct { key: catalog.Id, guid: catalog.Id, at_s: u64, sent_s: ?u64 = null };

/// The most books asked for that are kept, the one asked for longest ago making room for
/// another: as many as the transfers they're looked for among.
const asks_max = sync_health.transfers_max;
/// How long a book asked for is said to have been: a time of day names one moment for a
/// day.
const asked_s_max = std.time.s_per_day;
pub const Downloads = struct {
    asks: [asks_max]Ask = undefined,
    count: u32 = 0,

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
        if (ask.key.len == 0) return; // Longer than any the catalog names (`Id.of`)
        if (d.count == asks_max) d.forget_at(0);
        d.asks[d.count] = ask;
        d.count += 1;
        assert(d.asked_lately(e.key, now_s).?.at_s == now_s);
    }

    /// The store asked at `now_s` for the book of `key`, which the reader asked for.
    pub fn sent(d: *Downloads, h: *Health, key: []const u8, now_s: u64) void {
        const i = d.ask_of(key) orelse return; // More asked for since than are kept
        const ask = &d.asks[i];
        assert(now_s >= ask.at_s); // On a clock that only goes on
        ask.sent_s = now_s;
        h.asked_afresh(key, ask.guid.slice(), now_s);
    }

    /// Book `e` is here, or was just taken off: neither the ask for it nor what `h` heard of
    /// its download says anything of it any more.
    pub fn over(d: *Downloads, h: *Health, e: *const catalog.Entry) void {
        assert(e.is_local()); // As the catalog lists it, or did till it was taken off
        d.forget(e.key);
        h.over(e.key, e.guid);
    }

    fn forget(d: *Downloads, key: []const u8) void {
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

    /// A look at `now_s` was taken into `h`: what it heard of a book from before the store was
    /// asked for it is over.
    pub fn looked(d: *const Downloads, h: *Health, now_s: u64) void {
        assert(d.count <= asks_max);
        for (d.asks[0..d.count]) |*ask| {
            assert(ask.key.len > 0);
            // Held, the store is still to be asked: all of it is from before. The same
            // second is before too: no try is over in the one it's asked in
            h.asked_afresh(ask.key.slice(), ask.guid.slice(), ask.sent_s orelse now_s);
        }
    }

    /// How book `e`'s download is getting on at `now_s`, by what `h` heard: null for a
    /// book here, and for one in the cloud that nothing is known to be bringing.
    ///
    /// What the device said is told while it's known: since the store was last asked for the
    /// book, as `h` keeps nothing from before (`asked`, `sent`, `looked`). Out of date, or
    /// with nothing said, what's left is that the catalog lists the book as coming, or that
    /// noface asked for it: taken to be coming down for as long as a download not heard of
    /// again is (`sync_health.quiet_s_max`), from when the store was asked, so that asking
    /// for it shows at once; then only asked for, for a day.
    pub fn of(
        d: *const Downloads,
        h: *const Health,
        e: *const catalog.Entry,
        now_s: u64,
    ) ?Transfer {
        assert(d.count <= asks_max);
        if (e.is_local()) return null; // The catalog has the last word
        if (h.heard_of(e.key, e.guid, now_s)) |heard| switch (heard.state) {
            .asked => {},
            .downloading => return .{ .downloading = null },
            .waiting => |w| return .{ .waiting = .{ .why = w.why, .next_s = heard.next_s } },
            .failed => |reason| return .{ .failed = reason },
        };
        if (e.availability == .downloading) return .{ .downloading = null };
        const asked_for = d.asked_lately(e.key, now_s) orelse return null;
        if (asked_for.sent_s) |s| assert(s >= asked_for.at_s); // On a clock that only goes on
        const next_s = h.waiting_on_network(now_s).next_s;
        const asked_when: Asked = .{ .at_s = asked_for.at_s, .next_s = next_s };
        const sent_s = asked_for.sent_s orelse now_s; // Held: its time not begun
        if (now_s -| sent_s < sync_health.quiet_s_max) return .{ .downloading = asked_when };
        return .{ .asked = asked_when };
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

test "a book's download: asked for, waiting, failed, asked for again, and here" {
    var h: Health = .{};
    var d: Downloads = .{};
    const cloud = test_book(.cloud);
    const t = test_now_s;
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t));
    d.asked(&h, &cloud, t);
    d.sent(&h, "KEY1", t);
    const alone: Transfer = .{ .downloading = .{ .at_s = t, .next_s = null } };
    try testing.expectEqual(alone, d.of(&h, &cloud, t + 1).?);
    // Heard of, and still only asked for
    hear(&d, &h, t + 5, &.{ requested(1, "KEY1"), requested(2, "GUID1") });
    try testing.expectEqual(alone, d.of(&h, &cloud, t + 5).?);
    // Failed by the network: when it's next tried
    hear(&d, &h, t + 10, &.{timed_out(1, 300)});
    const waiting = d.of(&h, &cloud, t + 20).?.waiting;
    try testing.expectEqual(@as(?u64, t + 310), waiting.next_s);
    // Its last try refused
    hear(&d, &h, t + 310, &.{ ended(1, .completed), ended(2, .{ .failed = .refused }) });
    try testing.expectEqual(Transfer{ .failed = .refused }, d.of(&h, &cloud, t + 311).?);
    // Asked for again: that it failed before is old news
    d.asked(&h, &cloud, t + 400);
    const again: Transfer = .{ .downloading = .{ .at_s = t + 400, .next_s = null } };
    try testing.expectEqual(again, d.of(&h, &cloud, t + 400).?);
    // The ask held: what's said till the store hears of it is still old news
    hear(&d, &h, t + 405, &.{ requested(2, "GUID1"), ended(2, .{ .failed = .refused }) });
    try testing.expectEqual(again, d.of(&h, &cloud, t + 405).?);
    // Its time counted from when the store hears of it, however long that takes
    const held_s = t + 400 + 2 * quiet_s;
    try testing.expectEqual(again, d.of(&h, &cloud, held_s).?);
    d.sent(&h, "KEY1", held_s);
    try testing.expectEqual(again, d.of(&h, &cloud, held_s + quiet_s - 1).?);
    try testing.expect(d.of(&h, &cloud, held_s + quiet_s).? == .asked);
    d.sent(&h, "KEY1", t + 406);
    try testing.expectEqual(again, d.of(&h, &cloud, t + 406).?);
    const progress: sync_health.Event = .{ .progress = .{ .book = .of("KEY1"), .percent = 1 } };
    hear(&d, &h, t + 410, &.{ requested(3, "KEY1"), requested(4, "GUID1"), progress });
    try testing.expectEqual(told, d.of(&h, &cloud, t + 410).?);
    // Here, whatever was last heard
    const here = test_book(.local);
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &here, t + 410));
    // Taken off again: no longer one asked for
    hear(&d, &h, t + 420, &.{ .{ .arrived = .of("KEY1") }, ended(4, .completed) });
    d.over(&h, &here);
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t + 420));
}

test "a book whose transfer isn't known says when the device tries those waiting" {
    var h: Health = .{};
    var d: Downloads = .{};
    const cloud = test_book(.cloud);
    const t = test_now_s;
    d.asked(&h, &cloud, t);
    d.sent(&h, "KEY1", t);
    hear(&d, &h, t + 5, &.{ requested(7, "OTHER"), timed_out(7, 600) });
    // Taken to be coming down at first: that others wait says nothing of it
    const first = d.of(&h, &cloud, t + 6).?.downloading.?;
    try testing.expectEqual(@as(?u64, t + 605), first.next_s);
    const asked = d.of(&h, &cloud, t + quiet_s).?.asked;
    try testing.expectEqual(@as(u64, t), asked.at_s);
    try testing.expectEqual(@as(?u64, t + 605), asked.next_s);
    // Past, it says nothing of now; and a day on, nor does when it was asked
    try testing.expectEqual(@as(?u64, null), d.of(&h, &cloud, t + 605).?.asked.next_s);
    try testing.expect(d.of(&h, &cloud, t + asked_s_max - 1) != null);
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t + asked_s_max));
}

test "out of date, what was heard gives way to what the catalog lists, with no look made" {
    var h: Health = .{};
    var d: Downloads = .{};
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

test "a failure from before stays over once the ask itself is forgotten" {
    const t = test_now_s;
    const cloud = test_book(.cloud);
    const here = test_book(.local);
    const failures = [_]sync_health.Event{
        requested(1, "KEY1"),
        requested(2, "GUID1"),
        ended(2, .{ .failed = .refused }),
    };
    // The day after it was asked for again, heard of no more
    var h: Health = .{};
    var d: Downloads = .{};
    hear(&d, &h, t, &failures);
    try testing.expect(d.of(&h, &cloud, t).? == .failed);
    d.asked(&h, &cloud, t + 390);
    d.sent(&h, "KEY1", t + 390);
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t + 390 + asked_s_max));
    // Its number is still its own: what's then said of it is news
    hear(&d, &h, t + 500, &.{ended(2, .{ .failed = .other })});
    try testing.expectEqual(Transfer{ .failed = .other }, d.of(&h, &cloud, t + 500).?);
    // Come down unheard, then taken off
    d.over(&h, &here);
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t + 501));
    // Pushed out by books asked for since
    hear(&d, &h, t + 600, &failures);
    d.asked(&h, &cloud, t + 700);
    d.sent(&h, "KEY1", t + 700);
    for (0..asks_max) |i| {
        var name: [8]u8 = undefined;
        var other = cloud;
        other.key = try std.fmt.bufPrint(&name, "K{d}", .{i});
        other.guid = "";
        d.asked(&h, &other, t + 701);
    }
    try testing.expectEqual(@as(?Transfer, null), d.of(&h, &cloud, t + 702));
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
