//! How the device's own downloads and syncs are doing, as its software says: the last
//! sync's result, each book's download it has told of, and the one rule for whether
//! there's something to say of them (`Health.problem`). The family's reader
//! (platform/contracts.zig `SyncHealth`) turns what the device says into `Event`s; the
//! screen loop looks for a while after a sync or a download is asked for (`Watch`,
//! screens/online.zig `look_at_downloads`). Plain data, nothing of it saved.
//!
//! What the device says is outside data, and some of it is missed: everything here is
//! what was last heard, and is forgotten when it's no longer heard of, so a line missed
//! leaves less known, never something wrong for good.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("catalog.zig");
const wifi_pause = @import("wifi_pause.zig");
const Looks = @import("looks.zig").Looks;

/// Why a transfer, or a sync, came to nothing.
pub const Reason = enum {
    timed_out, // The other end never answered
    no_address, // Its name couldn't be looked up
    no_connection, // Nothing took the connection
    refused, // The other end answered, and refused it
    other,
};

/// A transfer as the device names it: its number, in one run of the device's transfer
/// service, which may give the same number again once it's started again.
pub const TransferId = struct { run: u32, number: u32 };

/// When a transfer put off is tried again: the time of day the device's log gives, in
/// seconds from its midnight, and how long that is from when it was put off.
pub const Retry = struct { at_s: u32, after_s: u32 };

/// Why a transfer was put off.
pub const Why = union(enum) {
    /// Behind others that go first: a queue at work, never a failure.
    behind_others,
    /// The network failed it.
    network: Reason,
    other,
};

/// One thing the device said.
pub const Event = union(enum) {
    /// A transfer asked for, of `book` (by its catalog key or its GUID), or of something
    /// that names no book (a cover, a list), whose id is empty.
    requested: struct { id: TransferId, book: catalog.Id },
    completed: TransferId,
    put_off: struct { id: TransferId, why: Why, retry: ?Retry },
    /// Ended for good, not completed.
    failed: struct { id: TransferId, reason: Reason },
    /// A book, by its key, this far down.
    progress: struct { book: catalog.Id, percent: u8 },
    /// A book, by its key, all down.
    arrived: catalog.Id,
    /// A sync couldn't get the list of the reader's books.
    sync_failed: Reason,
};

/// How a book's transfer is doing.
pub const State = union(enum) {
    asked, // Asked for, nothing heard of it since
    downloading: u8, // This percent of it here
    waiting: struct { why: Why, retry: ?Retry },
    failed: Reason,
};

/// A transfer of a book the device has told of.
const Transfer = struct {
    /// Null for one known by its progress alone, its asking missed.
    id: ?TransferId,
    /// The book, by its key or its GUID: a store asks for a book in two transfers, one
    /// named by each. Never empty.
    book: catalog.Id,
    state: State,
    /// Not heard of again by then, on the monotonic clock, it's forgotten: how it ended
    /// was missed.
    known_until_us: u64,
};

/// What one look at what the device said came to, besides each book's transfer.
pub const Look = struct {
    heard: bool = false, // The device had something new to say, of whatever
    /// Some of what it said since the last look was gone before it was read.
    missed: bool = false,
    completed: bool = false, // A transfer completed: the network carries them
    /// Transfers the network failed since the last that completed, and the last's reason.
    network_failures: u32 = 0,
    network_reason: Reason = .other,
    sync_failed: ?Reason = null,

    /// Whether it tells of a failure that is one only with Wi-Fi connected.
    pub fn blames_network(l: *const Look) bool {
        return l.network_failures > 0 or l.sync_failed != null;
    }
};

/// How the last sync heard of went.
pub const Sync = union(enum) { unknown, worked, failed: Reason };

/// Whether there's something to tell the reader. Stuck downloads come first: a sync gets
/// its list of books by a transfer too, so they fail it.
pub const Problem = enum { none, sync_failing, downloads_stuck };

/// The most books' transfers known at once. The most seen in a device's queue, after 12
/// days of none getting through, was 130, covers and lists, which aren't kept here,
/// among them.
const transfers_max = 128;
/// Transfers the network fails, none completing between, before downloads are stuck: one
/// alone may be a moment without a connection.
const stuck_failures = 2;
/// How long a transfer is taken to be as last heard: as long as a download is given.
const quiet_us_max = wifi_pause.download_watch_us;
/// The longest the device leaves a transfer before trying it again, as seen: how long
/// one put off is waited for when it doesn't say.
const retry_s_max = 30 * std.time.s_per_min;

