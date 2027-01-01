//! The files the library keeps on the user drive, read through buffers of fixed size the
//! caller owns, however many books. A file is written once beside the one it replaces and
//! renamed over it when whole (sys/file.zig `Beside`), so a reader holding the old one keeps
//! reading the old one.
const std = @import("std");
const assert = std.debug.assert;
const calls = @import("../sys/calls.zig");
const file = @import("../sys/file.zig");
const os = @import("../sys/os.zig");
const test_paths = @import("../sys/test_paths.zig");
const failed = os.failed;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.library);

/// The longest path the library names: the one limit sys/ writes and maps paths by.
pub const path_bytes_max = file.path_bytes_max;

/// Reads a file through `buffer`, the caller's: a range the buffer holds is served from it,
/// and any other is read in, starting where it starts.
pub const Reader = struct {
    fd: i32,
    buffer: []u8,
    size: u64,
    /// Where in the file `buffer` begins.
    start: u64 = 0,
    /// How much of `buffer` holds the file.
    len: u32 = 0,

    /// The file at `path`: `NotFound` when nothing is there, `CantRead` when it's there but
    /// can't be read.
    pub fn open(path: [*:0]const u8, buffer: []u8) error{ NotFound, CantRead }!Reader {
        assert(path[0] != 0);
        assert(buffer.len > 0);
        const rc = calls.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (failed(rc)) return if (os.not_found(rc)) error.NotFound else error.CantRead;
        const fd: i32 = @intCast(rc);
        const facts = calls.facts(fd) orelse {
            close_read(fd);
            return error.CantRead;
        };
        return .{ .fd = fd, .buffer = buffer, .size = facts.size };
    }

    pub fn close(r: *Reader) void {
        assert(r.fd >= 0);
        close_read(r.fd);
        r.fd = -1;
    }

    /// The `len` bytes at `offset`, valid until the next read. `Truncated` when they run
    /// past the file's end, as in a file cut short.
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
        while (r.len < want) {
            const position: i64 = @intCast(offset + r.len);
            const got = calls.pread(r.fd, r.buffer[r.len..want].ptr, want - r.len, position);
            if (failed(got) or got == 0) return error.CantRead;
            assert(got <= want - r.len);
            r.len += @intCast(got);
        }
        assert(r.len == want);
    }
};

/// Reads a text file a line at a time through a `Reader`, passing over lines longer than
/// its buffer.
pub const Lines = struct {
    reader: Reader,
    /// Where the next line starts.
    at: u64 = 0,
    /// Where the line `next` gave last starts.
    line_at: u64 = 0,
    /// How many lines too long for the buffer were passed over.
    skipped: u32 = 0,

    /// The next line, without its line break, or null at the end. Valid until the next.
    pub fn next(l: *Lines) !?[]const u8 {
        assert(l.at <= l.reader.size);
        var too_long = false;
        while (l.at < l.reader.size) {
            const start = l.at;
            const want: u32 = @intCast(@min(l.reader.buffer.len, l.reader.size - start));
            const chunk = try l.reader.read_at(start, want);
            const line_break = std.mem.indexOfScalar(u8, chunk, '\n');
            l.at += if (line_break) |end| end + 1 else chunk.len;
            assert(l.at > start);
            const ended = line_break != null or l.at == l.reader.size;
            if (ended and !too_long) {
                l.line_at = start;
                return chunk[0 .. line_break orelse chunk.len];
            }
            if (ended) l.skipped += 1;
            too_long = !ended;
        }
        assert(l.at == l.reader.size);
        return null;
    }

    /// More than the calls of `next` that reach the end: one for each byte left, and one
    /// more, held to a u32.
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

/// Closes a file that was only read.
fn close_read(fd: i32) void {
    const rc = calls.close(fd);
    if (failed(rc)) log.warn("library: a file read didn't close: {t}", .{os.errno_of(rc)});
}

/// Writes `bytes` over the file at `path` at `offset`, in place. False when it couldn't be
/// written whole.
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
    assert(path[0] == '/');
    const rc = calls.unlink(path);
    if (!failed(rc) or os.not_found(rc)) return;
    log.warn("library: {s} couldn't be removed: {t}", .{ path, os.errno_of(rc) });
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
    const larger_than_buffer: [20]u8 = @splat(0xaa);
    comptime assert(larger_than_buffer.len > write_buffer.len);
    out.writer.write(&larger_than_buffer);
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
}

test "bytes written in place are read by a reader opened after" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "files-in-place");
    defer remove(path);
    try std.testing.expect(file.write_small(path, "abcd"));
    try std.testing.expect(write_at(path, 1, "XY"));
    var read_buffer: [8]u8 = undefined;
    var r = try Reader.open(path, &read_buffer);
    defer r.close();
    try std.testing.expectEqualStrings("aXYd", try r.read_at(0, 4));
}

test "only a file that isn't there opens as not found, a link to itself as unreadable" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "files-open");
    remove(path);
    var read_buffer: [8]u8 = undefined;
    try std.testing.expectError(error.NotFound, Reader.open(path, &read_buffer));
    try std.testing.expect(!failed(calls.symlink(path, path)));
    defer remove(path);
    try std.testing.expectError(error.CantRead, Reader.open(path, &read_buffer));
}

test "lines longer than the buffer, one after another, are passed over to the end" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "files-lines");
    defer remove(path);
    try std.testing.expect(file.write_small(path, "aaaa\nbbbb\ncccc\n"));
    var read_buffer: ["aaaa".len]u8 = undefined;
    var lines: Lines = .{ .reader = try Reader.open(path, &read_buffer) };
    defer lines.close();
    try std.testing.expectEqual(null, try lines.next());
    try std.testing.expectEqual(@as(u32, 3), lines.skipped);
}

test "a last line without a break is read, and one longer than the buffer passed over" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "files-last-line");
    defer remove(path);
    var read_buffer: [4]u8 = undefined;
    for ([_][]const u8{ "a\nbb", "a\nbbbbbb" }, [_]?[]const u8{ "bb", null }) |text, last| {
        try std.testing.expect(file.write_small(path, text));
        var lines: Lines = .{ .reader = try Reader.open(path, &read_buffer) };
        defer lines.close();
        try std.testing.expectEqualStrings("a", (try lines.next()).?);
        const read = try lines.next();
        try std.testing.expectEqual(last == null, read == null);
        if (last) |text_last| try std.testing.expectEqualStrings(text_last, read.?);
        try std.testing.expectEqual(@intFromBool(last == null), lines.skipped);
    }
}
