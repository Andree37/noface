//! The Kindle's own Sync, with Amazon: the stock panel's Sync button, and whether one is
//! under way. Conforms to platform/contracts.zig `CloudSync`. Places and notes are sent
//! by it too (screens/reader.zig `Leaving`, notes.zig).
const std = @import("std");
const assert = std.debug.assert;
const lipc = @import("lipc.zig");
const process = @import("../sys/process.zig");
const archive = @import("archive.zig");
const dry_run = @import("../sys/dry_run.zig");
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.cloud_sync);

/// The service behind the stock panel's buttons.
const quickactions = "com.lab126.quickactions";

comptime {
    assert(std.mem.startsWith(u8, quickactions, lipc.service_prefix));
}

/// Same as the Sync button in the stock panel, with the service that lists new books
/// started again first if it had stopped (archive.zig). Device tests ask none: Amazon's
/// own sync would bring the reader's books into a test (sys/dry_run.zig).
// Assertions: it asks the device, whose answer says nothing of the sync, outside data.
pub fn sync_now() void {
    if (dry_run.on()) {
        log.info("sync: not asked, device tests' switch on", .{});
        return;
    }
    archive.ensure_running();
    const argv = [_:null]?[*:0]const u8{
        lipc.set_program,
        "-s",
        quickactions,
        "syncAndCheck",
        "1",
    };
    var out: [32]u8 = undefined;
    // Given up on as fast as every other setting, so a hung lipc can't hold the panel.
    // Ignored: the sync runs on its own; what the command prints says nothing of it
    _ = process.run_until(&argv, &out, lipc.deadline());
}

/// Whether a sync asked for is still under way, as the Kindle's own Sync button shows
/// it: null when it can't be asked.
// Assertions: it reads the device's answer, outside data.
pub fn syncing() ?bool {
    var buffer: [8]u8 = undefined;
    const state = lipc.get_text(quickactions, "getSyncState", &buffer, lipc.deadline());
    assert(state.len <= buffer.len); // Read into `buffer`
    if (std.mem.eql(u8, state, "0")) return false;
    if (std.mem.eql(u8, state, "1")) return true;
    return null;
}
