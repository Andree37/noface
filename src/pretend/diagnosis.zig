//! What `noface doctor` (src/doctor.zig) says of the pretend reader beside what every
//! device has: its one line. Conforms to platform/contracts.zig `Diagnosis`.
const std = @import("std");
const assert = std.debug.assert;
const report = @import("../sys/report.zig");

/// The pretend reader's line of the report.
pub fn identify(r: *report.Report) void {
    r.line("model:        pretend reader", .{});
}

/// It has no services of its own to answer: no lines.
pub fn answers(r: *report.Report) void {
    assert(r.fd >= 0);
}
