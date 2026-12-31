//! The radio switch of a device family that has none noface may turn (platform/contracts.zig
//! `Radio`). The panel's airplane and Wi-Fi tiles aren't offered, and the Wi-Fi saver is the
//! stand-in platform/absent/wifi_saver.zig.

/// Turning nothing off cuts nothing.
pub const cuts_bluetooth: bool = false;

/// No radio's manager to wait for: the saver has no radio of noface's to put back.
pub const ready_ms: u32 = 0;

/// Never reached: no tile or saver asks.
pub fn off() ?bool {
    @panic("radio not offered");
}

/// Never reached: no tile or saver asks.
pub fn set_off(radio_off: bool) void {
    _ = radio_off;
    @panic("radio not offered");
}
