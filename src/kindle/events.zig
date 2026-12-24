//! What noface hears on a Kindle besides touches, and owes others while it waits:
//! powerd's lock, wake and charger news, a computer on USB, the power key, and a word
//! to powerd now and then. The Kindle's event sources, conforming to
//! platform/contracts.zig `Events`: `Sources` is the state, which the input owns
//! (input/input.zig `Input`) and reaches only through the verbs here.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.events);
const input = @import("../input/input.zig");
const inputs = @import("../sys/inputs.zig");
const evdev = @import("../sys/evdev.zig");
const device = @import("../model/device.zig");
const devices = @import("devices.zig");
const lipc = @import("lipc.zig");
const power = @import("power.zig");
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const process = @import("../sys/process.zig");
const Action = input.Action;
const Moment = input.Moment;
const Told = input.Told;
const InputEvent = evdev.InputEvent;
const failed = os.failed;
const now_us = os.now_us;
const ev_key = evdev.ev_key;
const key_power = evdev.key_power;
const ev = @import("../input/gestures.zig").ev;

const watcher_retry_ms = 5000;
/// Tell powerd about activity at most once a minute, and only just after a touch:
/// later the Kindle may already be locking, and powerd refuses the call then.
const activity_every_us = 60 * 1000 * 1000;
const activity_fresh_us = 5 * 1000 * 1000;
/// How long powerd waits, untold, before it locks the Kindle.
const powerd_lock_after_us = 10 * 60 * 1000 * 1000;

comptime {
    // A fresh touch is fresher than the last word to powerd can be old
    assert(activity_fresh_us < activity_every_us);
    // Told this often, powerd never locks the Kindle mid-book
    assert(activity_every_us < powerd_lock_after_us);
    assert(watcher_retry_ms > 0);
}

/// The Kindle's event sources: the power key, and the lipc-wait-event children whose
/// lines are powerd's events (lock, unlock, the charger) and the volume manager's (a
/// computer on USB), while they run.
pub const Sources = struct {
    power: i32, // The power key's device; -1 in a scenario
    power_watcher: ?process.Child = null,
    usb_watcher: ?process.Child = null,
    /// The last word to powerd that the reader is active, while it may still be running.
    powerd_nudge: ?process.Child = null,
    watcher_retry_us: u64 = 0, // When to restart a power-event watcher that died
    usb_retry_us: u64 = 0, // When to restart a USB watcher that died, or never started
    told_powerd_us: u64 = 0, // When powerd last heard the reader is active

    pub fn invariants(s: *const Sources) void {
        if (s.power_watcher) |w| assert(w.out >= 0);
        if (s.usb_watcher) |w| assert(w.out >= 0);
    }
};

/// The poll slots `poll_fds` fills: powerd's watcher, the USB watcher, the power key.
pub const slots: u32 = 3;

/// The lock screen, drawn again twice after the Kindle's own screensaver drew over it.
pub const lock_repaints: input.LockRepaints = .{
    .count = 2,
    .gap_us = 1500 * std.time.us_per_ms,
};

/// Input devices the Kindle's software adds that aren't the button: `devices.zig`.
pub const find_inputs = devices.find_inputs;

/// The touch panel's device file, as found, or the Paperwhite's when none is.
pub fn touch_path(buffer: *inputs.InputPath, found: inputs.Found) [:0]const u8 {
    const path = inputs.input_path(buffer, found.touch, device.input_fallback(device.target).touch);
    assert(path.len > 0);
    return path;
}

pub const OpenError = error{InputOpen};

/// The power key opened (as found, or the Paperwhite's), and the watchers started.
pub fn open(found: inputs.Found) OpenError!Sources {
    var buffer: inputs.InputPath = undefined;
    const fallback = device.input_fallback(device.target).power;
    const path = inputs.input_path(&buffer, found.power, fallback);
    log.info("input: power {s}", .{path});
    var s: Sources = .{ .power = try evdev.open_input(path) };
    assert(s.power >= 0);
    start_watcher(&s);
    start_usb_watcher(&s);
    s.invariants();
    return s;
}

