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

/// "<dir>/<name>" in `buffer`: the path of file `name` in folder `dir`.
pub fn path_in(buffer: []u8, dir: []const u8, name: []const u8) ![:0]u8 {
    assert(dir.len > 0);
    assert(name.len > 0);
    const path = try std.fmt.bufPrintSentinel(buffer, "{s}/{s}", .{ dir, name }, 0);
    assert(std.mem.endsWith(u8, path, name));
    return path;
}

/// "<dir>/<name>" in memory of `alloc`, the caller's to free: the path of file `name` in
/// folder `dir`, for a caller keeping it past the call, however many it keeps.
pub fn path_in_allocated(
    alloc: std.mem.Allocator,
    dir: []const u8,
    name: []const u8,
) error{OutOfMemory}![:0]u8 {
    assert(dir.len > 0);
    assert(name.len > 0);
    const path = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ dir, name }, 0);
    assert(path.len == dir.len + 1 + name.len);
    assert(std.mem.endsWith(u8, path, name));
    return path;
}

/// Why a file couldn't be mapped. Only `NotFound` and `EmptyFile` say there's nothing in
/// it; the others mean it may hold something that couldn't be read this time, which a
/// caller about to write over it must not take for nothing.
pub const MapError = error{ NotFound, OpenFailed, SeekFailed, EmptyFile, MmapFailed };

pub fn map(path: [*:0]const u8) MapError![]const u8 {
    assert(path[0] != 0);
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (failed(fd)) return if (os.not_found(fd)) error.NotFound else error.OpenFailed;
    defer _ = linux.close(@intCast(fd)); // Ignored: the mapping outlives it
    var end: linux.off_t = 0;
    if (failed(linux.llseek(@intCast(fd), 0, &end, linux.SEEK.END))) return error.SeekFailed;
    // A file larger than the address space (4 GB on a 32-bit device) can't be mapped whole
    // usize: mmap's length is the address space's size
    const size = std.math.cast(usize, end) orelse return error.MmapFailed;
    if (size == 0) return error.EmptyFile;
    const address = linux.mmap(
        null,
        size,
        .{ .READ = true },
        // Shared: a write to the file later, in place, shows in the mapping (on every
        // system, where a private mapping's is unspecified)
        .{ .TYPE = .SHARED },
        @intCast(fd),
        0,
    );
    if (failed(address)) return error.MmapFailed;
    assert(std.mem.isAligned(address, std.heap.page_size_min)); // Mappings start on a page
    return @as([*]const u8, @ptrFromInt(address))[0..size];
}

pub fn unmap(data: []const u8) void {
    assert(data.len > 0); // `map` never maps an empty file
    const rc = linux.munmap(data.ptr, data.len);
    assert(!failed(rc)); // It was mapped whole, by `map`
}

/// Whether `path` names something that can be read.
pub fn exists(path: [*:0]const u8) bool {
    assert(path[0] != 0);
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (failed(fd)) return false;
    assert(fd <= std.math.maxInt(i32)); // A descriptor, as every call taking one expects
    _ = linux.close(@intCast(fd)); // Ignored: only opened to see that it could be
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
    // Ignored: only read
    defer _ = linux.close(@intCast(fd));
    var end: linux.off_t = 0;
    if (failed(linux.llseek(@intCast(fd), 0, &end, linux.SEEK.END))) return 0;
    assert(end >= 0); // A file's end is never before its start
    return @intCast(end);
}

/// Why a small file wasn't read: there's none (`NotFound`, nothing to keep), or it's
/// there and may hold something this read couldn't get (`CantRead`), which a caller about
/// to write over it must never take for nothing.
pub const ReadError = error{ NotFound, CantRead };

