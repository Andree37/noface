//! The devices noface knows, and for each the plain facts every layout is worked out from,
//! any folder may read: its screen's size and how densely its pixels sit, its memory, its
//! lights and its own typefaces. What drives a screen is its family's to know.
const std = @import("std");
const assert = std.debug.assert;
/// Which device this build is laid out for (`zig build -Dlayout=<model>`).
const layout = @import("layout");
const models = @import("models.zig");

/// The devices noface knows the screens of, declared where build.zig reads them too.
pub const Model = models.Model;

/// The device this build is laid out for, and so the one it runs on: the Paperwhite, or the
/// one the build asks for (`zig build layouts` lays out each).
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
        .paperwhite_12 => .{ .width_px = 1272, .height_px = 1696, .dpi = 300 },
        .basic_11 => .{ .width_px = 1072, .height_px = 1448, .dpi = 300 },
        .scribe => .{ .width_px = 1860, .height_px = 2480, .dpi = 300 },
        .basic_10 => .{ .width_px = 600, .height_px = 800, .dpi = 167 },
        .pretend_reader => .{ .width_px = 1152, .height_px = 1536, .dpi = 300 },
    };
    assert(s.width_px < s.height_px);
    assert(s.dpi > 0);
    return s;
}

/// What each Kindle has free beside Amazon's services, about 480 MB.
const kindle_bytes_free: u64 = 480 << 20;

/// The most memory noface may take on a model: what it has free beside the device's own
/// software. Every region noface uses at once fits in it (setup.zig).
pub fn bytes_free_max(model: Model) u64 {
    const bytes: u64 = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10 => kindle_bytes_free,
        .pretend_reader => kindle_bytes_free,
    };
    assert(bytes > 0);
    const address_space_32_bit = 1 << 32;
    assert(bytes < address_space_32_bit);
    return bytes;
}

/// How many cores a model's processor has, as read off one (/proc/cpuinfo): past one, work is
/// done beside the event loop on another (sys/worker.zig). One for a model not read yet.
pub fn cores(model: Model) u32 {
    const result: u32 = switch (model) {
        .paperwhite_12 => 2,
        .basic_11, .scribe, .basic_10, .pretend_reader => 1,
    };
    assert(result > 0);
    assert(result <= cores_max);
    return result;
}

/// The most cores a model is said to have.
const cores_max = 8;

/// The longest a model may take to draw one page of a PDF, the rest of which is then passed
/// over (render/page_work.zig `page_work_max`).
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

/// The Paperwhite's (12th generation) refresh times, measured with the panel's own
/// waveforms: A2 on a text box, and GC16 with its flash at room temperature.
const paperwhite_12_a2_ms = 100;
const paperwhite_12_gc16_ms = 450;
/// How many times longer a full refresh may take in the cold, whose waveforms are longer.
const cold_longer = 2;

/// A model's refresh times: the Paperwhite's for every one, their panels being of its class.
pub fn refreshes(model: Model) Refreshes {
    const result: Refreshes = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10, .pretend_reader => .{
            .quickest_ms = paperwhite_12_a2_ms,
            .full_ms_max = cold_longer * paperwhite_12_gc16_ms,
        },
    };
    assert(result.quickest_ms > 0);
    assert(result.quickest_ms < result.full_ms_max);
    return result;
}

/// The work a model's processor does drawing a page in a millisecond, in pieces of a
/// nanosecond of the Paperwhite's (12th generation), the class of every one's processor.
pub fn draw_work_per_ms(model: Model) u32 {
    const work: u32 = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10, .pretend_reader => std.time.ns_per_ms,
    };
    assert(work > 0);
    return work;
}

/// The most work one page of a PDF may take, drawn or its text read (gfx/work_budget.zig
/// `Budget`), past which the rest of it is passed over.
pub fn page_work_max(model: Model) u64 {
    const work = @as(u64, page_draw_ms_max(model)) * draw_work_per_ms(model);
    assert(work >= page_draw_ms_max(model));
    return work;
}

