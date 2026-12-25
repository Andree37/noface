//! The noface launcher (noface-launch): starts noface on the device, and puts the
//! device's own screens back however noface ends. A program of its own, apart from
//! noface, so that noface crashing, hanging, being killed (`killall noface`) or missing
//! never takes it down with it: it is what makes the device usable again. What differs
//! between devices is the family's (`platform.launch`, `.home`, `.power`, `.catalog`,
//! `.radio`, `.start_at_boot`, `.wifi_saver`, `.storage`); what runs and watches noface
//! is src/launcher/.
//!
//!   noface-launch [launched] From the device's own launcher (the family's, as its
//!                            starter in device/<family>/ calls it): returns at once,
//!                            and opens noface once that launcher has drawn its screen
//!                            (`start_wait_ms`). The first launch of each version runs
//!                            the doctor first (launcher/first_run.zig): on a device
//!                            noface can't run on, it says so on the device's own
//!                            screen, where its report is, and opens nothing.
//!   noface-launch now        The same without the wait: over SSH, or after an update.
//!   noface-launch autostart  From the device's startup file, at boot
//!                            (src/launcher/boot_guard.zig).
//!   noface-launch export     Writes the device's book list (its family's catalog).
//!   noface-launch e2e <dir>  noface on the test books in <dir>/documents, keeping what
//!                            it writes in <dir>/data, for end-to-end tests on the
//!                            device (tools/e2e.zig plays them): the reader's books,
//!                            places and settings are never touched. It starts as any
//!                            start does, so it still writes the device's book list.
//!
//! Any other argument, or none, means "launched".
//! What it prints goes to noface-data/launch.log; noface's own output to noface.log.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("base/path.zig").path_in;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.launch);
const own_paths = @import("sys/paths.zig");
const platform = @import("platform.zig");
const boot_guard = @import("launcher/boot_guard.zig");
const supervisor = @import("launcher/supervisor.zig");
const first_run = @import("launcher/first_run.zig");
const NotePath = @import("sys/wifi_note.zig").NotePath;
const service = @import("sys/service.zig");
const os = @import("sys/os.zig");
const linux = @import("sys/calls.zig");
const file = @import("sys/file.zig");
const dry_run = @import("sys/dry_run.zig");
const test_paths = @import("sys/test_paths.zig");
const logging = @import("logging.zig");
const calendar = @import("base/calendar.zig");

const storage = platform.storage;
const launch = platform.launch;
const home = platform.home;
const wifi_saver = platform.wifi_saver;

const launch_log = storage.data_dir ++ "/" ++ own_paths.data.launch_log;

/// The device's own folders: its data folder, and the book list in it, the one place
/// the family's catalog writes it (`platform.catalog.export_now`) and noface reads it.
const device_folders: own_paths.Folders = .{
    .data = storage.data_dir,
    .library = storage.data_dir ++ "/" ++ own_paths.data.library,
};

/// What the first launch's check reads and writes: the app's version, and the doctor's
/// report and the version it passed, in the device's data folder.
const first_run_places: first_run.Places = .{
    .reader = storage.reader,
    .version = storage.app_dir ++ "/" ++ own_paths.app.version,
    .data = storage.data_dir,
    .report = storage.data_dir ++ "/" ++ own_paths.data.doctor_report,
    .passed = storage.data_dir ++ "/" ++ own_paths.data.doctor_passed,
};
/// The longest the doctor may take: it reads the device's files and asks its services a
/// few questions, each answered or given up on within `answer_us`, so ten of those is
/// room to spare.
const doctor_us_max = 10 * platform.status.answer_us;
/// What the device shows when the doctor finds noface can't run on it: that, and where
/// its report is, as the drive shows over USB, when it could be written.
const cannot_run_line = "noface can't run on this " ++ platform.device_word ++ ".";
const cannot_run_notice = [_][:0]const u8{
    cannot_run_line,
    "The report is in " ++ std.fs.path.basename(storage.data_dir) ++ "/" ++
        own_paths.data.doctor_report,
};
const cannot_run_unreported_notice = [_][:0]const u8{cannot_run_line};

