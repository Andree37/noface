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
//! heard, and how a transfer is doing is no longer said once it's quiet, so a line missed
//! leaves less known, never something wrong for good.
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
    asked, // Asked for: how it's doing isn't known, nothing heard of it, or not lately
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
    /// Heard since the asks were last looked at (`asks_seen`): whether it was said before
    /// the store was asked for its book is still to be told.
    fresh: bool = true,

    /// Whether it's of the book of `key` and `guid`, by either.
    fn is_of(t: *const Transfer, key: []const u8, guid: []const u8) bool {
        assert(t.book.len > 0); // So a book with no key, or no GUID, matches none by it
        const book = t.book.slice();
        return std.mem.eql(u8, book, key) or std.mem.eql(u8, book, guid);
    }

    /// Whether it waits on a network that failed it.
    fn waits_on_network(t: *const Transfer) bool {
        return t.state == .waiting and t.state.waiting.why == .network;
    }

    /// When it's tried again, if it waits and the device said when.
    fn due_s(t: *const Transfer) ?i64 {
        assert(t.book.len > 0);
        if (t.state != .waiting) return null;
        const retry = t.state.waiting.retry orelse return null;
        return t.heard_s + retry.after_s;
    }

    /// How long after it was last heard of what was heard is out of date: as long as a
    /// download is given, from its next try for one waiting. Null for one whose state
    /// doesn't pass: how it's doing not known already, or failed, till it's asked again.
    /// One waiting with no time given is taken to wait as long as the longest seen, but one
    /// giving its turn to others, which the device says each time, not at all.
    fn known_s(t: *const Transfer) ?u32 {
        assert(t.book.len > 0);
        const result: ?u32 = switch (t.state) {
            .downloading => quiet_s_max,
            .waiting => |w| waiting: {
                if (w.retry) |retry| break :waiting quiet_s_max + retry.after_s;
                break :waiting switch (w.why) {
                    .behind_others => quiet_s_max,
                    .network, .server, .other => quiet_s_max + retry_s_max,
                };
            },
            .asked, .failed => null,
        };
        if (result) |known| assert(known >= quiet_s_max);
        return result;
    }

    /// Whether how it's doing, as last heard, is still known at `now_s`. Heard of in the
    /// future it may not be either: the device's clock was set back.
    fn known_at(t: *const Transfer, now_s: i64) bool {
        assert(t.book.len > 0);
        const known = t.known_s() orelse return true;
        return @abs(now_s - t.heard_s) < known;
    }
};

/// What was last heard of a book's download, of its two transfers.
pub const Heard = struct {
    state: State,
    at_s: i64, // When it was said
    next_s: ?i64, // When it's tried again: still to come, if the device said

    /// Whether this says more of the book's download than `other`, the other of its two
    /// transfers. One only asked for says nothing, but that the book is asked for again
    /// after one that failed; one giving its turn to others doesn't stop a book already
    /// coming down; else the one heard of last does.
    fn outweighs(new: *const Heard, other: *const Heard) bool {
        if (new.state == .asked and other.state != .failed) return false;
        if (other.state == .asked and new.state != .failed) return true;
        if (new.behind_others() and other.state == .downloading) return false;
        if (other.behind_others() and new.state == .downloading) return true;
        return new.at_s >= other.at_s;
    }

    fn behind_others(heard: *const Heard) bool {
        return heard.state == .waiting and heard.state.waiting.why == .behind_others;
    }
};

/// What one look at what the device said came to: all of it read, or more to read.
pub const Look = enum { caught_up, behind };

/// How the last sync heard of went.
pub const Sync = union(enum) {
    unknown,
    worked,
    /// `asked_here` when it failed after noface asked for one (`Health.sync_asked`), and
    /// before another ended: else one before that, which a lock may have cut short. The
    /// device doesn't say which ask a sync answers, so one asked before it, and still
    /// failing after, is taken for noface's.
    failed: struct { reason: Reason, asked_here: bool },
};

/// Where the sync noface asked for has got to.
const Ask = enum {
    none, // None asked, or it's over
    asked, // Asked: what's read next was said before it
    under_way, // All said before it is read: a sync ending now is taken for it
};

/// Whether there's something to tell the reader. Stuck downloads come first: a sync gets
/// its list of books by a transfer too, so they fail it.
pub const Problem = enum { none, sync_failing, downloads_stuck };

