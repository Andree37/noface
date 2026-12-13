//! The PIN the hidden books are kept behind (model/hidden_pin.zig), typed on the
//! keyboard's digits as a page number is: chosen on the first visit, typed twice to be
//! sure of it, and asked for on every visit after. Shown as dots; a wrong one is said,
//! to try again, a while apart after several in a row. Done once the PIN is right, or
//! chosen and saved; closed by Cancel or a tap above the sheet. One line says how to
//! reset it: the file's name, deleted over USB.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.pin);
const path_in = @import("../base/path.zig").path_in;
const line_of = @import("../text/line.zig").of;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const hidden_pin = @import("../model/hidden_pin.zig");
const search = @import("../model/search.zig");
const file = @import("../sys/file.zig");
const os = @import("../sys/os.zig");
const paths = @import("../sys/paths.zig");
const keyboard = @import("../ui/keyboard.zig");
const search_sheet = @import("../ui/search_sheet.zig");
const style = @import("../ui/style.zig");
const draw_ui = @import("../ui/draw.zig");
const platform = @import("../platform.zig");
const app = @import("../app.zig");
const input_mod = @import("../input/action.zig");
const screen = @import("screen.zig");
const typing = @import("typing.zig");
const password = @import("password.zig");

/// The data folder as the reader sees it over USB: the last part of the device's.
const data_folder = std.fs.path.basename(platform.storage.data_dir);
/// How the PIN is reset, said under what to type.
const reset_line = "Forgot it? Over USB, delete " ++ data_folder ++ "/" ++
    paths.data.hidden_pin ++ ".";

/// The file's whole text, and a byte past it, to tell one longer apart.
const read_bytes = hidden_pin.text_bytes + 1;

/// What the sheet says over the keys: what to type now, or why the last didn't do.
const Note = enum { choose, confirm, differ, not_saved, enter, wrong, wait };

