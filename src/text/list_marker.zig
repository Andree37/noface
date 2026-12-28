//! What a list puts before its items (CSS Lists 3, `::marker`): a bullet, or an item's
//! number written in one of the numbering styles HTML's `ol` names (CSS Counter Styles 3,
//! 6). Kept as the style and the number, and written when it's drawn.
const std = @import("std");
const assert = std.debug.assert;

/// A numbering style, or a bullet. The disc, circle and square of nested lists are one
/// bullet here, as reading faces draw only the first: how far in an item is set tells
/// how deep its list is.
pub const Style = enum {
    bullet,
    decimal,
    lower_alpha,
    upper_alpha,
    lower_roman,
    upper_roman,
    lower_greek,
};

/// An item's marker: its list's style, and its number, which a bullet doesn't show.
pub const Marker = struct { style: Style, number: i32 };

/// U+2022 BULLET.
const bullet = "\u{2022}";

/// The letters `lower-greek` counts in, final sigma left out.
const greek_letters = [_][]const u8{
    "\u{3b1}", "\u{3b2}", "\u{3b3}", "\u{3b4}", "\u{3b5}", "\u{3b6}", "\u{3b7}", "\u{3b8}",
    "\u{3b9}", "\u{3ba}", "\u{3bb}", "\u{3bc}", "\u{3bd}", "\u{3be}", "\u{3bf}", "\u{3c0}",
    "\u{3c1}", "\u{3c3}", "\u{3c4}", "\u{3c5}", "\u{3c6}", "\u{3c7}", "\u{3c8}", "\u{3c9}",
};
const latin_letters = 26;

/// The roman numerals' parts, largest first (CSS Counter Styles 3, 6.1 `upper-roman`).
const roman_parts = [_]struct { worth: u32, letters: []const u8 }{
    .{ .worth = 1000, .letters = "M" }, .{ .worth = 900, .letters = "CM" },
    .{ .worth = 500, .letters = "D" },  .{ .worth = 400, .letters = "CD" },
    .{ .worth = 100, .letters = "C" },  .{ .worth = 90, .letters = "XC" },
    .{ .worth = 50, .letters = "L" },   .{ .worth = 40, .letters = "XL" },
    .{ .worth = 10, .letters = "X" },   .{ .worth = 9, .letters = "IX" },
    .{ .worth = 5, .letters = "V" },    .{ .worth = 4, .letters = "IV" },
    .{ .worth = 1, .letters = "I" },
};
/// The largest number written in roman numerals (the same section's `range`).
const roman_max = 3999;

/// The longest marker, in bytes: 3888 in roman numerals ("MMMDCCCLXXXVIII"), then its
/// full stop. A decimal's sign and digits, and an alphabet's letters, are fewer.
pub const bytes_max = "MMMDCCCLXXXVIII.".len;

comptime {
    assert(std.fmt.count("{d}.", .{std.math.minInt(i32)}) <= bytes_max);
    // The largest number in Greek letters, two bytes each
    assert(letters_count(std.math.maxInt(i32), greek_letters.len) * 2 + 1 <= bytes_max);
}

/// `marker` as it's shown, in `buffer`: the bullet, or its number and a full stop. A
/// number its style has no way to write (0 in letters, 4000 in roman numerals) is
/// written in digits, those styles' own `fallback`.
pub fn write(marker: Marker, buffer: *[bytes_max]u8) []const u8 {
    if (marker.style == .bullet) return bullet;
    const number = marker.number;
    var used = if (number <= 0) digits(number, buffer) else switch (marker.style) {
        .bullet => unreachable, // Returned above
        .decimal => digits(number, buffer),
        .lower_alpha, .upper_alpha, .lower_greek => letters(@intCast(number), marker.style, buffer),
        .lower_roman, .upper_roman => if (number <= roman_max)
            roman(@intCast(number), marker.style == .upper_roman, buffer)
        else
            digits(number, buffer),
    };
    assert(used > 0);
    assert(used < bytes_max);
    buffer[used] = '.';
    used += 1;
    return buffer[0..used];
}