/// A small file of noface's own: its start, as much as `buf` holds. noface writes such
/// a file sized to fit the buffer it's read back into, so one longer was damaged or
/// written by hand, and that's said in the log. A file that only grows, read for its
/// newest part, is read with `read_end`.
pub fn read_small(path: [*:0]const u8, buf: []u8) ReadError![]const u8 {
    const read = try read_start(path, buf);
    if (read.longer) {
        log.info("{s}: longer than the {d} bytes read of it", .{ path, buf.len });
    }
    return read.text;
}

/// A file the system keeps (in /sys or /proc, a mark in /tmp): its text, as much as
/// `buf` holds, or nothing when it's missing or can't be read, which for such a file
/// says the same. Its length is the system's, so one longer than `buf` is no news.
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
    defer _ = linux.close(fd); // Ignored: only read: nothing is lost if closing fails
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

/// A file of noface's own read whole, with read() into `alloc`, never mapped: a file
/// renamed over on the user drive while mapped faults the program on its next read of
/// the mapping, where a copy read in stays whole. Sized by its length as it's opened;
/// an empty file reads as none.
pub fn read_whole(alloc: std.mem.Allocator, path: [*:0]const u8) WholeError![]u8 {
    assert(path[0] != 0);
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failed(rc)) return if (os.not_found(rc)) error.NotFound else error.CantRead;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd); // Ignored: only read: nothing is lost if closing fails
    var end: linux.off_t = 0;
    if (failed(linux.llseek(fd, 0, &end, linux.SEEK.END))) return error.CantRead;
    // A file of noface's own is far below 4 GB: one larger can't be held whole here
    const size = std.math.cast(u32, end) orelse return error.OutOfMemory;
    if (size == 0) return error.NotFound;
    const out = try alloc.alloc(u8, size);
    errdefer alloc.free(out);
    var done: u32 = 0;
    // Each read moves at least a byte, or the file was cut short under it
    while (done < size) {
        const n = linux.pread(fd, out[done..].ptr, size - done, done);
        if (failed(n) or n == 0) return error.CantRead;
        done += @intCast(n);
    }
    assert(done == size);
    assert(out.len == size);
    return out;
}

/// One of the reader's own files that noface reads and writes back whole: a book's
/// place, the settings, the reading speed. Missing, it's a new one. There but unreadable,
/// what it holds is unknown: written over, it would be lost for good, so it never is.
/// The rule lives here, with the file, so no caller decides it again.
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

    /// Writes `parts` as the file's whole text, as `write_parts`, unless what it holds
    /// is unknown. Whether it was written, whole.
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
    defer _ = linux.close(fd); // Ignored: only read: nothing is lost if closing fails
    var size: linux.off_t = 0;
    if (failed(linux.llseek(fd, 0, &size, linux.SEEK.END))) return "";
    const from: u64 = @as(u64, @intCast(size)) -| buf.len;
    const n = linux.pread(fd, buf.ptr, buf.len, @intCast(from));
    if (failed(n)) return "";
    assert(n <= buf.len);
    const read = buf[0..n];
    if (from == 0) return read; // The whole file
    // Cut into a line: from the next whole one
    const first = std.mem.indexOfScalar(u8, read, '\n') orelse return "";
    return read[first + 1 ..];
}