/// The PIN entry, to open over the library (`screen.open`): asking for the PIN kept, or
/// for one to be chosen when none is (no file, or one that doesn't read as a PIN),
/// with `tries`, the library's count of wrong ones, which it reads back as this ends.
pub fn make(a: *app.App, tries: hidden_pin.Tries) PinEntry {
    const kept = read_kept(a);
    const result: PinEntry = .{
        .a = a,
        .kept = kept,
        .tries = tries,
        .note = if (kept == null) .choose else .enter,
    };
    assert(result.typed.len == 0);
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

/// The PIN typed on the keyboard, under the library's status strip.
pub const PinEntry = struct {
    pub const Result = void;
    pub const touches = typing.touches;
    a: *app.App,
    kept: ?hidden_pin.Kept, // Null: none set, so one is chosen
    tries: hidden_pin.Tries, // The library's, read back by it as this ends
    note: Note,
    chosen: ?hidden_pin.Pin = null, // Typed once while choosing, to be typed again
    typed: search.Query = .{},
    typist: typing.Typist = .digits_first, // A PIN is a number

    /// What holds of the sheet between touches: what's typed is short of a PIN (a whole
    /// one is taken at once), a PIN typed once is one being chosen, and the note says
    /// what fits whether one is kept.
    fn invariants(e: *const PinEntry) void {
        assert(e.typed.len < hidden_pin.digits_count);
        if (e.chosen != null) assert(e.kept == null);
        if (e.note == .confirm) assert(e.chosen != null);
        if (e.note == .enter or e.note == .wrong) assert(e.kept != null);
    }

    pub fn draw(e: *PinEntry, part: screen.Part) !void {
        const a = e.a;
        e.invariants();
        const page = a.display.on_screen();
        var dots_buffer: [hidden_pin.digits_count * password.dot.len]u8 = undefined;
        const dots = password.shown(&dots_buffer, e.typed.slice());
        const top = search_sheet.top;
        try search_sheet.render_bar(a.ui, page, top, dots, "PIN", .none);
        const note_height = keyboard.top - search_sheet.content_top;
        page.fill_rect(0, search_sheet.content_top, page.width, note_height, style.white);
        var said_buffer: [64]u8 = undefined;
        const said = e.note_text(&said_buffer, os.now_us());
        const avail: f32 = @floatFromInt(page.width - 2 * style.margin);
        const said_y = search_sheet.note_baseline(a.ui.small, 0);
        try draw_ui.clipped(a.ui.small, page, style.margin, said_y, said, avail);
        const reset_y = search_sheet.note_baseline(a.ui.caption, 1);
        try draw_ui.clipped(a.ui.caption, page, style.margin, reset_y, reset_line, avail);
        a.ui.caption.fade(page, style.margin, reset_y, @intFromFloat(avail), style.quiet);
        const keys_due = e.typist.redraw_keys(part == .all);
        if (keys_due) try keyboard.render(a.ui, page, e.typist.keys);
        const bottom: u32 = if (keys_due) a.display.screen.height else keyboard.top;
        assert(bottom > top);
        try a.display.show_band(top, bottom - top);
    }

    pub fn on_tap(e: *PinEntry, t: screen.Tap) !screen.Step(void) {
        e.invariants();
        if (t.y < search_sheet.top) return .close; // Above the sheet: not now
        if (search_sheet.bar_hit(search_sheet.top, t.x, t.y)) |h| {
            return if (h == .cancel) .close else .stay;
        }
        return e.key(t.x, t.y);
    }

    /// A key held: as if tapped, as a digit has no accents.
    pub fn on_action(e: *PinEntry, action: input_mod.Action) !screen.Step(void) {
        e.invariants();
        // A finger followed after a hold, and the like, does nothing here
        if (action != .hold) return .stay;
        const h = action.hold;
        return e.on_tap(.{ .x = h.x, .y = h.y, .us = 0 });
    }

    /// A key tapped at `x`,`y`: typed, unless a wait after wrong PINs is still running,
    /// which is said again with the time left; a whole PIN typed is taken at once.
    fn key(e: *PinEntry, x: i32, y: i32) screen.Step(void) {
        e.invariants();
        const now_us = os.now_us();
        if (e.tries.wait_left_us(now_us) > 0) {
            e.note = .wait;
            return .{ .redraw = .changing };
        }
        const edit = e.typist.tap(&e.typed, x, y, typing.digits);
        assert(e.typed.len <= hidden_pin.digits_count); // One digit at a time
        if (edit.text and e.typed.len == hidden_pin.digits_count) return e.whole(now_us);
        return if (edit.any()) .{ .redraw = .changing } else .stay;
    }

    /// A whole PIN typed at `now_us`: checked against the one kept, or, while one is
    /// chosen, kept to be typed again, then saved once both are the same. What was
    /// typed is wiped either way.
    fn whole(e: *PinEntry, now_us: u64) screen.Step(void) {
        assert(hidden_pin.is_pin(e.typed.slice()));
        defer e.invariants();
        const pin: hidden_pin.Pin = e.typed.buf[0..hidden_pin.digits_count].*;
        @memset(&e.typed.buf, 0);
        e.typed.len = 0;
        if (e.kept) |*kept| {
            if (kept.matches(&pin)) {
                e.tries.right();
                return .{ .done = {} };
            }
            e.tries.wrong_at(now_us);
            e.note = if (e.tries.wait_left_us(now_us) > 0) .wait else .wrong;
            log.info("pin: wrong, {d} in a row", .{e.tries.wrong});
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
        assert(e.typed.len < hidden_pin.digits_count);
        const result = switch (e.note) {
            .choose => "Choose a 4-digit PIN for your hidden books.",
            .confirm => "Type it again, to be sure of it.",
            .differ => "Those weren't the same. Choose a PIN again.",
            .not_saved => "The PIN couldn't be saved. Choose one again.",
            .enter => "Type your PIN to see your hidden books.",
            .wrong => "That isn't the PIN. Try again.",
            .wait => wait: {
                const left_s = div_ceil(u64, e.tries.wait_left_us(now_us), std.time.us_per_s);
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
    // The PIN fits the field's text, as dots, and the notes their lines
    assert(hidden_pin.digits_count * password.dot.len <= search.query_bytes_max);
    assert(search_sheet.max_rows >= 2);
    assert(hidden_pin.digits_count == 4); // As the notes say
}
