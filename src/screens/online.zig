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
const sync_repair = @import("../model/sync_repair.zig");
const sync_notice = @import("../model/sync_notice.zig");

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

/// Noface's own pause of Wi-Fi lifted at `now` for something the reader asked for in a book
/// (a sync, a download, a restart), if it's on: kept off while Wi-Fi connects, then for as
/// long as what was asked is given (`Pause.download_until`), and then made again. Only the
/// reader's own tap on the Wi-Fi tile, or airplane mode's, keeps it off for the book.
fn lift_pause(a: *app.App, now: u64) void {
    assert(a.wifi_note.len > 0);
    assert(now > 0);
    if (!wifi_saver.marked(&a.wifi_note)) return;
    wifi_saver.restore(&a.wifi_note);
    a.wifi_pause.resume_soon(now);
    a.wifi_pause.download_until(now + wifi_pause.connect_us_max);
}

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
    a.wifi_pause.download_until(now + wifi_pause.connect_us_max); // Till it's asked
    const connected = platform.status.wifi_connected() orelse !radio_read;
    switch (a.sync_wait.looked(connected, now, wifi_saver.check_us)) {
        .ask => ask_sync(a),
        .wait => {},
        .given_up => {
            a.downloads.sync_unconnected(os.boot_s());
            repair_noticed(a, now); // A restart's sync is over so, too
            log.info("sync: not asked, Wi-Fi didn't connect", .{});
        },
    }
    assert(!a.sync_wait.looks.due(now)); // Looked at again later, if at all
}

/// The device's sync asked for now, and its downloads watched. While its services are
/// being restarted it isn't: one is asked for after (`look_at_restart`), which this one
/// then is. Every sync is asked here but the one as noface leaves, which can't wait
/// (screens/reader.zig `finish_leaving`).
pub fn ask_sync(a: *app.App) void {
    assert(syncs);
    if (a.restart_look_us != null) {
        log.info("sync: to be asked once its services are restarted", .{});
        return;
    }
    platform.cloud_sync.sync_now();
    log.info("sync: asked", .{});
    // Dated before the watch begins, as asking takes a while, so that the watch's last look
    // is never before the sync's time is over (`Health.sync_waited`)
    const now_s = os.boot_s();
    watch_downloads(a, os.now_us());
    a.health.sync_asked(now_s);
    a.downloads.sync_asked(now_s);
    assert(a.health_watch.next_look_us() != null); // How it ends is heard
}

/// A sync asked by the reader at `now`, by the quick panel's tile (screens/panel.zig) or on
/// the page of syncs and downloads (screens/sync_page.zig): at once with Wi-Fi connected,
/// else once it is, waited for as on a wake, whoever turned it on, and if it never does,
/// said not to have been asked for (`look_to_sync`). Why not, if it can't be.
pub fn reader_sync(a: *app.App, now: u64) ?sync_repair.Refusal {
    assert(syncs); // The tile and the page are offered only with one
    if (reach(a, now)) |refusal| return refusal;
    a.sync_wait.want(now);
    look_to_sync(a, now);
    assert(!a.sync_wait.looks.due(now)); // Asked, or waited for
    return null;
}

/// `what` of the device's sync services restarted, as the reader asked at `now` from the
/// same page, then a sync, as after noface's own (`look_at_restart`): with Wi-Fi or without,
/// as it needs none, the sync after it waiting for that. Why not, if it can't be.
pub fn reader_restart(a: *app.App, what: sync_repair.What, now: u64) ?sync_repair.Refusal {
    if (a.restart_look_us != null) return .under_way; // Never two at once
    if (reach(a, now)) |refusal| return refusal;
    if (!begin_restart(a, what, .reader, now)) return .device_test;
    assert(a.restart_look_us != null);
    return null;
}

/// Whether what the reader asks at `now` may be done: null, noface's own pause lifted if
/// Wi-Fi is off by it (`lift_pause`); or why not. Only their own airplane mode is known at
/// once to keep Wi-Fi from connecting.
fn reach(a: *app.App, now: u64) ?sync_repair.Refusal {
    assert(a.wifi_note.len > 0);
    assert(syncs); // What's asked needs one
    if (wifi_saver.airplane(&a.wifi_note) == .reader) return .airplane;
    lift_pause(a, now);
    return null;
}

