//! Writes the table a release's notes open with: each model it carries a zip for
//! (src/model/models.zig `shipped`, each only once it was tested on a real one), the
//! zip's name, and that it was tested. docs/DEVICES.md holds the same table, for any
//! version, which a test here checks, so a model joins the release and the docs at once.
//!
//!   zip_table <out.md> <version>
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const device = core.device;
const models = core.models;

/// Supported devices, docs/DEVICES.md (build.zig gives this tool the file).
const devices_md = @embedFile("devices_md");
/// The version docs/DEVICES.md names the zips by: whichever a release is.
const any_version = "<version>";

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 3) {
        std.debug.print("usage: zip_table <out.md> <version>\n", .{});
        std.process.exit(2);
    }
    assert(args.len == 3);
    const rows = try table(gpa, args[2]);
    const notes = try std.mem.concat(gpa, u8, &.{ "## Which zip\n\n", rows, "\n" });
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = notes });
}

/// The table of the zips of `version`, one row per shipped model, in Markdown.
fn table(gpa: std.mem.Allocator, version: []const u8) ![]u8 {
    assert(version.len > 0);
    assert(models.shipped.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(gpa, "| Device | Download | Tested on a real one |\n");
    try out.appendSlice(gpa, "|---|---|---|\n");
    for (models.shipped) |model| {
        const row = try std.fmt.allocPrint(gpa, "| {s} | `noface-{s}-{s}.zip` | Yes |\n", .{
            device.name(model), version, @tagName(model),
        });
        try out.appendSlice(gpa, row);
    }
    assert(out.items.len > 0);
    return out.items;
}

test "the table names each shipped model, its zip, and that it was tested" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const rows = try table(gpa, "1.2.3");
    for (models.shipped) |model| {
        const zip = try std.fmt.allocPrint(gpa, "| {s} | `noface-1.2.3-{s}.zip` |", .{
            device.name(model), @tagName(model),
        });
        try std.testing.expect(std.mem.indexOf(u8, rows, zip) != null);
    }
    try std.testing.expect(std.mem.startsWith(u8, rows, "| Device |"));
}

test "docs/DEVICES.md lists the models shipped, as a release's table does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try table(arena.allocator(), any_version);
    if (std.mem.indexOf(u8, devices_md, rows) == null) {
        std.debug.print("docs/DEVICES.md's table is out of date; paste:\n{s}", .{rows});
        return error.TableOutOfDate;
    }
}
