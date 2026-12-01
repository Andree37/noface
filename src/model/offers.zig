//! What the device family the build is for offers beyond what every device has: its
//! own features, by name, and the words the screens say of the device. src/platform.zig
//! makes the one value of it, at compile time, from the family's declaration
//! (src/<family>/family.zig); the screens pass it to the ui tables, which show only
//! what's offered. A model file, so ui/ can name it, and nothing here knows a family.
const std = @import("std");
const assert = std.debug.assert;

/// A device family's own features, each one some families have and others don't: the
/// tags of platform/contracts.zig `Features`, in the same order (checked there).
pub const Feature = enum {
    /// A book's reading place kept by the device's own software, and synced by it.
    reading_place,
    /// Highlights and bookmarks kept by the device's own software, and sent by it.
    notes,
    /// The device's own list of its books, which the library reads beside the EPUBs.
    catalog,
    /// A store the device's books are bought from and kept in: download, remove a
    /// download, mark read.
    store,
    /// The device's own sync of its books and places with its maker's service.
    cloud_sync,
    /// A switch for the wireless radio: airplane mode.
    radio,
    /// A switch for Bluetooth.
    bluetooth,
    /// The front light's warmth following a schedule the device keeps.
    warmth_schedule,
};

/// What the family offers: its features, and what the device is called.
pub const Offers = struct {
    has: std.EnumSet(Feature),
    /// The device as the screens name it: "this {device_word}", "on the {device_word}".
    device_word: []const u8,
    /// The reader's books in the store, as the screens name it: "your {store_library}";
    /// empty where no store is offered.
    store_library: []const u8,

    pub fn invariants(o: *const Offers) void {
        assert(o.device_word.len > 0);
        assert(o.has.contains(.store) == (o.store_library.len > 0));
        assert(o.has.count() <= std.enums.values(Feature).len);
    }
};

test "offers say what they have and no more" {
    const none: Offers = .{ .has = .empty, .device_word = "reader", .store_library = "" };
    none.invariants();
    try std.testing.expect(!none.has.contains(.reading_place));
    const all: Offers = .{ .has = .full, .device_word = "reader", .store_library = "shop" };
    all.invariants();
    try std.testing.expect(all.has.contains(.reading_place));
}
