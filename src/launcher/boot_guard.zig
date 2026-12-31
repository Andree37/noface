//! Opening noface when the device starts, by `noface-launch autostart` in the device's own
//! startup file (platform/contracts.zig `StartAtBoot`), when the reader's settings say so.
//! `attempts_max` boots in a row where noface didn't run well (supervisor.zig, which
//! clears the count when it does) turn it off.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("../sys/file.zig");
const own_paths = @import("../sys/paths.zig");
const os = @import("../sys/os.zig");
const calls = @import("../sys/calls.zig");
const settings_model = @import("../model/settings.zig");

const failed = os.failed;

/// The files noface keeps in data folder `data_dir` that the guard reads and writes.
fn Files(comptime data_dir: [:0]const u8) type {
    comptime assert(std.fs.path.isAbsolutePosix(data_dir));
    return struct {
        const settings: [:0]const u8 = data_dir ++ "/" ++ own_paths.data.settings;
        const attempts: [:0]const u8 = data_dir ++ "/" ++ own_paths.data.boot_attempts;
        const log: [:0]const u8 = data_dir ++ "/" ++ own_paths.data.log;
    };
}
const turned_off = std.fmt.comptimePrint(
    "autostart: noface failed to start {d} boots in a row, autostart turned off\n",
    .{attempts_max},
);
/// The count stays too then, so the next boot gives up again, never starting noface.
const off_not_saved = "autostart: couldn't save it turned off, tried again next boot\n";
const uncounted = "autostart: this boot couldn't be counted, so noface wasn't started\n";
/// Boots in a row without noface running a minute before autostart turns itself off.
pub const attempts_max = 3;
/// The settings file at its largest: its longest line is the typeface's name.
const settings_bytes_max = settings_model.file_bytes_max;

comptime {
    const turned_off_by_one_bad_boot = attempts_max < 2;
    assert(!turned_off_by_one_bad_boot);
}

pub const Decision = union(enum) {
    /// The setting is off: nothing to do.
    off,
    /// Too many failed starts: turn the setting off, and don't start.
    give_up,
    /// On, but the count of failed boots can't be read or written: not started, as one
    /// failing to start would then be started at every boot.
    uncounted,
    /// Start noface, noting this as attempt number `attempt`.
    start: u32,
};

/// What to do at boot, from the settings and the count of failed boots: its file's
/// text, or null when it's there but unreadable.
pub fn decide(settings: *const settings_model.Settings, attempts_text: ?[]const u8) Decision {
    if (!settings.autostart) return .off;
    const attempts = parse_attempts(attempts_text orelse return .uncounted);
    if (attempts >= attempts_max) return .give_up;
    return .{ .start = attempts + 1 };
}

/// The count of failed boots, from its file: anything but a number is none.
pub fn parse_attempts(text: []const u8) u32 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    assert(trimmed.len <= text.len);
    const attempts = std.fmt.parseInt(u32, trimmed, 10) catch 0;
    return attempts;
}

/// Whether this is the first run since the device started, as the user drive comes back
/// after every USB unplug: the one that makes the mark, in RAM, so gone at the next boot.
pub fn first_this_boot(comptime data_dir: [:0]const u8) bool {
    const log_path = Files(data_dir).log;
    const mark = own_paths.boot_mark;
    comptime assert(std.mem.startsWith(u8, mark, "/tmp/"));
    const flags: calls.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true };
    const rc = calls.open(mark, flags, 0o644);
    if (!failed(rc)) {
        os.close(@intCast(rc));
        return true;
    }
    const marked_before = file.exists(mark);
    if (!marked_before) {
        file.append_file(log_path, "autostart: couldn't mark this boot as started\n");
    }
    return !marked_before;
}

/// Reads the setting and the count in data folder `data_dir`, and acts on them. True
/// when noface should be started; the count already says this boot tried.
pub fn should_start(comptime data_dir: [:0]const u8) bool {
    const files = Files(data_dir);
    const settings_path = files.settings;
    const attempts_path = files.attempts;
    const log_path = files.log;
    var settings_buffer: [settings_bytes_max]u8 = undefined;
    var attempts_buffer: [32]u8 = undefined;
    var settings_file = file.Kept.at(settings_path);
    var settings = settings_model.parse(settings_file.read(&settings_buffer));
    const attempts: ?[]const u8 = file.read_small(attempts_path, &attempts_buffer) catch |err|
        switch (err) {
            error.NotFound => "",
            error.CantRead => null,
        };
    switch (decide(&settings, attempts)) {
        .off => return false,
        .uncounted => {
            file.append_file(log_path, uncounted);
            return false;
        },
        .give_up => {
            settings.autostart = false;
            const off = settings_model.format(&settings_buffer, &settings);
            const saved = settings_file.write(&.{off});
            if (saved) os.remove(attempts_path);
            file.append_file(log_path, if (saved) turned_off else off_not_saved);
            return false;
        },
        .start => |attempt| {
            assert(attempt >= 1);
            assert(attempt <= attempts_max);
            var text: [std.fmt.count("{d}\n", .{attempts_max})]u8 = undefined;
            const digits = std.fmt.printInt(&text, attempt, 10, .lower, .{});
            text[digits] = '\n';
            const counted = file.write_small(attempts_path, text[0 .. digits + 1]);
            if (!counted) file.append_file(log_path, uncounted);
            return counted;
        },
    }
}

test "autostart starts only when on, and gives up after three failed boots, never uncounted" {
    const off = settings_model.parse("size 3\n");
    const on = settings_model.parse("size 3\nautostart on\n");
    try std.testing.expectEqual(Decision.off, decide(&off, ""));
    try std.testing.expectEqual(Decision{ .start = 1 }, decide(&on, ""));
    try std.testing.expectEqual(Decision{ .start = 3 }, decide(&on, "2\n"));
    try std.testing.expectEqual(Decision.give_up, decide(&on, "3\n"));
    try std.testing.expectEqual(Decision{ .start = 1 }, decide(&on, "junk"));
    const unreadable = null;
    try std.testing.expectEqual(Decision.off, decide(&off, unreadable));
    try std.testing.expectEqual(Decision.uncounted, decide(&on, unreadable));
}

test "giving up turns the setting off and keeps the rest, the reader's own typeface too" {
    var buffer: [settings_bytes_max]u8 = undefined;
    var s = settings_model.parse("size 4\nfont Open Sans\nautostart on\n");
    s.autostart = false;
    const again = settings_model.parse(settings_model.format(&buffer, &s));
    try std.testing.expect(!again.autostart);
    try std.testing.expectEqual(@as(u32, 4), again.size);
    try std.testing.expectEqualStrings("Open Sans", again.font.name());
}
