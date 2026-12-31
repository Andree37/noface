//! A pipe a thread of noface's writes a byte down as something it does ends, so the
//! event loop's wait, which polls, ends then: the worker's job done (sys/worker.zig) and
//! the screen's refresh finished (epd/screen.zig). Whether the byte comes before or after
//! what it says is told is the writer's to decide.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("calls.zig");
const os = @import("os.zig");
const failed = os.failed;

const log = std.log.scoped(.wake_pipe);

pub const Error = error{WakePipe};

/// What a read of the pipe takes at most.
const read_bytes = 64;
/// What a pipe holds: Linux's default of 16 pages of 4 KiB.
pub const pipe_bytes = 16 * 4096;
const reads_max = pipe_bytes / read_bytes;

/// Both ends non-blocking: the writer never waits on a full pipe, nor a read on an
/// empty one. Made before the thread that writes to it, closed once it has ended.
pub const WakePipe = struct {
    ends: [2]i32,

    /// No pipe: none made yet, or closed.
    pub const none: WakePipe = .{ .ends = .{ -1, -1 } };

    pub fn open() Error!WakePipe {
        var ends: [2]i32 = undefined;
        if (failed(linux.pipe2(&ends, .{ .CLOEXEC = true }))) return error.WakePipe;
        var result: WakePipe = .{ .ends = ends };
        errdefer result.close();
        for (ends) |end| {
            if (!linux.set_nonblocking(end)) return error.WakePipe;
        }
        assert(result.ends[0] >= 0);
        assert(result.ends[1] >= 0);
        return result;
    }

    /// Closes both ends, once the thread that writes to it has ended.
    pub fn close(p: *WakePipe) void {
        assert(p.ends[0] >= 0);
        assert(p.ends[1] >= 0);
        for (p.ends) |end| os.close(end);
        p.* = none;
    }

    /// The end a wait polls.
    pub fn read_end(p: *const WakePipe) i32 {
        assert(p.ends[0] >= 0);
        return p.ends[0];
    }

    /// One byte down it, on the writer's thread: a wait that polls it ends.
    pub fn signal(p: *const WakePipe) void {
        assert(p.ends[0] >= 0);
        assert(p.ends[1] >= 0);
        const byte = [1]u8{0};
        const rc = linux.write(p.ends[1], &byte, byte.len);
        if (!failed(rc)) return;
        const wakes_already = os.errno_of(rc) == .AGAIN;
        if (!wakes_already) log.info("wake-up not written: error {d}", .{os.errno_number(rc)});
    }

    /// Reads every byte written so far, so the next poll waits again.
    pub fn drain(p: *const WakePipe) void {
        assert(p.ends[0] >= 0);
        assert(p.ends[1] >= 0);
        var bytes: [read_bytes]u8 = undefined;
        for (0..reads_max) |_| {
            const got = linux.read(p.ends[0], &bytes, bytes.len);
            const empty = failed(got) or got < bytes.len;
            if (empty) return;
        }
    }
};

/// Whether `p`'s read end has a byte to read, without waiting.
fn readable(p: *const WakePipe) bool {
    var fds = [1]linux.pollfd{.{ .fd = p.read_end(), .events = linux.POLL.IN, .revents = 0 }};
    return linux.poll(&fds, fds.len, 0) == 1;
}

test "a byte down the pipe ends a poll, and once it's drained none does" {
    var p: WakePipe = try .open();
    defer p.close();
    try std.testing.expect(!readable(&p));
    p.signal();
    try std.testing.expect(readable(&p));
    p.drain();
    try std.testing.expect(!readable(&p));
}

test "bytes more than one read takes are drained at once, and an empty pipe too" {
    var p: WakePipe = try .open();
    defer p.close();
    for (0..2 * read_bytes + 1) |_| p.signal();
    try std.testing.expect(readable(&p));
    p.drain();
    try std.testing.expect(!readable(&p));
    p.drain();
    try std.testing.expect(!readable(&p));
}

test "a full pipe takes no more bytes, and wakes its reader once it's drained and written" {
    var p: WakePipe = try .open();
    defer p.close();
    for (0..pipe_bytes + 1) |_| p.signal();
    try std.testing.expect(readable(&p));
    p.drain();
    try std.testing.expect(!readable(&p));
    p.signal();
    try std.testing.expect(readable(&p));
}
