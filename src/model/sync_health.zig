//! How the device's own downloads and syncs are doing, as last heard from its software: a
//! line missed leaves less known, never something wrong for good. Every time is in seconds
//! since the device booted, sleep included (sys/os.zig `boot_s`), which nobody can set.
//! Nothing of it is saved. How it's used: docs/ARCHITECTURE.md, "Device families".
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("catalog.zig");
const wifi_pause = @import("wifi_pause.zig");

/// Why a transfer, or a sync, came to nothing.
pub const Reason = enum {
    /// The other end never answered.
    timed_out,
    /// Its name couldn't be looked up.
    no_address,
    /// Nothing took the connection.
    no_connection,
    /// The other end answered, and refused it.
    refused,
    /// Taken back by whoever asked for it, as one that waited too long for its turn.
    given_up,
    /// Never asked of the store: no Wi-Fi (book_downloads.zig), not the device's word.
    unconnected,
    other,
};

/// A transfer as the device names it: its number, in one run of the device's transfer
/// service, which may give the same number again once it's started again.
pub const TransferId = struct { run: u32, number: u32 };

/// When a transfer put off is tried again: how long after it was put off.
pub const Retry = struct { after_s: u32 };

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
    /// Asked for: how it's doing isn't known, nothing heard of it, or not lately.
    asked,
    /// This percent of it here.
    downloading: u8,
    /// All of it: the device's catalog is still to list it so.
    here,
    waiting: struct { why: Why, retry: ?Retry },
    failed: Reason,
};

/// A transfer of a book the device has told of.
const Transfer = struct {
    /// Null for one known by its progress alone, its asking missed.
    id: ?TransferId,
    /// The book, by its key or its GUID, never empty: a store asks for a book in two
    /// transfers, one named by each.
    book: catalog.Id,
    state: State,
    heard_s: u64,

    /// Whether it's of the book of `key` and `guid`, by either: a book with no key, or no
    /// GUID, matches none by it.
    fn is_of(t: *const Transfer, key: []const u8, guid: []const u8) bool {
        assert(t.book.len > 0);
        const book = t.book.slice();
        return std.mem.eql(u8, book, key) or std.mem.eql(u8, book, guid);
    }

    /// Whether it waits on a network that failed it.
    fn waits_on_network(t: *const Transfer) bool {
        return t.state == .waiting and t.state.waiting.why == .network;
    }

    /// When it's tried again, if it waits and the device said when.
    fn due_s(t: *const Transfer) ?u64 {
        assert(t.book.len > 0);
        if (t.state != .waiting) return null;
        const retry = t.state.waiting.retry orelse return null;
        return t.heard_s + retry.after_s;
    }

    /// How long after it was last heard of what was heard is out of date. Null for one whose
    /// state doesn't pass: not known already, or failed or all down, till it's asked again.
    fn known_s(t: *const Transfer) ?u32 {
        assert(t.book.len > 0);
        const waits_s_max: u32 = switch (t.state) {
            .downloading => 0,
            .waiting => |w| if (w.retry) |retry| retry.after_s else switch (w.why) {
                .behind_others => said_each_turn_s,
                .network, .server, .other => retry_s_max,
            },
            .asked, .failed, .here => return null,
        };
        return quiet_s_max + waits_s_max;
    }

    /// The device says each time a transfer gives its turn to others, so there's no wait to
    /// allow for between.
    const said_each_turn_s = 0;

    /// Whether how it's doing, as last heard, is still known at `now_s`.
    fn known_at(t: *const Transfer, now_s: u64) bool {
        assert(t.book.len > 0);
        const known = t.known_s() orelse return true;
        return now_s -| t.heard_s < known;
    }
};