/// Writes a file from start to end through `buffer`, the caller's. A write that fails
/// is remembered, and `finish` reports it, so the caller checks once, at the end.
pub const Writer = struct {
    fd: ?i32, // Null once closed, by `finish` or `close_unfinished`
    buffer: []u8,
    used: u32 = 0,
    size: u64 = 0, // Bytes written so far, those still in the buffer included
    broken: bool = false,

    /// The file at `path`, kept as it is, to write on at its end.
    pub fn append(path: [*:0]const u8, buffer: []u8) error{CantWrite}!Writer {
        assert(path[0] != 0);
        assert(buffer.len > 0);
        const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .APPEND = true, .CLOEXEC = true }, 0);
        if (failed(rc)) return error.CantWrite;
        const fd: i32 = @intCast(rc);
        const facts = linux.facts(fd) orelse {
            _ = linux.close(fd); // Ignored: nothing was written
            return error.CantWrite;
        };
        return .{ .fd = fd, .buffer = buffer, .size = facts.size };
    }

    pub fn write(w: *Writer, bytes: []const u8) void {
        assert(w.fd != null); // Never after `finish`
        assert(w.used <= w.buffer.len);
        if (bytes.len > w.buffer.len - w.used) w.flush();
        if (bytes.len > w.buffer.len) {
            // Larger than the buffer: straight through, after what was buffered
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
        const fd = w.fd.?; // Finished once
        assert(w.used <= w.buffer.len);
        w.flush();
        // On the drive before anything renames it over an old file: renamed first, a
        // power cut could leave the name over contents never written, and the old gone
        if (!w.broken and failed(linux.fsync(fd))) w.broken = true;
        // A file that can't be closed may be short
        if (failed(linux.close(fd))) w.broken = true;
        w.fd = null;
        if (w.broken) return error.CantWrite;
        assert(w.used == 0);
        return w.size;
    }

    /// Closes a file given up on before `finish`.
    fn close_unfinished(w: *Writer) void {
        assert(w.used <= w.buffer.len);
        _ = linux.close(w.fd.?); // Ignored: the file is removed, whole or not
        w.fd = null;
    }
};

/// A file written whole beside the one it replaces ("<path>.tmp"), onto the drive, and
/// renamed over it only then, so neither a crash nor a power cut can lose the old one,
/// and a reader holding the old one keeps reading the old one. Written through
/// `writer`; `finish` puts it on the drive and `replace` puts it in place: two steps, so
/// a caller writing several has all of them whole before any is in place. Given up on
/// at any step (`abandon`, which may be deferred over the whole of it), nothing is left
/// beside the old file. Made in place (`create`), as it holds its own paths.
pub const Beside = struct {
    writer: Writer,
    step: Step,
    target_buffer: [path_bytes_max]u8,
    target_len: u32,
    beside_buffer: [path_bytes_max + suffix.len]u8,
    beside_len: u32,

    const suffix = ".tmp";
    const Step = enum { writing, finished, placed, abandoned };

    pub const Error = error{ PathTooLong, CantWrite, CantReplace };

    /// A new, empty file beside `path`, written through `buffer`. The path is whole,
    /// from the root, so the folder whose entry the rename changes is named in it.
    pub fn create(b: *Beside, path: [*:0]const u8, buffer: []u8) Error!void {
        assert(path[0] == '/');
        assert(buffer.len > 0);
        const name = std.mem.sliceTo(path, 0);
        const target_path = std.fmt.bufPrintSentinel(&b.target_buffer, "{s}", .{name}, 0) catch
            return error.PathTooLong;
        const format = "{s}" ++ suffix;
        const beside_path = std.fmt.bufPrintSentinel(&b.beside_buffer, format, .{name}, 0) catch
            return error.PathTooLong;
        assert(std.mem.endsWith(u8, beside_path, suffix)); // Beside the real file, never it
        const flags: linux.O = .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = true,
            .CLOEXEC = true,
        };
        const rc = linux.open(beside_path, flags, 0o644);
        if (failed(rc)) return error.CantWrite;
        b.writer = .{ .fd = @intCast(rc), .buffer = buffer };
        b.step = .writing;
        b.target_len = @intCast(target_path.len);
        b.beside_len = @intCast(beside_path.len);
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
            b.step = .finished; // Closed, by `Writer.finish`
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

    /// Puts the rename onto the drive: the folder holding the file, synced, so after a
    /// power cut the name is the new file's, not the old one's again. Not an error of
    /// `replace`'s when it fails: the new file is in place already, and can't be put
    /// back, so its caller must take it as saved; and both the old file and the new
    /// were on the drive whole before the rename (`Writer.finish`), so a power cut
    /// before the folder is leaves one or the other under the name, never part of
    /// either. Only the newest save may be lost, as by a cut just before it: logged.
    /// The user drive (vfat, or FUSE over it) syncs a folder; a file system that can't
    /// (EINVAL) leaves its renames as durable as it makes them, the same.
    fn sync_folder(b: *const Beside) void {
        assert(b.step == .placed);
        const target_path = b.target();
        assert(target_path[0] == '/'); // Whole, from `create`
        const slash = std.mem.lastIndexOfScalar(u8, target_path, '/').?;
        // The root's own files are in "/", the slash itself
        const folder_len = @max(slash, 1);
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
        _ = linux.close(fd); // Ignored: only read; what it holds is on the drive or logged
    }

    /// Gives it up unless it's in place: closed if open, and removed.
    pub fn abandon(b: *Beside) void {
        switch (b.step) {
            .writing => b.writer.close_unfinished(),
            .finished => {},
            .placed, .abandoned => return,
        }
        // Ignored: one left over is only space, written over next time
        _ = linux.unlink(b.beside());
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

/// Writes `parts`, one after another, as the file's whole text, written `Beside` it.
/// Never an empty file in place of the old one. Whether the new text is the file's now,
/// whole on the drive: false leaves the old one, and the log says why nothing was saved.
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
    // Each write moves at least a byte, or fails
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
    assert(parts_buffer_bytes < copy_chunk_bytes); // A whole chunk goes straight through
}

/// Copies the file at `source` to `target`, replacing it, written `Beside` it, so a crash
/// or a power cut leaves either the old target or the whole copy, never part of one.
/// False when it wasn't copied.
pub fn copy_file(source: [*:0]const u8, target: [*:0]const u8) bool {
    assert(source[0] == '/');
    assert(target[0] == '/');
    const in_rc = linux.open(source, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failed(in_rc)) return false;
    const in: i32 = @intCast(in_rc);
    defer _ = linux.close(in); // Ignored: only read, nothing is lost if closing fails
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
    } else false; // Larger than any file copied
    if (!whole) return false;
    const size = out.finish() catch return false;
    assert(size <= copy_bytes_max);
    out.replace() catch return false;
    return true;
}

