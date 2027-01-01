//! Files: mapping one to read it, reading and writing small ones whole (a new one written
//! beside, onto the drive, and renamed over, so neither a crash nor a power cut can lose
//! the old), appending, and copying.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet.
const log = std.log.scoped(.file);
const linux = @import("calls.zig");
const os = @import("os.zig");
const failed = os.failed;
const test_paths = @import("test_paths.zig");

/// The longest path noface names, as Linux's PATH_MAX.
pub const path_bytes_max: u32 = 4096;

/// Room for a path in one of noface's own folders, which are short: the folder, a slash
/// and a name noface gives the file. A book's own path may be longer (`path_bytes_max`).
pub const own_path_bytes_max = 320;

comptime {
    assert(own_path_bytes_max < path_bytes_max);
}

/// Why a file couldn't be mapped. Only `NotFound` and `EmptyFile` say there's nothing in
/// it to lose by writing over it.
pub const MapError = error{ NotFound, OpenFailed, SeekFailed, EmptyFile, MmapFailed };

/// The file at `path` mapped to read, till `unmap`: what's written in place later shows in
/// it. One larger than a 32-bit device can address isn't mapped.
pub fn map(path: [*:0]const u8) MapError![]const u8 {
    assert(path[0] != 0);
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (failed(fd)) return if (os.not_found(fd)) error.NotFound else error.OpenFailed;
    defer os.close(@intCast(fd));
    var end: linux.off_t = 0;
    if (failed(linux.llseek(@intCast(fd), 0, &end, linux.SEEK.END))) return error.SeekFailed;
    const size = std.math.cast(u32, end) orelse return error.MmapFailed;
    if (size == 0) return error.EmptyFile;
    const address = linux.mmap(
        null,
        size,
        .{ .READ = true },
        .{ .TYPE = .SHARED },
        @intCast(fd),
        0,
    );
    if (failed(address)) return error.MmapFailed;
    assert(std.mem.isAligned(address, std.heap.page_size_min));
    return @as([*]const u8, @ptrFromInt(address))[0..size];
}

pub fn unmap(data: []const u8) void {
    assert(data.len > 0);
    const rc = linux.munmap(data.ptr, data.len);
    assert(!failed(rc));
}

