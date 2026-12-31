//! The first launch of each version checks the device: the launcher (src/launch.zig) runs
//! `noface doctor` (src/doctor.zig), its report kept in the data folder for a device
//! report to attach. noface starts only once the doctor has passed the version, noted by
//! the package's version line, which names the model too, so another's is checked afresh.
const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.first_run);
const service = @import("../sys/service.zig");
const process = @import("../sys/process.zig");
const report = @import("../sys/report.zig");
const file = @import("../sys/file.zig");
const calls = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const test_paths = @import("../sys/test_paths.zig");
const models = @import("../model/models.zig");

/// Where the check reads and writes: the device's own places, or a test's.
pub const Places = struct {
    /// The program noface: the doctor is `<reader> doctor`.
    reader: [:0]const u8,
    /// The package's version file (`own_paths.app.version`).
    version: [:0]const u8,
    /// The data folder, made if this is the first launch ever.
    data: [:0]const u8,
    /// The doctor's report (`own_paths.data.doctor_report`).
    report: [:0]const u8,
    /// The note of the version that passed (`own_paths.data.doctor_passed`).
    passed: [:0]const u8,
};

/// The longest line the version file and the note hold: "noface 1.2.3 for <model>".
const version_bytes_max = 128;

/// Where the doctor writes when its report can't be written (the data folder on a drive
/// gone read-only, or full): its exit code alone still decides.
const discarded: [:0]const u8 = "/dev/null";

/// What the check found: noface may start; or not, the doctor's report written or not.
pub const Verdict = enum {
    /// The doctor passed this version, now or before.
    runs,
    /// The doctor refused, or couldn't run to its end, its report written.
    refused,
    /// The same, its report not written: the data folder couldn't take it.
    refused_unreported,
};

/// Whether noface may start: the doctor passed this version before, or passes it now, in
/// `time_max_us` at most.
pub fn verdict(
    places: *const Places,
    envp: [*:null]const ?[*:0]const u8,
    time_max_us: u64,
) Verdict {
    assert(places.data.len > 0);
    assert(time_max_us > 0);
    var version_buffer: [version_bytes_max]u8 = undefined;
    const version = report.read_trim(places.version, &version_buffer);
    var passed_buffer: [version_bytes_max]u8 = undefined;
    const passed = file.read_small(places.passed, &passed_buffer) catch null;
    if (passed_before(version, passed)) return .runs;
    log.info("first launch of {s}: running the doctor", .{version});
    os.make_folder(places.data);
    const doctor = [_:null]?[*:0]const u8{ places.reader, "doctor" };
    const reported = service.spawn_to_file(&doctor, envp, places.report, .replace, true);
    if (reported == null) log.info("first launch: the report can't be written", .{});
    const refused: Verdict = if (reported == null) .refused_unreported else .refused;
    const pid = reported orelse
        service.spawn_to_file(&doctor, envp, discarded, .replace, true) orelse
        {
            log.info("first launch: the doctor couldn't be started", .{});
            return refused;
        };
    const code = process.wait_until(pid, os.now_us() + time_max_us) orelse {
        log.info("first launch: the doctor ran too long and was stopped", .{});
        return refused;
    };
    if (code != 0) {
        log.info("first launch: the doctor says noface can't run here ({d})", .{code});
        return refused;
    }
    const noted = file.write_small(places.passed, version);
    if (!noted) log.info("first launch: passed, but not noted, so checked again next time", .{});
    return .runs;
}

/// Whether the note says the doctor passed `version`: the note is there and names it.
pub fn passed_before(version: []const u8, passed: ?[]const u8) bool {
    const noted = passed orelse return false;
    assert(noted.len <= version_bytes_max);
    return std.mem.eql(u8, noted, version);
}

test "only a note of this very version, for this model, lets the check be skipped" {
    const all = comptime std.enums.values(models.Model);
    comptime assert(all.len > 1);
    const ours = comptime @tagName(all[0]);
    const other = comptime @tagName(all[1]);
    const version = "noface 1.2.3 for " ++ ours;
    try std.testing.expect(passed_before(version, version));
    const first_launch_ever = null;
    try std.testing.expect(!passed_before(version, first_launch_ever));
    try std.testing.expect(!passed_before(version, "noface 1.2.2 for " ++ ours));
    try std.testing.expect(!passed_before(version, "noface 1.2.3 for " ++ other));
}

