//! Zip archives made to break noface's zip reader: the starting files damaged byte by
//! byte (the more near the directory at their end), with one field of a record changed
//! (the end record's counts, sizes, offsets and comment length, a file's headers'
//! lengths, sizes, offset, flags and method), or written again from their files, each
//! stored or deflated in a random block structure, its sizes in its local header or
//! after its data as Go's archive/zip writes them. Every file of an archive is read: a
//! deflated one must read exactly as the standard library inflates its data, whenever
//! that inflates to its size, and never read when that doesn't.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const deflate = @import("deflate.zig");
const mutate = @import("mutate.zig");
const regressions = @import("zip_regressions.zig");
const Allocator = std.mem.Allocator;

const EndRecord = std.zip.EndRecord;
const CentralHeader = std.zip.CentralDirectoryFileHeader;
const LocalHeader = std.zip.LocalFileHeader;
/// The end record, its directory and its files' headers are in an archive's last
/// bytes: half the damage goes there.
const tail_bytes = 600;
/// The most files of an archive written again: more than any starting file holds.
const entries_max = 64;

pub const Format = struct {
    memory: common.Memory,
    tally: common.Tally = .{},

    pub fn init(f: *Format) !void {
        f.* = .{ .memory = undefined };
        try f.memory.init();
        assert(f.memory.decoders.live == 0);
        assert(f.tally.counts.get(.read) == 0);
    }

    pub fn deinit(f: *Format) void {
        f.memory.deinit();
    }

    /// A starting archive damaged, one of its fields changed, or written again.
    pub fn make(
        f: *Format,
        alloc: Allocator,
        random: *std.Random,
        corpus: []const []const u8,
    ) error{OutOfMemory}![]const u8 {
        assert(f.memory.decoders.live == 0);
        const files = common.starting_files(corpus, &core.fuzz_corpus.archives);
        const source = files[random.uintLessThan(u32, @intCast(files.len))];
        assert(source.len <= std.math.maxInt(u32));
        switch (random.uintLessThan(u8, 4)) {
            0 => return written_again(alloc, random, source),
            1 => return edited(alloc, random, source),
            else => return mutate.damaged(alloc, random, source, @intCast(@max(source.len, 1))),
        }
    }

    pub fn check(f: *Format, input: []const u8) void {
        assert(input.len <= std.math.maxInt(u32));
        f.memory.begin();
        defer f.memory.end();
        const outcome = read_all(f.memory.gpa(), input) catch |err| {
            std.debug.panic("fuzz zip: {t}", .{err});
        };
        f.tally.note(outcome);
    }
};

pub fn fuzz(run: *const common.Run) common.Error!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const kept = try regressions.all(arena.allocator());
    _ = try common.fuzz_format(Format, run, kept);
}

pub fn replay(input: []const u8) common.Error!void {
    return common.replay_format(Format, input);
}

/// Every file of the archive read, as far as it reads, each deflated one against the
/// standard library's inflating of it.
pub fn read_all(gpa: Allocator, data: []const u8) !common.Outcome {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const list = core.zip.entries(alloc, data) catch return .refused;
    // Each file is a header in the directory, of 46 bytes at least
    assert(list.len * @sizeOf(CentralHeader) <= data.len);
    // Every file, whatever size it says: one its data can't make is turned down unread
    for (list) |*entry| {
        const read = core.zip.read(alloc, entry) catch null;
        if (read) |contents| assert(contents.len == entry.size);
        if (!core.zip.deflated(entry)) continue;
        const inflated = try inflated_whole(alloc, entry.data, entry.size);
        assert((read == null) == (inflated == null));
        if (read) |contents| assert(std.mem.eql(u8, contents, inflated.?));
    }
    return .read;
}

/// `data`, raw deflate, as the standard library inflates it with a window of its own:
/// null when it doesn't inflate, or not to exactly `size` bytes.
fn inflated_whole(alloc: Allocator, data: []const u8, size: u32) !?[]u8 {
    assert(data.len <= std.math.maxInt(u32));
    var input: std.Io.Reader = .fixed(data);
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    var inflater: std.compress.flate.Decompress = .init(&input, .raw, window);
    const limit: std.Io.Limit = .limited(@as(usize, size) + 1); // usize: std.Io.Limit's
    const inflated = inflater.reader.allocRemaining(alloc, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed, error.StreamTooLong => return null,
    };
    assert(inflated.len <= @as(u64, size) + 1);
    return if (inflated.len == size) inflated else null;
}

