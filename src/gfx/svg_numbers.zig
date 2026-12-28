//! The numbers SVG writes, read as SVG 1.1 Second Edition reads them: a number
//! (4.2, and the path data grammar's, 8.3.9: a sign, digits, a point, an exponent, as
//! "-1.5e-3", ".5" or "5."), the separators between a list's numbers (comma and white
//! space, 4.2), a length and its unit (4.2, CSS 2.1 4.3.2), and an arc's one-digit
//! flags. Every read moves forward through the text or reads nothing, so a damaged
//! file's numbers are read as far as they go and no further. The picture's size (its
//! root, svg_header.zig) and its drawing (render/svg.zig) read numbers only here.
const std = @import("std");
const xml = @import("../base/xml.zig");
const assert = std.debug.assert;

/// CSS pixels to an inch (CSS 2.1, 4.3.2): what every absolute unit is measured by.
const px_per_inch: f32 = 96;
/// The absolute units in an inch (CSS Values 3, 6.2): points, picas, millimetres and
/// centimetres.
const pt_per_inch = 72;
const pc_per_inch = 6;
const mm_per_inch = 25.4;
const cm_per_inch = 2.54;
/// A font's size when none is set (CSS 2.1, 15.7, `medium`), which `em` and `ex` are
/// taken from where nothing sets it.
pub const font_size_default: f32 = 16;
/// An `ex` as a share of an `em` where the font's own x-height isn't read (CSS 2.1,
/// 4.3.2: "in the cases where it is impossible or impractical to determine the
/// x-height, a value of 0.5em should be used").
const ex_per_em: f32 = 0.5;
/// The longest number read: past it a number is damage, read as none. Far longer than
/// any number a drawing program writes.
const number_bytes_max = 64;

/// A length's unit (4.2, CSS 2.1 4.3.2), `none` for a bare number, a user unit.
pub const Unit = enum { none, px, pt, pc, mm, cm, in, em, ex, percent };

/// The units by how they're written, `percent` apart.
const unit_names = [_]struct { []const u8, Unit }{
    .{ "px", .px }, .{ "pt", .pt }, .{ "pc", .pc }, .{ "mm", .mm },
    .{ "cm", .cm }, .{ "in", .in }, .{ "em", .em }, .{ "ex", .ex },
};

/// A length as written: its number and its unit.
pub const Length = struct {
    value: f32,
    unit: Unit,

    /// The length in user units (CSS pixels): an absolute unit by its size in inches,
    /// `em` and `ex` by `font_size`, a percentage of `whole`. Null past what a float
    /// holds, as a number written past it is (`number`): a length as good as not given,
    /// never one of no number, whose boxes and sums are none either.
    pub fn px(length: Length, font_size: f32, whole: f32) ?f32 {
        assert(std.math.isFinite(length.value)); // Only finite numbers are read
        assert(!(font_size < 0));
        const value = length.value;
        const user = switch (length.unit) {
            .none, .px => value,
            .pt => value * px_per_inch / pt_per_inch,
            .pc => value * px_per_inch / pc_per_inch,
            .mm => value * px_per_inch / mm_per_inch,
            .cm => value * px_per_inch / cm_per_inch,
            .in => value * px_per_inch,
            .em => value * font_size,
            .ex => value * font_size * ex_per_em,
            .percent => value * whole / 100,
        };
        return if (std.math.isFinite(user)) user else null;
    }

    /// The length as a share of a box's side (7.11, `objectBoundingBox`; a gradient's
    /// offset, 13.2.4): a percentage's hundredth, or the number itself.
    pub fn share(length: Length) f32 {
        assert(std.math.isFinite(length.value)); // Only finite numbers are read
        return if (length.unit == .percent) length.value / 100 else length.value;
    }

    /// Whether it's a size of its own, not a share of something around it: absolute,
    /// or a font's (taken at its size when none is set).
    pub fn absolute(length: Length) bool {
        return length.unit != .percent;
    }
};

/// Reads numbers and what's between them along `text`, from `at`.
pub const Scanner = struct {
    text: []const u8,
    at: u32 = 0,

    /// The text past white space from where it is.
    pub fn skip_space(s: *Scanner) void {
        assert(s.at <= s.text.len);
        while (s.at < s.text.len and xml.is_space(s.text[s.at])) s.at += 1;
    }

    /// White space, then a comma and white space after it if there is one: what
    /// separates a list's numbers (4.2, `comma-wsp`).
    pub fn skip_separator(s: *Scanner) void {
        const from = s.at;
        s.skip_space();
        if (s.at < s.text.len and s.text[s.at] == ',') {
            s.at += 1;
            s.skip_space();
        }
        assert(s.at >= from);
        assert(s.at <= s.text.len);
    }

    /// Whether only white space is left.
    pub fn done(s: *Scanner) bool {
        s.skip_space();
        return s.at == s.text.len;
    }

    /// The next byte past white space, not taken; null at the end.
    pub fn peek(s: *Scanner) ?u8 {
        s.skip_space();
        if (s.at == s.text.len) return null;
        return s.text[s.at];
    }

    /// The number past white space, taken; null, nothing taken, where none starts, or
    /// one doesn't come to a finite number.
    pub fn number(s: *Scanner) ?f32 {
        s.skip_space();
        const start = s.at;
        const end = number_end(s.text, start) orelse return null;
        assert(end > start);
        if (end - start > number_bytes_max) return null;
        const value = std.fmt.parseFloat(f32, s.text[start..end]) catch return null;
        if (!std.math.isFinite(value)) return null;
        s.at = end;
        assert(s.at <= s.text.len);
        return value;
    }

    /// A length past white space: a number and the unit written straight after it,
    /// taken; null, nothing taken, where none starts.
    pub fn length(s: *Scanner) ?Length {
        const value = s.number() orelse return null;
        assert(std.math.isFinite(value)); // As `number` reads one
        assert(s.at <= s.text.len);
        const rest = s.text[s.at..];
        if (rest.len > 0 and rest[0] == '%') {
            s.at += 1;
            return .{ .value = value, .unit = .percent };
        }
        for (unit_names) |named| {
            if (std.ascii.startsWithIgnoreCase(rest, named[0])) {
                s.at += @intCast(named[0].len);
                return .{ .value = value, .unit = named[1] };
            }
        }
        return .{ .value = value, .unit = .none };
    }

    /// An arc's flag past white space (8.3.9: one digit, 0 or 1, needing nothing after
    /// it), taken; null where neither is.
    pub fn flag(s: *Scanner) ?bool {
        const next = s.peek() orelse return null;
        if (next != '0' and next != '1') return null;
        s.at += 1;
        return next == '1';
    }
};