/// Sources for a scenario: no power key, and no watcher, as none starts under the fake.
pub fn scripted() Sources {
    const s: Sources = .{ .power = -1 };
    s.invariants();
    return s;
}

/// Ends what `open` started: the last nudge to powerd, both watchers and what they
/// write into, and the power key.
pub fn release(s: *Sources) void {
    s.invariants();
    if (s.powerd_nudge) |nudge| process.stop(nudge.pid);
    for ([_]?process.Child{ s.power_watcher, s.usb_watcher }) |watcher| {
        const w = watcher orelse continue;
        // Ignored: A watcher already gone needs neither: both are only to leave no child behind
        _ = linux.kill(w.pid, linux.SIG.TERM);
        var status: i32 = 0;
        // Ignored: reaped, or gone already: noface is leaving either way
        _ = linux.waitpid(w.pid, &status, 0);
        _ = linux.close(w.out); // Ignored: only read, never written: nothing is lost
    }
    s.power_watcher = null;
    s.usb_watcher = null;
    if (s.power >= 0) _ = linux.close(s.power); // Ignored: as a watcher's, only read
    s.power = -1;
}

/// What to poll, in `slots` order: the watchers while they run, and the power key only
/// while locked with no watcher, as the way to unlock.
pub fn poll_fds(s: *const Sources, m: Moment, fds: []linux.pollfd) void {
    assert(fds.len == slots);
    const key_fd = if (m.locked and s.power_watcher == null) s.power else -1;
    if (key_fd >= 0) assert(m.locked); // Read only while locked, as the way back
    fds[0] = .{ .fd = fd_of(s.power_watcher), .events = linux.POLL.IN, .revents = 0 };
    fds[1] = .{ .fd = fd_of(s.usb_watcher), .events = linux.POLL.IN, .revents = 0 };
    fds[2] = .{ .fd = key_fd, .events = linux.POLL.IN, .revents = 0 };
}

/// How long a locked wait with nothing to tick lasts: until powerd says something, or,
/// with its watcher dead, until it's time to start another.
pub fn locked_wait_ms(s: *const Sources) i32 {
    const ms: i32 = if (s.power_watcher == null) watcher_retry_ms else -1;
    assert(ms == -1 or ms > 0);
    return ms;
}

/// After the wait, in order: the power key always drained, a dead power watcher
/// restarted (which may find the Kindle awake), the USB watcher restarted, then what
/// the USB watcher and powerd's said.
pub fn after_wait(s: *Sources, m: Moment) Told {
    if (from_power_key(s, m)) |action| return .one(action);
    if (restart_watcher_if_dead(s, m)) |action| return .one(action);
    restart_usb_watcher_if_dead(s);
    if (from_usb_watcher(s)) |action| return .one(action);
    return from_power_watcher(s, m.locked);
}

/// A watcher's pipe to poll, or -1, which poll passes over, when it isn't running.
fn fd_of(watcher: ?process.Child) i32 {
    const w = watcher orelse return -1;
    assert(w.out >= 0);
    return w.out;
}

/// Whether powerd's or USB's watcher has something to say, without waiting.
pub fn news_waiting(s: *const Sources) bool {
    var fds = [_]linux.pollfd{
        .{ .fd = fd_of(s.power_watcher), .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = fd_of(s.usb_watcher), .events = linux.POLL.IN, .revents = 0 },
    };
    const n = linux.poll(&fds, fds.len, 0);
    if (failed(n)) return false;
    assert(n <= fds.len);
    return n > 0;
}

/// Starts listening for a computer on USB, from the volume manager.
fn start_usb_watcher(s: *Sources) void {
    assert(s.usb_watcher == null);
    s.usb_watcher = lipc.watch_usb_events();
}

