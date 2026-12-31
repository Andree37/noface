//! The Kindle: every part noface asks of a device family, each a module of this folder
//! (or its panel driver in src/panels/), and its own features. Read only by
//! src/platform.zig, which checks each against its contract (platform/contracts.zig).
const contracts = @import("../platform/contracts.zig");
const panel = @import("../panels/kindle_hwtcon.zig");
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
const reading_place = @import("reading_place.zig");
const notes = @import("notes.zig");
const catalog = @import("catalog.zig");
const store = @import("store.zig");
const cloud_sync = @import("cloud_sync.zig");
const sync_health = @import("sync_health.zig");
const sync_services = @import("sync_services.zig");
const radio = @import("radio.zig");
const bluetooth = @import("bluetooth.zig");
const warmth_schedule = @import("warmth_schedule.zig");
const home = @import("home.zig");
const start_at_boot = @import("start_at_boot.zig");
/// This folder's unit tests, run only on a Kindle's layouts.
pub const tests = @import("tests.zig");

/// The device as the screens name it.
pub const device_word: []const u8 = "Kindle";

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
        .reading_place = reading_place,
        .notes = notes,
        .catalog = catalog,
        .store = store,
        .cloud_sync = cloud_sync,
        .sync_health = sync_health,
        .sync_services = sync_services,
        .radio = radio,
        .bluetooth = bluetooth,
        .warmth_schedule = warmth_schedule,
        .home = home,
        .start_at_boot = start_at_boot,
    },
};
