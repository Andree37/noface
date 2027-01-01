//! The sync of a device family that has none of its own (platform/contracts.zig
//! `CloudSync`).

/// Never reached: the Sync tile isn't offered, and no sync on waking or as a book closes is
/// wanted (screens/online.zig `syncs`).
pub fn sync_now() bool {
    @panic("cloud_sync not offered");
}

/// No sync to ask about.
pub fn syncing() ?bool {
    return null;
}
