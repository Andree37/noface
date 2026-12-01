//! The Bluetooth of a device family that has no switch for it: conforms to
//! platform/contracts.zig `Bluetooth`. `on` says it's off, neutral, as whatever asks
//! (the Wi-Fi saver, the panel after a radio tap) may ask on any family with a radio.
//! `set` is reached only from the Bluetooth tile, which isn't offered: it panics.

/// None noface can see: off.
pub fn on() ?bool {
    return false;
}

/// Never reached: the Bluetooth tile isn't offered.
pub fn set(turn_on: bool) void {
    _ = turn_on;
    @panic("bluetooth not offered");
}
