//! The sync services of a device family with none noface may restart: conforms to
//! platform/contracts.zig `SyncServices`. How long they've run is asked as downloads are
//! looked at, and not known, so none is ever begun (model/sync_repair.zig): neutral. A
//! `Restart`'s verbs are reached only for one that is: they panic.
const sync_repair = @import("../../model/sync_repair.zig");
const std = @import("std");

/// Never looked at.
pub const look_us: u64 = std.time.us_per_s;

/// Not known.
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
