//! When the radio goes off while a book is read: a couple of minutes in, unless the
//! reader took charge, and not while a download is coming; and when the device's sync is
//! asked for, once Wi-Fi has connected after noface turned it back on. Plain policy, on
//! any device; the device's own switch is turned elsewhere (src/wifi_saver.zig), and
//! the sync asked by the screen loop (screens/online.zig `look_to_sync`).
const std = @import("std");
const assert = std.debug.assert;

/// How long into a book before the radio goes off: a quick look in doesn't toggle it.
pub const after_us: u64 = 2 * 60 * 1000 * 1000;

comptime {
    // Long enough that opening a book for a look doesn't switch the radio
    assert(after_us >= 60 * 1000 * 1000);
}

/// How long Wi-Fi is given to connect once it's asked for (noface's pause lifted, or the
/// radio coming back from it) before a wait for it gives up.
pub const connect_us_max: u64 = 30 * std.time.us_per_s;

/// How long a download started, or a sync asked for, is given to bring its books down:
/// Wi-Fi stays on that long for it, even in a book (`Pause.download_until`), and the
/// library looks for what it brought meanwhile.
pub const download_watch_us: u64 = 3 * std.time.us_per_min;

/// How long after a pause that couldn't be made yet (a download, Bluetooth) it's tried
/// again.
pub const retry_us: u64 = 60 * std.time.us_per_s;

comptime {
    // A sync is asked well within the time its downloads are given
    assert(connect_us_max < download_watch_us);
    assert(retry_us < after_us);
}

/// Whose airplane mode is on, if it is: noface's own pause (its note is there), which
/// noface undoes, or the reader's, which is theirs. Unknown when the device didn't say.
pub const Airplane = enum { off, noface, reader, unknown };

/// What asking for the radio off came to.
pub const Outcome = enum {
    paused, // Off, seen so
    asked, // Asked off just now: looked at again `Waits.check_us` later, never waited for here
    later, // Not now (a download, Bluetooth, no answer, or an ask that didn't take)
    never, // Airplane mode is the reader's own, or noface couldn't note that it acted
};

/// How long until a pause is looked at again: after an ask, as long as the device takes
/// to answer (`check_us`); after a "not now", a retry's wait.
pub const Waits = struct { check_us: u64, retry_us: u64 };

/// When the radio goes off while a book is read, as one value: a couple of minutes in,
/// unless the reader took charge of airplane mode, and not while a download is coming.
/// Its verbs touch nothing of the device's: the reader asks `due`, then the device's
/// pause, then says what came of it with `settle`.
pub const Pause = struct {
    off_at: ?u64 = null, // When to try, on the monotonic clock; null once settled
    hands_off: bool = false, // The reader took charge of airplane mode in this book
    downloads_until: u64 = 0, // A download may still be running until then

    /// A book opened: off a couple of minutes from now, whatever came before.
    pub fn book_opened(p: *Pause, now_us: u64) void {
        p.hands_off = false;
        p.off_at = now_us + after_us;
    }

    /// The reader turned airplane mode, Wi-Fi or a sync on or off: theirs for the book.
    pub fn reader_took_charge(p: *Pause) void {
        p.hands_off = true;
    }

    /// A download may run until `until`: never a shorter wait than one already asked.
    pub fn download_until(p: *Pause, until_us: u64) void {
        p.downloads_until = @max(p.downloads_until, until_us);
    }

    /// The device woke: off again a couple of minutes from now, as when a book opens, so
    /// the sync asked on waking (`SyncWait`) has Wi-Fi for that long; the reader's own
    /// charge of airplane mode in this book kept. Only a book reads it (`due`), and one
    /// opening sets its own (`book_opened`).
    pub fn woke(p: *Pause, now_us: u64) void {
        p.off_at = now_us + after_us;
        assert(p.off_at.? > now_us);
    }

    /// The device locked in a book: a pause still to come is due now, as the lock may
    /// last long past it, and nothing under it looks again, so the radio would stay on
    /// through it. A download's time ends with it too: the device sleeps under the lock,
    /// and the next wake asks the sync again, which brings down what's still to come.
    /// The reader's charge of airplane mode decides as ever (`due`).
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

    /// Whether it's time to try, and if so whether a download is coming (`pause`'s
    /// question); null for nothing to do now. Taken charge of, it settles to never.
    // Assertions: it reads its times against the clock's, any of which may be the later.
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
        if (p.off_at) |next| assert(next > now_us); // Never due again at once
    }
};

/// What looking at Wi-Fi for a sync waiting on it came to (`SyncWait.looked`).
pub const Look = enum {
    ask, // Connected: the sync is asked for now
    wait, // Not yet: looked at again a look's time later
    given_up, // Not connected in `connect_us_max`: a sync then would do nothing
};

