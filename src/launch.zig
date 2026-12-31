//! The noface launcher (noface-launch): starts noface on the device, and puts the
//! device's own screens back however noface ends. A program of its own, so noface
//! crashing, hanging, being killed or missing never takes it down with it. What it may be
//! asked is in docs/DEVELOPING.md; what runs and watches noface is src/launcher/.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("base/path.zig").path_in;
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
/// More questions than the doctor asks the device's services, a few.
const doctor_questions_max = 10;
/// The longest the doctor may take, each question answered or given up on in `answer_us`.
const doctor_us_max = doctor_questions_max * platform.status.answer_us;
/// What the device shows when the doctor finds noface can't run on it: that, and where its
/// report is, as the drive shows over USB, when it could be written.
const cannot_run_line = "noface can't run on this " ++ platform.device_word ++ ".";
const cannot_run_notice = [_][:0]const u8{
    cannot_run_line,
    "The report is in " ++ std.fs.path.basename(storage.data_dir) ++ "/" ++
        own_paths.data.doctor_report,
};
const cannot_run_unreported_notice = [_][:0]const u8{cannot_run_line};

const Mode = enum { launched, now, autostart, export_list, e2e };

/// The radio's note in the device's own data folder.
const device_note: NotePath = NotePath.in(storage.data_dir) catch
    @compileError("the device's data folder is longer than any noface takes");

comptime {
    assert(std.mem.endsWith(u8, storage.launcher, "/noface-launch"));
}

/// A code address, as the panic handler is given one: the size of a pointer.
const Address = @Int(.unsigned, @bitSizeOf(*const anyopaque));

/// Where the running noface notes the radio it turned off: the launcher's own, set as
/// noface starts, so its panic handler puts the radio back too.
var run_note: ?NotePath = null;
/// Whether `put_back` has begun: a crash inside it reaches it again from the panic
/// handler, which must then go straight on to report the crash.
var putting_back = false;

/// What the launcher and the app's code it runs log, plain, into launch.log.
pub const std_options: std.Options = .{ .logFn = logging.plain, .log_level = logging.level };

/// A crash in the launcher must still put the device's own screens back, and the radio.
pub const panic = std.debug.FullPanic(struct {
    fn crash(message: []const u8, first: ?Address) noreturn {
        put_back();
        std.debug.defaultPanic(message, first);
    }
}.crash);

/// The device's own screens back, if they're paused, then the radio noface turned off, if it
/// did, and the device tests' switch off: however noface ended, the launcher's crash too.
fn put_back() void {
    const note: ?*const NotePath = if (run_note) |*n| n else null;
    put_back_once(home, wifi_saver, &putting_back, platform.Screen.flash_whole, note);
}

/// Once, `begun` remembering: `Home`'s screens back, which make the device usable whatever
/// fails after them, then `Saver`'s radio, then the device tests' switch off.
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
    assert(!Home.paused());
    if (note) |n| Saver.restore(n);
    if (!dry_run.set(false)) log.info("launch: the device tests' switch left on", .{});
    assert(begun.*);
}

