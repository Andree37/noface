//! The home of a device family whose own screens noface doesn't hand back to: conforms
//! to platform/contracts.zig `Home`. Every verb is neutral, as the launcher reaches
//! them however noface starts and ends, and its panic handler on any crash: nothing is
//! paused, so nothing is put back. The quick panel shows no way out (model/offers.zig
//! `home_name` empty).
/// No way out to name.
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
