//! The devices noface knows, and for each the facts every layout is worked out from:
//! its screen's size and how densely its pixels sit, its memory, its lights and its
//! own typefaces. What drives a screen (its display driver and refresh modes) is its
//! family's to know; these are plain facts any folder may read. The interface's sizes
//! are pixels at 300 to the inch, the density of every device noface lays out for
//! (style.zig, which checks it); turning millimetres and points into a screen's pixels
//! is here for when a device of another density joins them.
const std = @import("std");
const assert = std.debug.assert;
/// Which device this build is laid out for (`zig build -Dlayout=<model>`).
const layout = @import("layout");
const models = @import("models.zig");

/// The devices noface knows the screens of, declared where build.zig reads them too.
pub const Model = models.Model;

/// The device this build is laid out for, and so the one it runs on: the Paperwhite,
/// unless the build asks for another. The others are known so `zig build layouts` can
/// lay every screen out for each and check it fits.
pub const target: Model = std.meta.stringToEnum(Model, layout.model) orelse
    @compileError("-Dlayout names no model in device.Model");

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

/// What the device is called where room is short (the quick panel's header).
pub fn short_name(model: Model) []const u8 {
    const result = switch (model) {
        .paperwhite_12 => "Kindle Paperwhite",
        .basic_11, .basic_10 => "Kindle",
        .scribe => "Kindle Scribe",
        .pretend_reader => "Pretend",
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
        .pretend_reader => "Pretend reader",
    };
    assert(result.len > 0);
    assert(result.len <= name_bytes_max);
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
        // About 6.4 inches at 300 to the inch: a size no e-reader is known to have, so
        // the tests' second family is told by it and never stands in the way of a real one
        .pretend_reader => .{ .width_px = 1152, .height_px = 1536, .dpi = 300 },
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
        // As much as a Kindle, so the tests' second family runs within a device's
        .pretend_reader => 480 << 20,
    };
    assert(bytes > 0);
    assert(bytes < 1 << 32); // A 32-bit device's, every one noface knows
    return bytes;
}

/// How many cores a model's processor has: past one, work is done beside the event
/// loop on another (sys/worker.zig). A model not read yet is taken to have one, so its
/// work is done in turn, as on any single-core device; the pretend reader too, so the
/// tests' second family runs that way.
pub fn cores(model: Model) u32 {
    const result: u32 = switch (model) {
        // Read off one (/proc/cpuinfo, /sys/devices/system/cpu/online): two
        .paperwhite_12 => 2,
        .basic_11, .scribe, .basic_10, .pretend_reader => 1,
    };
    assert(result > 0);
    assert(result <= cores_max);
    return result;
}

/// The most cores a model is said to have.
const cores_max = 8;

/// The longest a model may take to draw one page of a PDF: past it the rest of the
/// page is passed over (render/page_work.zig `page_work_max`), so a page made to be slow
/// shows what it drew by then instead of holding the reader.
pub fn page_draw_ms_max(model: Model) u32 {
    const ms: u32 = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10, .pretend_reader => 2000,
    };
    assert(ms > 0);
    return ms;
}

/// How long a model's panel takes to refresh: the quickest refresh it does, and the
/// longest a full one takes.
pub const Refreshes = struct { quickest_ms: u32, full_ms_max: u32 };

/// A model's refresh times, measured on the Paperwhite (12th generation) with the
/// panel's own waveforms (docs/TIGER_STYLE.md, "Sketch first"): the quickest, A2 on a
/// text box, about 100 ms; a full refresh, GC16 with its flash, about 450 ms at room
/// temperature, taken at twice that, as the driver picks longer waveforms in the cold.
/// Every Kindle noface knows has an e-ink panel of that class; the pretend reader, which
/// never ships, is taken as one.
pub fn refreshes(model: Model) Refreshes {
    const result: Refreshes = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10, .pretend_reader => .{
            .quickest_ms = 100,
            .full_ms_max = 900,
        },
    };
    assert(result.quickest_ms > 0);
    assert(result.quickest_ms < result.full_ms_max);
    return result;
}

