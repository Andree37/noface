//! The Kindle's own screens, paused while noface runs and always put back after.
//! Conforms to platform/contracts.zig `Home`.
//!
//! noface draws its own lock screen and owns the touch panel, so while it runs the
//! stock screensaver is unloaded, the status bar and dialogs (pillow) are switched
//! off, and the window manager (awesome) is stopped. `restore` undoes each and opens
//! the Kindle's home screen: the launcher calls it however noface ends, and its panic
//! handler calls it if the launcher itself crashes. The radio noface turned off is the
//! launcher's to put back, after this on purpose (src/launch.zig `put_back_once`):
//! these screens make the Kindle usable again, so they come back first.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.home);
const linux = std.os.linux;
const process = @import("../sys/process.zig");
const service = @import("../sys/service.zig");
const lipc = @import("lipc.zig");
const os = @import("../sys/os.zig");

const lipc_set: [*:0]const u8 = "/usr/bin/lipc-set-prop";
const xrefresh: [*:0]const u8 = "/usr/bin/xrefresh";
/// The Kindle's home screen, as its app manager opens it. Whatever app was in front when
/// noface started stays there under it: the library's script launcher, whose page is
/// blank, when noface was opened from the library.
const home_app: [*:0]const u8 = "app://com.lab126.booklet.home";
/// How long the stock screens take to draw themselves again once asked: about a second
/// on a Paperwhite 12, with room to spare.
const repaint_ms = 1500;

/// The watchers noface starts, of powerd and the volume manager, by their command lines
/// with the zero bytes between arguments read as spaces. lipc-wait-event splits its
/// event list in place, so the comma between events reads as a space too. Made from
/// what lipc.zig starts them with, so the two never drift. Stock has listeners of its
/// own that must keep running.
const watcher_signatures = [_][]const u8{
    signature_of(lipc.power_watched),
    signature_of(lipc.usb_watched),
};

fn signature_of(comptime w: lipc.Watched) []const u8 {
    comptime var events: [w.events.len]u8 = w.events[0..w.events.len].*;
    comptime std.mem.replaceScalar(u8, &events, ',', ' ');
    const spaced = events;
    return "-m " ++ w.publisher ++ " " ++ &spaced;
}

/// The quick panel's way back to them, as its tile names it.
pub const name: []const u8 = "Kindle";

/// Whether the stock screens are paused, so a crash knows to put them back.
var paused_now = false;
/// Whether `restore` is under way, so a crash inside it doesn't start it again.
var restoring = false;

/// Whether the stock screens are paused, by noface's launcher.
pub fn paused() bool {
    return paused_now;
}

/// Pauses the stock screens, so noface can take the screen and the touch panel.
pub fn pause() void {
    assert(!paused_now);
    assert(!restoring);
    paused_now = true;
    set("com.lab126.powerd", "preventScreenSaver", "0");
    set("com.lab126.blanket", "unload", "screensaver");
    set("com.lab126.pillow", "disableEnablePillow", "disable");
    _ = service.signal_named("awesome", .STOP);
}

/// Puts the stock screens back on the home screen, drawn whole and the panel flashed by
/// `flash` (the panel driver's, given by the launcher), and ends any watcher noface left
/// behind. Does nothing unless they're paused, nor again while it runs, however it's reached.
pub fn restore(flash: *const fn () void) void {
    if (!paused_now or restoring) return;
    restoring = true;
    assert(paused_now);
    _ = service.signal_named("awesome", .CONT);
    set("com.lab126.pillow", "disableEnablePillow", "enable");
    // Running mode may have held sleep off: the Kindle sleeps when idle again
    set("com.lab126.powerd", "preventScreenSaver", "0");
    set("com.lab126.blanket", "load", "screensaver");
    set("com.lab126.appmgrd", "start", home_app);
    // Only noface's own, in case noface died before ending them
    const stopped = service.each_named("lipc-wait-event", @as(u8, 0), stop_watcher);
    if (stopped > 0) log.info("restore: ended {d} watcher(s)", .{stopped});
    repaint(flash);
    paused_now = false;
    restoring = false;
    assert(!paused_now);
    assert(!restoring);
}

/// Has the stock screens draw themselves whole, then flashes the panel. Resumed, they
/// draw only what they think changed, over noface's last picture (all of it, after a
/// crash): the screen shows parts of both. `xrefresh` covers the screen and uncovers
/// it, so every window draws again, and the flash leaves no trace of noface's.
fn repaint(flash: *const fn () void) void {
    assert(restoring);
    assert(paused_now);
    const argv = [_:null]?[*:0]const u8{ xrefresh, "-display", ":0" };
    var out: [64]u8 = undefined;
    if (process.run(&argv, &out) == null) log.info("restore: xrefresh no answer", .{});
    os.sleep_ms(repaint_ms);
    flash();
}

