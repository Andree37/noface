//! Finding the input devices at startup, never assuming one model's: the touch
//! panel and the power button, from what Linux says about each. Devices name and number
//! these differently from model to model.
const std = @import("std");
const assert = std.debug.assert;
const evdev = @import("evdev.zig");
const sysfs = @import("sysfs.zig");

/// A kernel `long`, the width of each word of a capability mask.
const MaskWord = c_ulong;
/// The most bits a mask has: the key mask's, the longest (KEY_CNT).
const mask_bits_max = 768;
/// The input devices looked at: event0 to event15.
const inputs_max = 16;

comptime {
    assert(evdev.abs_mt_x < mask_bits_max);
    assert(evdev.key_power < mask_bits_max);
    assert(inputs_max <= std.math.maxInt(u8));
}

/// Whether bit `bit` is set in a sysfs capability mask: hex words separated by spaces,
/// the most significant first, each as wide as a kernel `long`.
pub fn has_bit(mask: []const u8, bit: u32) bool {
    const word_bits = @bitSizeOf(MaskWord);
    assert(bit < mask_bits_max);
    const index_from_end = bit / word_bits;
    var words = std.mem.splitBackwardsAny(u8, std.mem.trim(u8, mask, " \n"), " \n");
    var seen: u32 = 0;
    while (words.next()) |word| {
        if (word.len == 0) continue;
        if (seen == index_from_end) {
            const value = std.fmt.parseInt(MaskWord, word, 16) catch return false;
            return (value >> @intCast(bit % word_bits)) & 1 == 1;
        }
        seen += 1;
    }
    assert(seen <= index_from_end);
    return false;
}

/// Which kind of input device eventN is, by what it reports: a touch panel multitouch
/// positions, a power button the power key, but not every key, nor by a name in `ignored`.
fn classify(
    name: []const u8,
    abs: []const u8,
    keys: []const u8,
    ignored: []const []const u8,
) enum { touch, power, other } {
    if (has_bit(abs, evdev.abs_mt_x)) return .touch;
    if (!has_bit(keys, evdev.key_power)) return .other;
    var all_bits = true;
    var words = std.mem.tokenizeAny(u8, keys, " \n");
    while (words.next()) |word| all_bits = all_bits and std.mem.allEqual(u8, word, 'f');
    if (all_bits) return .other;
    for (ignored) |part| {
        if (std.mem.indexOf(u8, name, part) != null) return .other;
    }
    return .power;
}

pub const Found = struct { touch: ?u8 = null, power: ?u8 = null };

/// The event numbers of the touch panel and the power button, passing over devices whose
/// names have any of `ignored` in them.
pub fn find_inputs(ignored: []const []const u8) Found {
    var found = Found{};
    for (0..inputs_max) |number| {
        var name_buffer: [96]u8 = undefined;
        var abs_buffer: [128]u8 = undefined;
        var key_buffer: [512]u8 = undefined;
        const name = sysfs.read("/sys/class/input/event{d}/device/name", .{number}, &name_buffer);
        if (name.len == 0) continue;
        const abs_format = "/sys/class/input/event{d}/device/capabilities/abs";
        const key_format = "/sys/class/input/event{d}/device/capabilities/key";
        const abs = sysfs.read(abs_format, .{number}, &abs_buffer);
        const keys = sysfs.read(key_format, .{number}, &key_buffer);
        switch (classify(name, abs, keys, ignored)) {
            .touch => if (found.touch == null) {
                found.touch = @intCast(number);
            },
            .power => if (found.power == null) {
                found.power = @intCast(number);
            },
            .other => {},
        }
    }
    if (found.touch) |touch_number| {
        if (found.power) |power_number| assert(touch_number != power_number);
    }
    return found;
}

/// The device file of each input looked at.
const input_paths: [inputs_max][:0]const u8 = all: {
    var all: [inputs_max][:0]const u8 = undefined;
    for (&all, 0..) |*path, number| {
        path.* = std.fmt.comptimePrint("/dev/input/event{d}", .{number});
    }
    break :all all;
};

/// The device file of input `number`, as `find_inputs` found it, or `fallback` for none.
pub fn input_path(number: ?u8, fallback: [:0]const u8) [:0]const u8 {
    assert(fallback.len > 0);
    return input_paths[number orelse return fallback];
}

test "an input's device file is named by its number" {
    try std.testing.expectEqualStrings("/dev/input/event0", input_path(0, "/none"));
    const last = inputs_max - 1;
    try std.testing.expectEqualStrings("/dev/input/event15", input_path(last, "/none"));
    try std.testing.expectEqualStrings("/none", input_path(null, "/none"));
}

/// The masks a touch panel and a power button have been seen to report.
const seen_touch_abs = if (@bitSizeOf(MaskWord) == 32) "2618000 0" else "261800000000000";
const seen_power_keys = if (@bitSizeOf(MaskWord) == 32) "100000 0 0 0" else "10000000000000 0";

test "capability masks read from the right word" {
    try std.testing.expect(has_bit(seen_touch_abs, evdev.abs_mt_x));
    try std.testing.expect(!has_bit(seen_touch_abs, 0));
    try std.testing.expect(has_bit(seen_power_keys, evdev.key_power));
}

test "a mask of any length, with a key set in its first word, is read from its end" {
    const long = if (@bitSizeOf(MaskWord) == 32)
        "1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 100000 0 0 0"
    else
        "1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 10000000000000 0";
    try std.testing.expect(has_bit(long, evdev.key_power));
    try std.testing.expect(!has_bit(long, evdev.key_power + 1));
}

test "the touch panel, the power button, and a device that claims every key" {
    const every_key = "ffffffff ffffffff ffffffff ffffffff";
    const touch_keys = "400 0 0 0 0 0 0 0 0 0 0";
    try std.testing.expectEqual(.touch, classify("fts_ts", seen_touch_abs, touch_keys, &.{}));
    try std.testing.expectEqual(.power, classify("bd71828-pwrkey", "0", seen_power_keys, &.{}));
    try std.testing.expectEqual(.other, classify("kindle-input-pt", "0", every_key, &.{}));
}

test "a device the device's own software names is never the power button" {
    const name = "some-input-pt";
    try std.testing.expectEqual(.power, classify(name, "0", seen_power_keys, &.{}));
    try std.testing.expectEqual(.other, classify(name, "0", seen_power_keys, &.{"input-pt"}));
}