/// The work a model's processor does drawing a page in a millisecond, in the pieces a
/// page's budget counts (gfx/work_budget.zig `Budget`: about a pixel blended), at the
/// slowest: measured on the Paperwhite (12th generation) drawing pages made to be slow
/// each a different way, the slowest a page of shapes as large as it blended with what's
/// under them, 17.5 thousand a millisecond, taken a little lower to leave room. Every
/// Kindle noface knows has a processor of that class; the pretend reader, which never
/// ships, is taken as one.
pub fn draw_work_per_ms(model: Model) u32 {
    const work: u32 = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10, .pretend_reader => 16_000,
    };
    assert(work > 0);
    return work;
}

/// The most work one page of a PDF may take, drawn or its text read: the longest a page
/// may take (`page_draw_ms_max`) at the work the processor does in a millisecond
/// (`draw_work_per_ms`). Each walks the page's content through one walk, which charges
/// what it reads to it (pdf/walk.zig), and drawing charges what it draws besides
/// (render/page_work.zig `page_work_max`): past it, the rest of the page is passed over.
pub fn page_work_max(model: Model) u64 {
    const work = @as(u64, page_draw_ms_max(model)) * draw_work_per_ms(model);
    assert(work >= page_draw_ms_max(model));
    return work;
}

/// A model's touch panel and power button, as files, for when looking for them by
/// what they report finds none.
pub const InputFallback = struct { touch: [:0]const u8, power: [:0]const u8 };

pub fn input_fallback(model: Model) InputFallback {
    const fallback: InputFallback = switch (model) {
        // The Paperwhite 12th gen's: no Kindle has needed them yet
        .paperwhite_12, .basic_11, .scribe, .basic_10, .pretend_reader => .{
            .touch = "/dev/input/event1",
            .power = "/dev/input/event0",
        },
    };
    assert(!std.mem.eql(u8, fallback.touch, fallback.power)); // Two devices
    assert(fallback.touch[0] == '/'); // A device's own file, never relative
    return fallback;
}

/// How a model's touch panel lies against its screen held upright: whether the panel's
/// axes are the screen's swapped (its x along the screen's height), and whether each of
/// the screen's axes, once swapped, runs the panel's other way. A panel's events are
/// turned into screen pixels by it (input/gestures.zig `screen_point`).
pub const TouchAxes = struct { swap_xy: bool, mirror_x: bool, mirror_y: bool };

// Assertions: a model's fact, each of whose values is a way a panel may lie
pub fn touch_axes(model: Model) TouchAxes {
    const axes: TouchAxes = switch (model) {
        // Every Kindle's panel lies as its screen does; the pretend reader's as a
        // Kindle's (each other way is tested in input/gestures.zig)
        .paperwhite_12, .basic_11, .scribe, .basic_10, .pretend_reader => .{
            .swap_xy = false,
            .mirror_x = false,
            .mirror_y = false,
        },
    };
    return axes;
}

/// The highest level each of a model's lights is set to: a warmth of 0 for a model
/// with no warm light, whose warmth row isn't shown.
pub const LightLevels = struct { brightness_max: u32, warmth_max: u32 };

pub fn light_levels(model: Model) LightLevels {
    const levels: LightLevels = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10 => .{
            .brightness_max = 24,
            .warmth_max = 24,
        },
        // No warm light, so a model without one is laid out and tested
        .pretend_reader => .{ .brightness_max = 24, .warmth_max = 0 },
    };
    assert(levels.brightness_max > 0);
    assert(levels.warmth_max <= levels.brightness_max);
    return levels;
}

/// The typefaces a model has of its own, by name, in the order its family's fonts list
/// their files: the reader chooses among them, then among their own.
pub fn typeface_names(model: Model) []const []const u8 {
    const names: []const []const u8 = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10 => &kindle_typefaces,
        // Three, so the typeface grid is laid out and tested for a count not a Kindle's
        .pretend_reader => &.{ "Go", "Go Cubic", "Go Kern" },
    };
    assert(names.len > 0);
    assert(names.len <= typefaces_max);
    return names;
}

/// Every Kindle's own typefaces.
const kindle_typefaces = [_][]const u8{ "Ember", "Bookerly", "Baskerville", "Serif" };
/// The most typefaces of its own a model may have.
const typefaces_max = 8;
/// The longest name a model is given.
const name_bytes_max = 64;

/// The device this build runs on, if its display driver reports that screen's size;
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