/// Puts what another program wrote to the file at `path` onto the drive, before it's
/// renamed over another: renamed first, a power cut could leave the name over contents
/// never written, and the old gone. Whether it's on the drive.
pub fn sync(path: [*:0]const u8) bool {
    assert(path[0] == '/');
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failed(rc)) return false;
    const fd: i32 = @intCast(rc);
    const synced = !failed(linux.fsync(fd));
    _ = linux.close(fd); // Ignored: only read here; what was written is on the drive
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
    _ = linux.close(@intCast(fd)); // Ignored: only opened to see that it could be
    return .here;
}

/// Adds `line` and its end at the end of the file at `path`, made if it isn't there:
/// on a line of its own, even after a last line a write cut short. Whether all of it
/// landed, closed whole.
pub fn append_line(path: [*:0]const u8, line: []const u8) bool {
    assert(path[0] == '/');
    assert(line.len > 0);
    assert(std.mem.indexOfScalar(u8, line, '\n') == null); // One line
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
        if (ok and last[0] != '\n') ok = write_all(fd, "\n"); // Ends the line cut short
    }
    if (ok) ok = write_all(fd, line);
    if (ok) ok = write_all(fd, "\n");
    // A close that fails can mean what was written didn't land
    const closed = !failed(linux.close(fd));
    return ok and closed;
}

/// Appends `text` to the file at `path`, as a shell's `echo text >> path` does.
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
    if (failed(rc)) return; // A log line that can't be written is only a log line
    const fd: i32 = @intCast(rc);
    _ = write_all(fd, text); // Likewise
    _ = linux.close(fd); // Ignored: likewise
}

