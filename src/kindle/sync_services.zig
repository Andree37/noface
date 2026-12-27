//! The Kindle's services a sync is done by, restarted when nothing they ask for gets
//! through (model/sync_repair.zig says when): tmd, which carries every transfer, todo,
//! which asks for them, and archive, which gets the list of the reader's books
//! (archive.zig). Conforms to platform/contracts.zig `SyncServices`. On 2026-12-26, on a
//! Kindle that had been up for 12 days, every transfer of theirs timed out while other
//! programs reached the same hosts, and restarting the three cured it and lost nothing.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.sync_services);
const sync_repair = @import("../model/sync_repair.zig");
const dry_run = @import("../sys/dry_run.zig");
const os = @import("../sys/os.zig");
const process = @import("../sys/process.zig");
const sysfs = @import("../sys/sysfs.zig");
const archive = @import("archive.zig");
const jobs = @import("jobs.zig");

/// The jobs, in the order they're restarted: tmd first, as what the others ask goes
/// through it, and archive last, which alone runs on another (`archive.base`).
const services = [_][:0]const u8{ "tmd", "todo", archive.job };

/// How many of `services`, from the first, a restart of `what` restarts, and how many are
/// then seen to run: with tmd alone todo is only seen to, as the downloads to carry are
/// asked for by it.
const Plan = struct { restarted: u8, seen: u8 };
fn plan_of(what: sync_repair.What) Plan {
    const plan: Plan = switch (what) {
        .downloads => .{ .restarted = 1, .seen = 2 },
        .all => .{ .restarted = services.len, .seen = services.len },
    };
    assert(plan.restarted > 0);
    assert(plan.restarted <= plan.seen);
    assert(plan.seen <= services.len);
    return plan;
}

/// How often a restart is looked at: about as long as archive takes to start (130 ms).
pub const look_us: u64 = 100 * std.time.us_per_ms;
/// How long upstart is given to say how a job is.
const status_us_max: u64 = jobs.status_ms_max * std.time.us_per_ms;
/// How long one job is given to stop, killed if it won't by itself, and start again. One
/// that takes longer, its own scripts for stopping and starting among it, is still
/// restarted by upstart, and looked at once more at the end.
const job_us_max: u64 = (jobs.kill_ms_max + archive.start_ms_max) * std.time.us_per_ms;
/// How long archive's service is given to answer once started.
const answer_us_max: u64 = archive.start_ms_max * std.time.us_per_ms;

/// The unit of a process's start time in its stat file: the kernel's USER_HZ
/// (proc_pid_stat(5), "clock ticks"), 100 a second on every Linux noface runs on.
const ticks_per_s = 100;
/// Where the start time is among the fields after the program's name: the 22nd of all,
/// the name the 2nd (proc_pid_stat(5), `starttime`).
const start_field = 22 - 3;

comptime {
    assert(std.mem.eql(u8, services[services.len - 1], archive.job));
    assert(look_us < status_us_max);
    assert(status_us_max < job_us_max);
}

/// How long tmd, in the process `run` its lines in the log name, has been running, in
/// seconds, sleep included; null when that can't be read, as when it's no longer there.
pub fn running_s(run: u32) ?u64 {
    var uptime_buffer: [64]u8 = undefined;
    var stat_buffer: [512]u8 = undefined;
    const uptime = sysfs.read("/proc/uptime", .{}, &uptime_buffer);
    const stat = sysfs.read("/proc/{d}/stat", .{run}, &stat_buffer);
    assert(uptime.len <= uptime_buffer.len);
    assert(stat.len <= stat_buffer.len);
    return age_in(uptime, stat);
}

/// The age of the process whose stat file is `stat`, with `uptime` the kernel's
/// (proc_uptime(5)), both counted from the boot. Null when either says otherwise.
// Assertions: it reads the kernel's files, outside data.
fn age_in(uptime: []const u8, stat: []const u8) ?u64 {
    const point = std.mem.indexOfScalar(u8, uptime, '.') orelse return null;
    const up_s = std.fmt.parseInt(u64, uptime[0..point], 10) catch return null;
    // The name, in parentheses, may hold anything, a parenthesis too
    const name_end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[name_end + 1 ..], ' ');
    for (0..start_field) |_| _ = fields.next() orelse return null;
    const ticks = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    const started_s = ticks / ticks_per_s;
    return if (started_s <= up_s) up_s - started_s else null;
}

