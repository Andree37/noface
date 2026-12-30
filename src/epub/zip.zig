//! Reading files out of a zip archive held in memory, as an EPUB is.
//! Only what EPUBs use: stored and deflated files, no encryption, no zip64.
const std = @import("std");
const inflate = @import("../base/inflate.zig");
const records = @import("../base/record.zig");
const assert = std.debug.assert;

pub const Entry = struct {
    name: []const u8,
    method: Method,
    data: []const u8, // The file's bytes as stored in the archive
    size: u32, // Its size once read
};

/// How a file is kept: stored or deflated are the ones read.
pub const Method = std.zip.CompressionMethod;
/// An entry's size is 32 bits in a zip without zip64: the only limit on a file in a book.
pub const size_max = std.math.maxInt(u32);
/// Offsets in a zip without zip64 are 32 bits: an archive past them isn't one noface reads.
const archive_size_max = std.math.maxInt(u32);

/// The archive's records, as the format lays them out (APPNOTE 4.3): the end record,
/// the central directory's header for each file, and the local header before its data.
const EndRecord = std.zip.EndRecord;
const CentralHeader = std.zip.CentralDirectoryFileHeader;
const LocalHeader = std.zip.LocalFileHeader;
const end_comment_size_max = std.math.maxInt(u16);

comptime {
    assert(size_max <= std.math.maxInt(u32)); // An entry's size is a u32
    assert(@sizeOf(EndRecord) == 22);
    assert(@sizeOf(CentralHeader) == 46);
    assert(@sizeOf(LocalHeader) == 30);
}

/// The end-of-archive record: maybe followed by a comment of up to 64 KB, so it's
/// searched for from the end. Its signature's bytes can stand in a comment, a whole
/// record's too, and some archives carry bytes past their record (a line feed, a
/// sector's zeros), which other readers read past. So the record is the one that places
/// its directory as an archive's own (`places_directory`): the one whose comment runs to
/// the archive's end first, else the last before it. A damaged archive with none such
/// still ends in its record: that one, read as far as it reads, so the book is listed
/// and turned down by name. (Zig 0.17's own std.zip.findBuffer doesn't compile.)
fn end_record(data: []const u8) ?EndRecord {
    if (data.len < @sizeOf(EndRecord)) return null;
    const highest = data.len - @sizeOf(EndRecord);
    const lowest = data.len -| (@sizeOf(EndRecord) + end_comment_size_max);
    assert(lowest <= highest);
    var placing_last: ?EndRecord = null;
    var ending: ?EndRecord = null;
    for (0..highest - lowest + 1) |back| {
        const at = highest - back;
        assert(at >= lowest);
        if (!std.mem.eql(u8, data[at..][0..4], &std.zip.end_record_sig)) continue;
        const record = records.read(EndRecord, data[at..], .little);
        const ends = at + @sizeOf(EndRecord) + @as(u64, record.comment_len) == data.len;
        if (places_directory(data, at, &record)) {
            if (ends) return record;
            if (placing_last == null) placing_last = record;
        } else {
            if (ends and ending == null) ending = record;
        }
    }
    return placing_last orelse ending;
}

/// Whether the end record at `at` places its directory as an archive's own does: ending
/// where the record starts, and starting with a file's header. An archive of no files
/// holds no book, and its record would be one a comment could hold whole.
// usize: an index into the archive's bytes, as `end_record` finds it
fn places_directory(data: []const u8, at: usize, record: *const EndRecord) bool {
    assert(at + @sizeOf(EndRecord) <= data.len);
    assert(std.mem.eql(u8, data[at..][0..4], &std.zip.end_record_sig));
    const start: u64 = record.central_directory_offset;
    const size: u64 = record.central_directory_size;
    if (start + size != at) return false;
    const signature = &std.zip.central_file_header_sig;
    if (size < signature.len) return false;
    return std.mem.eql(u8, data[@intCast(start)..][0..signature.len], signature);
}

/// Whether `data` is a zip as this reader reads one: an end-of-archive record found
/// from the end, whatever comes first (a split archive's marker, say).
pub fn is_zip(data: []const u8) bool {
    return end_record(data) != null;
}