/// The most books' transfers known at once, the one heard of longest ago making room for
/// another. The most seen in a device's queue, after 12 days of none getting through, was
/// 130, covers and lists, which aren't kept here, among them.
pub const transfers_max = 128;
/// How long a transfer is taken to be as last heard, and a network one was seen on taken
/// to be there: as long as a download is given.
pub const quiet_s_max: u32 = wifi_pause.download_watch_us / std.time.us_per_s;
/// How soon, at least, and how late, at most, the device tried again the transfers the
/// network kept failing: it leaves each longer the more it fails, 2, 5 and 30 minutes seen.
const retry_s_min = 2 * std.time.s_per_min;
pub const retry_s_max = 30 * std.time.s_per_min;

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
    ask: Ask = .none,
    /// The network failing transfers, and how, until it carries one; null for not.
    stuck: ?Reason = null,
    /// When the network first failed a transfer since it last carried one; null for not.
    failing_since_s: ?i64 = null,
    /// When it last carried one, if that's been heard.
    carried_s: ?i64 = null,
    /// When a transfer was last tried on a network.
    on_network_s: ?i64 = null,
    /// What was said since the downloads were last watched (`watched`), all before that
    /// read: whether that's what is heard now, and which failures were.
    lately: struct { heard: bool = false, sync_failed: bool = false, stuck: bool = false } = .{},
    /// The time of the last thing the device said, as last caught up with: as it wrote it,
    /// and moved with the clock since (`clock_moved`).
    said_s: i64 = 0,
    now_s: i64 = 0,
    /// How many times a book's transfer was heard to end with all of it here, going round
    /// past the most: it moving on says the device's catalog may list a book anew.
    landed: u32 = 0,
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
            .arrived => |book| {
                h.landed +%= 1;
                h.forget_book(&book);
            },
            .sync_worked => {
                h.sync = .worked;
                if (h.ask == .under_way) h.ask = .none;
            },
            // Without a network there's no list to get: a failure only when a transfer was
            // tried on one in the time a sync takes
            .sync_failed => |reason| if (h.on_network_s) |tried_s| {
                if (@abs(at_s - tried_s) > quiet_s_max) return;
                h.sync = .{ .failed = .{ .reason = reason, .asked_here = h.ask == .under_way } };
                // Another's failing after it, the device's own, doesn't undo it
                if (h.ask == .under_way) h.lately.sync_failed = true;
                if (h.ask == .under_way) h.ask = .none;
            },
        }
        h.invariants();
    }

    /// Downloads are watched from now, for a sync or a download just asked for: what failed
    /// before says nothing of how these go.
    pub fn watched(h: *Health) void {
        h.invariants();
        h.lately = .{};
    }

    /// Noface asked the device to sync: how it ends is what `problem` waits for.
    pub fn sync_asked(h: *Health) void {
        h.invariants();
        h.ask = .asked;
    }

    /// The time the sync asked for was given is over, all said in it read: with no end
    /// heard, the one before it is the last known again.
    pub fn watch_over(h: *Health) void {
        h.invariants();
        h.ask = .none;
        h.settle();
        if (h.sync != .failed) assert(h.problem != .sync_failing);
    }

    /// Some of what the device said is lost: the network may have carried a transfer since
    /// it failed another, so a first failure is one no more. Each transfer keeps its book,
    /// and what was last heard of it till that's out of date (`caught_up`).
    pub fn missed_some(h: *Health) void {
        h.invariants();
        if (h.stuck == null) h.failing_since_s = null;
        h.invariants();
    }

    /// All the device has said is read, the last of it at `said_s`: how a quiet transfer is
    /// doing is no longer known, though which book it's of is, till it ends, the device's
    /// transfer service is started again or there's no room; and whether something is
    /// wrong is settled.
    pub fn caught_up(h: *Health, said_s: i64) void {
        h.invariants();
        if (said_s != h.said_s) h.now_s = said_s; // Else nothing new, and the clock may be set
        h.said_s = said_s;
        const now_s = h.now_s;
        var i = h.count;
        while (i > 0) { // From the last, as `forget` puts the last where it takes one
            i -= 1;
            const t = &h.transfers[i];
            if (t.known_at(now_s)) continue;
            // With no number, nothing heard later could be matched to it
            if (t.id == null) h.forget(i) else t.state = .asked;
        }
        if (h.ask == .asked) h.ask = .under_way;
        h.lately.heard = true;
        h.settle();
    }

    /// Whether something is wrong, by all that's been heard. While the sync noface asked
    /// for is under way, one that failed before it isn't news: said only if it had been.
    fn settle(h: *Health) void {
        const failed = h.sync == .failed;
        const was_said = h.problem == .sync_failing;
        h.problem = .none;
        if (failed and (h.ask == .none or was_said)) h.problem = .sync_failing;
        if (h.stuck != null) h.problem = .downloads_stuck;
        if (h.problem == .sync_failing) assert(h.sync == .failed); // Its reason is known
        h.invariants();
    }

    /// The books' transfers waiting on a network that failed them, and the soonest any of
    /// them is still to be tried again, if the device said.
    pub fn waiting_on_network(h: *const Health) struct { count: u32, next: ?Retry } {
        h.invariants();
        var count: u32 = 0;
        for (h.transfers[0..h.count]) |*t| {
            if (t.waits_on_network()) count += 1;
        }
        assert(count <= h.count);
        const next = h.next_tried(h.now_s) orelse return .{ .count = count, .next = null };
        return .{ .count = count, .next = next.state.waiting.retry };
    }

    /// When the soonest of the books' transfers waiting on a network that failed them is
    /// tried again, still to come at `now_s`; null with none the device said when of.
    pub fn next_try_s(h: *const Health, now_s: i64) ?i64 {
        const next = h.next_tried(now_s) orelse return null;
        return next.due_s().?; // As `next_tried` picked it by
    }

    fn next_tried(h: *const Health, now_s: i64) ?*const Transfer {
        h.invariants();
        var soonest: ?*const Transfer = null;
        for (h.transfers[0..h.count]) |*t| {
            if (!t.waits_on_network()) continue;
            const due_s = t.due_s() orelse continue;
            if (due_s <= now_s) continue; // Tried since, or about to be
            if (soonest) |s| if (s.due_s().? <= due_s) continue;
            soonest = t;
        }
        if (soonest) |s| assert(s.due_s().? > now_s);
        return soonest;
    }

    /// What was last heard of the download of the book the catalog knows by `key` and
    /// `guid`, as it's known at `now_s`; null for one nothing was heard of. Asked between
    /// looks too: what was heard goes out of date by the clock, not only as it's read.
    pub fn heard_of(h: *const Health, key: []const u8, guid: []const u8, now_s: i64) ?Heard {
        h.invariants();
        var most: ?Heard = null;
        for (h.transfers[0..h.count]) |*t| {
            if (!t.is_of(key, guid)) continue;
            const due_s = t.due_s();
            const heard: Heard = .{
                .state = if (t.known_at(now_s)) t.state else .asked,
                .at_s = t.heard_s,
                .next_s = if (due_s) |s| if (s > now_s) s else null else null,
            };
            if (most) |other| if (!heard.outweighs(&other)) continue;
            most = heard;
        }
        if (most) |heard| if (heard.next_s) |next_s| assert(next_s > now_s);
        if (most == null) assert(h.of_book(&.of(key)) == null); // By its key alone, at least
        return most;
    }

    /// The clock the device writes its account by was set, `moved_s` on, before anything of
    /// it is read: every time heard moves with it, so each is as long ago as it was.
    pub fn clock_moved(h: *Health, moved_s: i64) void {
        h.invariants();
        for (h.transfers[0..h.count]) |*t| t.heard_s += moved_s;
        for ([_]*?i64{ &h.failing_since_s, &h.carried_s, &h.on_network_s }) |at| {
            if (at.*) |at_s| at.* = at_s + moved_s;
        }
        h.now_s += moved_s;
        h.invariants();
    }

    /// Every ask is weighed against what was heard: the rest is news, whatever the clocks
    /// do after.
    pub fn asks_seen(h: *Health) void {
        h.invariants();
        for (h.transfers[0..h.count]) |*t| t.fresh = false;
    }

    /// The store was asked afresh for the book of `key` and `guid`: how its transfers did up
    /// to `before_s`, of what's fresh, or all that was heard (null), says nothing of it any
    /// more. Their numbers are kept, as the device may go on with one it has.
    pub fn asked_afresh(h: *Health, key: []const u8, guid: []const u8, before_s: ?i64) void {
        h.invariants();
        var i = h.count;
        while (i > 0) { // From the last, as in `caught_up`
            i -= 1;
            const t = &h.transfers[i];
            if (!t.is_of(key, guid)) continue;
            if (before_s) |s| if (!t.fresh or t.heard_s > s) continue;
            if (t.id == null) h.forget(i) else t.state = .asked;
        }
        h.invariants();
    }

    /// The book of `key` and `guid` is here, or was taken off: its transfers are over.
    pub fn over(h: *Health, key: []const u8, guid: []const u8) void {
        h.invariants();
        var i = h.count;
        while (i > 0) { // From the last, as in `caught_up`
            i -= 1;
            if (h.transfers[i].is_of(key, guid)) h.forget(i);
        }
        h.invariants();
    }

    /// What's wrong that the device's services may be at fault for, by what was heard since
    /// the downloads were last watched: downloads stuck and failing still, or the sync
    /// noface asked for ended in a failure while the network carried nothing. With
    /// transfers carried in the time a sync is given, its list only waited too long behind
    /// them.
    pub fn failing(h: *const Health) Problem {
        h.invariants();
        if (h.lately.stuck) return .downloads_stuck;
        if (!h.lately.sync_failed) return .none;
        if (h.sync != .failed) return .none; // One worked since
        const carried_s = h.carried_s orelse return .sync_failing;
        return if (@abs(h.now_s - carried_s) < quiet_s_max) .none else .sync_failing;
    }

    /// Whether a book is on its way down, as last heard, or was just asked for.
    pub fn book_coming(h: *const Health) bool {
        h.invariants();
        for (h.transfers[0..h.count]) |*t| {
            assert(t.book.len > 0);
            switch (t.state) {
                .downloading => return true,
                .asked => if (@abs(h.now_s - t.heard_s) < quiet_s_max) return true,
                .waiting, .failed => {},
            }
        }
        return false;
    }

    fn invariants(h: *const Health) void {
        assert(h.count <= transfers_max);
        if (h.stuck != null) assert(h.failing_since_s != null);
        if (h.lately.stuck) assert(h.stuck != null);
    }

    /// The device's transfer service heard in `run`: in another than before, it has been
    /// started again, so the numbers it gave are no longer its transfers', and what it
    /// failed at before says nothing of it now.
    fn heard_run(h: *Health, run: u32) void {
        assert(h.count <= transfers_max);
        if (h.run == run) return;
        h.run = run;
        h.failing_since_s = null;
        h.stuck = null;
        h.lately.stuck = false;
        var i = h.count;
        while (i > 0) { // From the last, as in `caught_up`
            i -= 1;
            if (h.transfers[i].id != null) h.forget(i);
        }
        for (h.transfers[0..h.count]) |*t| assert(t.id == null);
    }

    /// A try at the transfer `id` ended: its book's state, if it's a book's.
    fn transfer_ended(h: *Health, id: TransferId, end: End, at_s: i64) void {
        assert(h.run.? == id.run); // Heard first
        const t = h.numbered(id) orelse return;
        assert(t.book.len > 0);
        t.heard_s = at_s;
        t.fresh = true;
        switch (end) {
            .completed => { // Its book is the catalog's to list now
                h.landed +%= 1;
                h.forget_number(id);
            },
            .put_off => |p| t.state = .{ .waiting = .{ .why = p.why, .retry = p.retry } },
            .failed => |reason| t.state = .{ .failed = reason },
        }
    }

    /// What a try's end says of the network: whatever was answered was carried.
    fn network_told(h: *Health, end: End, on_network: bool, at_s: i64) void {
        if (on_network) assert(h.on_network_s.? == at_s); // Noted first
        switch (end) {
            .completed => h.network_carries(at_s),
            .put_off => |p| switch (p.why) {
                .network => |reason| {
                    const after_s = if (p.retry) |retry| retry.after_s else 0;
                    h.network_failed(reason, on_network, after_s, at_s);
                },
                .server => h.network_carries(at_s),
                .behind_others, .other => {},
            },
            .failed => |reason| switch (reason) {
                .timed_out, .no_address, .no_connection => {
                    h.network_failed(reason, on_network, 0, at_s);
                },
                .refused => h.network_carries(at_s),
                .given_up, .other => {},
            },
        }
    }

    fn network_carries(h: *Health, at_s: i64) void {
        h.carried_s = at_s;
        h.failing_since_s = null;
        h.stuck = null;
        h.lately.stuck = false;
        h.invariants();
    }

    /// The network failed a try, made on one or not, the next `after_s` later (0 for not
    /// said). One moment without Wi-Fi fails every transfer under way, a book's two among
    /// them, so that alone is never stuck. A failure on no network is the network's
    /// absence, not a fault. Two things tell a failure that goes on:
    ///
    /// - Another fails after the first to fail could be tried again, none carried between.
    /// - The try's own next one is further off than the shortest wait seen: the device
    ///   leaves a transfer longer only as it keeps failing. One line is enough, so this
    ///   needs none that a log moved aside has lost. (How many tries it has had says
    ///   nothing: each turn given up to others counts, over 500 seen.) A transfer kept
    ///   back long before by something else, failed by a moment without Wi-Fi, would say
    ///   the same: not while the network has just carried another.
    fn network_failed(
        h: *Health,
        reason: Reason,
        on_network: bool,
        after_s: u32,
        at_s: i64,
    ) void {
        if (!on_network) {
            h.on_network_s = null;
            return;
        }
        assert(h.on_network_s != null);
        const since_s = h.failing_since_s orelse at_s;
        h.failing_since_s = @min(since_s, at_s); // The device's clock may be set back
        const carried_lately = if (h.carried_s) |s| @abs(at_s - s) < retry_s_min else false;
        const kept_failing = after_s > retry_s_min and !carried_lately;
        if (kept_failing or at_s - since_s >= retry_s_min) h.stuck = reason;
        if (h.stuck != null and h.lately.heard) h.lately.stuck = true;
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
            h.transfers[i].fresh = true;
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
    try testing.expectEqual(@as(u32, 1), h.landed); // Neither put off nor failed
    // Said twice, it's the same
    hear_all(&h, 3, &.{ended(2, .{ .failed = .refused })});
    try testing.expectEqual(Reason.refused, state_of(&h, "GUID1").?.failed);
    // Asked for again, and here
    hear_all(&h, 4, &.{ requested(9, "GUID1"), ended(9, .completed) });
    try testing.expectEqual(@as(u32, 0), h.count);
}