pub const Health = struct {
    sync: Sync = .unknown,
    /// The network failing transfers, and how, until one completes; null for not.
    stuck: ?Reason = null,
    /// Transfers the network failed, with Wi-Fi connected, since the last completed.
    failures: u32 = 0,
    transfers: [transfers_max]Transfer = undefined,
    count: u32 = 0,
    /// The run of the device's transfer service last heard: its transfers alone are kept
    /// by number.
    run: ?u32 = null,

    pub fn problem(h: *const Health) Problem {
        h.invariants();
        if (h.stuck != null) return .downloads_stuck;
        return switch (h.sync) {
            .unknown, .worked => .none,
            .failed => .sync_failing,
        };
    }

    /// Something the device said, read at `now_us`, in the order it said it: each
    /// transfer's state kept, the rest noted in `look`.
    pub fn hear(h: *Health, event: Event, now_us: u64, look: *Look) void {
        h.invariants();
        switch (event) {
            .requested => |r| {
                h.heard_run(r.id.run);
                h.forget_number(r.id);
                h.forget_book(&r.book); // Asked for afresh
                if (r.book.len > 0) h.keep(.{
                    .id = r.id,
                    .book = r.book,
                    .state = .asked,
                    .known_until_us = now_us + quiet_us_max,
                });
            },
            .completed => |id| {
                h.heard_run(id.run);
                h.forget_number(id); // Its book is the catalog's to list now
                look.completed = true;
                look.network_failures = 0;
            },
            .put_off => |p| {
                h.heard_run(p.id.run);
                if (h.numbered(p.id)) |t| {
                    const after_s = if (p.retry) |retry| retry.after_s else retry_s_max;
                    t.state = .{ .waiting = .{ .why = p.why, .retry = p.retry } };
                    t.known_until_us = now_us + @as(u64, after_s) * std.time.us_per_s +
                        quiet_us_max;
                }
                switch (p.why) {
                    .behind_others, .other => {},
                    .network => |reason| {
                        look.network_failures +|= 1;
                        look.network_reason = reason;
                    },
                }
            },
            .failed => |f| {
                h.heard_run(f.id.run);
                if (h.numbered(f.id)) |t| {
                    t.state = .{ .failed = f.reason };
                    t.known_until_us = std.math.maxInt(u64); // Till it's asked for again
                }
            },
            .progress => |p| h.progressed(p.book, p.percent, now_us),
            .arrived => |book| h.forget_book(&book),
            .sync_failed => |reason| look.sync_failed = reason,
        }
        h.invariants();
    }

    /// A look ended, at `now_us`: what it came to taken in. A failure is one only with
    /// Wi-Fi `connected`; a transfer completed is one whenever it was.
    pub fn take(h: *Health, look: Look, connected: bool, now_us: u64) void {
        if (look.missed) assert(look.heard); // Told missed by what came after
        h.forget_quiet(now_us);
        if (look.completed) {
            h.failures = 0;
            h.stuck = null;
        }
        if (connected) {
            h.failures +|= look.network_failures;
            if (h.failures >= stuck_failures) {
                if (look.network_failures > 0) h.stuck = look.network_reason;
            }
            if (look.sync_failed) |reason| h.sync = .{ .failed = reason };
        }
        h.invariants();
    }

    /// The books' transfers waiting on a network that failed them, and when the soonest
    /// of them is tried again, if the device said.
    pub fn waiting_on_network(h: *const Health) struct { count: u32, next: ?Retry } {
        h.invariants();
        var count: u32 = 0;
        var soonest: ?*const Transfer = null;
        for (h.transfers[0..h.count]) |*t| {
            if (t.state != .waiting) continue;
            if (t.state.waiting.why != .network) continue;
            count += 1;
            if (t.state.waiting.retry == null) continue;
            if (soonest) |s| if (s.known_until_us <= t.known_until_us) continue;
            soonest = t;
        }
        assert(count <= h.count);
        const next = soonest orelse return .{ .count = count, .next = null };
        return .{ .count = count, .next = next.state.waiting.retry };
    }

    fn invariants(h: *const Health) void {
        assert(h.count <= transfers_max);
        if (h.stuck != null) assert(h.failures >= stuck_failures);
    }

    /// The device's transfer service heard in `run`: in another than before, it has been
    /// started again, and the numbers it gave are no longer its transfers'.
    fn heard_run(h: *Health, run: u32) void {
        assert(h.count <= transfers_max);
        if (h.run == run) return;
        h.run = run;
        var i = h.count;
        // From the last, as `forget` puts the last in the place of the one it takes
        while (i > 0) {
            i -= 1;
            if (h.transfers[i].id != null) h.forget(i);
        }
        for (h.transfers[0..h.count]) |*t| assert(t.id == null);
    }

    fn numbered(h: *Health, id: TransferId) ?*Transfer {
        assert(h.run.? == id.run); // Heard first
        for (h.transfers[0..h.count]) |*t| {
            const own = t.id orelse continue;
            assert(own.run == id.run); // Another run's are forgotten
            if (own.number == id.number) return t;
        }
        return null;
    }

    fn forget_number(h: *Health, id: TransferId) void {
        const t = h.numbered(id) orelse return;
        const i: u32 = @intCast(t - &h.transfers[0]);
        assert(i < h.count);
        h.forget(i);
        assert(h.numbered(id) == null); // One a number
    }

    fn of_book(h: *const Health, book: *const catalog.Id) ?u32 {
        assert(h.count <= transfers_max);
        for (h.transfers[0..h.count], 0..) |*t, i| {
            assert(t.book.len > 0);
            if (std.mem.eql(u8, t.book.slice(), book.slice())) return @intCast(i);
        }
        return null;
    }

    fn forget_book(h: *Health, book: *const catalog.Id) void {
        const i = h.of_book(book) orelse return;
        h.forget(i);
        assert(h.of_book(book) == null); // One a book's id
    }

    fn progressed(h: *Health, book: catalog.Id, percent: u8, now_us: u64) void {
        assert(book.len > 0);
        assert(percent <= 100);
        const known_until_us = now_us + quiet_us_max;
        const state: State = .{ .downloading = percent };
        if (h.of_book(&book)) |i| {
            h.transfers[i].state = state;
            h.transfers[i].known_until_us = known_until_us;
            return;
        }
        h.keep(.{ .id = null, .book = book, .state = state, .known_until_us = known_until_us });
    }

    /// `t` kept, in the place of the one due to be forgotten soonest when there's no
    /// room: less known, of what was heard longest ago.
    fn keep(h: *Health, t: Transfer) void {
        assert(t.book.len > 0);
        assert(h.of_book(&t.book) == null);
        if (h.count == transfers_max) {
            var oldest: u32 = 0;
            for (h.transfers[0..h.count], 0..) |*other, i| {
                const older = other.known_until_us < h.transfers[oldest].known_until_us;
                if (older) oldest = @intCast(i);
            }
            h.forget(oldest);
        }
        h.transfers[h.count] = t;
        h.count += 1;
        assert(h.of_book(&t.book) != null);
    }

    fn forget_quiet(h: *Health, now_us: u64) void {
        assert(h.count <= transfers_max);
        var i = h.count;
        while (i > 0) { // From the last, as in `heard_run`
            i -= 1;
            if (h.transfers[i].known_until_us <= now_us) h.forget(i);
        }
        for (h.transfers[0..h.count]) |*t| assert(t.known_until_us > now_us);
    }

    /// The transfer at `i` taken out, the last put in its place.
    fn forget(h: *Health, i: u32) void {
        assert(i < h.count);
        assert(h.count <= transfers_max);
        h.count -= 1;
        h.transfers[i] = h.transfers[h.count];
    }
};

