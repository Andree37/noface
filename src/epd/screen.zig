//! The screen noface draws on, on any e-ink reader: pixels in memory the framebuffer
//! maps, and refreshes asked of its panel by what they're for (`Refresh`). How a refresh
//! is sent, and which waveform does it, is the panel driver's (`P`, a module in
//! src/panels/ conforming to platform/contracts.zig `Panel`); src/platform.zig picks it.
//!
//! The screen owns the one update in flight: each is waited for before the next is
//! sent, as two at once can collide in the driver. One thread, started with the screen,
//! waits for each (`Waiter`), so whoever sent it can do other work meanwhile and look
//! whether it has finished (`show_ahead`).
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const check = @import("../base/check.zig");
const fb = @import("fb.zig");
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const device = @import("../model/device.zig");

/// What a screen asks the panel for. Which waveform does it is the panel's business.
pub const Refresh = enum {
    /// A new page of text: sharp, quick, no flash. Only black and white change cleanly:
    /// a gray coming or going blinks black first, with this or any other waveform
    page,
    screen, // A whole new screen in all its grays, like the library or a cover
    flash, // The same, with the flash that clears any ghost of what was there
    quick, // Following a finger: fast, and only black and white settle cleanly
    /// A slider following a finger: the fastest there is, and clean only between black
    /// and white, so its strip is made pure black and white first (by a `quick`).
    slide,
    clock, // Small text such as the clock, without a flash
    clean, // Settling an area after a drag, its smooth edges back
};

/// Part of the screen a refresh covers, in its pixels.
pub const Area = struct { left: u32, top: u32, width: u32, height: u32 };

pub const Size = fb.Size;
pub const OpenError = fb.OpenError;
pub const SendError = error{SendUpdate};
pub const WaitError = error{WaitComplete};
pub const StartError = std.Thread.SpawnError;
pub const ShowError = SendError || WaitError;

/// Work done ahead of the reader while a refresh is in flight, such as the pages either
/// side of the one shown: as many steps as fit before the refresh finishes
/// (`Screen.show_ahead`), so they never hold it up by more than the one step running as
/// it ends, and the rest one a tick, by the screen whose work it is (`step`), until the
/// work says it's done or its steps run out. Owned by that screen.
pub const Ahead = struct {
    steps_left: u32 = 0,

    /// What a step does: one piece of the work, and whether any is left after it; and
    /// the most steps the work takes, after which it's dropped.
    pub const Work = struct {
        context: *anyopaque,
        step: *const fn (context: *anyopaque) bool,
        steps_max: u32,
    };

    /// Whether any of the work is left to do.
    pub fn pending(ahead: *const Ahead) bool {
        return ahead.steps_left > 0;
    }

    /// The work begun again, in its most steps: for a page just shown, or those around
    /// it to look at again.
    pub fn begin(ahead: *Ahead, work: Work) void {
        assert(work.steps_max > 0);
        ahead.steps_left = work.steps_max;
        assert(ahead.pending());
    }

    /// One step of `work`, if any are left: false once it's done, or out of steps.
    pub fn step(ahead: *Ahead, work: Work) bool {
        if (ahead.steps_left == 0) return false;
        ahead.steps_left -= 1;
        if (!work.step(work.context)) ahead.steps_left = 0;
        return ahead.pending();
    }

    /// The work dropped: what it was for has gone.
    pub fn stop(ahead: *Ahead) void {
        ahead.steps_left = 0;
        assert(!ahead.pending());
    }
};

/// When each part of a refresh shown with work ahead ended (`Screen.show_ahead`): its
/// update queued, the work done meanwhile, and the refresh finished.
pub const Shown = struct { queued_us: u64, ahead_us: u64, done_us: u64 };

