//! The Bluetooth of a device family that has no switch for it (platform/contracts.zig
//! `Bluetooth`). `on` is neutral, as whatever asks (the Wi-Fi saver, the panel after a radio
//! tap) may on any family with a radio.

/// None noface can see: off.
pub fn on() ?bool {
    return false;
}

/// Never reached: the Bluetooth tile isn't offered.
pub fn set(turn_on: bool) void {
    _ = turn_on;
    @panic("bluetooth not offered");
}