const Mode = enum { launched, now, autostart, export_list, e2e };

comptime {
    assert(std.mem.endsWith(u8, storage.launcher, "/noface-launch"));
    // The radio's note fits beside any data folder noface takes, the device's too
    assert(storage.data_dir.len <= file.own_path_bytes_max);
}

/// A code address, as the panic handler is given one: the size of a pointer.
const Address = @Int(.unsigned, @bitSizeOf(*const anyopaque));

/// Where the running noface notes the radio it turned off: the launcher's own, set as
/// noface starts, so its panic handler puts the radio back too.
var run_note: ?NotePath = null;
/// Whether `put_back` has begun: a crash inside it reaches it again from the panic
/// handler, which must then go straight on to report the crash.
var putting_back = false;

/// What the launcher and the app's code it runs log, plain, into launch.log
/// (logging.zig).
pub const std_options: std.Options = .{ .logFn = logging.plain, .log_level = logging.level };

/// A crash in the launcher must still put the device's own screens back, and the radio.
pub const panic = std.debug.FullPanic(struct {
    fn crash(message: []const u8, first: ?Address) noreturn {
        put_back();
        std.debug.defaultPanic(message, first);
    }
}.crash);

/// The device's own screens back, if they're paused, then the radio noface turned off,
/// if it did, and the device tests' switch off: however noface ended, the launcher's own
/// crash too.
fn put_back() void {
    const note: ?*const NotePath = if (run_note) |*n| n else null;
    put_back_once(home, wifi_saver, &putting_back, platform.Screen.flash_whole, note);
}

/// Puts `Home`'s screens back, then `Saver`'s radio if `note` is given, then switches
/// the device tests' switch off (sys/dry_run.zig), which `start` set for a test's run: a
/// test never leaves it for the reader's own noface, whichever launcher starts that.
/// Once, however often it's reached, `begun` remembering. The screens come first on
/// purpose: they're what makes the device usable again, so a fault putting the radio
/// back finds them back already.
fn put_back_once(
    comptime Home: type,
    comptime Saver: type,
    begun: *bool,
    flash: *const fn () void,
    note: ?*const NotePath,
) void {
    if (begun.*) return;
    begun.* = true;
    Home.restore(flash);
    assert(!Home.paused()); // The first pass, run to its end
    // In case noface couldn't turn it back on itself
    if (note) |n| Saver.restore(n);
    if (!dry_run.set(false)) log.info("launch: the device tests' switch left on", .{});
    assert(begun.*);
}

pub fn main(init: std.process.Init.Minimal) void {
    const argv = init.args.vector;
    assert(argv.len >= 1); // The program's own name comes first
    const argument: []const u8 = if (argv.len >= 2) std.mem.sliceTo(argv[1], 0) else "";
    const mode = mode_of(argument);
    const envp: [*:null]const ?[*:0]const u8 = init.environ.block.slice.ptr;
    assert(envp[init.environ.block.slice.len] == null); // As execve wants it
    switch (mode) {
        .export_list => platform.catalog.export_now(),
        .autostart => autostart(envp),
        .e2e => e2e(envp, if (argv.len >= 3) std.mem.sliceTo(argv[2], 0) else ""),
        .launched, .now => {
            // The rights noface needs first, while what the launcher prints still goes
            // where the device's launcher shows it, a reader that may stop reading
            // before it's done: its printing is only to be seen
            linux.ignore_broken_pipe();
            switch (launch.with_rights()) {
                .here => {},
                .handed_over => return, // The copy with them goes on
                .refused => std.process.exit(1),
            }
            // The device's launcher (or the shell) gets its prompt back straight away
            const side = service.detach(launch_log) catch |err| {
                log.info("launch: {s}", .{@errorName(err)});
                std.process.exit(1);
            };
            if (side == .parent) return;
            if (mode == .launched) after_device_launcher(envp);
            start(envp, device_folders);
        },
    }
}