/// The one thread that waits for the panel's refreshes, so the screen can tell whether
/// the one in flight has finished without waiting for it (`in_flight_done`): the driver
/// only has a wait that blocks. Started once, before memory is sealed, as a thread's
/// stack is memory asked of the system; it lives as long as noface. Each update sent is
/// posted to it by its marker, and it says when each finished, in two words a futex
/// sleeps on.
const Waiter = struct {
    /// The marker of the update to wait for next: what the waiter sleeps on. Markers
    /// count up from the driver's first, above `none`.
    posted: std.atomic.Value(u32) = .init(none),
    /// The marker of the last update the driver said finished: what a caller waiting
    /// for one sleeps on.
    finished: std.atomic.Value(u32) = .init(none),
    /// Whether the driver said that one finished well, written before `finished`.
    finished_ok: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    /// No marker: none posted, or none finished, yet.
    const none: u32 = 0;
    /// Posted to end the waiter (`Screen.stop_waiter`): never a marker sent.
    const stop: u32 = std.math.maxInt(u32);

    fn post(w: *Waiter, marker: u32) void {
        assert(w.thread != null);
        assert(marker > w.posted.load(.monotonic)); // Markers count up, `stop` last
        w.posted.store(marker, .release);
        linux.futex_wake(&w.posted);
    }

    /// Waits until the driver has said update `marker` finished, and returns whether
    /// it said it finished well.
    fn wait_for(w: *Waiter, marker: u32) bool {
        assert(w.thread != null);
        assert(marker == w.posted.load(.monotonic)); // The one in flight, posted
        // Until the waiter says so: each wake looks again, as one may come for nothing
        // Unbounded: the driver's wait always returns, and the waiter says so then
        while (true) {
            const finished = w.finished.load(.acquire);
            if (finished == marker) break;
            assert(finished < marker); // Never one not posted yet
            linux.futex_wait(&w.finished, finished);
        }
        return w.finished_ok.load(.monotonic);
    }

    /// Whether the driver has said update `marker` finished: never blocks.
    fn has_finished(w: *const Waiter, marker: u32) bool {
        assert(w.thread != null);
        return w.finished.load(.acquire) == marker;
    }
};

/// The screen, its refreshes sent by panel driver `P`.
pub fn Screen(comptime P: type) type {
    comptime assert(P.marker_first > Waiter.none); // Never a marker the driver keeps for none
    comptime assert(P.done_kept_max > 0); // A collect takes at least one
    return struct {
        const S = @This();

        fd: ?i32, // The display's device; null for a screen in memory only
        map: []align(4096) u8,
        pixels: []u8, // The visible page only
        width: u32,
        height: u32,
        stride: u32,
        next_marker: u32 = P.marker_first,
        in_flight: ?u32 = null, // The update sent and not yet waited for (`send_area`)
        done_unread: u32 = 0, // Finished since the driver's were collected (`collect_done`)
        waiter: Waiter = .{}, // Its thread holds its address: the screen never moves
        updates: u32 = 0, // Updates sent: a scenario test checks what was redrawn

        /// The framebuffer, if its driver is `P`'s.
        pub fn open() OpenError!S {
            return from_mapped(S, try fb.open(P.accepts));
        }

        /// Lets go of the display opened by `open`: for a program that only flashes it.
        pub fn close(s: *S) void {
            close_screen(S, s);
        }

        /// A screen in memory only, for scenario tests: updates are counted, not shown.
        pub fn fake(alloc: std.mem.Allocator, width: u32, height: u32) !S {
            return fake_screen(S, alloc, width, height);
        }

        /// Starts the waiter (`Waiter`): once, at startup, with the screen where it stays.
        pub fn start_waiter(s: *S) StartError!void {
            return start_screen_waiter(P, S, s);
        }

        /// Queue a whole-screen refresh of the kind asked for, and return its marker.
        pub fn show(s: *S, r: Refresh) SendError!u32 {
            return s.show_region(0, 0, s.width, s.height, r);
        }

        /// Queue a refresh of part of the screen, and return its marker.
        pub fn show_region(s: *S, left: u32, top: u32, w: u32, h: u32, r: Refresh) SendError!u32 {
            return send_area(P, S, s, .{ .left = left, .top = top, .width = w, .height = h }, r);
        }

        /// Waits for update `marker`, the one in flight, to finish.
        pub fn wait_complete(s: *S, marker: u32) WaitError!void {
            return wait_marker(P, S, s, marker);
        }

        /// Waits for the update in flight, if any: for a screen ending as one may still be.
        pub fn settle(s: *S) WaitError!void {
            return if (s.in_flight) |marker| wait_marker(P, S, s, marker);
        }

        /// A whole-screen refresh, `work` done a step at a time while it runs (`Ahead`).
        pub fn show_ahead(s: *S, r: Refresh, ahead: *Ahead, work: Ahead.Work) ShowError!Shown {
            return show_with_ahead(S, s, r, ahead, work);
        }

        /// The whole screen flashed, from none held: for the launcher handing it back.
        pub fn flash_whole() void {
            flash_screen(S);
        }
    };
}