/// The whole text as one length, white space around it allowed; null for anything else.
pub fn length_of(text: []const u8) ?Length {
    var s: Scanner = .{ .text = text };
    const found = s.length() orelse return null;
    if (!s.done()) return null;
    return found;
}

/// The whole text as one number, white space around it allowed; null for anything else.
pub fn number_of(text: []const u8) ?f32 {
    var s: Scanner = .{ .text = text };
    const found = s.number() orelse return null;
    if (!s.done()) return null;
    return found;
}

/// Where the number starting at `start` ends: past a sign, digits with a point among or
/// after them, or a point and digits, then an exponent when one is whole ("1e" leaves
/// the "e"); null where no digit comes.
fn number_end(text: []const u8, start: u32) ?u32 {
    assert(start <= text.len);
    var at = start;
    if (at < text.len and (text[at] == '+' or text[at] == '-')) at += 1;
    const whole_start = at;
    at = digits_end(text, at);
    var digits = at - whole_start;
    if (at < text.len and text[at] == '.') {
        const fraction_start = at + 1;
        const fraction_end = digits_end(text, fraction_start);
        digits += fraction_end - fraction_start;
        // "5." is a number, as is ".5"; "." alone isn't
        if (digits > 0) at = fraction_end;
    }
    if (digits == 0) return null;
    if (at < text.len and (text[at] == 'e' or text[at] == 'E')) {
        var exponent = at + 1;
        if (exponent < text.len and (text[exponent] == '+' or text[exponent] == '-')) {
            exponent += 1;
        }
        const exponent_end = digits_end(text, exponent);
        // "1em" is one em, not an exponent
        if (exponent_end > exponent) at = exponent_end;
    }
    assert(at > start);
    return at;
}

fn digits_end(text: []const u8, from: u32) u32 {
    assert(from <= text.len);
    var at = from;
    while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
    return at;
}

test "numbers are read as the path grammar writes them, running together" {
    var s: Scanner = .{ .text = " -1.5e-3.5,6 7-8 +.25 1e 1em" };
    try std.testing.expectApproxEqAbs(@as(f32, -1.5e-3), s.number().?, 1e-9);
    try std.testing.expectEqual(@as(f32, 0.5), s.number().?);
    s.skip_separator();
    try std.testing.expectEqual(@as(f32, 6), s.number().?);
    s.skip_separator();
    try std.testing.expectEqual(@as(f32, 7), s.number().?);
    try std.testing.expectEqual(@as(f32, -8), s.number().?);
    try std.testing.expectEqual(@as(f32, 0.25), s.number().?);
    try std.testing.expectEqual(@as(f32, 1), s.number().?); // Its "e" left
    try std.testing.expectEqual(@as(?u8, 'e'), s.peek());
    s.at += 1;
    const em = s.length().?;
    try std.testing.expectEqual(Unit.em, em.unit);
    try std.testing.expect(s.done());
    // Nothing a number starts with: nothing taken
    var bad: Scanner = .{ .text = ". -x" };
    try std.testing.expect(bad.number() == null);
    try std.testing.expectEqual(@as(u32, 0), bad.at);
    try std.testing.expect(number_of("1e999") == null); // Past a float: damage
    try std.testing.expect(number_of("5.") != null);
}

test "lengths are user units by their unit, a percentage of the whole" {
    try std.testing.expectEqual(@as(f32, 96), length_of("1in").?.px(16, 0));
    try std.testing.expectEqual(@as(f32, 16), length_of("12pt").?.px(16, 0));
    try std.testing.expectEqual(@as(f32, 32), length_of(" 2em ").?.px(16, 0));
    try std.testing.expectEqual(@as(f32, 50), length_of("25%").?.px(16, 200));
    // A number a float holds, its length past one: none, not one of no number
    try std.testing.expect(length_of("1e38in").?.px(16, 0) == null);
    try std.testing.expect(length_of("1e30em").?.px(1e30, 0) == null);
    try std.testing.expect(!length_of("25%").?.absolute());
    try std.testing.expect(length_of("10 px") == null);
    try std.testing.expect(length_of("") == null);
    var flags: Scanner = .{ .text = "10 1 0" };
    try std.testing.expect(flags.flag().? == true); // One digit, needing nothing after
    try std.testing.expect(flags.flag().? == false);
    try std.testing.expect(flags.flag().? == true);
    try std.testing.expect(flags.flag().? == false);
    try std.testing.expect(flags.flag() == null);
}
