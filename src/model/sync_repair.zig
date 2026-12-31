//! When noface itself restarts the device's sync services: the rules alone, no I/O, kept in
//! memory only. Having run for days, they can stop getting anything through while the network
//! is fine, and a restart cures it: seen on a Kindle on 2026-12-26, why isn't known. The
//! rules and what follows: docs/ARCHITECTURE.md, "Device families".
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("catalog.zig");
const sync_health = @import("sync_health.zig");
const Health = sync_health.Health;

/// Why the services are restarted: noface's own reasons (`Repairs.due`), or the reader
/// asked.
pub const Cause = enum { sync_failed, downloads_stuck, reader };

/// What's restarted: the one that carries the downloads alone, the one that asks for them
/// seen to run; or every one a sync is done by.
pub const What = enum { downloads, all };

/// Why what the reader asked, a sync or a restart, isn't done. Wi-Fi not connected is none: it
/// may be on its way, so a sync waits for it a while.
pub const Refusal = enum {
    /// Their own airplane mode is on.
    airplane,
    /// It is already.
    under_way,
    /// Device tests leave the device's sync alone.
    device_test,
};

/// How a restart ended: every service restarted and answering, or not all, or not in time.
pub const Ended = enum { restarted, incomplete };

/// How often noface restarts the device's services by itself, at most, a decision: what's
/// wrong again sooner, a restart hasn't cured, and the reader can ask for one.
const between_s: u64 = std.time.s_per_day;

pub const Repairs = struct {
    /// The last restart noface asked for.
    last: ?Last = null,

    /// When, on the clock that counts sleep (os.zig `boot_s`), of what, why, and how it
    /// ended, null while it's under way.
    pub const Last = struct { at_s: u64, what: What, cause: Cause, ended: ?Ended = null };

    /// Why to restart the services at `now_s`, if they are to be, by all the device has said
    /// (`h`), its transfer service having run for `running_s` (null for not known).
    pub fn due(r: *const Repairs, h: *const Health, running_s: ?u64, now_s: u64) ?Cause {
        const cause: Cause = switch (h.failing()) {
            .none => return null,
            .sync_failing => .sync_failed,
            .downloads_stuck => .downloads_stuck,
        };
        if (cause == .downloads_stuck) assert(h.stuck != null);
        if (h.book_coming(now_s)) return null;
        const service_s = running_s orelse return null;
        if (service_s < between_s) return null;
        const last = r.last orelse return cause;
        assert(now_s >= last.at_s);
        const since_last_s = now_s - last.at_s;
        return if (since_last_s < between_s) null else cause;
    }

    /// `what` is being restarted for `cause`: as `due` said to at `now_s`, or as the reader
    /// asked, whom the day doesn't hold, though theirs counts as the day's all the same.
    pub fn began(r: *Repairs, what: What, cause: Cause, now_s: u64) void {
        if (r.last) |last| {
            const one_at_a_time = last.ended != null;
            assert(one_at_a_time);
            assert(now_s >= last.at_s);
            const a_day_since = now_s - last.at_s >= between_s;
            if (cause != .reader) assert(a_day_since);
        }
        const whole_cure = what == .all;
        if (cause != .reader) assert(whole_cure);
        r.last = .{ .at_s = now_s, .what = what, .cause = cause };
    }

    /// The restart under way ended.
    pub fn over(r: *Repairs, ended: Ended) void {
        const last = &r.last.?;
        assert(last.ended == null);
        last.ended = ended;
    }
};

/// The books the reader asked for that the store can't be asked for yet, for want of Wi-Fi or
/// while the services are restarted: copied, and asked for once it can.
pub const Held = struct {
    books: [held_max]Book = undefined,
    count: u32 = 0,

    const Book = struct { key: catalog.Id, kind: catalog.Id };

    /// More than are tapped in the half minute they're held, each asked about first.
    const held_max = 8;

    /// Whether there was room for a store's book, named by `key` and `kind`.
    pub fn hold(h: *Held, key: []const u8, kind: []const u8) bool {
        assert(h.count <= held_max);
        assert(key.len > 0);
        if (h.count == held_max) return false;
        h.books[h.count] = .{ .key = .of(key), .kind = .of(kind) };
        h.count += 1;
        return true;
    }

    /// The first held, held no longer; null with none.
    pub fn next(h: *Held) ?Book {
        assert(h.count <= held_max);
        if (h.count == 0) return null;
        const first = h.books[0];
        h.count -= 1;
        const room_for_another = h.count < held_max;
        assert(room_for_another);
        for (h.books[0..h.count], h.books[1..][0..h.count]) |*to, from| to.* = from;
        return first;
    }
};

const testing = std.testing;
const none: ?Cause = null;
const old = between_s;

fn try_ended(end: sync_health.End) sync_health.Event {
    return .{ .ended = .{ .id = .{ .run = 1, .number = 1 }, .end = end, .on_network = true } };
}

const down = try_ended(.completed);
const stuck = timed_out(sync_health.retry_s_max);
const list_failed: sync_health.Event = .{ .sync_failed = .timed_out };

/// Timed out, to be tried again after `after_s`.
fn timed_out(after_s: u32) sync_health.Event {
    const retry: sync_health.Retry = .{ .after_s = after_s };
    return try_ended(.{ .put_off = .{ .why = .{ .network = .timed_out }, .retry = retry } });
}