/// The looks made while downloads asked for are given to come down
/// (`wifi_pause.download_watch_us`), Wi-Fi kept on for them.
pub const Watch = struct {
    looks: Looks = .{},
    /// Looked once: that look read what was said before the watch, from whenever, with
    /// Wi-Fi on or off, so its failures aren't counted.
    caught_up: bool = false,
    /// A sync asked for in it, and what has been seen of it.
    sync: ?struct { heard: bool = false, missed: bool = false, failed: bool = false } = null,

    /// Downloads asked for at `now_us`: watched from now, or for as long again.
    pub fn begin(w: *Watch, now_us: u64) void {
        if (w.looks.until_us == null) w.* = .{};
        w.looks.start(now_us, wifi_pause.download_watch_us);
        assert(w.looks.due(now_us));
    }

    /// A sync asked for, whose downloads are watched.
    pub fn sync_asked(w: *Watch) void {
        assert(w.looks.until_us != null); // Watched from before
        w.sync = .{};
    }

    /// Whether what `look`, due at `now_us`, comes to hangs on Wi-Fi being connected.
    pub fn asks_network(w: *const Watch, look: *const Look, now_us: u64) bool {
        if (!w.caught_up) return false;
        if (look.blames_network()) return true;
        return w.looks.last(now_us) and w.sync != null;
    }

    /// `look` made at `now_us`: the next `every_us` later, or the watch over.
    /// Whether it ended with a sync that nothing says failed, all it said read: one that
    /// worked, if the device says it's over.
    pub fn looked(w: *Watch, look: *const Look, now_us: u64, every_us: u64) bool {
        assert(w.looks.due(now_us));
        if (w.caught_up) {
            if (w.sync) |*sync| {
                if (look.heard) sync.heard = true;
                if (look.missed) sync.missed = true;
                if (look.sync_failed != null) sync.failed = true;
            }
        }
        w.caught_up = true;
        if (!w.looks.last(now_us)) {
            w.looks.next(now_us, every_us);
            return false;
        }
        const sync = w.sync;
        w.* = .{};
        assert(!w.looks.due(now_us));
        const seen = sync orelse return false;
        return seen.heard and !seen.missed and !seen.failed;
    }
};

