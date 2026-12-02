//! The reader's chosen settings: text size, spacing, margins, typeface and toggles,
//! and how they're saved.
const std = @import("std");
const assert = std.debug.assert;
const line_of = @import("../text/line.zig").of;
const device = @import("device.zig");
const check = @import("../base/check.zig");

/// The device's typefaces, by name (device.zig `typeface_names`). Its family's
/// system fonts have their files, in the same order (src/font_files.zig).
pub const builtin_families = device.typeface_names(device.target)[0..builtin_count].*;
const builtin_count = device.typeface_names(device.target).len;
/// The typefaces offered: the device's, then the reader's own from the device's fonts
/// folder, as many as are there, found at start (src/font_files.zig).
pub const Families = struct {
    names: []const []const u8 = &builtin_families,

    /// Offers `all`: the device's typefaces, then the reader's own, each name once.
    /// `all` must stay as long as it's offered.
    pub fn offer(all: []const []const u8) Families {
        assert(all.len >= builtin_families.len);
        for (builtin_families, all[0..builtin_families.len]) |builtin, name| {
            assert(std.mem.eql(u8, builtin, name));
        }
        const f: Families = .{ .names = all };
        // Each name fits a setting, so whichever is chosen is kept whole
        for (all) |name| assert(name.len <= family_bytes_max);
        // Each name once, so a name picks one typeface
        for (all, 0..) |name, i| assert(f.named(name).? == i);
        return f;
    }

    pub fn count(f: Families) u32 {
        assert(f.names.len >= builtin_families.len);
        assert(f.names.len <= std.math.maxInt(u32));
        return @intCast(f.names.len);
    }

    /// The place of the typeface named `name`, if it's on offer.
    pub fn named(f: Families, name: []const u8) ?u32 {
        assert(f.names.len >= builtin_families.len);
        for (f.names, 0..) |offered, i| {
            if (std.mem.eql(u8, offered, name)) return @intCast(i);
        }
        return null;
    }
};

/// The reading text's sizes, smallest to largest, in points and so in the screen's
/// pixels by its density: the same printed size on every Kindle.
pub const sizes = in_pixels(f32, .{ 8.75, 9.5, 11, 12.5, 14, 15.75 });

pub const spacings = [_]f32{ 1.2, 1.35, 1.5, 1.7 };

/// The page's margins, narrowest to widest, in points, as the sizes are.
pub const margins = in_pixels(i32, .{ 14.5, 24, 36, 50.5 });

/// `points`, each in the screen's pixels: the Kindle this build is laid out for.
fn in_pixels(comptime T: type, comptime points: anytype) [points.len]T {
    const screen = device.screen(device.target);
    var result: [points.len]T = undefined;
    inline for (points, &result) |p, *r| {
        const px = screen.px_from_pt(p);
        r.* = if (T == f32) @floatFromInt(px) else @intCast(px);
    }
    return result;
}

/// Settings that don't move where pages break. Every other one does: the saved page
/// breaks are keyed by all the rest (screens/reader/page_store.zig), so a new setting
/// counts unless it's added here.
pub const not_layout = [_][]const u8{
    "clock",
    "refresh",
    "time_left",
    "autostart",
    "offer_dictionary",
    "lock_picture",
};

/// Whether a field of Settings changes where pages break.
pub fn moves_breaks(comptime field: []const u8) bool {
    comptime assert(@hasField(Settings, field));
    inline for (not_layout) |name| {
        if (comptime std.mem.eql(u8, name, field)) return false;
    }
    return true;
}

/// The longest typeface name a font file's name can give: 255 characters of up to
/// three bytes each, as a FAT folder holds them.
pub const family_bytes_max = 255 * 3;

