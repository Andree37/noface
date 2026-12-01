//! The pretend reader's front light, set through its control program. It has no
//! warmth (model/device.zig), so `set_warmth` is never asked of it. Conforms to
//! platform/contracts.zig `Lights`.
const control = @import("control.zig");

/// `pretend-ctl light <level>`.
pub fn set_brightness(level: u32) void {
    control.send("light", level);
}

/// `pretend-ctl warmth <level>`: none of its models has warmth to set, and none asks.
pub fn set_warmth(level: u32, scheduled: bool) void {
    _ = scheduled; // No schedule keeps a level of its own
    control.send("warmth", level);
}
