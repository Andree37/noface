//! Going online for a fetch a card waits on (`Going`), all given back as the card ends, and
//! for the device's syncs, downloads and its sync services' restarts, which the screen loop
//! looks at till they're over. How these work together: docs/ARCHITECTURE.md, "What each
//! family provides".
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../app.zig");
const platform = @import("../platform.zig");
const os = @import("../sys/os.zig");
const wifi_pause = @import("../model/wifi_pause.zig");
const catalog = @import("../model/catalog.zig");
const sync_health = @import("../model/sync_health.zig");
const sync_repair = @import("../model/sync_repair.zig");
const sync_notice = @import("../model/sync_notice.zig");
const dry_run = @import("../sys/dry_run.zig");
const test_paths = @import("../sys/test_paths.zig");

const wifi_saver = platform.wifi_saver;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.online);

/// What going online took, to give back.
pub const Held = struct {
    /// Noface's own pause lifted for it.
    wifi_lifted: bool,
};

/// Goes online: null when the reader's airplane mode is on, theirs to turn off. The radio
/// may be slow to say noface's own pause is lifted: Wi-Fi is waited for after.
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
/// itself: taken as on where noface can't read the radio (`radio_read`).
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

/// Lifts noface's own pause of Wi-Fi, if it's on, for something the reader asked for in a
/// book at `now`: for as long as that is given, and while Wi-Fi connects.
fn lift_pause(a: *app.App, now: u64) void {
    assert(a.wifi_note.len > 0);
    assert(now > 0);
    if (!wifi_saver.marked(&a.wifi_note)) return;
    wifi_saver.restore(&a.wifi_note);
    a.wifi_pause.resume_soon(now);
    a.wifi_pause.download_until(now + wifi_pause.connect_us_max);
}

/// Looks at the sync waiting for Wi-Fi, due at `now`: Wi-Fi put back where noface turned it
/// off, never where the reader did, and the sync asked once it's connected.
pub fn look_to_sync(a: *app.App, now: u64) void {
    assert(syncs);
    assert(a.sync_wait.looks.due(now));
    wifi_saver.restore(&a.wifi_note);
    a.wifi_pause.download_until(now + wifi_pause.connect_us_max);
    const connected = platform.status.wifi_connected() orelse !radio_read;
    switch (a.sync_wait.looked(connected, now, wifi_saver.check_us)) {
        .ask => ask_sync(a),
        .wait => {},
        .given_up => {
            a.downloads.sync_unconnected(os.boot_s());
            repair_noticed(a, now);
            log.info("sync: not asked, Wi-Fi didn't connect", .{});
        },
    }
    assert(!a.sync_wait.looks.due(now));
}

/// Asks for the device's sync and watches its downloads; a restart under way asks for one
/// after. The sync is dated before the watch begins, so the watch outlasts its time.
pub fn ask_sync(a: *app.App) void {
    assert(syncs);
    if (a.restart_look_us != null) {
        log.info("sync: to be asked once its services are restarted", .{});
        return;
    }
    if (!platform.cloud_sync.sync_now()) return;
    log.info("sync: asked", .{});
    const asked_s = os.boot_s();
    watch_downloads(a, os.now_us());
    a.downloads.sync_asked(&a.health, asked_s);
    assert(a.health_watch.next_look_us() != null);
}

/// A sync asked by the reader at `now`: at once with Wi-Fi connected, or once it is, waited
/// for as on a wake. Why not, if it can't be.
pub fn reader_sync(a: *app.App, now: u64) ?sync_repair.Refusal {
    assert(syncs);
    if (reach(a, now)) |refusal| return refusal;
    a.sync_wait.want(now);
    look_to_sync(a, now);
    assert(!a.sync_wait.looks.due(now));
    return null;
}

/// Restarts `what` of the device's sync services, as the reader asked at `now`, with Wi-Fi
/// or without, then a sync, which waits for it. Why not, if it can't be.
pub fn reader_restart(a: *app.App, what: sync_repair.What, now: u64) ?sync_repair.Refusal {
    if (a.restart_look_us != null) return .under_way;
    if (reach(a, now)) |refusal| return refusal;
    if (!begin_restart(a, what, .reader, now)) return .device_test;
    assert(a.restart_look_us != null);
    return null;
}

