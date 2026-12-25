//! Wi-Fi off while reading. The radio is the biggest drain a reader has besides the
//! screen, and an open book needs no network. A couple of minutes into a book the
//! device goes into airplane mode, and comes out of it on leaving the book, so the
//! library can sync and download, and on every wake, so the device's sync brings down
//! what was sent to it (screens/online.zig `look_to_sync`). Where airplane mode cuts
//! Bluetooth too (`cuts_bluetooth`), it's left alone while Bluetooth is on.
//!
//! Only a radio noface turned off is turned back on, which a note in its data folder
//! remembers (sys/wifi_note.zig). That way it's put back even after a crash or a
//! reboot: the launcher does it on the way out and at boot (src/launch.zig), and noface
//! on its way in.
//!
//! Made for a family's radio and Bluetooth (platform/contracts.zig `Radio` and
//! `Bluetooth`) by src/platform.zig, as `platform.wifi_saver`; a family without a radio
//! has the stand-in, platform/absent/wifi_saver.zig. Never imports platform.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.wifi_saver);
const file = @import("sys/file.zig");
const linux = @import("sys/calls.zig");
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
// Assertions: it reads the device's answer and the drive, outside data; the note is
// checked whole by `NotePath.invariants`.
fn airplane_of(comptime Radio: type, note: *const NotePath) Airplane {
    note.invariants();
    const on = Radio.off() orelse return .unknown;
    if (!on) return .off;
    // Whose, by the note: one that can't be looked at says neither
    return switch (file.presence(note.path())) {
        .here => .noface,
        .absent => .reader,
        .unknown => .unknown,
    };
}

/// Turns the radio off, if airplane mode is off, Bluetooth (where airplane mode cuts
/// it) too, and nothing is downloading. The note goes down first and must land: without
/// it nothing would ever turn the radio on again. Asked once, it's `.asked`: the next
/// try, moments later, sees airplane mode on with noface's note and settles it, never
/// waiting on the radio.
// Assertions: it reads the device's answers, outside data; the note is checked whole by
// `NotePath.invariants`.
fn pause_radio(
    comptime Radio: type,
    comptime Bluetooth: type,
    note: *const NotePath,
    downloading: bool,
) wifi_pause.Outcome {
    note.invariants();
    if (downloading) return .later;
    // On already: noface's own doing if its note is there (the ask made at the last
    // try), else the reader's
    switch (airplane_of(Radio, note)) {
        // Still off, with or without noface's note: asked below. A note there is from an
        // ask that hasn't shown yet (a connection manager busy with it) and stays, so the
        // ask landing late is still noface's to undo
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
    // Unwritten, it's never paused: noface couldn't put it back
    if (!file.write_small(note.path(), "1\n")) return .never;
    Radio.set_off(true);
    // Not read back now: the radio going down is what's slow to answer. The note stays,
    // as noface may well have turned it off and must be the one to turn it back on
    return .asked;
}

/// Whether noface has the radio off right now, so it may turn it back on: its note is
/// seen there. One that can't be looked at is neither: nothing is turned on for it, as
/// only a radio noface turned off is turned back on, and the note stays for next time.
fn note_marked(note: *const NotePath) bool {
    note.invariants();
    return file.presence(note.path()) == .here;
}

/// Turns the radio back on, if noface is the one that turned it off. The note stays
/// until airplane mode is seen off, so the launcher or the next start can try again.
// Assertions: it reads the device's answer, outside data; the note is checked whole by
// `NotePath.invariants`.
fn restore_radio(comptime Radio: type, note: *const NotePath) void {
    note.invariants();
    if (!note_marked(note)) return;
    Radio.set_off(false);
    // Seen off: the note goes. Still on, or no answer: it stays, to try again
    switch (airplane_of(Radio, note)) {
        .off => {
            note_forget(note);
            log.info("wifi: back on", .{});
        },
        .noface, .reader, .unknown => log.info("wifi: couldn't turn it back on yet", .{}),
    }
}

/// The reader switched airplane mode themselves: theirs now, not noface's to undo.
fn note_forget(note: *const NotePath) void {
    note.invariants();
    // Ignored: A note already gone is what forgetting wants, so its failing to go is no matter
    _ = linux.unlink(note.path());
}

/// A radio whose airplane mode takes `reads_left` reads to show an ask that has landed,
/// as a connection manager busy with the ask does. For the test below.
const LaggingRadio = struct {
    pub const cuts_bluetooth = false;
    var shown_off = false; // What a read says
    var asked_off = false; // What was last asked
    var reads_left: u32 = 0; // Reads before an ask shows

    // Assertions: a stand-in for the device, its answers whatever the test set
    pub fn off() ?bool {
        if (reads_left > 0) {
            reads_left -= 1;
        } else {
            shown_off = asked_off;
        }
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
    LaggingRadio.reads_left = 0;
    // Asked off; the connection manager answers the next read before it has acted
    try std.testing.expectEqual(wifi_pause.Outcome.asked, saver.pause(&note, false));
    LaggingRadio.reads_left = 1;
    // Looked at again `check_us` later: still on, so it's asked again, its note kept
    try std.testing.expectEqual(wifi_pause.Outcome.asked, saver.pause(&note, false));
    try std.testing.expect(note_marked(&note));
    // The ask lands: airplane mode on, by noface's doing, so the retry settles it
    try std.testing.expectEqual(wifi_pause.Outcome.paused, saver.pause(&note, false));
    // The book closes: noface turns back on what it turned off
    saver.restore(&note);
    try std.testing.expect(!LaggingRadio.off().?);
    try std.testing.expect(!note_marked(&note));
}
