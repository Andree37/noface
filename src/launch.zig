//! The noface launcher (noface-launch): starts noface on the Kindle, and puts the
//! Kindle's own screens back however noface ends. A program of its own, apart from
//! noface, so that noface crashing, hanging, being killed (`killall noface`) or missing
//! never takes it down with it: it is what makes the Kindle usable again.
//!
//!   noface-launch [kpm]     From KPM (";kpm launch noface"): returns at once, and opens
//!                           noface 2 s later, once KPM has repainted the stock screen.
//!   noface-launch now       The same without the wait: over SSH, or after an update.
//!   noface-launch autostart From the system's startup file, at boot (src/kindle/boot.zig).
//!   noface-launch export    Writes the book list (src/kindle/catalog_export.zig).
//!   noface-launch e2e <dir> noface on the test books in <dir>/documents, keeping what
//!                           it writes in <dir>/data, for end-to-end tests on the
//!                           Kindle (tools/e2e.zig plays them): the reader's books,
//!                           places and settings are never touched. It starts as any
//!                           start does, so it still writes the Kindle's book list.
//!
//! KPM's launch.sh passes no argument, which means "kpm".
//! What it prints goes to noface-data/launch.log; noface's own output to noface.log.
const std = @import("std");
const assert = std.debug.assert;
const paths = @import("kindle/paths.zig");
const own_paths = @import("sys/paths.zig");
const boot = @import("kindle/boot.zig");
const catalog_export = @import("kindle/catalog_export.zig");
const stock_ui = @import("kindle/stock_ui.zig");
const platform = @import("platform.zig");
const supervisor = @import("kindle/supervisor.zig");
const NotePath = @import("sys/wifi_note.zig").NotePath;
const wifi_saver = platform.wifi_saver;
const service = @import("sys/service.zig");
const os = @import("sys/os.zig");
const file = @import("sys/file.zig");

const launch_log = paths.data_dir ++ "/" ++ own_paths.data.launch_log;

const Mode = enum { kpm, now, autostart, export_list, e2e };

/// From the search bar, KPM repaints the stock screen about 2 s after launching:
/// noface starts after that, so it isn't drawn over.
const kpm_wait_ms = 2_000;
/// At boot, the Kindle's home gets a moment to finish drawing before noface opens over it.
const boot_wait_ms = 20_000;
/// At boot, the connection manager gets this long to come up before Wi-Fi is put back.
const boot_wifi_wait_ms = 30_000;

comptime {
    assert(kpm_wait_ms < boot_wait_ms);
    assert(std.mem.endsWith(u8, paths.launcher, "/noface-launch"));
}

/// A code address, as the panic handler is given one: the size of a pointer.
const Address = @Int(.unsigned, @bitSizeOf(*const anyopaque));

/// A crash in the launcher must still put the Kindle's own screens back.
pub const panic = std.debug.FullPanic(struct {
    fn crash(message: []const u8, first: ?Address) noreturn {
        if (stock_ui.paused) stock_ui.restore(platform.Screen.flash_whole);
        std.debug.defaultPanic(message, first);
    }
}.crash);

