//! Reading files out of a zip archive held in memory, as an EPUB is: stored and deflated
//! ones, the archive without encryption or zip64.
const std = @import("std");
const inflate = @import("../base/inflate.zig");
const records = @import("../base/record.zig");
const assert = std.debug.assert;

pub const Entry = struct {
    name: []const u8,
    method: Method,
    /// The file's bytes as stored in the archive, the archive's own.
    data: []const u8,
    /// Its size once read.
    size: u32,
};

/// How a file is kept: stored or deflated are the ones read.
pub const Method = std.zip.CompressionMethod;
/// An entry's size is 32 bits in a zip without zip64: the only limit on a file in a book.
pub const size_max = std.math.maxInt(u32);
/// The most an archive holds: offsets in a zip without zip64 are 32 bits.
const archive_size_max = std.math.maxInt(u32);
/// The most files an archive holds: a zip without zip64 counts them in 16 bits.
pub const files_max = std.math.maxInt(u16);

/// The archive's records (APPNOTE 4.3): the end record, the central directory's header for
/// each file, and the local header before its data.
const EndRecord = std.zip.EndRecord;
const CentralHeader = std.zip.CentralDirectoryFileHeader;
const LocalHeader = std.zip.LocalFileHeader;
const end_comment_size_max = std.math.maxInt(u16);

comptime {
    assert(size_max <= std.math.maxInt(u32));
    assert(@sizeOf(EndRecord) == 22);
    assert(@sizeOf(CentralHeader) == 46);
    assert(@sizeOf(LocalHeader) == 30);
}

/// The end record (APPNOTE 4.3.16): the last that places its directory as an archive's own
/// does, one ending with the archive first, or failing that one that does end with it.
fn end_record(data: []const u8) ?EndRecord {
    const tail_max = @sizeOf(EndRecord) + end_comment_size_max;
    const before_tail = data.len -| tail_max;
    const tail = data[before_tail..];
    if (tail.len < @sizeOf(EndRecord)) return null;
    var placing_last: ?EndRecord = null;
    var ending_last: ?EndRecord = null;
    var after: u32 = @intCast(tail.len - @sizeOf(EndRecord) + 1);
    while (after > 0) : (after -= 1) {
        const at = after - 1;
        if (!std.mem.eql(u8, tail[at..][0..4], &std.zip.end_record_sig)) continue;
        const record = records.read(EndRecord, tail[at..], .little);
        const ends = @as(u64, at) + @sizeOf(EndRecord) + record.comment_len == tail.len;
        const places = places_directory(data[0 .. before_tail + at], &record);
        if (ends and places) return record;
        if (places and placing_last == null) placing_last = record;
        if (ends and ending_last == null) ending_last = record;
    }
    return placing_last orelse ending_last;
}

/// Whether an end record after `files`, the archive up to it, places its directory as an
/// archive's own does: ending where the record starts, and starting with a file's header.
fn places_directory(files: []const u8, record: *const EndRecord) bool {
    const start: u64 = record.central_directory_offset;
    const size: u64 = record.central_directory_size;
    if (start + size != files.len) return false;
    const signature = &std.zip.central_file_header_sig;
    if (size < signature.len) return false;
    return std.mem.eql(u8, files[@intCast(start)..][0..signature.len], signature);
}

/// Whether `data` is a zip as this reader reads one: an end-of-archive record found from the
/// end, whatever comes first.
pub fn is_zip(data: []const u8) bool {
    return end_record(data) != null;
}

/// The archive's central directory, as its end record places it: where it starts, its bytes
/// (every file's header), and how many files it lists.
pub const Directory = struct { start: u32, bytes: []const u8, count: u16 };

/// The central directory of the zip in `data`, as `Directory` says.
pub fn directory(data: []const u8) error{ NotZip, Truncated }!Directory {
    if (data.len > archive_size_max) return error.NotZip;
    const end = end_record(data) orelse return error.NotZip;
    assert(data.len >= @sizeOf(EndRecord));
    const count = end.record_count_total;
    const size = end.central_directory_size;
    const start = end.central_directory_offset;
    if (start > data.len) return error.Truncated;
    if (size > data.len - start) return error.Truncated;
    const bytes = data[start..][0..size];
    assert(bytes.len == size);
    assert(@as(u64, start) + size <= data.len);
    return .{ .start = start, .bytes = bytes, .count = count };
}

