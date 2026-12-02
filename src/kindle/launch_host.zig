//! How the launcher (src/launch.zig) starts noface on the Kindle: its wait, and
//! Amazon's jobman ended first. Conforms to platform/contracts.zig `Launch`.
const service = @import("../sys/service.zig");

/// From the search bar, KPM repaints the stock screen about 2 s after launching:
/// noface starts after that, so it isn't drawn over.
pub const start_wait_ms: u32 = 2_000;

/// Ends Amazon's jobman, which competes for the screen.
pub fn before_start() void {
    _ = service.signal_named("jobman", .TERM);
}