pub fn main(init: std.process.Init.Minimal) void {
    const argv = init.args.vector;
    assert(argv.len >= 1);
    const argument: []const u8 = if (argv.len >= 2) std.mem.sliceTo(argv[1], 0) else "";
    const mode = mode_of(argument);
    const envp: [*:null]const ?[*:0]const u8 = init.environ.block.slice.ptr;
    assert(envp[init.environ.block.slice.len] == null);
    switch (mode) {
        .export_list => platform.catalog.export_now(),
        .autostart => autostart(envp),
        .e2e => e2e(envp, if (argv.len >= 3) std.mem.sliceTo(argv[2], 0) else ""),
        .launched, .now => {
            if (!has_rights()) return;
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

/// Whether this copy of the launcher has the rights noface needs, and not one it handed over
/// to. Asked in front, where what's said is shown by a reader that may stop reading early.
fn has_rights() bool {
    assert(!home.paused());
    assert(run_note == null);
    linux.ignore_broken_pipe();
    return switch (launch.with_rights()) {
        .here => true,
        .handed_over => false,
        .refused => std.process.exit(1),
    };
}

/// Waits for the device's own launcher to draw its screen, then checks the device on the
/// first launch of this version: the process ends, saying so there, if noface can't run.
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
    assert(!home.paused());
    std.process.exit(1);
}

/// The folders of a test run in `dir`, their paths in `buffers`.
fn test_folders(
    buffers: *[3][file.own_path_bytes_max]u8,
    dir: []const u8,
) error{NoSpaceLeft}!own_paths.Folders {
    assert(dir.len > 0);
    assert(dir[0] == '/');
    return .{
        .data = try path_in(&buffers[0], dir, "data"),
        .library = try path_in(&buffers[1], dir, "library.tsv"),
        .documents = try path_in(&buffers[2], dir, "documents"),
    };
}

/// Runs noface on a test's folder, from SSH: its books the EPUBs in <dir>/documents, none of
/// the device's, and all it writes, its log too, in <dir>/data. Returns at once.
fn e2e(envp: [*:null]const ?[*:0]const u8, dir: []const u8) void {
    if (dir.len == 0 or dir[0] != '/') {
        log.info("e2e: give the test folder by its full path", .{});
        std.process.exit(2);
    }
    var buffers: [3][file.own_path_bytes_max]u8 = undefined;
    const folders = test_folders(&buffers, dir) catch |err| {
        log.info("e2e: the test folder can't be used: {t}", .{err});
        std.process.exit(2);
    };
    assert(std.mem.startsWith(u8, folders.data, dir));
    assert(std.mem.startsWith(u8, folders.documents.?, dir));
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

/// Puts back, as noface's own doing, the radio a hard restart mid-book left off, before the
/// reader can make airplane mode theirs: beside the boot, once the radio's manager is up.
fn restore_radio_at_boot() void {
    assert(!home.paused());
    if (!wifi_saver.marked(&device_note)) return;
    const side = service.detach("/dev/null") catch |err| {
        log.info("autostart: radio left off till the next start: {s}", .{@errorName(err)});
        return;
    };
    if (side == .parent) return;
    os.sleep_ms(platform.radio.ready_ms);
    wifi_saver.restore(&device_note);
    std.process.exit(0);
}

/// At boot, which goes on beside it: puts back the radio a restart left off, and opens noface
/// if the reader asked for that and it hasn't failed to start three boots in a row.
fn autostart(envp: [*:null]const ?[*:0]const u8) void {
    assert(envp[0] == null or envp[0].?[0] != 0);
    if (!boot_guard.first_this_boot(storage.data_dir)) return;
    restore_radio_at_boot();
    if (!boot_guard.should_start(storage.data_dir)) return;
    assert(!home.paused());
    const side = service.detach(launch_log) catch |err| {
        log.info("autostart: {s}", .{@errorName(err)});
        return;
    };
    if (side == .parent) return;
    os.sleep_ms(platform.start_at_boot.boot_wait_ms);
    start(envp, device_folders);
}

/// Opens noface: stops what the device would have compete for the screen, writes its book
/// list, runs noface until it ends, and puts back what it left. Ends the process.
fn start(envp: [*:null]const ?[*:0]const u8, folders: own_paths.Folders) noreturn {
    assert(!home.paused());
    assert(run_note == null);
    print_launch_time(os.unix_time());
    run_note = NotePath.in(folders.data) catch |err| {
        log.info("launch: {s}", .{@errorName(err)});
        std.process.exit(1);
    };
    const on_a_tests_books = folders.documents != null;
    if (!dry_run.set(on_a_tests_books)) {
        log.info("launch: the device tests' switch not set", .{});
    }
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
        put_back_as_the_panic_handler_does();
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

/// A radio, counting each restore, and noting what was put back by the first.
const CountedSaver = struct {
    var restores: u32 = 0;
    var after_the_screens = false;
    var before_the_switch = false;

    pub fn restore(_: *const NotePath) void {
        restores += 1;
        after_the_screens = !CrashingHome.paused();
        before_the_switch = dry_run.on();
    }
};

/// The test's own `begun` and note, as the launcher's are its own.
var counted_begun = false;
var counted_note: ?NotePath = null;

fn put_back_as_the_panic_handler_does() void {
    const note: ?*const NotePath = if (counted_note) |*n| n else null;
    put_back_once(CrashingHome, CountedSaver, &counted_begun, CrashingHome.flash_counted, note);
}

test "a crash while putting back returns at once; each is put back once, the screens first" {
    counted_note = try NotePath.in("/data");
    var folder_buffer: [64]u8 = undefined;
    const dir = try test_paths.folder_path(&folder_buffer, "launch-switch");
    defer test_paths.remove_folder(dir);
    var switch_buffer: [96]u8 = undefined;
    dry_run.at = try path_in(&switch_buffer, dir, "noface-dry-run");
    defer dry_run.at = own_paths.dry_run;
    try std.testing.expect(dry_run.set(true));
    put_back_as_the_panic_handler_does();
    try std.testing.expect(!dry_run.on());
    try std.testing.expect(CountedSaver.after_the_screens);
    try std.testing.expect(CountedSaver.before_the_switch);
    try std.testing.expectEqual(@as(u32, 1), CrashingHome.restores);
    try std.testing.expectEqual(@as(u32, 1), CrashingHome.flashes);
    try std.testing.expectEqual(@as(u32, 1), CountedSaver.restores);
    try std.testing.expect(!CrashingHome.paused());
    const a_crash_after_it = put_back_as_the_panic_handler_does;
    a_crash_after_it();
    try std.testing.expectEqual(@as(u32, 1), CrashingHome.restores);
    try std.testing.expectEqual(@as(u32, 1), CountedSaver.restores);
}