/// What was last heard of a book's download, of its two transfers.
pub const Heard = struct {
    state: State,
    /// When it was said.
    at_s: u64,
    /// When it's tried again: still to come, if the device said.
    next_s: ?u64,

    /// Whether this says more of the book's download than `other`, of its other transfer: here
    /// the most, asked for the least, but after a failure; else what was heard last.
    fn outweighs(new: *const Heard, other: *const Heard) bool {
        if (other.state == .here) return new.at_s > other.at_s;
        if (new.state == .here) return new.at_s >= other.at_s;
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

/// The books' transfers waiting on a network that failed them, and when the soonest is next
/// tried, still to come, if the device said.
pub const Waiting = struct { count: u32, next_s: ?u64 };

/// What one look at what the device said came to: all of it read; more to read; or nothing
/// there to read, as its account is moved aside for a fresh one.
pub const Look = enum { caught_up, behind, unread };

/// How the last sync heard of went.
pub const Sync = union(enum) {
    unknown,
    worked: struct { at_s: u64 },
    /// `asked_here` when it failed in the time given the sync noface asked for, before another
    /// ended. The device doesn't say which ask a sync answers, so one asked before may be it.
    failed: struct { reason: Reason, asked_here: bool, at_s: u64 },
};

/// Whether a sync asked for at `asked_s` still has some of its time at `now_s`: as long as a
/// download is given.
pub fn sync_in_time(asked_s: u64, now_s: u64) bool {
    return now_s -| asked_s < quiet_s_max;
}

/// Where the sync noface asked for has got to, and when it was asked, while its end is
/// waited for.
const Ask = union(enum) {
    /// None asked, or a sync was heard to end since.
    none,
    /// Asked, and what's read next was said before it.
    asked: u64,
    /// All said before it is read: a sync ending in its time is taken for it.
    under_way: u64,
    /// Its time is over, no end of it heard.
    unheard: u64,

    /// Whether its end is still waited for.
    fn open(ask: Ask) bool {
        return switch (ask) {
            .asked, .under_way => true,
            .none, .unheard => false,
        };
    }
};

/// Whether there's something to tell the reader: stuck downloads before a failing sync, which
/// they fail too, as a sync gets its list of books by a transfer.
pub const Problem = enum { none, sync_failing, downloads_stuck };

/// The most books' transfers known at once, the one heard of longest ago making room: near the
/// 130 seen in a device's queue, covers and lists among them, after 12 days of none through.
pub const transfers_max = 128;
/// How long a transfer is taken to be as last heard, and a network one was seen on taken to be
/// there: as long as a download is given.
pub const quiet_s_max: u32 = wifi_pause.download_watch_us / std.time.us_per_s;
/// How soon, at least, and how late, at most, the device was seen to try again a transfer the
/// network kept failing: after 2 minutes, then 5, then 30.
const retry_s_min = 2 * std.time.s_per_min;
pub const retry_s_max = 30 * std.time.s_per_min;

comptime {
    assert(retry_s_min < retry_s_max);
    const wifi_back_before_a_retry = wifi_pause.connect_us_max / std.time.us_per_s < retry_s_min;
    assert(wifi_back_before_a_retry);
}

pub const Health = struct {
    /// Whether something was wrong when all the device had said was last read (`caught_up`).
    problem: Problem = .none,
    sync: Sync = .unknown,
    ask: Ask = .none,
    /// The network failing transfers, and how, until it carries one; null for not.
    stuck: ?Reason = null,
    /// When the network first failed a transfer since it last carried one; null for not.
    failing_since_s: ?u64 = null,
    /// When it last carried one, if that's been heard.
    carried_s: ?u64 = null,
    /// When a transfer was last tried on a network.
    on_network_s: ?u64 = null,
    /// What was said since the downloads were last watched (`watched`), all before that read:
    /// whether that's what is heard now, and which failures were.
    lately: struct { heard: bool = false, sync_failed: bool = false, stuck: bool = false } = .{},
    /// When all the device had said was last read.
    now_s: u64 = 0,
    /// Something was heard that no look has caught up from yet.
    unsettled: bool = false,
    /// How many times a book's transfer was heard to end with all of it here, going round past
    /// the most: as it moves on, the device's catalog may list a book anew.
    landed: u32 = 0,
    transfers: [transfers_max]Transfer = undefined,
    count: u32 = 0,
    /// The run of the device's transfer service last heard, whose transfers alone are kept by
    /// number.
    run: ?u32 = null,

    /// Something the device said, at `at_s`, in the order it said it.
    pub fn hear(h: *Health, event: Event, at_s: u64) void {
        h.invariants();
        h.unsettled = true;
        switch (event) {
            .requested => |r| h.transfer_requested(r.id, r.book, at_s),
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
                h.keep(.{ .id = null, .book = book, .state = .here, .heard_s = at_s });
            },
            .sync_worked => {
                h.sync = .{ .worked = .{ .at_s = at_s } };
                if (h.ask != .asked) h.ask = .none;
            },
            .sync_failed => |reason| if (h.network_lately(at_s)) h.sync_ended_failed(reason, at_s),
        }
        h.invariants();
    }

    /// Whether a transfer was tried on a network in the time a sync takes before `at_s`: with
    /// none there's no list for a sync to get, and its failure is no fault.
    fn network_lately(h: *const Health, at_s: u64) bool {
        h.invariants();
        const tried_s = h.on_network_s orelse return false;
        return at_s -| tried_s <= quiet_s_max;
    }

    /// A sync failed, for `reason`: noface's own if it's in its time. One of the device's own
    /// failing after noface's leaves that one's failure as it was.
    fn sync_ended_failed(h: *Health, reason: Reason, at_s: u64) void {
        h.invariants();
        const asked_here = switch (h.ask) {
            .under_way => |asked_s| sync_in_time(asked_s, at_s),
            .none, .asked, .unheard => false,
        };
        h.sync = .{ .failed = .{ .reason = reason, .asked_here = asked_here, .at_s = at_s } };
        if (asked_here) h.lately.sync_failed = !h.carried_before(at_s);
        if (h.ask != .asked) h.ask = .none;
        assert(!h.ask.open() or h.ask == .asked);
    }

    /// Transfer `id` was asked for, of `book`, none for an empty id: afresh, whatever was
    /// heard of that number or that book before.
    fn transfer_requested(h: *Health, id: TransferId, book: catalog.Id, at_s: u64) void {
        h.heard_run(id.run);
        h.forget_number(id);
        h.forget_book(&book);
        if (book.len > 0) {
            h.keep(.{ .id = id, .book = book, .state = .asked, .heard_s = at_s });
        }
        assert(h.run.? == id.run);
    }

    /// Downloads are watched from now, for a sync or a download just asked for: what failed
    /// before says nothing of how these go.
    pub fn watched(h: *Health) void {
        h.invariants();
        h.lately = .{};
    }

    /// Noface asked the device to sync at `now_s`: how it ends is what `problem` waits for.
    pub fn sync_asked(h: *Health, now_s: u64) void {
        h.invariants();
        h.ask = .{ .asked = now_s };
    }

    /// Whether the end of the sync noface asked for is still waited for.
    pub fn sync_open(h: *const Health) bool {
        h.invariants();
        return h.ask.open();
    }

    /// All said till `now_s` is read, or there's nothing there to read: a sync asked for whose
    /// time is over, with no end heard, is waited for no more.
    pub fn sync_waited(h: *Health, now_s: u64) void {
        h.invariants();
        assert(!h.unsettled);
        switch (h.ask) {
            .none, .unheard => return,
            .asked, .under_way => |asked_s| {
                if (sync_in_time(asked_s, now_s)) return;
                h.ask = .{ .unheard = asked_s };
            },
        }
        h.settle();
        if (h.sync != .failed) assert(h.problem != .sync_failing);
    }

    /// Some of what the device said is lost: the network may have carried a transfer since it
    /// failed another, so a first failure is one no more.
    pub fn missed_some(h: *Health) void {
        h.invariants();
        if (h.stuck == null) h.failing_since_s = null;
        h.invariants();
    }

    /// All the device has said is read, at `now_s`: how a quiet transfer is doing is no longer
    /// known, though which book it's of is, and whether something is wrong is settled.
    pub fn caught_up(h: *Health, now_s: u64) void {
        h.invariants();
        h.now_s = now_s;
        var i = h.count;
        while (i > 0) {
            i -= 1;
            const t = &h.transfers[i];
            if (!t.known_at(now_s)) h.unknown_at(i);
        }
        h.unsettled = false;
        switch (h.ask) {
            .asked => |asked_s| h.ask = .{ .under_way = asked_s },
            .none, .under_way, .unheard => {},
        }
        h.lately.heard = true;
        h.settle();
        const next_read_is_after_the_ask = h.ask != .asked;
        assert(next_read_is_after_the_ask);
    }

    /// How the transfer at `i` does is no longer known. One with no number is forgotten, as
    /// nothing heard later could be matched to it. The last takes its place (`forget`).
    fn unknown_at(h: *Health, i: u32) void {
        assert(i < h.count);
        const t = &h.transfers[i];
        if (t.id == null) h.forget(i) else t.state = .asked;
        assert(h.count <= transfers_max);
    }

    /// Whether something is wrong, by all that's been heard. A sync that failed before the one
    /// under way isn't news: it's said only if it had been.
    fn settle(h: *Health) void {
        const failed = h.sync == .failed;
        const was_said = h.problem == .sync_failing;
        h.problem = .none;
        if (failed and (!h.ask.open() or was_said)) h.problem = .sync_failing;
        if (h.stuck != null) h.problem = .downloads_stuck;
        const reason_known = h.sync == .failed;
        if (h.problem == .sync_failing) assert(reason_known);
        h.invariants();
    }

    /// The books' transfers waiting on a network that failed them, and when the soonest of
    /// them is tried again: null with none still to come at `now_s`.
    pub fn waiting_on_network(h: *const Health, now_s: u64) Waiting {
        h.invariants();
        var count: u32 = 0;
        var next_s: ?u64 = null;
        for (h.transfers[0..h.count]) |*t| {
            if (!t.waits_on_network()) continue;
            count += 1;
            const due_s = t.due_s() orelse continue;
            const tried_since = due_s <= now_s;
            if (tried_since) continue;
            next_s = @min(due_s, next_s orelse due_s);
        }
        assert(count <= h.count);
        return .{ .count = count, .next_s = next_s };
    }

    /// What was last heard of the download of the book the catalog knows by `key` and `guid`,
    /// as it's known at `now_s`, between looks too; null for one nothing was heard of.
    pub fn heard_of(h: *const Health, key: []const u8, guid: []const u8, now_s: u64) ?Heard {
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
        const nothing_by_its_key = h.of_book(&.of(key)) == null;
        if (most == null) assert(nothing_by_its_key);
        return most;
    }

    /// Whether the book of `key` and `guid` was heard to be here, and nothing of it since.
    pub fn heard_here(h: *const Health, key: []const u8, guid: []const u8) bool {
        h.invariants();
        const i = h.of_book(&.of(key)) orelse return false;
        const here = &h.transfers[i];
        assert(here.is_of(key, guid));
        if (here.state != .here) return false;
        for (h.transfers[0..h.count]) |*t| {
            if (t.is_of(key, guid) and t.heard_s > here.heard_s) return false;
        }
        return true;
    }

    /// Which of the transfers are of a book that has been named (`name`), till the next thing
    /// is heard.
    pub const Named = std.StaticBitSet(transfers_max);

    /// The transfers of the book of `key` and `guid` marked in `named`.
    pub fn name(h: *const Health, named: *Named, key: []const u8, guid: []const u8) void {
        h.invariants();
        for (h.transfers[0..h.count], 0..) |*t, i| {
            if (t.is_of(key, guid)) named.set(i);
        }
        assert(named.count() <= h.count);
    }

    /// The transfers of books not named: those known to be still to come, those that failed for
    /// good, and when the soonest of those waiting is next tried.
    pub const Unnamed = struct { coming: u32 = 0, failed: u32 = 0, next_s: ?u64 = null };

    /// What's known at `now_s` of the transfers of no book in `named`, marked since anything was
    /// heard: a book just sent, say, which the device's catalog doesn't list yet.
    pub fn unnamed(h: *const Health, named: *const Named, now_s: u64) Unnamed {
        h.invariants();
        assert(named.count() <= h.count);
        var result: Unnamed = .{};
        for (h.transfers[0..h.count], 0..) |*t, i| {
            if (named.isSet(i)) continue;
            switch (if (t.known_at(now_s)) t.state else .asked) {
                .downloading => result.coming += 1,
                .waiting => {
                    result.coming += 1;
                    const due_s = t.due_s() orelse continue;
                    if (due_s > now_s) result.next_s = @min(due_s, result.next_s orelse due_s);
                },
                .failed => result.failed += 1,
                .asked, .here => {},
            }
        }
        assert(result.coming + result.failed <= h.count);
        if (result.next_s != null) assert(result.coming > 0);
        return result;
    }

    /// The store was asked afresh for the book of `key` and `guid`: how its transfers did up to
    /// `before_s` is over. Their numbers are kept, as the device may go on with one it has.
    pub fn asked_afresh(h: *Health, key: []const u8, guid: []const u8, before_s: u64) void {
        h.invariants();
        var i = h.count;
        while (i > 0) {
            i -= 1;
            const t = &h.transfers[i];
            if (!t.is_of(key, guid)) continue;
            if (t.heard_s > before_s) continue;
            h.unknown_at(i);
        }
        h.invariants();
    }

    /// The book of `key` and `guid` is here, or was taken off: its transfers are over.
    pub fn over(h: *Health, key: []const u8, guid: []const u8) void {
        h.invariants();
        var i = h.count;
        while (i > 0) {
            i -= 1;
            if (h.transfers[i].is_of(key, guid)) h.forget(i);
        }
        h.invariants();
    }

    /// What's wrong that the device's services may be at fault for, since the downloads were
    /// last watched: downloads stuck, or noface's sync failed with nothing carried meanwhile.
    pub fn failing(h: *const Health) Problem {
        h.invariants();
        if (h.lately.stuck) return .downloads_stuck;
        if (!h.lately.sync_failed) return .none;
        const none_worked_since = h.sync == .failed;
        return if (none_worked_since) .sync_failing else .none;
    }

    /// Whether the network carried a transfer in the time a sync is given before `at_s`: one
    /// that failed then got its list too late only for waiting behind others.
    fn carried_before(h: *const Health, at_s: u64) bool {
        h.invariants();
        const carried_s = h.carried_s orelse return false;
        return at_s -| carried_s < quiet_s_max;
    }

    /// A print of the books' transfers and how each does, as far as it's shown: the same while
    /// only time passing would change what's said of a book.
    pub fn books_print(h: *const Health) u64 {
        h.invariants();
        var hasher: std.hash.Wyhash = .init(h.count);
        for (h.transfers[0..h.count]) |*t| {
            assert(t.book.len > 0);
            hasher.update(t.book.slice());
            hasher.update(@tagName(t.state));
            switch (t.state) {
                .waiting => |w| {
                    hasher.update(@tagName(w.why));
                    const due_s: u64 = t.due_s() orelse 0;
                    hasher.update(std.mem.asBytes(&due_s));
                },
                .failed => |reason| hasher.update(@tagName(reason)),
                .asked, .downloading, .here => {},
            }
        }
        return hasher.final();
    }

    /// Whether a book is on its way down at `now_s`, as last heard, or was asked for within
    /// `quiet_s_max`.
    pub fn book_coming(h: *const Health, now_s: u64) bool {
        h.invariants();
        for (h.transfers[0..h.count]) |*t| {
            assert(t.book.len > 0);
            switch (t.state) {
                .downloading => if (t.known_at(now_s)) return true,
                .asked => if (now_s -| t.heard_s < quiet_s_max) return true,
                .waiting, .failed, .here => {},
            }
        }
        return false;
    }

    fn invariants(h: *const Health) void {
        assert(h.count <= transfers_max);
        if (h.stuck != null) assert(h.failing_since_s != null);
        if (h.lately.stuck) assert(h.stuck != null);
    }

    /// The device's transfer service heard in `run`: in another than before, it was started
    /// again, so its old numbers match nothing, and what it failed at before is over.
    fn heard_run(h: *Health, run: u32) void {
        assert(h.count <= transfers_max);
        if (h.run == run) return;
        h.run = run;
        h.failing_since_s = null;
        h.stuck = null;
        h.lately.stuck = false;
        var i = h.count;
        while (i > 0) {
            i -= 1;
            if (h.transfers[i].id != null) h.forget(i);
        }
        for (h.transfers[0..h.count]) |*t| assert(t.id == null);
    }

    /// A try at the transfer `id`, of the run last heard, ended: its book's state, if it's a
    /// book's. One completed is the catalog's to list.
    fn transfer_ended(h: *Health, id: TransferId, end: End, at_s: u64) void {
        assert(h.run.? == id.run);
        const t = h.numbered(id) orelse return;
        assert(t.book.len > 0);
        t.heard_s = at_s;
        switch (end) {
            .completed => {
                h.landed +%= 1;
                h.forget_number(id);
            },
            .put_off => |p| t.state = .{ .waiting = .{ .why = p.why, .retry = p.retry } },
            .failed => |reason| t.state = .{ .failed = reason },
        }
    }

    /// What a try's end says of the network, whose time is already noted: whatever was
    /// answered was carried.
    fn network_told(h: *Health, end: End, on_network: bool, at_s: u64) void {
        if (on_network) assert(h.on_network_s.? == at_s);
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
            .failed => |reason| {
                const said_by_the_device = reason != .unconnected;
                assert(said_by_the_device);
                switch (reason) {
                    .timed_out, .no_address, .no_connection => {
                        h.network_failed(reason, on_network, 0, at_s);
                    },
                    .refused => h.network_carries(at_s),
                    .given_up, .other, .unconnected => {},
                }
            },
        }
    }

    /// The network carried a transfer, so the services get something through.
    fn network_carries(h: *Health, at_s: u64) void {
        h.carried_s = at_s;
        h.failing_since_s = null;
        h.stuck = null;
        h.lately.stuck = false;
        h.lately.sync_failed = false;
        h.invariants();
    }

    /// The network failed a try, the next `after_s` later (0 for not said). On no network it's
    /// no fault. Stuck is one that goes on failing, told by the clock or by the wait itself.
    fn network_failed(
        h: *Health,
        reason: Reason,
        on_network: bool,
        after_s: u32,
        at_s: u64,
    ) void {
        if (!on_network) {
            h.on_network_s = null;
            return;
        }
        assert(h.on_network_s != null);
        const since_s = h.failing_since_s orelse at_s;
        h.failing_since_s = @min(since_s, at_s);
        const failed_past_a_retry = at_s -| since_s >= retry_s_min;
        if (failed_past_a_retry or h.wait_grown_long(after_s, at_s)) h.stuck = reason;
        if (h.stuck != null and h.lately.heard) h.lately.stuck = true;
        h.invariants();
    }

    /// Whether a wait of `after_s` tells a transfer the network keeps failing: the device leaves
    /// it longer each time. Just after another was carried, a moment without Wi-Fi may be all.
    fn wait_grown_long(h: *const Health, after_s: u32, at_s: u64) bool {
        const carried_lately = if (h.carried_s) |s| at_s -| s < retry_s_min else false;
        return after_s > retry_s_min and !carried_lately;
    }

    /// The transfer the device numbered `id`, in the run last heard, the only one kept.
    fn numbered(h: *Health, id: TransferId) ?*Transfer {
        assert(h.run.? == id.run);
        for (h.transfers[0..h.count]) |*t| {
            const own = t.id orelse continue;
            assert(own.run == id.run);
            if (own.number == id.number) return t;
        }
        return null;
    }

    fn forget_number(h: *Health, id: TransferId) void {
        const t = h.numbered(id) orelse return;
        const i: u32 = @intCast(t - &h.transfers[0]);
        assert(i < h.count);
        h.forget(i);
        const was_its_only_one = h.numbered(id) == null;
        assert(was_its_only_one);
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
        const was_its_only_one = h.of_book(book) == null;
        assert(was_its_only_one);
    }

    fn progressed(h: *Health, book: catalog.Id, percent: u8, at_s: u64) void {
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

    /// The transfer at `i` taken out, the last put in its place: so whoever forgets some of
    /// them goes from the last down.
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
    const retry: Retry = .{ .after_s = after_s };
    return ended(number, .{ .put_off = .{ .why = why, .retry = retry } });
}

const timed_out: Why = .{ .network = .timed_out };

/// `events` said at `at_s`, and nothing more.
fn hear_all(h: *Health, at_s: u64, events: []const Event) void {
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
    const transfers_of_books = 2;
    try testing.expectEqual(@as(u32, transfers_of_books), h.count);
    hear_all(&h, 1, &.{put_off(2, timed_out, minute)});
    const waiting = state_of(&h, "GUID1").?.waiting;
    try testing.expectEqual(Reason.timed_out, waiting.why.network);
    try testing.expectEqual(@as(u32, minute), waiting.retry.?.after_s);
    hear_all(&h, 2, &.{.{ .progress = .{ .book = .of("KEY1"), .percent = 40 } }});
    try testing.expectEqual(@as(u8, 40), state_of(&h, "KEY1").?.downloading);
    hear_all(&h, 3, &.{ .{ .arrived = .of("KEY1") }, ended(2, .{ .failed = .refused }) });
    try testing.expectEqual(State.here, state_of(&h, "KEY1").?);
    try testing.expectEqual(@as(u32, 1), h.landed);
}

test "a failure said twice is one failure, over once the book is asked for again and here" {
    var h: Health = .{};
    const failed = ended(2, .{ .failed = .refused });
    hear_all(&h, 0, &.{ requested(2, "GUID1"), failed, failed });
    try testing.expectEqual(Reason.refused, state_of(&h, "GUID1").?.failed);
    hear_all(&h, 1, &.{ requested(9, "GUID1"), ended(9, .completed) });
    try testing.expectEqual(@as(?State, null), state_of(&h, "GUID1"));
}

test "that a book is here stays known till it's asked for again" {
    var h: Health = .{};
    hear_all(&h, 0, &.{.{ .arrived = .of("KEY1") }});
    hear_all(&h, quiet_s_max, &.{});
    try testing.expect(h.heard_here("KEY1", "GUID1"));
    h.asked_afresh("KEY1", "GUID1", 1 + quiet_s_max);
    try testing.expectEqual(@as(u32, 0), h.count);
}

/// Two transfers asked for of one book, by its key and its GUID, and one of another's.
fn test_two_books() Health {
    var h: Health = .{};
    hear_all(&h, 0, &.{ requested(1, "KEY1"), requested(2, "GUID1"), requested(3, "KEY2") });
    return h;
}

test "a book's transfer failed by the network tells more than its other, only asked for" {
    var h = test_two_books();
    try testing.expectEqual(State.asked, h.heard_of("KEY1", "GUID1", 0).?.state);
    hear_all(&h, 1, &.{put_off(1, timed_out, minute)});
    const waiting = h.heard_of("KEY1", "GUID1", 1).?;
    try testing.expectEqual(Reason.timed_out, waiting.state.waiting.why.network);
    try testing.expectEqual(@as(?u64, 1 + minute), waiting.next_s);
}

test "a wait past its next try gives no time for it, and long past isn't known" {
    var h = test_two_books();
    hear_all(&h, 1, &.{put_off(1, timed_out, minute)});
    const due = h.heard_of("KEY1", "GUID1", 1 + minute).?;
    try testing.expect(due.state == .waiting);
    try testing.expectEqual(@as(?u64, null), due.next_s);
    const quiet = h.heard_of("KEY1", "GUID1", 1 + minute + quiet_s_max).?;
    try testing.expectEqual(State.asked, quiet.state);
}

test "a book is coming down though its other transfer gives its turn to others" {
    var h = test_two_books();
    const progress: Event = .{ .progress = .{ .book = .of("KEY1"), .percent = 1 } };
    hear_all(&h, 2, &.{ ended(1, .completed), progress });
    hear_all(&h, 3, &.{put_off(2, .behind_others, 0)});
    try testing.expect(h.heard_of("KEY1", "GUID1", 3).?.state == .downloading);
    const turn_long_given = h.heard_of("", "GUID1", 3 + quiet_s_max).?;
    try testing.expectEqual(State.asked, turn_long_given.state);
}

test "a book is here whatever its other transfer did before, not since" {
    var h = test_two_books();
    hear_all(&h, 3, &.{put_off(2, .behind_others, 0)});
    hear_all(&h, 4, &.{.{ .arrived = .of("KEY1") }});
    try testing.expect(h.heard_of("KEY1", "GUID1", 4).?.state == .here);
    try testing.expect(h.heard_here("KEY1", "GUID1"));
    hear_all(&h, 5, &.{ended(2, .{ .failed = .refused })});
    try testing.expect(!h.heard_here("KEY1", "GUID1"));
}

test "a book's failure for good lasts till it's asked for again" {
    var h = test_two_books();
    hear_all(&h, 5, &.{ended(2, .{ .failed = .refused })});
    const night = 8 * std.time.s_per_hour;
    const failed = h.heard_of("KEY1", "GUID1", night).?;
    try testing.expectEqual(Reason.refused, failed.state.failed);
    hear_all(&h, 6, &.{requested(9, "KEY1")});
    try testing.expectEqual(State.asked, h.heard_of("KEY1", "GUID1", 6).?.state);
}

test "what's heard of a book says nothing of another, nor of one with no key or GUID" {
    var h = test_two_books();
    hear_all(&h, 5, &.{ended(2, .{ .failed = .refused })});
    try testing.expectEqual(State.asked, h.heard_of("KEY2", "", 6).?.state);
    try testing.expectEqual(@as(?Heard, null), h.heard_of("", "", 6));
    try testing.expectEqual(@as(?Heard, null), (Health{}).heard_of("KEY1", "GUID1", 0));
}

test "the transfers of books not named are told together: still to come, failed, next tried" {
    var h: Health = .{};
    hear_all(&h, 0, &.{
        requested(1, "KEY1"),
        requested(2, "GUID1"),
        requested(3, "KEY2"),
        requested(4, "KEY3"),
        requested(5, "KEY4"),
    });
    hear_all(&h, 1, &.{
        put_off(1, timed_out, minute),
        put_off(2, .server, 5 * minute),
        put_off(3, .server, 3 * minute),
        ended(4, .{ .failed = .refused }),
    });
    var named: Health.Named = .empty;
    const all = h.unnamed(&named, 1);
    try testing.expectEqual(Health.Unnamed{ .coming = 3, .failed = 1, .next_s = 1 + minute }, all);
    h.name(&named, "KEY1", "GUID1");
    const rest = h.unnamed(&named, 1);
    const want: Health.Unnamed = .{ .coming = 1, .failed = 1, .next_s = 1 + 3 * minute };
    try testing.expectEqual(want, rest);
    const later = h.unnamed(&named, 1 + 3 * minute);
    try testing.expectEqual(Health.Unnamed{ .coming = 1, .failed = 1 }, later);
    h.name(&named, "KEY2", "");
    h.name(&named, "KEY3", "");
    try testing.expectEqual(Health.Unnamed{}, h.unnamed(&named, 1));
}

test "one moment without a connection is never stuck, failing once a retry has passed is" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ put_off(1, timed_out, 10), put_off(2, timed_out, 10) });
    hear_all(&h, retry_s_min - 1, &.{put_off(3, timed_out, 10)});
    try testing.expectEqual(Problem.none, h.problem);
    hear_all(&h, retry_s_min, &.{put_off(1, timed_out, 10)});
    try testing.expectEqual(Problem.downloads_stuck, h.problem);
    const answered_with_an_error = put_off(4, .server, 10);
    hear_all(&h, retry_s_min + 1, &.{answered_with_an_error});
    try testing.expectEqual(Problem.none, h.problem);
}

