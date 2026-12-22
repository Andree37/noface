//! The PIN the hidden books are kept behind (model/hidden_pin.zig), typed on a pad of
//! its own screen (ui/pin_pad.zig): chosen on the first visit, typed twice to be sure
//! of it, and asked for on every visit after. Shown as dots; a wrong one is said, to
//! try again, a while apart after several in a row. Done once the PIN is right, or
//! chosen and saved; closed by Cancel. One line says how to reset it: the file's name,
//! deleted over USB.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.pin);
const path_in = @import("../base/path.zig").path_in;
const line_of = @import("../text/line.zig").of;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const hidden_pin = @import("../model/hidden_pin.zig");
const file = @import("../sys/file.zig");
const os = @import("../sys/os.zig");
const paths = @import("../sys/paths.zig");
const style = @import("../ui/style.zig");
const pin_pad = @import("../ui/pin_pad.zig");
const input_modes = @import("../input/modes.zig");
const platform = @import("../platform.zig");
const app = @import("../app.zig");
const screen = @import("screen.zig");

/// The data folder as the reader sees it over USB: the last part of the device's.
const data_folder = std.fs.path.basename(platform.storage.data_dir);
/// How the PIN is reset, said under what to type.
const reset_line = "Forgot it? Over USB, delete " ++ data_folder ++ "/" ++
    paths.data.hidden_pin ++ ".";

/// The file's whole text, and a byte past it, to tell one longer apart.
const read_bytes = hidden_pin.text_bytes + 1;

/// What the screen says over the dots: what to type now, or why the last didn't do.
const Note = enum { choose, confirm, differ, not_saved, enter, wrong, wait };

/// The PIN entry, to open over the library (`screen.open`): asking for the PIN kept, or
/// for one to be chosen when none is (no file, or one that doesn't read as a PIN),
/// with the app's count of wrong ones (`App.pin_tries`), which it keeps up.
pub fn make(a: *app.App) PinEntry {
    const kept = read_kept(a);
    const result: PinEntry = .{
        .a = a,
        .kept = kept,
        .note = if (kept == null) .choose else .enter,
    };
    assert(result.count == 0);
    assert(result.chosen == null);
    return result;
}

