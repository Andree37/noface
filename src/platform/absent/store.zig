//! The store of a device family that has none: conforms to platform/contracts.zig
//! `Store`. `keeps_mark` and `mark_read` are reached marking any book read, from its
//! sheet or the reader's menu, so they're neutral: the store keeps no mark, and noface
//! keeps it with the book's place. `download` and `remove_download` are reached only
//! from a book's Download and Remove download, which aren't offered, and from a tap on
//! a book in the cloud in the library (screens/library.zig), which a family without a
//! store never lists (its catalog's `lists_cloud`, checked in src/platform.zig): they
//! panic.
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

/// Never reached: Download isn't offered.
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
