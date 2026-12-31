//! When the library says, by itself, that syncs fail or downloads are stuck: the rules alone,
//! over what `Health.problem` says is wrong, no I/O, kept in memory only. Every time is time
//! noface is awake, by the clock that stops in sleep, so a night asleep makes no hiccup last.
//! What they come to on the screen: docs/ARCHITECTURE.md, "Device families".
const std = @import("std");
const assert = std.debug.assert;
const sync_health = @import("sync_health.zig");
const wifi_pause = @import("wifi_pause.zig");
const Problem = sync_health.Problem;

/// How long something is wrong before it's said, and nothing wrong before what was put away is
/// forgotten: as long as a sync, or a download, is given.
pub const wait_us: u64 = wifi_pause.download_watch_us;
/// The longest a sync after a restart is waited for, from the restart's end, so one never
/// heard to end hides nothing: for Wi-Fi to connect, then for the sync.
pub const mend_us_max: u64 = wifi_pause.connect_us_max + wifi_pause.download_watch_us;

comptime {
    const sync_has_its_whole_time = mend_us_max > wait_us;
    assert(sync_has_its_whole_time);
}

/// Where a restart of the device's sync services has got to, with the sync after it.
pub const Repair = enum {
    none,
    restarting,
    /// None being restarted, and a sync asked for or waiting to be, a restart's or any other.
    syncing,
};

pub const Notice = struct {
    /// Each kind of problem's own going on; none is kept of `.none`.
    going: std.EnumArray(Problem, Going) = .initFill(.{}),
    /// Since when nothing has been wrong, what was put away not yet forgotten.
    well_us: ?u64 = null,
    /// What the reader has put away.
    away: std.EnumSet(Problem) = .empty,
    /// When all the device had said was last read.
    heard_us: u64 = 0,
    /// Till when a restart and the sync after it may still mend it, at most.
    mending_until_us: u64 = 0,

    /// How one kind has gone on: since when it's been heard, null for not; and since when it
    /// hasn't, a start not yet forgotten.
    const Going = struct {
        began_us: ?u64 = null,
        gone_us: ?u64 = null,

        /// It's heard at `now_us`: the same as before, or a new one when it was gone long.
        fn goes_on(g: *Going, now_us: u64) void {
            if (lasted(g.gone_us, now_us)) g.began_us = null;
            g.gone_us = null;
            g.began_us = g.began_us orelse now_us;
            assert(g.began_us.? <= now_us);
        }

        /// It isn't heard at `now_us`.
        fn stops(g: *Going, now_us: u64) void {
            const began_us = g.began_us orelse return;
            g.gone_us = g.gone_us orelse now_us;
            assert(g.gone_us.? >= began_us);
        }
    };

    /// Where a restart of the services has got to at `now_us`: a sync after one goes on
    /// mending till its time is over.
    pub fn repair_at(n: *Notice, repair: Repair, now_us: u64) void {
        n.invariants();
        switch (repair) {
            .restarting => n.mending_until_us = now_us + mend_us_max,
            .syncing => {},
            .none => n.mending_until_us = 0,
        }
        assert(n.mending_until_us <= now_us + mend_us_max);
    }

    /// `problem` is what's wrong, or that nothing is, by all the device had said at `now_us`,
    /// on the monotonic clock.
    pub fn heard(n: *Notice, problem: Problem, now_us: u64) void {
        n.invariants();
        assert(now_us >= n.heard_us);
        n.heard_us = now_us;
        const failed_at_nothing_yet = problem == .none and n.mending(now_us);
        if (failed_at_nothing_yet) return;
        for (std.enums.values(Problem)) |kind| {
            if (kind == .none) continue;
            const going = n.going.getPtr(kind);
            if (kind == problem) going.goes_on(now_us) else going.stops(now_us);
        }
        if (problem == .none) {
            n.well_us = n.well_us orelse now_us;
        } else {
            if (lasted(n.well_us, now_us)) n.away = .empty;
            n.well_us = null;
        }
        n.invariants();
    }

    /// What the library says of `problem`, what's wrong as last heard: `.none` for nothing, else
    /// `problem` itself. Nothing till a look, made once its time is over, finds it still so.
    pub fn shown(n: *const Notice, problem: Problem) Problem {
        n.invariants();
        if (problem == .none) return .none;
        if (n.mending(n.heard_us)) return .none;
        if (n.away.contains(problem)) return .none;
        const going = n.going.get(problem);
        const gone_by_the_last_look = going.gone_us != null;
        if (gone_by_the_last_look) return .none;
        return if (lasted(going.began_us, n.heard_us)) problem else .none;
    }

    /// The reader put away `problem`, said till now.
    pub fn put_away(n: *Notice, problem: Problem) void {
        n.invariants();
        assert(problem != .none);
        assert(n.going.get(problem).began_us != null);
        n.away.insert(problem);
    }

    fn mending(n: *const Notice, at_us: u64) bool {
        return at_us < n.mending_until_us;
    }

    fn invariants(n: *const Notice) void {
        assert(!n.away.contains(.none));
        assert(n.going.get(.none).began_us == null);
        for (n.going.values) |going| {
            const gone_us = going.gone_us orelse continue;
            assert(going.began_us.? <= gone_us);
        }
    }
};

