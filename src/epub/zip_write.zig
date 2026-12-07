//! Zip archives written whole in memory (APPNOTE 4.3), with std.zip's records: each
//! file's local header and its data as kept, then the central directory and the end
//! record that places it. Without zip64, as the reader (zip.zig) reads them: an archive
//! stays under 4 GB and 65535 files. Each file says it was made on Unix, so unzip
//! keeps its mode. Written for noface's package, and for the tests and fuzzers that
//! give the reader archives of their own.
const std = @import("std");
const assert = std.debug.assert;
const records = @import("../base/record.zig");
const zip = @import("zip.zig");

const LocalHeader = std.zip.LocalFileHeader;
const CentralHeader = std.zip.CentralDirectoryFileHeader;
const EndRecord = std.zip.EndRecord;

/// What a file needs to be read: version 2.0, deflate's.
const version_needed = 20;
/// Made by Unix (3), version 3.0: so unzip keeps each file's mode.
const version_made_by = (3 << 8) | 30;
/// The general-purpose flag saying a file's sizes and checksum follow its data.
const flag_sizes_after: u16 = 1 << 3;
/// What follows the data of a file whose sizes come after it: a signature, its checksum,
/// then its sizes, as Go's archive/zip writes them.
const sizes_after_signature = [4]u8{ 'P', 'K', 7, 8 };
const sizes_after_size = sizes_after_signature.len + 3 * @sizeOf(u32);
/// MS-DOS's attribute for a folder, in the low byte of an entry's external attributes,
/// a Unix mode in their high half.
const dos_folder_attribute = 0x10;
/// A Unix mode's file type: a plain file's, or a folder's.
pub const mode_file = 0o100000;
pub const mode_folder = 0o040000;
const mode_type_bits = 0o170000;

comptime {
    assert(@sizeOf(LocalHeader) == 30);
    assert(@sizeOf(CentralHeader) == 46);
    assert(@sizeOf(EndRecord) == 22);
    assert(sizes_after_size == 16);
}

/// A file as the archive keeps it.
pub const File = struct {
    /// Its path in the archive: a folder's ends in '/'.
    name: []const u8,
    /// What it holds: its checksum and size are of these.
    contents: []const u8,
    method: std.zip.CompressionMethod,
    /// Its contents as kept: themselves when stored, deflate data when deflated.
    data: []const u8,
    /// Its Unix mode, its type (`mode_file` or `mode_folder`) and permissions.
    mode: u32,
    /// When it was last changed, in MS-DOS's form: the date in the high half, the time
    /// in the low.
    time: u32,
    /// Whether its sizes and checksum follow its data, zeros in its local header, as
    /// Go's archive/zip writes them, rather than in its local header.
    sizes_after: bool,
};

/// An archive being written: its files so far, and their directory entries, which
/// follow them once it's finished.
pub const Archive = struct {
    out: std.ArrayList(u8) = .empty,
    directory: std.ArrayList(u8) = .empty,
    count: u16 = 0,

    pub fn deinit(archive: *Archive, gpa: std.mem.Allocator) void {
        archive.out.deinit(gpa);
        archive.directory.deinit(gpa);
        archive.* = undefined;
    }

    /// Adds `file`: its local header, name and data now, its directory entry at the end.
    pub fn add(archive: *Archive, gpa: std.mem.Allocator, file: File) error{OutOfMemory}!void {
        assert(file.name.len > 0);
        assert(file.name.len <= std.math.maxInt(u16));
        assert(archive.count < std.math.maxInt(u16));
        const is_folder = file.name[file.name.len - 1] == '/';
        assert((file.mode & mode_type_bits == mode_folder) == is_folder);
        if (is_folder) assert(file.contents.len == 0);
        if (file.method == .store) assert(std.mem.eql(u8, file.data, file.contents));
        // No zip64: every offset and size in 32 bits
        const end = archive.out.items.len + @sizeOf(LocalHeader) + file.name.len +
            file.data.len + sizes_after_size;
        assert(end + archive.directory.items.len <= std.math.maxInt(u32));
        const offset: u32 = @intCast(archive.out.items.len);
        const sizes: Sizes = .{
            .checksum = std.hash.Crc32.hash(file.contents),
            .compressed = @intCast(file.data.len),
            .size = @intCast(file.contents.len),
        };
        const local = records.bytes_of(LocalHeader, local_header(&file, sizes), .little);
        try archive.out.appendSlice(gpa, &local);
        try archive.out.appendSlice(gpa, file.name);
        try archive.out.appendSlice(gpa, file.data);
        if (file.sizes_after) try append_sizes(gpa, &archive.out, sizes);
        const central = central_header(&file, sizes, offset, is_folder);
        try archive.directory.appendSlice(gpa, &records.bytes_of(CentralHeader, central, .little));
        try archive.directory.appendSlice(gpa, file.name);
        archive.count += 1;
        assert(archive.out.items.len > offset);
    }

    /// The archive whole: its files, their directory, then the end record placing it.
    /// Its memory is the caller's, from `gpa`; the archive is left empty.
    pub fn finish(archive: *Archive, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const directory_offset: u32 = @intCast(archive.out.items.len);
        const directory_size: u32 = @intCast(archive.directory.items.len);
        assert(directory_size >= @as(u64, archive.count) * @sizeOf(CentralHeader));
        try archive.out.appendSlice(gpa, archive.directory.items);
        const end: EndRecord = .{
            .signature = std.zip.end_record_sig,
            .disk_number = 0,
            .central_directory_disk_number = 0,
            .record_count_disk = archive.count,
            .record_count_total = archive.count,
            .central_directory_size = directory_size,
            .central_directory_offset = directory_offset,
            .comment_len = 0,
        };
        try archive.out.appendSlice(gpa, &records.bytes_of(EndRecord, end, .little));
        const whole = try archive.out.toOwnedSlice(gpa);
        archive.directory.deinit(gpa);
        archive.* = .{};
        assert(whole.len == directory_offset + directory_size + @sizeOf(EndRecord));
        return whole;
    }
};