test "a transfer behind others or given up, or anything on no network, is no failure of it" {
    var h: Health = .{};
    for (0..10) |i| {
        const at_s: u64 = @intCast(i * retry_s_min);
        hear_all(&h, at_s, &.{ put_off(1, .behind_others, 0), ended(2, .{ .failed = .given_up }) });
        const alone: End = .{ .put_off = .{ .why = timed_out, .retry = null } };
        h.hear(.{ .ended = .{ .id = id_of(3), .end = alone, .on_network = false } }, at_s);
        h.hear(.{ .sync_failed = .timed_out }, at_s);
        h.caught_up(at_s);
        try testing.expectEqual(Problem.none, h.problem);
    }
}

test "a sync fails and works as the device says, whatever is missed between" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ ended(1, .completed), .{ .sync_failed = .timed_out } });
    try testing.expectEqual(Problem.sync_failing, h.problem);
    try testing.expect(!h.sync.failed.asked_here);
    h.missed_some();
    h.caught_up(1);
    try testing.expectEqual(Problem.sync_failing, h.problem);
    hear_all(&h, 2, &.{.sync_worked});
    try testing.expectEqual(Problem.none, h.problem);
}

test "stuck downloads are said before a sync that fails" {
    var h: Health = .{};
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
        h.sync_asked(0);
        hear_all(&h, 0, &before);
        try testing.expectEqual(Problem.none, h.problem);
        if (case[0]) |event| hear_all(&h, 1, &.{event});
        const own_failed = case[0] != null and case[0].? == .sync_failed;
        const said_as_heard = h.problem == .sync_failing;
        try testing.expectEqual(own_failed, said_as_heard);
        h.sync_waited(quiet_s_max - 1);
        try testing.expectEqual(own_failed, h.problem == .sync_failing);
        h.sync_waited(quiet_s_max);
        try testing.expectEqual(case[1], h.problem);
        if (h.sync == .failed) try testing.expectEqual(own_failed, h.sync.failed.asked_here);
        h.sync_asked(quiet_s_max);
        hear_all(&h, quiet_s_max, &.{});
        const while_the_next_is_under_way = h.problem;
        try testing.expectEqual(case[1], while_the_next_is_under_way);
    }
}