/// A sync asked for once `before` was said, all of it read at `at_s`, then `events` heard.
fn asked(before: []const sync_health.Event, events: []const sync_health.Event, at_s: u64) Health {
    var h: Health = .{};
    h.watched();
    h.sync_asked(at_s);
    for (before) |event| h.hear(event, at_s);
    h.caught_up(at_s);
    const what_follows_was_said_since = h.lately.heard;
    assert(what_follows_was_said_since);
    assert(h.failing() == .none);
    for (events) |event| h.hear(event, at_s);
    h.caught_up(at_s);
    return h;
}

test "failing services are restarted once they have run a day, and no sooner after another" {
    const cases = [_]struct { sync_health.Event, Cause }{
        .{ list_failed, .sync_failed },
        .{ stuck, .downloads_stuck },
    };
    for (cases) |case| {
        const another_not_asked_here = case[0];
        const h = asked(&.{}, &.{ timed_out(10), case[0], another_not_asked_here }, 0);
        var r: Repairs = .{};
        const age_not_known: ?u64 = null;
        try testing.expectEqual(none, r.due(&h, age_not_known, 0));
        try testing.expectEqual(none, r.due(&h, between_s - 1, 0));
        try testing.expectEqual(case[1], r.due(&h, old, 0).?);
        r.began(.all, case[1], 5);
        r.over(.incomplete);
        const same_old_service = old;
        try testing.expectEqual(none, r.due(&h, same_old_service, 5 + between_s - 1));
        try testing.expectEqual(case[1], r.due(&h, same_old_service, 5 + between_s).?);
    }
}

test "the reader's restart is held by no day, and is the day's for noface's own" {
    const h = asked(&.{}, &.{stuck}, 0);
    var r: Repairs = .{};
    for ([_]What{ .downloads, .all }, 1..) |what, at_s| {
        r.began(what, .reader, at_s);
        try testing.expectEqual(@as(?Ended, null), r.last.?.ended);
        r.over(.restarted);
        const same_old_service = old;
        try testing.expectEqual(none, r.due(&h, same_old_service, at_s + between_s - 1));
        const a_day_on = r.due(&h, same_old_service, at_s + between_s).?;
        try testing.expectEqual(Cause.downloads_stuck, a_day_on);
    }
}

test "what failed before the sync asked is no cause, till it fails again since" {
    const r: Repairs = .{};
    const before = asked(&.{ timed_out(10), stuck, list_failed }, &.{}, 0);
    try testing.expectEqual(sync_health.Problem.downloads_stuck, before.problem);
    try testing.expectEqual(none, r.due(&before, old, 0));
    const since = asked(&.{stuck}, &.{timed_out(10)}, 0);
    try testing.expectEqual(Cause.downloads_stuck, r.due(&since, old, 0).?);
}

test "a sync that failed behind transfers carried is no cause, then or later" {
    const r: Repairs = .{};
    const behind = asked(&.{}, &.{ down, list_failed }, 0);
    try testing.expectEqual(sync_health.Problem.sync_failing, behind.problem);
    try testing.expectEqual(none, r.due(&behind, old, 0));
    var quiet = behind;
    quiet.caught_up(2 * sync_health.quiet_s_max);
    try testing.expectEqual(none, r.due(&quiet, old, 0));
}

test "a sync that failed just before a transfer was carried is no cause" {
    const r: Repairs = .{};
    const through = asked(&.{}, &.{ timed_out(10), list_failed, down }, 0);
    try testing.expectEqual(none, r.due(&through, old, 0));
}

test "a sync that failed under an earlier watch is no cause" {
    const r: Repairs = .{};
    var later = asked(&.{}, &.{ timed_out(10), list_failed }, 0);
    try testing.expectEqual(Cause.sync_failed, r.due(&later, old, 0).?);
    later.watched();
    later.caught_up(0);
    try testing.expectEqual(none, r.due(&later, old, 0));
}

test "a book coming down, or just asked for, is never cut by a restart" {
    const r: Repairs = .{};
    const id: sync_health.TransferId = .{ .run = 1, .number = 2 };
    const book: sync_health.Event = .{ .requested = .{ .id = id, .book = .of("A") } };
    var h = asked(&.{}, &.{ stuck, book }, 0);
    try testing.expectEqual(none, r.due(&h, old, 0));
    h.hear(.{ .progress = .{ .book = .of("A"), .percent = 3 } }, 1);
    h.caught_up(1);
    try testing.expectEqual(none, r.due(&h, old, 1));
    h.hear(.{ .arrived = .of("A") }, 2);
    h.caught_up(2);
    try testing.expectEqual(Cause.downloads_stuck, r.due(&h, old, 2).?);
}

test "a book asked for long ago, nothing heard of it since, holds off no restart" {
    const r: Repairs = .{};
    const id: sync_health.TransferId = .{ .run = 1, .number = 2 };
    const book: sync_health.Event = .{ .requested = .{ .id = id, .book = .of("A") } };
    var quiet = asked(&.{book}, &.{}, 0);
    const later_s = 10 * std.time.s_per_min;
    quiet.hear(stuck, later_s);
    quiet.caught_up(later_s);
    try testing.expectEqual(Cause.downloads_stuck, r.due(&quiet, old, later_s).?);
}

test "downloads held are given back in the order asked, as many as there's room for" {
    var h: Held = .{};
    for (0..Held.held_max) |i| {
        const key = [_]u8{'A' + @as(u8, @intCast(i))};
        try testing.expect(h.hold(&key, "EBOK"));
    }
    try testing.expect(!h.hold("Z", "EBOK"));
    for (0..Held.held_max) |i| {
        const book = h.next().?;
        try testing.expectEqualStrings(&.{'A' + @as(u8, @intCast(i))}, book.key.slice());
        try testing.expectEqualStrings("EBOK", book.kind.slice());
    }
    try testing.expect(h.next() == null);
}