/// Starts listening for lock and unlock, and the charger, from powerd.
fn start_watcher(s: *Sources) void {
    // Only once the last one is gone: two would hear every event twice
    assert(s.power_watcher == null);
    s.power_watcher = lipc.watch_power_events();
}

/// What noface owes powerd while it waits: as touches are grabbed and powerd can't see
/// them, a word now and then so it doesn't lock the Kindle ten minutes into a book.
pub fn before_wait(s: *Sources, m: Moment) void {
    // What powerd heard of is a touch already made, on the same clock
    assert(s.told_powerd_us <= m.last_input_us);
    if (should_tell_powerd(m.locked, m.now_us, m.last_input_us, s.told_powerd_us)) {
        assert(!m.locked);
        s.told_powerd_us = m.last_input_us;
        nudge_powerd(s);
    }
}

/// A word to powerd, never waited for. One at a time: the last is reaped if it's done,
/// or ended if powerd still hasn't answered, so none pile up behind a slow one.
fn nudge_powerd(s: *Sources) void {
    if (s.powerd_nudge) |last| {
        if (process.exited(last.pid) == null) process.stop(last.pid);
        _ = linux.close(last.out); // Ignored: our end of its pipe, never read
    }
    s.powerd_nudge = power.tell_still_active();
}

/// The power key is powerd's to act on: it's read only so presses don't pile up,
/// except while locked with no watcher, when a press is the only way to wake.
fn from_power_key(s: *Sources, m: Moment) ?Action {
    var drained: [16]InputEvent = undefined;
    const got = linux.read(s.power, @ptrCast(&drained), @sizeOf(@TypeOf(drained)));
    if (failed(got) or !m.locked or s.power_watcher != null) return null;
    assert(got <= @sizeOf(@TypeOf(drained)));
    const events = drained[0 .. got / @sizeOf(InputEvent)];
    assert(events.len <= drained.len);
    return if (power_pressed(events)) .unlock else null;
}

/// The power watcher died: start another now and then. A wake-up while no one
/// listened is gone for good, so then powerd is asked instead.
fn restart_watcher_if_dead(s: *Sources, m: Moment) ?Action {
    if (s.power_watcher != null or now_us() < s.watcher_retry_us) return null;
    s.watcher_retry_us = now_us() + watcher_retry_ms * std.time.us_per_ms;
    start_watcher(s);
    log.info("power watcher restarted: {}", .{s.power_watcher != null});
    if (!m.locked) return null;
    // No answer: still locked as far as anyone knows, till powerd's next event reaches
    // the new watcher (there's no restart after this one to ask again)
    const state = power.state() orelse return null;
    return switch (state) {
        .awake => .unlock,
        .asleep => null,
    };
}

/// The USB watcher died, or never started: another now and then, so plugging into a
/// computer still hands the Kindle over to it.
fn restart_usb_watcher_if_dead(s: *Sources) void {
    if (s.usb_watcher != null or now_us() < s.usb_retry_us) return;
    s.usb_retry_us = now_us() + watcher_retry_ms * std.time.us_per_ms;
    start_usb_watcher(s);
    log.info("usb watcher restarted: {}", .{s.usb_watcher != null});
    assert(s.usb_retry_us > 0);
}

/// A computer setting up USB for files (not for a network, as SSH uses).
fn from_usb_watcher(s: *Sources) ?Action {
    const w = s.usb_watcher orelse return null;
    assert(w.out >= 0); // A running watcher's pipe
    var buffer: [512]u8 = undefined;
    const line = read_watcher(w.out, &buffer) orelse {
        // That watcher died; handing over to the computer is lost until a restart
        reap(&s.usb_watcher);
        log.info("usb watcher stopped", .{});
        return null;
    };
    assert(line.len <= buffer.len);
    if (std.mem.indexOf(u8, line, "usbConfigured") == null) return null;
    return if (lipc.usb_for_network()) null else .computer;
}