/// A file read through a range of it mapped, moved as it's read: one no longer than the range is
/// mapped whole, once. What's written in place later shows in it.
pub const Window = struct {
    fd: i32,
    size: u64,
    /// How much of the file is mapped at once.
    bytes_max: u32,
    /// Where in the file `mapped` starts.
    start: u64 = 0,
    mapped: []const u8 = &.{},

    /// The smallest window that bytes side by side, `len` of them, are always whole in.
    pub fn bytes_min(len: u32) u32 {
        const page: u32 = std.heap.page_size_max;
        return std.mem.alignForward(u32, len, page) + page;
    }

    pub fn open(path: [*:0]const u8, bytes_max: u32) MapError!Window {
        assert(path[0] != 0);
        assert(bytes_max % std.heap.page_size_max == 0);
        assert(bytes_max > 0);
        const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (failed(rc)) return if (os.not_found(rc)) error.NotFound else error.OpenFailed;
        const fd: i32 = @intCast(rc);
        errdefer os.close(fd);
        const facts = linux.facts(fd) orelse return error.SeekFailed;
        if (facts.size == 0) return error.EmptyFile;
        var w: Window = .{ .fd = fd, .size = facts.size, .bytes_max = bytes_max };
        try w.move(0);
        return w;
    }

    pub fn close(w: *Window) void {
        assert(w.fd >= 0);
        if (w.mapped.len > 0) unmap(w.mapped);
        w.mapped = &.{};
        os.close(w.fd);
        w.fd = -1;
    }

    /// Whether the `len` bytes at `offset` are in the range mapped.
    pub fn holds(w: *const Window, offset: u64, len: u32) bool {
        assert(w.start + w.mapped.len <= w.size);
        return offset >= w.start and offset + len <= w.start + w.mapped.len;
    }

    /// The `len` bytes at `offset`, all in the file, good until the next are asked for.
    pub fn at(w: *Window, offset: u64, len: u32) MapError![]const u8 {
        assert(offset + len <= w.size);
        assert(bytes_min(len) <= w.bytes_max or w.size <= w.bytes_max);
        if (!w.holds(offset, len)) try w.move(offset);
        assert(w.holds(offset, len));
        return w.mapped[@intCast(offset - w.start)..][0..len];
    }

    /// Maps the range that starts with the page of `offset`, or the file's last, if that has it. An
    /// error too if the file isn't as long as it was.
    fn move(w: *Window, offset: u64) MapError!void {
        assert(offset < w.size);
        const page = std.heap.page_size_max;
        const last_start = std.mem.alignForward(u64, w.size -| w.bytes_max, page);
        const start = @min(std.mem.alignBackward(u64, offset, page), last_start);
        const len: u32 = @intCast(@min(w.bytes_max, w.size - start));
        if (w.mapped.len > 0) unmap(w.mapped);
        w.mapped = &.{};
        const facts = linux.facts(w.fd) orelse return error.SeekFailed;
        if (facts.size != w.size) return error.SeekFailed;
        const from: i64 = @intCast(start);
        const address = linux.mmap(null, len, .{ .READ = true }, .{ .TYPE = .SHARED }, w.fd, from);
        if (failed(address)) return error.MmapFailed;
        w.start = start;
        w.mapped = @as([*]const u8, @ptrFromInt(address))[0..len];
        assert(w.start + w.mapped.len <= w.size);
    }
};

/// Whether `path` names something that can be read.
pub fn exists(path: [*:0]const u8) bool {
    assert(path[0] != 0);
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (failed(fd)) return false;
    assert(fd <= std.math.maxInt(i32));
    os.close(@intCast(fd));
    return true;
}

/// The size and change time of the file at `path`, or null when it isn't there.
pub fn facts_of(path: [*:0]const u8) ?linux.Facts {
    assert(path[0] != 0);
    return linux.facts_at(path);
}

/// How many bytes `path` holds now, or 0 when it can't be opened.
pub fn size_of(path: [*:0]const u8) u64 {
    assert(path[0] != 0);
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (failed(fd)) return 0;
    defer os.close(@intCast(fd));
    var end: linux.off_t = 0;
    if (failed(linux.llseek(@intCast(fd), 0, &end, linux.SEEK.END))) return 0;
    assert(end >= 0);
    return @intCast(end);
}

/// Why a small file wasn't read: there's none (`NotFound`), or it's there and may hold
/// something that would be lost by writing over it (`CantRead`).
pub const ReadError = error{ NotFound, CantRead };

/// A small file of noface's own, written to fit `buf`: its start, as much as that holds.
/// One longer, damaged or written by hand, is said in the log.
pub fn read_small(path: [*:0]const u8, buf: []u8) ReadError![]const u8 {
    const read = try read_start(path, buf);
    if (read.longer) {
        log.info("{s}: longer than the {d} bytes read of it", .{ path, buf.len });
    }
    return read.text;
}

/// A file the system keeps (in /sys or /proc, a mark in /tmp): its text, as much as
/// `buf` holds, or nothing when it's missing or can't be read.
pub fn read_system(path: [*:0]const u8, buf: []u8) []const u8 {
    const read = read_start(path, buf) catch return "";
    return read.text;
}

