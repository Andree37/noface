//! Finding files under a folder.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.dir);
const sys = @import("calls.zig");
const file = @import("file.zig");
const os = @import("os.zig");
const process = @import("process.zig");
const test_paths = @import("test_paths.zig");

/// How deep below the root folders are walked: as deep as a path can go, each folder
/// adding at least "/x". A folder past it couldn't be opened, so none is missed.
const depth_max: u32 = file.path_bytes_max / 2;

/// The most folders looked at in one walk (each listing at most `calls.each_entry`'s
/// names): a device holds far fewer. A walk that reaches it stops there, and says so.
const steps_max: u32 = 1 << 24;

/// What a walk found.
pub const Walked = struct {
    files: u32 = 0,
    /// Folders that can't be read, and won't be by a walk again while they stay so.
    unreadable: u32 = 0,
    /// Whether it stopped short, for what another walk may not (no memory or descriptors,
    /// the drive failing), or past `steps_max`.
    cut_short: bool = false,
};

/// Calls `each(context, path)` for every file under `root`, hidden folders and those in
/// `skipped` passed over, whose name ends with one of `suffixes` in any case.
pub fn walk(
    alloc: std.mem.Allocator,
    root: []const u8,
    suffixes: []const []const u8,
    skipped: []const []const u8,
    context: anytype,
    comptime each: fn (@TypeOf(context), [:0]const u8) void,
) !Walked {
    assert(root.len > 0);
    assert(suffixes.len > 0);
    for (suffixes) |suffix| assert(suffix.len > 0);
    for (skipped) |suffix| assert(suffix.len > 0);
    const kinds: Kinds = .{ .suffixes = suffixes, .skipped = skipped };
    var walked: Walked = .{};
    var stack: std.ArrayList(Frame) = .empty;
    defer {
        for (stack.items) |*frame| frame.free(alloc);
        stack.deinit(alloc);
    }
    try stack.append(alloc, try Frame.open(alloc, root, kinds, &walked, context, each));
    for (0..steps_max) |_| {
        const top = &stack.items[stack.items.len - 1];
        if (top.folder_next == top.folders.items.len) {
            top.free(alloc);
            stack.items.len -= 1;
            if (stack.items.len == 0) return walked;
            continue;
        }
        const name = top.folders.items[top.folder_next];
        top.folder_next += 1;
        var path_buffer: [file.path_bytes_max]u8 = undefined;
        const path = path_in(&path_buffer, top.path, name) catch |err| switch (err) {
            error.NoSpaceLeft => continue,
        };
        assert(stack.items.len <= depth_max);
        const frame = Frame.open(alloc, path, kinds, &walked, context, each) catch {
            walked.cut_short = true;
            continue;
        };
        stack.append(alloc, frame) catch {
            var dropped = frame;
            dropped.free(alloc);
            walked.cut_short = true;
        };
    }
    walked.cut_short = true;
    return walked;
}

/// The paths of the files under `root` whose names end with `suffix`, in `alloc`, the
/// folders `walk` passes over passed over, those named by `skipped` among them.
pub fn find_files(
    alloc: std.mem.Allocator,
    root: []const u8,
    suffix: []const u8,
    skipped: []const []const u8,
) ![][:0]u8 {
    assert(root.len > 0);
    assert(suffix.len > 0);
    var found: Found = .{ .alloc = alloc };
    errdefer {
        for (found.list.items) |path| alloc.free(path);
        found.list.deinit(alloc);
    }
    const walked = try walk(alloc, root, &.{suffix}, skipped, &found, Found.add);
    if (found.failed) return error.OutOfMemory;
    if (walked.cut_short) log.info("walk: {s} only partly listed", .{root});
    if (walked.unreadable > 0) {
        log.info("walk: {d} folders under {s} unreadable", .{ walked.unreadable, root });
    }
    assert(found.list.items.len == walked.files);
    return found.list.toOwnedSlice(alloc);
}

const Found = struct {
    alloc: std.mem.Allocator,
    list: std.ArrayList([:0]u8) = .empty,
    failed: bool = false,

    fn add(found: *Found, path: [:0]const u8) void {
        assert(path.len > 0);
        const copy = found.alloc.dupeSentinel(u8, path, 0) catch {
            found.failed = true;
            return;
        };
        found.list.append(found.alloc, copy) catch {
            found.alloc.free(copy);
            found.failed = true;
            return;
        };
        assert(found.list.items.len > 0);
    }
};

/// What a walk lists: files whose names end with one of `suffixes` (ignoring case),
/// under folders but those whose names end with one of `skipped` (exactly).
const Kinds = struct { suffixes: []const []const u8, skipped: []const []const u8 };