/// What powerd's watcher reads, as lipc.zig asks for it (`lipc.power_watched`).
pub const PowerEvent = enum { lock, unlock };
/// Its names as powerd says them.
const lock_name = "goingToScreenSaver";
const unlock_name = "outOfScreenSaver";

/// The newest power event in what was read: where the Kindle ended up.
pub fn last_power_event(line: []const u8) ?PowerEvent {
    const lock = std.mem.lastIndexOf(u8, line, lock_name);
    const unlock = std.mem.lastIndexOf(u8, line, unlock_name);
    if (unlock) |unlock_at| {
        assert(unlock_at < line.len);
        // The two names can't overlap, so they never start at the same place
        if (lock) |lock_at| assert(lock_at != unlock_at);
        if (lock == null or unlock_at > lock.?) return .unlock;
    }
    return if (lock != null) .lock else null;
}

/// Whether powerd said a charger came or went: "charging" or "notCharging".
pub fn charger_changed(line: []const u8) bool {
    const charging = std.mem.indexOf(u8, line, "charging") != null;
    const not_charging = std.mem.indexOf(u8, line, "Charging") != null;
    return charging or not_charging;
}

/// Locking, waking, and a charger coming or going, from powerd, with noface `locked`
/// or not as it reads them (`power_told`).
fn from_power_watcher(s: *Sources, locked: bool) Told {
    const w = s.power_watcher orelse return .none;
    assert(w.out >= 0); // A running watcher's pipe
    var buffer: [512]u8 = undefined;
    const line = read_watcher(w.out, &buffer) orelse {
        power_watcher_died(s);
        return .none;
    };
    assert(line.len <= buffer.len);
    return power_told(line, locked);
}

/// Everything powerd's `line` says, for noface `locked` or not as it reads it: a
/// charger come or gone first, heard by the screen in front before a lock covers it;
/// then the lock or wake it ended on (`last_power_event`), after the other when the
/// line has it and noface isn't there already: a lock and its wake in one read, awake,
/// or a wake and a lock again, locked. A wake alone, heard awake, is told alone: its
/// lock went unheard, and the screen in front puts right what the device's own
/// screensaver drew (lock.zig `woke_unseen`).
fn power_told(line: []const u8, locked: bool) Told {
    var told: Told = .none;
    if (charger_changed(line)) told.add(.charger);
    const last = last_power_event(line) orelse return told;
    switch (last) {
        .unlock => {
            if (!locked and std.mem.indexOf(u8, line, lock_name) != null) told.add(.lock);
            told.add(.unlock);
        },
        .lock => {
            if (locked and std.mem.indexOf(u8, line, unlock_name) != null) told.add(.unlock);
            told.add(.lock);
        },
    }
    assert(told.count > 0);
    assert(told.said()[told.count - 1] == if (last == .lock) Action.lock else Action.unlock);
    return told;
}

/// Without closing it, the dead pipe would wake every wait at once, forever.
fn power_watcher_died(s: *Sources) void {
    assert(s.power_watcher != null);
    reap(&s.power_watcher);
    s.watcher_retry_us = now_us() + watcher_retry_ms * 1000;
}

/// A watcher that died: its pipe closed, which frees the number (it's dead already),
/// and it reaped. Only the watcher: any other child (a download, a lipc command) is
/// waited for by whoever started it, which would otherwise find it gone. Its pipe
/// closes as it dies, before it can be waited for: a wait that doesn't block can come
/// too soon and leave it a zombie, so it's stopped and waited for, which is at once.
fn reap(watcher: *?process.Child) void {
    const w = watcher.* orelse return;
    assert(w.pid > 0);
    _ = linux.close(w.out); // Ignored: dead already: closing only frees the number
    process.stop(w.pid);
    watcher.* = null;
}

