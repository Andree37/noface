//! A log other programs write, followed from look to look: each line read once, in
//! order, through a fixed buffer of the reader's own. Which file it is, is told by how its
//! first line starts, with the time it was written, and where it has got to by a place in
//! it. So a log moved aside or emptied for a fresh one is seen, however many came between,
//! and read from its start; what of the old one wasn't read is lost, and said to be. A
//! line not yet ended waits for its end, and one longer than the buffer is passed over.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("calls.zig");
const file = @import("file.zig");
const failed = @import("os.zig").failed;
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
        size: u64, // As it opened: what's written since waits for the next look
        modified_s: i64, // When what's in it was last written, by the wall clock then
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
            _ = linux.close(o.fd); // Ignored: only read: nothing is lost if closing fails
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
            _ = linux.close(fd); // Ignored: only read: nothing is lost if closing fails
            return null;
        };
        var start: [start_bytes]u8 = undefined;
        const n = linux.pread(fd, &start, start.len, 0);
        if (failed(n)) {
            _ = linux.close(fd); // Ignored: only read: nothing is lost if closing fails
            return null;
        }
        const known = r.start[0..r.start_len];
        const same = facts.size >= r.offset and std.mem.startsWith(u8, start[0..n], known);
        r.start = start; // More of it, when it was short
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
        assert(r.cut_len < r.buffer.len); // Room to read into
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
            // No line's end yet: kept till there is one, unless it's longer than the buffer
            if (read.len == r.buffer.len) r.in_long_line = true;
            r.cut_len = if (r.in_long_line) 0 else @intCast(read.len);
            return "";
        };
        var from: u32 = 0;
        if (r.in_long_line) from = @intCast(std.mem.indexOfScalar(u8, read, '\n').? + 1);
        r.in_long_line = false;
        r.cut_at = end;
        r.cut_len = @intCast(read.len - end);
        // A whole buffer of one line's start would leave no room: passed over at once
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

test "each line is read once, a cut one when it ends, and a fresh file from its start" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "log-reader");
    defer _ = linux.unlink(path);
    var r: LogReader = .{};
    try std.testing.expect(r.open(path) == null); // None there yet
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    file.append_file(path, "one\ntw");
    try std.testing.expect(!try look_all(&r, path, &out)); // The first is no fresh one
    try std.testing.expectEqualStrings("one\n", out.items);
    file.append_file(path, "o\nthree\n");
    _ = try look_all(&r, path, &out);
    try std.testing.expectEqualStrings("two\nthree\n", out.items);
    _ = try look_all(&r, path, &out);
    try std.testing.expectEqualStrings("", out.items);
    // Moved aside for a longer one, a cut line of the old one's left with it
    file.append_file(path, "cut");
    _ = try look_all(&r, path, &out);
    var aside_buffer: [64]u8 = undefined;
    const aside = try test_paths.file_path(&aside_buffer, "log-reader-aside");
    defer _ = linux.unlink(aside);
    try std.testing.expect(!failed(linux.rename(path, aside)));
    file.append_file(path, "a fresh log, longer than the last\n");
    try std.testing.expect(try look_all(&r, path, &out));
    try std.testing.expectEqualStrings("a fresh log, longer than the last\n", out.items);
    // Emptied where it is
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0);
    _ = linux.close(@intCast(rc));
    file.append_file(path, "short\n");
    try std.testing.expect(try look_all(&r, path, &out));
    try std.testing.expectEqualStrings("short\n", out.items);
    // Emptied again, and longer than it was by the next look: told by how it starts
    const again = linux.open(path, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0);
    _ = linux.close(@intCast(again));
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