/// Book `e`, not here, asked for by the reader at `now`: the store asked by the names its
/// catalog has for it once it can be, at once with Wi-Fi connected and the services that
/// bring it running. Held till then: while they're being restarted (`look_at_restart`), and
/// for Wi-Fi, noface's own pause of it lifted (`look_to_downloads`). The one way any
/// download is asked for. With more held than there's room for, asked as things are.
pub fn ask_download(a: *app.App, e: *const catalog.Entry, now: u64) void {
    assert(e.in_store()); // Only a book with a key is offered it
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

/// The downloads held, looked at `now` as it's due, as a sync waiting for Wi-Fi is
/// (`look_to_sync`): asked of the store once it's connected, one a look, as each keeps a
/// touch waiting, and given their time, Wi-Fi staying on for them; or given up on, each
/// then said not to have been asked for. Noface's own pause, lifted for them, is made again
/// after, however it went, unless the reader has taken charge of Wi-Fi in this book.
pub fn look_to_downloads(a: *app.App, now: u64) void {
    assert(a.download_wait.looks.due(now));
    assert(a.downloads_held.count > 0);
    assert(a.restart_look_us == null); // Held for its end (`begin_restart`)
    lift_pause(a, now);
    a.wifi_pause.download_until(now + wifi_pause.connect_us_max);
    const connected = platform.status.wifi_connected() orelse !radio_read;
    switch (a.download_wait.looked(connected, now, wifi_saver.check_us)) {
        .ask => {
            const book = a.downloads_held.next().?; // One at least, as asserted
            ask_store(a, book.key.slice(), book.kind.slice());
            watch_downloads(a, now);
            wait_for_downloads(a, now); // The next, if there's one, at the loop's next turn
        },
        .wait => {},
        .given_up => {
            // Bounded: each pass takes one of those held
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
    // Bounded: each pass takes one of those held
    while (a.downloads_held.next()) |book| {
        ask_store(a, book.key.slice(), book.kind.slice());
    }
    assert(a.downloads_held.count == 0);
}

/// Downloads asked of the device at `now`, or still coming: given their time
/// (`wifi_pause.download_watch_us`), and longer while a book is heard to be coming down
/// (`look_at_downloads`).
pub fn watch_downloads(a: *app.App, now: u64) void {
    give_time(a, now, wifi_pause.download_watch_us);
    a.health.watched();
    assert(a.health_watch.due(now));
}

/// The downloads given `for_us` from `now`, or what's left of their time if that's longer:
/// Wi-Fi stays on for them, even in a book, and how they do is looked at by the screen loop
/// meanwhile, the one never without the other.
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

/// How the device's downloads and syncs are doing, looked at `now` as it's due, by the
/// screen loop (screens/screen.zig `Stack.look`): what the device has said since
/// the last look taken in, sooner again while there's more to read, and a change in
/// what's wrong said in the log, never with a book's name. While a book is still coming
/// down their time goes on, a look at a time, whoever asked for it: till it lands, fails or
/// isn't heard of any more (`Health.book_coming`). What's left to read as the
/// watch ends is read in the next. Once all of it is read, the services behind them are
/// restarted if that's called for (`repair`).
pub fn look_at_downloads(a: *app.App, now: u64) void {
    const watch = &a.health_watch;
    const before = a.health.problem;
    const look = read_on(a);
    // To the look after the next, so that Wi-Fi is never off before the next is made
    const looks_us = 2 * platform.sync_health.look_us;
    if (a.health.book_coming(os.boot_s())) give_time(a, now, looks_us);
    const last = watch.last(now);
    if (last) watch.* = .{} else watch.next(now, look_again_us(look));
    if (a.health.problem != before) log_health(a);
    assert(!watch.due(now)); // Looked at again later, if at all
    if (look == .caught_up) repair(a, now);
    heard_notice(a, look, now);
}

/// The library's notice (model/sync_notice.zig) told at `now` what's wrong, and where a
/// restart has got to, after a look that came to `look`: what's wrong, or that nothing is,
/// only once all the device has said is read, as one that read nothing, or not all, doesn't
/// know it.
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
    if (restarting) assert(a.repairs.last.?.ended == null); // Noted as it began
    a.sync_notice.repair_at(if (restarting) .restarting else syncing, now);
}

/// The same looked at for a screen that asked for nothing: the page of syncs and downloads
/// while it's open (screens/sync_page.zig), and the library while something is wrong
/// (screens/library.zig `Browser.look_at_health`). No more than read: Wi-Fi left as it is
/// and nothing restarted for it, as the reader on the page can. Whether all of it is read.
pub fn look_unasked(a: *app.App) sync_health.Look {
    assert(syncs); // Only with one is there a page, or anything wrong
    const before = a.health.problem;
    const look = read_on(a);
    if (a.health.problem != before) log_health(a);
    if (look == .caught_up) assert(!a.health.unsettled); // Settled as it's all read
    heard_notice(a, look, os.now_us());
    return look;
}

/// What the device has said since the last look, or a piece of it, taken in.
fn read_on(a: *app.App) sync_health.Look {
    const look = platform.sync_health.look(&a.health_reader, &a.health);
    const now_s = os.boot_s();
    // With nothing there to read, and nothing heard left unsettled, a sync's time is over too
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
    _ = begin_restart(a, .all, cause, now);
}

/// `what` of the device's sync services restarted for `cause` from `now`, looked at by the
/// screen loop from then (`look_at_restart`): the one way any is, whoever asks. False, and
/// nothing done, in device tests.
fn begin_restart(a: *app.App, what: sync_repair.What, cause: sync_repair.Cause, now: u64) bool {
    assert(syncs); // A family with services to restart has a sync (platform.zig)
    assert(a.restart_look_us == null); // One at a time
    if (!a.restart.begin(what)) return false;
    a.repairs.began(what, cause, os.boot_s());
    a.download_wait = .{}; // Those held wait for its end now, which has Wi-Fi waited for anew
    const said = switch (what) {
        .downloads => "the download service",
        .all => "the sync services",
    };
    log.info("sync repair: restarting {s}, {s}", .{ said, @tagName(cause) });
    a.restart_look_us = now;
    assert(a.repairs.last.?.ended == null); // Under way
    return true;
}

/// The restart under way looked at `now` as it's due, by the screen loop
/// (screens/screen.zig `Stack.look`): not while the device is locked, whose wake goes on
/// with it. However it went, the downloads held meanwhile are asked for once it's over, then
/// a sync, each once Wi-Fi is seen connected (`look_to_downloads`, `look_to_sync`). Wi-Fi
/// stays on for it all.
pub fn look_at_restart(a: *app.App, now: u64) void {
    assert(now >= a.restart_look_us.?); // Due
    assert(a.repairs.last != null); // Noted as it began
    repair_noticed(a, now); // Under way still: its sync's time counts from the last of these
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
