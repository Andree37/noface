//! Reading files out of a zip archive held in memory, as an EPUB is.
//! Only what EPUBs use: stored and deflated files, no encryption, no zip64.
const std = @import("std");
const inflate = @import("../base/inflate.zig");

/// A zip entry's general-purpose flag bit 0: the entry is encrypted, unreadable here.
const flag_encrypted = 1;
const assert = std.debug.assert;

pub const Entry = struct {
    name: []const u8,
    method: u16, // 0 stored, 8 deflated
    data: []const u8, // The file's bytes as stored in the archive
    size: u32, // Its size once read
};

const method_stored = 0;
const method_deflated = 8;
/// An entry's size is 32 bits in a zip without zip64: the only limit on a file in a book.
pub const size_max = std.math.maxInt(u32);
/// Offsets in a zip without zip64 are 32 bits: an archive past them isn't one noface reads.
const archive_size_max = std.math.maxInt(u32);

const end_record_size = 22;
const end_comment_size_max = std.math.maxInt(u16);
const central_header_size = 46;
const local_header_size = 30;

comptime {
    assert(size_max <= std.math.maxInt(u32)); // An entry's size is a u32
    assert(std.zip.end_record_sig.len == 4);
    assert(std.zip.central_file_header_sig.len == 4);
    assert(std.zip.local_file_header_sig.len == 4);
    // Each record holds its signature and every field read from it
    assert(end_record_size >= 20);
    assert(central_header_size >= 46);
    assert(local_header_size >= 30);
}

/// The end-of-archive record: 22 bytes, maybe followed by a comment of up to 64 KB,
/// so it's searched for from the end. (Zig 0.17's own std.zip.findBuffer doesn't compile.)
fn end_record(data: []const u8) ?*const [end_record_size]u8 {
    if (data.len < end_record_size) return null;
    const highest = data.len - end_record_size;
    const lowest = data.len -| (end_record_size + end_comment_size_max);
    assert(lowest <= highest);
    for (0..highest - lowest + 1) |back| {
        const at = highest - back;
        assert(at >= lowest);
        if (std.mem.eql(u8, data[at..][0..4], &std.zip.end_record_sig)) {
            return data[at..][0..end_record_size];
        }
    }
    return null;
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
    const count = std.mem.readInt(u16, end[10..12], .little);
    const size = std.mem.readInt(u32, end[12..16], .little);
    const start = std.mem.readInt(u32, end[16..20], .little);
    if (start > data.len) return error.Truncated;
    if (size > data.len - start) return error.Truncated;
    const bytes = data[start..][0..size];
    assert(bytes.len == size);
    return .{ .start = start, .bytes = bytes, .count = count };
}

/// Every file in the archive, from its central directory: its headers one after
/// another, read inside the directory's own bytes (`directory`, what `format.print`
/// hashes), which they must fill exactly.
pub fn entries(alloc: std.mem.Allocator, data: []const u8) ![]Entry {
    const dir = try directory(data);
    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(alloc);
    var rest = dir.bytes;
    for (0..dir.count) |_| {
        if (rest.len < central_header_size) return error.Truncated;
        const header = rest[0..central_header_size];
        if (!std.mem.eql(u8, header[0..4], &std.zip.central_file_header_sig)) {
            return error.Truncated;
        }
        const name_length = std.mem.readInt(u16, header[28..30], .little);
        const extra_length = std.mem.readInt(u16, header[30..32], .little);
        const comment_length = std.mem.readInt(u16, header[32..34], .little);
        const record_size = @as(u32, central_header_size) + name_length + extra_length +
            comment_length;
        if (record_size > rest.len) return error.Truncated;
        const name = rest[central_header_size..][0..name_length];
        rest = rest[record_size..];
        const flags = std.mem.readInt(u16, header[8..10], .little);
        if (flags & flag_encrypted != 0) continue;
        const compressed = std.mem.readInt(u32, header[20..24], .little);
        const local = std.mem.readInt(u32, header[42..46], .little);
        const stored = entries_stored(data, local, compressed) orelse continue;
        try out.append(alloc, .{
            .name = name,
            .method = std.mem.readInt(u16, header[10..12], .little),
            .data = stored,
            .size = std.mem.readInt(u32, header[24..28], .little),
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
    if (@as(u64, local) + local_header_size > data.len) return null;
    const header = data[local..];
    if (!std.mem.eql(u8, header[0..4], &std.zip.local_file_header_sig)) return null;
    const name_length = std.mem.readInt(u16, header[26..28], .little);
    const extra_length = std.mem.readInt(u16, header[28..30], .little);
    const start = @as(u64, local) + local_header_size + name_length + extra_length;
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
    return e.method == method_deflated;
}

/// A stored file's bytes, in the archive itself: nothing is copied. Null for a file
/// deflated or kept some other way, or whose sizes don't agree.
pub fn stored_bytes(e: *const Entry) ?[]const u8 {
    assert(e.size <= size_max);
    assert(e.data.len <= archive_size_max);
    if (e.method != method_stored) return null;
    if (e.data.len != e.size) return null;
    return e.data;
}

/// A file's contents: a stored one's bytes in the archive, not a copy, or a deflated
/// one inflated into `alloc`.
pub fn read(alloc: std.mem.Allocator, e: *const Entry) ![]const u8 {
    assert(e.size <= size_max);
    const contents = switch (e.method) {
        method_stored => stored_bytes(e) orelse return error.Corrupt,
        method_deflated => try read_deflated(alloc, e),
        else => return error.Unsupported,
    };
    assert(contents.len == e.size);
    return contents;
}

fn read_deflated(alloc: std.mem.Allocator, e: *const Entry) ![]u8 {
    assert(e.method == method_deflated);
    assert(e.size <= size_max);
    const out = try alloc.alloc(u8, e.size);
    errdefer alloc.free(out);
    try inflate.exact(alloc, e.data, out);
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
    const count_at = end_at + 10; // The end record follows the directory here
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