/// A folder being walked: its path, and the names of its folders still to walk. Its
/// files were passed on as it was listed.
const Frame = struct {
    path: [:0]u8,
    folders: std.ArrayList([]u8) = .empty,
    folder_next: u32 = 0,

    /// Lists the folder at `dir`, passing on its files and keeping its folders' names.
    fn open(
        alloc: std.mem.Allocator,
        dir: []const u8,
        kinds: Kinds,
        walked: *Walked,
        context: anytype,
        comptime each: fn (@TypeOf(context), [:0]const u8) void,
    ) !Frame {
        assert(dir.len > 0);
        assert(dir.len < file.path_bytes_max);
        var frame = Frame{ .path = try alloc.dupeSentinel(u8, dir, 0) };
        errdefer frame.free(alloc);
        const Listing = struct {
            alloc: std.mem.Allocator,
            frame: *Frame,
            kinds: Kinds,
            walked: *Walked,
            context: @TypeOf(context),
            failed: bool = false,

            fn entry(l: *@This(), name: []const u8, is_dir: bool) void {
                assert(name.len > 0);
                if (name[0] == '.') return;
                if (is_dir) {
                    for (l.kinds.skipped) |suffix| {
                        if (std.mem.endsWith(u8, name, suffix)) return;
                    }
                    const copy = l.alloc.dupe(u8, name) catch {
                        l.failed = true;
                        return;
                    };
                    l.frame.folders.append(l.alloc, copy) catch {
                        l.alloc.free(copy);
                        l.failed = true;
                    };
                    return;
                }
                if (!ends_with_one(name, l.kinds.suffixes)) return;
                var path_buffer: [file.path_bytes_max]u8 = undefined;
                const path = path_in(&path_buffer, l.frame.path, name) catch |err| switch (err) {
                    error.NoSpaceLeft => return,
                };
                l.walked.files += 1;
                each(l.context, path);
            }
        };
        var listing: Listing = .{
            .alloc = alloc,
            .frame = &frame,
            .kinds = kinds,
            .walked = walked,
            .context = context,
        };
        switch (sys.each_entry(frame.path, &listing, Listing.entry)) {
            .whole => {},
            .unreadable => walked.unreadable += 1,
            .cut_short => walked.cut_short = true,
        }
        if (listing.failed) return error.OutOfMemory;
        assert(frame.folder_next == 0);
        return frame;
    }

    fn free(frame: *Frame, alloc: std.mem.Allocator) void {
        assert(frame.folder_next <= frame.folders.items.len);
        for (frame.folders.items) |name| alloc.free(name);
        frame.folders.deinit(alloc);
        alloc.free(frame.path);
    }
};

test "files are found however deep their folders are, but not in a folder to skip" {
    var root_buffer: [64]u8 = undefined;
    const root = try test_paths.folder_path(&root_buffer, "dir-test");
    defer test_paths.remove_folder(root);
    var path_buffer: [file.path_bytes_max]u8 = undefined;
    @memcpy(path_buffer[0..root.len], root);
    var len: u32 = @intCast(root.len);
    path_buffer[len] = 0;
    const levels = 20;
    for (0..levels) |level| {
        const name = try std.fmt.bufPrintSentinel(path_buffer[len..], "/b{d}.epub", .{level}, 0);
        const rc = sys.open(path_buffer[0 .. len + name.len :0], .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
        }, 0o644);
        try std.testing.expect(!os.failed(rc));
        _ = sys.close(@intCast(rc));
        const folder = try std.fmt.bufPrintSentinel(path_buffer[len..], "/d{d}", .{level}, 0);
        len += @intCast(folder.len);
        _ = sys.mkdir(path_buffer[0..len :0], 0o755);
    }
    var skipped_buffer: [file.path_bytes_max]u8 = undefined;
    const skipped = try std.fmt.bufPrintSentinel(&skipped_buffer, "{s}/b.sdr", .{root}, 0);
    _ = sys.mkdir(skipped, 0o755);
    var inside_buffer: [file.path_bytes_max]u8 = undefined;
    const inside = try std.fmt.bufPrintSentinel(&inside_buffer, "{s}/c.epub", .{skipped}, 0);
    try std.testing.expect(file.write_small(inside, "PK"));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const found = try find_files(arena.allocator(), root, ".EPUB", &.{".sdr"});
    try std.testing.expectEqual(@as(usize, levels), found.len);
}

test "a folder that can't be read is unreadable, not a walk cut short to try again" {
    var root_buffer: [64]u8 = undefined;
    const root = try test_paths.folder_path(&root_buffer, "dir-closed");
    defer test_paths.remove_folder(root);
    var path_buffer: [file.path_bytes_max]u8 = undefined;
    const closed = try path_in(&path_buffer, root, "closed");
    try std.testing.expect(!os.failed(sys.mkdir(closed, 0o000)));
    var out: [64]u8 = undefined;
    const open_again = [_:null]?[*:0]const u8{ "/bin/chmod", "755", closed };
    defer _ = process.run(&open_again, &out);
    var found: Found = .{ .alloc = std.testing.allocator };
    defer found.list.deinit(std.testing.allocator);
    const walked = try walk(std.testing.allocator, root, &.{".epub"}, &.{}, &found, Found.add);
    try std.testing.expectEqual(@as(u32, 1), walked.unreadable);
    try std.testing.expect(!walked.cut_short);
}

/// Whether `name` ends with one of `suffixes`, ignoring case.
fn ends_with_one(name: []const u8, suffixes: []const []const u8) bool {
    assert(name.len > 0);
    for (suffixes) |suffix| {
        if (std.ascii.endsWithIgnoreCase(name, suffix)) return true;
    }
    return false;
}
