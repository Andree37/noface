//! The app laid out for another model's screen, built by `zig build layouts` and never
//! run: it compiles only if every layout fits its screen, and every place a test taps
//! (screens/places.zig) is a tap on its control.
const app = @import("main.zig");
const places = @import("screens/places.zig");

pub const std_options = app.std_options;
pub const panic = app.panic;
pub const main = app.main;

comptime {
    _ = places.all;
}
