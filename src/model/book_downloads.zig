//! How the download of a book not on the device is getting on, for its tile and its card:
//! what the device last said of it (sync_health.zig), when noface asked for it, and what
//! the device's catalog lists, in one answer (`Downloads.of`). An overlay on the library
//! as it's shown: nothing of it is saved, and the catalog alone says a book is here.
//!
//! What the device said is timed by the clock its account is written with, whose zone
//! isn't known; what noface asked, and the times a screen shows, are by noface's own.
//! They're joined by the least the two were seen apart as a look caught up with the account
//! (`join`): the last thing said was said some time before it was read, seconds at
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

/// A book noface asked for, by its catalog key, with its GUID: when the reader asked, and
/// when the store was, null while the ask is held (screens/online.zig `ask_download`).
const Ask = struct { key: catalog.Id, guid: catalog.Id, at_s: i64, sent_s: ?i64 = null };

/// The most books asked for that are kept, the one asked for longest ago making room for
/// another: as many as the transfers they're looked for among.
const asks_max = sync_health.transfers_max;
/// How long a book asked for is said to have been: a time of day names one moment for a
/// day.
const asked_s_max = std.time.s_per_day;
/// What two time zones differ by, at least: clocks seen further apart by this much are
/// another zone's, as summer time begins.
const zones_apart_s = 15 * std.time.s_per_min;
/// How far the wall clock moves against the one nothing sets, at least, when it was set:
/// each is read in whole seconds, so a second either way is none.
const clock_set_s_min = 2;

