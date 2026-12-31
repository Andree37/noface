//! A report written a line at a time to a file descriptor: what `noface doctor`
//! (src/doctor.zig) says, and the device family's own lines in it
//! (platform/contracts.zig `Diagnosis`). It owns the buffer each line is made in.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("file.zig");
const linux = @import("calls.zig");
const os = @import("os.zig");

const log = std.log.scoped(.report);

/// The longest line a report writes: one longer is left out rather than cut short.
const line_bytes_max = 256;

pub const Report = struct {
    fd: i32,
    buffer: [line_bytes_max]u8 = undefined,

    pub fn at(fd: i32) Report {
        assert(fd >= 0);
        return .{ .fd = fd };
    }

    /// One line, written to the report's file descriptor. A line too long for the
    /// buffer is left out rather than cut short.
    pub fn line(r: *Report, comptime format: []const u8, arguments: anytype) void {
        assert(r.fd >= 0);
        const text = std.fmt.bufPrint(&r.buffer, format ++ "\n", arguments) catch return;
        assert(text.len <= r.buffer.len);
        const written = linux.write(r.fd, text.ptr, text.len);
        if (os.failed(written)) log.info("report: a line couldn't be written", .{});
    }
};

/// A small system file's text, without the spaces, newlines and zeros around it, read
/// into `buffer`: empty when it can't be read.
pub fn read_trim(path: [*:0]const u8, buffer: []u8) []const u8 {
    assert(buffer.len > 0);
    const text = std.mem.trim(u8, file.read_system(path, buffer), " \n\x00");
    assert(text.len <= buffer.len);
    return text;
}

test "a line too long is left out, and a short one is written whole" {
    var pipe: [2]i32 = undefined;
    try std.testing.expect(!os.failed(linux.pipe2(&pipe, .{})));
    defer _ = linux.close(pipe[0]);
    var r: Report = .at(pipe[1]);
    const long: [line_bytes_max]u8 = @splat('x');
    r.line("{s}", .{&long});
    r.line("model:   {s}", .{"pretend"});
    _ = linux.close(pipe[1]);
    var got: [line_bytes_max]u8 = undefined;
    const read = linux.read(pipe[0], &got, got.len);
    try std.testing.expectEqualStrings("model:   pretend\n", got[0..read]);
}
