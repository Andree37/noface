//! The Kindle's warmth schedule, kept by powerd. Conforms to platform/contracts.zig
//! `WarmthSchedule`. While it's on, the warmth set has to move the schedule's own level
//! too (lights.zig).
const lipc = @import("lipc.zig");

/// The schedule on or off.
pub fn set(on: bool) void {
    lipc.set("com.lab126.powerd", "amberSchedEnable", if (on) 1 else 0);
}