/// A copy with one field of one of its records changed: by a little, to a limit, or to
/// anything.
fn edited(alloc: Allocator, random: *std.Random, source: []const u8) ![]const u8 {
    assert(source.len <= std.math.maxInt(u32));
    const data = try alloc.dupe(u8, source);
    const end_at = std.mem.lastIndexOf(u8, data, &std.zip.end_record_sig) orelse return data;
    if (end_at + @sizeOf(EndRecord) > data.len) return data;
    if (random.boolean()) {
        edit_field(EndRecord, random, data[end_at..][0..@sizeOf(EndRecord)]);
        return data;
    }
    const end = core.record.read(EndRecord, data[end_at..], .little);
    var at: u64 = end.central_directory_offset;
    const headers = @min(end.record_count_total, entries_max);
    const chosen = random.uintLessThan(u32, @max(headers, 1));
    // Each turn moves past one header and its names
    for (0..headers) |index| {
        if (at + @sizeOf(CentralHeader) > data.len) return data;
        const start: u32 = @intCast(at);
        const header = core.record.read(CentralHeader, data[start..], .little);
        if (index == chosen) {
            if (random.boolean()) {
                edit_field(CentralHeader, random, data[start..][0..@sizeOf(CentralHeader)]);
                return data;
            }
            const local = header.local_file_header_offset;
            if (@as(u64, local) + @sizeOf(LocalHeader) > data.len) return data;
            edit_field(LocalHeader, random, data[local..][0..@sizeOf(LocalHeader)]);
            return data;
        }
        at += @sizeOf(CentralHeader) + @as(u64, header.filename_len) + header.extra_len +
            header.comment_len;
    }
    assert(data.len == source.len);
    return data;
}

/// Changes one number of a record, in place.
fn edit_field(comptime Record: type, random: *std.Random, bytes: *[@sizeOf(Record)]u8) void {
    const info = @typeInfo(Record).@"struct";
    const chosen = random.uintLessThan(u32, info.field_names.len);
    comptime assert(info.layout == .@"extern"); // Laid out as in the file
    inline for (info.field_names, info.field_types, 0..) |field_name, field_type, index| {
        if (index == chosen) {
            const at = @offsetOf(Record, field_name);
            const size = @sizeOf(field_type);
            const old = std.mem.readVarInt(u64, bytes[at..][0..size], .little);
            const new: u64 = switch (random.uintLessThan(u8, 4)) {
                0 => old +% 1,
                1 => old -% 1,
                2 => std.math.maxInt(u64),
                else => random.int(u64),
            };
            std.mem.writeVarPackedInt(bytes[at..][0..size], 0, size * 8, new, .little);
            assert(at + size <= bytes.len);
        }
    }
}

/// A file of an archive written: its name and contents, and how it's kept: stored,
/// deflated in a random structure, or as the deflate data `encoded` given.
pub const File = struct {
    name: []const u8,
    contents: []const u8,
    deflated: bool,
    encoded: ?[]const u8 = null,
};

/// The archive written again from its files, each stored or deflated in a random block
/// structure, its sizes before or after its data.
fn written_again(alloc: Allocator, random: *std.Random, source: []const u8) ![]const u8 {
    const list = core.zip.entries(alloc, source) catch return source;
    assert(list.len <= std.math.maxInt(u32));
    var files: [entries_max]File = undefined;
    var count: u32 = 0;
    for (list) |*entry| {
        if (count == entries_max) break;
        const contents = core.zip.read(alloc, entry) catch continue;
        const deflated = random.uintLessThan(u8, 4) != 0;
        files[count] = .{ .name = entry.name, .contents = contents, .deflated = deflated };
        count += 1;
    }
    assert(count <= entries_max);
    return written(alloc, random.*, files[0..count], random.boolean());
}

/// An archive of `list`: each file's local header and data, then the directory and the
/// end record. Each file is a plain one, readable by anyone, with no time.
pub fn written(
    alloc: Allocator,
    random: std.Random,
    list: []const File,
    sizes_after: bool,
) ![]const u8 {
    assert(list.len <= entries_max);
    var archive: core.zip_write.Archive = .{};
    for (list) |file| {
        var data: std.ArrayList(u8) = .empty;
        if (file.encoded) |encoded| {
            try data.appendSlice(alloc, encoded);
        } else if (file.deflated) {
            try deflate.write(alloc, random, file.contents, &data);
        } else {
            try data.appendSlice(alloc, file.contents);
        }
        try archive.add(alloc, .{
            .name = file.name,
            .contents = file.contents,
            .method = if (file.deflated) .deflate else .store,
            .data = data.items,
            .mode = core.zip_write.mode_file | 0o644,
            .time = 0,
            .sizes_after = sizes_after,
        });
    }
    const whole = try archive.finish(alloc);
    assert(whole.len >= @sizeOf(EndRecord));
    return whole;
}

test "a short run of damaged archives and every regression: none crashes, hangs or leaks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const kept = try regressions.all(arena.allocator());
    const tally = try common.fuzz_format(Format, &test_run, kept);
    try std.testing.expect(tally.counts.get(.read) > 0);
    try std.testing.expect(tally.counts.get(.refused) > 0);
}

const test_run: common.Run = .{
    .io = std.testing.io,
    .format = "zip",
    .iterations = 300,
    .seed = 0x7a6970,
    .corpus = &.{},
    .input_ms_max = 2000,
    .verbose = false,
};