/// A sync with the device's maker, asked for once Wi-Fi has connected: asked before,
/// it may do nothing. Wanted as the device wakes, and as a book closes; Wi-Fi is looked
/// at as often as the device answers (`looked`'s `look_us`), for `connect_us_max` at
/// most. Its verbs touch nothing of the device's: the screen loop asks `due`, looks at
/// Wi-Fi, then says what it saw with `looked`.
pub const SyncWait = struct {
    until_us: ?u64 = null, // Given up on then, on the monotonic clock; null when not wanted
    look_at_us: u64 = 0, // When Wi-Fi is next looked at

    /// A sync wanted, from `now_us`: Wi-Fi looked at at once, and for `connect_us_max`.
    /// One wanted already waits as long again.
    pub fn want(w: *SyncWait, now_us: u64) void {
        w.until_us = now_us + connect_us_max;
        w.look_at_us = now_us;
        assert(w.due(now_us));
    }

    /// How long from `now_us` until Wi-Fi is next looked at, a tick's least when it's
    /// due; null when no sync is wanted.
    pub fn wait_us(w: *const SyncWait, now_us: u64) ?u64 {
        _ = w.until_us orelse return null;
        const result = if (now_us < w.look_at_us) w.look_at_us - now_us else 1;
        assert(result > 0); // A tick, when there is one, takes time
        return result;
    }

    /// Whether Wi-Fi is to be looked at now.
    pub fn due(w: *const SyncWait, now_us: u64) bool {
        _ = w.until_us orelse return false;
        return now_us >= w.look_at_us;
    }

    /// What Wi-Fi seen `connected`, or not, at `now_us` comes to: asked for or given up
    /// on, the sync is no longer wanted; else looked at again `look_us` later, the time
    /// the device takes to answer, as each look asks it; never past giving up.
    pub fn looked(w: *SyncWait, connected: bool, now_us: u64, look_us: u64) Look {
        assert(w.due(now_us));
        assert(look_us > 0);
        assert(look_us < connect_us_max); // Looked at more than once before giving up
        const until = w.until_us.?;
        if (connected or now_us >= until) {
            w.* = .{};
            assert(!w.due(now_us));
            return if (connected) .ask else .given_up;
        }
        w.look_at_us = @min(now_us + look_us, until);
        assert(w.look_at_us > now_us);
        return .wait;
    }
};

/// A device's answer time, for the test below.
const check_us: u64 = 3 * std.time.us_per_s;

test "the radio goes off a couple of minutes into a book, unless the reader took charge" {
    var p: Pause = .{};
    p.book_opened(0);
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us - 1));
    try std.testing.expectEqual(@as(?bool, false), p.due(after_us)); // Nothing coming down
    p.settle(.later, after_us, .{ .check_us = check_us, .retry_us = 1 });
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us)); // Tried again later
    // A download coming: asked with it, and a shorter one never cuts it short
    // Asked: looked at again moments later, not a retry's wait
    p.settle(.asked, after_us, .{ .check_us = check_us, .retry_us = after_us });
    try std.testing.expectEqual(@as(?u64, after_us + check_us), p.off_at);
    p.download_until(after_us * 3);
    p.download_until(after_us * 2);
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us + check_us - 1));
    try std.testing.expectEqual(@as(?bool, true), p.due(after_us + check_us));
    // Taken charge of: settles to never
    p.reader_took_charge();
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us * 4));
    try std.testing.expectEqual(@as(?u64, null), p.off_at);
    // A new book, a new choice
    p.book_opened(after_us * 4);
    try std.testing.expect(!p.hands_off);
}

test "a sync waits for Wi-Fi to connect, looked at now and then, and is given up on after a while" {
    var w: SyncWait = .{};
    try std.testing.expectEqual(@as(?u64, null), w.wait_us(0));
    try std.testing.expect(!w.due(0));
    // Wanted: looked at at once, not connected yet, then again a look's time later
    w.want(1);
    try std.testing.expectEqual(@as(?u64, 1), w.wait_us(1));
    try std.testing.expectEqual(Look.wait, w.looked(false, 1, check_us));
    try std.testing.expectEqual(@as(?u64, check_us), w.wait_us(1));
    try std.testing.expect(!w.due(check_us));
    // Connected: asked, and no longer wanted
    try std.testing.expectEqual(Look.ask, w.looked(true, 1 + check_us, check_us));
    try std.testing.expectEqual(@as(?u64, null), w.wait_us(1 + check_us));
    // Never connected: the last look is at the deadline, which gives it up
    w.want(0);
    var now: u64 = 0;
    for (0..connect_us_max / check_us) |_| {
        try std.testing.expectEqual(Look.wait, w.looked(false, now, check_us));
        now = w.look_at_us;
    }
    try std.testing.expectEqual(connect_us_max, now);
    try std.testing.expectEqual(Look.given_up, w.looked(false, now, check_us));
    try std.testing.expect(!w.due(now));
}

test "waking puts the pause a couple of minutes off, the reader's charge kept" {
    var p: Pause = .{};
    p.book_opened(0);
    p.settle(.paused, after_us, .{ .check_us = check_us, .retry_us = retry_us });
    try std.testing.expectEqual(@as(?u64, null), p.off_at);
    p.woke(after_us * 10);
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us * 11 - 1));
    try std.testing.expectEqual(@as(?bool, false), p.due(after_us * 11));
    // Taken charge of in this book: waking doesn't take it back
    p.reader_took_charge();
    p.woke(after_us * 12);
    try std.testing.expectEqual(@as(?bool, null), p.due(after_us * 13));
    try std.testing.expectEqual(@as(?u64, null), p.off_at);
}

test "a lock in a book makes a pause still to come due at once, and leaves a settled one" {
    var p: Pause = .{};
    p.book_opened(0);
    p.download_until(after_us); // A sync's downloads: ended by the lock
    p.locked(1);
    try std.testing.expectEqual(@as(?bool, false), p.due(1));
    p.settle(.paused, 1, .{ .check_us = check_us, .retry_us = retry_us });
    p.locked(2);
    try std.testing.expectEqual(@as(?u64, null), p.off_at);
}
