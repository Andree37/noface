//! Wi-Fi off while reading, over a family's radio and Bluetooth, given it by platform.zig.
//! Only a radio noface turned off is turned back on, which a note in its data folder
//! remembers (sys/wifi_note.zig), so it's put back even after a crash or a reboot. When it
//! goes off and on again is in docs/ARCHITECTURE.md, "What each family provides".
const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.wifi_saver);
const file = @import("sys/file.zig");
const os = @import("sys/os.zig");
const NotePath = @import("sys/wifi_note.zig").NotePath;
const wifi_pause = @import("model/wifi_pause.zig");
const test_paths = @import("sys/test_paths.zig");

const Airplane = wifi_pause.Airplane;

/// The Wi-Fi saver over `Radio` and `Bluetooth`, which `Radio.cuts_bluetooth` says
/// whether to ask. `answer_us` is as long as the device is given to answer.
pub fn Saver(comptime Radio: type, comptime Bluetooth: type, comptime answer_us: u64) type {
    comptime assert(answer_us > 0);
    comptime assert(@TypeOf(Radio.cuts_bluetooth) == bool);
    return struct {
        /// How long after asking for airplane mode it's looked at again: as long as a call
        /// to the device is given to answer, so the radio has had that long to go down.
        pub const check_us: u64 = answer_us;
        pub const marked = note_marked;
        pub const forget = note_forget;

        pub fn airplane(note: *const NotePath) Airplane {
            return airplane_of(Radio, note);
        }

        pub fn pause(note: *const NotePath, downloading: bool) wifi_pause.Outcome {
            return pause_radio(Radio, Bluetooth, note, downloading);
        }

        pub fn restore(note: *const NotePath) void {
            restore_radio(Radio, note);
        }
    };
}

/// Whose airplane mode is on, if it is, by `Radio`'s answer and the note.
fn airplane_of(comptime Radio: type, note: *const NotePath) Airplane {
    const on = Radio.off() orelse return .unknown;
    if (!on) return .off;
    return switch (file.presence(note.path())) {
        .here => .noface,
        .absent => .reader,
        .unknown => .unknown,
    };
}

/// Asks the radio off, its note down first, or nothing would turn it on again: `.paused`
/// once a later try sees it off, never waited for, as going down is what's slow to answer.
fn pause_radio(
    comptime Radio: type,
    comptime Bluetooth: type,
    note: *const NotePath,
    downloading: bool,
) wifi_pause.Outcome {
    comptime assert(@TypeOf(Radio.off()) == ?bool);
    comptime assert(@TypeOf(Bluetooth.on()) == ?bool);
    assert(note.path()[0] == '/');
    if (downloading) return .later;
    switch (airplane_of(Radio, note)) {
        .off => {},
        .noface => {
            log.info("wifi: off while reading", .{});
            return .paused;
        },
        .reader => return .never,
        .unknown => return .later,
    }
    if (Radio.cuts_bluetooth) {
        if (Bluetooth.on() orelse return .later) return .later;
    }
    const could_be_put_back = file.write_small(note.path(), "1\n");
    if (!could_be_put_back) return .never;
    Radio.set_off(true);
    return .asked;
}

/// Whether noface has the radio off, so may turn it back on: its note is seen there. With
/// one that can't be looked at nothing is turned on, and it stays for next time.
fn note_marked(note: *const NotePath) bool {
    note.invariants();
    return file.presence(note.path()) == .here;
}

/// Turns the radio back on, if noface is the one that turned it off. The note stays
/// until airplane mode is seen off, so the launcher or the next start can try again.
fn restore_radio(comptime Radio: type, note: *const NotePath) void {
    comptime assert(@TypeOf(Radio.off()) == ?bool);
    note.invariants();
    if (!note_marked(note)) return;
    Radio.set_off(false);
    const seen_on_again = airplane_of(Radio, note) == .off;
    if (seen_on_again) note_forget(note);
    const said = if (seen_on_again) "back on" else "couldn't turn it back on yet";
    log.info("wifi: {s}", .{said});
}

/// The reader switched airplane mode themselves: theirs now, not noface's to undo.
fn note_forget(note: *const NotePath) void {
    note.invariants();
    os.remove(note.path());
}

/// A test's radio, whose airplane mode takes `reads_until_shown` reads to show what was last
/// asked, as a connection manager busy with the ask does.
const LaggingRadio = struct {
    pub const cuts_bluetooth = false;
    var shown_off = false;
    var asked_off = false;
    var reads_until_shown: u32 = 0;

    pub fn off() ?bool {
        if (reads_until_shown == 0) shown_off = asked_off;
        reads_until_shown -|= 1;
        return shown_off;
    }
    pub fn set_off(radio_off: bool) void {
        asked_off = radio_off;
    }
};

const NoBluetooth = struct {
    pub fn on() ?bool {
        return false;
    }
};

test "an ask for airplane mode slower than the check is still noface's to undo" {
    var folder_buffer: [64]u8 = undefined;
    const dir = try test_paths.folder_path(&folder_buffer, "wifi-saver-lag");
    defer test_paths.remove_folder(dir);
    const note = try NotePath.in(dir);
    const saver = Saver(LaggingRadio, NoBluetooth, 1);
    LaggingRadio.shown_off = false;
    LaggingRadio.asked_off = false;
    LaggingRadio.reads_until_shown = 0;
    try std.testing.expectEqual(wifi_pause.Outcome.asked, saver.pause(&note, false));
    LaggingRadio.reads_until_shown = 1;
    const at_the_check = saver.pause(&note, false);
    try std.testing.expectEqual(wifi_pause.Outcome.asked, at_the_check);
    try std.testing.expect(note_marked(&note));
    const once_landed = saver.pause(&note, false);
    try std.testing.expectEqual(wifi_pause.Outcome.paused, once_landed);
    saver.restore(&note);
    try std.testing.expect(!LaggingRadio.off().?);
    try std.testing.expect(!note_marked(&note));
}

test "a radio that couldn't be put back, its note not written, is never turned off" {
    var folder_buffer: [64]u8 = undefined;
    const dir = try test_paths.folder_path(&folder_buffer, "wifi-saver-no-note");
    const note = try NotePath.in(dir);
    test_paths.remove_folder(dir);
    const saver = Saver(LaggingRadio, NoBluetooth, 1);
    LaggingRadio.shown_off = false;
    LaggingRadio.asked_off = false;
    LaggingRadio.reads_until_shown = 0;
    try std.testing.expectEqual(wifi_pause.Outcome.never, saver.pause(&note, false));
    try std.testing.expect(!LaggingRadio.asked_off);
}
