//! Whether the Kindle is awake, as powerd says, and keeping it so: the one owner of the
//! question, asked by noface and by the launcher's watchdog (supervisor.zig) alike.
//! Conforms to platform/contracts.zig `Power`.
const std = @import("std");
const assert = std.debug.assert;
const process = @import("../sys/process.zig");
const power = @import("../model/power.zig");
const lipc = @import("lipc.zig");

const PowerState = power.PowerState;

/// The service that keeps the Kindle awake or lets it lock.
const powerd = "com.lab126.powerd";

/// What asks powerd whether the Kindle is awake: its answer is read by `state_of`.
pub const awake_argv: [*:null]const ?[*:0]const u8 = &[_:null]?[*:0]const u8{
    lipc.get_program, "-s", powerd, "state",
};

/// The state powerd names in `text`. Null for one not listed (a state at boot, or one
/// passing), and for no answer: unknown, which no caller takes as locked.
// Assertions: `text` is powerd's answer, outside data, of any length
pub fn state_of(text: []const u8) ?PowerState {
    if (std.mem.eql(u8, text, "active")) return .awake;
    const asleep = [_][]const u8{ "screenSaver", "readyToSuspend", "suspended" };
    for (asleep) |name| {
        if (std.mem.eql(u8, text, name)) return .asleep;
    }
    return null;
}

/// Whether the Kindle is awake or locked, as powerd says now. Null when it can't be
/// asked, or says something else.
pub fn state() ?PowerState {
    var buffer: [32]u8 = undefined;
    const length = process.run_until(awake_argv, &buffer, lipc.deadline()) orelse return null;
    assert(length <= buffer.len); // Read into `buffer`
    return state_of(std.mem.trim(u8, buffer[0..length], " \n"));
}

/// Keeps the Kindle awake, its screensaver and sleep held off, while running mode moves
/// on by itself; off again lets it sleep when idle, as usual.
pub fn hold_awake(on: bool) void {
    lipc.set(powerd, "preventScreenSaver", @intFromBool(on));
}

/// Nothing: powerd suspends the Kindle by itself once it has locked.
pub fn sleep() void {}

/// The power button, pressed once, as powerd hears it.
pub fn wake() void {
    lipc.set(powerd, "powerButton", 1);
}

/// Tells powerd the reader is active, so it doesn't lock while they read: noface holds
/// the touchscreen, so powerd never sees the touches itself. Asked from the input loop
/// (events.zig), so never waited for: its child, which the caller reaps.
pub fn tell_still_active() ?process.Child {
    var text: [lipc.value_bytes_max]u8 = undefined;
    const argv = lipc.set_command(&text, powerd, "touchScreenSaverTimeout", 1);
    return process.start(&argv);
}

test "powerd's states read as awake, locked, or unknown, which is never locked" {
    try std.testing.expectEqual(PowerState.awake, state_of("active").?);
    try std.testing.expectEqual(PowerState.asleep, state_of("screenSaver").?);
    try std.testing.expectEqual(PowerState.asleep, state_of("readyToSuspend").?);
    try std.testing.expectEqual(PowerState.asleep, state_of("suspended").?);
    try std.testing.expectEqual(null, state_of(""));
    try std.testing.expectEqual(null, state_of("activeX"));
    try std.testing.expect(awake_argv[0] == lipc.get_program);
}
