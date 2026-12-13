//! Packs noface as one zip holding a single folder, the family's package root
//! (build.zig `family_builds`, the last part of its storage's `app_dir`): the app, its
//! launcher and helper, the CJK and symbols faces PDFs are drawn in, the notices, and
//! the family's own files from device/<family>/. On a Kindle the root is "noface",
//! copied to the root of its drive, its kpm/noface/ the launcher entry copied into
//! kmc/kpm/packages/: nothing in it shares a name with a folder already on the Kindle,
//! so copying it never asks to replace one (Finder replacing "kmc" would remove KMC).
//!
//! Run by `zig build package -Dversion=1.2.3`, which builds everything first and
//! writes zig-out/noface-1.2.3-<model>.zip for each model it ships. build.zig names
//! the files:
//!
//!   package <out.zip> <version> <root> [<mode> <path in the zip> <file>]...
//!
//! where mode is 644 or 755 and every path is inside <root>/. The zip also gets
//! <root>/VERSION, saying the version.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;
const flate = std.compress.flate;

/// The most files a package holds: it has about a dozen.
const files_max = 32;
/// The largest file packed: the CJK face, at 16.5 MB, past the app's few megabytes.
const file_bytes_max = 64 << 20;
/// The version's file, in the root folder.
const version_name = "VERSION";
/// The longest root folder's name.
const root_bytes_max = 64;

comptime {
    assert(files_max * file_bytes_max <= std.math.maxInt(u32)); // No zip64 needed
}

/// What goes in the zip: a path inside it, its contents and its Unix mode.
pub const Item = struct { path: []const u8, data: []const u8, mode: u32 };

/// Each folder's mode: anyone may read and enter it, its owner write to it.
const mode_folder = core.zip_write.mode_folder | 0o755;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    const first_file = 4;
    const files_given = (args.len -| first_file) / 3;
    if (args.len < first_file or (args.len - first_file) % 3 != 0 or files_given >= files_max) {
        const usage = "usage: package <out.zip> <version> <root> " ++
            "[<mode> <path in zip> <file>]...\n";
        std.debug.print(usage, .{});
        std.process.exit(2);
    }
    assert(args.len >= first_file);
    const root = args[3];
    if (root.len == 0 or root.len > root_bytes_max) return error.BadRoot;
    if (std.mem.indexOfScalar(u8, root, '/') != null) return error.BadRoot; // One folder
    const io = init.io;
    var items: std.ArrayList(Item) = .empty;
    var index: u32 = first_file;
    while (index < args.len) : (index += 3) {
        const mode = std.fmt.parseInt(u32, args[index], 8) catch return error.BadMode;
        if (mode != 0o644 and mode != 0o755) return error.BadMode;
        const path = args[index + 1];
        // Every file in the one folder
        const inside = std.mem.startsWith(u8, path, root) and path.len > root.len + 1 and
            path[root.len] == '/';
        if (!inside) return error.OutsideRoot;
        const limit: std.Io.Limit = .limited(file_bytes_max);
        const data = try std.Io.Dir.cwd().readFileAlloc(io, args[index + 2], gpa, limit);
        try items.append(gpa, .{ .path = path, .data = data, .mode = mode });
    }
    const version = try std.fmt.allocPrint(gpa, "noface {s}\n", .{args[2]});
    const version_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ root, version_name });
    try items.append(gpa, .{ .path = version_path, .data = version, .mode = 0o644 });
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    const zip = try build_zip(gpa, items.items, dos_time(@intCast(@max(now, 0))));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = zip });
    var line: [std.fs.max_path_bytes + 1]u8 = undefined; // A path, and its newline
    const said = std.fmt.bufPrint(&line, "{s}\n", .{args[1]}) catch return error.PathTooLong;
    try std.Io.File.stdout().writeStreamingAll(io, said);
    assert(zip.len > 0);
}

/// A time in MS-DOS's form, as zip keeps it: the date in the high half, the time in
/// the low, to two seconds. Zips can't hold times before 1980.
pub fn dos_time(unix_seconds: u64) u32 {
    const seconds = @max(unix_seconds, 315_532_800); // 1 Jan 1980
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = epoch.getDaySeconds();
    assert(year_day.year >= 1980);
    const date: u32 = (@as(u32, year_day.year - 1980) << 9) |
        (@as(u32, month_day.month.numeric()) << 5) | (@as(u32, month_day.day_index) + 1);
    const time: u32 = (@as(u32, day.getHoursIntoDay()) << 11) |
        (@as(u32, day.getMinutesIntoHour()) << 5) | (day.getSecondsIntoMinute() / 2);
    assert(time <= 0xFFFF);
    return (date << 16) | time;
}