/// The services of a plan restarted one after another, beside the screen loop: each
/// restarted, or started if it had stopped; then archive's service heard from, if it's
/// one; then each seen to run, and started if it doesn't. Each step has a time of its own,
/// so there is an end however they go, and one not looked at for a while (the device
/// locked) goes on where it was. The App's, where it stays: what upstart prints goes in it.
pub const Restart = struct {
    stage: Stage = .none,
    /// Whether every one so far went well.
    all: bool = true,
    /// What's restarted and seen to: without archive when what it runs on doesn't run.
    plan: Plan = undefined, // Set as it begins
    /// When a step asking the same again and again (`answering`, `settling`) gives up.
    until_us: u64 = 0,
    command: jobs.Command = undefined, // While upstart is asked
    probe: process.Running = undefined, // While archive's service is

    /// What's waited for, of which of `services`.
    const Stage = union(enum) {
        none,
        base, // How archive's base is
        asked: u8, // How it is, before
        changed: u8, // It restarted, or started
        answering, // Archive's service, whether it's there
        settling: u8, // How it is, after
        started: u8, // It started, found stopped after
    };

    /// Begins it, of `what`: false, and nothing done, in device tests, which leave the
    /// Kindle's sync alone (sys/dry_run.zig).
    pub fn begin(r: *Restart, what: sync_repair.What) bool {
        assert(r.stage == .none); // One at a time
        if (dry_run.on()) {
            log.info("sync services: not restarted, device tests' switch on", .{});
            return false;
        }
        r.* = .{ .stage = .base, .plan = plan_of(what) };
        if (r.with_archive()) {
            r.command.begin(.status, archive.base, os.now_us() + status_us_max);
        } else r.ask(0);
        assert(r.stage != .none);
        return true;
    }

    /// How it ended; null while it's under way. One that can't be restarted is left, and
    /// the next one gone on to.
    pub fn look(r: *Restart) ?sync_repair.Ended {
        assert(r.stage != .none); // Begun
        if (r.stage == .answering) {
            if (!(r.answered() orelse return null)) r.missed(archive.job);
            return r.settle(0);
        }
        const state = (r.command.look() orelse return null).state;
        switch (r.stage) {
            .none, .answering => unreachable, // Told apart above
            .base => {
                if (state != .running) { // Never started without it
                    r.missed(archive.job);
                    const others = services.len - 1;
                    r.plan = .{ .restarted = others, .seen = others };
                }
                r.ask(0);
            },
            .asked => |i| if (jobs.fresh_verb(state)) |verb| {
                r.stage = .{ .changed = i };
                r.command.begin(verb, services[i], os.now_us() + job_us_max);
            } else {
                r.missed(services[i]);
                return r.after(i);
            },
            .changed => |i| {
                if (state != .running) r.missed(services[i]);
                return r.after(i);
            },
            .settling => |i| return r.settled(i, state),
            .started => |i| {
                if (state != .running) r.missed(services[i]);
                return r.settle(i + 1);
            },
        }
        return null;
    }

    /// Whether archive, the last of `services`, is one of those restarted.
    fn with_archive(r: *const Restart) bool {
        assert(r.plan.restarted <= r.plan.seen);
        return r.plan.restarted == services.len;
    }

    fn ask(r: *Restart, i: u8) void {
        assert(i < r.plan.restarted);
        assert(r.stage != .settling); // All asked before any is looked at again
        r.stage = .{ .asked = i };
        r.command.begin(.status, services[i], os.now_us() + status_us_max);
    }

    /// On from the restart of `i`: the next one's, or once all are, archive's answer.
    fn after(r: *Restart, i: u8) ?sync_repair.Ended {
        assert(i < r.plan.restarted);
        assert(r.stage == .asked or r.stage == .changed);
        if (i + 1 < r.plan.restarted) {
            r.ask(i + 1);
            return null;
        }
        if (!r.with_archive()) return r.settle(0);
        r.stage = .answering;
        r.until_us = os.now_us() + answer_us_max;
        archive.begin_probe(&r.probe, r.until_us);
        return null;
    }

    /// Whether archive's service answers, asked again till it does or its time is over;
    /// null while that isn't known.
    fn answered(r: *Restart) ?bool {
        assert(r.stage == .answering);
        assert(r.with_archive());
        switch (r.probe.look() orelse return null) {
            .printed => |printed| if (archive.answers(printed)) return true,
            .failed => {},
        }
        if (os.now_us() >= r.until_us) return false;
        archive.begin_probe(&r.probe, r.until_us);
        return null;
    }

    /// Whether `i` runs is asked, all restarted; past the last, it's over, and how.
    fn settle(r: *Restart, i: u8) ?sync_repair.Ended {
        assert(i <= r.plan.seen);
        assert(r.stage != .none);
        if (i == r.plan.seen) {
            r.stage = .none;
            return if (r.all) .restarted else .incomplete;
        }
        r.stage = .{ .settling = i };
        r.until_us = os.now_us() + job_us_max;
        r.command.begin(.status, services[i], os.now_us() + status_us_max);
        return null;
    }

    /// `i` found in `state` after: started if it has stopped, and one on its way asked
    /// about again till it's there or its time is over.
    fn settled(r: *Restart, i: u8, state: ?jobs.State) ?sync_repair.Ended {
        assert(r.stage.settling == i);
        assert(r.until_us > 0); // Its time was set as it was first asked about
        if (state == .running) return r.settle(i + 1);
        if (state == .stopped) {
            log.info("sync services: {s} found stopped after, started", .{services[i]});
            r.stage = .{ .started = i };
            r.command.begin(.start, services[i], os.now_us() + job_us_max);
            return null;
        }
        if (os.now_us() >= r.until_us) {
            r.missed(services[i]);
            return r.settle(i + 1);
        }
        r.command.begin(.status, services[i], os.now_us() + status_us_max);
        return null;
    }

    fn missed(r: *Restart, job: []const u8) void {
        assert(job.len > 0);
        assert(r.stage != .none);
        r.all = false;
        log.info("sync services: {s} not restarted, or not in time", .{job});
    }
};

test "how long a process has run is read from its stat file and the kernel's uptime" {
    const rest = " S 1 21667 21667 0 -1 4194560 1 0 0 0 5 3 0 0 20 0 9 0 ";
    const stat = "21667 (tmd)" ++ rest ++ "8640000 1000 20";
    try std.testing.expectEqual(@as(?u64, 100), age_in("86500.21 1000.00", stat));
    // A name with a space and a parenthesis
    const odd = "7 (a) b)" ++ rest ++ "100 1000 20";
    try std.testing.expectEqual(@as(?u64, 9), age_in("10.00 1.00", odd));
    const none: ?u64 = null;
    for ([_][]const u8{ "", "7", "7 (tmd)", "7 (tmd) S 1", "7 (tmd)" ++ rest ++ "x" }) |bad| {
        try std.testing.expectEqual(none, age_in("10.00 1.00", bad));
    }
    try std.testing.expectEqual(none, age_in("", stat));
    try std.testing.expectEqual(none, age_in("10.00 1.00", stat)); // Started after now
}
