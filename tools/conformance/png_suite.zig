//! PngSuite (http://www.schaik.com/pngsuite/), Willem van Schaik's test pictures for
//! PNG decoders: every file decoded by noface's own decoder, through the call a book's
//! picture is decoded by (gfx/image.zig `decode_gray`). A file whose name starts with
//! "x" is damaged on purpose and must be refused; every other must decode, to grays
//! within a step or two of CoreGraphics' decoding of it, made gray as noface makes it
//! and over white where it's transparent.
const std = @import("std");
const core = @import("core");
const common = @import("common.zig");
const driver = @import("driver.zig");
const reference = @import("reference.zig");
const assert = std.debug.assert;

/// How long one file may take: they're small pictures.
const timeout_ms = 20_000;
/// How far a pixel's gray may stray from the reference's: rounding of 16-bit samples
/// and of the weights may differ by a step.
const gray_tolerance = 2;
/// The largest file read.
const file_bytes_max = 16 << 20;

/// A job for each PNG in the suite's folder, in `names`' order (sorted).
pub fn plan(ctx: *const common.Context, names: *std.ArrayList([]const u8)) ![]driver.Job {
    assert(names.items.len == 0);
    assert(ctx.cache.len > 0);
    const folder = try ctx.path(&.{"pngsuite"});
    try list_pngs(ctx, folder, names);
    const program = try reference.built(ctx);
    const scratch = try ctx.path(&.{ "out", "png" });
    try std.Io.Dir.cwd().createDirPath(ctx.io, scratch);
    const jobs = try ctx.gpa.alloc(driver.Job, names.items.len);
    for (names.items, jobs) |name, *job| {
        const file = try std.fmt.allocPrint(ctx.gpa, "{s}/{s}", .{ folder, name });
        const argv = try ctx.child_argv(&.{ "png", file, program, scratch });
        job.* = .{ .argv = argv, .timeout_ms = timeout_ms };
    }
    assert(jobs.len == names.items.len);
    return jobs;
}

fn list_pngs(
    ctx: *const common.Context,
    folder: []const u8,
    names: *std.ArrayList([]const u8),
) !void {
    assert(folder.len > 0);
    var dir = std.Io.Dir.cwd().openDir(ctx.io, folder, .{ .iterate = true }) catch |err| {
        std.debug.print("no PngSuite in {s}: run `fetch` first\n", .{folder});
        return err;
    };
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".png")) continue;
        try names.append(ctx.gpa, try ctx.gpa.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, less_than);
    assert(names.items.len > 0);
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// What the suite's name says a file tests, by its first letters (the suite's own
/// naming): the group its gaps are counted in.
pub fn group_of(name: []const u8) []const u8 {
    assert(name.len > 0);
    const groups = [_]struct { prefix: []const u8, group: []const u8 }{
        .{ .prefix = "bas", .group = "basic formats" },
        .{ .prefix = "bg", .group = "background chunk" },
        .{ .prefix = "s", .group = "odd sizes" },
        .{ .prefix = "t", .group = "transparency" },
        .{ .prefix = "g", .group = "gamma" },
        .{ .prefix = "f", .group = "filtering" },
        .{ .prefix = "p", .group = "palettes" },
        .{ .prefix = "c", .group = "ancillary chunks" },
        .{ .prefix = "e", .group = "ancillary chunks" },
        .{ .prefix = "o", .group = "chunk ordering" },
        .{ .prefix = "z", .group = "zlib compression" },
        .{ .prefix = "x", .group = "corrupt files" },
    };
    for (groups) |g| {
        if (std.mem.startsWith(u8, name, g.prefix)) return g.group;
    }
    return "other";
}

/// In the child: decodes `file` as noface decodes a book's picture, and prints how it
/// went against what the suite asks and the reference's decoding.
pub fn child(
    ctx: *const common.Context,
    file: []const u8,
    program: []const u8,
    scratch: []const u8,
) !void {
    assert(file.len > 0);
    assert(program.len > 0);
    const name = std.fs.path.basename(file);
    const group = group_of(name);
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(ctx.io, file, ctx.gpa, limit);
    core.decoder_memory.use(try core.setup.decoders());
    const decoded = core.cover.decode_gray(ctx.gpa, bytes);
    const damaged = name[0] == 'x';
    if (damaged) {
        if (decoded) |g| {
            const said = try std.fmt.allocPrint(ctx.gpa, "damaged file decoded ({d}x{d})", .{
                g.width, g.height,
            });
            return common.print_result(.fail, group, said);
        }
        return common.print_result(.pass, group, "refused");
    }
    const gray = decoded orelse return common.print_result(.fail, group, "refused a valid file");
    const out = try std.fmt.allocPrint(ctx.gpa, "{s}/{s}.gray", .{ scratch, name });
    var why: []const u8 = "";
    const theirs = try reference.picture(ctx, program, &.{ "png", file, out }, &why) orelse {
        const said = try std.fmt.allocPrint(ctx.gpa, "decoded; no reference: {s}", .{why});
        return common.print_result(.pass, group, said);
    };
    try judge(ctx, group, gray.pixels, gray.width, gray.height, &theirs);
}

/// Pass when noface's grays are the reference's, within the tolerance.
fn judge(
    ctx: *const common.Context,
    group: []const u8,
    pixels: []const u8,
    width: u32,
    height: u32,
    theirs: *const reference.Picture,
) !void {
    assert(pixels.len == @as(u64, width) * height);
    assert(group.len > 0);
    if (width != theirs.width or height != theirs.height) {
        const said = try std.fmt.allocPrint(ctx.gpa, "size {d}x{d}, reference {d}x{d}", .{
            width, height, theirs.width, theirs.height,
        });
        return common.print_result(.fail, group, said);
    }
    const apart = reference.compare_pixels(pixels, theirs, gray_tolerance);
    const format = "{d}/{d} pixels off by more than {d} (most {d})";
    const said = try std.fmt.allocPrint(ctx.gpa, format, .{
        apart.off, apart.compared, gray_tolerance, apart.most,
    });
    common.print_result(if (apart.off == 0) .pass else .fail, group, said);
}
