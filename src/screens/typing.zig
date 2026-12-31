//! Typing on the on-screen keyboard: what a key does to the text being typed, and to the
//! keyboard itself (its layer, shift, a held letter's accents). The screens that take typing
//! each keep a `Typist`, draw the keyboard as it says, and their field as it changes.
const std = @import("std");
const assert = std.debug.assert;
const keyboard = @import("../ui/keyboard.zig");
const unicode = @import("../text/unicode.zig");
const Query = @import("../model/search.zig").Query;
const input_modes = @import("../input/modes.zig");

/// How a typing screen takes touches: every one counts, along the bottom edge too where the
/// keys are, and a key acts as the finger lifts, so one held can show its accents.
pub const touches = input_modes.Modes{
    .grips = false,
    .deferred = true,
    .edge_zones = true,
    .rolls_over = true,
};

/// What a key did: the text changed (its field to draw again), the keyboard changed
/// (its keys to draw again), or Enter, for the screen to act on.
pub const Edit = struct {
    text: bool = false,
    keys: bool = false,
    enter: bool = false,

    pub fn any(e: Edit) bool {
        return e.text or e.keys or e.enter;
    }
};

/// What a screen typing on the keyboard keeps of it.
pub const Typist = struct {
    keys: keyboard.State = .{},
    /// The keys changed since they were last drawn (`redraw_keys`).
    keys_changed: bool = false,

    /// For a page number: the digits shown from the start.
    pub const digits_first: Typist = .{ .keys = .{ .layer = .symbols, .enter = .go } };

    /// A tap at (`x`, `y`): a character added to `text` (if `accepts` takes it), one taken back,
    /// Enter, or the keyboard changed (shift, another layer, a held letter's accents put away).
    pub fn tap(t: *Typist, text: *Query, x: i32, y: i32, accepts: *const fn (u21) bool) Edit {
        const edit = t.tapped(text, x, y, accepts);
        if (edit.keys) t.keys_changed = true;
        return edit;
    }

    /// Whether the keys are to be drawn now: all of the screen is, or they changed
    /// since. Either way, they're counted as drawn from here.
    pub fn redraw_keys(t: *Typist, all: bool) bool {
        const due = all or t.keys_changed;
        t.keys_changed = false;
        assert(!t.keys_changed);
        return due;
    }

    fn tapped(t: *Typist, text: *Query, x: i32, y: i32, accepts: *const fn (u21) bool) Edit {
        assert(text.len <= text.buf.len);
        if (t.keys.accents != null) {
            const form = keyboard.accent_at(t.keys, x, y);
            t.keys.accents = null;
            var edit: Edit = .{ .keys = true };
            if (form) |f| edit.text = t.type_char(text, f, accepts);
            return edit;
        }
        const key = keyboard.hit(t.keys, x, y) orelse return .{};
        var edit: Edit = .{};
        switch (key) {
            .char => |c| {
                const shift_before = t.keys.shift;
                edit.text = t.type_char(text, c, accepts);
                edit.keys = t.keys.shift != shift_before;
            },
            .space => edit.text = accepts(' ') and text.push(' '),
            .backspace => edit.text = text.pop(),
            .enter => edit.enter = true,
            .shift => {
                t.keys.shift = switch (t.keys.shift) {
                    .off => .once,
                    .once => .locked,
                    .locked => .off,
                };
                edit.keys = true;
            },
            .layer => |to| {
                t.keys.layer = to;
                edit.keys = true;
            },
        }
        assert(text.len <= text.buf.len);
        return edit;
    }

    /// A hold at (`x`, `y`): a letter with accented forms shows them, to tap; any other
    /// key types as if tapped.
    pub fn hold(t: *Typist, text: *Query, x: i32, y: i32, accepts: *const fn (u21) bool) Edit {
        assert(text.len <= text.buf.len);
        assert(y >= 0);
        if (t.keys.accents == null) {
            if (keyboard.held_letter(t.keys, x, y)) |held| {
                t.keys.accents = held;
                t.keys_changed = true;
                return .{ .keys = true };
            }
        }
        return t.tap(text, x, y, accepts);
    }

    /// Types `c`, a capital while shifted, if `accepts` takes it and it fits. Shift held for
    /// one letter is used up by a letter, accented or not, and kept past a digit or a symbol.
    fn type_char(t: *Typist, text: *Query, c: u21, accepts: *const fn (u21) bool) bool {
        assert(text.len <= text.buf.len);
        const cp = keyboard.typed(c, t.keys.shift);
        if (!accepts(cp)) return false;
        if (!text.push(cp)) return false;
        if (t.keys.shift == .once and unicode.is_letter(c)) t.keys.shift = .off;
        assert(text.len > 0);
        return true;
    }
};

/// Takes any character.
pub fn anything(c: u21) bool {
    assert(c <= 0x10ffff);
    return true;
}

