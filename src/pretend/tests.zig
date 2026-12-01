//! The pretend reader's own unit tests: every file in src/pretend/ with tests, run on
//! its layout only, through src/platform.zig `family_tests`.
test {
    _ = @import("events.zig");
    _ = @import("status.zig");
}