/// Every file in the archive that isn't encrypted, from its central directory, whose headers
/// must fill the directory's own bytes exactly.
pub fn entries(alloc: std.mem.Allocator, data: []const u8) ![]Entry {
    const dir = try directory(data);
    assert(dir.bytes.len <= data.len);
    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(alloc);
    var rest = dir.bytes;
    for (0..dir.count) |_| {
        if (rest.len < @sizeOf(CentralHeader)) return error.Truncated;
        const header = records.read(CentralHeader, rest, .little);
        if (!std.mem.eql(u8, &header.signature, &std.zip.central_file_header_sig)) {
            return error.Truncated;
        }
        const record_size = @as(u32, @sizeOf(CentralHeader)) + header.filename_len +
            header.extra_len + header.comment_len;
        if (record_size > rest.len) return error.Truncated;
        const name = rest[@sizeOf(CentralHeader)..][0..header.filename_len];
        rest = rest[record_size..];
        if (header.flags.encrypted) continue;
        const compressed = header.compressed_size;
        const local = header.local_file_header_offset;
        const stored = entries_stored(data, local, compressed) orelse continue;
        try out.append(alloc, .{
            .name = name,
            .method = header.compression_method,
            .data = stored,
            .size = header.uncompressed_size,
        });
    }
    const headers_fill_it = rest.len == 0;
    if (!headers_fill_it) return error.Truncated;
    assert(out.items.len <= dir.count);
    return out.toOwnedSlice(alloc);
}

/// A file's bytes as stored, after its local header, whose own name and extra lengths
/// can differ from the central directory's. Null when they don't lie in the archive.
fn entries_stored(data: []const u8, local: u32, compressed: u32) ?[]const u8 {
    assert(data.len <= archive_size_max);
    if (@as(u64, local) + @sizeOf(LocalHeader) > data.len) return null;
    const header = records.read(LocalHeader, data[local..], .little);
    if (!std.mem.eql(u8, &header.signature, &std.zip.local_file_header_sig)) return null;
    const start = @as(u64, local) + @sizeOf(LocalHeader) + header.filename_len +
        header.extra_len;
    if (start > data.len) return null;
    if (compressed > data.len - start) return null;
    const stored = data[@intCast(start)..][0..compressed];
    assert(stored.len == compressed);
    return stored;
}

/// The file named `name`, if the archive holds one.
pub fn find(list: []const Entry, name: []const u8) ?Entry {
    for (list) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    return null;
}

/// Whether the file is kept deflated, for `inflate`; else it's stored.
pub fn deflated(e: *const Entry) bool {
    assert(e.size <= size_max);
    assert(e.data.len <= archive_size_max);
    return e.method == .deflate;
}

/// A stored file's bytes, the archive's own: null for one kept some other way, or whose
/// sizes don't agree.
pub fn stored_bytes(e: *const Entry) ?[]const u8 {
    assert(e.size <= size_max);
    assert(e.data.len <= archive_size_max);
    if (e.method != .store) return null;
    if (e.data.len != e.size) return null;
    return e.data;
}

/// The contents, as `read` gives them, of the file named `name`.
pub fn read_named(alloc: std.mem.Allocator, list: []const Entry, name: []const u8) ![]const u8 {
    assert(list.len <= files_max);
    const entry = find(list, name) orelse return error.MissingFile;
    return read(alloc, &entry);
}