/// A file's start, as much as `buf` holds, and whether there's more past it.
fn read_start(path: [*:0]const u8, buf: []u8) ReadError!struct { text: []const u8, longer: bool } {
    assert(path[0] != 0);
    assert(buf.len > 0);
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failed(rc)) return if (os.not_found(rc)) error.NotFound else error.CantRead;
    const fd: i32 = @intCast(rc);
    defer os.close(fd);
    const n = linux.read(fd, buf.ptr, buf.len);
    if (failed(n)) return error.CantRead;
    assert(n <= buf.len);
    var longer = false;
    if (n == buf.len) {
        var more: [1]u8 = undefined;
        const past = linux.pread(fd, &more, more.len, @intCast(buf.len));
        longer = !failed(past) and past > 0;
    }
    return .{ .text = buf[0..n], .longer = longer };
}

/// Why a whole file wasn't read: as `ReadError`, or no room for it in the memory given.
pub const WholeError = ReadError || error{OutOfMemory};

/// A file of noface's own copied whole into `alloc`, an empty one as none: never mapped, as
/// one renamed over on the user drive faults the next read of its mapping.
pub fn read_whole(alloc: std.mem.Allocator, path: [*:0]const u8) WholeError![]u8 {
    assert(path[0] != 0);
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failed(rc)) return if (os.not_found(rc)) error.NotFound else error.CantRead;
    const fd: i32 = @intCast(rc);
    defer os.close(fd);
    var end: linux.off_t = 0;
    if (failed(linux.llseek(fd, 0, &end, linux.SEEK.END))) return error.CantRead;
    const size = std.math.cast(u32, end) orelse return error.OutOfMemory;
    if (size == 0) return error.NotFound;
    const out = try alloc.alloc(u8, size);
    errdefer alloc.free(out);
    var done: u32 = 0;
    while (done < size) {
        const n = linux.pread(fd, out[done..].ptr, size - done, done);
        if (failed(n) or n == 0) return error.CantRead;
        done += @intCast(n);
    }
    assert(done == size);
    assert(out.len == size);
    return out;
}

/// One of the reader's own files that noface reads and writes back whole: a book's place,
/// the settings, the reading speed. There but unreadable, it's never written over.
pub const Kept = struct {
    path: [*:0]const u8,
    /// Whether what the file holds is known: every read so far read it, or found none.
    known: bool = true,

    pub fn at(path: [*:0]const u8) Kept {
        assert(path[0] != 0);
        return .{ .path = path };
    }

    /// Its text: nothing when there's none yet, or when it's there but unreadable, which
    /// leaves it unknown, never to be written over by this `Kept`.
    pub fn read(k: *Kept, buf: []u8) []const u8 {
        assert(buf.len > 0);
        return read_small(k.path, buf) catch |err| switch (err) {
            error.NotFound => "",
            error.CantRead => {
                log.info("{s}: there but unreadable, never written over", .{k.path});
                k.known = false;
                return "";
            },
        };
    }

    /// Its contents mapped (`map`), to be let go of with `unmap`: null when there's none,
    /// or when it's there but unreadable, which leaves it unknown, as `read` does.
    pub fn mapped(k: *Kept) ?[]const u8 {
        return map(k.path) catch |err| switch (err) {
            error.NotFound, error.EmptyFile => null,
            error.OpenFailed, error.SeekFailed, error.MmapFailed => {
                log.info("{s}: there but unreadable, never written over", .{k.path});
                k.known = false;
                return null;
            },
        };
    }

    /// Writes `parts` as the file's whole text, as `write_parts`, if what it holds is
    /// known. Whether it was written, whole.
    pub fn write(k: *const Kept, parts: []const []const u8) bool {
        assert(parts.len > 0);
        if (!k.known) return false;
        return write_parts(k.path, parts);
    }
};

