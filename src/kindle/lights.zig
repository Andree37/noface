//! The Kindle's front light and its warmth, set through powerd. Conforms to
//! platform/contracts.zig `Lights`.
const lipc = @import("lipc.zig");

/// The service that keeps the lights.
const powerd = "com.lab126.powerd";

pub fn set_brightness(level: u32) void {
    lipc.set(powerd, "flIntensity", level);
}

/// With the schedule on, its own level has to move too or it would snap back: after
/// the level itself, always.
pub fn set_warmth(level: u32, scheduled: bool) void {
    lipc.set(powerd, "currentAmberLevel", level);
    if (scheduled) lipc.set(powerd, "schedAmberLevel", level);
}
