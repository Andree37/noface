//! The Kindle's Bluetooth, through its daemon, btfd. Conforms to platform/contracts.zig
//! `Bluetooth`.
const std = @import("std");
const assert = std.debug.assert;
const lipc = @import("lipc.zig");

/// The Bluetooth daemon's service, which the status reads too (status.zig).
pub const service: [*:0]const u8 = "com.lab126.btfd";

/// Null when btfd can't be asked. Its state is 0 off, 1 on, 2 connected.
pub fn on() ?bool {
    const value = lipc.get(service, "BTstate", lipc.deadline()) orelse return null;
    return value != 0;
}

/// The Bluetooth daemon takes "<on>:<mode>": mode 2 is the user's own switch, which it
/// remembers across reboots; mode 1 belongs to VoiceView, and others are refused.
pub fn set(turn_on: bool) void {
    comptime assert(std.mem.startsWith(u8, std.mem.span(service), lipc.service_prefix));
    const value: [*:0]const u8 = if (turn_on) "1:2" else "0:2";
    lipc.tell(&.{ lipc.set_program, "-s", service, "BTenable", value });
}
