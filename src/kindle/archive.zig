//! The Kindle's `archive` service, which turns what's new in the reader's Amazon
//! library into the catalog's books in the cloud, as a sync asks it (`archive.sync`,
//! sent by the delivery service, which doesn't ask again if it isn't there). Upstart
//! starts it at boot, once lab126 and dpmd have started, and stops it with dpmd; when
//! dpmd is started again on its own (as it was once, the Kindle out of memory), archive
//! stays stopped until the next boot, and sent books stop arriving, in noface and in
//! the Kindle's own screens alike. So before every sync it's started again if it's
//! stopped, and only as its own job would be: with dpmd running, and taken as started
//! once it answers.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.archive);
const process = @import("../sys/process.zig");
const os = @import("../sys/os.zig");
const jobs = @import("jobs.zig");

const lipc_probe = "/usr/bin/lipc-probe";
pub const job = "archive";
/// The job it runs on, and stops with.
pub const base = "dpmd";
/// Its service, and the property the delivery service sends it the sync by: there once
/// it has started.
const service = "com.lab126.archive";
const sync_property = "handleToDoItem";

/// How long a start may take, from asking to its service answering: about 130 ms on a
/// Paperwhite 12, the delivery service asking for it about 1.2 s into a sync.
pub const start_ms_max = 1000;
const answer_check_ms = 20;
const answer_checks_max = start_ms_max / answer_check_ms;

comptime {
    assert(lipc_probe[0] == '/'); // Never found through a search path
    assert(answer_checks_max * answer_check_ms <= start_ms_max);
}

/// Starts `archive` if it's stopped, dpmd is running and nothing else is under way,
/// and waits until it answers; else does nothing. Logged when it had to, so a Kindle
/// that keeps losing it is seen.
// Assertions: it asks upstart, whose answers are outside data.
pub fn ensure_running() void {
    if (jobs.state_of(job) != .stopped) return; // Or upstart can't say: left alone
    // As its job starts it: never without its base, which a later start of that wouldn't fix
    if (jobs.state_of(base) != .running) {
        log.info("archive: stopped, left so while {s} isn't running", .{base});
        return;
    }
    const deadline = os.now_us() + start_ms_max * std.time.us_per_ms;
    if (!jobs.start(job, deadline)) {
        log.info("archive: was stopped, not started", .{});
        return;
    }
    const how = if (answers_by(deadline)) "" else ", not answering";
    log.info("archive: was stopped, started{s}", .{how});
}

/// Asks archive's service what it answers, by `running`, by `deadline`: `answers` reads
/// what it prints.
pub fn begin_probe(running: *process.Running, deadline: u64) void {
    assert(deadline > 0);
    running.begin(&probe, deadline);
}

const probe = [_:null]?[*:0]const u8{ lipc_probe, service };

/// Whether archive's service is there, by what `probe` printed: its sync property listed.
pub fn answers(printed: []const u8) bool {
    comptime assert(sync_property.len > 0);
    return std.mem.indexOf(u8, printed, sync_property) != null;
}

/// Whether archive's service answers by `deadline`.
fn answers_by(deadline: u64) bool {
    comptime assert(answer_checks_max > 0);
    var out: [512]u8 = undefined;
    for (0..answer_checks_max) |_| {
        if (os.now_us() >= deadline) return false;
        const printed = process.run_until(&probe, &out, deadline) orelse return false;
        assert(printed <= out.len);
        if (answers(out[0..printed])) return true;
        os.sleep_ms(answer_check_ms);
    }
    return false;
}