/// A screen `S` over the framebuffer `mapped`.
fn from_mapped(comptime S: type, mapped: fb.Mapped) S {
    const screen: S = .{
        .fd = mapped.fd,
        .map = mapped.map,
        .pixels = mapped.pixels,
        .width = mapped.width,
        .height = mapped.height,
        .stride = mapped.stride,
    };
    assert(screen.fd != null);
    assert(screen.pixels.len == screen.height * screen.stride);
    return screen;
}

fn close_screen(comptime S: type, s: *S) void {
    const fd = s.fd.?; // Opened, not made in memory
    assert(s.map.len > 0);
    assert(s.waiter.thread == null); // Only a screen without one is let go of
    _ = linux.munmap(s.map.ptr, s.map.len); // Ignored: mapped whole by `open`
    _ = linux.close(fd); // Ignored: nothing was written through it
    s.fd = null;
}

fn fake_screen(comptime S: type, alloc: std.mem.Allocator, width: u32, height: u32) !S {
    assert(width > 0);
    assert(height > 0);
    // As a real screen of that size: one the interface isn't laid out for is refused
    if (!fb.supported_size(width, height)) return error.UnsupportedScreenSize;
    const map = try alloc.alignedAlloc(u8, .fromByteUnits(4096), width * height);
    @memset(map, 0xff);
    const screen: S = .{
        .fd = null,
        .map = map,
        .pixels = map,
        .width = width,
        .height = height,
        .stride = width,
    };
    assert(screen.pixels.len == screen.height * screen.stride);
    return screen;
}

/// The waiter's stack: the standard library's own size. It makes one call to the driver
/// at a time, but a C library's threads also hold its thread-local storage on the stack,
/// and refuse a stack smaller than that and its own least (glibc refused 64 KiB in a
/// test binary); the size is only reserved, the waiter touching a few pages of it.
const waiter_stack_bytes = std.Thread.SpawnConfig.default_stack_size;

fn start_screen_waiter(comptime P: type, comptime S: type, s: *S) StartError!void {
    assert(s.waiter.thread == null); // Once
    const fd = s.fd orelse return; // In memory: nothing to wait on, done as it's sent
    assert(fd >= 0);
    assert(s.in_flight == null); // Started before anything is sent
    const config: std.Thread.SpawnConfig = .{ .stack_size = waiter_stack_bytes };
    s.waiter.thread = try std.Thread.spawn(config, wait_each(P), .{ fd, &s.waiter });
}

/// Ends the waiter, once nothing is in flight: for a test, as noface's lives as long.
fn stop_screen_waiter(comptime S: type, s: *S) void {
    assert(s.in_flight == null); // Nothing left for it to wait for
    const thread = s.waiter.thread.?;
    s.waiter.post(Waiter.stop);
    thread.join();
    s.waiter = .{};
    assert(s.waiter.thread == null);
}

/// The waiter's loop, on its own thread, for panel driver `P`: each update posted
/// waited for in turn, and said finished, until it's told to stop.
fn wait_each(comptime P: type) fn (i32, *Waiter) void {
    comptime assert(@TypeOf(P.wait) == fn (i32, u32) bool);
    return struct {
        fn run(fd: i32, w: *Waiter) void {
            assert(fd >= 0);
            var seen: u32 = Waiter.none;
            // Unbounded: as long as noface runs, each post waited on, until `stop`
            while (true) {
                const marker = w.posted.load(.acquire);
                if (marker == Waiter.stop) return;
                if (marker == seen) {
                    linux.futex_wait(&w.posted, seen);
                    continue;
                }
                assert(marker > seen); // One at a time, each waited for before the next
                seen = marker;
                w.finished_ok.store(P.wait(fd, marker), .monotonic);
                w.finished.store(marker, .release);
                linux.futex_wake(&w.finished);
            }
        }
    }.run;
}

