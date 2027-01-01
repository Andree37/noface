//! The Kindle's own Sync, with Amazon: the stock panel's Sync button, and whether one is under
//! way (platform/contracts.zig `CloudSync`). Places and notes are sent by it too
//! (screens/reader.zig `Leaving`, notes.zig).
const std = @import("std");
const assert = std.debug.assert;
const lipc = @import("lipc.zig");
const archive = @import("archive.zig");
const dry_run = @import("../sys/dry_run.zig");
const log = std.log.scoped(.cloud_sync);

/// The service behind the stock panel's buttons.
const quickactions = "com.lab126.quickactions";

/// Same as the Sync button in the stock panel: whether it was asked. Device tests ask none, as
/// Amazon's own sync would bring the reader's books into a test (sys/dry_run.zig).
pub fn sync_now() bool {
    if (dry_run.on()) {
        log.info("sync: not asked, device tests' switch on", .{});
        return false;
    }
    comptime assert(lipc.set_program[0] == '/');
    comptime assert(std.mem.startsWith(u8, quickactions, lipc.service_prefix));
    archive.ensure_running();
    lipc.tell(&.{ lipc.set_program, "-s", quickactions, "syncAndCheck", "1" });
    return true;
}

/// Whether a sync asked for is still under way, as the Kindle's own Sync button shows
/// it: null when it can't be asked.
pub fn syncing() ?bool {
    const over = "0";
    const under_way = "1";
    var buffer: [8]u8 = undefined;
    comptime assert(buffer.len > under_way.len);
    const state = lipc.get_text(quickactions, "getSyncState", &buffer, lipc.deadline());
    assert(state.len <= buffer.len);
    if (std.mem.eql(u8, state, over)) return false;
    if (std.mem.eql(u8, state, under_way)) return true;
    return null;
}