/// Whether what the reader asks at `now` may be done: null, noface's own pause of Wi-Fi
/// lifted, or why not. Only their own airplane mode is known to keep Wi-Fi from connecting.
fn reach(a: *app.App, now: u64) ?sync_repair.Refusal {
    assert(a.wifi_note.len > 0);
    assert(syncs);
    if (wifi_saver.airplane(&a.wifi_note) == .reader) return .airplane;
    lift_pause(a, now);
    return null;
}

/// Asks for book `e`, not here, for the reader at `now`: held till Wi-Fi is connected and
/// the sync services run, or, past the room for those held, asked as things are.
pub fn ask_download(a: *app.App, e: *const catalog.Entry, now: u64) void {
    assert(e.in_store());
    a.downloads.asked(&a.health, e, os.boot_s());
    if (!a.downloads_held.hold(e.key, e.kind)) return ask_store(a, e.key, e.kind);
    assert(a.downloads_held.count > 0);
    if (a.restart_look_us != null) {
        log.info("download: to be asked once the sync services are restarted", .{});
        return;
    }
    wait_for_downloads(a, now);
    look_to_downloads(a, now);
}

/// Wi-Fi waited for from `now`, for the downloads held, if there are any and the services
/// aren't being restarted, whose end has it waited for.
pub fn wait_for_downloads(a: *app.App, now: u64) void {
    if (a.downloads_held.count == 0) return;
    if (a.restart_look_us != null) return;
    a.download_wait.want(now);
    assert(a.download_wait.looks.due(now));
}

/// Looks at the downloads held, due at `now`: one asked of the store a look once Wi-Fi is
/// connected, as each keeps a touch waiting, or all given up on, each said not to have been asked.
pub fn look_to_downloads(a: *app.App, now: u64) void {
    assert(a.download_wait.looks.due(now));
    assert(a.downloads_held.count > 0);
    assert(a.restart_look_us == null);
    lift_pause(a, now);
    a.wifi_pause.download_until(now + wifi_pause.connect_us_max);
    const connected = platform.status.wifi_connected() orelse !radio_read;
    switch (a.download_wait.looked(connected, now, wifi_saver.check_us)) {
        .ask => {
            const book = a.downloads_held.next().?;
            ask_store(a, book.key.slice(), book.kind.slice());
            watch_downloads(a, now);
            wait_for_downloads(a, now);
        },
        .wait => {},
        .given_up => {
            while (a.downloads_held.next()) |book| {
                a.downloads.unconnected(book.key.slice(), os.boot_s());
            }
            log.info("download: not asked, Wi-Fi didn't connect", .{});
        },
    }
    if (a.downloads_held.count == 0) assert(!a.download_wait.looks.due(now));
}

/// The book named by `key` and `kind` asked of the store now, held till now or not: what
/// the device said of its download before is of one asked for before.
fn ask_store(a: *app.App, key: []const u8, kind: []const u8) void {
    assert(key.len > 0);
    platform.store.download(key, kind);
    a.downloads.sent(&a.health, key, os.boot_s());
}

/// The downloads held asked of the store now, as noface leaves: with no screen loop after
/// it, they can't wait any longer.
pub fn ask_held(a: *app.App) void {
    while (a.downloads_held.next()) |book| {
        ask_store(a, book.key.slice(), book.kind.slice());
    }
    assert(a.downloads_held.count == 0);
}

/// Watches downloads asked of the device at `now`, or still coming, for
/// `wifi_pause.download_watch_us`, and longer while a book is heard to be coming down.
pub fn watch_downloads(a: *app.App, now: u64) void {
    give_time(a, now, wifi_pause.download_watch_us);
    a.health.watched();
    assert(a.health_watch.due(now));
}

/// Gives the downloads `for_us` from `now`, or what's left of their time if that's longer:
/// Wi-Fi stays on, and how they do is looked at, the one never without the other.
fn give_time(a: *app.App, now: u64, for_us: u64) void {
    a.wifi_pause.download_until(now + for_us);
    a.health_watch.start(now, for_us);
    assert(a.health_watch.next_look_us() != null);
}

