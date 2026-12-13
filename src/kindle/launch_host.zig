//! How the launcher (src/launch.zig) starts noface on the Kindle: its wait, Amazon's
//! jobman ended first, and its word that noface can't run, printed by Amazon's eips.
//! Conforms to platform/contracts.zig `Launch`.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.launch_host);
const service = @import("../sys/service.zig");
const process = @import("../sys/process.zig");

/// From the search bar, KPM repaints the stock screen about 2 s after launching:
/// noface starts after that, so it isn't drawn over.
pub const start_wait_ms: u32 = 2_000;

/// Amazon's tool that prints text over whatever the screen shows, in a grid of
/// character cells, on every Kindle whatever its panel driver.
const eips: [*:0]const u8 = "/usr/sbin/eips";
/// The cell a notice's first line starts in, counted from the top left one: one in
/// from the screen's edges, its lines on the rows after it.
const notice_column: [:0]const u8 = "1";
const notice_first_row = 1;
/// The most lines a notice has: a few short ones, said plainly.
const notice_lines_max = 4;

/// Ends Amazon's jobman, which competes for the screen.
pub fn before_start() void {
    _ = service.signal_named("jobman", .TERM);
}

/// Prints `lines` over the Kindle's own screen with eips, a row each, left there until
/// the stock screens next draw over them.
pub fn notice(lines: []const [:0]const u8) void {
    assert(lines.len > 0);
    assert(lines.len <= notice_lines_max);
    for (lines, notice_first_row..) |line, row| {
        var row_text: [4:0]u8 = undefined;
        comptime assert(notice_first_row + notice_lines_max < 1000); // Three digits at most
        const made = std.fmt.bufPrintSentinel(&row_text, "{d}", .{row}, 0);
        const row_arg = made catch unreachable; // Ignored: fits, as asserted
        const argv = [_:null]?[*:0]const u8{ eips, notice_column, row_arg, line };
        var out: [64]u8 = undefined;
        if (process.run(&argv, &out) == null) log.info("eips: no answer", .{});
    }
}