/// A model's touch panel and power button, as files, for when what they report finds none:
/// the Paperwhite's (12th generation) for every one, never needed yet.
pub const InputFallback = struct { touch: [:0]const u8, power: [:0]const u8 };

pub fn input_fallback(model: Model) InputFallback {
    const fallback: InputFallback = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10, .pretend_reader => .{
            .touch = "/dev/input/event1",
            .power = "/dev/input/event0",
        },
    };
    assert(!std.mem.eql(u8, fallback.touch, fallback.power));
    assert(fallback.touch[0] == '/');
    return fallback;
}

/// How a model's touch panel lies against its screen held upright: whether its axes are the
/// screen's swapped, and whether each of the screen's, once swapped, runs the other way.
pub const TouchAxes = struct { swap_xy: bool, mirror_x: bool, mirror_y: bool };

/// Each model's panel as it lies: a Kindle's as its screen does.
pub fn touch_axes(model: Model) TouchAxes {
    const axes: TouchAxes = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10, .pretend_reader => .{
            .swap_xy = false,
            .mirror_x = false,
            .mirror_y = false,
        },
    };
    return axes;
}

/// The highest level each of a model's lights is set to: a warmth of 0 for a model with no
/// warm light, as the pretend reader, whose warmth row isn't shown.
pub const LightLevels = struct { brightness_max: u32, warmth_max: u32 };

pub fn light_levels(model: Model) LightLevels {
    const levels: LightLevels = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10 => .{
            .brightness_max = 24,
            .warmth_max = 24,
        },
        .pretend_reader => .{ .brightness_max = 24, .warmth_max = 0 },
    };
    assert(levels.brightness_max > 0);
    assert(levels.warmth_max <= levels.brightness_max);
    return levels;
}

/// The typefaces a model has of its own, by name, in the order its family's fonts list their
/// files: a count of their own for the pretend reader, for the tests to lay out.
pub fn typeface_names(model: Model) []const []const u8 {
    const names: []const []const u8 = switch (model) {
        .paperwhite_12, .basic_11, .scribe, .basic_10 => &kindle_typefaces,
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
    assert(s.width_px < s.height_px);
    if (s.width_px == width_px and s.height_px == height_px) return target;
    return null;
}

test "each screen's diagonal is its device's, in inches" {
    const inches = std.enums.EnumArray(Model, f32).init(.{
        .paperwhite_12 = 7.1,
        .basic_11 = 6.0,
        .scribe = 10.3,
        .basic_10 = 6.0,
        .pretend_reader = 6.4,
    });
    for (std.enums.values(Model)) |model| {
        const s = screen(model);
        const width: f32 = @floatFromInt(s.width_px);
        const height: f32 = @floatFromInt(s.height_px);
        const diagonal = std.math.hypot(width, height) / @as(f32, @floatFromInt(s.dpi));
        try std.testing.expectApproxEqAbs(inches.get(model), diagonal, 0.05);
    }
}

test "the pretend reader's screen is no other model's, so it stands in no real one's way" {
    const pretend = screen(.pretend_reader);
    for (std.enums.values(Model)) |model| {
        if (model == .pretend_reader) continue;
        try std.testing.expect(!std.meta.eql(pretend, screen(model)));
    }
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
    const on_its_side = with_screen(s.height_px, s.width_px);
    try std.testing.expectEqual(@as(?Model, null), on_its_side);
}

test "physical sizes turn into a screen's pixels by its density" {
    const s = screen(.paperwhite_12);
    const inch_mm = 25.4;
    const inch_pt = 72;
    try std.testing.expectEqual(s.dpi, s.px_from_mm(inch_mm));
    try std.testing.expectEqual(s.dpi, s.px_from_pt(inch_pt));
    try std.testing.expectEqual(@as(u32, 0), s.px_from_mm(0));
    const fingertip_mm = 8.5;
    try std.testing.expectEqual(@as(u32, 100), s.px_from_mm(fingertip_mm));
}
