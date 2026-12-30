//! How the device's own downloads and syncs are doing, as its software says: the last
//! sync's result, each book's download it has told of, and the one rule for whether
//! there's something to say of them (`Health.problem`). The family's reader
//! (platform/contracts.zig `SyncHealth`) turns what the device says into `Event`s, in the
//! order it said them and with the time it said them; the screen loop looks for a while
//! after a sync or a download is asked for (screens/online.zig `look_at_downloads`).
//! Plain data, nothing of it saved.
//!
//! Every time here is in seconds since the device booted, sleep included (sys/os.zig
//! `boot_s`), which nobody can set: the family's reader turns the time the device wrote
//! by what it says into it once, as it's read. It's a time of day only where it's shown
//! (base/clock.zig `Now`). What the device says is outside data, and some of it may be
//! missed: everything here is what was last heard, and how a transfer is doing is no
//! longer said once it's quiet, so a line missed leaves less known, never something wrong
//! for good.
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
    unconnected, // Never asked of the store: no Wi-Fi (book_downloads.zig), not the device's word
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
    asked, // Asked for: how it's doing isn't known, nothing heard of it, or not lately
    downloading: u8, // This percent of it here
    here, // All of it: the device's catalog is still to list it so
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
    heard_s: u64,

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
    fn due_s(t: *const Transfer) ?u64 {
        assert(t.book.len > 0);
        if (t.state != .waiting) return null;
        const retry = t.state.waiting.retry orelse return null;
        return t.heard_s + retry.after_s;
    }

    /// How long after it was last heard of what was heard is out of date: as long as a
    /// download is given, from its next try for one waiting. Null for one whose state
    /// doesn't pass: how it's doing not known already, or failed or all down, till it's
    /// asked again.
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
            .asked, .failed, .here => null,
        };
        if (result) |known| assert(known >= quiet_s_max);
        return result;
    }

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
    at_s: u64, // When it was said
    next_s: ?u64, // When it's tried again: still to come, if the device said

    /// Whether this says more of the book's download than `other`, the other of its two
    /// transfers. A book heard to be here is, unless something was heard of it since; one
    /// only asked for says nothing, but that the book is asked for again after one that
    /// failed; one giving its turn to others doesn't stop a book already coming down; else
    /// the one heard of last does.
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
/// there to read, as its account is moved aside for a fresh one, which settles nothing
/// heard before.
pub const Look = enum { caught_up, behind, unread };

/// How the last sync heard of went.
pub const Sync = union(enum) {
    unknown,
    worked: struct { at_s: u64 },
    /// `asked_here` when it failed after noface asked for one (`Health.sync_asked`), in the
    /// time that one was given, and before another ended: else one before that, which a lock
    /// may have cut short, or the device's own, later. The device doesn't say which ask a
    /// sync answers, so one asked before it, and still failing after, is taken for noface's.
    failed: struct { reason: Reason, asked_here: bool, at_s: u64 },
};

/// Whether a sync asked for at `asked_s` still has some of its time at `now_s`: as long
/// as a download is given, whatever else is looked at longer.
pub fn sync_in_time(asked_s: u64, now_s: u64) bool {
    return now_s -| asked_s < quiet_s_max;
}

