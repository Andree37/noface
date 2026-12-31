//! When the radio goes off while a book is read, and when the device's sync is asked for once
//! Wi-Fi has connected. Plain policy, on any device: the switch is turned elsewhere
//! (src/wifi_saver.zig), and the sync asked by the screen loop (screens/online.zig
//! `look_to_sync`).
const std = @import("std");
const assert = std.debug.assert;
const Looks = @import("looks.zig").Looks;

/// How long into a book before the radio goes off.
pub const after_us: u64 = 2 * std.time.us_per_min;

comptime {
    const quick_look_us = std.time.us_per_min;
    assert(after_us >= quick_look_us);
}

/// How long Wi-Fi is given to connect once it's asked for before a wait for it gives up.
pub const connect_us_max: u64 = 30 * std.time.us_per_s;

/// How long a download started, or a sync asked for, is given to bring its books down: Wi-Fi
/// stays on for it, even in a book, and the library looks for what it brought.
pub const download_watch_us: u64 = 3 * std.time.us_per_min;

/// How long after a pause that couldn't be made yet (a download, Bluetooth) it's tried
/// again.
pub const retry_us: u64 = 60 * std.time.us_per_s;

comptime {
    const sync_asked_in_its_downloads_time = connect_us_max < download_watch_us;
    assert(sync_asked_in_its_downloads_time);
    assert(retry_us < after_us);
}

/// Whose airplane mode is on, if it is: noface's own pause (its note is there), which
/// noface undoes, or the reader's, which is theirs. Unknown when the device didn't say.
pub const Airplane = enum { off, noface, reader, unknown };

/// What asking for the radio off came to.
pub const Outcome = enum {
    /// Off, seen so.
    paused,
    /// Asked off just now: looked at again `Waits.check_us` later, never waited for here.
    asked,
    /// Not now: a download, Bluetooth, no answer, or an ask that didn't take.
    later,
    /// Airplane mode is the reader's own, or noface couldn't note that it acted.
    never,
};

/// How long until a pause is looked at again: after an ask, as long as the device takes
/// to answer (`check_us`); after a "not now", a retry's wait.
pub const Waits = struct { check_us: u64, retry_us: u64 };

/// When the radio goes off while a book is read. It touches nothing of the device's: the
/// reader asks `due`, then the device's pause, then says what came of it with `settle`.
pub const Pause = struct {
    /// When to try, on the monotonic clock; null once settled.
    off_at: ?u64 = null,
    /// The reader took charge of airplane mode in this book.
    hands_off: bool = false,
    /// A download may still be running until then.
    downloads_until: u64 = 0,

    /// A book opened: off a couple of minutes from now, whatever came before.
    pub fn book_opened(p: *Pause, now_us: u64) void {
        p.hands_off = false;
        p.off_at = now_us + after_us;
    }

    /// The reader turned airplane mode or Wi-Fi on or off: theirs for the book.
    pub fn reader_took_charge(p: *Pause) void {
        p.hands_off = true;
    }

    /// A download may run until `until`: never a shorter wait than one already asked.
    pub fn download_until(p: *Pause, until_us: u64) void {
        p.downloads_until = @max(p.downloads_until, until_us);
    }

    /// The device woke: off again a couple of minutes from now, so the sync asked on waking
    /// (`WifiWait`) has Wi-Fi for that long. The reader's charge in this book is kept.
    pub fn woke(p: *Pause, now_us: u64) void {
        p.off_at = now_us + after_us;
        assert(p.off_at.? > now_us);
    }

    /// The device locked in a book: a pause still to come is due now, and a download's time
    /// over, as nothing looks again until it wakes and asks for the sync again.
    pub fn locked(p: *Pause, now_us: u64) void {
        const at = p.off_at orelse return;
        p.off_at = @min(at, now_us);
        p.downloads_until = @min(p.downloads_until, now_us);
        assert(p.off_at.? <= now_us);
    }

    /// Off again as soon as the reader is back on the page: after noface's pause was
    /// lifted for a moment (a dictionary's download).
    pub fn resume_soon(p: *Pause, now_us: u64) void {
        p.off_at = now_us;
    }

    /// Whether it's time to try, and if so whether a download is coming (`pause`'s question);
    /// null for nothing to do now. Taken charge of, it settles to never.
    pub fn due(p: *Pause, now_us: u64) ?bool {
        const at = p.off_at orelse return null;
        if (now_us < at) return null;
        if (p.hands_off) {
            p.off_at = null;
            return null;
        }
        return now_us < p.downloads_until;
    }

    /// What `pause` came to at `now_us`: settled, or looked at again after one of `waits`.
    pub fn settle(p: *Pause, outcome: Outcome, now_us: u64, waits: Waits) void {
        assert(waits.check_us > 0);
        assert(waits.retry_us > 0);
        p.off_at = switch (outcome) {
            .paused, .never => null,
            .asked => now_us + waits.check_us,
            .later => now_us + waits.retry_us,
        };
        if (p.off_at) |next| assert(next > now_us);
    }
};

/// What looking at Wi-Fi for what waits on it came to (`WifiWait.looked`).
pub const Look = enum {
    /// Connected: time to ask for what waited.
    ask,
    /// Not yet: looked at again a look's time later.
    wait,
    /// Not connected in `connect_us_max`: asked then, it would do nothing.
    given_up,
};

