//! What `noface doctor` (src/doctor.zig) says of a Kindle beside what every device has
//! (platform/contracts.zig `Diagnosis`).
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
    const model_code_bytes = 6;
    const model = if (usid.len >= model_code_bytes) usid[0..model_code_bytes] else "unknown";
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