/// A typeface, by its name: the setting keeps the name, so it means the same typeface
/// whatever fonts are found at a start, and one whose file is gone for a while is
/// chosen again when it's back.
pub const Family = struct {
    bytes: [family_bytes_max]u8 = @splat(0), // Past `len`, zeros: equal names, equal families
    len: u16 = 0,

    /// `text` as a family; null when it's longer than any font file's name gives.
    pub fn of(text: []const u8) ?Family {
        if (text.len == 0 or text.len > family_bytes_max) return null;
        var f: Family = .{ .len = @intCast(text.len) };
        @memcpy(f.bytes[0..text.len], text);
        assert(std.mem.eql(u8, f.name(), text));
        return f;
    }

    pub fn name(f: *const Family) []const u8 {
        assert(f.len > 0); // Every family is made by `of`, from a name
        return f.bytes[0..f.len];
    }

    /// Its place among the typefaces on offer, which is the one drawn; the first while
    /// its file is gone.
    pub fn index(f: *const Family, families: Families) u32 {
        const found = families.named(f.name()) orelse 0;
        assert(found < families.names.len);
        return found;
    }
};

/// With `refresh` on, every this many pages is shown with a flash, clearing the panel's
/// ghosting.
pub const clean_every_pages = 20;

pub const Settings = struct {
    size: u32 = 2,
    spacing: u32 = 1,
    font: Family = Family.of(builtin_families[0]).?,
    margin: u32 = 1,
    bold: bool = false,
    left_align: bool = false,
    clock: bool = true,
    refresh: bool = false, // A clean refresh every `clean_every_pages` pages
    time_left: bool = true,
    /// Open noface when the device starts: the launcher reads it (launcher/boot_guard.zig).
    autostart: bool = false,
    bold_starts: bool = false, // The first half of each word's letters in bold
    /// Ask to download a missing dictionary; "Not now" stops it.
    offer_dictionary: bool = true,
    /// The reader's own picture when locked, instead of the book's cover.
    lock_picture: bool = false,

    pub fn px(s: *const Settings) f32 {
        s.check_steps();
        return sizes[s.size];
    }

    pub fn line_height(s: *const Settings) i32 {
        s.check_steps();
        const height: i32 = @intFromFloat(sizes[s.size] * spacings[s.spacing]);
        // Every spacing is more than single: a line is taller than its text.
        assert(height >= @as(i32, @intFromFloat(sizes[s.size])));
        return height;
    }

    /// Parsing clamps every value, so an index out of range is a bug of ours.
    fn check_steps(s: *const Settings) void {
        check.that(s.size < sizes.len, "the text size is one of its steps");
        check.that(s.spacing < spacings.len, "the spacing is one of its steps");
        check.that(s.margin < margins.len, "the margin is one of its steps");
        check.that(s.font.len > 0, "a typeface is named");
    }

    /// The chosen typeface's place among those on offer: see `Family.index`.
    pub fn family_index(s: *const Settings, families: Families) u32 {
        return s.font.index(families);
    }
};

/// The settings file: one "name value" per line, for example "font Bookerly" or
/// "bold off". Lines it doesn't know are skipped, and every value is checked.
/// How each setting is written in the settings file, in the file's order. `inverted`
/// keeps a name from before the setting's meaning flipped ("justify" is !left_align).
const Saved = struct { name: []const u8, field: []const u8, inverted: bool = false };
const saved = [_]Saved{
    .{ .name = "size", .field = "size" },
    .{ .name = "spacing", .field = "spacing" },
    .{ .name = "margins", .field = "margin" },
    .{ .name = "font", .field = "font" },
    .{ .name = "bold", .field = "bold" },
    .{ .name = "justify", .field = "left_align", .inverted = true },
    .{ .name = "clock", .field = "clock" },
    .{ .name = "refresh", .field = "refresh" },
    .{ .name = "time-left", .field = "time_left" },
    .{ .name = "autostart", .field = "autostart" },
    .{ .name = "lock-picture", .field = "lock_picture" },
    .{ .name = "bold-starts", .field = "bold_starts" },
    .{ .name = "offer-dictionary", .field = "offer_dictionary" },
};

