//! The home of a device family whose own screens noface doesn't hand back to
//! (platform/contracts.zig `Home`): neutral, as the launcher reaches every verb however
//! noface starts and ends, and its panic handler on any crash.

/// No way out to name, so the quick panel shows none (model/offers.zig `home_name`).
pub const name: []const u8 = "";

/// Nothing to pause.
pub fn pause() void {}

/// Nothing paused to put back.
pub fn restore(flash: *const fn () void) void {
    _ = flash;
}

/// Never paused.
pub fn paused() bool {
    return false;
}
