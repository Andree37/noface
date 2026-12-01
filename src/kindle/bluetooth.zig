//! The Kindle's Bluetooth, through its daemon, btfd. Conforms to platform/contracts.zig
//! `Bluetooth`.
const std = @import("std");
const assert = std.debug.assert;
const lipc = @import("lipc.zig");
const process = @import("../sys/process.zig");

/// The Bluetooth daemon's service, which the status reads too (status.zig).
pub const service: [*:0]const u8 = "com.lab126.btfd";

/// Null when btfd can't be asked. Its state is 0 off, 1 on, 2 connected.
pub fn on() ?bool {
    const value = lipc.get(service, "BTstate", lipc.deadline()) orelse return null;
    return value != 0;
}

/// The Bluetooth daemon takes "<on>:<mode>". Mode 2 is the user's own switch, which
/// it remembers across reboots; mode 1 belongs to VoiceView, and other modes are refused.
// Assertions: it asks the daemon, whose answer is read back by `on`, outside data.
pub fn set(turn_on: bool) void {
    comptime assert(std.mem.startsWith(u8, std.mem.span(service), lipc.service_prefix));
    const value: [*:0]const u8 = if (turn_on) "1:2" else "0:2";
    const argv = [_:null]?[*:0]const u8{ lipc.set_program, "-s", service, "BTenable", value };
    var buffer: [32]u8 = undefined;
    // Ignored: whether it took is read back with `on`, as the panel does
    _ = process.run_until(&argv, &buffer, lipc.deadline());
}
