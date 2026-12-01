//! The warmth schedule of a device family, or a model, that has none: conforms to
//! platform/contracts.zig `WarmthSchedule`. `set` is reached only from the panel's
//! schedule switch, which isn't offered: it panics, never reached.

/// Never reached: the schedule's switch isn't offered.
pub fn set(on: bool) void {
    _ = on;
    @panic("warmth_schedule not offered");
}
