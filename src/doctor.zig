//! `noface doctor`: what noface finds on this device, and whether it can run here.
//! The launcher runs it on the first launch of each version, writing the report to
//! the data folder's doctor.txt for a device report to attach, and starts noface only
//! if it passes (launcher/first_run.zig); noface also writes it to its log when it
//! refuses to start. Nothing in it names a book or a file of the reader's. What
//! every device has is looked at here; the device family adds its own lines
//! (`platform.diagnosis`): which model it is after the version, and whether its own
//! services answer after the battery.
const std = @import("std");
const assert = std.debug.assert;
const report = @import("sys/report.zig");
const power_supply = @import("sys/power_supply.zig");
const fb = @import("epd/fb.zig");
const device = @import("model/device.zig");
const platform = @import("platform.zig");
const own_paths = @import("sys/paths.zig");

const Report = report.Report;

/// The verdicts, naming the device as the screens do.
const runs = std.fmt.comptimePrint("noface should run on this {s}.", .{platform.device_word});
const not_yet = std.fmt.comptimePrint(
    "noface can't run on this {s} yet. Please paste this report into an issue at",
    .{platform.device_word},
);

/// The line for one input device: its event number and the name it gives, or that
/// none was found.
fn report_input(r: *Report, comptime label: []const u8, number: ?u8) void {
    // Padded to line up with the longest label, "power button:", and a space
    comptime assert(label.len <= "power button:".len);
    const padding: [("power button: ".len - label.len)]u8 = @splat(' ');
    const found = number orelse {
        r.line(label ++ padding ++ "not found", .{});
        return;
    };
    var path_buffer: [64]u8 = undefined;
    var name_buffer: [96]u8 = undefined;
    const format = "/sys/class/input/event{d}/device/name";
    // Room for any u8's three digits, so the path is never empty
    comptime assert(path_buffer.len > format.len + 3);
    const made = std.fmt.bufPrintSentinel(&path_buffer, format, .{found}, 0);
    const path = made catch unreachable; // Ignored: the buffer holds any number, as above
    const name = report.read_trim(path, &name_buffer);
    r.line(label ++ padding ++ "/dev/input/event{d} ({s})", .{ found, name });
}

/// The line for the screen's visible size, and whether noface's interface is laid out
/// for it.
fn report_size(r: *Report) bool {
    assert(r.fd >= 0);
    const size = fb.read_size() orelse {
        r.line("screen size:  unknown (not supported yet)", .{});
        return false;
    };
    const known = device.with_screen(size.width, size.height) orelse {
        // What it would need, for the report pasted into an issue
        r.line("screen size:  {d} x {d} (not supported)", .{ size.width, size.height });
        const s = device.screen(device.target);
        r.line("  noface runs on {d} x {d}: {s}", .{
            s.width_px,
            s.height_px,
            device.name(device.target),
        });
        return false;
    };
    assert(device.screen(known).width_px == size.width); // Told by its size
    r.line("screen size:  {d} x {d} (supported: {s})", .{
        size.width,
        size.height,
        device.name(known),
    });
    return true;
}

/// The lines for the screen, from the framebuffer, and whether its driver is the panel
/// driver this build sends refreshes to.
fn report_screen(r: *Report) bool {
    assert(r.fd >= 0);
    var value_buffer: [128]u8 = undefined;
    var driver_buffer: [64]u8 = undefined;
    const driver = fb.driver_name(&driver_buffer);
    assert(driver.len <= driver_buffer.len);
    var geometry: [2][32]u8 = undefined;
    const screen_format = "screen:       {s} (virtual size), {s} bits per pixel, rotation {s}";
    r.line(screen_format, .{
        report.read_trim("/sys/class/graphics/fb0/virtual_size", &geometry[0]),
        report.read_trim("/sys/class/graphics/fb0/bits_per_pixel", &geometry[1]),
        report.read_trim("/sys/class/graphics/fb0/rotate", &value_buffer),
    });
    const driver_ok = platform.panel.accepts(driver);
    r.line("display:      {s} ({s})", .{
        if (driver.len > 0) driver else "unknown",
        if (driver_ok) "supported" else "not supported yet",
    });
    return driver_ok;
}

/// Writes the report to `fd`; whether noface can run here.
pub fn write(fd: i32) bool {
    assert(fd >= 0);
    var r: Report = .at(fd);
    assert(r.fd == fd);
    r.line("noface doctor", .{});
    // Which noface wrote this, as its package says (missing in a build run by hand)
    var version_buffer: [64]u8 = undefined;
    const version_path = platform.storage.app_dir ++ "/" ++ own_paths.app.version;
    const version = report.read_trim(version_path, &version_buffer);
    const said = if (version.len > 0) version else "unknown";
    r.line("version:      {s}", .{said});
    platform.diagnosis.identify(&r);

    const driver_ok = report_screen(&r);
    const size_ok = report_size(&r);

    const found = platform.events.find_inputs();
    report_input(&r, "touch:", found.touch);
    report_input(&r, "power button:", found.power);

    if (power_supply.power()) |power| {
        r.line("battery:      {d}%, {s}", .{
            power.level,
            if (power.plugged) "plugged in" else "not plugged in",
        });
    } else {
        r.line("battery:      not found", .{});
    }
    platform.diagnosis.answers(&r);

    const ok = driver_ok and size_ok and found.touch != null;
    assert(!ok or size_ok); // Run only on a screen it's laid out for
    r.line("", .{});
    if (ok) {
        r.line(runs, .{});
    } else {
        r.line(not_yet, .{});
        r.line("https://github.com/Andree37/noface/issues so support can be added.", .{});
    }
    return ok;
}

test "only the screen size the interface is laid out for is supported" {
    // This build's model's screen, upright; every other model's, and its own on its side
    const own = device.screen(device.target);
    try std.testing.expect(fb.supported_size(own.width_px, own.height_px));
    try std.testing.expect(!fb.supported_size(own.height_px, own.width_px));
    for (std.enums.values(device.Model)) |model| {
        if (model == device.target) continue;
        const s = device.screen(model);
        try std.testing.expect(!fb.supported_size(s.width_px, s.height_px));
    }
}
