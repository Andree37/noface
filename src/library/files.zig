//! The files the library keeps on the user drive, read through buffers of fixed size
//! the caller owns: never a whole file in memory, however many books.
//!
//! The user drive is a slow FUSE file system, so a file is written once, start to end,
//! beside the one it replaces, and renamed over it when whole (sys/file.zig `Beside`).
//! A file in use is never cut short: it's replaced, so a reader holding the old one
//! keeps reading the old one.
const std = @import("std");
const assert = std.debug.assert;
const calls = @import("../sys/calls.zig");
const file = @import("../sys/file.zig");
const os = @import("../sys/os.zig");
const test_paths = @import("../sys/test_paths.zig");
const failed = os.failed;

/// The longest path the library names: the one limit sys/ writes and maps paths by.
pub const path_bytes_max = file.path_bytes_max;

/// Reads a file through `buffer`: a range the buffer holds is served from it, and any
/// other is read in, starting where it starts. Reading on through a file, each part is
/// read from the drive once.
pub const Reader = struct {
    fd: i32,
    buffer: []u8,
    size: u64,
    start: u64 = 0, // Where in the file `buffer` begins
    len: u32 = 0, // How much of `buffer` holds the file

    /// The file at `path`: `NotFound` when nothing is there, which is all that may be
    /// taken for "nothing saved yet"; `CantRead` when it's there but can't be read.
    pub fn open(path: [*:0]const u8, buffer: []u8) error{ NotFound, CantRead }!Reader {
        assert(path[0] != 0);
        assert(buffer.len > 0);
        const rc = calls.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (failed(rc)) return if (os.not_found(rc)) error.NotFound else error.CantRead;
        const fd: i32 = @intCast(rc);
        const facts = calls.facts(fd) orelse {
            _ = calls.close(fd); // Ignored: only read
            return error.CantRead;
        };
        return .{ .fd = fd, .buffer = buffer, .size = facts.size };
    }

    pub fn close(r: *Reader) void {
        assert(r.fd >= 0);
        _ = calls.close(r.fd); // Ignored: only read, so nothing is lost
        r.fd = -1;
    }

    /// The `len` bytes at `offset`, valid until the next read. An error when they run
    /// past the file's end (a file cut short, which the caller treats as damaged) or
    /// can't be read.
    pub fn read_at(r: *Reader, offset: u64, len: u32) ![]const u8 {
        assert(len <= r.buffer.len);
        assert(r.fd >= 0);
        if (offset + len > r.size) return error.Truncated;
        const held = offset >= r.start and offset + len <= r.start + r.len;
        if (!held) try r.fill(offset);
        const at: u32 = @intCast(offset - r.start);
        assert(at + len <= r.len);
        return r.buffer[at..][0..len];
    }

    /// Reads into the buffer as much of the file as fits, from `offset`.
    fn fill(r: *Reader, offset: u64) !void {
        assert(offset <= r.size);
        const want: u32 = @intCast(@min(r.buffer.len, r.size - offset));
        r.len = 0;
        r.start = offset;
        // Each read moves at least a byte, or ends: a file shorter than it was is damaged
        while (r.len < want) {
            const position: i64 = @intCast(offset + r.len);
            const got = calls.pread(r.fd, r.buffer[r.len..want].ptr, want - r.len, position);
            if (failed(got) or got == 0) return error.CantRead;
            r.len += @intCast(got);
        }
        assert(r.len == want);
    }
};

