//! The Kindle's radio switch: airplane mode, through the connection manager. Conforms to
//! platform/contracts.zig `Radio`. Airplane mode is the only switch the connection
//! manager doesn't undo: wifid's own "enable" springs back.
const lipc = @import("lipc.zig");

/// The connection manager's switch, 1 with the radio on.
const service = "com.lab126.cmd";
const property = "wirelessEnable";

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
