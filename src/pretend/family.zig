//! The pretend reader: a second device family for the tests alone, never shipped. It
//! has every part noface asks of a family and none of the features a family may have,
//! so every stand-in (src/platform/absent/) is exercised and no contract is written
//! for the Kindle alone. Read only by src/platform.zig, as every family's declaration.
const contracts = @import("../platform/contracts.zig");
const panel = @import("../panels/pretend.zig");
const events = @import("events.zig");
const books = @import("books.zig");
const paths = @import("paths.zig");
const fonts = @import("fonts.zig");
const status = @import("status.zig");
const power = @import("power.zig");
const lights = @import("lights.zig");
const launch_host = @import("launch_host.zig");
const diagnosis = @import("diagnosis.zig");
const downloads = @import("downloads.zig");
/// This folder's unit tests, run only on the pretend reader's layout.
pub const tests = @import("tests.zig");

/// The device as the screens name it.
pub const device_word: []const u8 = "reader";

pub const parts: contracts.Parts = .{
    .panel = panel,
    .events = events,
    .books = books,
    .storage = paths,
    .system_fonts = fonts,
    .status = status,
    .power = power,
    .lights = lights,
    .launch = launch_host,
    .diagnosis = diagnosis,
    .downloads = downloads,
    .features = .{
        .reading_place = null,
        .notes = null,
        .catalog = null,
        .store = null,
        .cloud_sync = null,
        .sync_health = null,
        .sync_services = null,
        .radio = null,
        .bluetooth = null,
        .warmth_schedule = null,
        .home = null,
        .start_at_boot = null,
    },
};
