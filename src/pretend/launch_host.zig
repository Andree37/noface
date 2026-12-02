//! How the launcher (src/launch.zig) starts noface on the pretend reader: it only
//! waits, with nothing of its own to stop first. Conforms to platform/contracts.zig
//! `Launch`.

/// Its launcher draws nothing over noface: started at once.
pub const start_wait_ms: u32 = 0;
/// At boot, its own screen gets a moment to finish drawing before noface opens over it.
pub const boot_wait_ms: u32 = 10_000;
/// It has no radio for noface to have left off.
pub const radio_ready_ms: u32 = 0;

/// Nothing competes for the screen.
pub fn before_start() void {}