/// From the device's own launcher: waits for it to draw its screen, then checks the
/// device on the first launch of this version, and ends the process if noface can't
/// run on it, saying so on the device's screen, which was never paused.
fn after_device_launcher(envp: [*:null]const ?[*:0]const u8) void {
    assert(!home.paused());
    os.sleep_ms(launch.start_wait_ms);
    const verdict = first_run.verdict(&first_run_places, envp, doctor_us_max);
    switch (verdict) {
        .runs => return,
        .refused => {
            log.info("launch: noface can't run here, see {s}", .{first_run_places.report});
            launch.notice(&cannot_run_notice);
        },
        .refused_unreported => {
            log.info("launch: noface can't run here, its report unwritten", .{});
            launch.notice(&cannot_run_unreported_notice);
        },
    }
    assert(!home.paused()); // Nothing to put back
    std.process.exit(1);
}

/// Runs noface on a test's folder, from SSH: returns at once, as `now` does. Its books are
/// the EPUBs in <dir>/documents (none of the device's: its book list is empty), and all
/// it writes goes in <dir>/data, its log too.
fn e2e(envp: [*:null]const ?[*:0]const u8, dir: []const u8) void {
    if (dir.len == 0 or dir[0] != '/') {
        log.info("e2e: give the test folder by its full path", .{});
        std.process.exit(2);
    }
    var buffers: [3][file.own_path_bytes_max]u8 = undefined;
    const folders: own_paths.Folders = .{
        .data = path_in(&buffers[0], dir, "data") catch std.process.exit(2),
        .library = path_in(&buffers[1], dir, "library.tsv") catch
            std.process.exit(2),
        .documents = path_in(&buffers[2], dir, "documents") catch
            std.process.exit(2),
    };
    assert(std.mem.startsWith(u8, folders.data, dir));
    const side = service.detach(launch_log) catch std.process.exit(1);
    if (side == .parent) return;
    start(envp, folders);
}

/// Which mode an argument asks for; anything not named is the device's launcher's.
pub fn mode_of(argument: []const u8) Mode {
    assert(@typeInfo(Mode).@"enum".field_names.len == 5);
    if (std.mem.eql(u8, argument, "now")) return .now;
    if (std.mem.eql(u8, argument, "e2e")) return .e2e;
    if (std.mem.eql(u8, argument, "export")) return .export_list;
    if (std.mem.eql(u8, argument, "autostart")) return .autostart;
    return .launched;
}

/// At boot: puts back the radio left off by a restart mid-book, and opens noface if the
/// reader asked for that and it hasn't failed to start three boots in a row. Returns
/// at once, so boot carries on.
fn autostart(envp: [*:null]const ?[*:0]const u8) void {
    assert(envp[0] == null or envp[0].?[0] != 0);
    if (!boot_guard.first_this_boot(storage.data_dir)) return;
    // Airplane mode noface turned on for reading, left on by a hard restart mid-book:
    // undo it now, at boot, before the reader can make airplane mode their own choice.
    // In the background, as the radio's manager may not be up yet.
    const wifi_note = NotePath.in(storage.data_dir) catch unreachable; // Ignored: fits, as asserted
    if (wifi_saver.marked(&wifi_note)) {
        const side = service.detach("/dev/null") catch .parent; // Not forked: tried next start
        if (side == .child) {
            os.sleep_ms(platform.radio.ready_ms);
            wifi_saver.restore(&wifi_note);
            std.process.exit(0);
        }
    }
    if (!boot_guard.should_start(storage.data_dir)) return;
    assert(!home.paused());
    // Straight to noface rather than through the device's launcher: its waits are for
    // what it draws, which isn't there at boot
    const side = service.detach(launch_log) catch |err| {
        log.info("autostart: {s}", .{@errorName(err)});
        return;
    };
    if (side == .parent) return;
    os.sleep_ms(platform.start_at_boot.boot_wait_ms);
    start(envp, device_folders);
}

