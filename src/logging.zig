//! The app's log: how every program running the app's code (noface, its launcher, the
//! scenarios) prints what the app says through `std.log`, each line plain, as it lands
//! in noface.log on the device, so a scenario reads the same lines the device writes.
const std = @import("std");
const assert = std.debug.assert;

/// The level every program logs at: all the app says, whatever the build's mode.
pub const level: std.log.Level = .info;

/// Prints a line of the log as it was said, whatever its level and scope: `std.log`'s own
/// hook (`std.Options.logFn`).
pub fn plain(
    comptime _: std.log.Level,
    comptime _: @EnumLiteral(),
    comptime format: []const u8,
    arguments: anytype,
) void {
    comptime assert(format.len > 0);
    comptime assert(format[format.len - 1] != '\n');
    std.debug.print(format ++ "\n", arguments);
}