test "a sync failing once the time of the one asked is over isn't taken for it" {
    const events = [_]Event{ ended(1, .completed), .{ .sync_failed = .timed_out } };
    for ([_]u64{ quiet_s_max - 1, quiet_s_max }) |failed_s| {
        var h: Health = .{};
        h.watched();
        h.sync_asked(0);
        hear_all(&h, 0, &.{});
        for (events) |event| h.hear(event, failed_s);
        const late_look_s = 2 * quiet_s_max;
        h.caught_up(late_look_s);
        try testing.expectEqual(failed_s < quiet_s_max, h.sync.failed.asked_here);
    }
}

test "a wait grown long tells downloads that keep failing, by one line, whatever is lost" {
    const third_try_s = 2 * minute;
    const fifth_try_s = 5 * minute;
    var h: Health = .{};
    hear_all(&h, 0, &.{put_off(1606, timed_out, third_try_s)});
    try testing.expectEqual(Problem.none, h.problem);
    h.missed_some();
    hear_all(&h, 40 * minute, &.{put_off(1604, timed_out, fifth_try_s)});
    try testing.expectEqual(Problem.downloads_stuck, h.problem);
}

test "a wait grown long just after the network carried another is a moment without it" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ ended(2, .completed), put_off(1604, timed_out, 30 * minute) });
    try testing.expectEqual(Problem.none, h.problem);
}