/// Sends refresh `r` of `area` to panel `P`, as the next marker, which it returns.
fn send_area(comptime P: type, comptime S: type, s: *S, area: Area, r: Refresh) SendError!u32 {
    const region = "screen update {d},{d} {d}x{d}";
    const where = .{ area.left, area.top, area.width, area.height };
    check.thatf(area.width > 0, region ++ " has a width", where);
    check.thatf(area.height > 0, region ++ " has a height", where);
    check.thatf(area.left + area.width <= s.width, region ++ " inside the screen's width", where);
    check.thatf(area.top + area.height <= s.height, region ++ " inside the screen's height", where);
    // Never two at once: the one before was waited for by whoever sent it
    check.thatf(s.in_flight == null, region ++ " sent with none in flight", where);
    const marker = s.next_marker;
    assert(marker >= P.marker_first);
    assert(marker < Waiter.stop);
    s.next_marker += 1;
    s.updates += 1;
    const fd = s.fd orelse {
        s.in_flight = marker; // In memory: nothing to send, but waited for all the same
        return marker;
    };
    collect_done(P, S, s, fd);
    if (!P.send(fd, area, r, marker)) return error.SendUpdate;
    s.in_flight = marker;
    if (s.waiter.thread != null) s.waiter.post(marker);
    return marker;
}

/// Collects the markers the driver keeps of the updates finished: kept for whoever
/// reads them, who is paused while noface runs, and unread they fill the driver's queue
/// (P.collect). A collect waits until one is queued, so it's made only once as many
/// have finished as one takes, and only while the driver keeps them (`P.keeps_done`):
/// the queue stays well inside its size, and only that many updates in a row that had
/// nothing to change, which the driver doesn't queue, would make it wait out the
/// driver's time. One that fails is made again before the next update: never given up.
fn collect_done(comptime P: type, comptime S: type, s: *S, fd: i32) void {
    assert(fd >= 0);
    assert(s.in_flight == null); // Every update sent before has finished
    if (s.done_unread < P.done_kept_max) return;
    if (!P.keeps_done(fd)) {
        s.done_unread = 0; // None kept of those: nothing to collect
        return;
    }
    const collected = P.collect(fd) catch |err| {
        // Said on the device, never in a test, where it would read as a failure
        if (!builtin.is_test) {
            std.debug.print("screen: updates done not collected: {s}\n", .{@errorName(err)});
        }
        return;
    };
    assert(collected <= P.done_kept_max);
    // A collect that took as many as it can may have left more: the next takes them
    if (collected < P.done_kept_max) s.done_unread = 0;
}

fn wait_marker(comptime P: type, comptime S: type, s: *S, marker: u32) WaitError!void {
    // Only the update in flight is waited for, and once
    assert(marker >= P.marker_first);
    assert(marker < s.next_marker);
    check.thatf(s.in_flight == marker, "screen update {d} waited for in flight", .{marker});
    s.in_flight = null;
    const fd = s.fd orelse return; // In memory: nothing to wait for
    const ok = if (s.waiter.thread != null) s.waiter.wait_for(marker) else P.wait(fd, marker);
    if (!ok) return error.WaitComplete;
    s.done_unread += 1;
}

/// Whether the update in flight has finished, or none is: never blocks.
fn in_flight_done(comptime S: type, s: *const S) bool {
    const marker = s.in_flight orelse return true;
    if (s.fd == null) return true; // In memory: done as it's sent
    // Only a screen with a waiter can tell without waiting
    assert(s.waiter.thread != null);
    return s.waiter.has_finished(marker);
}