pub fn main(init: std.process.Init.Minimal) void {
    const argv = init.args.vector;
    assert(argv.len >= 1); // The program's own name comes first
    const argument: []const u8 = if (argv.len >= 2) std.mem.sliceTo(argv[1], 0) else "kpm";
    const mode = mode_of(argument);
    const envp: [*:null]const ?[*:0]const u8 = init.environ.block.slice.ptr;
    assert(envp[init.environ.block.slice.len] == null); // As execve wants it
    switch (mode) {
        .export_list => catalog_export.run(),
        .autostart => autostart(envp),
        .e2e => e2e(envp, if (argv.len >= 3) std.mem.sliceTo(argv[2], 0) else ""),
        .kpm, .now => {
            // KPM (or the shell) gets its prompt back straight away
            const side = service.detach(launch_log) catch |err| {
                std.debug.print("launch: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
            if (side == .parent) return;
            if (mode == .kpm) os.sleep_ms(kpm_wait_ms);
            start(envp, supervisor.kindle_folders);
        },
    }
}

/// Runs noface on a test's folder, from SSH: returns at once, as `now` does. Its books are
/// the EPUBs in <dir>/documents (no Kindle books: its book list is empty), and all it
/// writes goes in <dir>/data, its log too.
fn e2e(envp: [*:null]const ?[*:0]const u8, dir: []const u8) void {
    if (dir.len == 0 or dir[0] != '/') {
        std.debug.print("e2e: give the test folder by its full path\n", .{});
        std.process.exit(2);
    }
    var buffers: [3][file.own_path_bytes_max]u8 = undefined;
    const folders: supervisor.Folders = .{
        .data = std.fmt.bufPrint(&buffers[0], "{s}/data", .{dir}) catch std.process.exit(2),
        .library = std.fmt.bufPrint(&buffers[1], "{s}/library.tsv", .{dir}) catch
            std.process.exit(2),
        .documents = std.fmt.bufPrint(&buffers[2], "{s}/documents", .{dir}) catch
            std.process.exit(2),
    };
    assert(std.mem.startsWith(u8, folders.data, dir));
    const side = service.detach(launch_log) catch std.process.exit(1);
    if (side == .parent) return;
    start(envp, folders);
}

/// Which mode an argument asks for; anything not named is KPM's.
pub fn mode_of(argument: []const u8) Mode {
    assert(@typeInfo(Mode).@"enum".field_names.len == 5);
    if (std.mem.eql(u8, argument, "now")) return .now;
    if (std.mem.eql(u8, argument, "e2e")) return .e2e;
    if (std.mem.eql(u8, argument, "export")) return .export_list;
    if (std.mem.eql(u8, argument, "autostart")) return .autostart;
    return .kpm;
}

/// At boot: puts back Wi-Fi left off by a restart mid-book, and opens noface if the
/// reader asked for that and it hasn't failed to start three boots in a row. Returns
/// at once, so boot carries on.
fn autostart(envp: [*:null]const ?[*:0]const u8) void {
    assert(envp[0] == null or envp[0].?[0] != 0);
    if (!boot.first_this_boot()) return;
    // Airplane mode noface turned on for reading, left on by a hard restart mid-book:
    // undo it now, at boot, before the reader can make airplane mode their own choice.
    // In the background, as the connection manager may not be up yet.
    comptime assert(platform.storage.data_dir.len <= file.own_path_bytes_max);
    const data_dir = platform.storage.data_dir;
    const wifi_note = NotePath.in(data_dir) catch unreachable; // Ignored: fits, as asserted
    if (wifi_saver.marked(&wifi_note)) {
        const side = service.detach("/dev/null") catch .parent; // Not forked: tried next start
        if (side == .child) {
            os.sleep_ms(boot_wifi_wait_ms);
            wifi_saver.restore(&wifi_note);
            std.process.exit(0);
        }
    }
    if (!boot.should_start()) return;
    assert(!stock_ui.paused);
    // Straight to noface rather than through KPM: KPM's waits are for the search
    // keyboard, which isn't there at boot
    const side = service.detach(launch_log) catch |err| {
        std.debug.print("autostart: {s}\n", .{@errorName(err)});
        return;
    };
    if (side == .parent) return;
    os.sleep_ms(boot_wait_ms);
    start(envp, supervisor.kindle_folders);
}

/// Opens noface: ends Amazon's jobman (which competes for the screen), writes the book
/// list, then runs noface until it ends. Ends the process.
fn start(envp: [*:null]const ?[*:0]const u8, folders: supervisor.Folders) noreturn {
    assert(!stock_ui.paused);
    print_launch_time(os.unix_time());
    _ = service.signal_named("jobman", .TERM);
    catalog_export.run();
    const code = supervisor.run(envp, folders, platform.Screen.flash_whole);
    assert(!stock_ui.paused);
    std.process.exit(@intCast(@min(code, 255)));
}

/// "launch Sat Nov 14 10:00:00 UTC 2026", as `date` printed it.
fn print_launch_time(unix_seconds: u64) void {
    assert(unix_seconds > 0);
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = unix_seconds };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    const weekdays = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_][]const u8{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };
    assert(month_day.month.numeric() >= 1);
    std.debug.print("launch {s} {s} {d:>2} {d:0>2}:{d:0>2}:{d:0>2} UTC {d}\n", .{
        weekdays[@intCast(day.day % 7)], // 1 Jan 1970 was a Thursday
        months[month_day.month.numeric() - 1],
        month_day.day_index + 1,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
        year_day.year,
    });
}

test "each way in is told apart" {
    try std.testing.expectEqual(Mode.kpm, mode_of("/mnt/us/kmc/kpm/packages/noface/launch.sh"));
    try std.testing.expectEqual(Mode.kpm, mode_of("kpm"));
    try std.testing.expectEqual(Mode.now, mode_of("now"));
    try std.testing.expectEqual(Mode.export_list, mode_of("export"));
    try std.testing.expectEqual(Mode.autostart, mode_of("autostart"));
    try std.testing.expectEqual(Mode.e2e, mode_of("e2e"));
}