/// The PIN as kept in the data folder, or null for none: no file, or one that can't be
/// read as one, which counts as reset.
fn read_kept(a: *const app.App) ?hidden_pin.Kept {
    assert(a.state_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = path_in(&path_buffer, a.state_dir, paths.data.hidden_pin) catch return null;
    assert(path.len > a.state_dir.len); // Inside the data folder
    var buffer: [read_bytes]u8 = undefined;
    const text = file.read_small(path, &buffer) catch return null;
    return hidden_pin.Kept.read(text);
}

/// Saves `kept` as the PIN, in the data folder: whether it's there now, whole.
fn save(a: *const app.App, kept: *const hidden_pin.Kept) bool {
    assert(a.state_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = path_in(&path_buffer, a.state_dir, paths.data.hidden_pin) catch return false;
    assert(path.len > a.state_dir.len); // Inside the data folder
    var buffer: [hidden_pin.text_bytes]u8 = undefined;
    const saved = file.write_small(path, kept.text(&buffer));
    if (!saved) log.info("pin: not saved", .{});
    return saved;
}

/// A salt for a PIN chosen at `now_us`: the system's random bytes, with both clocks,
/// hashed, so it differs from one PIN to the next even where those can't be read.
fn fresh_salt(now_us: u64) [hidden_pin.salt_bytes]u8 {
    var random: [hidden_pin.salt_bytes]u8 = undefined;
    const read = file.read_system("/dev/urandom", &random);
    assert(read.len <= random.len);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(read);
    h.update(std.mem.asBytes(&now_us));
    h.update(std.mem.asBytes(&os.unix_time()));
    const digest = h.finalResult();
    comptime assert(digest.len >= hidden_pin.salt_bytes);
    return digest[0..hidden_pin.salt_bytes].*;
}

/// The PIN typed on its pad, a screen of its own under the library's status strip.
pub const PinEntry = struct {
    pub const Result = void;
    /// A key acts as it's tapped, as on the battery's bubble.
    pub const touches = input_modes.Modes.sheet;
    /// Drawn under the status strip (`pin_pad`), which goes on being read.
    pub const leaves_strip = true;
    a: *app.App,
    kept: ?hidden_pin.Kept, // Null: none set, so one is chosen
    note: Note,
    chosen: ?hidden_pin.Pin = null, // Typed once while choosing, to be typed again
    typed: hidden_pin.Pin = @splat(0), // The digits typed so far, the first `count`
    count: u32 = 0,

    /// What holds of the screen between taps: what's typed is short of a PIN (a whole
    /// one is taken at once), a PIN typed once is one being chosen, and the note says
    /// what fits whether one is kept.
    fn invariants(e: *const PinEntry) void {
        assert(e.count < hidden_pin.digits_count);
        if (e.chosen != null) assert(e.kept == null);
        if (e.note == .confirm) assert(e.chosen != null);
        if (e.note == .enter or e.note == .wrong) assert(e.kept != null);
    }

    /// The whole screen as it opens, and then only the note and the dots as digits are
    /// typed, on the partial waveform the keys' changes were shown with: no flash.
    pub fn draw(e: *PinEntry, part: screen.Part) !void {
        const a = e.a;
        e.invariants();
        const page = a.display.on_screen();
        var said_buffer: [64]u8 = undefined;
        const said = e.note_text(&said_buffer, os.now_us());
        switch (part) {
            .all => {
                try pin_pad.render(a.ui, page, said, e.count, reset_line);
                const top = style.status_height;
                try a.display.show_band(top, a.display.screen.height - top);
            },
            .changing => {
                try pin_pad.render_changing(a.ui, page, said, e.count);
                const top = pin_pad.changing_top;
                try a.display.show_band(top, pin_pad.changing_bottom - top);
            },
        }
    }

    /// A key tapped: a digit typed, unless a wait after wrong PINs is still running,
    /// which is said again with the time left; a whole PIN typed is taken at once.
    /// Delete takes the last digit back, Cancel leaves; off the pad, nothing.
    pub fn on_tap(e: *PinEntry, t: screen.Tap) !screen.Step(void) {
        e.invariants();
        const key = pin_pad.hit(t.x, t.y) orelse return .stay;
        const now_us = os.now_us();
        switch (key) {
            .cancel => return .close,
            .delete => {
                if (e.count == 0) return .stay;
                e.count -= 1;
                e.typed[e.count] = 0;
                return .{ .redraw = .changing };
            },
            .digit => |d| {
                assert(d <= 9);
                if (e.a.pin_tries.wait_left_us(now_us) > 0) {
                    e.note = .wait;
                    return .{ .redraw = .changing };
                }
                e.typed[e.count] = '0' + d;
                e.count += 1;
                if (e.count == hidden_pin.digits_count) return e.whole(now_us);
                return .{ .redraw = .changing };
            },
        }
    }

    /// A whole PIN typed at `now_us`: checked against the one kept, or, while one is
    /// chosen, kept to be typed again, then saved once both are the same. What was
    /// typed is wiped either way.
    fn whole(e: *PinEntry, now_us: u64) screen.Step(void) {
        assert(e.count == hidden_pin.digits_count);
        assert(hidden_pin.is_pin(&e.typed));
        defer e.invariants();
        const pin: hidden_pin.Pin = e.typed;
        @memset(&e.typed, 0);
        e.count = 0;
        if (e.kept) |*kept| {
            if (kept.matches(&pin)) {
                e.a.pin_tries.right();
                return .{ .done = {} };
            }
            e.a.pin_tries.wrong_at(now_us);
            e.note = if (e.a.pin_tries.wait_left_us(now_us) > 0) .wait else .wrong;
            log.info("pin: wrong, {d} in a row", .{e.a.pin_tries.wrong});
            return .{ .redraw = .changing };
        }
        const first = e.chosen orelse {
            e.chosen = pin;
            e.note = .confirm;
            return .{ .redraw = .changing };
        };
        e.chosen = null;
        if (!std.mem.eql(u8, &first, &pin)) {
            e.note = .differ;
            return .{ .redraw = .changing };
        }
        const kept = hidden_pin.Kept.made(&pin, &fresh_salt(now_us));
        if (!save(e.a, &kept)) {
            e.note = .not_saved;
            return .{ .redraw = .changing };
        }
        log.info("pin: chosen", .{});
        // Kept from now on, as the next asking reads it
        e.kept = kept;
        e.note = .enter;
        return .{ .done = {} };
    }

    /// What the note says, at `now_us`, in `buffer` where it counts the wait down.
    fn note_text(e: *const PinEntry, buffer: *[64]u8, now_us: u64) []const u8 {
        assert(e.count < hidden_pin.digits_count);
        const result = switch (e.note) {
            .choose => "Choose a 4-digit PIN for your hidden books.",
            .confirm => "Type it again, to be sure of it.",
            .differ => "Those weren't the same. Choose a PIN again.",
            .not_saved => "The PIN couldn't be saved. Choose one again.",
            .enter => "Type your PIN to see your hidden books.",
            .wrong => "That isn't the PIN. Try again.",
            .wait => wait: {
                const left_s = div_ceil(u64, e.a.pin_tries.wait_left_us(now_us), std.time.us_per_s);
                break :wait if (left_s == 0)
                    "You can try again now."
                else
                    line_of(buffer, "Too many tries. Try again in {d} s.", .{left_s});
            },
        };
        assert(result.len > 0);
        return result;
    }
};

comptime {
    assert(hidden_pin.digits_count == 4); // As the notes say
}