test "a book's download is told by the more telling of its two transfers, while it's known" {
    var h: Health = .{};
    try testing.expectEqual(@as(?Heard, null), h.heard_of("KEY1", "GUID1", 0));
    hear_all(&h, 0, &.{ requested(1, "KEY1"), requested(2, "GUID1"), requested(3, "KEY2") });
    try testing.expectEqual(State.asked, h.heard_of("KEY1", "GUID1", 0).?.state);
    // Failed by the network, the other still only asked for
    hear_all(&h, 1, &.{put_off(1, timed_out, minute)});
    const waiting = h.heard_of("KEY1", "GUID1", 1).?;
    try testing.expectEqual(Reason.timed_out, waiting.state.waiting.why.network);
    try testing.expectEqual(@as(?i64, 1 + minute), waiting.next_s);
    // Its next try begun, which says nothing yet; and long past, with nothing heard
    const due = h.heard_of("KEY1", "GUID1", 1 + minute).?;
    try testing.expect(due.state == .waiting);
    try testing.expectEqual(@as(?i64, null), due.next_s);
    const quiet = h.heard_of("KEY1", "GUID1", 1 + minute + quiet_s_max).?;
    try testing.expectEqual(State.asked, quiet.state);
    // Coming down, its other transfer giving its turn to others or not
    const progress: Event = .{ .progress = .{ .book = .of("KEY1"), .percent = 1 } };
    hear_all(&h, 2, &.{ ended(1, .completed), progress });
    hear_all(&h, 3, &.{put_off(2, .behind_others, 0)});
    try testing.expect(h.heard_of("KEY1", "GUID1", 3).?.state == .downloading);
    // One's turn is known no longer than a download's progress
    try testing.expectEqual(State.asked, h.heard_of("", "GUID1", 3 + quiet_s_max).?.state);
    // Failed for good, till it's asked for again
    hear_all(&h, 4, &.{ .{ .arrived = .of("KEY1") }, ended(2, .{ .failed = .refused }) });
    const night = 8 * std.time.s_per_hour;
    const failed = h.heard_of("KEY1", "GUID1", night).?;
    try testing.expectEqual(Reason.refused, failed.state.failed);
    hear_all(&h, 5, &.{requested(9, "KEY1")});
    try testing.expectEqual(State.asked, h.heard_of("KEY1", "GUID1", 5).?.state);
    // Another book's says nothing of it, nor a book with no key or GUID
    try testing.expectEqual(State.asked, h.heard_of("KEY2", "", 5).?.state);
    try testing.expectEqual(@as(?Heard, null), h.heard_of("", "", 5));
}

