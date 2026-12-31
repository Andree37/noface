//! The sync services of a device family with none noface may restart (platform/contracts.zig
//! `SyncServices`).
const sync_repair = @import("../../model/sync_repair.zig");
const std = @import("std");

/// Never looked at.
pub const look_us: u64 = std.time.us_per_s;

/// Not known, asked as downloads are looked at, so no restart is ever begun
/// (model/sync_repair.zig).
pub fn running_s(run: u32) ?u64 {
    _ = run;
    return null;
}

pub const Restart = struct {
    pub fn begin(r: *Restart, what: sync_repair.What) bool {
        _ = r;
        _ = what;
        @panic("sync_services not offered");
    }

    pub fn look(r: *Restart) ?sync_repair.Ended {
        _ = r;
        @panic("sync_services not offered");
    }
};