/// Where the sync noface asked for has got to, and when it was asked, while its end is
/// waited for.
const Ask = union(enum) {
    none, // None asked, or a sync was heard to end since
    asked: u64, // What's read next was said before it
    under_way: u64, // All said before it is read: a sync ending in its time is taken for it
    unheard: u64, // Its time is over, no end of it heard

    /// Whether its end is still waited for.
    fn open(ask: Ask) bool {
        return switch (ask) {
            .asked, .under_way => true,
            .none, .unheard => false,
        };
    }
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
    failing_since_s: ?u64 = null,
    /// When it last carried one, if that's been heard.
    carried_s: ?u64 = null,
    /// When a transfer was last tried on a network.
    on_network_s: ?u64 = null,
    /// What was said since the downloads were last watched (`watched`), all before that
    /// read: whether that's what is heard now, and which failures were.
    lately: struct { heard: bool = false, sync_failed: bool = false, stuck: bool = false } = .{},
    /// When all the device had said was last read.
    now_s: u64 = 0,
    /// Something was heard that no look has caught up from yet: what's known here isn't
    /// settled.
    unsettled: bool = false,
    /// How many times a book's transfer was heard to end with all of it here, going round
    /// past the most: it moving on says the device's catalog may list a book anew.
    landed: u32 = 0,
    transfers: [transfers_max]Transfer = undefined,
    count: u32 = 0,
    /// The run of the device's transfer service last heard: its transfers alone are kept
    /// by number.
    run: ?u32 = null,

    /// Something the device said, at `at_s`, in the order it said it.
    pub fn hear(h: *Health, event: Event, at_s: u64) void {
        h.invariants();
        h.unsettled = true;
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
                h.forget_book(&book); // Its number too: whatever's said of it is over
                h.keep(.{ .id = null, .book = book, .state = .here, .heard_s = at_s });
            },
            .sync_worked => {
                h.sync = .{ .worked = .{ .at_s = at_s } };
                if (h.ask != .asked) h.ask = .none;
            },
            // Without a network there's no list to get: a failure only when a transfer was
            // tried on one in the time a sync takes
            .sync_failed => |reason| if (h.on_network_s) |tried_s| {
                if (at_s -| tried_s > quiet_s_max) return;
                const asked_here = switch (h.ask) {
                    .under_way => |asked_s| sync_in_time(asked_s, at_s),
                    .none, .asked, .unheard => false,
                };
                h.sync = .{ .failed = .{
                    .reason = reason,
                    .asked_here = asked_here,
                    .at_s = at_s,
                } };
                // Another's failing after it, the device's own, doesn't undo it
                if (asked_here) h.lately.sync_failed = !h.carried_before(at_s);
                if (h.ask != .asked) h.ask = .none;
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

    /// All said till `now_s` is read, or there's nothing there to read: a sync asked for
    /// whose time is over by then, with no end heard, is waited for no more, and the one
    /// before it is the last known again.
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

    /// Some of what the device said is lost: the network may have carried a transfer since
    /// it failed another, so a first failure is one no more. Each transfer keeps its book,
    /// and what was last heard of it till that's out of date (`caught_up`).
    pub fn missed_some(h: *Health) void {
        h.invariants();
        if (h.stuck == null) h.failing_since_s = null;
        h.invariants();
    }

    /// All the device has said is read, at `now_s`: how a quiet transfer is
    /// doing is no longer known, though which book it's of is, till it ends, the device's
    /// transfer service is started again or there's no room; and whether something is
    /// wrong is settled.
    pub fn caught_up(h: *Health, now_s: u64) void {
        h.invariants();
        h.now_s = now_s;
        var i = h.count;
        while (i > 0) { // From the last, as `forget` puts the last where it takes one
            i -= 1;
            const t = &h.transfers[i];
            if (t.known_at(now_s)) continue;
            // With no number, nothing heard later could be matched to it
            if (t.id == null) h.forget(i) else t.state = .asked;
        }
        h.unsettled = false;
        switch (h.ask) {
            .asked => |asked_s| h.ask = .{ .under_way = asked_s },
            .none, .under_way, .unheard => {},
        }
        h.lately.heard = true;
        h.settle();
        assert(h.ask != .asked); // What's read next was said after the ask
    }

    /// Whether something is wrong, by all that's been heard. While the sync noface asked
    /// for is under way, one that failed before it isn't news: said only if it had been.
    fn settle(h: *Health) void {
        const failed = h.sync == .failed;
        const was_said = h.problem == .sync_failing;
        h.problem = .none;
        if (failed and (!h.ask.open() or was_said)) h.problem = .sync_failing;
        if (h.stuck != null) h.problem = .downloads_stuck;
        if (h.problem == .sync_failing) assert(h.sync == .failed); // Its reason is known
        h.invariants();
    }

    /// The books' transfers waiting on a network that failed them, and when the soonest of
    /// them is tried again, still to come at `now_s`: null with none the device said when of.
    pub fn waiting_on_network(h: *const Health, now_s: u64) Waiting {
        h.invariants();
        var count: u32 = 0;
        var next_s: ?u64 = null;
        for (h.transfers[0..h.count]) |*t| {
            if (!t.waits_on_network()) continue;
            count += 1;
            const due_s = t.due_s() orelse continue;
            if (due_s <= now_s) continue; // Tried since, or about to be
            next_s = @min(due_s, next_s orelse due_s);
        }
        assert(count <= h.count);
        return .{ .count = count, .next_s = next_s };
    }

    /// What was last heard of the download of the book the catalog knows by `key` and
    /// `guid`, as it's known at `now_s`; null for one nothing was heard of. Asked between
    /// looks too: what was heard goes out of date by the clock, not only as it's read.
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
        if (most == null) assert(h.of_book(&.of(key)) == null); // By its key alone, at least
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

    /// Which of the transfers are of a book that has been named (`name`): good till the
    /// next thing heard.
    pub const Named = std.StaticBitSet(transfers_max);

    /// The transfers of the book of `key` and `guid` marked in `named`.
    pub fn name(h: *const Health, named: *Named, key: []const u8, guid: []const u8) void {
        h.invariants();
        for (h.transfers[0..h.count], 0..) |*t, i| {
            if (t.is_of(key, guid)) named.set(i);
        }
        assert(named.count() <= h.count);
    }

    /// The transfers of books not named: those known to be still to come, those that failed
    /// for good, and when the soonest of those waiting is next tried.
    pub const Unnamed = struct { coming: u32 = 0, failed: u32 = 0, next_s: ?u64 = null };

    /// What's known at `now_s` of the transfers of no book in `named`: a book just sent,
    /// say, which the device's catalog doesn't list yet.
    pub fn unnamed(h: *const Health, named: *const Named, now_s: u64) Unnamed {
        h.invariants();
        assert(named.count() <= h.count); // Of what's heard as it is now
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

    /// The store was asked afresh for the book of `key` and `guid`: how its transfers did up
    /// to `before_s` says nothing of it any more. Their numbers are kept, as the device may
    /// go on with one it has.
    pub fn asked_afresh(h: *Health, key: []const u8, guid: []const u8, before_s: u64) void {
        h.invariants();
        var i = h.count;
        while (i > 0) { // From the last, as in `caught_up`
            i -= 1;
            const t = &h.transfers[i];
            if (!t.is_of(key, guid)) continue;
            if (t.heard_s > before_s) continue;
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
    /// noface asked for ended in a failure while the network carried nothing.
    pub fn failing(h: *const Health) Problem {
        h.invariants();
        if (h.lately.stuck) return .downloads_stuck;
        if (!h.lately.sync_failed) return .none;
        return if (h.sync == .failed) .sync_failing else .none; // Unless one worked since
    }

    /// Whether the network carried a transfer in the time a sync is given before `at_s`: a
    /// sync that failed then got its list too late only for waiting behind others. Told
    /// once, as the failure is heard: the time since changes nothing of it.
    fn carried_before(h: *const Health, at_s: u64) bool {
        h.invariants();
        const carried_s = h.carried_s orelse return false;
        return at_s -| carried_s < quiet_s_max;
    }

    /// A print of the books' transfers and how each does, as far as it's shown: the same
    /// while nothing said of a book would read otherwise, but as time passes.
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

    /// Whether a book is on its way down at `now_s`, as last heard, or was just asked for:
    /// no longer with nothing heard of it for `quiet_s_max`, whoever last looked and when.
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
    fn transfer_ended(h: *Health, id: TransferId, end: End, at_s: u64) void {
        assert(h.run.? == id.run); // Heard first
        const t = h.numbered(id) orelse return;
        assert(t.book.len > 0);
        t.heard_s = at_s;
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
    fn network_told(h: *Health, end: End, on_network: bool, at_s: u64) void {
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
                .unconnected => unreachable, // No transfer's
            },
        }
    }

    fn network_carries(h: *Health, at_s: u64) void {
        h.carried_s = at_s;
        h.failing_since_s = null;
        h.stuck = null;
        h.lately.stuck = false;
        h.lately.sync_failed = false; // The services get something through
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
        at_s: u64,
    ) void {
        if (!on_network) {
            h.on_network_s = null;
            return;
        }
        assert(h.on_network_s != null);
        const since_s = h.failing_since_s orelse at_s;
        h.failing_since_s = @min(since_s, at_s);
        const carried_lately = if (h.carried_s) |s| at_s -| s < retry_s_min else false;
        const kept_failing = after_s > retry_s_min and !carried_lately;
        if (kept_failing or at_s -| since_s >= retry_s_min) h.stuck = reason;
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
    try testing.expectEqual(@as(u32, 2), h.count); // Of no book, it isn't kept
    hear_all(&h, 1, &.{put_off(2, timed_out, minute)});
    const waiting = state_of(&h, "GUID1").?.waiting;
    try testing.expectEqual(Reason.timed_out, waiting.why.network);
    try testing.expectEqual(@as(u32, minute), waiting.retry.?.after_s);
    hear_all(&h, 2, &.{.{ .progress = .{ .book = .of("KEY1"), .percent = 40 } }});
    try testing.expectEqual(@as(u8, 40), state_of(&h, "KEY1").?.downloading);
    hear_all(&h, 3, &.{ .{ .arrived = .of("KEY1") }, ended(2, .{ .failed = .refused }) });
    try testing.expectEqual(State.here, state_of(&h, "KEY1").?);
    try testing.expectEqual(@as(u32, 1), h.landed); // Neither put off nor failed
    // Said twice, it's the same
    hear_all(&h, 3, &.{ended(2, .{ .failed = .refused })});
    try testing.expectEqual(Reason.refused, state_of(&h, "GUID1").?.failed);
    // Asked for again, and here
    hear_all(&h, 4, &.{ requested(9, "GUID1"), ended(9, .completed) });
    try testing.expectEqual(@as(?State, null), state_of(&h, "GUID1"));
    // That it's here stays known, till it's asked for again
    hear_all(&h, 3 + quiet_s_max, &.{});
    try testing.expect(h.heard_here("KEY1", "GUID1"));
    h.asked_afresh("KEY1", "GUID1", 4 + quiet_s_max);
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
    try testing.expectEqual(@as(?u64, 1 + minute), waiting.next_s);
    // Its next try begun, which says nothing yet; and long past, with nothing heard
    const due = h.heard_of("KEY1", "GUID1", 1 + minute).?;
    try testing.expect(due.state == .waiting);
    try testing.expectEqual(@as(?u64, null), due.next_s);
    const quiet = h.heard_of("KEY1", "GUID1", 1 + minute + quiet_s_max).?;
    try testing.expectEqual(State.asked, quiet.state);
    // Coming down, its other transfer giving its turn to others or not
    const progress: Event = .{ .progress = .{ .book = .of("KEY1"), .percent = 1 } };
    hear_all(&h, 2, &.{ ended(1, .completed), progress });
    hear_all(&h, 3, &.{put_off(2, .behind_others, 0)});
    try testing.expect(h.heard_of("KEY1", "GUID1", 3).?.state == .downloading);
    // One's turn is known no longer than a download's progress
    try testing.expectEqual(State.asked, h.heard_of("", "GUID1", 3 + quiet_s_max).?.state);
    // Here, whatever its other transfer did before
    hear_all(&h, 4, &.{.{ .arrived = .of("KEY1") }});
    try testing.expect(h.heard_of("KEY1", "GUID1", 4).?.state == .here);
    try testing.expect(h.heard_here("KEY1", "GUID1"));
    // Failed for good since, till it's asked for again
    hear_all(&h, 5, &.{ended(2, .{ .failed = .refused })});
    try testing.expect(!h.heard_here("KEY1", "GUID1"));
    const night = 8 * std.time.s_per_hour;
    const failed = h.heard_of("KEY1", "GUID1", night).?;
    try testing.expectEqual(Reason.refused, failed.state.failed);
    hear_all(&h, 6, &.{requested(9, "KEY1")});
    try testing.expectEqual(State.asked, h.heard_of("KEY1", "GUID1", 6).?.state);
    // Another book's says nothing of it, nor a book with no key or GUID
    try testing.expectEqual(State.asked, h.heard_of("KEY2", "", 6).?.state);
    try testing.expectEqual(@as(?Heard, null), h.heard_of("", "", 6));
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
    // One only asked for isn't known to be coming, as for a book listed
    const later = h.unnamed(&named, 1 + 3 * minute);
    try testing.expectEqual(Health.Unnamed{ .coming = 1, .failed = 1 }, later);
    h.name(&named, "KEY2", "");
    h.name(&named, "KEY3", "");
    try testing.expectEqual(Health.Unnamed{}, h.unnamed(&named, 1));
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
        const at_s: u64 = @intCast(i * retry_s_min);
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
        h.sync_asked(0);
        hear_all(&h, 0, &before); // Read once the sync was asked, said before
        try testing.expectEqual(Problem.none, h.problem);
        if (case[0]) |event| hear_all(&h, 1, &.{event});
        // Its own failure is said as it's heard, not at the end
        const own = case[0] != null and case[0].? == .sync_failed;
        try testing.expectEqual(own, h.problem == .sync_failing);
        h.sync_waited(quiet_s_max - 1);
        try testing.expectEqual(own, h.problem == .sync_failing);
        h.sync_waited(quiet_s_max);
        try testing.expectEqual(case[1], h.problem);
        if (h.sync == .failed) try testing.expectEqual(own, h.sync.failed.asked_here);
        // Said, it stays so while the next is under way
        h.sync_asked(quiet_s_max);
        hear_all(&h, quiet_s_max, &.{});
        try testing.expectEqual(case[1], h.problem);
    }
}

test "a sync failing once the time of the one asked is over isn't taken for it" {
    const events = [_]Event{ ended(1, .completed), .{ .sync_failed = .timed_out } };
    for ([_]u64{ quiet_s_max - 1, quiet_s_max }) |failed_s| {
        var h: Health = .{};
        h.watched();
        h.sync_asked(0);
        hear_all(&h, 0, &.{});
        // Read in one look, made late
        for (events) |event| h.hear(event, failed_s);
        h.caught_up(2 * quiet_s_max);
        try testing.expectEqual(failed_s < quiet_s_max, h.sync.failed.asked_here);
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
    try testing.expectEqual(@as(u32, 1), h.waiting_on_network(night).count);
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
    const waiting = h.waiting_on_network(25 * minute);
    try testing.expectEqual(@as(u32, 2), waiting.count);
    try testing.expectEqual(@as(?u64, 30 * minute), waiting.next_s);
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
    // Coming till then by the clock alone, looked at again or not
    try testing.expect(h.book_coming(quiet_s_max - 1));
    try testing.expect(!h.book_coming(quiet_s_max));
    hear_all(&h, quiet_s_max, &.{});
    try testing.expectEqual(State.asked, state_of(&h, "A").?);
    try testing.expectEqual(@as(?State, null), state_of(&h, "C")); // No number to match by
    try testing.expect(state_of(&h, "B").? == .waiting); // Till after its next try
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