test "one moment without a connection is never stuck downloads, however many it fails" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ put_off(1, timed_out, 10), put_off(2, timed_out, 10) });
    hear_all(&h, retry_s_min - 1, &.{put_off(3, timed_out, 10)});
    try testing.expectEqual(Problem.none, h.problem);
    // Still failing once the first could be tried again
    hear_all(&h, retry_s_min, &.{put_off(1, timed_out, 10)});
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
    try testing.expect(!h.sync.failed.asked_here); // The device's own
    h.missed_some();
    h.caught_up(1);
    try testing.expectEqual(Problem.sync_failing, h.problem);
    hear_all(&h, 2, &.{.sync_worked});
    try testing.expectEqual(Problem.none, h.problem);
    // Stuck downloads said first
    hear_all(&h, 10, &.{ put_off(1, timed_out, 2 * minute), .{ .sync_failed = .timed_out } });
    hear_all(&h, 10 + retry_s_min, &.{put_off(1, timed_out, 2 * minute)});
    try testing.expectEqual(Problem.downloads_stuck, h.problem);
}

test "a sync that failed before the one asked is said only if that one says nothing" {
    const before = [_]Event{ ended(1, .completed), .{ .sync_failed = .timed_out } };
    const cases = [_]struct { ?Event, Problem }{
        .{ null, .sync_failing },
        .{ .sync_worked, .none },
        .{ .{ .sync_failed = .other }, .sync_failing },
    };
    for (cases) |case| {
        var h: Health = .{};
        h.sync_asked();
        hear_all(&h, 0, &before); // Read once the sync was asked, said before
        try testing.expectEqual(Problem.none, h.problem);
        if (case[0]) |event| hear_all(&h, 1, &.{event});
        // Its own failure is said as it's heard, not at the end
        const own = case[0] != null and case[0].? == .sync_failed;
        try testing.expectEqual(own, h.problem == .sync_failing);
        h.watch_over();
        try testing.expectEqual(case[1], h.problem);
        if (h.sync == .failed) try testing.expectEqual(own, h.sync.failed.asked_here);
        // Said, it stays so while the next is under way
        h.sync_asked();
        hear_all(&h, 2, &.{});
        try testing.expectEqual(case[1], h.problem);
    }
}

