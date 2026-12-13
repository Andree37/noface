//! How the launcher (src/launch.zig) starts noface on the Kindle: its wait, Amazon's
//! jobman ended first and the ways to open noface kept current, and its word that
//! noface can't run, printed by Amazon's eips. Conforms to platform/contracts.zig
//! `Launch`.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.launch_host);
const service = @import("../sys/service.zig");
const process = @import("../sys/process.zig");
const file = @import("../sys/file.zig");
const calls = @import("../sys/calls.zig");
const paths = @import("paths.zig");
const Kept = @import("kept_copy.zig").Kept;
const os = @import("../sys/os.zig");
const contracts = @import("../platform/contracts.zig");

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

/// The starter's copies noface keeps current: the library's item, and KPM's package.
const library_item: Kept = .{ .shipped = paths.starter, .copy = paths.library_item };
const kpm_item: Kept = .{ .shipped = paths.starter, .copy = paths.kpm_item };

/// Ends Amazon's jobman, which competes for the screen, and keeps the ways to open
/// noface current: the library's item, and KPM's package where KPM is installed.
pub fn before_start() void {
    // KPM's copy goes in a folder of noface's own inside KPM's, made only where KPM is
    comptime assert(std.mem.startsWith(u8, paths.kpm_item, paths.kpm_package ++ "/"));
    comptime assert(std.mem.startsWith(u8, paths.kpm_package, paths.kpm_packages ++ "/"));
    _ = service.signal_named("jobman", .TERM);
    keep(&library_item);
    if (file.exists(paths.kpm_packages)) {
        _ = calls.mkdir(paths.kpm_package, 0o755); // Ignored: there already, or the copy fails
        keep(&kpm_item);
    }
}

/// Puts the shipped starter where its copy is missing or an older version's, and says
/// so in the log. Nothing else is touched.
fn keep(kept: *const Kept) void {
    assert(std.mem.eql(u8, kept.shipped, paths.starter));
    assert(std.mem.endsWith(u8, kept.copy, ".sh"));
    const state = kept.state();
    switch (state) {
        .current, .unshipped => {},
        .missing, .outdated => {
            const ok = kept.copy_over();
            log.info("launch: {s} was {s}, copied: {}", .{ kept.copy, @tagName(state), ok });
        },
    }
}

/// Where a KMC jailbreak keeps its su (gandalf), which runs a command as root for a
/// program that isn't: the library launcher's, KPM's, then each architecture's own,
/// the first two linked to the right one by KMC's hotfix. One of another architecture
/// may run too; one that can't is passed over.
const su_paths = [_][:0]const u8{
    "/var/local/mkk/su",
    "/var/local/kmc/bin/su",
    "/var/local/kmc/kindlehf/bin/su",
    "/var/local/kmc/kindlepw2/bin/su",
};

/// The longest su may take to run the launcher as root: that copy only leaves its
/// session (src/launch.zig) and returns.
const su_wait_ms: u64 = 10_000;

/// What the library's launcher shows, from what noface-launch prints, when no su gave
/// it root.
const refused_lines =
    \\noface needs root to start, and the jailbreak's su refused it.
    \\Run the KMC hotfix again, then open noface once more.
;

/// Root, which noface needs for the screen and the touch panel: had already from SSH
/// and KPM; the library's launcher runs noface's starter as the framework user, so the
/// launcher runs again as root through KMC's su, the first that does it.
pub fn with_rights() contracts.Rights {
    comptime assert(su_paths.len > 0);
    comptime assert(std.mem.startsWith(u8, paths.launcher, "/")); // As su's shell runs it
    if (calls.getuid() == 0) return .here;
    for (su_paths) |su| {
        if (!file.exists(su)) continue;
        const argv = [_:null]?[*:0]const u8{ su, "-c", paths.launcher };
        const child = process.spawn(&argv) orelse continue;
        _ = calls.close(child.out); // Ignored: only read, never written: what it prints is unread
        const code = process.wait_until(child.pid, os.now_us() + su_wait_ms * 1000);
        if (code == 0) return .handed_over;
        log.info("launch: {s} gave no root ({?d})", .{ su, code });
    }
    // To where the library's launcher shows it: its pipe, the launcher's own output
    std.debug.print("{s}\n", .{refused_lines});
    return .refused;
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