/// The end of a file that grows (a log), as much as `buf` holds, from a line's start:
/// its newest lines. Nothing if it can't be read.
pub fn read_end(path: [*:0]const u8, buf: []u8) []const u8 {
    assert(path[0] != 0);
    assert(buf.len > 0);
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failed(rc)) return "";
    const fd: i32 = @intCast(rc);
    defer os.close(fd);
    var size: linux.off_t = 0;
    if (failed(linux.llseek(fd, 0, &size, linux.SEEK.END))) return "";
    const from: u64 = @as(u64, @intCast(size)) -| buf.len;
    const n = linux.pread(fd, buf.ptr, buf.len, @intCast(from));
    if (failed(n)) return "";
    assert(n <= buf.len);
    const read = buf[0..n];
    const whole_file = from == 0;
    if (whole_file) return read;
    const cut_line_end = std.mem.indexOfScalar(u8, read, '\n') orelse return "";
    return read[cut_line_end + 1 ..];
}

/// Writes a file from start to end through `buffer`, the caller's. A write that fails
/// is remembered, and `finish` reports it, so the caller checks once, at the end.
pub const Writer = struct {
    /// Null once closed, by `finish` or `close_unfinished`.
    fd: ?i32,
    buffer: []u8,
    used: u32 = 0,
    /// Bytes written so far, those still in the buffer included.
    size: u64 = 0,
    broken: bool = false,

    /// A new, empty file at `path`, over any there.
    pub fn create(path: [*:0]const u8, buffer: []u8) error{CantWrite}!Writer {
        assert(path[0] == '/');
        assert(buffer.len > 0);
        const flags: linux.O = .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = true,
            .CLOEXEC = true,
        };
        const rc = linux.open(path, flags, 0o644);
        if (failed(rc)) return error.CantWrite;
        return .{ .fd = @intCast(rc), .buffer = buffer };
    }

    pub fn write(w: *Writer, bytes: []const u8) void {
        assert(w.fd != null);
        assert(w.used <= w.buffer.len);
        if (bytes.len > w.buffer.len - w.used) w.flush();
        if (bytes.len > w.buffer.len) {
            if (!write_all(w.fd.?, bytes)) w.broken = true;
        } else {
            @memcpy(w.buffer[w.used..][0..bytes.len], bytes);
            w.used += @intCast(bytes.len);
        }
        w.size += bytes.len;
        assert(w.used <= w.buffer.len);
    }

    fn flush(w: *Writer) void {
        assert(w.used <= w.buffer.len);
        if (w.used > 0 and !write_all(w.fd.?, w.buffer[0..w.used])) w.broken = true;
        w.used = 0;
    }

    /// Writes what's left, onto the drive, and closes the file, whether or not that
    /// fails: its size, or an error if any write failed, leaving it partial.
    pub fn finish(w: *Writer) error{CantWrite}!u64 {
        assert(w.used <= w.buffer.len);
        w.flush();
        if (!w.broken and failed(linux.fsync(w.fd.?))) w.broken = true;
        return w.close();
    }

    /// Writes what's left and closes the file, as `finish`, with nothing waited onto the drive:
    /// for a file never read after a restart.
    pub fn close(w: *Writer) error{CantWrite}!u64 {
        assert(w.used <= w.buffer.len);
        w.flush();
        if (failed(linux.close(w.fd.?))) w.broken = true;
        w.fd = null;
        if (w.broken) return error.CantWrite;
        assert(w.used == 0);
        return w.size;
    }

    /// Closes a file given up on before `finish`.
    pub fn close_unfinished(w: *Writer) void {
        assert(w.used <= w.buffer.len);
        os.close(w.fd.?);
        w.fd = null;
    }
};

