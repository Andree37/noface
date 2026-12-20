//! When the radio goes off while a book is read: a couple of minutes in, unless the
//! reader took charge, and not while a download is coming. Plain policy, on any device;
//! the device's own switch is turned elsewhere (src/wifi_saver.zig).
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