const testing = std.testing;

fn id_of(number: u32) TransferId {
    return .{ .run = 1, .number = number };
}

fn requested(number: u32, book: []const u8) Event {
    return .{ .requested = .{ .id = id_of(number), .book = .of(book) } };
}

fn put_off(number: u32, why: Why) Event {
    const retry: Retry = .{ .at_s = 60, .after_s = 120 };
    return .{ .put_off = .{ .id = id_of(number), .why = why, .retry = retry } };
}

/// `events` heard in one look at `now_us`, with Wi-Fi connected.
fn hear_all(h: *Health, now_us: u64, events: []const Event) void {
    var look: Look = .{ .heard = true };
    for (events) |event| h.hear(event, now_us, &look);
    h.take(look, true, now_us);
}

fn state_of(h: *const Health, book: []const u8) ?State {
    const i = h.of_book(&.of(book)) orelse return null;
    return h.transfers[i].state;
}

test "a book's transfer goes from asked for to waiting to here, matched by its number" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ requested(1, "KEY1"), requested(2, "GUID1"), requested(3, "") });
    try testing.expectEqual(State.asked, state_of(&h, "KEY1").?);
    try testing.expectEqual(@as(u32, 2), h.count); // Of no book, it isn't kept
    // The match outlives the look its line was read in
    hear_all(&h, 1, &.{put_off(2, .{ .network = .timed_out })});
    const waiting = state_of(&h, "GUID1").?.waiting;
    try testing.expectEqual(Reason.timed_out, waiting.why.network);
    try testing.expectEqual(@as(u32, 60), waiting.retry.?.at_s);
    const progress: Event = .{ .progress = .{ .book = .of("KEY1"), .percent = 40 } };
    hear_all(&h, 2, &.{progress});
    try testing.expectEqual(@as(u8, 40), state_of(&h, "KEY1").?.downloading);
    const failed: Event = .{ .failed = .{ .id = id_of(2), .reason = .refused } };
    hear_all(&h, 3, &.{ .{ .arrived = .of("KEY1") }, failed });
    try testing.expectEqual(@as(?State, null), state_of(&h, "KEY1"));
    try testing.expectEqual(Reason.refused, state_of(&h, "GUID1").?.failed);
    // Asked for again, and here
    hear_all(&h, 4, &.{ requested(9, "GUID1"), .{ .completed = id_of(9) } });
    try testing.expectEqual(@as(u32, 0), h.count);
}

test "downloads are stuck once the network has failed two in a row, till one completes" {
    var h: Health = .{};
    const timed_out: Why = .{ .network = .timed_out };
    hear_all(&h, 0, &.{put_off(1, timed_out)});
    try testing.expectEqual(Problem.none, h.problem());
    // Behind others is a queue at work, and neither counts nor clears
    hear_all(&h, 1, &.{ put_off(1, .behind_others), put_off(2, .behind_others) });
    try testing.expectEqual(Problem.none, h.problem());
    hear_all(&h, 2, &.{put_off(2, timed_out)});
    try testing.expectEqual(Problem.downloads_stuck, h.problem());
    hear_all(&h, 3, &.{.{ .sync_failed = .timed_out }});
    try testing.expectEqual(Problem.downloads_stuck, h.problem());
    hear_all(&h, 4, &.{ put_off(3, timed_out), .{ .completed = id_of(1) } });
    try testing.expectEqual(Problem.sync_failing, h.problem()); // Still to work once
    // One completing between two failures: never two in a row
    const between = [_]Event{ put_off(3, timed_out), .{ .completed = id_of(2) } };
    hear_all(&h, 5, &(between ++ between ++ .{put_off(3, timed_out)}));
    try testing.expectEqual(@as(u32, 1), h.failures);
}