/// A file written whole beside the one it replaces ("<path>.tmp") through `writer`, put on
/// the drive (`finish`), and only then in its place (`replace`), or given up (`abandon`).
pub const Beside = struct {
    writer: Writer,
    step: Step,
    target_buffer: [path_bytes_max]u8,
    target_len: u32,
    beside_buffer: [path_bytes_max + suffix.len]u8,
    beside_len: u32,

    pub const suffix = ".tmp";
    const Step = enum { writing, finished, placed, abandoned };

    pub const Error = error{ PathTooLong, CantWrite, CantReplace };

    /// A new, empty file beside `path`, a whole one, written through `buffer`.
    pub fn create(b: *Beside, path: [*:0]const u8, buffer: []u8) Error!void {
        assert(path[0] == '/');
        assert(buffer.len > 0);
        const name = std.mem.sliceTo(path, 0);
        const target_path = std.fmt.bufPrintSentinel(&b.target_buffer, "{s}", .{name}, 0) catch
            return error.PathTooLong;
        const beside_path = try path_of(&b.beside_buffer, name);
        b.writer = try .create(beside_path, buffer);
        b.step = .writing;
        b.target_len = @intCast(target_path.len);
        b.beside_len = @intCast(beside_path.len);
    }

    /// The path a file at `path` is written beside, into `out`.
    pub fn path_of(out: []u8, path: []const u8) error{PathTooLong}![:0]u8 {
        assert(path.len > 0);
        const beside_path = std.fmt.bufPrintSentinel(out, "{s}" ++ suffix, .{path}, 0) catch
            return error.PathTooLong;
        assert(std.mem.endsWith(u8, beside_path, suffix));
        return beside_path;
    }

    /// The file it replaces.
    fn target(b: *const Beside) [:0]const u8 {
        return b.target_buffer[0..b.target_len :0];
    }

    fn beside(b: *const Beside) [:0]const u8 {
        return b.beside_buffer[0..b.beside_len :0];
    }

    /// What was written, onto the drive and closed: its size. On an error it's removed,
    /// and the old file stays.
    pub fn finish(b: *Beside) Error!u64 {
        assert(b.step == .writing);
        const size = b.writer.finish() catch |err| {
            b.step = .finished;
            b.abandon();
            return err;
        };
        b.step = .finished;
        assert(b.writer.fd == null);
        return size;
    }

    /// Puts the finished file in place of the old one, in one step, and the folder's
    /// new entry onto the drive. On an error it's removed, and the old file stays.
    pub fn replace(b: *Beside) Error!void {
        assert(b.step == .finished);
        if (failed(linux.rename(b.beside(), b.target()))) {
            b.abandon();
            return error.CantReplace;
        }
        b.step = .placed;
        b.sync_folder();
        assert(b.step == .placed);
    }

    /// Puts the rename onto the drive with the folder it's in. One that can't be is logged:
    /// the new file is in place, and a power cut may still put the old one back, whole.
    fn sync_folder(b: *const Beside) void {
        assert(b.step == .placed);
        const target_path = b.target();
        assert(target_path[0] == '/');
        const slash = std.mem.lastIndexOfScalar(u8, target_path, '/').?;
        const folder_len = @max(slash, "/".len);
        var folder_buffer: [path_bytes_max:0]u8 = undefined;
        @memcpy(folder_buffer[0..folder_len], target_path[0..folder_len]);
        folder_buffer[folder_len] = 0;
        const folder = folder_buffer[0..folder_len :0];
        const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
        const rc = linux.open(folder, flags, 0);
        if (failed(rc)) {
            log.info("folder not synced, it can't be opened: {s}", .{folder});
            return;
        }
        const fd: i32 = @intCast(rc);
        if (failed(linux.fsync(fd))) log.info("folder not synced: {s}", .{folder});
        os.close(fd);
    }

    /// Gives it up, closed if open, and removed. Once it's in place, or given up, nothing.
    pub fn abandon(b: *Beside) void {
        switch (b.step) {
            .writing => b.writer.close_unfinished(),
            .finished => {},
            .placed, .abandoned => return,
        }
        os.remove(b.beside());
        b.step = .abandoned;
        assert(b.writer.fd == null);
    }
};

/// Writes `data` as the file's whole text, as `write_parts`.
pub fn write_small(path: [*:0]const u8, data: []const u8) bool {
    assert(path[0] != 0);
    assert(data.len <= std.math.maxInt(u32));
    return write_parts(path, &.{data});
}

