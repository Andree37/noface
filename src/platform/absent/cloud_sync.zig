//! The sync of a device family that has none of its own: conforms to
//! platform/contracts.zig `CloudSync`, and is neutral. `syncing` is asked only while the
//! panel's Sync tile shows one under way, and says it can't tell. `sync_now` is reached
//! on every device as it wakes and as a book closes (screens/online.zig
//! `look_to_sync`), as well as from that tile, which isn't offered: there's nothing to
//! ask.

/// Nothing to sync with.
pub fn sync_now() void {}

/// No sync to ask about.
pub fn syncing() ?bool {
    return null;
}
