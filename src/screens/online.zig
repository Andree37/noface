//! Going online for a fetch a card waits on (screens/article_save.zig, list_follow.zig):
//! the reader's own airplane mode left to them; noface's own Wi-Fi pause lifted, to be
//! paused again after; and the device held awake, as a fetch can outlast the wait
//! before it locks, and a lock would end it (`Going`), all given back as the card ends.
//! And going online for the device's sync, on waking and as a book closes
//! (`look_to_sync`).
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../app.zig");
const platform = @import("../platform.zig");
const os = @import("../sys/os.zig");
const wifi_pause = @import("../model/wifi_pause.zig");

const wifi_saver = platform.wifi_saver;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.online);

/// What going online took, to give back.
pub const Held = struct {
    /// Noface's own pause lifted for it.
    wifi_lifted: bool,
};

/// Online asked for: null when the reader's airplane mode is on, theirs to turn off.
/// Noface's own pause is lifted where it's marked; the radio may be slow to say so, and
/// waiting for Wi-Fi after covers that.
fn take(a: *app.App) ?Held {
    assert(a.wifi_note.len > 0);
    switch (wifi_saver.airplane(&a.wifi_note)) {
        .reader => return null,
        .noface, .off, .unknown => {},
    }
    const lifted = wifi_saver.marked(&a.wifi_note);
    if (lifted) wifi_saver.restore(&a.wifi_note);
    platform.power.hold_awake(true);
    const held: Held = .{ .wifi_lifted = lifted };
    assert(held.wifi_lifted == lifted);
    return held;
}

/// What `take` took given back: the device free to sleep, noface's pause made again.
fn give(a: *app.App, held: Held) void {
    platform.power.hold_awake(false);
    if (held.wifi_lifted) a.wifi_pause.resume_soon(os.now_us());
}

/// Whether Wi-Fi is on, as the status strip last read it, for a fetch noface starts by
/// itself: a family whose radio noface can't read (none offered, model/offers.zig) is
/// taken as on, the fetch saying plainly if it can't reach.
pub fn likely_on(a: *const app.App) bool {
    assert(a.state_dir.len > 0);
    return a.quick.wifi_on or !radio_read;
}

/// Whether noface reads its family's radio, so Wi-Fi's state is known: a family offering
/// one (model/offers.zig). The one rule for a fetch noface starts and a card's.
const radio_read = platform.offers.has.contains(.radio);

/// Whether the family has a sync of its own (model/offers.zig): only then is one wanted,
/// on waking or as a book closes, and Wi-Fi waited for it (`look_to_sync`).
pub const syncs = platform.offers.has.contains(.cloud_sync);

/// The sync waiting for Wi-Fi (`App.sync_wait`), looked at `now` as it's due: by the
/// screen loop (screens/screen.zig `Stack.sync_took`), and at once as a book closes, so
/// Wi-Fi connected then has it asked straight away (screens/reader.zig `Leaving`). Wi-Fi
/// put back first where noface turned it off (its note says so; a radio the reader
/// turned off is never touched), then the sync asked once Wi-Fi is connected, looked at
/// as often as the device answers (`wifi_saver.check_us`). Asked, Wi-Fi stays on for
/// what it brings down, even in a book (`wifi_pause.download_watch_us`), and the
/// library lists the books as they land in the device's catalog. A family whose radio
/// noface can't read is taken as connected, as for a fetch (`radio_read`).
pub fn look_to_sync(a: *app.App, now: u64) void {
    assert(syncs); // Wanted only where there's a sync to ask
    assert(a.sync_wait.due(now));
    wifi_saver.restore(&a.wifi_note);
    const connected = platform.status.wifi_connected() orelse !radio_read;
    switch (a.sync_wait.looked(connected, now, wifi_saver.check_us)) {
        .ask => {
            platform.cloud_sync.sync_now();
            a.wifi_pause.download_until(now + wifi_pause.download_watch_us);
            log.info("sync: asked, Wi-Fi connected", .{});
        },
        .wait => {},
        .given_up => log.info("sync: not asked, Wi-Fi didn't connect", .{}),
    }
    assert(!a.sync_wait.due(now)); // Looked at again later, if at all
}

/// Going online for a card, a tick at a time: Wi-Fi asked for at the first, then
/// waited for, `wifi_pause.connect_us_max` at most; given back once, as the card ends.
pub const Going = struct {
    held: ?Held = null,
    connect_until: u64 = 0,

    pub const State = enum { airplane, waiting, connected, no_wifi };

    /// Where going online is at `now`.
    pub fn poll(g: *Going, a: *app.App, now: u64) State {
        assert(now > 0);
        if (g.held == null) {
            assert(g.connect_until == 0); // Taken once
            g.held = take(a) orelse return .airplane;
            g.connect_until = now + wifi_pause.connect_us_max;
        }
        assert(g.held != null); // Taken, and kept till it's given back
        // No answer: on a family whose radio noface can't read, taken as connected, the
        // fetch saying plainly if it can't reach the site; elsewhere as not yet, a
        // moment it didn't answer in
        if (platform.status.wifi_connected() orelse !radio_read) return .connected;
        if (now >= g.connect_until) return .no_wifi;
        return .waiting;
    }

    /// What going online took given back, once: the second time there's nothing. The
    /// going made new, so a screen fetching again goes online again with it.
    pub fn give_back(g: *Going, a: *app.App) void {
        const held = g.held orelse return;
        assert(g.connect_until > 0); // Taken at a poll
        g.* = .{};
        give(a, held);
        assert(g.held == null);
    }
};