test "a wait grown long tells downloads that keep failing, by one line, whatever is lost" {
    // As the device left them on 2026-12-26: 5 minutes at a fifth try, 2 at a third
    var h: Health = .{};
    hear_all(&h, 0, &.{put_off(1606, timed_out, 2 * minute)});
    try testing.expectEqual(Problem.none, h.problem);
    h.missed_some();
    hear_all(&h, 40 * minute, &.{put_off(1604, timed_out, 5 * minute)});
    try testing.expectEqual(Problem.downloads_stuck, h.problem);
    // Not while the network carries others: a moment without it, then
    hear_all(&h, 41 * minute, &.{ ended(2, .completed), put_off(1604, timed_out, 30 * minute) });
    try testing.expectEqual(Problem.none, h.problem);
}

test "a transfer keeps its book through lines missed and a night asleep, not how it does" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ requested(1, "A"), requested(2, "B"), requested(3, "C") });
    hear_all(&h, 0, &.{ put_off(1, timed_out, 30 * minute), ended(2, .{ .failed = .refused }) });
    // Still waiting for its next try, though some was missed
    h.missed_some();
    hear_all(&h, 4 * minute, &.{});
    try testing.expectEqual(@as(u32, 30 * minute), state_of(&h, "A").?.waiting.retry.?.after_s);
    // A night on: that try is long past
    const night = 8 * std.time.s_per_hour;
    hear_all(&h, night, &.{});
    try testing.expectEqual(State.asked, state_of(&h, "A").?);
    try testing.expectEqual(Reason.refused, state_of(&h, "B").?.failed);
    try testing.expectEqual(State.asked, state_of(&h, "C").?);
    // And what's then heard is still theirs
    hear_all(&h, night + 1, &.{ put_off(1, timed_out, 300), ended(3, .completed) });
    try testing.expectEqual(@as(u32, 1), h.waiting_on_network().count);
    try testing.expectEqual(@as(?State, null), state_of(&h, "C"));
}

