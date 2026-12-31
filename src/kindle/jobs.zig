//! The Kindle's services as upstart runs them, each a job: how one is, starting it, and
//! either, or restarting one, asked beside the screen loop (`Command`). Which may be started,
//! when, and how it's known to be ready is its own module's (archive.zig).
const std = @import("std");
const assert = std.debug.assert;
const process = @import("../sys/process.zig");
const os = @import("../sys/os.zig");

const initctl = "/sbin/initctl";
/// How long upstart takes to say how a job is, with room to spare (about 10 ms).
pub const status_ms_max = 1000;
/// Room for a status line: "<job> <goal>/<state>, process <pid>".
const line_bytes_max = 128;

comptime {
    assert(initctl[0] == '/');
}

pub const State = enum {
    running,
    /// Stopped, and not on its way anywhere.
    stopped,
    /// On its way to either (start/pre-start, stop/killed, stop/post-stop): to be left
    /// to finish.
    changing,
};

/// How `job` is; null when upstart can't say, or not in time.
pub fn state_of(comptime job: [:0]const u8) ?State {
    comptime assert(is_name(job));
    var out: [line_bytes_max]u8 = undefined;
    const deadline = os.now_us() + status_ms_max * std.time.us_per_ms;
    const status = ask("status", job, &out, deadline) orelse return null;
    const past_the_name = status.len < out.len;
    assert(past_the_name);
    return state_from(status);
}

/// Asks upstart to start `job`, and whether it did by `deadline`: not when it refuses, with
/// the job running already, or unknown. A job started may not answer yet.
pub fn start(comptime job: [:0]const u8, deadline: u64) bool {
    comptime assert(is_name(job));
    var out: [line_bytes_max]u8 = undefined;
    const status_once_started = ask("start", job, &out, deadline);
    const status = status_once_started orelse return false;
    assert(status.len < out.len);
    return std.mem.startsWith(u8, status, "start/");
}

/// How long upstart gives a job it stops to end by itself before it kills it: init(5),
/// "kill timeout", for a job that says no other.
pub const kill_ms_max = 5000;

/// One thing asked of upstart about a job beside the screen loop (`begin`), looked at now and
/// then (`look`). It stays where it is meanwhile, its command printing into it.
pub const Command = struct {
    job: [:0]const u8,
    running: process.Running,

    pub const Verb = enum { status, start, restart };

    /// How the job is, as upstart answered; null when it refused (a job to start that's
    /// running, one to restart that isn't), can't say, or not in time.
    pub const Answer = struct { state: ?State };

    /// Asks upstart to `verb` `job`, or how it is, answered by `deadline`.
    pub fn begin(c: *Command, verb: Verb, job: [:0]const u8, deadline: u64) void {
        assert(is_name(job));
        c.job = job;
        const argv = [_:null]?[*:0]const u8{ initctl, @tagName(verb), job };
        c.running.begin(&argv, deadline);
    }

    /// The answer; null while it's under way.
    pub fn look(c: *Command) ?Answer {
        const begun = is_name(c.job);
        assert(begun);
        return switch (c.running.look() orelse return null) {
            .failed => .{ .state = null },
            .printed => |printed| {
                const status = status_in(printed, c.job) orelse return .{ .state = null };
                return .{ .state = state_from(status) };
            },
        };
    }
};

/// What has a job in `state` running afresh, as upstart refuses to restart a stopped one:
/// null for one on its way somewhere, which is left to finish, or not known.
pub fn fresh_verb(state: ?State) ?Command.Verb {
    return switch (state orelse return null) {
        .running => .restart,
        .stopped => .start,
        .changing => null,
    };
}

/// Whether initctl reads `job` as a job's name: one starting with `-` is an option.
fn is_name(job: []const u8) bool {
    return job.len > 0 and job[0] != '-';
}

/// Runs `initctl <command> <job>`: the job's status as it prints it, in `out`; null when
/// it prints none, or isn't done by `deadline`.
fn ask(command: [:0]const u8, job: [:0]const u8, out: []u8, deadline: u64) ?[]const u8 {
    assert(command.len > 0);
    assert(job.len > 0);
    const argv = [_:null]?[*:0]const u8{ initctl, command, job };
    const printed = process.run_until(&argv, out, deadline) orelse return null;
    assert(printed <= out.len);
    return status_in(out[0..printed], job);
}

/// The status in a line upstart printed of `job`, after its name; null when the line
/// isn't of that job, as when it printed nothing.
fn status_in(printed: []const u8, job: []const u8) ?[]const u8 {
    assert(job.len > 0);
    const line = std.mem.trim(u8, printed, " \n");
    if (!std.mem.startsWith(u8, line, job)) return null;
    const status = line[job.len..];
    const of_this_job = std.mem.startsWith(u8, status, " ");
    if (!of_this_job) return null;
    assert(status.len < line.len);
    return status[1..];
}

/// The state a status gives, its process left out: what isn't known for running or stopped
/// is left to finish.
fn state_from(status: []const u8) State {
    if (std.mem.eql(u8, status, "stop/waiting")) return .stopped;
    if (std.mem.startsWith(u8, status, "start/running")) return .running;
    return .changing;
}

test "a job's state is read from upstart's line" {
    const Case = struct { printed: []const u8, state: ?State };
    const printed_of_unknown = "";
    const cases = [_]Case{
        .{ .printed = "archive start/running, process 1234\n", .state = .running },
        .{ .printed = "archive start/running\n", .state = .running },
        .{ .printed = "archive stop/waiting\n", .state = .stopped },
        .{ .printed = "archive start/pre-start, process 1234\n", .state = .changing },
        .{ .printed = "archive stop/killed, process 1234\n", .state = .changing },
        .{ .printed = "archive stop/post-stop\n", .state = .changing },
        .{ .printed = printed_of_unknown, .state = null },
        .{ .printed = "archive\n", .state = null },
        .{ .printed = "archiver stop/waiting\n", .state = null },
        .{ .printed = "dpmd stop/waiting\n", .state = null },
    };
    for (cases) |case| {
        const status = status_in(case.printed, "archive");
        const state: ?State = if (status) |s| state_from(s) else null;
        try std.testing.expectEqual(case.state, state);
    }
}
