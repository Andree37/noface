//! The scenarios of the family this build is for: what only its devices do (the
//! Kindle's quick panel and its services, Amazon's places; the pretend reader's
//! stand-ins), beside those every device shares, the fake device they run on, what it
//! is recorded asking of that device, and the self-test's books of the device's own.
//! The one switch on a family the scenarios have: each family's own are in
//! scenarios/<family>/, its fake device and what only its fake uses in testing/<family>/.
const std = @import("std");
const assert = std.debug.assert;
const families = @import("../model/families.zig");
const device = @import("../model/device.zig");
const conforms = @import("../platform/conforms.zig").conforms;
const harness = @import("harness.zig");
const fake_device = @import("fake_device.zig");
const kindle = @import("kindle/kindle.zig");
const elsewhere = @import("kindle/elsewhere.zig");
const kindle_downloads = @import("kindle/book_downloads.zig");
const kindle_sync_page = @import("kindle/sync_page.zig");
const kindle_sync_notice = @import("kindle/sync_notice.zig");
const kindle_notes = @import("kindle/notes.zig");
const kindle_selftest = @import("kindle/selftest.zig");
const kindle_device_book = @import("kindle/device_book.zig");
const pretend = @import("pretend/pretend.zig");
const pretend_selftest = @import("pretend/selftest.zig");
const pretend_device_book = @import("pretend/device_book.zig");
const fake_kindle = @import("../testing/kindle/fake.zig");
const fake_kindle_tests = @import("../testing/kindle/tests.zig");
const fake_pretend = @import("../testing/pretend/fake.zig");
const fake_pretend_tests = @import("../testing/pretend/tests.zig");

const family = families.family(device.target);

pub const all: []const harness.Scenario = switch (family) {
    .kindle => &(kindle.all ++ elsewhere.all ++ kindle_notes.all ++ kindle_downloads.all ++
        kindle_sync_page.all ++ kindle_sync_notice.all),
    .pretend => &pretend.all,
};

/// The fake device the scenarios run on: the family's own software, answered.
pub const Fake = switch (family) {
    .kindle => fake_kindle.FakeKindle,
    .pretend => fake_pretend.FakePretend,
};

/// The unit tests of the family's fake device and what only it uses, run on the family's
/// layouts alone (src/tests.zig).
pub const fake_tests = switch (family) {
    .kindle => fake_kindle_tests,
    .pretend => fake_pretend_tests,
};

/// The device's own books for `noface selftest`, beside the EPUBs every device has.
pub const selftest = switch (family) {
    .kindle => kindle_selftest,
    .pretend => pretend_selftest,
};

/// A book of the device's own, in its family's format, for the scenarios that open one
/// (harness.zig `TestBook.device_own`).
pub const device_book = switch (family) {
    .kindle => kindle_device_book,
    .pretend => pretend_device_book,
};

/// Every command the scenarios ask of the family's fake device that changes it, and
/// every program they start, as recorded (src/testdata/recorded/<family>/calls.txt):
/// carried only by noface-scenarios, which compares them (harness.zig).
pub const calls_file = @embedFile("../testdata/recorded/" ++ @tagName(family) ++ "/calls.txt");

comptime {
    assert(all.len > 0); // A family's own devices have something of their own to test
    conforms(Fake, fake_device.FakeDevice(Fake));
    conforms(selftest, fake_device.SelfTest(selftest));
    conforms(device_book, fake_device.DeviceBook(device_book));
}
