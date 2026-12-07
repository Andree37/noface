//! The faces a PDF font's text is drawn in when the font isn't embedded, or is of a
//! kind noface doesn't draw: sans, serif and monospaced, each regular, bold, italic and
//! bold italic, one chosen for each font by its name and its descriptor (ISO 32000-1,
//! 9.6.2.2 and 9.8.2). They are Liberation 2.1.5's, whose letters are as wide as
//! Helvetica's, Times' and Courier's (Arial's, Times New Roman's and Courier New's), so
//! text set for those fills the room it was set in. Each is cut to the characters PDF
//! text is written in: WGL4 (Latin, Greek, Cyrillic and the signs Windows' fonts
//! share), and the Symbol font's Greek and math where the face has them. They are under
//! the SIL Open Font License 1.1 (stand_in/LICENSE.txt), renamed "Noface Stand-in", as
//! it asks of a changed font. They only draw a glyph's shape: where it goes, and how
//! far the next one is, are the PDF's (pdf/text_font.zig's widths).
const std = @import("std");
const assert = std.debug.assert;
const truetype = @import("../gfx/truetype.zig");

pub const Family = enum { sans, serif, mono };

/// A face's weight and slant.
pub const Style = struct { bold: bool, italic: bool };

/// Each family's files: regular, bold, italic, bold italic.
const files = [3][4][]const u8{
    .{
        @embedFile("stand_in/StandInSans-Regular.ttf"),
        @embedFile("stand_in/StandInSans-Bold.ttf"),
        @embedFile("stand_in/StandInSans-Italic.ttf"),
        @embedFile("stand_in/StandInSans-BoldItalic.ttf"),
    },
    .{
        @embedFile("stand_in/StandInSerif-Regular.ttf"),
        @embedFile("stand_in/StandInSerif-Bold.ttf"),
        @embedFile("stand_in/StandInSerif-Italic.ttf"),
        @embedFile("stand_in/StandInSerif-BoldItalic.ttf"),
    },
    .{
        @embedFile("stand_in/StandInMono-Regular.ttf"),
        @embedFile("stand_in/StandInMono-Bold.ttf"),
        @embedFile("stand_in/StandInMono-Italic.ttf"),
        @embedFile("stand_in/StandInMono-BoldItalic.ttf"),
    },
};

/// Every face, read as the program is built: the files are noface's own, so each one
/// reads, or the build fails.
pub const faces: [3][4]truetype.Info = read: {
    @setEvalBranchQuota(1 << 20);
    var read: [3][4]truetype.Info = undefined;
    for (files, &read) |family_files, *family_faces| {
        for (family_files, family_faces) |data, *face_read| {
            face_read.* = truetype.init(data) orelse @compileError("a stand-in face won't read");
        }
    }
    break :read read;
};

/// The face for `family` in `style`.
pub fn face(family: Family, style: Style) *const truetype.Info {
    const index = @as(u32, @intFromBool(style.bold)) | @as(u32, @intFromBool(style.italic)) << 1;
    assert(index < 4);
    const chosen = &faces[@backingInt(family)][index];
    assert(chosen.index_map != 0); // Each has a Unicode map, its characters found by it
    return chosen;
}

/// What a font says of itself, that a face is chosen by: its name (`/BaseFont`, its
/// subset tag left on or off), and its descriptor's flags, weight and slant (9.8.2),
/// those it doesn't give 0.
pub const Described = struct {
    name: []const u8,
    flags: u32 = 0,
    weight: f32 = 0,
    italic_angle: f32 = 0,
};

/// The descriptor's flags (9.8.2, table 123), each its bit's value.
const flag_fixed_pitch = 1 << 0;
const flag_serif = 1 << 1;
const flag_italic = 1 << 6;
const flag_force_bold = 1 << 18;
/// The lightest weight that's bold (9.8.1, `/FontWeight`: 700 bold, 400 normal), and
/// semibold's, 600, with it.
const weight_bold_min = 600;

/// The face for the font `described`: monospaced for a fixed-pitch font or a Courier,
/// serif for a serif font, a Times or Symbol (the standard ones, 9.6.2.2, whose fonts
/// may come with no descriptor at all), else sans; bold and italic as its flags,
/// weight and slant say, or its name does (`Helvetica-BoldOblique`, `Arial,Bold`:
/// 9.6.2.2 and 9.6.3).
pub fn choose(described: Described) *const truetype.Info {
    const name = described.name;
    const flags = described.flags;
    var family: Family = .sans;
    if (flags & flag_serif != 0 or named(name, &serif_names)) family = .serif;
    if (flags & flag_fixed_pitch != 0 or named(name, &mono_names)) family = .mono;
    const style: Style = .{
        .bold = flags & flag_force_bold != 0 or described.weight >= weight_bold_min or
            named(name, &bold_names),
        .italic = flags & flag_italic != 0 or described.italic_angle != 0 or
            named(name, &italic_names),
    };
    const chosen = face(family, style);
    assert(chosen.glyph_count > 0);
    return chosen;
}

/// The parts of a font's name that say what it is: the standard fonts' own (9.6.2.2)
/// and their usual stand-ins' (Courier New, Times New Roman).
const mono_names = [_][]const u8{ "Courier", "Mono" };
const serif_names = [_][]const u8{ "Times", "Symbol" };
const bold_names = [_][]const u8{ "Bold", "Black", "Heavy", "Semibold", "Demi" };
const italic_names = [_][]const u8{ "Italic", "Oblique" };

/// Whether `name` holds any of `parts`.
fn named(name: []const u8, parts: []const []const u8) bool {
    assert(parts.len > 0);
    for (parts) |part| {
        assert(part.len > 0);
        if (std.mem.indexOf(u8, name, part) != null) return true;
    }
    return false;
}

test "a face is chosen by the standard fonts' names, with no descriptor" {
    try std.testing.expectEqual(face(.serif, .{ .bold = false, .italic = false }), choose(.{
        .name = "Times-Roman",
    }));
    try std.testing.expectEqual(face(.sans, .{ .bold = true, .italic = true }), choose(.{
        .name = "Helvetica-BoldOblique",
    }));
    try std.testing.expectEqual(face(.mono, .{ .bold = false, .italic = true }), choose(.{
        .name = "Courier-Oblique",
    }));
    try std.testing.expectEqual(face(.sans, .{ .bold = true, .italic = false }), choose(.{
        .name = "ABCDEF+Arial,Bold",
    }));
}

test "a face is chosen by a descriptor's flags, weight and slant" {
    const serif_italic = choose(.{ .name = "Minion", .flags = flag_serif | flag_italic });
    try std.testing.expectEqual(face(.serif, .{ .bold = false, .italic = true }), serif_italic);
    const heavy = choose(.{ .name = "Gill", .weight = 700, .italic_angle = -12 });
    try std.testing.expectEqual(face(.sans, .{ .bold = true, .italic = true }), heavy);
    const fixed = choose(.{ .name = "Letter", .flags = flag_fixed_pitch | flag_force_bold });
    try std.testing.expectEqual(face(.mono, .{ .bold = true, .italic = false }), fixed);
}

test "every face draws the Latin, Greek and Cyrillic text it stands in for" {
    for (faces) |family_faces| {
        for (&family_faces) |*each| {
            for ([_]u21{ 'A', 'z', 0xE9, 0x20AC, 0x3B1, 0x416, 0x2264 }) |char| {
                try std.testing.expect(truetype.glyph_index(each, char) != 0);
            }
        }
    }
}