test "a transfer keeps its book through lines missed and a night asleep, not how it does" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ requested(1, "A"), requested(2, "B"), requested(3, "C") });
    hear_all(&h, 0, &.{ put_off(1, timed_out, 30 * minute), ended(2, .{ .failed = .refused }) });
    h.missed_some();
    hear_all(&h, 4 * minute, &.{});
    try testing.expectEqual(@as(u32, 30 * minute), state_of(&h, "A").?.waiting.retry.?.after_s);
    const night = 8 * std.time.s_per_hour;
    hear_all(&h, night, &.{});
    try testing.expectEqual(State.asked, state_of(&h, "A").?);
    try testing.expectEqual(Reason.refused, state_of(&h, "B").?.failed);
    try testing.expectEqual(State.asked, state_of(&h, "C").?);
    hear_all(&h, night + 1, &.{ put_off(1, timed_out, 300), ended(3, .completed) });
    try testing.expectEqual(@as(u32, 1), h.waiting_on_network(night).count);
    try testing.expectEqual(@as(?State, null), state_of(&h, "C"));
}

test "a first failure isn't one any more once some is missed" {
    var h: Health = .{};
    hear_all(&h, 0, &.{put_off(1, timed_out, 2 * minute)});
    h.missed_some();
    hear_all(&h, 2 * minute, &.{put_off(1, timed_out, 2 * minute)});
    try testing.expectEqual(Problem.none, h.problem);
}

