//! A log other programs write, followed from look to look: each line read once, in
//! order, through a fixed buffer of the reader's own. Which file it is, is told by how its
//! first line starts, with the time it was written, so a log moved aside or emptied for a
//! fresh one is read from its start, and what of the old one wasn't read is said to be lost.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("calls.zig");
const file = @import("file.zig");
const os = @import("os.zig");
const failed = os.failed;
const test_paths = @import("test_paths.zig");

/// How much is read at a time: many lines, and little enough to keep.
pub const buffer_bytes = 16 << 10;

/// How much of a log's first line tells it from another: its time and who wrote it.
const start_bytes = 32;

pub const LogReader = struct {
    /// How the file being read starts, as much of it as was there: empty before the first.
    start: [start_bytes]u8 = undefined,
    start_len: u32 = 0,
    /// How far in it has been read.
    offset: u64 = 0,
    buffer: [buffer_bytes]u8 = undefined,
    /// The line cut short by the last read, in `buffer`.
    cut_at: u32 = 0,
    cut_len: u32 = 0,
    /// Inside a line longer than the buffer, passed over to its end.
    in_long_line: bool = false,

    /// The log open for one look.
    pub const Opened = struct {
        fd: i32,
        /// Its size as it opened: what's written since waits for the next look.
        size: u64,
        /// When what's in it was last written, by the wall clock then.
        modified_s: i64,
        /// A fresh file since the last look: the end of the one before may be lost.
        fresh: bool,

        /// The end of the file, as much as `out` holds: its last lines, the first cut short.
        pub fn tail(o: *const Opened, out: []u8) []const u8 {
            assert(o.fd >= 0);
            assert(out.len > 0);
            const len: u32 = @intCast(@min(out.len, o.size));
            const n = linux.pread(o.fd, out.ptr, len, @intCast(o.size - len));
            return if (failed(n)) "" else out[0..n];
        }

        pub fn close(o: *const Opened) void {
            assert(o.fd >= 0);
            os.close(o.fd);
        }
    };

    /// Opens the log at `path` where it was left, or at its start for a fresh file; null
    /// when it can't be. The caller closes it.
    pub fn open(r: *LogReader, path: [*:0]const u8) ?Opened {
        assert(path[0] == '/');
        const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (failed(rc)) return null;
        const fd: i32 = @intCast(rc);
        const facts = linux.facts(fd) orelse {
            os.close(fd);
            return null;
        };
        var start: [start_bytes]u8 = undefined;
        const n = linux.pread(fd, &start, start.len, 0);
        if (failed(n)) {
            os.close(fd);
            return null;
        }
        const known = r.start[0..r.start_len];
        const same = facts.size >= r.offset and std.mem.startsWith(u8, start[0..n], known);
        r.start = start;
        r.start_len = @intCast(n);
        if (!same) {
            r.offset = 0;
            r.cut_len = 0;
            r.in_long_line = false;
        }
        assert(r.offset <= facts.size);
        return .{
            .fd = fd,
            .size = facts.size,
            .modified_s = facts.modified_s,
            .fresh = !same,
        };
    }

    /// Whether more was there as it opened than has been read.
    pub fn behind(r: *const LogReader, o: *const Opened) bool {
        assert(o.fd >= 0);
        return r.offset < o.size;
    }

    /// The next whole lines, read in one piece, in the reader's buffer till the next
    /// read: none when the piece ends no line. Null when there's nothing more.
    pub fn next(r: *LogReader, o: *const Opened) ?[]const u8 {
        assert(r.cut_at + r.cut_len <= r.buffer.len);
        assert(r.cut_len < r.buffer.len);
        std.mem.copyForwards(u8, &r.buffer, r.buffer[r.cut_at..][0..r.cut_len]);
        r.cut_at = 0;
        const room = r.buffer[r.cut_len..];
        const n = linux.pread(o.fd, room.ptr, room.len, @intCast(r.offset));
        if (failed(n) or n == 0) return null;
        assert(n <= room.len);
        r.offset += n;
        const read = r.buffer[0 .. r.cut_len + n];
        const end: u32 = if (std.mem.lastIndexOfScalar(u8, read, '\n')) |at|
            @intCast(at + 1)
        else {
            const longer_than_buffer = read.len == r.buffer.len;
            if (longer_than_buffer) r.in_long_line = true;
            r.cut_len = if (r.in_long_line) 0 else @intCast(read.len);
            return "";
        };
        var from: u32 = 0;
        if (r.in_long_line) from = @intCast(std.mem.indexOfScalar(u8, read, '\n').? + 1);
        r.in_long_line = false;
        r.cut_at = end;
        r.cut_len = @intCast(read.len - end);
        assert(r.cut_len < r.buffer.len);
        return read[from..end];
    }
};