/// `number` in digits, at the start of `buffer`; how many bytes they take.
fn digits(number: i32, buffer: *[bytes_max]u8) u32 {
    // Ignored: `bytes_max` holds any
    const made = std.fmt.bufPrint(buffer, "{d}", .{number}) catch unreachable;
    assert(made.len > 0);
    assert(made.len < bytes_max);
    return @intCast(made.len);
}

/// How many letters `number` takes in an alphabet of `base` (CSS Counter Styles 3, 3.1.4
/// `alphabetic`): the letters are digits from 1, so 26 is "z" and 27 "aa".
fn letters_count(number: u32, base: u32) u32 {
    assert(number > 0);
    assert(base > 1);
    var left = number;
    var count: u32 = 0;
    // Each turn makes `left` smaller, being divided by the base
    while (left > 0) : (count += 1) left = (left - 1) / base;
    assert(count > 0);
    return count;
}

/// `number` in the letters of `style`, at the start of `buffer`; the bytes they take.
fn letters(number: u32, style: Style, buffer: *[bytes_max]u8) u32 {
    assert(number > 0);
    const greek = style == .lower_greek;
    const base: u32 = if (greek) greek_letters.len else latin_letters;
    const letter_bytes: u32 = if (greek) greek_letters[0].len else 1;
    const used = letters_count(number, base) * letter_bytes;
    assert(used < bytes_max);
    var left = number;
    var at = used;
    // From the last letter to the first
    while (left > 0) : (left = (left - 1) / base) {
        const index = (left - 1) % base;
        at -= letter_bytes;
        if (greek) {
            @memcpy(buffer[at..][0..letter_bytes], greek_letters[index]);
        } else {
            const first: u8 = if (style == .upper_alpha) 'A' else 'a';
            buffer[at] = first + @as(u8, @intCast(index));
        }
    }
    assert(at == 0);
    return used;
}

/// `number` in roman numerals, capitals when `upper`, at the start of `buffer`; the
/// bytes they take.
fn roman(number: u32, upper: bool, buffer: *[bytes_max]u8) u32 {
    assert(number > 0);
    assert(number <= roman_max);
    var left = number;
    var used: u32 = 0;
    for (roman_parts) |part| {
        while (left >= part.worth) : (left -= part.worth) {
            for (part.letters) |letter| {
                buffer[used] = if (upper) letter else std.ascii.toLower(letter);
                used += 1;
            }
        }
    }
    assert(left == 0);
    assert(used > 0);
    return used;
}

test "a list's markers are written in every style, and in digits past what it can write" {
    const cases = [_]struct { Style, i32, []const u8 }{
        .{ .bullet, 3, "\u{2022}" },
        .{ .decimal, 1, "1." },
        .{ .decimal, -7, "-7." },
        .{ .decimal, std.math.minInt(i32), "-2147483648." },
        .{ .lower_alpha, 1, "a." },
        .{ .lower_alpha, 26, "z." },
        .{ .lower_alpha, 27, "aa." },
        .{ .upper_alpha, 703, "AAA." },
        .{ .upper_alpha, std.math.maxInt(i32), "FXSHRXW." },
        .{ .lower_alpha, 0, "0." },
        .{ .lower_roman, 4, "iv." },
        .{ .upper_roman, 1999, "MCMXCIX." },
        .{ .upper_roman, 3888, "MMMDCCCLXXXVIII." },
        .{ .upper_roman, 4000, "4000." },
        .{ .lower_greek, 1, "\u{3b1}." },
        .{ .lower_greek, 18, "\u{3c3}." },
        .{ .lower_greek, 25, "\u{3b1}\u{3b1}." },
    };
    var buffer: [bytes_max]u8 = undefined;
    for (cases) |case| {
        const style, const number, const want = case;
        const shown = write(.{ .style = style, .number = number }, &buffer);
        try std.testing.expectEqualStrings(want, shown);
    }
}