/// A sync or downloads to ask for once Wi-Fi has connected: asked sooner, they may do nothing.
/// The screen loop asks `due`, looks at Wi-Fi, then says what it saw with `looked`.
pub const WifiWait = struct {
    /// When Wi-Fi is looked at, for `connect_us_max` at most: none while nothing waits.
    looks: Looks = .{},

    /// Something to ask, from `now_us`. One wanted already waits as long again.
    pub fn want(w: *WifiWait, now_us: u64) void {
        w.looks.start(now_us, connect_us_max);
        assert(w.looks.due(now_us));
    }

    /// What Wi-Fi seen `connected`, or not, at `now_us` comes to: asked for or given up on, or
    /// looked at again `look_us` later, the time the device takes to answer.
    pub fn looked(w: *WifiWait, connected: bool, now_us: u64, look_us: u64) Look {
        assert(w.looks.due(now_us));
        const looked_at_more_than_once = look_us < connect_us_max;
        assert(looked_at_more_than_once);
        if (connected or w.looks.last(now_us)) {
            w.* = .{};
            assert(!w.looks.due(now_us));
            return if (connected) .ask else .given_up;
        }
        w.looks.next(now_us, look_us);
        return .wait;
    }
};

/// A device's answer time, and a pause's waits with it, for the tests.
const check_us: u64 = 3 * std.time.us_per_s;
const test_waits: Waits = .{ .check_us = check_us, .retry_us = retry_us };

test "the radio goes off a couple of minutes into a book" {
    var p: Pause = .{};
    p.book_opened(0);
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us - 1));
    const nothing_coming: ?bool = false;
    try std.testing.expectEqual(nothing_coming, p.due(after_us));
}

test "a pause put off is tried again a retry later, one asked for looked at a check later" {
    var p: Pause = .{};
    p.book_opened(0);
    p.settle(.later, after_us, test_waits);
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us));
    try std.testing.expectEqual(@as(?u64, after_us + retry_us), p.off_at);
    p.settle(.asked, after_us, test_waits);
    try std.testing.expectEqual(@as(?u64, after_us + check_us), p.off_at);
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us + check_us - 1));
}

test "a pause is asked with the download coming, which a shorter one never cuts short" {
    var p: Pause = .{};
    p.book_opened(0);
    p.download_until(after_us * 3);
    p.download_until(after_us * 2);
    try std.testing.expectEqual(@as(?bool, true), p.due(after_us * 3 - 1));
    try std.testing.expectEqual(@as(?bool, false), p.due(after_us * 3));
}

test "a reader who took charge of airplane mode keeps it until another book" {
    var p: Pause = .{};
    p.book_opened(0);
    p.reader_took_charge();
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us * 4));
    try std.testing.expectEqual(@as(?u64, null), p.off_at);
    p.book_opened(after_us * 4);
    try std.testing.expect(!p.hands_off);
}

test "a sync waits for Wi-Fi to connect, looked at at once and then now and then" {
    var w: WifiWait = .{};
    try std.testing.expectEqual(@as(?u64, null), w.looks.next_look_us());
    try std.testing.expect(!w.looks.due(0));
    w.want(1);
    try std.testing.expectEqual(@as(?u64, 1), w.looks.next_look_us());
    try std.testing.expectEqual(Look.wait, w.looked(false, 1, check_us));
    try std.testing.expectEqual(@as(?u64, 1 + check_us), w.looks.next_look_us());
    try std.testing.expect(!w.looks.due(check_us));
    try std.testing.expectEqual(Look.ask, w.looked(true, 1 + check_us, check_us));
    try std.testing.expectEqual(@as(?u64, null), w.looks.next_look_us());
}

test "a sync is given up on when Wi-Fi hasn't connected by the last look, at the deadline" {
    var w: WifiWait = .{};
    w.want(0);
    var now: u64 = 0;
    for (0..connect_us_max / check_us) |_| {
        try std.testing.expectEqual(Look.wait, w.looked(false, now, check_us));
        now = w.looks.at_us;
    }
    try std.testing.expectEqual(connect_us_max, now);
    try std.testing.expectEqual(Look.given_up, w.looked(false, now, check_us));
    try std.testing.expect(!w.looks.due(now));
}

test "waking puts the pause a couple of minutes off" {
    var p: Pause = .{};
    p.book_opened(0);
    p.settle(.paused, after_us, test_waits);
    try std.testing.expectEqual(@as(?u64, null), p.off_at);
    p.woke(after_us * 10);
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us * 11 - 1));
    try std.testing.expectEqual(@as(?bool, false), p.due(after_us * 11));
}

test "waking keeps the reader's charge of airplane mode in this book" {
    var p: Pause = .{};
    p.book_opened(0);
    p.reader_took_charge();
    p.woke(after_us * 12);
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us * 13));
    try std.testing.expectEqual(@as(?u64, null), p.off_at);
}

test "a lock in a book makes a pause still to come due at once, and ends a download's time" {
    var p: Pause = .{};
    p.book_opened(0);
    p.download_until(after_us);
    p.locked(1);
    try std.testing.expectEqual(@as(?bool, false), p.due(1));
}

test "a lock in a book leaves a settled pause as it is" {
    var p: Pause = .{};
    p.book_opened(0);
    p.settle(.paused, 1, test_waits);
    p.locked(2);
    try std.testing.expectEqual(@as(?u64, null), p.off_at);
}
