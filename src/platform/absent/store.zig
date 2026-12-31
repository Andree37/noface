//! The store of a device family that has none (platform/contracts.zig `Store`). Marking any
//! book read, from its sheet or the reader's menu, asks `keeps_mark` and `mark_read`: they're
//! neutral.
const catalog = @import("../../model/catalog.zig");

/// No store: the screens name none (model/offers.zig `store_library`).
pub const library_name: []const u8 = "";

/// No store keeps a mark: noface keeps every one with the book's place.
pub fn keeps_mark(e: *const catalog.Entry) bool {
    _ = e;
    return false;
}

/// No store to tell.
pub fn mark_read(e: *const catalog.Entry, read_it: bool) void {
    _ = e;
    _ = read_it;
}

/// Never reached: Download isn't offered, and no book in the cloud is ever listed
/// (`Catalog` `lists_cloud`, checked in src/platform.zig).
pub fn download(key: []const u8, kind: []const u8) void {
    _ = key;
    _ = kind;
    @panic("store not offered");
}

/// Never reached: Remove download isn't offered.
pub fn remove_download(e: *const catalog.Entry) void {
    _ = e;
    @panic("store not offered");
}
