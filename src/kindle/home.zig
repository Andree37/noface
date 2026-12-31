//! The Kindle's own screens, paused while noface runs, as it draws its own lock screen and
//! owns the touch panel, and always put back after (platform/contracts.zig `Home`): by the
//! launcher however noface ends, and by its panic handler. They come back before the radio
//! does (src/launch.zig `put_back_once`), as they make the Kindle usable again.
const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.home);
const process = @import("../sys/process.zig");
const service = @import("../sys/service.zig");
const lipc = @import("lipc.zig");
const os = @import("../sys/os.zig");

const lipc_set: [*:0]const u8 = "/usr/bin/lipc-set-prop";
const xrefresh: [*:0]const u8 = "/usr/bin/xrefresh";
/// The Kindle's home screen, as its app manager opens it. Whatever app was in front when
/// noface started stays there under it, as the library's script launcher, a blank page.
const home_app: [*:0]const u8 = "app://com.lab126.booklet.home";
/// How long the stock screens take to draw themselves again once asked: about a second on a
/// Paperwhite 12, with room to spare.
const repaint_ms = 1500;

/// The watchers noface starts, as their command lines read with spaces between arguments,
/// told from stock's own listeners, which must keep running.
const watcher_signatures = [_][]const u8{
    signature_of(lipc.power_watched),
    signature_of(lipc.usb_watched),
};

/// A watcher's command line past its program: lipc-wait-event splits its event list in place,
/// so the comma between events reads as a space too.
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
    let_it_sleep();
    set("com.lab126.blanket", "unload", "screensaver");
    set("com.lab126.pillow", "disableEnablePillow", "disable");
    _ = service.signal_named("awesome", .STOP);
}

/// Puts the stock screens back on the home screen, drawn whole and the panel flashed by
/// `flash`, once: nothing when they aren't paused, or reached again from inside itself.
pub fn restore(flash: *const fn () void) void {
    if (!paused_now or restoring) return;
    restoring = true;
    assert(paused_now);
    _ = service.signal_named("awesome", .CONT);
    set("com.lab126.pillow", "disableEnablePillow", "enable");
    let_it_sleep();
    set("com.lab126.blanket", "load", "screensaver");
    set("com.lab126.appmgrd", "start", home_app);
    const left_behind = service.each_named("lipc-wait-event", @as(u8, 0), stop_watcher);
    if (left_behind > 0) log.info("restore: ended {d} watcher(s)", .{left_behind});
    repaint(flash);
    paused_now = false;
    restoring = false;
    assert(!paused_now);
    assert(!restoring);
}

/// Lets the Kindle sleep when idle, as running mode may have been holding it awake.
fn let_it_sleep() void {
    set("com.lab126.powerd", "preventScreenSaver", "0");
}

/// Has the stock screens draw themselves whole, then flashes the panel. Resumed, they draw
/// only what they think changed; `xrefresh` covers and uncovers the screen, so all draw.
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
    process.signal(pid, .TERM);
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

/// `lipc-set-prop service property value`. What it prints goes to the log.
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
        const keeps_running = null;
        return keeps_running;
    }
    fn flash() void {
        flashes += 1;
    }
};

/// Runs `restore` with every command counted, none run; how many there were.
fn restore_counted() u32 {
    assert(process.fake == null);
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

test "a restore reached again from inside itself, as by a crash there, is left to finish" {
    paused_now = true;
    restoring = true;
    defer {
        paused_now = false;
        restoring = false;
    }
    try std.testing.expectEqual(@as(u32, 0), restore_counted());
    try std.testing.expect(paused());
}