test "a kept file there but unreadable is never written over; a missing one is new" {
    var buffer: [8]u8 = undefined;
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "kept");
    var missing = Kept.at(path);
    try std.testing.expectEqualStrings("", missing.read(&buffer));
    try std.testing.expect(missing.known); // None there: a new one, written freely
    // A link to itself is there but can't be opened, as on a drive failing a read
    try std.testing.expect(!failed(linux.symlink(path, path)));
    defer _ = linux.unlink(path); // Ignored: only /tmp is left fuller
    var unreadable = Kept.at(path);
    try std.testing.expectEqualStrings("", unreadable.read(&buffer));
    try std.testing.expect(!unreadable.write(&.{"over it"}));
    // Still the link: nothing was renamed over it
    try std.testing.expectError(error.CantRead, read_small(path, &buffer));
}

test "a small file missing and one there but unreadable are told apart" {
    var buffer: [8]u8 = undefined;
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "read-small");
    try std.testing.expectError(error.NotFound, read_small(path, &buffer));
    // A link to itself is there but can't be opened, as on a drive failing a read
    try std.testing.expect(!failed(linux.symlink(path, path)));
    defer _ = linux.unlink(path); // Ignored: only /tmp is left fuller
    try std.testing.expectError(error.CantRead, read_small(path, &buffer));
}

test "only a file that isn't there, or is empty, maps as nothing in it" {
    var buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&buffer, "map");
    try std.testing.expectError(error.NotFound, map(path));
    try std.testing.expect(!write_small(path, "")); // Never an empty file in place
    try std.testing.expectError(error.NotFound, map(path));
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try std.testing.expect(!failed(rc));
    try std.testing.expect(!failed(linux.close(@intCast(rc))));
    try std.testing.expectError(error.EmptyFile, map(path));
    try std.testing.expect(!failed(linux.unlink(path)));
    // A link to itself is there but can't be opened, as on a drive that fails a read
    try std.testing.expect(!failed(linux.symlink(path, path)));
    defer _ = linux.unlink(path);
    try std.testing.expectError(error.OpenFailed, map(path));
}

test "a whole file is read back as written; a missing or empty one reads as none" {
    var buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&buffer, "whole");
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.NotFound, read_whole(alloc, path));
    try std.testing.expect(write_parts(path, &.{ "two ", "parts" }));
    defer _ = linux.unlink(path); // Ignored: only /tmp is left fuller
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
    const tmp_path = try std.fmt.bufPrintSentinel(&tmp_buffer, "{s}.tmp", .{path}, 0);
    try std.testing.expect(!failed(linux.symlink(tmp_path, tmp_path))); // Can't be opened
    defer _ = linux.unlink(tmp_path);
    // Said, as well as kept: the caller learns its save didn't happen
    try std.testing.expect(!write_parts(path, &.{ "new", " and more" }));
    const data = try map(path);
    defer unmap(data);
    try std.testing.expectEqualStrings("old", data);
}

test "a save to a long path is written, and leaves nothing beside it" {
    var buffer: [path_bytes_max]u8 = undefined;
    // Over 400 bytes, while no name in it is over the 255 a folder allows
    const between: [400]u8 = comptime blk: {
        var steps: [400]u8 = undefined;
        for (0..200) |i| steps[i * 2 ..][0..2].* = "/.".*;
        break :blk steps;
    };
    // Under /tmp's own "." again and again
    const pid = linux.getpid();
    const format = "/tmp{s}/noface-long-{d}";
    const path = try std.fmt.bufPrintSentinel(&buffer, format, .{ between, pid }, 0);
    _ = linux.unlink(path); // Ignored: only there after a run that stopped
    try std.testing.expect(path.len > 400);
    defer _ = linux.unlink(path);
    try std.testing.expect(write_parts(path, &.{ "a", "b" }));
    const data = try map(path);
    defer unmap(data);
    try std.testing.expectEqualStrings("ab", data);
    var tmp_buffer: [path_bytes_max]u8 = undefined;
    const tmp_path = try std.fmt.bufPrintSentinel(&tmp_buffer, "{s}.tmp", .{path}, 0);
    try std.testing.expect(!exists(tmp_path));
}