/// Every line read in one look at `path`, in `out`; whether the file was fresh.
fn look_all(r: *LogReader, path: [*:0]const u8, out: *std.ArrayList(u8)) !bool {
    out.clearRetainingCapacity();
    const opened = r.open(path).?;
    defer opened.close();
    while (r.next(&opened)) |lines| try out.appendSlice(std.testing.allocator, lines);
    try std.testing.expect(!r.behind(&opened));
    return opened.fresh;
}

/// Empties the file at `path` where it is, as its writer may.
fn empty_in_place(path: [*:0]const u8) !void {
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0);
    try std.testing.expect(!failed(rc));
    os.close(@intCast(rc));
}

test "a log not there yet isn't opened, and the first one there is no fresh one" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "log-reader-first");
    defer _ = linux.unlink(path);
    var r: LogReader = .{};
    try std.testing.expect(r.open(path) == null);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    file.append_file(path, "one\n");
    try std.testing.expect(!try look_all(&r, path, &out));
}

test "each line is read once, a cut one when it ends" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "log-reader");
    defer _ = linux.unlink(path);
    var r: LogReader = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    file.append_file(path, "one\ntw");
    _ = try look_all(&r, path, &out);
    try std.testing.expectEqualStrings("one\n", out.items);
    file.append_file(path, "o\nthree\n");
    _ = try look_all(&r, path, &out);
    try std.testing.expectEqualStrings("two\nthree\n", out.items);
    _ = try look_all(&r, path, &out);
    try std.testing.expectEqualStrings("", out.items);
}

test "a log moved aside for a longer one is read from the new one's start, its cut line left" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "log-reader-moved");
    defer _ = linux.unlink(path);
    var r: LogReader = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    file.append_file(path, "one\ncut");
    _ = try look_all(&r, path, &out);
    var aside_buffer: [64]u8 = undefined;
    const aside = try test_paths.file_path(&aside_buffer, "log-reader-aside");
    defer _ = linux.unlink(aside);
    try std.testing.expect(!failed(linux.rename(path, aside)));
    file.append_file(path, "a fresh log, longer than the last\n");
    try std.testing.expect(try look_all(&r, path, &out));
    try std.testing.expectEqualStrings("a fresh log, longer than the last\n", out.items);
}

test "a log emptied where it is is told by how it starts, shorter or longer than it was" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "log-reader-emptied");
    defer _ = linux.unlink(path);
    var r: LogReader = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    file.append_file(path, "the first log\n");
    _ = try look_all(&r, path, &out);
    try empty_in_place(path);
    file.append_file(path, "short\n");
    try std.testing.expect(try look_all(&r, path, &out));
    try std.testing.expectEqualStrings("short\n", out.items);
    try empty_in_place(path);
    file.append_file(path, "another\nand more\n");
    try std.testing.expect(try look_all(&r, path, &out));
    try std.testing.expectEqualStrings("another\nand more\n", out.items);
}

test "a line longer than the buffer is passed over, and the ones around it are read" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "log-reader-long");
    defer _ = linux.unlink(path);
    const long: [3 * buffer_bytes + 7]u8 = @splat('x');
    const fits: [buffer_bytes - 1]u8 = @splat('y');
    file.append_file(path, "before\n");
    file.append_file(path, &long);
    file.append_file(path, "\nafter\n");
    file.append_file(path, &fits);
    file.append_file(path, "\nend\n");
    var r: LogReader = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    _ = try look_all(&r, path, &out);
    try std.testing.expectEqualStrings("before\nafter\n" ++ &fits ++ "\nend\n", out.items);
}
