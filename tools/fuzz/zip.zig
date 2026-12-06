//! Zip archives made to break noface's zip reader: the starting files damaged byte by
//! byte (the more near the directory at their end), with one field of a record changed
//! (the end record's counts, sizes, offsets and comment length, a file's headers'
//! lengths, sizes, offset, flags and method), or written again from their files, each
//! stored or deflated in a random block structure, its sizes in its local header or
//! after its data as Go's archive/zip writes them. Every file of an archive is read: a
//! deflated one must read exactly as the standard library inflates its data, whenever
//! that inflates to its size, and never read when that doesn't.
const std = @import("std");
const builtin = @import("builtin");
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
/// The general-purpose flag saying a file's sizes and checksum follow its data.
const flag_sizes_after: u16 = 1 << 3;
const sizes_after_signature = [4]u8{ 'P', 'K', 7, 8 };
/// The version of the format the records say they need: 2.0, deflate's.
const version_needed = 20;
/// The end record, its directory and its files' headers are in an archive's last
/// bytes: half the damage goes there.
const tail_bytes = 600;
/// The most files of an archive written again: more than any starting file holds.
const entries_max = 64;
/// The largest file read out of a damaged archive: a damaged size can claim gigabytes.
const read_size_max = 8 << 20;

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
    for (list) |*entry| {
        if (entry.size > read_size_max) continue;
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
    const end = read_record(EndRecord, data[end_at..]);
    var at: u64 = end.central_directory_offset;
    const headers = @min(end.record_count_total, entries_max);
    const chosen = random.uintLessThan(u32, @max(headers, 1));
    // Each turn moves past one header and its names
    for (0..headers) |index| {
        if (at + @sizeOf(CentralHeader) > data.len) return data;
        const start: u32 = @intCast(at);
        const header = read_record(CentralHeader, data[start..]);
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

/// A record of the archive's, its numbers little-endian, at the start of `bytes`.
fn read_record(comptime Record: type, bytes: []const u8) Record {
    var record = std.mem.bytesToValue(Record, bytes[0..@sizeOf(Record)]);
    if (comptime builtin.cpu.arch.endian() == .big) std.mem.byteSwapAllFields(Record, &record);
    return record;
}

/// The record's bytes, its numbers little-endian.
fn record_bytes(comptime Record: type, record: Record) [@sizeOf(Record)]u8 {
    var copy = record;
    if (comptime builtin.cpu.arch.endian() == .big) std.mem.byteSwapAllFields(Record, &copy);
    return std.mem.toBytes(copy);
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
/// end record.
pub fn written(
    alloc: Allocator,
    random: std.Random,
    list: []const File,
    sizes_after: bool,
) ![]const u8 {
    assert(list.len <= entries_max);
    var out: std.ArrayList(u8) = .empty;
    var directory: std.ArrayList(u8) = .empty;
    for (list) |file| {
        const offset: u32 = @intCast(out.items.len);
        var data: std.ArrayList(u8) = .empty;
        if (file.encoded) |encoded| {
            try data.appendSlice(alloc, encoded);
        } else if (file.deflated) {
            try deflate.write(alloc, random, file.contents, &data);
        } else {
            try data.appendSlice(alloc, file.contents);
        }
        const sizes = Sizes{
            .checksum = std.hash.Crc32.hash(file.contents),
            .compressed = @intCast(data.items.len),
            .size = @intCast(file.contents.len),
        };
        const method: std.zip.CompressionMethod = if (file.deflated) .deflate else .store;
        const flags: u16 = if (sizes_after) flag_sizes_after else 0;
        const local = local_header(method, flags, @intCast(file.name.len), sizes, sizes_after);
        try out.appendSlice(alloc, &record_bytes(LocalHeader, local));
        try out.appendSlice(alloc, file.name);
        try out.appendSlice(alloc, data.items);
        if (sizes_after) try append_sizes(alloc, &out, sizes);
        const central = central_header(method, flags, @intCast(file.name.len), sizes, offset);
        try directory.appendSlice(alloc, &record_bytes(CentralHeader, central));
        try directory.appendSlice(alloc, file.name);
    }
    try append_end(alloc, &out, directory.items, @intCast(list.len));
    assert(out.items.len >= @sizeOf(EndRecord));
    return out.items;
}

/// A file's checksum and sizes, as its records give them.
const Sizes = struct { checksum: u32, compressed: u32, size: u32 };

fn local_header(
    method: std.zip.CompressionMethod,
    flags: u16,
    name_length: u16,
    sizes: Sizes,
    sizes_after: bool,
) LocalHeader {
    assert(flags & ~flag_sizes_after == 0);
    // Sizes written after the data are zeros here, as Go writes them
    const none = Sizes{ .checksum = 0, .compressed = 0, .size = 0 };
    const said = if (sizes_after) none else sizes;
    assert(said.size <= sizes.size);
    return .{
        .signature = std.zip.local_file_header_sig,
        .version_needed_to_extract = version_needed,
        .flags = @bitCast(flags),
        .compression_method = method,
        .last_modification_time = 0,
        .last_modification_date = 0,
        .crc32 = said.checksum,
        .compressed_size = said.compressed,
        .uncompressed_size = said.size,
        .filename_len = name_length,
        .extra_len = 0,
    };
}

fn central_header(
    method: std.zip.CompressionMethod,
    flags: u16,
    name_length: u16,
    sizes: Sizes,
    offset: u32,
) CentralHeader {
    assert(sizes.compressed <= std.math.maxInt(u32));
    assert(sizes.size <= std.math.maxInt(u32));
    return .{
        .signature = std.zip.central_file_header_sig,
        .version_made_by = version_needed,
        .version_needed_to_extract = version_needed,
        .flags = @bitCast(flags),
        .compression_method = method,
        .last_modification_time = 0,
        .last_modification_date = 0,
        .crc32 = sizes.checksum,
        .compressed_size = sizes.compressed,
        .uncompressed_size = sizes.size,
        .filename_len = name_length,
        .extra_len = 0,
        .comment_len = 0,
        .disk_number = 0,
        .internal_file_attributes = 0,
        .external_file_attributes = 0,
        .local_file_header_offset = offset,
    };
}

/// A file's sizes after its data, as Go's archive/zip writes them: a signature, its
/// checksum, then its sizes.
fn append_sizes(alloc: Allocator, out: *std.ArrayList(u8), sizes: Sizes) !void {
    // Deflate writes a block at least, and a stored file its bytes alone
    assert(sizes.compressed > 0 or sizes.size == 0);
    const start = out.items.len;
    try out.appendSlice(alloc, &sizes_after_signature);
    for ([_]u32{ sizes.checksum, sizes.compressed, sizes.size }) |value| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        try out.appendSlice(alloc, &bytes);
    }
    assert(out.items.len == start + sizes_after_signature.len + 3 * 4);
}

/// The directory, then the end record, which places it.
fn append_end(alloc: Allocator, out: *std.ArrayList(u8), directory: []const u8, count: u16) !void {
    assert(directory.len >= @as(u64, count) * @sizeOf(CentralHeader));
    const offset: u32 = @intCast(out.items.len);
    try out.appendSlice(alloc, directory);
    const end = EndRecord{
        .signature = std.zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = count,
        .record_count_total = count,
        .central_directory_size = @intCast(directory.len),
        .central_directory_offset = offset,
        .comment_len = 0,
    };
    try out.appendSlice(alloc, &record_bytes(EndRecord, end));
    assert(out.items.len == offset + directory.len + @sizeOf(EndRecord));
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
