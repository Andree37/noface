//! `noface doctor`: what noface finds on this Kindle, and whether it can run here.
//! Someone with a Kindle noface hasn't been tried on runs it and pastes the report
//! into an issue; noface also writes it to its log when it refuses to start.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("../sys/file.zig");
const devices = @import("devices.zig");
const power_supply = @import("../sys/power_supply.zig");
const fb = @import("../epd/fb.zig");
const paths = @import("paths.zig");
const device = @import("../model/device.zig");
const radio = @import("radio.zig");
const bluetooth = @import("bluetooth.zig");
const linux = @import("../sys/calls.zig");

fn read_trim(path: [*:0]const u8, buffer: []u8) []const u8 {
    assert(buffer.len > 0);
    const text = std.mem.trim(u8, file.read_system(path, buffer), " \n\x00");
    assert(text.len <= buffer.len);
    return text;
}

/// One line of the report, written to `fd`. A line too long for `buffer` is left out
/// rather than cut short.
fn report_line(fd: i32, buffer: []u8, comptime format: []const u8, arguments: anytype) void {
    assert(fd >= 0);
    assert(buffer.len > 0);
    const text = std.fmt.bufPrint(buffer, format ++ "\n", arguments) catch return;
    // Ignored: A report that can't be written has nowhere to say so either
    _ = linux.write(fd, text.ptr, text.len);
}

/// The line for one input device: its event number and the name it gives, or that
/// none was found.
fn report_input(fd: i32, line_buffer: []u8, comptime label: []const u8, number: ?u8) void {
    // Padded to line up with the longest label, "power button:", and a space
    comptime assert(label.len <= "power button:".len);
    const padding: [("power button: ".len - label.len)]u8 = @splat(' ');
    const found = number orelse {
        report_line(fd, line_buffer, label ++ padding ++ "not found", .{});
        return;
    };
    var path_buffer: [64]u8 = undefined;
    var name_buffer: [96]u8 = undefined;
    const format = "/sys/class/input/event{d}/device/name";
    // Room for any u8's three digits, so the path is never empty
    comptime assert(path_buffer.len > format.len + 3);
    const made = std.fmt.bufPrintSentinel(&path_buffer, format, .{found}, 0);
    const path = made catch unreachable; // Ignored: the buffer holds any number, as above
    const name = read_trim(path, &name_buffer);
    report_line(fd, line_buffer, label ++ padding ++ "/dev/input/event{d} ({s})", .{
        found,
        name,
    });
}

/// The line for the screen's visible size, and whether noface's interface is laid out
/// for it.
fn report_size(fd: i32, line_buffer: []u8) bool {
    assert(fd >= 0);
    assert(line_buffer.len > 0);
    const size = fb.read_size() orelse {
        report_line(fd, line_buffer, "screen size:  unknown (not supported yet)", .{});
        return false;
    };
    const known = device.with_screen(size.width, size.height) orelse {
        // What it would need, for the report pasted into an issue
        report_line(fd, line_buffer, "screen size:  {d} x {d} (not supported)", .{
            size.width,
            size.height,
        });
        const s = device.screen(device.target);
        report_line(fd, line_buffer, "  noface runs on {d} x {d}: {s}", .{
            s.width_px,
            s.height_px,
            device.name(device.target),
        });
        return false;
    };
    report_line(fd, line_buffer, "screen size:  {d} x {d} (supported: {s})", .{
        size.width,
        size.height,
        device.name(known),
    });
    return true;
}

/// Writes the report to `fd`; whether noface can run here. `accepts` says whether the
/// framebuffer's driver is the panel driver this build sends refreshes to.
pub fn report(fd: i32, accepts: *const fn ([]const u8) bool) bool {
    assert(fd >= 0);
    var line_buffer: [256]u8 = undefined;
    var usid_buffer: [128]u8 = undefined;
    var value_buffer: [128]u8 = undefined;
    report_line(fd, &line_buffer, "noface doctor", .{});
    // Which noface wrote this, as its package says (missing in a build run by hand)
    var version_buffer: [64]u8 = undefined;
    const version = read_trim(paths.app_dir ++ "/VERSION", &version_buffer);
    const said = if (version.len > 0) version else "unknown";
    report_line(fd, &line_buffer, "version:      {s}", .{said});
    const usid = read_trim("/proc/usid", &usid_buffer);
    const model = if (usid.len >= 6) usid[0..6] else "unknown";
    report_line(fd, &line_buffer, "model code:   {s}", .{model});
    const firmware = read_trim("/etc/prettyversion.txt", &value_buffer);
    report_line(fd, &line_buffer, "firmware:     {s}", .{firmware});

    // The screen, from the framebuffer
    var driver_buffer: [64]u8 = undefined;
    const driver = fb.driver_name(&driver_buffer);
    assert(driver.len <= driver_buffer.len);
    var geometry: [2][32]u8 = undefined;
    const screen_format = "screen:       {s} (virtual size), {s} bits per pixel, rotation {s}";
    report_line(fd, &line_buffer, screen_format, .{
        read_trim("/sys/class/graphics/fb0/virtual_size", &geometry[0]),
        read_trim("/sys/class/graphics/fb0/bits_per_pixel", &geometry[1]),
        read_trim("/sys/class/graphics/fb0/rotate", &value_buffer),
    });
    const driver_ok = accepts(driver);
    report_line(fd, &line_buffer, "display:      {s} ({s})", .{
        if (driver.len > 0) driver else "unknown",
        if (driver_ok) "supported" else "not supported yet",
    });
    const size_ok = report_size(fd, &line_buffer);

    const found = devices.find_inputs();
    report_input(fd, &line_buffer, "touch:", found.touch);
    report_input(fd, &line_buffer, "power button:", found.power);

    if (power_supply.power()) |power| {
        report_line(fd, &line_buffer, "battery:      {d}%, {s}", .{
            power.level,
            if (power.plugged) "plugged in" else "not plugged in",
        });
    } else {
        report_line(fd, &line_buffer, "battery:      not found", .{});
    }

    const services = if (radio.off() != null) "answer" else "don't answer";
    report_line(fd, &line_buffer, "system:       Kindle services {s} (lipc)", .{services});
    const answers = if (bluetooth.on() != null) "yes" else "no";
    report_line(fd, &line_buffer, "bluetooth:    {s}", .{answers});

    const ok = driver_ok and size_ok and found.touch != null;
    report_line(fd, &line_buffer, "", .{});
    if (ok) {
        report_line(fd, &line_buffer, "noface should run on this Kindle.", .{});
    } else {
        report_line(fd, &line_buffer, "noface can't run on this Kindle yet. Please paste " ++
            "this report into an issue at", .{});
        report_line(fd, &line_buffer, "https://github.com/Andree37/noface/issues so " ++
            "support can be added.", .{});
    }
    return ok;
}

test "only the screen size the interface is laid out for is supported" {
    // This build's Kindle's screen, upright; every other Kindle's, and its own on its side
    const own = device.screen(device.target);
    try std.testing.expect(fb.supported_size(own.width_px, own.height_px));
    try std.testing.expect(!fb.supported_size(own.height_px, own.width_px));
    for (std.enums.values(device.Model)) |model| {
        if (model == device.target) continue;
        const s = device.screen(model);
        try std.testing.expect(!fb.supported_size(s.width_px, s.height_px));
    }
}
