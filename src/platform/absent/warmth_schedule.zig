//! The warmth schedule of a device family, or a model, that has none (platform/contracts.zig
//! `WarmthSchedule`).

/// Never reached: the schedule's switch isn't offered.
pub fn set(on: bool) void {
    _ = on;
    @panic("warmth_schedule not offered");
}
