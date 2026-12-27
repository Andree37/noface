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
    /// The device's own account of its downloads and syncs: which wait, and which failed.
    sync_health,
    /// The device's services a sync is done by, restarted when they fail it.
    sync_services,
    /// A switch for the wireless radio: airplane mode.
    radio,
    /// A switch for Bluetooth.
    bluetooth,
    /// The front light's warmth following a schedule the device keeps.
    warmth_schedule,
    /// The device's own screens, paused while noface runs and handed back as it leaves:
    /// the quick panel's way out.
    home,
    /// Opening noface as the device starts, by a startup file of the device's own.
    start_at_boot,
};

/// What the family offers: its features, and what the device is called.
pub const Offers = struct {
    has: std.EnumSet(Feature),
    /// The device as the screens name it: "this {device_word}", "on the {device_word}".
    device_word: []const u8,
    /// The reader's books in the store, as the screens name it: "your {store_library}";
    /// empty where no store is offered.
    store_library: []const u8,
    /// The quick panel's way back to the device's own screens, as its tile names it;
    /// empty where they aren't offered.
    home_name: []const u8,

    pub fn invariants(o: *const Offers) void {
        assert(o.device_word.len > 0);
        assert(o.has.contains(.store) == (o.store_library.len > 0));
        assert(o.has.contains(.home) == (o.home_name.len > 0));
        assert(o.has.count() <= std.enums.values(Feature).len);
    }
};

/// The words a label names the device by: written in a ui table as `{device}` and
/// `{home}`, they're put in by `worded`, so a table says what it means once for every
/// family.
const words = [_][]const u8{ "{device}", "{home}" };

/// `text` with the family's words in it: `{device}` its `device_word`, `{home}` its
/// `home_name`. Asked at compile time.
pub fn worded(comptime o: Offers, comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        assert(o.device_word.len > 0);
        const said = [words.len][]const u8{ o.device_word, o.home_name };
        var out: []const u8 = text;
        for (words, said) |word, value| {
            var buffer: [std.mem.replacementSize(u8, out, word, value)]u8 = undefined;
            _ = std.mem.replace(u8, out, word, value, &buffer);
            const frozen = buffer;
            out = &frozen;
        }
        assert(std.mem.indexOfAny(u8, out, "{}") == null); // Every word put in
        return out;
    }
}

test "offers say what they have and no more" {
    const none: Offers = .{
        .has = .empty,
        .device_word = "reader",
        .store_library = "",
        .home_name = "",
    };
    none.invariants();
    try std.testing.expect(!none.has.contains(.reading_place));
    const all: Offers = .{
        .has = .full,
        .device_word = "reader",
        .store_library = "shop",
        .home_name = "Home",
    };
    all.invariants();
    try std.testing.expect(all.has.contains(.reading_place));
    try std.testing.expectEqualStrings("Open when the reader starts", comptime worded(
        all,
        "Open when the {device} starts",
    ));
    try std.testing.expectEqualStrings("Home", comptime worded(all, "{home}"));
    try std.testing.expectEqualStrings("Bold", comptime worded(none, "Bold"));
}
