//! The marks a quotation is set in, by the language it's quoted in (HTML's rendering of
//! `q`, and the quotation marks Unicode's CLDR gives each language). A quotation inside
//! another takes the inner marks, and one inside that the outer ones again.
const std = @import("std");
const assert = std.debug.assert;

pub const Pair = struct { open: []const u8, close: []const u8 };

const Marks = struct { outer: Pair, inner: Pair };

const double_high: Pair = .{ .open = "\u{201c}", .close = "\u{201d}" };
const single_high: Pair = .{ .open = "\u{2018}", .close = "\u{2019}" };
const double_low_high: Pair = .{ .open = "\u{201e}", .close = "\u{201c}" };
const single_low_high: Pair = .{ .open = "\u{201a}", .close = "\u{2018}" };
const double_low_right: Pair = .{ .open = "\u{201e}", .close = "\u{201d}" };
const double_right: Pair = .{ .open = "\u{201d}", .close = "\u{201d}" };
const single_right: Pair = .{ .open = "\u{2019}", .close = "\u{2019}" };
const angled: Pair = .{ .open = "\u{ab}", .close = "\u{bb}" };
const angled_in: Pair = .{ .open = "\u{bb}", .close = "\u{ab}" };
const corner: Pair = .{ .open = "\u{300c}", .close = "\u{300d}" };
const white_corner: Pair = .{ .open = "\u{300e}", .close = "\u{300f}" };

/// English's, and any language's not listed here, or not told.
const default: Marks = .{ .outer = double_high, .inner = single_high };

/// The languages that quote otherwise, by the subtag their tags start with.
const languages = [_]struct { language: []const u8, marks: Marks }{
    .{ .language = "bg", .marks = .{ .outer = double_low_high, .inner = double_low_high } },
    .{ .language = "ca", .marks = .{ .outer = angled, .inner = double_high } },
    .{ .language = "cs", .marks = .{ .outer = double_low_high, .inner = single_low_high } },
    .{ .language = "de", .marks = .{ .outer = double_low_high, .inner = single_low_high } },
    .{ .language = "el", .marks = .{ .outer = angled, .inner = double_high } },
    .{ .language = "es", .marks = .{ .outer = angled, .inner = double_high } },
    .{ .language = "fi", .marks = .{ .outer = double_right, .inner = single_right } },
    .{ .language = "fr", .marks = .{ .outer = angled, .inner = angled } },
    .{ .language = "hu", .marks = .{ .outer = double_low_right, .inner = angled_in } },
    .{ .language = "it", .marks = .{ .outer = angled, .inner = double_high } },
    .{ .language = "ja", .marks = .{ .outer = corner, .inner = white_corner } },
    .{ .language = "nb", .marks = .{ .outer = angled, .inner = single_high } },
    .{ .language = "nn", .marks = .{ .outer = angled, .inner = single_high } },
    .{ .language = "no", .marks = .{ .outer = angled, .inner = single_high } },
    .{ .language = "pl", .marks = .{ .outer = double_low_right, .inner = angled } },
    .{ .language = "ro", .marks = .{ .outer = double_low_right, .inner = angled } },
    .{ .language = "ru", .marks = .{ .outer = angled, .inner = double_low_high } },
    .{ .language = "sk", .marks = .{ .outer = double_low_high, .inner = single_low_high } },
    .{ .language = "sl", .marks = .{ .outer = double_low_high, .inner = single_low_high } },
    .{ .language = "sv", .marks = .{ .outer = double_right, .inner = single_right } },
    .{ .language = "uk", .marks = .{ .outer = angled, .inner = double_low_high } },
};

/// The marks of a quotation in the language `tag` names (BCP 47: "pt-PT", or "" for none
/// told), inside `depth` others.
pub fn of(tag: []const u8, depth: u32) Pair {
    const language = tag[0 .. std.mem.indexOfScalar(u8, tag, '-') orelse tag.len];
    assert(language.len <= tag.len);
    const marks = for (languages) |known| {
        if (std.ascii.eqlIgnoreCase(known.language, language)) break known.marks;
    } else default;
    const pair = if (depth % 2 == 0) marks.outer else marks.inner;
    assert(pair.open.len > 0);
    return pair;
}

test "a quotation's marks are its language's, turn about as they nest" {
    try std.testing.expectEqualStrings("\u{201c}", of("", 0).open);
    try std.testing.expectEqualStrings("\u{2019}", of("en-GB", 1).close);
    try std.testing.expectEqualStrings("\u{201c}", of("en", 2).open);
    try std.testing.expectEqualStrings("\u{ab}", of("FR-ca", 0).open);
    try std.testing.expectEqualStrings("\u{201a}", of("de", 1).open);
    try std.testing.expectEqualStrings("\u{201c}", of("tlh", 0).open); // Not listed
}