fn show_with_ahead(
    comptime S: type,
    s: *S,
    r: Refresh,
    ahead: *Ahead,
    work: Ahead.Work,
) ShowError!Shown {
    assert(work.steps_max > 0);
    const marker = try s.show(r);
    const queued_us = os.now_us();
    ahead.begin(work);
    // As many steps as the refresh's time allows, each looked at once it's done: the
    // rest are the screen's, a tick at a time
    for (0..work.steps_max) |_| {
        if (in_flight_done(S, s)) break;
        if (!ahead.step(work)) break;
    }
    const ahead_us = os.now_us();
    try s.wait_complete(marker);
    const shown: Shown = .{ .queued_us = queued_us, .ahead_us = ahead_us, .done_us = os.now_us() };
    assert(shown.queued_us <= shown.ahead_us); // The monotonic clock, read in turn
    assert(shown.ahead_us <= shown.done_us);
    return shown;
}

/// Each failure is said, not returned: on the way out there's nothing to do but go on.
fn flash_screen(comptime S: type) void {
    var screen = S.open() catch |err| {
        std.debug.print("restore: no screen to flash ({s})\n", .{@errorName(err)});
        return;
    };
    defer screen.close();
    const marker = screen.show(.flash) catch |err| {
        std.debug.print("restore: flash not sent ({s})\n", .{@errorName(err)});
        return;
    };
    screen.wait_complete(marker) catch |err| {
        std.debug.print("restore: flash not finished ({s})\n", .{@errorName(err)});
    };
    assert(screen.fd != null); // Let go of as it returns
}

/// A panel driver that sends nothing, for the tests below: it keeps each update
/// finished for collecting, and its waits can be held until a test lets them go.
const NoPanel = struct {
    pub const marker_first: u32 = 1;
    pub const done_kept_max: u32 = 2;

    /// While 1, a wait waits: a refresh still running.
    var held: std.atomic.Value(u32) = .init(0);
    /// The updates finished and kept, not yet collected.
    var kept: u32 = 0;
    var collects: u32 = 0;
    var keeps = true;
    var collect_fails = false;

    pub fn accepts(name: []const u8) bool {
        return name.len == 0;
    }
    pub fn send(fd: i32, area: Area, r: Refresh, marker: u32) bool {
        _ = .{ fd, area, r, marker };
        return true;
    }
    pub fn wait(fd: i32, marker: u32) bool {
        assert(fd >= 0);
        assert(marker >= marker_first);
        // Bounded by the test letting it go
        while (held.load(.acquire) == 1) linux.futex_wait(&held, 1);
        if (keeps) kept += 1;
        return true;
    }
    pub fn keeps_done(fd: i32) bool {
        assert(fd >= 0);
        return keeps;
    }
    pub fn collect(fd: i32) error{CollectFailed}!u32 {
        assert(fd >= 0);
        collects += 1;
        if (collect_fails) return error.CollectFailed;
        const taken = @min(kept, done_kept_max);
        kept -= taken;
        return taken;
    }

    fn reset() void {
        held.store(0, .release);
        kept = 0;
        collects = 0;
        keeps = true;
        collect_fails = false;
    }
};

test "a screen in memory is refused at a size noface isn't laid out for" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    const refused = Screen(NoPanel).fake(allocator, own.height_px + 1, own.width_px);
    try std.testing.expectError(error.UnsupportedScreenSize, refused);
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    try std.testing.expectEqual(own.width_px, screen.width);
    const marker = try screen.show(.page);
    try std.testing.expectEqual(@as(?u32, marker), screen.in_flight);
    try screen.wait_complete(marker);
    try std.testing.expectEqual(@as(?u32, null), screen.in_flight);
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
}

