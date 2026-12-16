//! A pipe a thread of noface's writes a byte down as something it does ends, so the
//! event loop's wait, which polls, ends then: the worker's job done (sys/worker.zig) and
//! the screen's refresh finished (epd/screen.zig). Only the byte passes: whether it's
//! written before or after what it says is told is the writer's to decide, as each
//! reader looks at that in its own order.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("calls.zig");
const failed = @import("os.zig").failed;

pub const Error = error{WakePipe};

/// What a read of the pipe takes at most, and the most reads that empty it: a pipe
/// holds Linux's default of 16 pages of 4 KiB.
const read_bytes = 64;
const reads_max = 16 * 4096 / read_bytes;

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
        for (p.ends) |end| _ = linux.close(end); // Ignored: only wake-up bytes pass
        p.* = none;
    }

    /// The end a wait polls.
    pub fn read_end(p: *const WakePipe) i32 {
        assert(p.ends[0] >= 0);
        return p.ends[0];
    }

    /// One byte down it, on the writer's thread: a wait that polls it ends.
    pub fn signal(p: *const WakePipe) void {
        assert(p.ends[0] >= 0); // Open whole, till the writer's thread has ended
        assert(p.ends[1] >= 0);
        const byte = [1]u8{0};
        // Ignored: a full pipe has a wake-up waiting already, all a byte says
        _ = linux.write(p.ends[1], &byte, 1);
    }

    /// Reads every byte written so far, so the next poll waits again.
    pub fn drain(p: *const WakePipe) void {
        assert(p.ends[0] >= 0);
        assert(p.ends[1] >= 0); // Open whole, till the writer's thread has ended
        var bytes: [read_bytes]u8 = undefined;
        for (0..reads_max) |_| {
            const got = linux.read(p.ends[0], &bytes, bytes.len);
            if (failed(got) or got < bytes.len) return; // Empty, as it's non-blocking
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
    // More than one read takes, written before any was read: all drained at once
    for (0..2 * read_bytes + 1) |_| p.signal();
    try std.testing.expect(readable(&p));
    p.drain();
    try std.testing.expect(!readable(&p));
    // Drained empty: nothing waits on it
    p.drain();
    try std.testing.expect(!readable(&p));
}
