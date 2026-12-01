//! Who may reach a device family's own code (src/kindle/, src/pretend/, and each
//! family's folder to come), file by file, read by the boundary check and by build.zig.
//! Two exact lists:
//!   family_importers       the selectors: they pick a family's code, or stand in for
//!                          the device in the tests. They stay.
//!   kindle_importers_left  every other file that still reaches the Kindle's code
//!                          directly. It only shrinks: a file moved behind the seam
//!                          (src/platform.zig) is taken off, and none is ever added. Its
//!                          length is how far noface is from a second family.
//! Both are exact: a file reaching src/kindle/ that neither lists fails the check, and
//! so does a listed file that no longer reaches it. Imports std alone, so the build can
//! read it.
const std = @import("std");
const assert = std.debug.assert;

/// Each device family's own folder inside src/, named as its model/families.zig
/// `Family` tag (build.zig checks they're the same): each has one boundary rule
/// (tools/check/boundaries.zig), and its own list of unit tests, `<folder>/tests.zig`.
pub const device_family_folders = [_][]const u8{ "kindle", "pretend" };

/// The folders of a family's own code, and of the panel drivers, inside src/: reached
/// only by the selectors, and by what's still to move.
pub const family_folders = device_family_folders ++ [_][]const u8{"panels"};

/// The files that pick a family's code or stand in for the device: they stay. A
/// family's declaration picks its panel driver.
pub const family_importers = [_][]const u8{
    "platform.zig",
    "core.zig",
    "tests.zig",
    "testing/fake_kindle.zig",
    "testing/kfx_book.zig",
    "kindle/family.zig",
    "pretend/family.zig",
};

/// Every other file that still reaches src/kindle/: only ever shortened.
/// The most `kindle_importers_left` may list: lowered as files move behind the seam,
/// never raised, so the list can't grow by a name added beside a new import.
const kindle_importers_most = 18;

comptime {
    assert(kindle_importers_left.len <= kindle_importers_most);
}

pub const kindle_importers_left = [_][]const u8{
    "app.zig",
    "launch.zig",
    "library/builder.zig",
    "main.zig",
    "scenarios.zig",
    "scenarios/harness.zig",
    "screens/book_actions.zig",
    "screens/books.zig",
    "screens/library.zig",
    "screens/panel.zig",
    "screens/reader.zig",
    "screens/reader/bookmark.zig",
    "screens/reader/controls.zig",
    "screens/reader/dict_get.zig",
    "screens/reader/note_store.zig",
    "screens/reader/run.zig",
    "setup.zig",
    "typefaces.zig",
};

/// The files that may name a family (model/families.zig): the selector, the scenarios'
/// own family switch, and the build.
pub const families_importers = [_][]const u8{ "platform.zig", "scenarios/family.zig" };
pub const families_file = "model/families.zig";

comptime {
    // No file is on both lists, and none twice
    @setEvalBranchQuota(20_000);
    const all = family_importers ++ kindle_importers_left;
    for (all, 0..) |a, i| {
        assert(std.mem.endsWith(u8, a, ".zig"));
        for (all[i + 1 ..]) |b| assert(!std.mem.eql(u8, a, b));
    }
}

/// Whether `file` (inside src/) is in `list`.
pub fn lists(list: []const []const u8, file: []const u8) bool {
    assert(file.len > 0);
    for (list) |listed| {
        if (std.mem.eql(u8, listed, file)) return true;
    }
    return false;
}

/// Whether `file` may reach a family's own code.
pub fn may_reach_family(file: []const u8) bool {
    assert(std.mem.endsWith(u8, file, ".zig"));
    return lists(&family_importers, file) or lists(&kindle_importers_left, file);
}

/// Whether `folder` (a top-level folder of src/) is a family's own.
pub fn is_family_folder(folder: []const u8) bool {
    if (folder.len == 0) return false; // The files at the top of src/
    return lists(&family_folders, folder);
}

test "the lists are read as exact names" {
    try std.testing.expect(may_reach_family("platform.zig"));
    try std.testing.expect(!may_reach_family("screens/stats.zig"));
    try std.testing.expect(is_family_folder("kindle"));
    try std.testing.expect(is_family_folder("pretend"));
    try std.testing.expect(is_family_folder("panels"));
    try std.testing.expect(!is_family_folder("input"));
}