test "the waiter says a refresh is done only once the driver's wait returns" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    defer screen.fd = null;
    NoPanel.reset();
    defer NoPanel.reset();
    screen.fd = 0; // NoPanel reads nothing from it
    try screen.start_waiter();
    defer stop_screen_waiter(Screen(NoPanel), &screen);
    try std.testing.expect(in_flight_done(Screen(NoPanel), &screen)); // None in flight
    // The driver still refreshing: not done, however often it's asked
    NoPanel.held.store(1, .release);
    const marker = try screen.show(.page);
    try std.testing.expect(!in_flight_done(Screen(NoPanel), &screen));
    try std.testing.expect(!in_flight_done(Screen(NoPanel), &screen));
    NoPanel.held.store(0, .release);
    linux.futex_wake(&NoPanel.held);
    try screen.wait_complete(marker);
    try std.testing.expect(in_flight_done(Screen(NoPanel), &screen));
    // The next one, waited for without being asked about first
    try screen.wait_complete(try screen.show(.screen));
    try std.testing.expectEqual(@as(?u32, null), screen.in_flight);
}

/// Work for the test below: steps until it has done `steps`, counting them.
const TestWork = struct {
    done: u32 = 0,
    steps: u32,

    fn step(context: *anyopaque) bool {
        const w: *TestWork = @ptrCast(@alignCast(context));
        assert(w.done < w.steps);
        w.done += 1;
        return w.done < w.steps;
    }
};

test "work ahead runs while the refresh does, the rest a step at a time after" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    var work: TestWork = .{ .steps = 3 };
    var ahead: Ahead = .{};
    const as_work: Ahead.Work = .{ .context = &work, .step = TestWork.step, .steps_max = 5 };
    // A screen in memory is done at once: every step is left for after
    const shown = try screen.show_ahead(.page, &ahead, as_work);
    try std.testing.expect(shown.queued_us <= shown.done_us);
    try std.testing.expectEqual(@as(u32, 0), work.done);
    try std.testing.expect(ahead.pending());
    try std.testing.expect(ahead.step(as_work));
    try std.testing.expect(ahead.step(as_work));
    try std.testing.expect(!ahead.step(as_work)); // Its last: nothing left
    try std.testing.expect(!ahead.pending());
    try std.testing.expectEqual(@as(u32, 3), work.done);
    // Out of steps before the work is done: dropped all the same
    work = .{ .steps = 3 };
    var one_step = as_work;
    one_step.steps_max = 1;
    ahead.begin(one_step);
    try std.testing.expect(!ahead.step(as_work));
    try std.testing.expectEqual(@as(u32, 1), work.done);
}

test "the updates done are collected once a collect's worth finished, and never given up" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    defer screen.fd = null;
    NoPanel.reset();
    defer NoPanel.reset();
    screen.fd = 0; // NoPanel reads nothing from it, and is waited for in place
    // Fewer finished than a collect takes: none made
    try screen.wait_complete(try screen.show(.page));
    try screen.wait_complete(try screen.show(.page));
    try std.testing.expectEqual(@as(u32, 0), NoPanel.collects);
    // As many as it takes: collected before the next, which then finishes too
    try screen.wait_complete(try screen.show(.page));
    try std.testing.expectEqual(@as(u32, 1), NoPanel.collects);
    try std.testing.expectEqual(@as(u32, 1), NoPanel.kept);
    // A collect that fails is made again before each next update, not latched off
    NoPanel.collect_fails = true;
    try screen.wait_complete(try screen.show(.page));
    try screen.wait_complete(try screen.show(.page));
    try std.testing.expectEqual(@as(u32, 3), NoPanel.collects);
    NoPanel.collect_fails = false;
    try screen.wait_complete(try screen.show(.page)); // Takes as many as it can
    try screen.wait_complete(try screen.show(.page)); // And the rest after
    try std.testing.expectEqual(@as(u32, 5), NoPanel.collects);
    try std.testing.expectEqual(@as(u32, 1), NoPanel.kept);
    // A driver that keeps none (its night or fast modes) is never collected from,
    // which would wait out its time; once it keeps them again, they're collected
    NoPanel.keeps = false;
    for (0..2 * NoPanel.done_kept_max) |_| try screen.wait_complete(try screen.show(.page));
    try std.testing.expectEqual(@as(u32, 5), NoPanel.collects);
    NoPanel.keeps = true;
    for (0..NoPanel.done_kept_max) |_| try screen.wait_complete(try screen.show(.page));
    try std.testing.expectEqual(@as(u32, 6), NoPanel.collects);
}