/// A buffer gathering a small file's small parts; a larger one is written straight
/// through (`Writer.write`).
const parts_buffer_bytes = 4096;

/// Writes `parts`, one after another, as the file's whole text, written `Beside` it, never
/// an empty one. Whether it's the file's now: false leaves the old one, and says why.
pub fn write_parts(path: [*:0]const u8, parts: []const []const u8) bool {
    assert(path[0] != 0);
    assert(parts.len > 0);
    const name = std.mem.sliceTo(path, 0);
    var total: u64 = 0;
    for (parts) |part| total += part.len;
    if (total == 0) {
        log.info("not saved, it was empty: {s}", .{name});
        return false;
    }
    var buffer: [parts_buffer_bytes]u8 = undefined;
    var out: Beside = undefined;
    out.create(path, &buffer) catch |err| {
        log.info("not saved ({s}): {s}", .{ @errorName(err), name });
        return false;
    };
    defer out.abandon();
    for (parts) |part| out.writer.write(part);
    const size = out.finish() catch |err| {
        log.info("not saved ({s}): {s}", .{ @errorName(err), name });
        return false;
    };
    assert(size == total);
    out.replace() catch |err| {
        log.info("not saved ({s}): {s}", .{ @errorName(err), name });
        return false;
    };
    return true;
}

/// Writes all of `data` to `fd`, however many writes it takes. False when one fails.
pub fn write_all(fd: i32, data: []const u8) bool {
    assert(fd >= 0);
    var done: u32 = 0;
    while (done < data.len) {
        const wrote = linux.write(fd, data[done..].ptr, data.len - done);
        if (failed(wrote) or wrote == 0) return false;
        done += @intCast(wrote);
    }
    assert(done == data.len);
    return true;
}

/// The largest file `copy` copies: larger than any catalog.
const copy_bytes_max = 1 << 30;
const copy_chunk_bytes = 1 << 16;

comptime {
    assert(copy_bytes_max % copy_chunk_bytes == 0);
    const chunk_skips_buffer = parts_buffer_bytes < copy_chunk_bytes;
    assert(chunk_skips_buffer);
}

/// Copies the file at `source`, of `copy_bytes_max` at most, to `target`, replacing it,
/// written `Beside` it. False when it wasn't copied.
pub fn copy_file(source: [*:0]const u8, target: [*:0]const u8) bool {
    assert(source[0] == '/');
    assert(target[0] == '/');
    const in_rc = linux.open(source, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failed(in_rc)) return false;
    const in: i32 = @intCast(in_rc);
    defer os.close(in);
    var buffer: [parts_buffer_bytes]u8 = undefined;
    var out: Beside = undefined;
    out.create(target, &buffer) catch return false;
    defer out.abandon();
    var chunk: [copy_chunk_bytes]u8 = undefined;
    const whole = for (0..copy_bytes_max / copy_chunk_bytes) |_| {
        const got = linux.read(in, &chunk, chunk.len);
        if (failed(got)) break false;
        if (got == 0) break true;
        out.writer.write(chunk[0..got]);
    } else false;
    if (!whole) return false;
    const size = out.finish() catch return false;
    assert(size <= copy_bytes_max);
    out.replace() catch return false;
    return true;
}

/// Puts what another program wrote to the file at `path` onto the drive, as it must be
/// before it's renamed over another. Whether it's there.
pub fn sync(path: [*:0]const u8) bool {
    assert(path[0] == '/');
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failed(rc)) return false;
    const fd: i32 = @intCast(rc);
    const synced = !failed(linux.fsync(fd));
    os.close(fd);
    return synced;
}

/// Whether there's a file at a path: there, not there, or not known (it couldn't be
/// opened for another reason), which a caller about to write there takes as there.
pub const Presence = enum { here, absent, unknown };

pub fn presence(path: [*:0]const u8) Presence {
    assert(path[0] != 0);
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (os.not_found(fd)) return .absent;
    if (failed(fd)) return .unknown;
    os.close(@intCast(fd));
    return .here;
}

