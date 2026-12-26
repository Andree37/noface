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
const sync_health = @import("../model/sync_health.zig");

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
    assert(a.sync_wait.looks.due(now));
    wifi_saver.restore(&a.wifi_note);
    const connected = platform.status.wifi_connected() orelse !radio_read;
    switch (a.sync_wait.looked(connected, now, wifi_saver.check_us)) {
        .ask => {
            ask_sync(a, now);
            log.info("sync: asked, Wi-Fi connected", .{});
        },
        .wait => {},
        .given_up => log.info("sync: not asked, Wi-Fi didn't connect", .{}),
    }
    assert(!a.sync_wait.looks.due(now)); // Looked at again later, if at all
}

/// The device's sync asked for at `now`, its downloads watched, and whether it works.
pub fn ask_sync(a: *app.App, now: u64) void {
    assert(syncs);
    platform.cloud_sync.sync_now();
    watch_downloads(a, now);
    a.health_watch.sync_asked();
}

/// Downloads asked of the device at `now`, or still coming: given their time
/// (`wifi_pause.download_watch_us`), Wi-Fi staying on for them, even in a book, and how
/// they do looked at by the screen loop meanwhile (`look_at_downloads`).
pub fn watch_downloads(a: *app.App, now: u64) void {
    a.wifi_pause.download_until(now + wifi_pause.download_watch_us);
    a.health_watch.begin(now);
    assert(a.health_watch.looks.due(now));
}

/// What noface's log says, once, as what's wrong with the device's downloads and syncs
/// changes: how each line starts.
pub const health_log: std.enums.EnumFieldStruct(sync_health.Problem, []const u8, null) = .{
    .none = "sync health: nothing wrong now",
    .sync_failing = "sync health: the last sync failed",
    .downloads_stuck = "sync health: downloads stuck",
};

/// How the device's downloads and syncs are doing, looked at `now` as it's due, by the
/// screen loop (screens/screen.zig `Stack.health_took`): what the device has said since
/// the last look taken in, and a change in what's wrong said in the log, never with a
/// book's name. A failure counts only with Wi-Fi connected, which is asked only when it
/// matters; and a sync is taken to have worked when its watch ends with nothing said to
/// have failed and the device saying it's over.
pub fn look_at_downloads(a: *app.App, now: u64) void {
    const w = &a.health_watch;
    assert(w.looks.due(now));
    const before = a.health.problem();
    const look = platform.sync_health.look(&a.health_reader, &a.health, now);
    const connected = w.asks_network(&look, now) and
        (platform.status.wifi_connected() orelse false);
    a.health.take(look, connected, now);
    if (w.looked(&look, now, platform.sync_health.look_us) and connected) {
        const under_way = platform.cloud_sync.syncing() orelse true; // Can't say: not over
        if (!under_way) a.health.sync = .worked;
    }
    if (a.health.problem() != before) log_health(&a.health);
    assert(!w.looks.due(now)); // Looked at again later, if at all
}

/// The line `health_log` starts for what's wrong now, with what's known of it.
fn log_health(h: *const sync_health.Health) void {
    switch (h.problem()) {
        .none => log.info(health_log.none, .{}),
        .sync_failing => log.info(health_log.sync_failing ++ ": {s}", .{@tagName(h.sync.failed)}),
        .downloads_stuck => {
            const waiting = h.waiting_on_network();
            var next_buffer: [", the next tried at 00:00".len]u8 = undefined;
            const next = if (waiting.next) |retry| next: {
                const minutes = retry.at_s / std.time.s_per_min;
                const clock = .{ minutes / 60, minutes % 60 };
                break :next std.fmt.bufPrint(
                    &next_buffer,
                    ", the next tried at {d:0>2}:{d:0>2}",
                    clock,
                ) catch unreachable; // Ignored: a time of day is five characters
            } else "";
            const format = health_log.downloads_stuck ++ ": {s}; {d} book transfers waiting{s}";
            assert(h.stuck != null);
            log.info(format, .{ @tagName(h.stuck.?), waiting.count, next });
        },
    }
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
