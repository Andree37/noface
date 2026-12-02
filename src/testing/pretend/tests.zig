//! The fake pretend reader's unit tests: every file in testing/pretend/ with tests, run
//! on its layout only, through scenarios/family.zig `fake_tests`.
test {
    _ = @import("fake.zig");
}
