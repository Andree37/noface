//! The fake Kindle's unit tests: every file in testing/kindle/ with tests, run on a
//! Kindle's layouts only, through scenarios/family.zig `fake_tests`.
test {
    _ = @import("fake.zig");
    _ = @import("kfx_book.zig");
}