test "the next try is the soonest still to come, by when each was put off" {
    var h: Health = .{};
    hear_all(&h, 0, &.{ requested(1, "A"), requested(2, "B"), requested(3, "C") });
    hear_all(&h, 0, &.{ put_off(1, timed_out, 30 * minute), put_off(3, timed_out, 5 * minute) });
    hear_all(&h, 25 * minute, &.{put_off(2, timed_out, 10 * minute)});
    const waiting = h.waiting_on_network(25 * minute);
    const a_and_b = 2;
    const a_next_s: ?u64 = 30 * minute;
    try testing.expectEqual(@as(u32, a_and_b), waiting.count);
    try testing.expectEqual(a_next_s, waiting.next_s);
    try testing.expectEqual(@as(?u64, null), h.waiting_on_network(35 * minute).next_s);
}

test "how a quiet transfer does is out of date" {
    var h: Health = .{};
    const progress: Event = .{ .progress = .{ .book = .of("A"), .percent = 3 } };
    const unnumbered: Event = .{ .progress = .{ .book = .of("C"), .percent = 3 } };
    const events = [_]Event{ requested(1, "A"), progress, unnumbered, requested(2, "B") };
    hear_all(&h, 0, &(events ++ .{put_off(2, timed_out, 120)}));
    hear_all(&h, quiet_s_max - 1, &.{});
    try testing.expectEqual(@as(u8, 3), state_of(&h, "A").?.downloading);
    try testing.expect(h.book_coming(quiet_s_max - 1));
    try testing.expect(!h.book_coming(quiet_s_max));
    hear_all(&h, quiet_s_max, &.{});
    try testing.expectEqual(State.asked, state_of(&h, "A").?);
    const with_no_number = state_of(&h, "C");
    try testing.expectEqual(@as(?State, null), with_no_number);
    const before_its_next_try = state_of(&h, "B").?;
    try testing.expect(before_its_next_try == .waiting);
    hear_all(&h, quiet_s_max + 120, &.{});
    try testing.expectEqual(State.asked, state_of(&h, "B").?);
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
    const known_by_its_book = state_of(&h, "C");
    try testing.expect(known_by_its_book != null);
}

/// A failure in the device's service started again, its second run.
const test_failed_in_new_run: Event = .{ .ended = .{
    .id = .{ .run = 2, .number = 1 },
    .end = .{ .put_off = .{ .why = timed_out, .retry = null } },
    .on_network = true,
} };

test "downloads stuck before the service was started again aren't, till it fails twice itself" {
    var h: Health = .{};
    hear_all(&h, 0, &.{put_off(1, timed_out, 5 * minute)});
    try testing.expectEqual(Problem.downloads_stuck, h.problem);
    hear_all(&h, retry_s_min, &.{test_failed_in_new_run});
    try testing.expectEqual(Problem.none, h.problem);
    hear_all(&h, 2 * retry_s_min, &.{test_failed_in_new_run});
    try testing.expectEqual(Problem.downloads_stuck, h.problem);
}

test "a first failure before the service was started again isn't the new run's first" {
    var h: Health = .{};
    hear_all(&h, 0, &.{put_off(1, timed_out, minute)});
    hear_all(&h, retry_s_min, &.{test_failed_in_new_run});
    try testing.expectEqual(Problem.none, h.problem);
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