/// Whether what began at `since_us`, if it did, has gone on for `wait_us` at `at_us`, on the
/// monotonic clock.
fn lasted(since_us: ?u64, at_us: u64) bool {
    const since = since_us orelse return false;
    assert(at_us >= since);
    return at_us - since >= wait_us;
}

const testing = std.testing;
const second = std.time.us_per_s;

/// `problem` heard at `at_us`, and what's then said of it.
fn heard_says(n: *Notice, problem: Problem, at_us: u64) Problem {
    n.heard(problem, at_us);
    return n.shown(problem);
}

fn expect_says(says: Problem, n: *Notice, problem: Problem, at_us: u64) !void {
    try testing.expectEqual(says, heard_says(n, problem, at_us));
}

test "a problem is said once it has gone on as long as a sync is given, by a look made then" {
    for ([_]Problem{ .sync_failing, .downloads_stuck }) |problem| {
        var n: Notice = .{};
        try testing.expectEqual(Problem.none, n.shown(.none));
        try expect_says(.none, &n, problem, second);
        try expect_says(.none, &n, problem, wait_us);
        const till_a_look_finds_it = n.shown(problem);
        try testing.expectEqual(Problem.none, till_a_look_finds_it);
        try expect_says(problem, &n, problem, 9 * wait_us);
        try expect_says(.none, &n, .none, 11 * wait_us);
        try testing.expectEqual(Problem.none, n.shown(problem));
    }
}

test "a sync under way with no restart before it hides no problem" {
    for ([_]Problem{ .sync_failing, .downloads_stuck }) |problem| {
        var n: Notice = .{};
        n.heard(problem, 0);
        n.repair_at(.syncing, wait_us);
        try expect_says(problem, &n, problem, wait_us);
    }
}

test "a hiccup long over isn't counted into the next" {
    var n: Notice = .{};
    n.heard(.sync_failing, 0);
    n.heard(.none, second);
    const later = second + wait_us;
    try expect_says(.none, &n, .sync_failing, later);
    try expect_says(.sync_failing, &n, .sync_failing, later + wait_us);
}

test "a second kind of problem has its own time to pass, each time it comes" {
    var n: Notice = .{};
    n.heard(.sync_failing, 0);
    try expect_says(.sync_failing, &n, .sync_failing, wait_us);
    try expect_says(.none, &n, .downloads_stuck, wait_us + second);
    try expect_says(.none, &n, .downloads_stuck, 2 * wait_us);
    try expect_says(.downloads_stuck, &n, .downloads_stuck, 2 * wait_us + second);
}

