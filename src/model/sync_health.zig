//! How the device's own downloads and syncs are doing, as its software says: the last
//! sync's result, each book's download it has told of, and the one rule for whether
//! there's something to say of them (`Health.problem`). The family's reader
//! (platform/contracts.zig `SyncHealth`) turns what the device says into `Event`s, in the
//! order it said them and with the time it said them; the screen loop looks for a while
//! after a sync or a download is asked for (screens/online.zig `look_at_downloads`).
//! Plain data, nothing of it saved.
//!
//! Every time here is the device's own, in seconds, as it writes it by what it says: what
//! was said while nobody looked is as old as it is, not as old as its reading. What it
//! says is outside data, and some of it may be missed: everything here is what was last
//! heard, and is forgotten when it's no longer heard of, so a line missed leaves less
//! known, never something wrong for good.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("catalog.zig");
const wifi_pause = @import("wifi_pause.zig");

/// Why a transfer, or a sync, came to nothing.
pub const Reason = enum {
    timed_out, // The other end never answered
    no_address, // Its name couldn't be looked up
    no_connection, // Nothing took the connection
    refused, // The other end answered, and refused it
    given_up, // Taken back by whoever asked for it, as one that waited too long for its turn
    other,
};

/// A transfer as the device names it: its number, in one run of the device's transfer
/// service, which may give the same number again once it's started again.
pub const TransferId = struct { run: u32, number: u32 };

/// When a transfer put off is tried again: the time of day the device gives, in seconds
/// from its midnight, and how long that is from when it was put off.
pub const Retry = struct { at_s: u32, after_s: u32 };

/// Why a transfer was put off.
pub const Why = union(enum) {
    /// Behind others that go first: a queue at work, never a failure.
    behind_others,
    /// The network failed it.
    network: Reason,
    /// The other end answered, with an error.
    server,
    other,
};

/// How a try at a transfer ended.
pub const End = union(enum) {
    completed,
    put_off: struct { why: Why, retry: ?Retry },
    /// For good, not completed.
    failed: Reason,
};

/// One thing the device said.
pub const Event = union(enum) {
    /// A transfer asked for, of `book` (by its catalog key or its GUID), or of something
    /// that names no book (a cover, a list), whose id is empty.
    requested: struct { id: TransferId, book: catalog.Id },
    /// A try ended, made on a network or not: one that waited its turn never was.
    ended: struct { id: TransferId, end: End, on_network: bool },
    /// A book, by its key, this far down.
    progress: struct { book: catalog.Id, percent: u8 },
    /// A book, by its key, all down.
    arrived: catalog.Id,
    /// A sync got the list of the reader's books and took it in, or couldn't.
    sync_worked,
    sync_failed: Reason,
};

/// How a book's transfer is doing.
pub const State = union(enum) {
    asked, // Asked for: nothing heard of it since, or what was may be out of date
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
    heard_s: i64,

    /// When it's tried again, if it waits and the device said when.
    fn due_s(t: *const Transfer) ?i64 {
        assert(t.book.len > 0);
        if (t.state != .waiting) return null;
        const retry = t.state.waiting.retry orelse return null;
        return t.heard_s + retry.after_s;
    }

    /// How long after it was last heard of it's forgotten, how it ended missed: as long
    /// as a download is given, from its next try for one waiting. Null for one that
    /// failed, which is so till it's asked for again.
    fn known_s(t: *const Transfer) ?u32 {
        return switch (t.state) {
            .asked, .downloading => quiet_s_max,
            .waiting => |w| quiet_s_max + if (w.retry) |retry| retry.after_s else retry_s_max,
            .failed => null,
        };
    }
};

/// What one look at what the device said came to: all of it read, or more to read.
pub const Look = enum { caught_up, behind };

/// How the last sync heard of went.
pub const Sync = union(enum) { unknown, worked, failed: Reason };

/// Whether there's something to tell the reader. Stuck downloads come first: a sync gets
/// its list of books by a transfer too, so they fail it.
pub const Problem = enum { none, sync_failing, downloads_stuck };