/// Adds `line` and its end at the end of the file at `path`, made if it isn't there, on a
/// line of its own whatever the last ends with. Whether all of it landed, closed whole.
pub fn append_line(path: [*:0]const u8, line: []const u8) bool {
    assert(path[0] == '/');
    assert(line.len > 0);
    assert(std.mem.indexOfScalar(u8, line, '\n') == null);
    const flags: linux.O = .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true, .CLOEXEC = true };
    const rc = linux.open(path, flags, 0o644);
    if (failed(rc)) return false;
    const fd: i32 = @intCast(rc);
    var size: linux.off_t = 0;
    var ok = !failed(linux.llseek(fd, 0, &size, linux.SEEK.END));
    if (ok and size > 0) {
        var last: [1]u8 = undefined;
        const n = linux.pread(fd, &last, 1, @intCast(size - 1));
        ok = !failed(n) and n == 1;
        const cut_short = last[0] != '\n';
        if (ok and cut_short) ok = write_all(fd, "\n");
    }
    if (ok) ok = write_all(fd, line);
    if (ok) ok = write_all(fd, "\n");
    const closed = !failed(linux.close(fd));
    return ok and closed;
}

/// Appends `text` to the file at `path`, as a shell's `echo text >> path` does. What can't
/// be is logged.
pub fn append_file(path: [*:0]const u8, text: []const u8) void {
    assert(path[0] == '/');
    assert(text.len > 0);
    const flags: linux.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    };
    const rc = linux.open(path, flags, 0o644);
    if (failed(rc)) {
        log.info("{s}: couldn't be added to", .{path});
        return;
    }
    const fd: i32 = @intCast(rc);
    if (!write_all(fd, text)) log.info("{s}: only partly added to", .{path});
    os.close(fd);
}

/// Makes `path` there but unreadable, as on a drive failing a read: a link to itself.
fn make_unreadable(path: [:0]const u8) !void {
    try std.testing.expect(!failed(linux.symlink(path, path)));
}

test "a kept file there but unreadable is never written over; a missing one is new" {
    var buffer: [8]u8 = undefined;
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "kept");
    var missing = Kept.at(path);
    try std.testing.expectEqualStrings("", missing.read(&buffer));
    try std.testing.expect(missing.known);
    try make_unreadable(path);
    defer _ = linux.unlink(path);
    var unreadable = Kept.at(path);
    try std.testing.expectEqualStrings("", unreadable.read(&buffer));
    try std.testing.expect(!unreadable.write(&.{"over it"}));
    try std.testing.expectError(error.CantRead, read_small(path, &buffer));
}

test "a small file missing and one there but unreadable are told apart" {
    var buffer: [8]u8 = undefined;
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "read-small");
    try std.testing.expectError(error.NotFound, read_small(path, &buffer));
    try make_unreadable(path);
    defer _ = linux.unlink(path);
    try std.testing.expectError(error.CantRead, read_small(path, &buffer));
}

test "only a file that isn't there, or is empty, maps as nothing in it" {
    var buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&buffer, "map");
    try std.testing.expectError(error.NotFound, map(path));
    try std.testing.expect(!write_small(path, ""));
    try std.testing.expectError(error.NotFound, map(path));
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try std.testing.expect(!failed(rc));
    try std.testing.expect(!failed(linux.close(@intCast(rc))));
    try std.testing.expectError(error.EmptyFile, map(path));
    try std.testing.expect(!failed(linux.unlink(path)));
    try make_unreadable(path);
    defer _ = linux.unlink(path);
    try std.testing.expectError(error.OpenFailed, map(path));
}