/// Tell powerd about activity at most once a minute, and only just after a touch:
/// later the Kindle may already be locking, and powerd refuses the call then.
pub fn should_tell_powerd(locked: bool, now: u64, last_touch: u64, last_told: u64) bool {
    // All three are times on the monotonic clock, taken in this order
    assert(last_told <= last_touch);
    assert(last_touch <= now);
    if (locked) return false;
    if (now -| last_touch >= activity_fresh_us) return false;
    return last_touch > last_told + activity_every_us;
}

/// True when the events include the power key going down.
pub fn power_pressed(events: []const InputEvent) bool {
    for (events) |event| {
        if (event.kind == ev_key and event.code == key_power and event.value == 1) return true;
    }
    return false;
}

/// A line from a lipc watcher's pipe, or null when it has closed (the watcher died).
/// Nothing waiting gives an empty line.
pub fn read_watcher(fd: i32, buffer: []u8) ?[]const u8 {
    assert(fd >= 0);
    assert(buffer.len > 0);
    const got = linux.read(fd, buffer.ptr, buffer.len);
    if (got == 0) return null;
    if (failed(got)) return "";
    assert(got <= buffer.len);
    return buffer[0..got];
}

test "only a power key press counts" {
    try std.testing.expect(power_pressed(&.{ ev(0, 0, 0), ev(ev_key, key_power, 1) }));
    try std.testing.expect(!power_pressed(&.{ev(ev_key, key_power, 0)})); // Release
    try std.testing.expect(!power_pressed(&.{ev(ev_key, 30, 1)}));
    try std.testing.expect(!power_pressed(&.{}));
}

test "powerd hears about touches only while they're fresh" {
    const min = 60 * 1000 * 1000;
    try std.testing.expect(should_tell_powerd(false, 10 * min, 10 * min - 1000, 8 * min));
    // A touch a minute old
    try std.testing.expect(!should_tell_powerd(false, 10 * min, 9 * min, 7 * min));
    // Told just now
    try std.testing.expect(!should_tell_powerd(false, 10 * min, 10 * min, 10 * min - 1000));
    try std.testing.expect(!should_tell_powerd(true, 10 * min, 10 * min, 0)); // Locked
}

test "every lock, wake and charger a read says is told, from where noface is" {
    const T = struct {
        fn expect(line: []const u8, locked: bool, want: []const Action) !void {
            const told = power_told(line, locked);
            try std.testing.expectEqualSlices(Action, want, told.said());
        }
    };
    // A lock and its wake in one read: both, so the lock screen comes and goes
    try T.expect("goingToScreenSaver\noutOfScreenSaver\n", false, &.{ .lock, .unlock });
    // A charger with a lock: neither dropped, the charger first
    try T.expect("charging\ngoingToScreenSaver\n", false, &.{ .charger, .lock });
    // A wake heard awake, its lock unheard: the wake alone, for the screen in front
    try T.expect("outOfScreenSaver\n", false, &.{.unlock});
    try T.expect("outOfScreenSaver\n", true, &.{.unlock});
    // Woken and locked again in one read, under the lock screen: both
    try T.expect("outOfScreenSaver\ngoingToScreenSaver\n", true, &.{ .unlock, .lock });
    try T.expect("goingToScreenSaver\n", true, &.{.lock});
    try T.expect("notCharging\n", true, &.{.charger});
    try T.expect("something else\n", false, &.{});
}

test "the newest power event wins" {
    const lock = "goingToScreenSaver\n";
    const both = "goingToScreenSaver\noutOfScreenSaver\n";
    const both_reversed = "outOfScreenSaver\ngoingToScreenSaver\n";
    try std.testing.expectEqual(PowerEvent.lock, last_power_event(lock).?);
    try std.testing.expectEqual(PowerEvent.unlock, last_power_event(both).?);
    try std.testing.expectEqual(PowerEvent.lock, last_power_event(both_reversed).?);
    try std.testing.expect(last_power_event("something else\n") == null);
}
