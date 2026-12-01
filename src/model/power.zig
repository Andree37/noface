//! Whether the device is awake, as its own software says: the one question noface and
//! its launcher's watchdog ask of it (platform/contracts.zig `Power`).
pub const PowerState = enum {
    awake,
    /// Locked: its lock screen up, or the device going to sleep, or asleep, under it.
    asleep,
};