/// A file's checksum and sizes, as its records give them.
const Sizes = struct { checksum: u32, compressed: u32, size: u32 };

/// The general-purpose flags: the one saying the sizes follow the data, or none.
fn flags_of(file: *const File) @FieldType(LocalHeader, "flags") {
    const bits: u16 = if (file.sizes_after) flag_sizes_after else 0;
    return @bitCast(bits);
}

fn local_header(file: *const File, sizes: Sizes) LocalHeader {
    // Sizes written after the data are zeros here, as Go writes them
    const none: Sizes = .{ .checksum = 0, .compressed = 0, .size = 0 };
    const said = if (file.sizes_after) none else sizes;
    return .{
        .signature = std.zip.local_file_header_sig,
        .version_needed_to_extract = version_needed,
        .flags = flags_of(file),
        .compression_method = file.method,
        .last_modification_time = @truncate(file.time),
        .last_modification_date = @intCast(file.time >> 16),
        .crc32 = said.checksum,
        .compressed_size = said.compressed,
        .uncompressed_size = said.size,
        .filename_len = @intCast(file.name.len),
        .extra_len = 0,
    };
}

fn central_header(file: *const File, sizes: Sizes, offset: u32, is_folder: bool) CentralHeader {
    const dos_attributes: u32 = if (is_folder) dos_folder_attribute else 0;
    return .{
        .signature = std.zip.central_file_header_sig,
        .version_made_by = version_made_by,
        .version_needed_to_extract = version_needed,
        .flags = flags_of(file),
        .compression_method = file.method,
        .last_modification_time = @truncate(file.time),
        .last_modification_date = @intCast(file.time >> 16),
        .crc32 = sizes.checksum,
        .compressed_size = sizes.compressed,
        .uncompressed_size = sizes.size,
        .filename_len = @intCast(file.name.len),
        .extra_len = 0,
        .comment_len = 0,
        .disk_number = 0,
        .internal_file_attributes = 0,
        .external_file_attributes = (file.mode << 16) | dos_attributes,
        .local_file_header_offset = offset,
    };
}

/// A file's sizes after its data: a signature, its checksum, then its sizes.
fn append_sizes(gpa: std.mem.Allocator, out: *std.ArrayList(u8), sizes: Sizes) !void {
    const start = out.items.len;
    try out.appendSlice(gpa, &sizes_after_signature);
    for ([_]u32{ sizes.checksum, sizes.compressed, sizes.size }) |value| {
        var bytes: [@sizeOf(u32)]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        try out.appendSlice(gpa, &bytes);
    }
    assert(out.items.len == start + sizes_after_size);
}

test "an archive written reads back whole, each file's mode and time kept" {
    const gpa = std.testing.allocator;
    var archive: Archive = .{};
    defer archive.deinit(gpa);
    try archive.add(gpa, .{
        .name = "folder/",
        .contents = "",
        .method = .store,
        .data = "",
        .mode = mode_folder | 0o755,
        .time = 0x5c6f_0000,
        .sizes_after = false,
    });
    const text = "a file's text";
    try archive.add(gpa, .{
        .name = "folder/text",
        .contents = text,
        .method = .store,
        .data = text,
        .mode = mode_file | 0o644,
        .time = 0x5c6f_0000,
        .sizes_after = true,
    });
    const whole = try archive.finish(gpa);
    defer gpa.free(whole);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const entries = try zip.entries(arena.allocator(), whole);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("folder/text", entries[1].name);
    try std.testing.expectEqualStrings(text, try zip.read(arena.allocator(), &entries[1]));
    // The directory keeps the mode in its high half, a folder's DOS bit in its low
    const directory = try zip.directory(whole);
    const first = records.read(CentralHeader, directory.bytes, .little);
    const second_at = @sizeOf(CentralHeader) + first.filename_len;
    const second = records.read(CentralHeader, directory.bytes[second_at..], .little);
    const folder_attributes = ((mode_folder | 0o755) << 16) | dos_folder_attribute;
    try std.testing.expectEqual(@as(u32, folder_attributes), first.external_file_attributes);
    const file_attributes = (mode_file | 0o644) << 16;
    try std.testing.expectEqual(@as(u32, file_attributes), second.external_file_attributes);
    try std.testing.expectEqual(std.hash.Crc32.hash(text), second.crc32);
    const date: u32 = first.last_modification_date;
    try std.testing.expectEqual(@as(u32, 0x5c6f_0000), date << 16);
}
