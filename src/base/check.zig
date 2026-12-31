//! Checks of noface's own invariants that run in every build mode, `-Dfast=true` among
//! them, where the compiler takes `std.debug.assert` as true. One that fails stops noface
//! with what broke, and the launcher (src/launcher/supervisor.zig) puts the device back to
//! stock. What a book, the catalog or a setting holds is never checked so: it's an error.
const std = @import("std");
const assert = std.debug.assert;

/// Stops noface when `ok` is false. `what` says what should have been true.
pub inline fn that(ok: bool, comptime what: []const u8) void {
    comptime assert(what.len > 0);
    if (!ok) failed(what);
}

/// Like `that`, with values in the message:
/// `check.thatf(i < n, "page {d} of {d}", .{ i, n })`.
pub inline fn thatf(ok: bool, comptime what: []const u8, args: anytype) void {
    comptime assert(what.len > 0);
    comptime assert(@typeInfo(@TypeOf(args)) == .@"struct");
    if (!ok) failedf(what, args);
}

fn failed(comptime what: []const u8) noreturn {
    @branchHint(.cold);
    comptime assert(what.len > 0);
    std.debug.panic("check failed: " ++ what, .{});
}

fn failedf(comptime what: []const u8, args: anytype) noreturn {
    @branchHint(.cold);
    comptime assert(what.len > 0);
    comptime assert(@typeInfo(@TypeOf(args)) == .@"struct");
    std.debug.panic("check failed: " ++ what, args);
}

test "checks that hold do nothing" {
    that(true, "never shown");
    thatf(1 < 2, "never shown {d}", .{1});
}