fn stop_watcher(_: u8, pid: i32, cmdline: []const u8) void {
    assert(pid > 0);
    assert(restoring);
    if (!is_noface_watcher(cmdline)) return;
    _ = linux.kill(pid, .TERM); // Ignored: ended since it was found: nothing to stop
}

/// Whether a lipc-wait-event command line (arguments split by zero bytes) is one of
/// noface's watchers.
pub fn is_noface_watcher(cmdline: []const u8) bool {
    var spaced: [1024]u8 = undefined;
    const length = @min(cmdline.len, spaced.len);
    for (cmdline[0..length], spaced[0..length]) |c, *s| s.* = if (c == 0) ' ' else c;
    assert(length <= spaced.len);
    for (watcher_signatures) |signature| {
        assert(signature.len < spaced.len);
        if (std.mem.indexOf(u8, spaced[0..length], signature) != null) return true;
    }
    return false;
}

/// `lipc-set-prop service property value`. What it prints goes to the log: the
/// Kindle carries on either way, as it did when a script did this.
fn set(
    comptime service_name: [*:0]const u8,
    comptime property: [*:0]const u8,
    value: [*:0]const u8,
) void {
    comptime assert(std.mem.startsWith(u8, std.mem.span(service_name), "com.lab126."));
    assert(value[0] != 0);
    const argv = [_:null]?[*:0]const u8{ lipc_set, service_name, property, value };
    var out: [256]u8 = undefined;
    const printed = process.run(&argv, &out) orelse {
        const format = "lipc-set-prop {s} {s} {s}: no answer";
        log.info(format, .{ service_name, property, value });
        return;
    };
    assert(printed <= out.len);
    // What it answered, a line of the log: its own line's end is the log's
    const answer = std.mem.trimEnd(u8, out[0..printed], "\n");
    if (answer.len > 0) log.info("{s}", .{answer});
}

test "noface's own watchers are told from the Kindle's" {
    const power = "/usr/bin/lipc-wait-event\x00-m\x00com.lab126.powerd\x00goingToScreenSaver" ++
        "\x00outOfScreenSaver\x00charging\x00notCharging\x00";
    try std.testing.expect(is_noface_watcher(power));
    const usb = "/usr/bin/lipc-wait-event\x00-m\x00com.lab126.volumd\x00usbConfigured\x00";
    try std.testing.expect(is_noface_watcher(usb));
    const stock = "lipc-wait-event\x00-s\x000\x00com.lab126.powerd\x00goingToScreenSaver\x00";
    try std.testing.expect(!is_noface_watcher(stock));
}

/// What the tests count: every command run, and every flash.
const Counted = struct {
    var commands: u32 = 0;
    var flashes: u32 = 0;

    fn answer(_: *anyopaque, _: []const []const u8, _: []u8) ?u32 {
        commands += 1;
        return 0;
    }
    fn read(_: *anyopaque, _: []const u8, _: []u8) ?u32 {
        return null;
    }
    fn file(_: *anyopaque, _: []const u8) ?[:0]const u8 {
        return null;
    }
    fn list(_: *anyopaque, _: []const u8) []const []const u8 {
        return &.{};
    }
    fn spawned(_: *anyopaque, _: []const []const u8) ?u32 {
        commands += 1;
        return null; // Would keep running
    }
    fn flash() void {
        flashes += 1;
    }
};

/// Runs `restore` with every command counted, none run; how many there were.
fn restore_counted() u32 {
    assert(process.fake == null); // No other test's
    var context: u8 = 0;
    process.fake = .{
        .ctx = &context,
        .answer = Counted.answer,
        .read = Counted.read,
        .file = Counted.file,
        .list = Counted.list,
        .spawned = Counted.spawned,
    };
    defer process.fake = null;
    const before = Counted.commands + Counted.flashes;
    restore(Counted.flash);
    const after = Counted.commands + Counted.flashes;
    assert(after >= before);
    return after - before;
}

test "a restore before any pause does nothing" {
    assert(!paused_now);
    try std.testing.expectEqual(@as(u32, 0), restore_counted());
    try std.testing.expect(!paused());
}

test "a restore under way, as a crash inside it reaches it again, runs once" {
    // Paused, and restoring: the launcher's panic handler reached from inside `restore`
    paused_now = true;
    restoring = true;
    defer {
        paused_now = false;
        restoring = false;
    }
    try std.testing.expectEqual(@as(u32, 0), restore_counted());
    try std.testing.expect(paused()); // Left to the restore under way to finish
}
