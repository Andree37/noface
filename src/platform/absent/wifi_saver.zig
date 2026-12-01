//! The Wi-Fi saver of a device family with no radio switch: conforms to
//! platform/contracts.zig `WifiSaver`, as src/wifi_saver.zig `Saver` does for a family
//! with one. Every verb is reached from a generic flow (a book read a while, left, a
//! dictionary fetched, noface starting), so each is neutral: airplane mode is never on,
//! the radio is never paused, and nothing is put back or forgotten.
const std = @import("std");
const assert = std.debug.assert;
const NotePath = @import("../../sys/wifi_note.zig").NotePath;
const wifi_pause = @import("../../model/wifi_pause.zig");

/// The stand-in, with the device's answer time as a family with a radio has it.
// Assertions: each verb checks the note whole by `NotePath.invariants`, and answers the
// same whatever it's given.
pub fn Saver(comptime answer_us: u64) type {
    comptime assert(answer_us > 0);
    return struct {
        pub const check_us: u64 = answer_us;

        /// No switch: never on.
        pub fn airplane(note: *const NotePath) wifi_pause.Airplane {
            note.invariants();
            return .off;
        }

        /// Nothing to turn off: never paused, and never asked again in the book.
        pub fn pause(note: *const NotePath, downloading: bool) wifi_pause.Outcome {
            note.invariants();
            _ = downloading;
            return .never;
        }

        /// Never paused, so never noface's.
        pub fn marked(note: *const NotePath) bool {
            note.invariants();
            return false;
        }

        /// Nothing was turned off.
        pub fn restore(note: *const NotePath) void {
            note.invariants();
        }

        /// No note was written.
        pub fn forget(note: *const NotePath) void {
            note.invariants();
        }
    };
}

test "with no radio, Wi-Fi is never paused, so nothing is put back" {
    const saver = Saver(std.time.us_per_s);
    const note = try NotePath.in("/data");
    try std.testing.expectEqual(wifi_pause.Outcome.never, saver.pause(&note, false));
    try std.testing.expectEqual(wifi_pause.Airplane.off, saver.airplane(&note));
    try std.testing.expect(!saver.marked(&note));
}