/// Opens noface: stops what the device would have compete for the screen, writes its
/// book list, then runs noface until it ends, and puts back the radio noface left off.
/// Ends the process.
fn start(envp: [*:null]const ?[*:0]const u8, folders: own_paths.Folders) noreturn {
    assert(!home.paused());
    assert(folders.data.len <= file.own_path_bytes_max); // Its note fits
    print_launch_time(os.unix_time());
    // Where noface keeps its Wi-Fi note (src/main.zig): a test's folder too, so a radio
    // a test's noface left off is put back
    run_note = NotePath.in(folders.data) catch unreachable; // Ignored: fits, as asserted
    // A test's books: nothing written into the device's own records, and no sync asked
    // of the device's maker (sys/dry_run.zig); the reader's own: all as ever
    const tests = folders.documents != null;
    if (!dry_run.set(tests)) log.info("launch: the device tests' switch not set", .{});
    launch.before_start();
    platform.catalog.export_now();
    const code = supervisor.run(
        home,
        platform.power,
        storage.reader,
        envp,
        folders,
        platform.Screen.flash_whole,
    );
    put_back();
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
    const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    assert(month_day.month.numeric() >= 1);
    log.info("launch {s} {s} {d:>2} {d:0>2}:{d:0>2}:{d:0>2} UTC {d}", .{
        weekdays[calendar.weekday_of(day.day)],
        calendar.month_names[month_day.month.numeric() - 1],
        month_day.day_index + 1,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
        year_day.year,
    });
}

test "each way in is told apart" {
    try std.testing.expectEqual(Mode.launched, mode_of(""));
    try std.testing.expectEqual(Mode.launched, mode_of("anything else"));
    try std.testing.expectEqual(Mode.now, mode_of("now"));
    try std.testing.expectEqual(Mode.export_list, mode_of("export"));
    try std.testing.expectEqual(Mode.autostart, mode_of("autostart"));
    try std.testing.expectEqual(Mode.e2e, mode_of("e2e"));
}

/// A device's own screens, counting each restore, whose restore crashes into the panic
/// handler partway, as a fault inside the device's own would.
const CrashingHome = struct {
    var paused_now = true;
    var restores: u32 = 0;
    var flashes: u32 = 0;

    pub fn restore(flash: *const fn () void) void {
        restores += 1;
        // The panic handler, reached from inside: it must return at once
        put_back_counted();
        flash();
        paused_now = false;
    }
    pub fn paused() bool {
        return paused_now;
    }
    fn flash_counted() void {
        flashes += 1;
    }
};

/// A radio, counting each restore.
const CountedSaver = struct {
    var restores: u32 = 0;

    pub fn restore(_: *const NotePath) void {
        restores += 1;
    }
};

/// The test's own `begun` and note, as the launcher's are its own.
var counted_begun = false;
var counted_note: ?NotePath = null;

fn put_back_counted() void {
    const note: ?*const NotePath = if (counted_note) |*n| n else null;
    put_back_once(CrashingHome, CountedSaver, &counted_begun, CrashingHome.flash_counted, note);
}

test "a crash while putting back returns at once, and each is put back once" {
    counted_note = try NotePath.in("/data");
    // The device tests' switch, in a folder of the test's own, on as a test's run sets it
    var folder_buffer: [64]u8 = undefined;
    const dir = try test_paths.folder_path(&folder_buffer, "launch-switch");
    defer test_paths.remove_folder(dir);
    var switch_buffer: [96]u8 = undefined;
    dry_run.at = try path_in(&switch_buffer, dir, "noface-dry-run");
    defer dry_run.at = own_paths.dry_run;
    try std.testing.expect(dry_run.set(true));
    put_back_counted();
    try std.testing.expect(!dry_run.on()); // Switched off as the run ended
    try std.testing.expectEqual(@as(u32, 1), CrashingHome.restores);
    try std.testing.expectEqual(@as(u32, 1), CrashingHome.flashes);
    try std.testing.expectEqual(@as(u32, 1), CountedSaver.restores);
    try std.testing.expect(!CrashingHome.paused());
    // Reached again, as a crash after it would be: nothing more
    put_back_counted();
    try std.testing.expectEqual(@as(u32, 1), CrashingHome.restores);
    try std.testing.expectEqual(@as(u32, 1), CountedSaver.restores);
}
