//! When the device's sync services are restarted by noface itself: the rules alone, no
//! I/O, kept in memory only. Having run for days, they can stop getting anything through
//! while the network is fine, and a restart cures it: seen on a Kindle on 2026-12-26, what
//! goes wrong in them not known. So two things together call for one: they fail (the sync
//! noface asked for failed, or downloads are stuck, sync_health.zig), and they have been
//! running for a day. Never while a book is coming down. The screen loop asks, restarts,
//! and then asks one sync (screens/online.zig `repair`).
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

/// Why what the reader asked, a sync or a restart, isn't done. Wi-Fi not connected is no
/// reason: it may be on its way, whoever turned it on, so a sync waits for it a while.
pub const Refusal = enum {
    airplane, // Their own airplane mode is on
    under_way, // It is already
    device_test, // Device tests leave the device's sync alone
};

/// How a restart ended: every service restarted and answering, or not all, or not in time.
pub const Ended = enum { restarted, incomplete };

/// How often noface restarts the device's services by itself, at most: once a day. A
/// decision, not a fact about the device: what's wrong again sooner, a restart hasn't
/// cured, and the reader can ask for one.
const between_s: u64 = std.time.s_per_day;

pub const Repairs = struct {
    /// The last restart noface asked for.
    last: ?Last = null,

    /// When, on the clock that counts sleep (os.zig `boot_s`), of what, why, and how it
    /// ended, null while it's under way.
    pub const Last = struct { at_s: u64, what: What, cause: Cause, ended: ?Ended = null };

    /// All the device has said is read into `h`, its transfer service having run for
    /// `running_s` (null for not known): why to restart the services at `now_s`, if they
    /// are to be. The service's own age is the limit, which holds however often noface is
    /// started; noface's last ask is one too, for a restart that didn't take.
    pub fn due(r: *const Repairs, h: *const Health, running_s: ?u64, now_s: u64) ?Cause {
        const cause: Cause = switch (h.failing()) {
            .none => return null,
            .sync_failing => .sync_failed,
            .downloads_stuck => .downloads_stuck,
        };
        if (cause == .downloads_stuck) assert(h.stuck != null);
        if (h.book_coming(now_s)) return null;
        if ((running_s orelse return null) < between_s) return null;
        const last = r.last orelse return cause;
        assert(now_s >= last.at_s); // Nothing sets that clock
        return if (now_s - last.at_s < between_s) null else cause;
    }

    /// `what` is being restarted for `cause`: as `due` said to at `now_s`, or as the
    /// reader asked, whom the day doesn't hold. Theirs counts as the day's all the same:
    /// what's wrong again sooner, it hasn't cured either.
    pub fn began(r: *Repairs, what: What, cause: Cause, now_s: u64) void {
        if (r.last) |last| {
            assert(last.ended != null); // One at a time
            assert(now_s >= last.at_s); // Nothing sets that clock
            if (cause != .reader) assert(now_s - last.at_s >= between_s); // As `due` found
        }
        if (cause != .reader) assert(what == .all); // Noface's own is the whole cure seen
        r.last = .{ .at_s = now_s, .what = what, .cause = cause };
    }

    /// The restart under way ended.
    pub fn over(r: *Repairs, ended: Ended) void {
        const last = &r.last.?; // Begun
        assert(last.ended == null);
        last.ended = ended;
    }
};

/// The books the reader asked for that the store can't be asked for yet, as Wi-Fi isn't
/// connected, or the services are being restarted, and may be stopping: held, copied, and
/// asked for once it can (screens/online.zig `look_to_downloads`).
pub const Held = struct {
    books: [held_max]Book = undefined,
    count: u32 = 0,

    const Book = struct { key: catalog.Id, kind: catalog.Id };

    /// More than are tapped in the half minute they're held, each asked about first.
    const held_max = 8;

    /// Whether there was room for the book named by `key` and `kind`.
    pub fn hold(h: *Held, key: []const u8, kind: []const u8) bool {
        assert(h.count <= held_max);
        assert(key.len > 0); // A store's book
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
        assert(h.count < held_max); // Room for another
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
    assert(h.lately.heard); // What follows was said since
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
        // Twice in one look: the second, of a sync noface didn't ask, undoes nothing
        const h = asked(&.{}, &.{ timed_out(10), case[0], case[0] }, 0);
        var r: Repairs = .{};
        try testing.expectEqual(none, r.due(&h, null, 0)); // Not known
        try testing.expectEqual(none, r.due(&h, between_s - 1, 0));
        try testing.expectEqual(case[1], r.due(&h, old, 0).?);
        r.began(.all, case[1], 5);
        r.over(.incomplete);
        // Asked for, and still the same old service: it didn't take
        try testing.expectEqual(none, r.due(&h, old, 5 + between_s - 1));
        try testing.expectEqual(case[1], r.due(&h, old, 5 + between_s).?);
    }
}

test "the reader's restart is held by no day, and is the day's for noface's own" {
    const h = asked(&.{}, &.{stuck}, 0);
    var r: Repairs = .{};
    for ([_]What{ .downloads, .all }, 1..) |what, at_s| {
        r.began(what, .reader, at_s);
        try testing.expectEqual(@as(?Ended, null), r.last.?.ended);
        r.over(.restarted);
        // The service still the old one, as after a restart that didn't take
        try testing.expectEqual(none, r.due(&h, old, at_s + between_s - 1));
        try testing.expectEqual(Cause.downloads_stuck, r.due(&h, old, at_s + between_s).?);
    }
}

test "what failed before the sync asked, behind transfers carried, or not noface's, is no cause" {
    const r: Repairs = .{};
    const before = asked(&.{ timed_out(10), stuck, list_failed }, &.{}, 0);
    try testing.expectEqual(sync_health.Problem.downloads_stuck, before.problem);
    try testing.expectEqual(none, r.due(&before, old, 0));
    // Failing again since, however soon it's tried again
    const since = asked(&.{stuck}, &.{timed_out(10)}, 0);
    try testing.expectEqual(Cause.downloads_stuck, r.due(&since, old, 0).?);
    const behind = asked(&.{}, &.{ down, list_failed }, 0);
    try testing.expectEqual(sync_health.Problem.sync_failing, behind.problem);
    try testing.expectEqual(none, r.due(&behind, old, 0));
    // Nor later, with nothing more said
    var quiet = behind;
    quiet.caught_up(2 * sync_health.quiet_s_max);
    try testing.expectEqual(none, r.due(&quiet, old, 0));
    // Carried only after it failed, the services get through too
    const through = asked(&.{}, &.{ timed_out(10), list_failed, down }, 0);
    try testing.expectEqual(none, r.due(&through, old, 0));
    // One of noface's that failed under an earlier watch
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
    // Asked for long ago, and nothing heard of it since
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
