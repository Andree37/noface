//! The app's log: how every program running the app's code (noface, its launcher, the
//! scenarios) prints what the app says through `std.log`, each line plain, as it lands
//! in noface.log on the device, so a scenario reads the same lines the device writes.
//!
//! The app says what it does through `std.log.scoped`, at `.info`: the unit tests'
//! runner keeps those lines quiet, where they would read as a failure. `std.debug.print`
//! is left to what's output rather than the app's log: a tool's or the scenario runner's
//! report, a test's message on failing, and a crash's report.
const std = @import("std");

/// The level every program logs at: all the app says, whatever the build's mode.
pub const level: std.log.Level = .info;

/// Prints a line of the log as it was said: no level or scope before it.
// Assertions: `std.log`'s own hook, given only what the app said through it.
pub fn plain(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    arguments: anytype,
) void {
    _ = message_level; // Every level is a line of the same log
    _ = scope;
    std.debug.print(format ++ "\n", arguments);
}
