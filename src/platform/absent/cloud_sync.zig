//! The sync of a device family that has none of its own: conforms to
//! platform/contracts.zig `CloudSync`. `syncing` is asked only while the panel's Sync
//! tile shows one under way, and says it can't tell: neutral. `sync_now` is reached
//! only from that tile, which isn't offered: it panics, never reached.

/// Never reached: the Sync tile isn't offered.
pub fn sync_now() void {
    @panic("cloud_sync not offered");
}

/// No sync to ask about.
pub fn syncing() ?bool {
    return null;
}
