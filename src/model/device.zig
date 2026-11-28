//! The Kindles noface knows, and for each the facts about its screen that every layout
//! is worked out from: its size and how densely its pixels sit. What drives a screen
//! (its display driver and refresh modes) is kindle/'s to know; these are plain facts
//! any folder may read. The interface's sizes are pixels at 300 to the inch, the
//! density of every Kindle noface knows (style.zig, which checks it); turning
//! millimetres and points into a screen's pixels is here for when a Kindle of another
//! density joins them.
const std = @import("std");
const assert = std.debug.assert;
/// Which Kindle this build is laid out for (`zig build -Dlayout=<model>`).
const layout = @import("layout");
const models = @import("models.zig");

/// The Kindles noface knows the screens of, declared where build.zig reads them too.
pub const Model = models.Model;

/// The Kindle this build is laid out for, and so the one it runs on: the Paperwhite,
/// unless the build asks for another. The others are known so `zig build layouts` can
/// lay every screen out for each and check it fits.
pub const target: Model = std.meta.stringToEnum(Model, layout.model) orelse
    @compileError("-Dlayout names no Kindle in device.Model");

/// A screen's size in pixels, and its density in pixels to the inch.
pub const Screen = struct {
    width_px: u32,
    height_px: u32,
    dpi: u32,

    /// `mm` millimetres in this screen's pixels, to the nearest.
    pub fn px_from_mm(s: Screen, mm: f32) u32 {
        assert(mm >= 0);
        assert(s.dpi > 0);
        return @intFromFloat(@round(mm * @as(f32, @floatFromInt(s.dpi)) / mm_per_inch));
    }

    /// `pt` typographic points (a 72nd of an inch) in this screen's pixels.
    pub fn px_from_pt(s: Screen, pt: f32) u32 {
        assert(pt >= 0);
        assert(s.dpi > 0);
        return @intFromFloat(@round(pt * @as(f32, @floatFromInt(s.dpi)) / points_per_inch));
    }
};

const mm_per_inch = 25.4;
const points_per_inch = 72;

/// What the Kindle is called where room is short (the quick panel's header).
pub fn short_name(model: Model) []const u8 {
    const result = switch (model) {
        .paperwhite_12 => "Kindle Paperwhite",
        .basic_11, .basic_10 => "Kindle",
        .scribe => "Kindle Scribe",
    };
    assert(result.len > 0);
    // The start of its whole name
    assert(std.mem.startsWith(u8, name(model), result));
    return result;
}

/// A model's name, as a person would say it.
pub fn name(model: Model) []const u8 {
    const result = switch (model) {
        .paperwhite_12 => "Kindle Paperwhite (12th generation)",
        .basic_11 => "Kindle (11th generation)",
        .scribe => "Kindle Scribe",
        .basic_10 => "Kindle (10th generation)",
    };
    assert(result.len > 0);
    assert(std.mem.startsWith(u8, result, "Kindle")); // Every model noface knows
    return result;
}

/// A model's screen, as its maker built it.
pub fn screen(model: Model) Screen {
    const s: Screen = switch (model) {
        // About 7.1 inches across its diagonal at 300 pixels to the inch
        .paperwhite_12 => .{ .width_px = 1272, .height_px = 1696, .dpi = 300 },
        // About 6 inches at 300 to the inch
        .basic_11 => .{ .width_px = 1072, .height_px = 1448, .dpi = 300 },
        // About 10.2 inches at 300 to the inch
        .scribe => .{ .width_px = 1860, .height_px = 2480, .dpi = 300 },
        // About 6 inches at 167 to the inch
        .basic_10 => .{ .width_px = 600, .height_px = 800, .dpi = 167 },
    };
    assert(s.width_px < s.height_px); // Held upright
    assert(s.dpi > 0);
    return s;
}

/// The most memory noface may take on a model: what it has free beside the device's own
/// software. Every region noface uses at once fits in it (setup.zig).
pub fn bytes_free_max(model: Model) u64 {
    const bytes: u64 = switch (model) {
        // About 480 MB free beside Amazon's services, on each Kindle
        .paperwhite_12, .basic_11, .scribe, .basic_10 => 480 << 20,
    };
    assert(bytes > 0);
    assert(bytes < 1 << 32); // A 32-bit device's, every one noface knows
    return bytes;
}

/// A model's touch panel and power button, as files, for when looking for them by
/// what they report finds none.
pub const InputFallback = struct { touch: [:0]const u8, power: [:0]const u8 };

pub fn input_fallback(model: Model) InputFallback {
    const fallback: InputFallback = switch (model) {
        // The Paperwhite 12th gen's: no Kindle has needed them yet
        .paperwhite_12, .basic_11, .scribe, .basic_10 => .{
            .touch = "/dev/input/event1",
            .power = "/dev/input/event0",
        },
    };
    assert(!std.mem.eql(u8, fallback.touch, fallback.power)); // Two devices
    assert(fallback.touch[0] == '/'); // A device's own file, never relative
    return fallback;
}

/// The highest level each of a model's lights is set to.
pub const LightLevels = struct { brightness_max: u32, warmth_max: u32 };

pub fn light_levels(model: Model) LightLevels {
    const levels: LightLevels = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10 => .{
            .brightness_max = 24,
            .warmth_max = 24,
        },
    };
    assert(levels.brightness_max > 0);
    assert(levels.warmth_max > 0); // Every model's panel offers both sliders today
    return levels;
}

/// The Kindle this build runs on, if its display driver reports that screen's size;
/// null for any other, which this build isn't laid out for and doesn't start on.
pub fn with_screen(width_px: u32, height_px: u32) ?Model {
    const s = screen(target);
    assert(s.width_px < s.height_px); // Asked of a screen held upright
    if (s.width_px == width_px and s.height_px == height_px) return target;
    return null;
}

test "the screen this build is laid out for is told by its size, and no other" {
    const s = screen(target);
    try std.testing.expectEqual(@as(?Model, target), with_screen(s.width_px, s.height_px));
    for (std.enums.values(Model)) |model| {
        if (model == target) continue;
        const other = screen(model);
        const found = with_screen(other.width_px, other.height_px);
        try std.testing.expectEqual(@as(?Model, null), found);
    }
    try std.testing.expectEqual(@as(?Model, null), with_screen(1696, 1272)); // On its side
}

test "physical sizes turn into a screen's pixels by its density" {
    const s = screen(.paperwhite_12);
    try std.testing.expectEqual(@as(u32, 300), s.px_from_mm(25.4)); // An inch
    try std.testing.expectEqual(@as(u32, 300), s.px_from_pt(72));
    try std.testing.expectEqual(@as(u32, 0), s.px_from_mm(0));
    // A fingertip, about 8.5 mm: a hundred pixels on the Paperwhite
    try std.testing.expectEqual(@as(u32, 100), s.px_from_mm(8.5));
}
