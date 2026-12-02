//! What `noface doctor` (src/doctor.zig) says of the pretend reader beside what every
//! device has: its one line. Conforms to platform/contracts.zig `Diagnosis`.
const report = @import("../sys/report.zig");

/// The pretend reader's line of the report.
pub fn identify(r: *report.Report) void {
    r.line("model:        pretend reader", .{});
}