/// The archive's central directory, as its end-of-archive record places it: where it
/// starts, its bytes (every file's header, each with its CRC-32 and sizes), and how
/// many files it lists.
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

/// Every file in the archive, from its central directory: its headers one after
/// another, read inside the directory's own bytes (`directory`, what `format.print`
/// hashes), which they must fill exactly.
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
        // An encrypted file is unreadable here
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
    // Every header the end record counted, and nothing else: a count that disagrees
    // with the directory's size is a damaged archive
    if (rest.len != 0) return error.Truncated;
    assert(out.items.len <= dir.count);
    return out.toOwnedSlice(alloc);
}

/// A file's bytes as stored, after its local header, whose own name and extra lengths
/// can differ from the central directory's. Null when they don't lie in the archive.
fn entries_stored(data: []const u8, local: u32, compressed: u32) ?[]const u8 {
    assert(data.len <= archive_size_max);
    // In 64 bits: `local` comes from the file, and on a 32-bit device an offset
    // near 4 GB plus the header would overflow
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

/// A stored file's bytes, in the archive itself: nothing is copied. Null for a file
/// deflated or kept some other way, or whose sizes don't agree.
pub fn stored_bytes(e: *const Entry) ?[]const u8 {
    assert(e.size <= size_max);
    assert(e.data.len <= archive_size_max);
    if (e.method != .store) return null;
    if (e.data.len != e.size) return null;
    return e.data;
}

/// The contents, as `read` gives them, of the file named `name`.
pub fn read_named(alloc: std.mem.Allocator, list: []const Entry, name: []const u8) ![]const u8 {
    assert(list.len <= std.math.maxInt(u16)); // An archive's count of files is 16 bits
    const entry = find(list, name) orelse return error.MissingFile;
    return read(alloc, &entry);
}

/// A file's contents: a stored one's bytes in the archive, not a copy, or a deflated
/// one inflated into `alloc`.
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
    // A size the data can't make is the archive's damage, not a file too large
    if (!inflate.could_inflate_to(e.data.len, e.size)) return error.Corrupt;
    const out = try alloc.alloc(u8, e.size);
    errdefer alloc.free(out);
    try inflate.exact(e.data, out);
    return out;
}

const sample = @embedFile("testdata/sample.zip");

test "stored and deflated files come out whole" {
    const alloc = std.testing.allocator;
    const list = try entries(alloc, sample);
    defer alloc.free(list);
    try std.testing.expectEqual(@as(usize, 3), list.len);
    const mime = try read(alloc, &find(list, "mimetype").?);
    // Stored: the archive's own bytes, not a copy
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
    assert(comment_length_offset + @sizeOf(u16) == @sizeOf(EndRecord)); // Its last field
    assert(directory_offset_offset + @sizeOf(u32) == comment_length_offset);
}

/// The sample with `comment` after its end record, which says the comment is
/// `comment_length` bytes long.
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

/// An end record as a comment may hold one: its signature, then its fields all `fill`
/// but its comment length, none.
fn test_fake_record(fill: u8) [@sizeOf(EndRecord)]u8 {
    var fake: [@sizeOf(EndRecord)]u8 = @splat(fill);
    @memcpy(fake[0..std.zip.end_record_sig.len], &std.zip.end_record_sig);
    std.mem.writeInt(u16, fake[comment_length_offset..][0..2], 0, .little);
    return fake;
}

test "an archive with bytes after its end record is read, as other readers read it" {
    // A line feed, as a file passed through a text tool may end
    try test_read_whole(&test_commented("\n", 0));
    // A sector's zeros, as a copy padded to its disk's sectors ends
    try test_read_whole(&test_commented(&@as([512]u8, @splat(0)), 0));
    // A comment said longer than what's there, or shorter
    try test_read_whole(&test_commented("short", 9));
    try test_read_whole(&test_commented("longer", 3));
}

