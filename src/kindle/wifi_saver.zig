//! Wi-Fi off while reading. The radio is the biggest drain a Kindle has besides the
//! screen, and an open book needs no network. A couple of minutes into a book the
//! Kindle goes into airplane mode, and comes out of it on leaving the book, so the
//! library can sync and download. Airplane mode is the only switch the connection
//! manager doesn't undo: wifid's own "enable" springs back. It's left alone while
//! Bluetooth is on, which airplane mode could cut off.
//!
//! Only a radio noface turned off is turned back on, which a file on the user drive
//! remembers. That way it's put back even after a crash or a reboot: the launcher does
//! it on the way out (src/kindle/stock_ui.zig) and at boot (src/launch.zig), and noface
//! on its way in.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("../sys/file.zig");
const lipc = @import("lipc.zig");
const linux = @import("../sys/calls.zig");
const paths = @import("paths.zig");
const wifi_pause = @import("../model/wifi_pause.zig");

pub const Pause = wifi_pause.Pause;
pub const Outcome = wifi_pause.Outcome;
pub const after_us = wifi_pause.after_us;
pub const Waits = wifi_pause.Waits;

/// Where the note is kept: in the data folder noface was started with, a test's own, or
/// the reader's own, where the launcher looks. Owned by whoever acts on the radio (the
/// app, the launcher, a test), and handed to each verb here: noface keeps no note of
/// its own in a global.
pub const NotePath = struct {
    buffer: [bytes_max]u8,
    len: u32,

    /// Room for the note in any data folder noface takes, and its closing zero.
    const bytes_max = file.own_path_bytes_max + 1 + paths.data.wifi_paused.len + 1;

    /// The note in folder `dir`. A folder longer than any noface takes is refused, never
    /// quietly left pointing at another folder's note (the reader's, while a test runs).
    pub fn in(dir: []const u8) error{PathTooLong}!NotePath {
        assert(dir.len > 0);
        var note: NotePath = .{ .buffer = undefined, .len = 0 };
        const format = "{s}/" ++ paths.data.wifi_paused;
        const made = std.fmt.bufPrintSentinel(&note.buffer, format, .{dir}, 0) catch
            return error.PathTooLong;
        note.len = @intCast(made.len);
        note.invariants();
        return note;
    }

    /// The note in the reader's own data folder.
    pub fn readers() NotePath {
        const whole = paths.data_dir ++ "/" ++ paths.data.wifi_paused;
        comptime assert(whole.len < bytes_max); // Its closing zero too
        var note: NotePath = .{ .buffer = undefined, .len = whole.len };
        @memcpy(note.buffer[0..whole.len], whole);
        note.buffer[whole.len] = 0;
        note.invariants();
        return note;
    }

    pub fn path(n: *const NotePath) [*:0]const u8 {
        n.invariants();
        return n.buffer[0..n.len :0];
    }

    /// It names the note, after the last slash, with its closing zero.
    pub fn invariants(n: *const NotePath) void {
        assert(n.len > paths.data.wifi_paused.len);
        assert(n.len < n.buffer.len);
        assert(n.buffer[n.len] == 0);
        assert(std.mem.endsWith(u8, n.buffer[0..n.len], "/" ++ paths.data.wifi_paused));
    }
};

comptime {
    // A file's name, not a path: `NotePath` finds it after the last slash
    assert(paths.data.wifi_paused.len > 0);
    assert(std.mem.indexOfScalar(u8, paths.data.wifi_paused, '/') == null);
}

/// Whose airplane mode is on, if it is: noface's own pause (its note is there), which
/// noface undoes, or the reader's, which is theirs. Unknown when the Kindle didn't say.
pub const Airplane = enum { off, noface, reader, unknown };

// Assertions: it reads the Kindle's answer and the drive, outside data; the note is
// checked whole by `NotePath.invariants`.
pub fn airplane(note: *const NotePath) Airplane {
    note.invariants();
    const on = lipc.airplane_on() orelse return .unknown;
    if (!on) return .off;
    // Whose, by the note: one that can't be looked at says neither
    return switch (file.presence(note.path())) {
        .here => .noface,
        .absent => .reader,
        .unknown => .unknown,
    };
}

/// How long after asking for airplane mode it's looked at again: as long as a call to the
/// Kindle is given to answer, so the radio has had that long to go down.
pub const check_us = lipc.answer_us;

/// Turns the radio off, if airplane mode and Bluetooth are both off and nothing is
/// downloading. The note goes down first and must land: without it nothing would
/// ever turn the radio on again. Asked once, it's `.asked`: the next try, moments later,
/// sees airplane mode on with noface's note and settles it, never waiting on the radio.
// Assertions: it reads the Kindle's answers, outside data; the note is checked whole by
// `NotePath.invariants`.
pub fn pause(note: *const NotePath, downloading: bool) Outcome {
    note.invariants();
    if (downloading) return .later;
    // On already: noface's own doing if its note is there (the ask made at the last try),
    // else the reader's
    switch (airplane(note)) {
        // Still off with noface's note: the last ask didn't take. The note goes, as it's
        // no pause of noface's, and the next try asks again
        .off => if (marked(note)) {
            forget(note);
            return .later;
        },
        .noface => {
            std.debug.print("wifi: off while reading\n", .{});
            return .paused;
        },
        .reader => return .never,
        .unknown => return .later,
    }
    if (lipc.bluetooth_on() orelse return .later) return .later;
    // Unwritten, it's never paused: noface couldn't put it back
    if (!file.write_small(note.path(), "1\n")) return .never;
    lipc.set_airplane(true);
    // Not read back now: the radio going down is what's slow to answer. The note stays,
    // as noface may well have turned it off and must be the one to turn it back on
    return .asked;
}

/// Whether noface has the radio off right now, so it may turn it back on: its note is
/// seen there. One that can't be looked at is neither: nothing is turned on for it, as
/// only a radio noface turned off is turned back on, and the note stays for next time.
pub fn marked(note: *const NotePath) bool {
    note.invariants();
    return file.presence(note.path()) == .here;
}

/// Turns the radio back on, if noface is the one that turned it off. The note stays
/// until airplane mode is seen off, so the launcher or the next start can try again.
// Assertions: it reads the Kindle's answer, outside data; the note is checked whole by
// `NotePath.invariants`.
pub fn restore(note: *const NotePath) void {
    note.invariants();
    if (!marked(note)) return;
    lipc.set_airplane(false);
    // Seen off: the note goes. Still on, or no answer: it stays, to try again
    switch (airplane(note)) {
        .off => {
            forget(note);
            std.debug.print("wifi: back on\n", .{});
        },
        .noface, .reader, .unknown => std.debug.print("wifi: couldn't turn it back on yet\n", .{}),
    }
}

/// The reader switched airplane mode themselves: theirs now, not noface's to undo.
pub fn forget(note: *const NotePath) void {
    note.invariants();
    // Ignored: A note already gone is what forgetting wants, so its failing to go is no matter
    _ = linux.unlink(note.path());
}

test "the note goes in any data folder noface takes, and a longer one is refused" {
    const longest: [file.own_path_bytes_max]u8 = @splat('d');
    const note = try NotePath.in(&longest);
    try std.testing.expect(std.mem.startsWith(u8, std.mem.span(note.path()), &longest));
    const longer: [file.own_path_bytes_max + NotePath.bytes_max]u8 = @splat('d');
    try std.testing.expectError(error.PathTooLong, NotePath.in(&longer));
    const readers = NotePath.readers();
    try std.testing.expect(std.mem.startsWith(u8, std.mem.span(readers.path()), paths.data_dir));
}