comptime {
    // The defaults are steps on offer.
    const defaults: Settings = .{};
    assert(defaults.size < sizes.len);
    assert(defaults.spacing < spacings.len);
    assert(defaults.margin < margins.len);
    assert(std.mem.eql(u8, defaults.font.name(), builtin_families[0]));
    for (spacings) |spacing| assert(spacing > 1);
}

comptime {
    // Every setting is saved, so a new one can't be forgotten here
    for (@typeInfo(Settings).@"struct".field_names) |field| {
        for (saved) |f| {
            if (std.mem.eql(u8, f.field, field)) break;
        } else @compileError("settings: say how \"" ++ field ++ "\" is saved, in `saved`");
    }
}

/// How many steps a setting chosen from a list has.
fn steps_of(comptime field: []const u8) u32 {
    if (comptime std.mem.eql(u8, field, "size")) return sizes.len;
    if (comptime std.mem.eql(u8, field, "spacing")) return spacings.len;
    if (comptime std.mem.eql(u8, field, "margin")) return margins.len;
    @compileError("settings: how many steps has " ++ field);
}

pub fn parse(content: []const u8) Settings {
    var s = Settings{};
    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const name = words.next() orelse continue;
        const value = words.next() orelse continue;
        inline for (saved) |f| {
            if (std.mem.eql(u8, name, f.name)) {
                const now = &@field(s, f.field);
                if (comptime std.mem.eql(u8, f.field, "font")) {
                    // A name can have spaces ("Open Sans"): the rest of the line
                    const rest = std.mem.trim(u8, line[value.ptr - line.ptr ..], " ");
                    now.* = Family.of(rest) orelse now.*;
                } else switch (@TypeOf(now.*)) {
                    bool => now.* = is_on(value, now.* != f.inverted) != f.inverted,
                    u32 => now.* = step(value, steps_of(f.field), now.*),
                    else => @compileError("settings: how is " ++ f.field ++ " read"),
                }
            }
        }
    }
    // Every value read is checked, so all are steps on offer (see `check_steps`).
    assert(s.size < sizes.len);
    assert(s.spacing < spacings.len);
    assert(s.margin < margins.len);
    assert(s.font.len > 0);
    return s;
}

/// The longest the settings' file can be: every setting at its longest, a name of a
/// typeface of the most a family's name holds.
pub const file_bytes_max = longest: {
    var total = 0;
    for (saved) |f| {
        const T = @FieldType(Settings, f.field);
        const value_max = if (std.mem.eql(u8, f.field, "font"))
            family_bytes_max
        else switch (T) {
            bool => "off".len,
            u32 => std.fmt.count("{d}", .{std.math.maxInt(u32)}),
            else => @compileError("settings: how is " ++ f.field ++ " written"),
        };
        total += f.name.len + " ".len + value_max + "\n".len;
    }
    break :longest total;
};

/// Writes every saved setting, one a line, into `buf`: sized for the longest, so whole.
pub fn format(buf: *[file_bytes_max]u8, s: *const Settings) []const u8 {
    assert(s.font.len > 0);
    var w: std.Io.Writer = .fixed(buf);
    inline for (saved) |f| {
        const value = @field(s, f.field);
        var number: [std.fmt.count("{d}", .{std.math.maxInt(u32)})]u8 = undefined;
        const text: []const u8 = if (comptime std.mem.eql(u8, f.field, "font"))
            value.name()
        else switch (@TypeOf(value)) {
            bool => on_off(value != f.inverted),
            u32 => line_of(&number, "{d}", .{value}),
            else => @compileError("settings: how is " ++ f.field ++ " written"),
        };
        // Ignored: the buffer holds the longest settings there can be (`file_bytes_max`)
        w.print(f.name ++ " {s}\n", .{text}) catch unreachable;
    }
    assert(w.buffered().len > 0);
    return w.buffered();
}