/// The most books' transfers known at once. The most seen in a device's queue, after 12
/// days of none getting through, was 130, covers and lists, which aren't kept here,
/// among them.
const transfers_max = 128;
/// How long a transfer is taken to be as last heard, and a network one was seen on taken
/// to be there: as long as a download is given.
const quiet_s_max: u32 = wifi_pause.download_watch_us / std.time.us_per_s;
/// How soon, at least, and how late, at most, the device tries a transfer the network
/// failed again, as seen.
const retry_s_min = 2 * std.time.s_per_min;
const retry_s_max = 30 * std.time.s_per_min;

comptime {
    assert(retry_s_min < retry_s_max);
    // Wi-Fi gone for a moment is back before a second failure counts
    assert(wifi_pause.connect_us_max / std.time.us_per_s < retry_s_min);
}

pub const Health = struct {
    /// Whether something was wrong when all the device had said was last read
    /// (`caught_up`): never as it seemed halfway through.
    problem: Problem = .none,
    sync: Sync = .unknown,
    /// The network failing transfers, and how, until it carries one; null for not.
    stuck: ?Reason = null,
    /// When the network first failed a transfer since it last carried one; null for not.
    failing_since_s: ?i64 = null,
    /// When a transfer was last tried on a network.
    on_network_s: ?i64 = null,
    /// The time of the last thing the device said, as last caught up with.
    now_s: i64 = 0,
    transfers: [transfers_max]Transfer = undefined,
    count: u32 = 0,
    /// The run of the device's transfer service last heard: its transfers alone are kept
    /// by number.
    run: ?u32 = null,

    /// Something the device said, at `at_s`, in the order it said it.
    pub fn hear(h: *Health, event: Event, at_s: i64) void {
        h.invariants();
        switch (event) {
            .requested => |r| {
                h.heard_run(r.id.run);
                h.forget_number(r.id);
                h.forget_book(&r.book); // Asked for afresh
                if (r.book.len > 0) {
                    h.keep(.{ .id = r.id, .book = r.book, .state = .asked, .heard_s = at_s });
                }
            },
            .ended => |e| {
                h.heard_run(e.id.run);
                if (e.on_network) h.on_network_s = at_s;
                h.transfer_ended(e.id, e.end, at_s);
                h.network_told(e.end, e.on_network, at_s);
            },
            .progress => |p| h.progressed(p.book, p.percent, at_s),
            .arrived => |book| h.forget_book(&book),
            .sync_worked => h.sync = .worked,
            // Without a network there's no list to get: a failure only when a transfer was
            // tried on one in the time a sync takes
            .sync_failed => |reason| if (h.on_network_s) |tried_s| {
                if (@abs(at_s - tried_s) <= quiet_s_max) h.sync = .{ .failed = reason };
            },
        }
        h.invariants();
    }

    /// Some of what the device said is lost: how each transfer is doing may have changed,
    /// though which is which book's hasn't, and the network may have carried one since it
    /// failed another.
    pub fn missed_some(h: *Health) void {
        h.invariants();
        for (h.transfers[0..h.count]) |*t| {
            switch (t.state) {
                .asked, .downloading, .waiting => t.state = .asked,
                .failed => {},
            }
        }
        if (h.stuck == null) h.failing_since_s = null;
        h.invariants();
    }

    /// All the device has said is read, the last of it at `now_s`: what's quiet is
    /// forgotten, and whether something is wrong is settled.
    pub fn caught_up(h: *Health, now_s: i64) void {
        h.invariants();
        var i = h.count;
        while (i > 0) { // From the last, as `forget` puts the last where it takes one
            i -= 1;
            const t = &h.transfers[i];
            const known_s = t.known_s() orelse continue;
            // Heard of in the future too: the device's clock was set back
            if (@abs(now_s - t.heard_s) >= known_s) h.forget(i);
        }
        h.now_s = now_s;
        h.problem = if (h.stuck != null) .downloads_stuck else switch (h.sync) {
            .unknown, .worked => .none,
            .failed => .sync_failing,
        };
        h.invariants();
    }

    /// The books' transfers waiting on a network that failed them, and the soonest any of
    /// them is still to be tried again, if the device said.
    pub fn waiting_on_network(h: *const Health) struct { count: u32, next: ?Retry } {
        h.invariants();
        var count: u32 = 0;
        var soonest: ?*const Transfer = null;
        for (h.transfers[0..h.count]) |*t| {
            if (t.state != .waiting) continue;
            if (t.state.waiting.why != .network) continue;
            count += 1;
            const due_s = t.due_s() orelse continue;
            if (due_s <= h.now_s) continue; // Tried since, or about to be
            if (soonest) |s| if (s.due_s().? <= due_s) continue;
            soonest = t;
        }
        assert(count <= h.count);
        const next = soonest orelse return .{ .count = count, .next = null };
        return .{ .count = count, .next = next.state.waiting.retry };
    }

    fn invariants(h: *const Health) void {
        assert(h.count <= transfers_max);
        if (h.stuck != null) assert(h.failing_since_s != null);
    }

    /// The device's transfer service heard in `run`: in another than before, it has been
    /// started again, and the numbers it gave are no longer its transfers'.
    fn heard_run(h: *Health, run: u32) void {
        assert(h.count <= transfers_max);
        if (h.run == run) return;
        h.run = run;
        var i = h.count;
        while (i > 0) { // From the last, as in `caught_up`
            i -= 1;
            if (h.transfers[i].id != null) h.forget(i);
        }
        for (h.transfers[0..h.count]) |*t| assert(t.id == null);
    }

    /// A try at the transfer `id` ended: its book's state, if it's a book's.
    fn transfer_ended(h: *Health, id: TransferId, end: End, at_s: i64) void {
        const t = h.numbered(id) orelse return;
        assert(t.book.len > 0);
        t.heard_s = at_s;
        switch (end) {
            .completed => h.forget_number(id), // Its book is the catalog's to list now
            .put_off => |p| t.state = .{ .waiting = .{ .why = p.why, .retry = p.retry } },
            .failed => |reason| t.state = .{ .failed = reason },
        }
    }

    /// What a try's end says of the network: whatever was answered was carried.
    fn network_told(h: *Health, end: End, on_network: bool, at_s: i64) void {
        switch (end) {
            .completed => h.network_carries(),
            .put_off => |p| switch (p.why) {
                .network => |reason| h.network_failed(reason, on_network, at_s),
                .server => h.network_carries(),
                .behind_others, .other => {},
            },
            .failed => |reason| switch (reason) {
                .timed_out, .no_address, .no_connection => {
                    h.network_failed(reason, on_network, at_s);
                },
                .refused => h.network_carries(),
                .given_up, .other => {},
            },
        }
    }

    fn network_carries(h: *Health) void {
        h.failing_since_s = null;
        h.stuck = null;
        h.invariants();
    }

    /// The network failed a try, made on one or not. One moment without Wi-Fi fails every
    /// transfer under way, a book's two among them, so downloads are stuck only when one
    /// still fails after the first to fail could be tried again. A failure on no network
    /// is the network's absence, not a fault.
    fn network_failed(h: *Health, reason: Reason, on_network: bool, at_s: i64) void {
        if (!on_network) {
            h.on_network_s = null;
            return;
        }
        assert(h.on_network_s != null);
        const since_s = h.failing_since_s orelse at_s;
        h.failing_since_s = @min(since_s, at_s); // The device's clock may be set back
        if (at_s - since_s >= retry_s_min) h.stuck = reason;
        h.invariants();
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

    fn progressed(h: *Health, book: catalog.Id, percent: u8, at_s: i64) void {
        assert(book.len > 0);
        assert(percent <= 100);
        const state: State = .{ .downloading = percent };
        if (h.of_book(&book)) |i| {
            h.transfers[i].state = state;
            h.transfers[i].heard_s = at_s;
            return;
        }
        h.keep(.{ .id = null, .book = book, .state = state, .heard_s = at_s });
    }

    /// `t` kept, in the place of the one heard of longest ago when there's no room.
    fn keep(h: *Health, t: Transfer) void {
        assert(t.book.len > 0);
        assert(h.of_book(&t.book) == null);
        if (h.count == transfers_max) {
            var oldest: u32 = 0;
            for (h.transfers[0..h.count], 0..) |*other, i| {
                if (other.heard_s < h.transfers[oldest].heard_s) oldest = @intCast(i);
            }
            h.forget(oldest);
        }
        h.transfers[h.count] = t;
        h.count += 1;
        assert(h.of_book(&t.book) != null);
    }

    /// The transfer at `i` taken out, the last put in its place.
    fn forget(h: *Health, i: u32) void {
        assert(i < h.count);
        assert(h.count <= transfers_max);
        h.count -= 1;
        h.transfers[i] = h.transfers[h.count];
    }
};

const testing = std.testing;
const minute = std.time.s_per_min;

fn id_of(number: u32) TransferId {
    return .{ .run = 1, .number = number };
}

fn requested(number: u32, book: []const u8) Event {
    return .{ .requested = .{ .id = id_of(number), .book = .of(book) } };
}

fn ended(number: u32, end: End) Event {
    return .{ .ended = .{ .id = id_of(number), .end = end, .on_network = true } };
}

fn put_off(number: u32, why: Why, after_s: u32) Event {
    const retry: Retry = .{ .at_s = after_s, .after_s = after_s };
    return ended(number, .{ .put_off = .{ .why = why, .retry = retry } });
}

const timed_out: Why = .{ .network = .timed_out };

/// `events` said at `at_s`, and nothing more.
fn hear_all(h: *Health, at_s: i64, events: []const Event) void {
    for (events) |event| h.hear(event, at_s);
    h.caught_up(at_s);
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
    hear_all(&h, 1, &.{put_off(2, timed_out, minute)});
    const waiting = state_of(&h, "GUID1").?.waiting;
    try testing.expectEqual(Reason.timed_out, waiting.why.network);
    try testing.expectEqual(@as(u32, minute), waiting.retry.?.at_s);
    hear_all(&h, 2, &.{.{ .progress = .{ .book = .of("KEY1"), .percent = 40 } }});
    try testing.expectEqual(@as(u8, 40), state_of(&h, "KEY1").?.downloading);
    hear_all(&h, 3, &.{ .{ .arrived = .of("KEY1") }, ended(2, .{ .failed = .refused }) });
    try testing.expectEqual(@as(?State, null), state_of(&h, "KEY1"));
    // Said twice, it's the same
    hear_all(&h, 3, &.{ended(2, .{ .failed = .refused })});
    try testing.expectEqual(Reason.refused, state_of(&h, "GUID1").?.failed);
    // Asked for again, and here
    hear_all(&h, 4, &.{ requested(9, "GUID1"), ended(9, .completed) });
    try testing.expectEqual(@as(u32, 0), h.count);
}

test "one moment without a connection is never stuck downloads, however many it fails" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ put_off(1, timed_out, 300), put_off(2, timed_out, 300) });
    hear_all(&h, retry_s_min - 1, &.{put_off(3, timed_out, 300)});
    try testing.expectEqual(Problem.none, h.problem);
    // Still failing once the first could be tried again
    hear_all(&h, retry_s_min, &.{put_off(1, timed_out, 300)});
    try testing.expectEqual(Problem.downloads_stuck, h.problem);
    // Till the network carries one: an answer, even an error
    hear_all(&h, retry_s_min + 1, &.{put_off(4, .server, 10)});
    try testing.expectEqual(Problem.none, h.problem);
}

