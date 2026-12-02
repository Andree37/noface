//! The scenarios of the family this build is for: what only its devices do (the
//! Kindle's quick panel and its services, Amazon's places; the pretend reader's
//! stand-ins), beside those every device shares, the fake device they run on, what it
//! is recorded asking of that device, and the self-test's books of the device's own.
//! The one switch on a family the scenarios have.
const std = @import("std");
const assert = std.debug.assert;
const families = @import("../model/families.zig");
const device = @import("../model/device.zig");
const conforms = @import("../platform/conforms.zig").conforms;
const harness = @import("harness.zig");
const fake_device = @import("fake_device.zig");
const kindle = @import("kindle/kindle.zig");
const elsewhere = @import("kindle/elsewhere.zig");
const kindle_selftest = @import("kindle/selftest.zig");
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

/// The device's own books for `noface selftest`, beside the EPUBs every device has.
pub const selftest = switch (family) {
    .kindle => kindle_selftest,
    .pretend => pretend.selftest,
};

/// Every command the scenarios ask of the family's fake device that changes it, and
/// every program they start, as recorded (src/testdata/recorded/<family>/calls.txt):
/// carried only by noface-scenarios, which compares them (harness.zig).
pub const calls_file = @embedFile("../testdata/recorded/" ++ @tagName(family) ++ "/calls.txt");

comptime {
    assert(all.len > 0); // A family's own devices have something of their own to test
    conforms(Fake, fake_device.FakeDevice(Fake));
    conforms(selftest, fake_device.SelfTest(selftest));
}