fn step(value: []const u8, count: u32, fallback: u32) u32 {
    assert(count > 0);
    const n = std.fmt.parseInt(u32, value, 10) catch return fallback;
    const chosen = if (n < count) n else fallback;
    return chosen;
}

fn is_on(value: []const u8, fallback: bool) bool {
    if (std.mem.eql(u8, value, "on")) return true;
    if (std.mem.eql(u8, value, "off")) return false;
    return fallback;
}

fn on_off(on: bool) []const u8 {
    return if (on) "on" else "off";
}

test "settings survive being saved" {
    var buf: [file_bytes_max]u8 = undefined;
    // The device's last typeface: not the default, its first
    const last = builtin_families[builtin_families.len - 1];
    comptime assert(builtin_families.len > 1);
    const s = Settings{
        .size = 4,
        .spacing = 3,
        .font = Family.of(last).?,
        .margin = 3,
        .bold = true,
        .left_align = true,
        .clock = false,
        .refresh = true,
        .time_left = false,
        .autostart = true,
        .lock_picture = true,
        .bold_starts = true,
        .offer_dictionary = false,
    };
    try std.testing.expectEqual(s, parse(format(&buf, &s)));
    try std.testing.expectEqual(Settings{}, parse(format(&buf, &Settings{})));
    const line = std.fmt.comptimePrint("font {s}\n", .{last});
    try std.testing.expect(std.mem.indexOf(u8, format(&buf, &s), line) != null);
}

test "bad or unknown lines change nothing; a typeface not on offer is kept by name" {
    const s = parse("size 99\nbold maybe\ncolour red\nspacing 2\n");
    try std.testing.expectEqual(Settings{ .spacing = 2 }, s);
    const comic = parse("font Comic\n");
    try std.testing.expectEqualStrings("Comic", comic.font.name());
    // The first, meanwhile
    try std.testing.expectEqual(@as(u32, 0), comic.family_index(.{}));
}

test "defaults match the original reader" {
    // 11 point text, lines 1.35 times its size apart, on whichever screen
    const s = Settings{};
    try std.testing.expectEqual(in_pixels(f32, .{11})[0], s.px());
    try std.testing.expectEqual(@as(i32, @intFromFloat(s.px() * 1.35)), s.line_height());
}

test "the reader's own typefaces are offered after the device's, by name" {
    const builtin: Families = .{};
    for (builtin_families, 0..) |name, i| {
        try std.testing.expectEqual(@as(?u32, @intCast(i)), builtin.named(name));
    }
    try std.testing.expect(builtin.named("Open Sans") == null);
    // Many more than the two there once was room for
    var all: [builtin_families.len + 40][]const u8 = undefined;
    var names: [40][8]u8 = undefined;
    @memcpy(all[0..builtin_families.len], &builtin_families);
    for (all[builtin_families.len..], &names, 0..) |*name, *buffer, i| {
        name.* = try std.fmt.bufPrint(buffer, "Own {d}", .{i});
    }
    all[all.len - 1] = "Open Sans";
    const offered = Families.offer(&all);
    const s = parse("font Open Sans\n");
    try std.testing.expectEqual(all.len - 1, s.family_index(offered));
    var buf: [file_bytes_max]u8 = undefined;
    try std.testing.expectEqual(s.font, parse(format(&buf, &s)).font);
    const own_7 = parse("font Own 7\n").family_index(offered);
    try std.testing.expectEqual(builtin_families.len + 7, own_7);
    // Its file gone since: the first typeface, and its name kept for when it's back
    try std.testing.expectEqual(@as(u32, 0), s.family_index(builtin));
    try std.testing.expectEqualStrings("Open Sans", parse(format(&buf, &s)).font.name());
}

test "every name kept out of the page-break key is a setting" {
    inline for (not_layout) |name| try std.testing.expect(@hasField(Settings, name));
    try std.testing.expect(moves_breaks("size"));
    try std.testing.expect(moves_breaks("bold_starts"));
    try std.testing.expect(!moves_breaks("clock"));
}
