//! The Kindle's own unit tests: every file in src/kindle/ with tests, run on a Kindle's
//! layouts only, through src/platform.zig `family_tests` (src/tests.zig lists the rest).
test {
    _ = @import("reading_place.zig");
    _ = @import("notes.zig");
    _ = @import("wifi_saver.zig");
    _ = @import("catalog.zig");
    _ = @import("jpegxr.zig");
    _ = @import("annotation_db.zig");
    _ = @import("store.zig");
    _ = @import("safe.zig");
    _ = @import("lipc.zig");
    _ = @import("status.zig");
    _ = @import("power.zig");
    _ = @import("archive.zig");
    _ = @import("paths.zig");
    _ = @import("devices.zig");
    _ = @import("kfx_format.zig");
    _ = @import("doctor.zig");
    _ = @import("events.zig");
    _ = @import("annotations.zig");
    _ = @import("ion.zig");
    _ = @import("kfx.zig");
    _ = @import("boot.zig");
    _ = @import("catalog_export.zig");
    _ = @import("stock_ui.zig");
    _ = @import("supervisor.zig");
}