test "a transfer behind others, given up or never on a network is no failure of it" {
    var h: Health = .{};
    for (0..10) |i| {
        const at_s: i64 = @intCast(i * retry_s_min);
        hear_all(&h, at_s, &.{ put_off(1, .behind_others, 0), ended(2, .{ .failed = .given_up }) });
        const alone: End = .{ .put_off = .{ .why = timed_out, .retry = null } };
        h.hear(.{ .ended = .{ .id = id_of(3), .end = alone, .on_network = false } }, at_s);
        h.hear(.{ .sync_failed = .timed_out }, at_s); // Nor is a sync's
        h.caught_up(at_s);
        try testing.expectEqual(Problem.none, h.problem);
    }
}

test "a sync fails and works as the device says, whatever is missed between" {
    var h: Health = .{};
    // A list given up while it waited its turn, others tried on a network meanwhile
    hear_all(&h, 0, &.{ ended(1, .completed), .{ .sync_failed = .timed_out } });
    try testing.expectEqual(Problem.sync_failing, h.problem);
    h.missed_some();
    h.caught_up(1);
    try testing.expectEqual(Problem.sync_failing, h.problem);
    hear_all(&h, 2, &.{.sync_worked});
    try testing.expectEqual(Problem.none, h.problem);
    // Stuck downloads said first
    hear_all(&h, 10, &.{ put_off(1, timed_out, 300), .{ .sync_failed = .timed_out } });
    hear_all(&h, 10 + retry_s_min, &.{put_off(1, timed_out, 300)});
    try testing.expectEqual(Problem.downloads_stuck, h.problem);
}

