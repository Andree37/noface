//! What `noface doctor` (src/doctor.zig) says of a Kindle beside what every device has:
//! its model code and firmware, after noface's version, and whether Amazon's services
//! and Bluetooth answer, after the battery.
//! Conforms to platform/contracts.zig `Diagnosis`.
const std = @import("std");
const assert = std.debug.assert;
const report = @import("../sys/report.zig");
const radio = @import("radio.zig");
const bluetooth = @import("bluetooth.zig");

/// The Kindle's model code and firmware.
pub fn identify(r: *report.Report) void {
    assert(r.fd >= 0);
    var usid_buffer: [128]u8 = undefined;
    var value_buffer: [128]u8 = undefined;
    const usid = report.read_trim("/proc/usid", &usid_buffer);
    const model = if (usid.len >= 6) usid[0..6] else "unknown";
    assert(model.len > 0);
    r.line("model code:   {s}", .{model});
    const firmware = report.read_trim("/etc/prettyversion.txt", &value_buffer);
    r.line("firmware:     {s}", .{firmware});
}

/// Whether Amazon's services and Bluetooth answer.
pub fn answers(r: *report.Report) void {
    assert(r.fd >= 0);
    const services = if (radio.off() != null) "answer" else "don't answer";
    r.line("system:       Kindle services {s} (lipc)", .{services});
    const bluetooth_answers = if (bluetooth.on() != null) "yes" else "no";
    r.line("bluetooth:    {s}", .{bluetooth_answers});
}
