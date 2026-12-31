//! How the downloads and syncs of a device family whose software doesn't say are doing
//! (platform/contracts.zig `SyncHealth`): neutral, as a family with a store or a sync may
//! watch them (screens/online.zig `look_at_downloads`).
const sync_health = @import("../../model/sync_health.zig");
const wifi_pause = @import("../../model/wifi_pause.zig");

/// Nothing read, so nothing kept.
pub const Reader = struct {};

/// Nothing to see sooner than the watch's end.
pub const look_us: u64 = wifi_pause.download_watch_us;
pub const behind_us: u64 = look_us;

/// Nothing said.
pub fn look(reader: *Reader, health: *sync_health.Health) sync_health.Look {
    _ = reader;
    _ = health;
    return .caught_up;
}