test "with some missed, transfers keep their books but not how they do, nor a first failure" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ requested(1, "A"), requested(2, "B"), put_off(1, timed_out, 300) });
    hear_all(&h, 0, &.{ended(2, .{ .failed = .refused })});
    h.missed_some();
    try testing.expectEqual(State.asked, state_of(&h, "A").?);
    try testing.expectEqual(Reason.refused, state_of(&h, "B").?.failed);
    // One may have come down between: the next failure is a first
    hear_all(&h, retry_s_min, &.{put_off(1, timed_out, 300)});
    try testing.expectEqual(Problem.none, h.problem);
    try testing.expectEqual(Reason.timed_out, state_of(&h, "A").?.waiting.why.network);
}

test "the next try is the soonest still to come, by when each was put off" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ requested(1, "A"), requested(2, "B"), requested(3, "C") });
    hear_all(&h, 0, &.{ put_off(1, timed_out, 30 * minute), put_off(3, timed_out, 5 * minute) });
    hear_all(&h, 25 * minute, &.{put_off(2, timed_out, 10 * minute)});
    // A in 5 minutes, B in 10; C's has passed, and it isn't known any more
    const waiting = h.waiting_on_network();
    try testing.expectEqual(@as(u32, 2), waiting.count);
    try testing.expectEqual(@as(u32, 30 * minute), waiting.next.?.at_s);
    hear_all(&h, 35 * minute, &.{});
    try testing.expectEqual(@as(?Retry, null), h.waiting_on_network().next);
}