test "a whole file is read back as written; a missing or empty one reads as none" {
    var buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&buffer, "whole");
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.NotFound, read_whole(alloc, path));
    try std.testing.expect(write_parts(path, &.{ "two ", "parts" }));
    defer _ = linux.unlink(path);
    const back = try read_whole(alloc, path);
    defer alloc.free(back);
    try std.testing.expectEqualStrings("two parts", back);
    try std.testing.expect(!failed(linux.unlink(path)));
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try std.testing.expect(!failed(rc));
    try std.testing.expect(!failed(linux.close(@intCast(rc))));
    try std.testing.expectError(error.NotFound, read_whole(alloc, path));
}

test "a save that can't be written leaves the old file as it was" {
    var buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&buffer, "save");
    defer _ = linux.unlink(path);
    try std.testing.expect(write_small(path, "old"));
    var tmp_buffer: [64]u8 = undefined;
    const tmp_path = try Beside.path_of(&tmp_buffer, path);
    try std.testing.expect(!failed(linux.symlink(tmp_path, tmp_path)));
    defer _ = linux.unlink(tmp_path);
    try std.testing.expect(!write_parts(path, &.{ "new", " and more" }));
    const data = try map(path);
    defer unmap(data);
    try std.testing.expectEqualStrings("old", data);
}

test "a save to a long path is written, and leaves nothing beside it" {
    var buffer: [path_bytes_max]u8 = undefined;
    const same_folder: [200][2]u8 = @splat("/.".*);
    const pid = linux.getpid();
    const format = "/tmp{s}/noface-long-{d}";
    const path = try std.fmt.bufPrintSentinel(
        &buffer,
        format,
        .{ std.mem.asBytes(&same_folder), pid },
        0,
    );
    _ = linux.unlink(path);
    try std.testing.expect(path.len > 400);
    defer _ = linux.unlink(path);
    try std.testing.expect(write_parts(path, &.{ "a", "b" }));
    const data = try map(path);
    defer unmap(data);
    try std.testing.expectEqualStrings("ab", data);
    var tmp_buffer: [path_bytes_max]u8 = undefined;
    const tmp_path = try Beside.path_of(&tmp_buffer, path);
    try std.testing.expect(!exists(tmp_path));
}

test "a window gives a file's bytes wherever they are, moved back and forth over it" {
    const page = std.heap.page_size_max;
    const len = 1000;
    const bytes = try std.testing.allocator.alloc(u8, 5 * page + 77);
    defer std.testing.allocator.free(bytes);
    for (bytes, 0..) |*byte, i| byte.* = @truncate(i * 31 ^ i >> 9);
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "window");
    try std.testing.expect(write_small(path, bytes));
    defer _ = linux.unlink(path);
    const larger_than_the_file = 8 * page;
    for ([_]u32{ Window.bytes_min(len), larger_than_the_file }) |bytes_max| {
        var w: Window = try .open(path, bytes_max);
        defer w.close();
        const moves = bytes_max < bytes.len;
        const at_the_end = bytes.len - len;
        for ([_]u64{ 0, page - 1, at_the_end, 2 * page + 1, 3 * page - 500, 5 }) |offset| {
            const mapped_before = w.mapped.ptr;
            const wanted = bytes[@intCast(offset)..][0..len];
            try std.testing.expectEqualSlices(u8, wanted, try w.at(offset, len));
            if (!moves) try std.testing.expectEqual(mapped_before, w.mapped.ptr);
        }
    }
}

test "a window on a file cut short since it was opened moves no more" {
    const page = std.heap.page_size_max;
    const zeros: [4 * page]u8 = @splat(0);
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "window-short");
    try std.testing.expect(write_small(path, &zeros));
    defer _ = linux.unlink(path);
    var w: Window = try .open(path, Window.bytes_min(1));
    defer w.close();
    var buffer: [1]u8 = undefined;
    var over_it: Writer = try .create(path, &buffer);
    over_it.write(zeros[0..page]);
    try std.testing.expectEqual(page, try over_it.close());
    try std.testing.expectError(error.SeekFailed, w.at(3 * page, 1));
}