test "a comment holding an end record's signature, or a whole record, isn't the record" {
    // The signature and bytes that make no record of it
    const signature_only = "PK\x05\x06 ends here";
    try test_read_whole(&test_commented(signature_only, signature_only.len));
    // A record of the comment's own, pointing nowhere, its comment running to the end
    // as the archive's own does: the archive's own, before it, is read
    const pointing_nowhere = comptime test_fake_record(0xff);
    try test_read_whole(&test_commented(&pointing_nowhere, pointing_nowhere.len));
    try test_read_whole(&test_commented(&pointing_nowhere, 0));
    // One placing a directory of no files right where it stands
    const empty = comptime placed: {
        var record = test_fake_record(0);
        std.mem.writeInt(u32, record[directory_offset_offset..][0..4], sample.len, .little);
        break :placed record;
    };
    try test_read_whole(&test_commented(&empty, empty.len));
    try test_read_whole(&test_commented(&empty, 0));
}

test "a damaged archive's own record is still read, so it's turned down by name" {
    // Its directory placed nowhere: no record places one, but the archive still ends in
    // its own, so it's a zip, a damaged one
    var damaged: [sample.len]u8 = sample.*;
    std.mem.writeInt(u32, damaged[sample_directory_offset_at..][0..4], 0, .little);
    try std.testing.expect(is_zip(&damaged));
    try std.testing.expectError(error.Truncated, entries(std.testing.allocator, &damaged));
    // Cut inside its record, nothing is left of one
    try std.testing.expect(!is_zip(sample[0 .. sample.len - 1]));
}

/// An archive as Go's archive/zip writes one: each deflated file ends with an empty
/// final block after its last byte, its sizes after its data, and one file deflated from
/// nothing at all. Three files: the mimetype stored, "hello " 1000 times, and nothing.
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
    // As a fuzzed book of 1.5 KB said of a file of its: 2 GB, which took seconds to
    // be given and inflated into
    text.size = 2_227_896_541;
    try std.testing.expect(!inflate.could_inflate_to(text.data.len, text.size));
    try std.testing.expectError(error.Corrupt, read(std.testing.failing_allocator, &text));
    text.size = @intCast(text.data.len * inflate.expansion_max + 1);
    try std.testing.expectError(error.Corrupt, read(std.testing.failing_allocator, &text));
}

test "random and broken archives are refused, never crash" {
    var prng = std.Random.DefaultPrng.init(0x7a6970);
    const random = prng.random();
    var buf: [1024]u8 = undefined;
    const alloc = std.testing.allocator;
    for (0..3000) |round| {
        const len = @min(sample.len, buf.len);
        @memcpy(buf[0..len], sample[0..len]);
        // Damage a few bytes of a real archive, so parsing gets deep before it breaks.
        for (0..1 + round % 6) |_| buf[random.uintLessThan(usize, len)] = random.int(u8);
        const list = entries(alloc, buf[0..len]) catch continue;
        defer alloc.free(list);
        for (list) |e| {
            const got = read(alloc, &e) catch continue;
            if (deflated(&e)) alloc.free(got);
        }
    }
}

test "the files are read from inside the directory, which they fill exactly" {
    const alloc = std.testing.allocator;
    const dir = try directory(sample);
    const end_at = dir.start + dir.bytes.len;
    var copy: [sample.len]u8 = sample.*;
    // The end record follows the directory here
    const count_at = end_at + @offsetOf(EndRecord, "record_count_total");
    try std.testing.expect(std.mem.eql(u8, copy[end_at..][0..4], &std.zip.end_record_sig));
    // One file counted more than the directory holds: the walk would run on into the
    // end record
    std.mem.writeInt(u16, copy[count_at..][0..2], dir.count + 1, .little);
    try std.testing.expectError(error.Truncated, entries(alloc, &copy));
    // One fewer: the directory's last header is left over
    std.mem.writeInt(u16, copy[count_at..][0..2], dir.count - 1, .little);
    try std.testing.expectError(error.Truncated, entries(alloc, &copy));
    std.mem.writeInt(u16, copy[count_at..][0..2], dir.count, .little);
    const list = try entries(alloc, &copy);
    alloc.free(list);
}