test "what isn't heard of again is forgotten, one put off only after it's tried again" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ requested(1, "A"), requested(2, "B"), put_off(2, timed_out, 120) });
    hear_all(&h, quiet_s_max, &.{});
    try testing.expectEqual(@as(?State, null), state_of(&h, "A"));
    try testing.expect(state_of(&h, "B") != null);
    hear_all(&h, quiet_s_max + 120, &.{});
    try testing.expectEqual(@as(u32, 0), h.count);
    // The device's clock set back a day: nothing is known for a day more
    hear_all(&h, 0, &.{requested(3, "C")});
    hear_all(&h, -std.time.s_per_day, &.{});
    try testing.expectEqual(@as(u32, 0), h.count);
}

test "the device's service started again gives numbers anew: the old ones match nothing" {
    var h: Health = .{};
    const progress: Event = .{ .progress = .{ .book = .of("C"), .percent = 3 } };
    hear_all(&h, 0, &.{ requested(1, "A"), requested(2, "B"), progress });
    const other: TransferId = .{ .run = 2, .number = 1 };
    const failed: End = .{ .failed = .other };
    hear_all(&h, 1, &.{.{ .ended = .{ .id = other, .end = failed, .on_network = true } }});
    try testing.expectEqual(@as(?State, null), state_of(&h, "A"));
    try testing.expectEqual(@as(?State, null), state_of(&h, "B"));
    try testing.expect(state_of(&h, "C") != null); // Known by its book, not a number
}

test "more transfers than are kept: the newest are, and the rest are less known" {
    var h: Health = .{};
    for (0..transfers_max + 5) |i| {
        var name: [8]u8 = undefined;
        const book = try std.fmt.bufPrint(&name, "K{d}", .{i});
        h.hear(requested(@intCast(i), book), @intCast(i));
    }
    try testing.expectEqual(@as(u32, transfers_max), h.count);
    try testing.expectEqual(@as(?State, null), state_of(&h, "K4"));
    try testing.expect(state_of(&h, "K5") != null);
}