test "a kind of problem back after its time is a new one, back after a moment the same" {
    var n: Notice = .{};
    n.heard(.sync_failing, 0);
    n.heard(.downloads_stuck, second);
    try expect_says(.downloads_stuck, &n, .downloads_stuck, 3 * wait_us);
    const back = 4 * wait_us;
    try expect_says(.none, &n, .sync_failing, back);
    try expect_says(.downloads_stuck, &n, .downloads_stuck, back + second);
}

test "a problem put away stays so for days, and another is still said, each put away apart" {
    var n: Notice = .{};
    n.heard(.sync_failing, 0);
    try expect_says(.sync_failing, &n, .sync_failing, wait_us);
    n.put_away(.sync_failing);
    const days = 3 * std.time.us_per_day;
    try expect_says(.none, &n, .sync_failing, days);
    n.heard(.downloads_stuck, days + second);
    const other = days + second + wait_us;
    try expect_says(.downloads_stuck, &n, .downloads_stuck, other);
    n.put_away(.downloads_stuck);
    try expect_says(.none, &n, .downloads_stuck, other + second);
    try expect_says(.none, &n, .sync_failing, other + second);
    try expect_says(.none, &n, .sync_failing, other + 2 * wait_us);
}

test "put away, a problem stays so after a moment of nothing wrong" {
    var n: Notice = .{};
    n.heard(.downloads_stuck, 0);
    n.put_away(.downloads_stuck);
    const moment = 3 * wait_us;
    n.heard(.none, moment);
    n.heard(.downloads_stuck, moment + second);
    try expect_says(.none, &n, .downloads_stuck, moment + 2 * wait_us);
}

test "a problem put away is a new one once all has been well as long as a sync is given" {
    var n: Notice = .{};
    n.heard(.downloads_stuck, 0);
    n.put_away(.downloads_stuck);
    const well = 3 * wait_us;
    n.heard(.none, well);
    n.heard(.none, well + second);
    try expect_says(.none, &n, .downloads_stuck, well + wait_us);
    try expect_says(.downloads_stuck, &n, .downloads_stuck, well + 2 * wait_us);
}

test "nothing is said while the services are restarted and synced after, and then at once" {
    var n: Notice = .{};
    n.heard(.downloads_stuck, 0);
    const start = 2 * wait_us;
    try expect_says(.downloads_stuck, &n, .downloads_stuck, start);
    n.repair_at(.restarting, start);
    try expect_says(.none, &n, .downloads_stuck, start);
    n.repair_at(.syncing, start + second);
    n.heard(.none, start + second);
    const failed = start + mend_us_max - second;
    try expect_says(.none, &n, .downloads_stuck, failed);
    n.repair_at(.none, failed);
    try expect_says(.downloads_stuck, &n, .downloads_stuck, failed);
}

test "put away, a problem a later restart doesn't help isn't another trouble" {
    var n: Notice = .{};
    n.heard(.downloads_stuck, 0);
    n.put_away(.downloads_stuck);
    const next = std.time.us_per_day;
    n.repair_at(.restarting, next);
    n.heard(.downloads_stuck, next);
    n.repair_at(.syncing, next + second);
    n.heard(.none, next + second);
    n.repair_at(.none, next + wait_us);
    try expect_says(.none, &n, .downloads_stuck, next + wait_us);
    try expect_says(.none, &n, .downloads_stuck, next + 2 * wait_us);
}

test "a sync after a restart never heard to end hides nothing past its time" {
    var n: Notice = .{};
    n.repair_at(.restarting, 0);
    n.heard(.downloads_stuck, 0);
    n.repair_at(.syncing, mend_us_max - 1);
    try expect_says(.none, &n, .downloads_stuck, mend_us_max - 1);
    try expect_says(.downloads_stuck, &n, .downloads_stuck, mend_us_max);
}