test "failures without Wi-Fi connected are no one's, but what completed did" {
    var h: Health = .{};
    var look: Look = .{ .network_failures = 5, .sync_failed = .timed_out };
    h.take(look, false, 0);
    try testing.expectEqual(Problem.none, h.problem());
    h.take(look, true, 0);
    try testing.expectEqual(Problem.downloads_stuck, h.problem());
    look = .{ .completed = true };
    h.take(look, false, 0);
    try testing.expectEqual(@as(?Reason, null), h.stuck);
}

test "what isn't heard of again is forgotten, one put off only after it's tried again" {
    var h: Health = .{};
    hear_all(&h, 0, &.{
        requested(1, "A"),
        requested(2, "B"),
        put_off(2, .{ .network = .timed_out }),
    });
    const waiting = h.waiting_on_network();
    try testing.expectEqual(@as(u32, 1), waiting.count);
    try testing.expectEqual(@as(u32, 60), waiting.next.?.at_s);
    hear_all(&h, quiet_us_max, &.{});
    try testing.expectEqual(@as(?State, null), state_of(&h, "A"));
    try testing.expect(state_of(&h, "B") != null);
    hear_all(&h, quiet_us_max + 120 * std.time.us_per_s, &.{});
    try testing.expectEqual(@as(u32, 0), h.count);
}

test "the device's service started again gives numbers anew: the old ones match nothing" {
    var h: Health = .{};
    const progress: Event = .{ .progress = .{ .book = .of("C"), .percent = 3 } };
    hear_all(&h, 0, &.{ requested(1, "A"), requested(2, "B"), progress });
    const other: TransferId = .{ .run = 2, .number = 1 };
    hear_all(&h, 1, &.{.{ .failed = .{ .id = other, .reason = .other } }});
    try testing.expectEqual(@as(?State, null), state_of(&h, "A"));
    try testing.expectEqual(@as(?State, null), state_of(&h, "B"));
    try testing.expect(state_of(&h, "C") != null); // Known by its book, not a number
}

test "more transfers than are kept: the newest are, and the rest are less known" {
    var h: Health = .{};
    for (0..transfers_max + 5) |i| {
        var name: [8]u8 = undefined;
        const book = try std.fmt.bufPrint(&name, "K{d}", .{i});
        hear_all(&h, i, &.{requested(@intCast(i), book)});
    }
    try testing.expectEqual(@as(u32, transfers_max), h.count);
    try testing.expectEqual(@as(?State, null), state_of(&h, "K4"));
    try testing.expect(state_of(&h, "K5") != null);
}

test "a watch says a sync worked only when all of it was read and nothing failed" {
    const every = wifi_pause.download_watch_us / 2;
    const heard: Look = .{ .heard = true };
    const cases = [_]struct { Look, bool }{
        .{ heard, true },
        .{ .{}, false }, // Nothing read at all
        .{ .{ .heard = true, .missed = true }, false },
        .{ .{ .heard = true, .sync_failed = .timed_out }, false },
    };
    for (cases) |case| {
        var w: Watch = .{};
        w.begin(0);
        w.sync_asked();
        // What was said before it is no part of it
        const before: Look = .{ .heard = true, .missed = true, .sync_failed = .timed_out };
        try testing.expect(!w.asks_network(&before, 0));
        try testing.expect(!w.looked(&before, 0, every));
        try testing.expect(!w.looked(&case[0], every, every));
        try testing.expect(w.asks_network(&.{}, 2 * every)); // The last look
        try testing.expectEqual(case[1], w.looked(&.{}, 2 * every, every));
        try testing.expectEqual(@as(?u64, null), w.looks.until_us);
    }
    // Downloads alone say nothing of a sync
    var w: Watch = .{};
    w.begin(0);
    try testing.expect(!w.looked(&heard, 0, 2 * every));
    try testing.expect(!w.looked(&heard, 2 * every, every));
}
