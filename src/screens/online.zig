//! Going online for a fetch a card waits on (screens/article_save.zig, list_follow.zig):
//! the reader's own airplane mode left to them; noface's own Wi-Fi pause lifted, to be
//! paused again after; and the device held awake, as a fetch can outlast the wait
//! before it locks, and a lock would end it. Each `take` is given back once (`give`).
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../app.zig");
const platform = @import("../platform.zig");
const os = @import("../sys/os.zig");

const wifi_saver = platform.wifi_saver;

/// How long a card waits for Wi-Fi to connect before giving up.
pub const connect_us_max = 30 * std.time.us_per_s;

/// What going online took, to give back.
pub const Held = struct {
    /// Noface's own pause lifted for it.
    wifi_lifted: bool,
};

/// Online asked for: null when the reader's airplane mode is on, theirs to turn off.
pub fn take(a: *app.App) ?Held {
    switch (wifi_saver.airplane(&a.wifi_note)) {
        .reader => return null,
        .noface, .off, .unknown => {},
    }
    const lifted = wifi_saver.marked(&a.wifi_note);
    if (lifted) wifi_saver.restore(&a.wifi_note);
    assert(!lifted or !wifi_saver.marked(&a.wifi_note)); // Lifted: its mark gone
    platform.power.hold_awake(true);
    const held: Held = .{ .wifi_lifted = lifted };
    assert(held.wifi_lifted == lifted);
    return held;
}

/// What `take` took given back: the device free to sleep, noface's pause made again.
pub fn give(a: *app.App, held: Held) void {
    platform.power.hold_awake(false);
    if (held.wifi_lifted) a.wifi_pause.resume_soon(os.now_us());
}

/// Whether Wi-Fi is connected now: no answer taken as not yet.
pub fn connected() bool {
    const answer = platform.status.wifi_connected() orelse false;
    return answer;
}
