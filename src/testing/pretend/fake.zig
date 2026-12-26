//! The pretend reader for the scenario tests (src/pretend/): a device whose own software
//! answers nothing. Every program noface asks it to run is recorded, a line each, as
//! the fake Kindle records them (testing/kindle/fake.zig), and none starts. Its control
//! program keeps whether it's held awake, as a real device would.
const std = @import("std");
const assert = std.debug.assert;
const process = @import("../../sys/process.zig");
const world = @import("../world.zig");
/// What a pretend fetch's script gives when nothing was fetched: its `test -s` failing.
const nothing_fetched: u32 = 1;
const control = @import("../../pretend/control.zig");

pub const FakePretend = struct {
    alloc: std.mem.Allocator,
    /// Every command asked of it, a line each, its arguments as given.
    transcript: std.ArrayList(u8) = .empty,
    /// The scenario's folder, as it appears in arguments: written `$RUN` in `transcript`.
    run_dir: []const u8 = "",
    /// The web its fetches reach.
    web: world.Web = .{},
    /// More was asked than `calls_bytes_max` holds: the scenario fails, rather than
    /// compare a transcript cut short.
    calls_overflow: bool = false,
    /// Held awake, as its control program was last told (`pretend-ctl awake <0|1>`).
    awake: bool = false,

    /// The most a scenario's transcript holds, all its runs together.
    pub const calls_bytes_max: u32 = 4 << 20;

    pub fn init(alloc: std.mem.Allocator) error{OutOfMemory}!FakePretend {
        const p: FakePretend = .{ .alloc = alloc };
        assert(p.transcript.items.len == 0);
        assert(!p.calls_overflow);
        return p;
    }

    /// Routes every program noface starts to this reader, until `release`.
    pub fn install(p: *FakePretend) void {
        assert(process.fake == null); // One pretend device at a time
        process.fake = .{
            .ctx = p,
            .answer = answer,
            .read = read_file,
            .file = no_file,
            .list = list_dir,
            .spawned = spawned,
        };
        assert(process.fake.?.ctx == @as(*anyopaque, p));
    }

    pub fn release(p: *FakePretend) void {
        assert(process.fake != null); // Released once, after install
        assert(process.fake.?.ctx == @as(*anyopaque, p));
        process.fake = null;
    }

    /// Its own software has none of the features the world starts (src/pretend/family.zig
    /// declares none), so only the folder is kept: written `$RUN` in the transcript.
    pub fn start(
        p: *FakePretend,
        device: *const world.Device,
        web: world.Web,
        run_dir: []const u8,
    ) world.StartError!void {
        assert(p.transcript.items.len == 0); // Nothing asked of it yet
        assert(run_dir.len > 0);
        _ = device;
        p.run_dir = run_dir;
        p.web = web;
    }

    /// Every command asked of it, or null once more was asked than a transcript holds.
    pub fn calls(p: *const FakePretend) ?[]const u8 {
        assert(p.transcript.items.len <= calls_bytes_max);
        if (p.calls_overflow) return null;
        return p.transcript.items;
    }

    /// Nothing of any feature: it has none.
    pub fn seen(p: *const FakePretend) world.Seen {
        assert(p.transcript.items.len <= calls_bytes_max);
        return .{};
    }

    /// Whether its control program was last told to hold it awake.
    pub fn held_awake(p: *const FakePretend) bool {
        assert(p.transcript.items.len <= calls_bytes_max);
        assert(p.transcript.capacity >= p.transcript.items.len);
        return p.awake;
    }

    /// Keeps what its control program is told of staying awake: `pretend-ctl awake 1`
    /// holds it, `0` lets it go. Any other command changes nothing it keeps.
    fn note_awake(p: *FakePretend, argv: []const []const u8) void {
        assert(argv.len > 0);
        if (argv.len != 3) return;
        if (!std.mem.eql(u8, argv[0], std.mem.span(control.program))) return;
        if (!std.mem.eql(u8, argv[1], "awake")) return;
        p.awake = std.mem.eql(u8, argv[2], "1");
    }

    /// Adds `argv` to the transcript as a line, the scenario's folder written `$RUN`.
    fn record(p: *FakePretend, argv: []const []const u8) void {
        assert(argv.len > 0);
        assert(p.transcript.items.len <= calls_bytes_max);
        if (p.calls_overflow) return;
        var bytes: u64 = 1; // The line's end
        for (argv) |argument| bytes += argument.len + 1;
        if (p.transcript.items.len + bytes > calls_bytes_max) {
            p.calls_overflow = true;
            return;
        }
        for (argv, 0..) |argument, i| {
            if (i > 0) p.append(" ");
            p.append_argument(argument);
        }
        p.append("\n");
    }

    /// `argument`, the scenario's folder in it written `$RUN`: never longer than given,
    /// as the folder's name is longer than that.
    fn append_argument(p: *FakePretend, argument: []const u8) void {
        assert(p.run_dir.len == 0 or p.run_dir.len > run_mark.len);
        const before = p.transcript.items.len;
        var rest = argument;
        // Bounded: each pass takes at least the folder's length, or ends
        for (0..argument.len + 1) |_| {
            const at = if (p.run_dir.len > 0) std.mem.indexOf(u8, rest, p.run_dir) else null;
            const found = at orelse break;
            p.append(rest[0..found]);
            p.append(run_mark);
            rest = rest[found + p.run_dir.len ..];
        }
        p.append(rest);
        assert(p.calls_overflow or p.transcript.items.len - before <= argument.len);
    }

    /// The scenario's folder, as the transcript writes it.
    const run_mark = "$RUN";

    fn append(p: *FakePretend, bytes: []const u8) void {
        assert(p.transcript.items.len + bytes.len <= calls_bytes_max);
        p.transcript.appendSlice(p.alloc, bytes) catch {
            p.calls_overflow = true;
        };
        assert(p.calls_overflow or p.transcript.items.len <= calls_bytes_max);
    }

    /// Every command is recorded, and answered with nothing.
    fn answer(ctx: *anyopaque, argv: []const []const u8, out: []u8) ?u32 {
        const p: *FakePretend = @ptrCast(@alignCast(ctx));
        assert(out.len > 0);
        assert(p.transcript.items.len <= calls_bytes_max);
        if (argv.len == 0) return null;
        p.record(argv);
        p.note_awake(argv);
        return null;
    }

    /// No device files of its own.
    fn read_file(ctx: *anyopaque, path: []const u8, out: []u8) ?u32 {
        assert(path.len > 0);
        assert(out.len > 0);
        _ = ctx;
        return null;
    }

    /// No device files of its own.
    fn no_file(ctx: *anyopaque, path: []const u8) ?[:0]const u8 {
        assert(path.len > 0);
        assert(@intFromPtr(ctx) != 0);
        return null;
    }

    /// No device folders of its own.
    fn list_dir(ctx: *anyopaque, dir: []const u8) []const []const u8 {
        assert(dir.len > 0);
        assert(@intFromPtr(ctx) != 0);
        return &.{};
    }

    /// A program `spawn` would have started: recorded, and none starts; a fetch ends at
    /// once from the scenario's web, an address with no page as nothing fetched (1,
    /// pretend/downloads.zig `failure_of`).
    fn spawned(ctx: *anyopaque, argv: []const []const u8) ?u32 {
        const p: *FakePretend = @ptrCast(@alignCast(ctx));
        assert(argv.len > 0);
        p.record(argv);
        return p.web.ran(argv, nothing_fetched);
    }
};

test "the pretend reader answers nothing and records every command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try FakePretend.init(arena.allocator());
    p.install();
    defer p.release();
    var out: [8]u8 = undefined;
    const fake = process.fake.?;
    try std.testing.expectEqual(@as(?u32, null), fake.answer(fake.ctx, &.{ "ctl", "on" }, &out));
    try std.testing.expectEqual(@as(?u32, null), fake.spawned(fake.ctx, &.{"watch"}));
    try std.testing.expectEqualStrings("ctl on\nwatch\n", p.transcript.items);
    try std.testing.expect(!p.held_awake());
}

test "the pretend reader is held awake as its control program was last told" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try FakePretend.init(arena.allocator());
    p.install();
    defer p.release();
    var out: [8]u8 = undefined;
    const fake = process.fake.?;
    const program = std.mem.span(control.program);
    _ = fake.answer(fake.ctx, &.{ program, "awake", "1" }, &out);
    try std.testing.expect(p.held_awake());
    _ = fake.answer(fake.ctx, &.{ program, "light", "1" }, &out);
    try std.testing.expect(p.held_awake());
    _ = fake.answer(fake.ctx, &.{ program, "awake", "0" }, &out);
    try std.testing.expect(!p.held_awake());
}
