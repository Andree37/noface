//! The Kindle's radio switch: airplane mode, through the connection manager. Conforms to
//! platform/contracts.zig `Radio`. Airplane mode is the only switch the connection
//! manager doesn't undo: wifid's own "enable" springs back.
const lipc = @import("lipc.zig");

/// The connection manager's switch, 1 with the radio on: the status reads it too
/// (status.zig).
pub const service: [*:0]const u8 = "com.lab126.cmd";
pub const property: [*:0]const u8 = "wirelessEnable";

/// At boot, the connection manager gets this long to come up before the radio noface
/// left off is put back.
pub const ready_ms: u32 = 30_000;

/// Airplane mode cuts Bluetooth off with the radio.
pub const cuts_bluetooth: bool = true;

/// Whether airplane mode is on: null when the connection manager can't be asked.
pub fn off() ?bool {
    const value = lipc.get(service, property, lipc.deadline()) orelse return null;
    return value == 0;
}

/// Airplane mode on (`radio_off`) or off.
pub fn set_off(radio_off: bool) void {
    lipc.set(service, property, if (radio_off) 0 else 1);
}
