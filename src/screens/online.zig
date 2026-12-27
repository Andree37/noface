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
const catalog = @import("../model/catalog.zig");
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
/// screen loop (screens/screen.zig `Stack.look`), and at once as a book closes, so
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
        .ask => ask_sync(a, now),
        .wait => {},
        .given_up => log.info("sync: not asked, Wi-Fi didn't connect", .{}),
    }
    assert(!a.sync_wait.looks.due(now)); // Looked at again later, if at all
}

/// The device's sync asked for at `now`, and its downloads watched. While its services are
/// being restarted it isn't: one is asked for after (`look_at_restart`), which this one
/// then is. Every sync is asked here but the one as noface leaves, which can't wait
/// (screens/reader.zig `finish_leaving`).
pub fn ask_sync(a: *app.App, now: u64) void {
    assert(syncs);
    assert(now > 0);
    if (a.restart_look_us != null) {
        log.info("sync: to be asked once its services are restarted", .{});
        return;
    }
    platform.cloud_sync.sync_now();
    log.info("sync: asked", .{});
    watch_downloads(a, now);
    a.health.sync_asked();
    assert(a.health_watch.next_look_us() != null); // How it ends is heard
}

/// Book `e`, not here, asked of the store by the names its catalog has for it; while
/// the services that bring it are being restarted, held till they're back
/// (`look_at_restart`), and asked at once if more are held than there's room for.
pub fn ask_download(a: *app.App, e: *const catalog.Entry) void {
    assert(e.in_store()); // Only a book with a key is offered it
    a.downloads.asked(&a.health, e, os.unix_time());
    if (a.restart_look_us != null and a.downloads_held.hold(e.key, e.kind)) {
        log.info("download: to be asked once the sync services are restarted", .{});
        return;
    }
    ask_store(a, e.key, e.kind);
}

/// The book named by `key` and `kind` asked of the store now, held till now or not: what
/// the device said of its download before is of one asked for before.
fn ask_store(a: *app.App, key: []const u8, kind: []const u8) void {
    assert(key.len > 0);
    platform.store.download(key, kind);
    a.downloads.sent(&a.health, key, os.unix_time());
}

/// The downloads held asked of the store now, as noface leaves: with no screen loop after
/// it to wait for the restart, they can't be held longer.
pub fn ask_held(a: *app.App) void {
    // Bounded: each pass takes one of those held
    while (a.downloads_held.next()) |book| {
        ask_store(a, book.key.slice(), book.kind.slice());
    }
    assert(a.downloads_held.count == 0);
}

/// Downloads asked of the device at `now`, or still coming: given their time
/// (`wifi_pause.download_watch_us`), Wi-Fi staying on for them, even in a book, and how
/// they do looked at by the screen loop meanwhile (`look_at_downloads`).
pub fn watch_downloads(a: *app.App, now: u64) void {
    a.wifi_pause.download_until(now + wifi_pause.download_watch_us);
    a.health_watch.start(now, wifi_pause.download_watch_us);
    a.health.watched();
    assert(a.health_watch.due(now));
}

/// What noface's log says, once, as what's wrong with the device's downloads and syncs
/// changes: how each line starts.
pub const health_log: std.enums.EnumFieldStruct(sync_health.Problem, []const u8, null) = .{
    .none = "sync health: nothing wrong now",
    .sync_failing = "sync health: the last sync failed",
    .downloads_stuck = "sync health: downloads stuck",
};

/// How the device's downloads and syncs are doing, looked at `now` as it's due, by the
/// screen loop (screens/screen.zig `Stack.look`): what the device has said since
/// the last look taken in, sooner again while there's more to read, and a change in
/// what's wrong said in the log, never with a book's name. What's left to read as the
/// watch ends is read in the next. Once all of it is read, the services behind them are
/// restarted if that's called for (`repair`).
pub fn look_at_downloads(a: *app.App, now: u64) void {
    const watch = &a.health_watch;
    const last = watch.last(now);
    const before = a.health.problem;
    a.downloads.clock_read(&a.health, os.unix_time(), os.boot_s());
    const look = platform.sync_health.look(&a.health_reader, &a.health);
    a.downloads.looked(&a.health, look == .caught_up, os.unix_time());
    const every_us = switch (look) {
        .caught_up => caught_up: {
            if (last) a.health.watch_over();
            break :caught_up platform.sync_health.look_us;
        },
        .behind => platform.sync_health.behind_us,
    };
    if (last) watch.* = .{} else watch.next(now, every_us);
    if (a.health.problem != before) log_health(&a.health);
    assert(!watch.due(now)); // Looked at again later, if at all
    if (look == .caught_up) repair(a, now);
}

/// The device's sync services restarted at `now`, if what was just read of them calls for
/// it (model/sync_repair.zig) and Wi-Fi is connected: never in airplane mode, noface's or
/// the reader's, which cuts it.
fn repair(a: *app.App, now: u64) void {
    if (a.restart_look_us != null) return; // Being restarted already
    const run = a.health.run orelse return; // Its transfer service never heard
    const boot_s = os.boot_s();
    const running_s = platform.sync_services.running_s(run);
    const cause = a.repairs.due(&a.health, running_s, boot_s) orelse return;
    if (!(platform.status.wifi_connected() orelse !radio_read)) return;
    assert(syncs); // A family with services to restart has a sync (platform.zig)
    if (!a.restart.begin()) return;
    a.repairs.began(cause, boot_s);
    log.info("sync repair: restarting the sync services, {s}", .{@tagName(cause)});
    a.restart_look_us = now;
    assert(a.repairs.last != null);
}

/// The restart under way looked at `now` as it's due, by the screen loop
/// (screens/screen.zig `Stack.look`): not while the device is locked, whose wake goes on
/// with it. However it went, the downloads held meanwhile are asked for once it's over, one
/// a look, then a sync is wanted, asked once Wi-Fi is seen connected (`look_to_sync`).
/// Wi-Fi stays on for it all.
pub fn look_at_restart(a: *app.App, now: u64) void {
    assert(now >= a.restart_look_us.?); // Due
    assert(a.repairs.last != null); // Noted as it began
    a.wifi_pause.download_until(now + wifi_pause.connect_us_max);
    const ended = a.restart_ended orelse a.restart.look() orelse {
        a.restart_look_us = now + platform.sync_services.look_us;
        return;
    };
    a.restart_ended = ended;
    if (a.downloads_held.next()) |book| {
        ask_store(a, book.key.slice(), book.kind.slice());
        return watch_downloads(a, now); // Due still, for the next
    }
    a.restart_ended = null;
    a.restart_look_us = null;
    const cause = a.repairs.last.?.cause;
    log.info("sync repair: over, {s}, for {s}", .{ @tagName(ended), @tagName(cause) });
    a.sync_wait.want(now);
    assert(a.sync_wait.looks.due(now));
}

/// The line `health_log` starts for what's wrong now, with what's known of it.
fn log_health(h: *const sync_health.Health) void {
    switch (h.problem) {
        .none => log.info(health_log.none, .{}),
        .sync_failing => {
            const failed = h.sync.failed;
            const which = if (failed.asked_here) "" else ", before the one noface asked";
            log.info(health_log.sync_failing ++ ": {s}{s}", .{ @tagName(failed.reason), which });
        },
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