pub const Downloads = struct {
    asks: [asks_max]Ask = undefined,
    count: u32 = 0,
    /// How far noface's clock is ahead of the device's account of its downloads; null till
    /// looks have joined them, and nothing heard is said of any book till then.
    ahead_s: ?i64 = null,
    /// The last thing said when a look last caught up with the account.
    said_s: i64 = 0,
    /// When the device booted, by the wall clock as a look last read it: another time once
    /// that clock is set. Null before the first look.
    booted_s: ?i64 = null,
    /// A look has caught up with the account since the clock was last set: all that's said
    /// after it is timed by the clock as it is now.
    settled: bool = false,

    /// The reader asked for book `e` at `now_unix_s`: the store hears of it then, or later
    /// (`sent`), and what `h` heard of its download before is over.
    pub fn asked(
        d: *Downloads,
        h: *Health,
        e: *const catalog.Entry,
        now_unix_s: u64,
    ) void {
        assert(e.in_store());
        const now_s: i64 = @intCast(now_unix_s);
        h.asked_afresh(e.key, e.guid, null);
        d.forget(e.key);
        const ask: Ask = .{ .key = .of(e.key), .guid = .of(e.guid), .at_s = now_s };
        if (ask.key.len == 0) return; // Longer than any the catalog names (`Id.of`)
        if (d.count == asks_max) d.forget_at(0);
        d.asks[d.count] = ask;
        d.count += 1;
        assert(d.asked_lately(e.key, now_s).?.at_s == now_s);
    }

    /// The store asked at `now_unix_s` for the book of `key`, which the reader asked for.
    pub fn sent(d: *Downloads, h: *Health, key: []const u8, now_unix_s: u64) void {
        const i = d.ask_of(key) orelse return; // More asked for since than are kept
        const ask = &d.asks[i];
        ask.sent_s = @intCast(now_unix_s);
        assert(ask.sent_s.? >= 0);
        h.asked_afresh(key, ask.guid.slice(), null);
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

    /// A look taken into `h`, which `caught_up` with all the device has said or not, at
    /// `now_unix_s`, the clock read before it (`clock_read`). What it heard of a book from
    /// before the store was asked for it is over.
    pub fn looked(
        d: *Downloads,
        h: *Health,
        caught_up: bool,
        now_unix_s: u64,
    ) void {
        const now_s: i64 = @intCast(now_unix_s);
        assert(d.count <= asks_max);
        if (caught_up) d.join(h.now_s, now_s);
        for (d.asks[0..d.count]) |*ask| {
            // Held, the store is still to be asked: all of it is from before
            const sent_s = ask.sent_s orelse {
                h.asked_afresh(ask.key.slice(), ask.guid.slice(), null);
                continue;
            };
            // The same second is before: no try is over in the one it's asked in
            const ahead_s = d.ahead_s orelse continue;
            h.asked_afresh(ask.key.slice(), ask.guid.slice(), sent_s - ahead_s);
        }
        if (d.ahead_s != null) h.asks_seen();
    }

    /// Before each look: the time `now_unix_s` by the wall clock and `boot_s` by the one
    /// nothing sets, which say when the device booted. That moment doesn't move, so when it
    /// does the wall clock was set: the asks' times are moved with it, and `h`'s, all from
    /// before; what's said is timed by it only from the next look on. How far ahead of the
    /// account it is stays: both go by the one clock, its zone alone between them.
    pub fn clock_read(d: *Downloads, h: *Health, now_unix_s: u64, boot_s: u64) void {
        const booted_s = @as(i64, @intCast(now_unix_s)) - @as(i64, @intCast(boot_s));
        const moved_s = booted_s - (d.booted_s orelse booted_s);
        if (d.booted_s != null and @abs(moved_s) < clock_set_s_min) return;
        assert(d.count <= asks_max);
        d.booted_s = booted_s;
        d.settled = false;
        h.clock_moved(moved_s);
        for (d.asks[0..d.count]) |*ask| {
            ask.at_s = @max(ask.at_s + moved_s, 0);
            if (ask.sent_s) |sent_s| ask.sent_s = @max(sent_s + moved_s, 0);
        }
    }

    /// The two clocks joined, a look at `now_s` having caught up with the account, the last
    /// of it said at `said_s` by its own: only by something said since a look before, the
    /// clock not set between, and by the least they were seen apart.
    fn join(d: *Downloads, said_s: i64, now_s: i64) void {
        assert(d.booted_s != null); // The clock read first
        assert(said_s >= 0); // Since 2000 by its account, or 0 with nothing read yet
        const is_new = d.settled and said_s != d.said_s;
        d.settled = true;
        d.said_s = said_s;
        if (!is_new) return;
        const apart_s = now_s - said_s;
        const later_s = apart_s - (d.ahead_s orelse apart_s);
        if (d.ahead_s == null or later_s < 0 or later_s >= zones_apart_s) d.ahead_s = apart_s;
        assert(d.ahead_s.? <= apart_s); // Nothing is read before it's said
    }

    /// How book `e`'s download is getting on at `now_unix_s`, by what `h` heard: null for a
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
        now_unix_s: u64,
    ) ?Transfer {
        const now_s: i64 = @intCast(now_unix_s);
        assert(d.count <= asks_max);
        if (d.ahead_s != null) assert(d.booted_s != null); // Joined by looks alone
        if (e.is_local()) return null; // The catalog has the last word
        const ask = d.asked_lately(e.key, now_s);
        if (d.ahead_s) |ahead_s| {
            if (h.heard_of(e.key, e.guid, now_s - ahead_s)) |heard| {
                const next_s = if (heard.next_s) |s| s + ahead_s else null;
                if (next_s) |s| assert(s > now_s); // Still to come, by noface's clock too
                switch (heard.state) {
                    .asked => {},
                    .downloading => return .{ .downloading = null },
                    .waiting => |w| return .{ .waiting = .{ .why = w.why, .next_s = next_s } },
                    .failed => |reason| return .{ .failed = reason },
                }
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
        assert(d.booted_s != null); // Joined by looks alone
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

/// When the device booted, by noface's clock.
const test_booted_s = test_now_s - std.time.s_per_day;

/// Neither anything asked for nor heard, `h`'s clock and noface's joined.
fn joined(h: *Health) Downloads {
    var d: Downloads = .{};
    for ([_]u64{ test_now_s - 2, test_now_s - 1 }) |now_s| hear(&d, h, now_s, &.{});
    assert(d.ahead_s.? == test_ahead_s);
    return d;
}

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
    d.clock_read(h, now_s, now_s - test_booted_s);
    for (events) |event| h.hear(event, said_s);
    h.caught_up(said_s);
    d.looked(h, true, now_s);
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
    var h: Health = .{};
    var d = joined(&h);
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
    // Failed by the network: when it's next tried, by noface's clock
    hear(&d, &h, t + 10, &.{timed_out(1, 300)});
    const waiting = d.of(&h, &cloud, t + 20).?.waiting;
    try testing.expectEqual(@as(?i64, t + 310), waiting.next_s);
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
    var d = joined(&h);
    const cloud = test_book(.cloud);
    const t = test_now_s;
    d.asked(&h, &cloud, t);
    d.sent(&h, "KEY1", t);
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
    var h: Health = .{};
    var d = joined(&h);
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
    var d = joined(&h);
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

/// A look at `now_s`, `booted_s` the boot by the wall clock, the last said at `said_s`.
fn look_at(d: *Downloads, h: *Health, said_s: i64, now_s: u64, booted_s: i64) void {
    const boot_s: u64 = @intCast(@as(i64, @intCast(now_s)) - booted_s);
    d.clock_read(h, now_s, boot_s);
    h.caught_up(said_s);
    d.looked(h, true, now_s);
}

test "the two clocks are the least apart they were seen, till one is another zone's" {
    var d: Downloads = .{};
    var h: Health = .{};
    look_at(&d, &h, 90, 992, 0); // The first look can't tell how long ago that was said
    try testing.expectEqual(@as(?i64, null), d.ahead_s);
    look_at(&d, &h, 100, 1000, 0);
    look_at(&d, &h, 100, 1060, 0); // The same line, a minute on
    try testing.expectEqual(@as(?i64, 900), d.ahead_s);
    look_at(&d, &h, 170, 1071, 0); // Said a second longer before it was read, then one less
    try testing.expectEqual(@as(?i64, 900), d.ahead_s);
    look_at(&d, &h, 180, 1079, 0);
    try testing.expectEqual(@as(?i64, 899), d.ahead_s);
    // The account's zone an hour on, and back
    const hour = std.time.s_per_hour;
    look_at(&d, &h, 200, 1100 + hour, 0);
    try testing.expectEqual(@as(?i64, 900 + hour), d.ahead_s);
    look_at(&d, &h, 210 + hour, 1110 + hour, 0);
    try testing.expectEqual(@as(?i64, 900), d.ahead_s);
}

test "the clock set, back or on, by minutes or hours, leaves the two joined as they were" {
    const cloud = test_book(.cloud);
    for ([_]i64{ -10 * 60, 10 * 60, -2 * 3600, 2 * 3600 }) |set_s| {
        var d: Downloads = .{};
        var h: Health = .{};
        const base_s = 100_000;
        look_at(&d, &h, base_s, base_s + 901, 0);
        look_at(&d, &h, base_s + 10, base_s + 911, 0);
        d.asked(&h, &cloud, base_s + 912);
        d.sent(&h, "KEY1", base_s + 912);
        const booted_s: u64 = @intCast(base_s + set_s); // Boot moved from 0 by `set_s`
        const now_s = booted_s + 920;
        // Read after it, the last said before: from the future, or hours old
        for (0..2) |_| look_at(&d, &h, base_s + 12, now_s, set_s);
        try testing.expectEqual(@as(?i64, 901), d.ahead_s);
        try testing.expectEqual(@as(i64, @intCast(now_s)) - 8, d.asks[0].at_s);
        // And what's said since is news of a book asked for before it was set
        h.hear(requested(1, "KEY1"), @as(i64, @intCast(now_s)) - 900);
        h.hear(ended(1, .{ .failed = .refused }), @as(i64, @intCast(now_s)) - 899);
        look_at(&d, &h, @as(i64, @intCast(now_s)) - 899, now_s + 2, set_s);
        try testing.expectEqual(@as(?i64, 901), d.ahead_s);
        try testing.expect(d.of(&h, &cloud, now_s + 2).? == .failed);
    }
}

test "what was said since a book was asked for stays told when the clock or its zone moves" {
    const cloud = test_book(.cloud);
    const t = test_now_s;
    const quarter = 15 * std.time.s_per_min;
    for ([_]i64{ quarter, -quarter, 5 * std.time.s_per_hour }) |set_s| {
        for ([_]sync_health.Event{
            ended(1, .{ .failed = .refused }),
            timed_out(1, 1200),
        }) |event| {
            var h: Health = .{};
            var d = joined(&h);
            d.asked(&h, &cloud, t);
            d.sent(&h, "KEY1", t);
            hear(&d, &h, t + 10, &.{ requested(1, "KEY1"), event });
            const before = d.of(&h, &cloud, t + 10).?;
            // Set, and nothing said since
            const now_s: u64 = @intCast(t + 20 + set_s);
            d.clock_read(&h, now_s, t + 20 - test_booted_s);
            h.caught_up(t + 10 - test_ahead_s);
            d.looked(&h, true, now_s);
            switch (before) {
                .failed => try testing.expectEqual(before, d.of(&h, &cloud, now_s).?),
                // Tried again as long from now as it was
                .waiting => |w| {
                    const next_s = d.of(&h, &cloud, now_s).?.waiting.next_s;
                    try testing.expectEqual(w.next_s.? + set_s, next_s.?);
                },
                else => unreachable,
            }
        }
    }
    // The account's zone an hour on: a failure told already is news still
    var h: Health = .{};
    var d = joined(&h);
    d.asked(&h, &cloud, t);
    d.sent(&h, "KEY1", t);
    hear(&d, &h, t + 10, &.{ requested(1, "KEY1"), ended(1, .{ .failed = .refused }) });
    for ([_]u64{ t + 20, t + 25 }) |now_s| {
        const said_s = @as(i64, @intCast(now_s)) - test_ahead_s + std.time.s_per_hour;
        look_at(&d, &h, said_s, now_s, test_booted_s);
        try testing.expectEqual(Transfer{ .failed = .refused }, d.of(&h, &cloud, now_s).?);
    }
}

test "more books asked for than are kept: the ones asked for last are" {
    var h: Health = .{};
    var d = joined(&h);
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