/// Reads a text file a line at a time through a `Reader`. A line longer than the
/// buffer is passed over (and counted): none of noface's files has one.
pub const Lines = struct {
    reader: Reader,
    at: u64 = 0, // Where the next line starts
    line_at: u64 = 0, // Where the line `next` gave last starts
    skipped: u32 = 0, // Lines too long for the buffer, passed over

    /// The next line, without its line break, or null at the end. Valid until the next.
    pub fn next(l: *Lines) !?[]const u8 {
        assert(l.at <= l.reader.size);
        // Each pass that doesn't return moves on by at least a byte (a buffer, or to past
        // a line's break), so this many reach the end, where the last one returns
        const passes_max: u64 = l.reader.size - l.at + 1;
        var long = false;
        var pass: u64 = 0;
        while (pass < passes_max) : (pass += 1) {
            if (l.at == l.reader.size) return null;
            const want: u32 = @intCast(@min(l.reader.buffer.len, l.reader.size - l.at));
            const chunk = try l.reader.read_at(l.at, want);
            const start = l.at;
            const end = std.mem.indexOfScalar(u8, chunk, '\n') orelse {
                const last = l.at + chunk.len == l.reader.size;
                l.at += chunk.len;
                if (last and !long) { // The last line, without a break
                    l.line_at = start;
                    return chunk;
                }
                long = true; // Longer than the buffer: on to its end
                continue;
            };
            l.at += end + 1;
            if (!long) {
                l.line_at = start;
                return chunk[0..end];
            }
            l.skipped += 1;
            long = false;
        }
        unreachable; // Each pass moved on by a byte at least, so the end was reached
    }

    /// More than the lines left to read: one a byte, and one more for the end, as each
    /// `next` moves on through the file, so a loop calling `next` this many times reaches
    /// the end. Held to a u32, past any file noface reads.
    pub fn left_max(l: *const Lines) u32 {
        assert(l.at <= l.reader.size);
        const most: u32 = @intCast(@min(l.reader.size - l.at + 1, std.math.maxInt(u32)));
        assert(most > 0);
        return most;
    }

    pub fn close(l: *Lines) void {
        assert(l.reader.fd >= 0);
        l.reader.close();
        assert(l.reader.fd < 0);
    }
};

/// Writes `bytes` over the file at `path` at `offset`, in place: for a record that
/// changed. False when it couldn't be written whole.
pub fn write_at(path: [*:0]const u8, offset: u64, bytes: []const u8) bool {
    assert(path[0] != 0);
    assert(bytes.len > 0);
    const rc = calls.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (failed(rc)) return false;
    const fd: i32 = @intCast(rc);
    const wrote = calls.pwrite(fd, bytes.ptr, bytes.len, @intCast(offset));
    const closed = !failed(calls.close(fd));
    return closed and !failed(wrote) and wrote == bytes.len;
}

/// Removes the file at `path`, if there is one.
pub fn remove(path: [*:0]const u8) void {
    assert(path[0] != 0);
    assert(path[0] == '/'); // Never relative to wherever noface happens to run
    _ = calls.unlink(path); // Ignored: one that isn't there is as good as removed
}

test "a file written through a small buffer reads back through another" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "files");
    defer remove(path);
    var write_buffer: [7]u8 = undefined;
    var out: file.Beside = undefined;
    try out.create(path, &write_buffer);
    for (0..1000) |i| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, @intCast(i), .little);
        out.writer.write(&bytes);
    }
    const large: [20]u8 = @splat(0xaa);
    out.writer.write(&large); // Larger than the buffer
    try std.testing.expectEqual(@as(u64, 4020), try out.finish());
    try out.replace();
    var read_buffer: [64]u8 = undefined;
    var r = try Reader.open(path, &read_buffer);
    defer r.close();
    try std.testing.expectEqual(@as(u64, 4020), r.size);
    for ([_]u32{ 999, 0, 500, 501, 3 }) |i| {
        const bytes = try r.read_at(i * 4, 4);
        try std.testing.expectEqual(i, std.mem.readInt(u32, bytes[0..4], .little));
    }
    try std.testing.expectEqual(@as(u8, 0xaa), (try r.read_at(4019, 1))[0]);
    try std.testing.expectError(error.Truncated, r.read_at(4019, 2));
    try std.testing.expect(write_at(path, 0, &.{ 9, 0, 0, 0 }));
    r.len = 0; // What's buffered is from before the write
    try std.testing.expectEqual(@as(u8, 9), (try r.read_at(0, 1))[0]);
}

test "only a file that isn't there opens as not found" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "files-open");
    remove(path);
    var read_buffer: [8]u8 = undefined;
    try std.testing.expectError(error.NotFound, Reader.open(path, &read_buffer));
    // A link to itself is there but can't be opened, as on a drive that fails a read
    try std.testing.expect(!failed(calls.symlink(path, path)));
    defer remove(path);
    try std.testing.expectError(error.CantRead, Reader.open(path, &read_buffer));
}

test "lines longer than the buffer, one after another, are passed over to the end" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "files-lines");
    defer remove(path);
    // Each line exactly the buffer's size: its break is found a pass later, a byte on,
    // so one call passes over all three in more passes than the file has buffers
    try std.testing.expect(file.write_small(path, "aaaa\nbbbb\ncccc\n"));
    var read_buffer: [4]u8 = undefined;
    var lines: Lines = .{ .reader = try Reader.open(path, &read_buffer) };
    defer lines.close();
    try std.testing.expectEqual(null, try lines.next());
    try std.testing.expectEqual(@as(u32, 3), lines.skipped);
}