/// The contents, as `read` gives them, of the file named `name`: null for one missing, or
/// that can't be read.
pub fn read_if_sound(
    alloc: std.mem.Allocator,
    list: []const Entry,
    name: []const u8,
) error{OutOfMemory}!?[]const u8 {
    return read_named(alloc, list, name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// A file's contents: a stored one's the archive's own bytes, a deflated one's inflated into
/// `alloc`.
pub fn read(alloc: std.mem.Allocator, e: *const Entry) ![]const u8 {
    assert(e.size <= size_max);
    const contents = switch (e.method) {
        .store => stored_bytes(e) orelse return error.Corrupt,
        .deflate => try read_deflated(alloc, e),
        _ => return error.Unsupported,
    };
    assert(contents.len == e.size);
    return contents;
}

fn read_deflated(alloc: std.mem.Allocator, e: *const Entry) ![]u8 {
    assert(e.method == .deflate);
    assert(e.size <= size_max);
    if (!inflate.could_inflate_to(e.data.len, e.size)) return error.Corrupt;
    const out = try alloc.alloc(u8, e.size);
    errdefer alloc.free(out);
    try inflate.exact(e.data, out);
    return out;
}

const sample = @embedFile("testdata/sample.zip");

test "a stored file is read as the archive's own bytes, a deflated one comes out whole" {
    const alloc = std.testing.allocator;
    const list = try entries(alloc, sample);
    defer alloc.free(list);
    try std.testing.expectEqual(@as(usize, 3), list.len);
    const mime = try read(alloc, &find(list, "mimetype").?);
    try std.testing.expect(mime.ptr == stored_bytes(&find(list, "mimetype").?).?.ptr);
    try std.testing.expectEqualStrings("application/epub+zip", mime);
    const text = try read(alloc, &find(list, "OEBPS/a.txt").?);
    defer alloc.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "hello hello"));
    try std.testing.expectEqual(@as(usize, 35 * 3), text.len);
    try std.testing.expect(find(list, "nothing") == null);
}

/// Where an end record's comment length is, and where it says its directory starts.
const comment_length_offset = @offsetOf(EndRecord, "comment_len");
const directory_offset_offset = @offsetOf(EndRecord, "central_directory_offset");
/// Where the sample's end record starts: the sample has no comment after it.
const sample_end_record_at = sample.len - @sizeOf(EndRecord);
/// The sample's end record's comment length: the record ends with it.
const sample_comment_length_at = sample_end_record_at + comment_length_offset;
/// Where the sample's end record says its directory starts.
const sample_directory_offset_at = sample_end_record_at + directory_offset_offset;

comptime {
    assert(comment_length_offset + @sizeOf(u16) == @sizeOf(EndRecord));
    assert(directory_offset_offset + @sizeOf(u32) == comment_length_offset);
}

/// The sample with `comment` after its end record, said to be `comment_length` bytes long.
fn test_commented(
    comptime comment: []const u8,
    comment_length: u16,
) [sample.len + comment.len]u8 {
    comptime assert(sample[sample_comment_length_at] == 0);
    var copy: [sample.len + comment.len]u8 = undefined;
    @memcpy(copy[0..sample.len], sample);
    @memcpy(copy[sample.len..], comment);
    std.mem.writeInt(u16, copy[sample_comment_length_at..][0..2], comment_length, .little);
    assert(std.mem.eql(u8, copy[0..sample_comment_length_at], sample[0..sample_comment_length_at]));
    assert(std.mem.eql(u8, copy[sample.len..], comment));
    return copy;
}

/// Reads the archive's three files, as the sample holds them.
fn test_read_whole(data: []const u8) !void {
    assert(data.len >= sample.len);
    const alloc = std.testing.allocator;
    const list = try entries(alloc, data);
    defer alloc.free(list);
    assert(list.len <= data.len / @sizeOf(CentralHeader));
    try std.testing.expectEqual(3, list.len);
    const text = try read(alloc, &find(list, "OEBPS/a.txt").?);
    defer alloc.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "hello hello"));
}

/// An end record as a comment may hold one: its signature, then its fields all `fill`, its own
/// comment none.
fn test_fake_record(fill: u8) [@sizeOf(EndRecord)]u8 {
    var fake: [@sizeOf(EndRecord)]u8 = @splat(fill);
    @memcpy(fake[0..std.zip.end_record_sig.len], &std.zip.end_record_sig);
    std.mem.writeInt(u16, fake[comment_length_offset..][0..2], 0, .little);
    return fake;
}

test "an archive with bytes after its end record is read, as other readers read it" {
    const text_tool_line_feed = "\n";
    try test_read_whole(&test_commented(text_tool_line_feed, 0));
    const disk_sector: [512]u8 = @splat(0);
    try test_read_whole(&test_commented(&disk_sector, 0));
}

test "an archive's comment may be longer or shorter than it's said to be" {
    try test_read_whole(&test_commented("short", 9));
    try test_read_whole(&test_commented("longer", 3));
}