/// Takes digits only, for a page number.
pub fn digits(c: u21) bool {
    assert(c <= 0x10ffff);
    return c >= '0' and c <= '9';
}

fn tap_keys(t: *Typist, text: *Query, keys: []const keyboard.Key) void {
    for (keys) |key| {
        const at = keyboard.place(key);
        const edit = t.tap(text, at.x, at.y, anything);
        assert(edit.any());
    }
}

fn hold_key(t: *Typist, text: *Query, key: keyboard.Key) Edit {
    const at = keyboard.place(key);
    const edit = t.hold(text, at.x, at.y, anything);
    assert(edit.any());
    return edit;
}

test "shift tapped once types one capital, then small letters" {
    var text: Query = .{};
    var t: Typist = .{};
    tap_keys(&t, &text, &.{ .shift, .{ .char = 'a' }, .{ .char = 'a' } });
    try std.testing.expectEqualStrings("Aa", text.slice());
}

test "shift tapped again locks capitals, and a third time stops them" {
    var text: Query = .{};
    var t: Typist = .{};
    tap_keys(&t, &text, &.{ .shift, .shift, .{ .char = 'a' }, .{ .char = 'a' } });
    try std.testing.expectEqualStrings("AA", text.slice());
    tap_keys(&t, &text, &.{ .shift, .{ .char = 'a' } });
    try std.testing.expectEqualStrings("AAa", text.slice());
}

test "a letter held shows its accents, and the one tapped is typed" {
    var text: Query = .{};
    var t: Typist = .{};
    const shown = hold_key(&t, &text, .{ .char = 'c' });
    try std.testing.expect(shown.keys);
    try std.testing.expect(!shown.text);
    const cedilla = keyboard.accent_place(t.keys.accents.?, 0);
    _ = t.tap(&text, cedilla.x, cedilla.y, anything);
    try std.testing.expectEqualStrings("\u{e7}", text.slice());
    try std.testing.expect(t.keys.accents == null);
}

test "a tap off a held letter's accents puts them away and types nothing" {
    var text: Query = .{};
    var t: Typist = .{};
    _ = hold_key(&t, &text, .{ .char = 'c' });
    const space = keyboard.place(.space);
    const edit = t.tap(&text, space.x, space.y, anything);
    try std.testing.expect(!edit.text);
    try std.testing.expectEqualStrings("", text.slice());
    try std.testing.expect(t.keys.accents == null);
}

test "backspace takes a whole character back, a digit or an accented letter" {
    var text: Query = .{};
    var t: Typist = .{};
    try std.testing.expect(text.push('a'));
    try std.testing.expect(text.push('\u{e7}'));
    tap_keys(&t, &text, &.{ .{ .layer = .symbols }, .{ .char = '7' } });
    try std.testing.expectEqualStrings("a\u{e7}7", text.slice());
    tap_keys(&t, &text, &.{.backspace});
    try std.testing.expectEqualStrings("a\u{e7}", text.slice());
    tap_keys(&t, &text, &.{.backspace});
    try std.testing.expectEqualStrings("a", text.slice());
}

test "a key held that has no accents types as tapped" {
    var text: Query = .{};
    var t: Typist = .{};
    _ = hold_key(&t, &text, .{ .char = 't' });
    try std.testing.expectEqualStrings("t", text.slice());
}

test "shift for one letter is used up by an accented capital too, and kept past a digit" {
    var text: Query = .{};
    var t: Typist = .{};
    const p = keyboard.place;
    _ = t.tap(&text, p(.shift).x, p(.shift).y, anything);
    const e = p(.{ .char = 'e' });
    _ = t.hold(&text, e.x, e.y, anything);
    const acute = keyboard.accent_place(t.keys.accents.?, 1);
    const typed_acute = t.tap(&text, acute.x, acute.y, anything);
    try std.testing.expect(typed_acute.text);
    _ = t.tap(&text, p(.{ .char = 'c' }).x, p(.{ .char = 'c' }).y, anything);
    try std.testing.expectEqualStrings("\u{c9}c", text.slice());
    try std.testing.expectEqual(keyboard.Shift.off, t.keys.shift);
    _ = t.tap(&text, p(.shift).x, p(.shift).y, anything);
    _ = t.tap(&text, p(.{ .layer = .symbols }).x, p(.{ .layer = .symbols }).y, anything);
    _ = t.tap(&text, p(.{ .char = '2' }).x, p(.{ .char = '2' }).y, anything);
    try std.testing.expectEqual(keyboard.Shift.once, t.keys.shift);
}

test "a page number takes digits only, and starts on them" {
    var text: Query = .{};
    var t = Typist.digits_first;
    const p = keyboard.place;
    _ = t.tap(&text, p(.{ .char = '4' }).x, p(.{ .char = '4' }).y, digits);
    _ = t.tap(&text, p(.{ .char = '-' }).x, p(.{ .char = '-' }).y, digits);
    try std.testing.expectEqualStrings("4", text.slice());
}
