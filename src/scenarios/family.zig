//! The scenarios of the family this build is for: what only its devices do (the
//! Kindle's quick panel and its services, Amazon's places; the pretend reader's
//! stand-ins), beside those every device shares. The one switch on a family the scenarios have.
const std = @import("std");
const assert = std.debug.assert;
const families = @import("../model/families.zig");
const device = @import("../model/device.zig");
const harness = @import("harness.zig");
const kindle = @import("kindle/kindle.zig");
const elsewhere = @import("kindle/elsewhere.zig");
const pretend = @import("pretend.zig");

pub const all: []const harness.Scenario = switch (families.family(device.target)) {
    .kindle => &(kindle.all ++ elsewhere.all),
    .pretend => &pretend.all,
};

comptime {
    assert(all.len > 0); // A family's own devices have something of their own to test
}