test "a comment holding an end record's signature, or a whole record, isn't the record" {
    const signature_only = "PK\x05\x06 ends here";
    try test_read_whole(&test_commented(signature_only, signature_only.len));
    const pointing_nowhere = comptime test_fake_record(0xff);
    const placing_no_files = comptime placed: {
        var record = test_fake_record(0);
        std.mem.writeInt(u32, record[directory_offset_offset..][0..4], sample.len, .little);
        break :placed record;
    };
    inline for (.{ pointing_nowhere, placing_no_files }) |fake| {
        try test_read_whole(&test_commented(&fake, fake.len));
        try test_read_whole(&test_commented(&fake, 0));
    }
}

test "an archive whose directory is placed nowhere is still a zip, a damaged one" {
    var damaged: [sample.len]u8 = sample.*;
    std.mem.writeInt(u32, damaged[sample_directory_offset_at..][0..4], 0, .little);
    try std.testing.expect(is_zip(&damaged));
    try std.testing.expectError(error.Truncated, entries(std.testing.allocator, &damaged));
}

test "an archive cut inside its end record is no zip" {
    try std.testing.expect(!is_zip(sample[0 .. sample.len - 1]));
}

/// An archive of three files as Go's archive/zip writes one: deflated files end with an empty
/// block, their sizes after their data, and one is deflated from nothing at all.
const go_written = @embedFile("testdata/go_written.zip");

test "an archive written by Go's archive/zip is read whole" {
    const alloc = std.testing.allocator;
    const list = try entries(alloc, go_written);
    defer alloc.free(list);
    try std.testing.expectEqual(@as(usize, 3), list.len);
    const mime = try read(alloc, &find(list, "mimetype").?);
    try std.testing.expectEqualStrings("application/epub+zip", mime);
    const text_entry = find(list, "OEBPS/a.txt").?;
    try std.testing.expect(deflated(&text_entry));
    const text = try read(alloc, &text_entry);
    defer alloc.free(text);
    try std.testing.expectEqual(@as(usize, 6000), text.len);
    for (0..text.len / 6) |index| {
        try std.testing.expectEqualStrings("hello ", text[index * 6 ..][0..6]);
    }
    const empty_entry = find(list, "OEBPS/empty.css").?;
    try std.testing.expect(deflated(&empty_entry));
    const empty = try read(alloc, &empty_entry);
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "a deflated file said larger than its data can inflate to is corrupt, no memory taken" {
    const list = try entries(std.testing.allocator, sample);
    defer std.testing.allocator.free(list);
    var text = find(list, "OEBPS/a.txt").?;
    try std.testing.expect(deflated(&text));
    const two_gigabytes = 2_227_896_541;
    text.size = two_gigabytes;
    try std.testing.expect(!inflate.could_inflate_to(text.data.len, text.size));
    try std.testing.expectError(error.Corrupt, read(std.testing.failing_allocator, &text));
    text.size = @intCast(text.data.len * inflate.expansion_max + 1);
    try std.testing.expectError(error.Corrupt, read(std.testing.failing_allocator, &text));
}

test "random and broken archives are refused, some deep in, never crash" {
    var prng = std.Random.DefaultPrng.init(0x7a6970);
    const random = prng.random();
    var buf: [1024]u8 = undefined;
    const alloc = std.testing.allocator;
    for (0..3000) |round| {
        const len = @min(sample.len, buf.len);
        @memcpy(buf[0..len], sample[0..len]);
        for (0..1 + round % 6) |_| buf[random.uintLessThan(usize, len)] = random.int(u8);
        const list = entries(alloc, buf[0..len]) catch continue;
        defer alloc.free(list);
        for (list) |e| {
            const got = read(alloc, &e) catch continue;
            if (deflated(&e)) alloc.free(got);
        }
    }
}

test "a count of files other than the directory holds is damage" {
    const alloc = std.testing.allocator;
    const dir = try directory(sample);
    const end_record_at = dir.start + dir.bytes.len;
    var copy: [sample.len]u8 = sample.*;
    const count_at = end_record_at + @offsetOf(EndRecord, "record_count_total");
    try std.testing.expect(std.mem.eql(u8, copy[end_record_at..][0..4], &std.zip.end_record_sig));
    for ([_]u16{ dir.count + 1, dir.count - 1 }) |count| {
        std.mem.writeInt(u16, copy[count_at..][0..2], count, .little);
        try std.testing.expectError(error.Truncated, entries(alloc, &copy));
    }
    std.mem.writeInt(u16, copy[count_at..][0..2], dir.count, .little);
    const list = try entries(alloc, &copy);
    alloc.free(list);
}
