//! Who may reach a device family's own code (src/kindle/, src/pretend/, and each
//! family's folder to come), file by file, read by the boundary check and by build.zig:
//! the selectors, which pick a family's code or stand in for the device in the tests,
//! listed exactly in `family_importers`. A file reaching a family's folder that it
//! doesn't list fails the check, and so does a listed file that no longer reaches one.
//! Imports std alone, so the build can read it.
const std = @import("std");
const assert = std.debug.assert;

/// Each device family's own folder inside src/, named as its model/families.zig
/// `Family` tag (build.zig checks they're the same): each has one boundary rule
/// (tools/check/boundaries.zig), and its own list of unit tests, `<folder>/tests.zig`.
pub const device_family_folders = [_][]const u8{ "kindle", "pretend" };

/// The folders of a family's own code, and of the panel drivers, inside src/: reached
/// only by the selectors.
pub const family_folders = device_family_folders ++ [_][]const u8{"panels"};

/// The files that pick a family's code or stand in for the device. A family's
/// declaration picks its panel driver.
pub const family_importers = [_][]const u8{
    "platform.zig",
    "core.zig",
    "testing/kindle/fake.zig",
    "testing/kindle/kfx_book.zig",
    "testing/pretend/fake.zig",
    "kindle/family.zig",
    "pretend/family.zig",
    "scenarios/kindle/selftest.zig",
};

comptime {
    // None listed twice
    @setEvalBranchQuota(20_000);
    for (family_importers, 0..) |a, i| {
        assert(std.mem.endsWith(u8, a, ".zig"));
        for (family_importers[i + 1 ..]) |b| assert(!std.mem.eql(u8, a, b));
    }
}

/// The files that may name a family (model/families.zig): the selector, the scenarios'
/// own family switch, and the build.
pub const families_importers = [_][]const u8{ "platform.zig", "scenarios/family.zig" };
pub const families_file = "model/families.zig";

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
    return lists(&family_importers, file);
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
