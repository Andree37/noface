//! The scenarios of the family this build is for: what only its devices do (the
//! Kindle's quick panel and its services, Amazon's places; the pretend reader's
//! stand-ins), beside those every device shares, and the fake device they run on. The
//! one switch on a family the scenarios have.
const std = @import("std");
const assert = std.debug.assert;
const families = @import("../model/families.zig");
const device = @import("../model/device.zig");
const conforms = @import("../platform/conforms.zig").conforms;
const harness = @import("harness.zig");
const fake_device = @import("fake_device.zig");
const kindle = @import("kindle/kindle.zig");
const elsewhere = @import("kindle/elsewhere.zig");
const pretend = @import("pretend.zig");
const fake_kindle = @import("../testing/fake_kindle.zig");
const fake_pretend = @import("../testing/fake_pretend.zig");

const family = families.family(device.target);

pub const all: []const harness.Scenario = switch (family) {
    .kindle => &(kindle.all ++ elsewhere.all),
    .pretend => &pretend.all,
};

/// The fake device the scenarios run on: the family's own software, answered.
pub const Fake = switch (family) {
    .kindle => fake_kindle.FakeKindle,
    .pretend => fake_pretend.FakePretend,
};

comptime {
    assert(all.len > 0); // A family's own devices have something of their own to test
    conforms(Fake, fake_device.FakeDevice(Fake));
}