/// What noface's log says, once, as what's wrong with the device's downloads and syncs
/// changes: how each line starts.
pub const health_log: std.enums.EnumFieldStruct(sync_health.Problem, []const u8, null) = .{
    .none = "sync health: nothing wrong now",
    .sync_failing = "sync health: the last sync failed",
    .downloads_stuck = "sync health: downloads stuck",
};

/// Looks at how the device's downloads and syncs are doing, due at `now`. While a book is
/// coming down their time reaches past the next look, so Wi-Fi is never off before it's made.
pub fn look_at_downloads(a: *app.App, now: u64) void {
    const watch = &a.health_watch;
    const before = a.health.problem;
    const look = read_on(a);
    const past_next_look_us = 2 * platform.sync_health.look_us;
    if (a.health.book_coming(os.boot_s())) give_time(a, now, past_next_look_us);
    const last = watch.last(now);
    if (last) watch.* = .{} else watch.next(now, look_again_us(look));
    if (a.health.problem != before) log_health(a);
    assert(!watch.due(now));
    if (look == .caught_up) repair(a, now);
    heard_notice(a, look, now);
}

/// Tells the library's notice, after a look that came to `look`, where a restart has got to,
/// and what's wrong or that nothing is, known only once all the device has said is read.
fn heard_notice(a: *app.App, look: sync_health.Look, now: u64) void {
    if (look == .caught_up) assert(!a.health.unsettled);
    repair_noticed(a, now);
    if (look == .caught_up) a.sync_notice.heard(a.health.problem, now);
}

/// The same told where a restart of the sync services has got to at `now`, with the sync
/// after it: whenever that may have changed.
fn repair_noticed(a: *app.App, now: u64) void {
    const waiting = a.sync_wait.looks.next_look_us() != null;
    const syncing: sync_notice.Repair = if (waiting or a.health.sync_open()) .syncing else .none;
    const restarting = a.restart_look_us != null;
    if (restarting) assert(a.repairs.last.?.ended == null);
    a.sync_notice.repair_at(if (restarting) .restarting else syncing, now);
}

/// Looks at the same for a screen that asked for nothing (screens/sync_page.zig, library.zig):
/// only read, Wi-Fi left as it is and nothing restarted. Whether all of it is read.
pub fn look_unasked(a: *app.App) sync_health.Look {
    assert(syncs);
    const before = a.health.problem;
    const look = read_on(a);
    if (a.health.problem != before) log_health(a);
    if (look == .caught_up) assert(!a.health.unsettled);
    heard_notice(a, look, os.now_us());
    return look;
}

/// Takes in what the device has said since the last look, or a piece of it. With nothing
/// left to read or settle, a sync's time is over too.
fn read_on(a: *app.App) sync_health.Look {
    const look = platform.sync_health.look(&a.health_reader, &a.health);
    const now_s = os.boot_s();
    if (look != .behind and !a.health.unsettled) a.health.sync_waited(now_s);
    a.downloads.looked(&a.health, now_s);
    return look;
}

/// How long after a look that came to `look` the next is made.
fn look_again_us(look: sync_health.Look) u64 {
    comptime assert(platform.sync_health.behind_us > 0);
    comptime assert(platform.sync_health.behind_us <= platform.sync_health.look_us);
    return switch (look) {
        .caught_up, .unread => platform.sync_health.look_us,
        .behind => platform.sync_health.behind_us,
    };
}

/// Restarts the device's sync services at `now`, if what was just read of them calls for it
/// (model/sync_repair.zig) and Wi-Fi is connected.
fn repair(a: *app.App, now: u64) void {
    if (a.restart_look_us != null) return;
    const run = a.health.run orelse return;
    const boot_s = os.boot_s();
    const running_s = platform.sync_services.running_s(run);
    const cause = a.repairs.due(&a.health, running_s, boot_s) orelse return;
    if (!(platform.status.wifi_connected() orelse !radio_read)) return;
    _ = begin_restart(a, .all, cause, now);
}

/// Restarts `what` of the device's sync services for `cause` from `now`, the downloads held
/// waiting for its end. False, and nothing done, in device tests.
fn begin_restart(a: *app.App, what: sync_repair.What, cause: sync_repair.Cause, now: u64) bool {
    assert(syncs);
    assert(a.restart_look_us == null);
    if (!a.restart.begin(what)) return false;
    a.repairs.began(what, cause, os.boot_s());
    a.download_wait = .{};
    const said = switch (what) {
        .downloads => "the download service",
        .all => "the sync services",
    };
    log.info("sync repair: restarting {s}, {s}", .{ said, @tagName(cause) });
    a.restart_look_us = now;
    assert(a.repairs.last.?.ended == null);
    return true;
}