test "a first failure isn't one any more once some is missed" {
    var h: Health = .{};
    hear_all(&h, 0, &.{put_off(1, timed_out, 2 * minute)});
    h.missed_some(); // One may have come down between
    hear_all(&h, 2 * minute, &.{put_off(1, timed_out, 2 * minute)});
    try testing.expectEqual(Problem.none, h.problem);
}

test "the next try is the soonest still to come, by when each was put off" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ requested(1, "A"), requested(2, "B"), requested(3, "C") });
    hear_all(&h, 0, &.{ put_off(1, timed_out, 30 * minute), put_off(3, timed_out, 5 * minute) });
    hear_all(&h, 25 * minute, &.{put_off(2, timed_out, 10 * minute)});
    // A in 5 minutes, B in 10; C's has passed
    const waiting = h.waiting_on_network();
    try testing.expectEqual(@as(u32, 2), waiting.count);
    try testing.expectEqual(@as(u32, 30 * minute), waiting.next.?.at_s);
    hear_all(&h, 35 * minute, &.{});
    try testing.expectEqual(@as(?Retry, null), h.waiting_on_network().next);
}

test "how a quiet transfer does is out of date, by the device's clock, set back or not" {
    var h: Health = .{};
    const progress: Event = .{ .progress = .{ .book = .of("A"), .percent = 3 } };
    const unnumbered: Event = .{ .progress = .{ .book = .of("C"), .percent = 3 } };
    const events = [_]Event{ requested(1, "A"), progress, unnumbered, requested(2, "B") };
    hear_all(&h, 0, &(events ++ .{put_off(2, timed_out, 120)}));
    hear_all(&h, quiet_s_max - 1, &.{});
    try testing.expectEqual(@as(u8, 3), state_of(&h, "A").?.downloading);
    hear_all(&h, quiet_s_max, &.{});
    try testing.expectEqual(State.asked, state_of(&h, "A").?);
    try testing.expectEqual(@as(?State, null), state_of(&h, "C")); // No number to match by
    try testing.expect(state_of(&h, "B").? == .waiting); // Till after its next try
    hear_all(&h, quiet_s_max + 120, &.{});
    try testing.expectEqual(State.asked, state_of(&h, "B").?);
    hear_all(&h, 0, &.{progress});
    hear_all(&h, -std.time.s_per_day, &.{});
    try testing.expectEqual(State.asked, state_of(&h, "A").?);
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

test "what the device's service failed at before it was started again isn't held against it" {
    const alone: End = .{ .put_off = .{ .why = timed_out, .retry = null } };
    const again: Event = .{ .ended = .{
        .id = .{ .run = 2, .number = 1 },
        .end = alone,
        .on_network = true,
    } };
    // Stuck before: the new run's first failure is one alone
    var h: Health = .{};
    hear_all(&h, 0, &.{put_off(1, timed_out, 5 * minute)});
    try testing.expectEqual(Problem.downloads_stuck, h.problem);
    hear_all(&h, retry_s_min, &.{again});
    try testing.expectEqual(Problem.none, h.problem);
    // And stuck by its own second
    hear_all(&h, 2 * retry_s_min, &.{again});
    try testing.expectEqual(Problem.downloads_stuck, h.problem);
    // A first failure before isn't the new run's first
    var first: Health = .{};
    hear_all(&first, 0, &.{put_off(1, timed_out, minute)});
    hear_all(&first, retry_s_min, &.{again});
    try testing.expectEqual(Problem.none, first.problem);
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
