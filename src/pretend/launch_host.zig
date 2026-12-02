//! How the launcher (src/launch.zig) starts noface on the pretend reader: it only
//! waits, with nothing of its own to stop first. Conforms to platform/contracts.zig
//! `Launch`.

/// Its launcher draws nothing over noface: started at once.
pub const start_wait_ms: u32 = 0;

/// Nothing competes for the screen.
pub fn before_start() void {}
