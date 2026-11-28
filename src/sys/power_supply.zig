//! The battery and the chargers, from what Linux says of each power supply: read from
//! sysfs, a file read, not a program.
const std = @import("std");
const assert = std.debug.assert;
const calls = @import("calls.zig");
const sysfs = @import("sysfs.zig");

/// The power supplies looked at, and the longest name kept of each.
const supplies_max = 12;
const supply_name_bytes_max = 31;

/// A power supply's role, from its type. USB_WET is a moisture sensor in the port, not
/// a charger, though it says it's online.
pub fn is_charger(kind: []const u8) bool {
    if (std.mem.eql(u8, kind, "USB_WET")) return false;
    const usb = std.mem.startsWith(u8, kind, "USB");
    return usb or std.mem.eql(u8, kind, "Mains") or std.mem.eql(u8, kind, "Wireless");
}

pub const Power = struct { level: u32, plugged: bool };

/// The battery's level, and whether any charger is plugged in. Null without a battery.
pub fn power() ?Power {
    var names: [supplies_max][supply_name_bytes_max + 1]u8 = undefined;
    var lengths: [supplies_max]u8 = undefined;
    const count = list_supplies(&names, &lengths);
    assert(count <= names.len);
    var level: ?u32 = null;
    var plugged = false;
    for (names[0..count], lengths[0..count]) |*name_buffer, length| {
        assert(length <= supply_name_bytes_max);
        const name = name_buffer[0..length];
        var kind_buffer: [32]u8 = undefined;
        var value_buffer: [16]u8 = undefined;
        const kind = sysfs.read("/sys/class/power_supply/{s}/type", .{name}, &kind_buffer);
        if (std.mem.eql(u8, kind, "Battery")) {
            if (level == null) {
                const capacity_format = "/sys/class/power_supply/{s}/capacity";
                const capacity = sysfs.read(capacity_format, .{name}, &value_buffer);
                level = std.fmt.parseInt(u32, capacity, 10) catch null;
            }
        } else if (is_charger(kind)) {
            const online = sysfs.read("/sys/class/power_supply/{s}/online", .{name}, &value_buffer);
            if (std.mem.eql(u8, online, "1")) plugged = true;
        }
    }
    return .{ .level = level orelse return null, .plugged = plugged };
}

/// The names under /sys/class/power_supply, with their lengths; returns how many.
fn list_supplies(
    names: *[supplies_max][supply_name_bytes_max + 1]u8,
    lengths: *[supplies_max]u8,
) u32 {
    comptime assert(supplies_max <= std.math.maxInt(u8)); // A count, kept in a u8 below
    const Into = struct {
        names: *[supplies_max][supply_name_bytes_max + 1]u8,
        lengths: *[supplies_max]u8,
        count: u32 = 0,
        fn add(into: *@This(), name: []const u8, _: bool) void {
            // `each_entry` passes no empty names, so there's a first character
            assert(name.len > 0);
            assert(into.count <= into.names.len);
            const hidden = name[0] == '.';
            if (hidden or name.len > supply_name_bytes_max or into.count == into.names.len) {
                return;
            }
            @memcpy(into.names[into.count][0..name.len], name);
            into.lengths[into.count] = @intCast(name.len);
            into.count += 1;
        }
    };
    var into = Into{ .names = names, .lengths = lengths };
    // Ignored: a supply not listed is one not shown, until the next look
    _ = calls.each_entry("/sys/class/power_supply", &into, Into.add);
    assert(into.count <= names.len);
    return into.count;
}

test "a moisture sensor isn't a charger" {
    try std.testing.expect(is_charger("USB_CDP"));
    try std.testing.expect(is_charger("Mains"));
    try std.testing.expect(!is_charger("USB_WET"));
    try std.testing.expect(!is_charger("Battery"));
}