/// The zip: every item, each folder above them first, then the central directory.
pub fn build_zip(gpa: std.mem.Allocator, items: []const Item, time: u32) ![]u8 {
    assert(items.len > 0);
    assert(items.len <= files_max);
    var archive: core.zip_write.Archive = .{};
    var folders: std.ArrayList([]const u8) = .empty;
    for (items) |item| {
        // Each folder on the way to it, once, as zip -r lists them
        var slash = std.mem.indexOfScalar(u8, item.path, '/');
        while (slash) |end| : (slash = std.mem.indexOfScalarPos(u8, item.path, end + 1, '/')) {
            const folder = item.path[0 .. end + 1];
            const seen = for (folders.items) |path| {
                if (std.mem.eql(u8, path, folder)) break true;
            } else false;
            if (seen) continue;
            try folders.append(gpa, folder);
            try archive.add(gpa, .{
                .name = folder,
                .contents = "",
                .method = .store,
                .data = "",
                .mode = mode_folder,
                .time = time,
                .sizes_after = false,
            });
        }
        try archive.add(gpa, .{
            .name = item.path,
            .contents = item.data,
            .method = .deflate,
            .data = try deflated(gpa, item.data),
            .mode = core.zip_write.mode_file | item.mode,
            .time = time,
            .sizes_after = false,
        });
    }
    assert(archive.count > items.len); // The folders too
    return archive.finish(gpa);
}

/// `data` deflated as tightly as std's compressor does, made in `gpa`.
fn deflated(gpa: std.mem.Allocator, data: []const u8) ![]const u8 {
    assert(data.len <= file_bytes_max);
    // Deflate writes through a buffer of at least 8 bytes
    var packed_data: std.Io.Writer.Allocating = try .initCapacity(gpa, 1 << 16);
    const window = try gpa.alloc(u8, flate.max_window_len);
    var deflate = try flate.Compress.init(&packed_data.writer, window, .raw, .level_9);
    try deflate.writer.writeAll(data);
    try deflate.finish();
    return packed_data.written();
}

test "the zip lists each folder once, then every file, readable by std's zip reader" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const program: [800]u8 = @splat(0x7f); // An app's bytes, which deflate makes smaller
    const items = [_]Item{
        .{ .path = "noface/noface", .data = &program, .mode = 0o755 },
        .{ .path = "noface/kpm/noface/launch.sh", .data = "#!/bin/sh\n", .mode = 0o755 },
        .{ .path = "noface/VERSION", .data = "noface 1.0.0\n", .mode = 0o644 },
    };
    const zip = try build_zip(gpa, &items, dos_time(1_794_700_800));
    // The end record: six entries (three folders, three files)
    const end = zip[zip.len - 22 ..];
    try std.testing.expectEqualSlices(u8, &std.zip.end_record_sig, end[0..4]);
    try std.testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, end[10..12], .little));
    // The first entry is the top folder, stored, then the app, deflated and smaller
    try std.testing.expectEqualStrings("noface/", zip[30..37]);
    const second = zip[37..];
    const method = std.mem.readInt(u16, second[8..10], .little);
    try std.testing.expectEqual(@backingInt(std.zip.CompressionMethod.deflate), method);
    const compressed = std.mem.readInt(u32, second[18..22], .little);
    try std.testing.expect(compressed < 800);
    try std.testing.expectEqualStrings("noface/noface", second[30..43]);
    var input: std.Io.Reader = .fixed(second[43..][0..compressed]);
    var window: [flate.max_window_len]u8 = undefined;
    var inflate: flate.Decompress = .init(&input, .raw, &window);
    var data: [800]u8 = undefined;
    try inflate.reader.readSliceAll(&data);
    try std.testing.expectEqualStrings(&program, &data);
}

test "zip times count from 1980, to two seconds" {
    // 15 Nov 2026, 00:00:00
    const time = dos_time(1_794_700_800);
    try std.testing.expectEqual(@as(u32, 46), time >> 25);
    try std.testing.expectEqual(@as(u32, 11), (time >> 21) & 0xF);
    try std.testing.expectEqual(@as(u32, 15), (time >> 16) & 0x1F);
    try std.testing.expectEqual(@as(u32, 0), time & 0xFFFF);
    try std.testing.expectEqual(dos_time(0), dos_time(315_532_800));
}