/// A doctor for the tests that can't run: the shell, finding no script named "doctor".
const doctor_refusing = "/bin/sh";
/// A doctor for the tests that passes.
const doctor_passing = "/usr/bin/true";
/// The doctor is started with Linux's own calls (sys/service.zig).
const doctor_can_start = calls.is_linux;

/// A test's places in `folder`, its doctor the program `reader`.
fn test_places(
    buffers: *[3][96]u8,
    folder: [:0]const u8,
    reader: [:0]const u8,
) !Places {
    assert(std.fs.path.isAbsolutePosix(folder));
    assert(std.fs.path.isAbsolutePosix(reader));
    return .{
        .reader = reader,
        .version = try std.fmt.bufPrintSentinel(&buffers[0], "{s}/VERSION", .{folder}, 0),
        .data = folder,
        .report = try std.fmt.bufPrintSentinel(&buffers[1], "{s}/doctor.txt", .{folder}, 0),
        .passed = try std.fmt.bufPrintSentinel(&buffers[2], "{s}/passed", .{folder}, 0),
    };
}

test "a doctor that passes is noted, and asked again only for another version" {
    if (!doctor_can_start) return error.SkipZigTest;
    var folder_buffer: [64]u8 = undefined;
    const folder = try test_paths.folder_path(&folder_buffer, "first-run");
    defer test_paths.remove_folder(folder);
    const envp = [_:null]?[*:0]const u8{};
    const time_max_us = 10 * std.time.us_per_s;
    var buffers: [3][96]u8 = undefined;
    const failing = try test_places(&buffers, folder, doctor_refusing);
    try std.testing.expect(file.write_small(failing.version, "noface 1.2.3 for test\n"));
    try std.testing.expectEqual(Verdict.refused, verdict(&failing, &envp, time_max_us));
    try std.testing.expect(!file.exists(failing.passed));
    try std.testing.expect(file.exists(failing.report));
    const passing = try test_places(&buffers, folder, doctor_passing);
    try std.testing.expectEqual(Verdict.runs, verdict(&passing, &envp, time_max_us));
    var noted: [version_bytes_max]u8 = undefined;
    const note = try file.read_small(passing.passed, &noted);
    try std.testing.expectEqualStrings("noface 1.2.3 for test", note);
    try std.testing.expectEqual(Verdict.runs, verdict(&failing, &envp, time_max_us));
    try std.testing.expect(file.write_small(failing.version, "noface 1.2.4 for test\n"));
    try std.testing.expectEqual(Verdict.refused, verdict(&failing, &envp, time_max_us));
}

test "a report that can't be written leaves the doctor to decide, unreported" {
    if (!doctor_can_start) return error.SkipZigTest;
    var folder_buffer: [64]u8 = undefined;
    const folder = try test_paths.folder_path(&folder_buffer, "first-run-unreported");
    defer test_paths.remove_folder(folder);
    const envp = [_:null]?[*:0]const u8{};
    const time_max_us = 10 * std.time.us_per_s;
    var buffers: [3][96]u8 = undefined;
    var failing = try test_places(&buffers, folder, doctor_refusing);
    var report_buffer: [96]u8 = undefined;
    const in_no_folder = "{s}/gone/doctor.txt";
    failing.report = try std.fmt.bufPrintSentinel(&report_buffer, in_no_folder, .{folder}, 0);
    try std.testing.expect(file.write_small(failing.version, "noface 1.2.3 for test\n"));
    const refused = verdict(&failing, &envp, time_max_us);
    try std.testing.expectEqual(Verdict.refused_unreported, refused);
    try std.testing.expect(!file.exists(failing.report));
    var passing = failing;
    passing.reader = doctor_passing;
    try std.testing.expectEqual(Verdict.runs, verdict(&passing, &envp, time_max_us));
    try std.testing.expect(!file.exists(passing.report));
}
