//! How the launcher (src/launch.zig) starts noface on the Kindle: its waits, and
//! Amazon's jobman ended first. Conforms to platform/contracts.zig `Launch`.
const service = @import("../sys/service.zig");

/// From the search bar, KPM repaints the stock screen about 2 s after launching:
/// noface starts after that, so it isn't drawn over.
pub const start_wait_ms: u32 = 2_000;
/// At boot, the Kindle's home gets a moment to finish drawing before noface opens over it.
pub const boot_wait_ms: u32 = 20_000;
/// At boot, the connection manager gets this long to come up before Wi-Fi is put back.
pub const radio_ready_ms: u32 = 30_000;

/// Ends Amazon's jobman, which competes for the screen.
pub fn before_start() void {
    _ = service.signal_named("jobman", .TERM);
}
