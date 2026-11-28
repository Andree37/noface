//! Finding the input devices at startup instead of assuming one model's: the touch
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
    // Every bit asked about is inside the words a mask is read into
    assert(evdev.abs_mt_x < mask_bits_max);
    assert(evdev.key_power < mask_bits_max);
    // An event number is kept in a u8
    assert(inputs_max <= std.math.maxInt(u8));
}

/// Whether bit `bit` is set in a sysfs capability mask: hex words separated by spaces,
/// the most significant first, each as wide as a kernel `long`.
/// Counted from the end, where the least significant word is, so a mask of any length
/// reads right.
pub fn has_bit(mask: []const u8, bit: u32) bool {
    const word_bits = @bitSizeOf(MaskWord);
    assert(bit < mask_bits_max);
    const index = bit / word_bits; // Words from the end
    var words = std.mem.splitBackwardsAny(u8, std.mem.trim(u8, mask, " \n"), " \n");
    var seen: u32 = 0;
    // Each turn passes a word, so this ends with the mask
    while (words.next()) |word| {
        if (word.len == 0) continue; // Two spaces: no word between them
        if (seen == index) {
            const value = std.fmt.parseInt(MaskWord, word, 16) catch return false;
            return (value >> @intCast(bit % word_bits)) & 1 == 1;
        }
        seen += 1;
    }
    assert(seen <= index); // Fewer words than the one asked about: not set
    return false;
}

/// Which kind of input device eventN is: the touch panel reports multitouch positions,
/// a power button reports the power key. Virtual devices that claim every key, or that
/// the device's own software names in `ignored`, don't count as the button.
// Assertions: it reads the kernel's description of a device, which is outside data.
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
    // A device is given one kind only, so the two are never the same one
    if (found.touch) |touch_number| {
        if (found.power) |power_number| assert(touch_number != power_number);
    }
    return found;
}

/// Room for an input's device file: any u8's three digits, and the closing zero.
pub const InputPath = ["/dev/input/event".len + 3 + 1]u8;

/// The device file of input `number`, or `fallback` when none was found.
pub fn input_path(buffer: *InputPath, number: ?u8, fallback: [:0]const u8) [:0]const u8 {
    assert(fallback.len > 0);
    const found = number orelse return fallback;
    const format = "/dev/input/event{d}";
    // Ignored: `InputPath` holds the longest, so this never fails
    const path = std.fmt.bufPrintSentinel(buffer, format, .{found}, 0) catch unreachable;
    assert(std.mem.startsWith(u8, path, "/dev/input/event"));
    return path;
}

test "capability masks read from the right word" {
    // The PW12's touch panel (32-bit words) and power button
    const touch = if (@bitSizeOf(usize) == 32) "2618000 0" else "261800000000000";
    try std.testing.expect(has_bit(touch, evdev.abs_mt_x));
    try std.testing.expect(!has_bit(touch, 0));
    const pwr = if (@bitSizeOf(usize) == 32) "100000 0 0 0" else "10000000000000 0";
    try std.testing.expect(has_bit(pwr, evdev.key_power));
    // A mask longer than sixteen words (a 32-bit Kindle's key mask has 24), a key set
    // in its first: the power key is still read from its word from the end
    const long = if (@bitSizeOf(usize) == 32)
        "1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 100000 0 0 0"
    else
        "1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 10000000000000 0";
    try std.testing.expect(has_bit(long, evdev.key_power));
    try std.testing.expect(!has_bit(long, evdev.key_power + 1));
}

test "the touch panel, the power button, and a device that claims every key" {
    const touch = if (@bitSizeOf(usize) == 32) "2618000 0" else "261800000000000";
    const pwr = if (@bitSizeOf(usize) == 32) "100000 0 0 0" else "10000000000000 0";
    const every_key = "ffffffff ffffffff ffffffff ffffffff";
    try std.testing.expectEqual(.touch, classify("fts_ts", touch, "400 0 0 0 0 0 0 0 0 0 0", &.{}));
    try std.testing.expectEqual(.power, classify("bd71828-pwrkey", "0", pwr, &.{}));
    try std.testing.expectEqual(.other, classify("kindle-input-pt", "0", every_key, &.{}));
}

test "a device the device's own software names is never the power button" {
    const pwr = if (@bitSizeOf(usize) == 32) "100000 0 0 0" else "10000000000000 0";
    try std.testing.expectEqual(.power, classify("some-input-pt", "0", pwr, &.{}));
    try std.testing.expectEqual(.other, classify("some-input-pt", "0", pwr, &.{"input-pt"}));
}