/// Looks at the restart under way, due at `now`. However it went, the downloads held
/// meanwhile are asked for once it's over, then a sync, Wi-Fi staying on for them.
pub fn look_at_restart(a: *app.App, now: u64) void {
    assert(now >= a.restart_look_us.?);
    assert(a.repairs.last != null);
    repair_noticed(a, now);
    a.wifi_pause.download_until(now + wifi_pause.connect_us_max);
    const ended = a.restart.look() orelse {
        a.restart_look_us = now + platform.sync_services.look_us;
        return;
    };
    a.restart_look_us = null;
    a.repairs.over(ended);
    const cause = a.repairs.last.?.cause;
    log.info("sync repair: over, {s}, for {s}", .{ @tagName(ended), @tagName(cause) });
    wait_for_downloads(a, now);
    a.sync_wait.want(now);
    assert(a.sync_wait.looks.due(now));
}

/// The line `health_log` starts for what's wrong now, with what's known of it.
fn log_health(a: *const app.App) void {
    const h = &a.health;
    switch (h.problem) {
        .none => log.info(health_log.none, .{}),
        .sync_failing => {
            const failed = h.sync.failed;
            const which = if (failed.asked_here) "" else ", not one noface asked for";
            log.info(health_log.sync_failing ++ ": {s}{s}", .{ @tagName(failed.reason), which });
        },
        .downloads_stuck => {
            const now = a.clock_now();
            const waiting = h.waiting_on_network(now.boot_s);
            const format = health_log.downloads_stuck ++ ": {s}; {d} book transfers waiting";
            assert(h.stuck != null);
            const said = .{ @tagName(h.stuck.?), waiting.count };
            const next_s = waiting.next_s orelse return log.info(format, said);
            var time: ["HH:MM".len]u8 = undefined;
            log.info(format ++ ", the next tried at {s}", said ++ .{now.format(&time, next_s)});
        },
    }
}

/// Going online for a card, a tick at a time: Wi-Fi asked for at the first, then
/// waited for, `wifi_pause.connect_us_max` at most; given back once, as the card ends.
pub const Going = struct {
    held: ?Held = null,
    connect_until: u64 = 0,

    pub const State = enum { airplane, waiting, connected, no_wifi };

    /// Where going online is at `now`. Where noface can't read the radio it's taken as
    /// connected: the fetch says plainly if it can't reach the site.
    pub fn poll(g: *Going, a: *app.App, now: u64) State {
        assert(now > 0);
        if (g.held == null) {
            assert(g.connect_until == 0);
            g.held = take(a) orelse return .airplane;
            g.connect_until = now + wifi_pause.connect_us_max;
        }
        assert(g.held != null);
        if (platform.status.wifi_connected() orelse !radio_read) return .connected;
        if (now >= g.connect_until) return .no_wifi;
        return .waiting;
    }

    /// What going online took given back, once: the second time there's nothing. The
    /// going made new, so a screen fetching again goes online again with it.
    pub fn give_back(g: *Going, a: *app.App) void {
        const held = g.held orelse return;
        assert(g.connect_until > 0);
        g.* = .{};
        give(a, held);
        assert(g.held == null);
    }
};

test "a sync a device test leaves unasked is neither watched nor waited for" {
    if (!syncs) return error.SkipZigTest;
    var path_buffer: [64]u8 = undefined;
    const switch_before = dry_run.at;
    defer dry_run.at = switch_before;
    dry_run.at = try test_paths.file_path(&path_buffer, "sync-unasked");
    try std.testing.expect(dry_run.set(true));
    defer os.remove(dry_run.at);
    var a: app.App = undefined;
    a.restart_look_us = null;
    a.wifi_pause = .{};
    a.health = .{};
    a.health_watch = .{};
    a.downloads = .{};
    ask_sync(&a);
    try std.testing.expect(!a.health.sync_open());
    try std.testing.expectEqual(null, a.health_watch.next_look_us());
}
