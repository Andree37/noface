//! The screen noface draws on, on any e-ink reader: pixels in memory the framebuffer maps,
//! and refreshes asked of its panel by what they're for (`Refresh`), one in flight at a time.
//! The panel driver `P` (src/panels/, conforming to platform/contracts.zig `Panel`) sends
//! them. How it all works together: docs/ARCHITECTURE.md, "How the screen is refreshed".
const std = @import("std");
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.screen);
const assert = std.debug.assert;
const check = @import("../base/check.zig");
const geometry = @import("../base/geometry.zig");
const fb = @import("fb.zig");
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const wake_pipe = @import("../sys/wake_pipe.zig");
const WakePipe = wake_pipe.WakePipe;
const device = @import("../model/device.zig");

/// What a screen asks the panel for. Which waveform does it is the panel's business.
pub const Refresh = enum {
    /// A new page of text: sharp, quick, no flash, clean between black and white alone.
    page,
    /// A whole new screen in all its grays, like the library or a cover.
    screen,
    /// A whole new screen, with the flash that clears any ghost of what was there.
    flash,
    /// Following a finger: fast, and only black and white settle cleanly.
    quick,
    /// A slider following a finger: the fastest there is, over a strip a `quick` made pure
    /// black and white.
    slide,
    /// Small text such as the clock, without a flash.
    clock,
    /// Settling an area after a drag, its smooth edges back.
    clean,
};

/// The rectangle a refresh covers, in the screen's pixels.
pub const Area = geometry.Rect;

/// How a driver's wait for an update ended: the update finished, a signal cut the wait
/// short with the update perhaps still running, or the driver said it failed.
pub const Waited = enum { done, interrupted, failed };

/// What reading a driver's queue of updates done took: how many, and whether the driver showed
/// that none were left.
pub const Collected = struct { count: u32 = 0, emptied: bool = false };

/// The most times a wait for one update is made again after a signal (TERM, INT, HUP) cut
/// it short: past this it's said to have failed.
pub const interrupts_max: u32 = 64;

pub const Size = fb.Size;
pub const OpenError = fb.OpenError;
pub const SendError = error{SendUpdate};
pub const WaitError = error{WaitComplete};
pub const StartError = std.Thread.SpawnError || wake_pipe.Error;
pub const ShowError = SendError || WaitError;

/// A part of the screen drawn already, to refresh as soon as the panel is free
/// (`Screen.show_soon`), and the refresh it was asked for with.
pub const Soon = struct { area: Area, refresh: Refresh };

/// Whether `outer` covers `inner` whole: a refresh of it shows all of `inner` too.
fn covers(outer: Area, inner: Area) bool {
    return std.meta.eql(outer.joined(inner), outer);
}

/// What was asked to be shown soon and not sent yet, in the order it's sent: at most one
/// area of each kind of refresh, none over another (docs/ARCHITECTURE.md).
pub const Kept = struct {
    areas: [kinds_count]Soon = undefined,
    count: u32 = 0,

    /// The kinds of refresh there are: the most areas kept, one of each.
    pub const kinds_count: u32 = std.enums.values(Refresh).len;

    /// Whether nothing is kept.
    pub fn empty(k: *const Kept) bool {
        return k.count == 0;
    }

    /// The area kept first: the next to send.
    pub fn first(k: *const Kept) ?Soon {
        k.invariants();
        if (k.count == 0) return null;
        return k.areas[0];
    }

    /// `soon` kept, joined with its kind's: false, and all left as it was, when that would
    /// reach over part of another kind's area.
    fn keep(k: *Kept, soon: Soon) bool {
        k.invariants();
        assert(soon.area.w > 0);
        assert(soon.area.h > 0);
        if (k.inside_other(soon.area, soon.refresh)) return true;
        const own: ?Soon = for (k.areas[0..k.count]) |kept| {
            if (kept.refresh == soon.refresh) break kept;
        } else null;
        const area = if (own) |kept| kept.area.joined(soon.area) else soon.area;
        if (k.reaches_part_of_other(area, soon.refresh)) return false;
        if (own) |kept| assert(covers(area, kept.area));
        const place = k.first_covered(area);
        k.drop_covered(area);
        assert(place <= k.count);
        assert(k.count < kinds_count);
        std.mem.copyBackwards(Soon, k.areas[place + 1 .. k.count + 1], k.areas[place..k.count]);
        k.areas[place] = .{ .area = area, .refresh = soon.refresh };
        k.count += 1;
        k.invariants();
        return true;
    }

    /// Whether `area`, sent by `refresh`, reaches over an area kept of another kind without
    /// covering it whole.
    fn reaches_part_of_other(k: *const Kept, area: Area, refresh: Refresh) bool {
        assert(area.w > 0);
        assert(area.h > 0);
        for (k.areas[0..k.count]) |other| {
            if (other.refresh == refresh) continue;
            if (area.overlaps(other.area) and !covers(area, other.area)) return true;
        }
        return false;
    }

    /// Whether `area` lies wholly inside an area kept of another kind than `refresh`.
    fn inside_other(k: *const Kept, area: Area, refresh: Refresh) bool {
        assert(area.w > 0);
        assert(area.h > 0);
        for (k.areas[0..k.count]) |other| {
            if (other.refresh != refresh and covers(other.area, area)) return true;
        }
        return false;
    }

    /// Where the first area kept that `area` covers is: past the last for none.
    fn first_covered(k: *const Kept, area: Area) u32 {
        assert(k.count <= kinds_count);
        for (k.areas[0..k.count], 0..) |kept, i| {
            if (covers(area, kept.area)) return @intCast(i);
        }
        return k.count;
    }

    /// The first area let go of, as it's sent.
    fn drop_first(k: *Kept) void {
        assert(k.count > 0);
        k.invariants();
        std.mem.copyForwards(Soon, k.areas[0 .. k.count - 1], k.areas[1..k.count]);
        k.count -= 1;
    }

    /// Every area `area` covers let go of, the rest kept in order: a refresh of `area` shows
    /// what the framebuffer holds of them.
    fn drop_covered(k: *Kept, area: Area) void {
        k.invariants();
        const count_before = k.count;
        var left: u32 = 0;
        for (k.areas[0..count_before]) |soon| {
            if (covers(area, soon.area)) continue;
            k.areas[left] = soon;
            left += 1;
        }
        k.count = left;
        assert(k.count <= count_before);
        k.invariants();
    }

    /// At most one area of each kind, each with something to show, and none over another.
    fn invariants(k: *const Kept) void {
        assert(k.count <= kinds_count);
        for (k.areas[0..k.count], 0..) |soon, i| {
            assert(soon.area.w > 0);
            assert(soon.area.h > 0);
            for (k.areas[i + 1 .. k.count]) |later| {
                assert(later.refresh != soon.refresh);
                assert(!later.area.overlaps(soon.area));
            }
        }
    }
};

/// Work done ahead of the reader while a refresh is in flight (`Screen.show_ahead`), what's
/// left of it a step a tick after. Owned by the screen whose work it is.
pub const Ahead = struct {
    steps_left: u32 = 0,

    /// What a step does, and the most pieces the work takes, after which it's dropped.
    pub const Work = struct {
        context: *anyopaque,
        step: *const fn (context: *anyopaque) Did,
        steps_max: u32,
    };

    /// What a step did: a piece of the work; nothing, a piece still being done on the worker
    /// (sys/worker.zig) for a later step to take back; or nothing, none left.
    pub const Did = enum { piece, waits, none_left };

    /// Whether any of the work is left to do.
    pub fn pending(ahead: *const Ahead) bool {
        return ahead.steps_left > 0;
    }

    /// The work begun again, in its most steps.
    pub fn begin(ahead: *Ahead, work: Work) void {
        assert(work.steps_max > 0);
        ahead.steps_left = work.steps_max;
        assert(ahead.pending());
    }

    /// One step of `work`, and what it did: `none_left` once it's done, or out of steps.
    pub fn step(ahead: *Ahead, work: Work) Did {
        if (ahead.steps_left == 0) return .none_left;
        const did = work.step(work.context);
        switch (did) {
            .piece => ahead.steps_left -= 1,
            .waits => {},
            .none_left => ahead.steps_left = 0,
        }
        if (ahead.steps_left == 0) return .none_left;
        return did;
    }

    /// The work dropped: what it was for has gone.
    pub fn stop(ahead: *Ahead) void {
        ahead.steps_left = 0;
        assert(!ahead.pending());
    }
};

/// When each part of `Screen.show_ahead` ended: its update queued, the work done meanwhile,
/// and the refresh finished.
pub const Shown = struct { queued_us: u64, ahead_us: u64, done_us: u64 };

/// The rows of the screen this build is laid out for, one print each (`row_prints`).
const rows_max = device.screen(device.target).height_px;

/// The one thread that waits for the panel's refreshes, as the driver only has a wait that
/// blocks: each is posted to it by its marker, and it tells when each has finished.
const Waiter = struct {
    /// The marker of the update to wait for next, which the waiter sleeps on.
    posted: std.atomic.Value(u32) = .init(none),
    /// The marker of the last update finished, which a caller waiting for one sleeps on.
    finished: std.atomic.Value(u32) = .init(none),
    /// Whether that one finished well, published by the store to `finished` after it.
    finished_ok: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// Given a byte after each store to `finished`, for a wait that polls.
    wake: WakePipe = .none,

    /// Lower than any marker sent: none posted, or none finished, yet.
    const none: u32 = 0;
    /// Posted to end the waiter, higher than any marker sent.
    const stop: u32 = std.math.maxInt(u32);

    fn post(w: *Waiter, marker: u32) void {
        assert(w.thread != null);
        assert(marker > w.posted.load(.monotonic));
        w.posted.store(marker, .release);
        linux.futex_wake(&w.posted);
    }

    /// Sleeps until an update other than `seen` is posted, and returns its marker.
    fn next_posted(w: *const Waiter, seen: u32) u32 {
        var marker = w.posted.load(.acquire);
        while (marker == seen) {
            linux.futex_wait(&w.posted, seen);
            marker = w.posted.load(.acquire);
        }
        assert(marker > seen);
        return marker;
    }

    /// Tells that update `marker` finished, and whether it did so well.
    fn tell_finished(w: *Waiter, marker: u32, ok: bool) void {
        assert(marker > w.finished.load(.monotonic));
        assert(marker <= w.posted.load(.monotonic));
        w.finished_ok.store(ok, .monotonic);
        w.finished.store(marker, .release);
        linux.futex_wake(&w.finished);
        w.wake.signal();
    }

    /// Sleeps until update `marker`, the last posted, has finished: whether it did so well.
    fn wait_for(w: *Waiter, marker: u32) bool {
        assert(w.thread != null);
        assert(marker == w.posted.load(.monotonic));
        var finished = w.finished.load(.acquire);
        while (finished != marker) {
            assert(finished < marker);
            linux.futex_wait(&w.finished, finished);
            finished = w.finished.load(.acquire);
        }
        return w.finished_ok.load(.monotonic);
    }

    /// Whether the driver has said update `marker` finished: never blocks.
    fn has_finished(w: *const Waiter, marker: u32) bool {
        assert(w.thread != null);
        return w.finished.load(.acquire) == marker;
    }
};

/// What the screen needs of panel driver `P`'s numbers.
fn panel_invariants(comptime P: type) void {
    comptime assert(P.marker_first > Waiter.none);
    comptime assert(P.done_kept_max > 0);
}

/// The screen, its refreshes sent by panel driver `P`.
pub fn Screen(comptime P: type) type {
    comptime panel_invariants(P);
    return struct {
        const S = @This();
        const opening = Opening(P, S);
        const refreshing = Refreshing(P, S);
        const settling = Settling(P, S);

        /// The display's device: null for a screen in memory only.
        fd: ?i32,
        map: []align(4096) u8,
        /// The visible page of `map`.
        pixels: []u8,
        width: u32,
        height: u32,
        stride: u32,
        next_marker: u32 = P.marker_first,
        /// The update sent and not yet waited for.
        in_flight: ?u32 = null,
        /// Drawn already, to show after the update in flight.
        kept: Kept = .{},
        /// When the last update was sent.
        sent_us: u64 = 0,
        /// How long each update takes on noface's clock, on a screen in memory.
        memory_refresh_us: u64 = 0,
        /// How long a wait for the driver takes, on a screen in memory.
        memory_driver_us: u64 = 0,
        /// The updates finished whose markers the driver kept, not collected yet
        /// (`count_collected`).
        done_unread: u32 = 0,
        /// Started, its thread holds its address: the screen never moves from then on.
        waiter: Waiter = .{},
        /// The updates sent so far.
        updates: u32 = 0,
        /// Each row's print as noface last sent it, or `no_print`.
        row_prints: [rows_max]u32 = @splat(no_print),

        pub const open = opening.open;
        pub const close = opening.close;
        pub const fake = opening.fake;
        pub const start_waiter = opening.start_waiter;
        pub const flash_whole = opening.flash_whole;
        pub const show = refreshing.show;
        pub const show_region = refreshing.show_region;
        pub const show_soon = refreshing.show_soon;
        pub const catch_up = refreshing.catch_up;
        pub const keep_soon = refreshing.keep_soon;
        pub const wake_fd = refreshing.wake_fd;
        pub const sent = settling.sent;
        pub const settle = settling.settle;
        pub const settle_driver = settling.settle_driver;
        pub const show_ahead = settling.show_ahead;

        /// Whether the framebuffer holds, row for row, what noface last sent: false where
        /// another program drew, and where noface did and hasn't sent it yet.
        pub fn shows_own(s: *const S) bool {
            return shows_own_rows(S, s);
        }
    };
}

/// How screen `S` is had, in front of panel driver `P` or in memory, and let go of.
fn Opening(comptime P: type, comptime S: type) type {
    return struct {
        /// The framebuffer, if its driver is `P`'s, as `P` prepares it.
        pub fn open() OpenError!S {
            return from_mapped(S, try fb.open(P.accepts, P.prepare));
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

        /// The whole screen flashed, from none held: for the launcher handing it back.
        pub fn flash_whole() void {
            flash_screen(P, S);
        }
    };
}

/// How screen `S` refreshes through panel driver `P`, and what it keeps to show soon.
fn Refreshing(comptime P: type, comptime S: type) type {
    return struct {
        /// Queue a whole-screen refresh of the kind asked for: in flight until `settle`.
        pub fn show(s: *S, r: Refresh) ShowError!void {
            return show_region(s, 0, 0, s.width, s.height, r);
        }

        /// Queue a refresh of part of the screen, once the one in flight and what's kept
        /// have been shown: what it covers of those kept is shown by it alone.
        pub fn show_region(s: *S, left: u32, top: u32, w: u32, h: u32, r: Refresh) ShowError!void {
            const area: Area = .{ .x = left, .y = top, .w = w, .h = h };
            assert(area.within(s.width, s.height));
            s.kept.drop_covered(area);
            try settle_all(P, S, s);
            s.in_flight = try send_area(P, S, s, area, r);
        }

        /// Refresh `r` of part of the screen, already drawn: sent at once if the panel is
        /// free, or kept (`Kept`) for `catch_up` to send.
        pub fn show_soon(s: *S, left: u32, top: u32, w: u32, h: u32, r: Refresh) ShowError!void {
            const area: Area = .{ .x = left, .y = top, .w = w, .h = h };
            return show_area_soon(P, S, s, .{ .area = area, .refresh = r });
        }

        /// Part of the screen, already drawn, kept for the next `show_soon`, `catch_up` or
        /// `settle` to send. What's kept that it can't be kept beside is shown first.
        pub fn keep_soon(s: *S, left: u32, top: u32, w: u32, h: u32, r: Refresh) ShowError!void {
            const area: Area = .{ .x = left, .y = top, .w = w, .h = h };
            return keep_area_soon(P, S, s, .{ .area = area, .refresh = r });
        }

        /// The first area kept, sent if the update in flight has finished: never waits, and
        /// called by the event loop each turn before it polls `wake_fd`.
        pub fn catch_up(s: *S) ShowError!void {
            return catch_up_kept(P, S, s);
        }

        /// What a poll waits on for the update in flight to finish: null once the panel has
        /// nothing left to do, and for a screen in memory, whose updates end by the clock.
        pub fn wake_fd(s: *const S) ?i32 {
            if (s.waiter.thread == null) return null;
            if (s.kept.empty() and in_flight_done(S, s)) return null;
            return s.waiter.wake.read_end();
        }
    };
}

/// How screen `S` waits for what it sent through panel driver `P`, and for the driver.
fn Settling(comptime P: type, comptime S: type) type {
    return struct {
        /// How many updates have been sent so far, a marker each.
        pub fn sent(s: *const S) u32 {
            assert(s.next_marker - P.marker_first == s.updates);
            return s.updates;
        }

        /// Waits for the update in flight, if any, then sends and waits for whatever was
        /// kept to show soon.
        pub fn settle(s: *S) ShowError!void {
            return settle_all(P, S, s);
        }

        /// Waits, a bounded time, for the driver to finish what any program sent it, and
        /// only then sends what's kept to show soon.
        pub fn settle_driver(s: *S) ShowError!void {
            return settle_driver_first(P, S, s);
        }

        /// A whole-screen refresh, `work` done a step at a time while it runs (`Ahead`).
        pub fn show_ahead(s: *S, r: Refresh, ahead: *Ahead, work: Ahead.Work) ShowError!Shown {
            return show_with_ahead(S, s, r, ahead, work);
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
    const fd = s.fd.?;
    assert(s.map.len > 0);
    assert(s.waiter.thread == null);
    fb.release(fd, s.map);
    s.fd = null;
}

fn fake_screen(comptime S: type, alloc: std.mem.Allocator, width: u32, height: u32) !S {
    assert(width > 0);
    assert(height > 0);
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

/// The standard library's own size, enough for the thread-local storage a C library keeps
/// on a thread's stack: glibc refuses 64 KiB.
const waiter_stack_bytes = std.Thread.SpawnConfig.default_stack_size;

fn start_screen_waiter(comptime P: type, comptime S: type, s: *S) StartError!void {
    assert(s.waiter.thread == null);
    const fd = s.fd orelse return;
    assert(fd >= 0);
    assert(s.in_flight == null);
    s.waiter.wake = try .open();
    errdefer s.waiter.wake.close();
    s.waiter.thread = try spawn_unsignalled(wait_each(P), .{ fd, &s.waiter });
    assert(s.waiter.wake.read_end() >= 0);
}

/// Starts a thread with the signals its starter blocks (`linux.block_signals`) blocked from its
/// first instruction: they go to the thread that started it.
fn spawn_unsignalled(comptime run: anytype, args: anytype) std.Thread.SpawnError!std.Thread {
    const config: std.Thread.SpawnConfig = .{ .stack_size = waiter_stack_bytes };
    const before = linux.block_signals();
    defer linux.restore_signals(before);
    return std.Thread.spawn(config, run, args);
}

/// Ends the waiter, once nothing is in flight.
fn stop_screen_waiter(comptime S: type, s: *S) void {
    assert(s.in_flight == null);
    const thread = s.waiter.thread.?;
    s.waiter.post(Waiter.stop);
    thread.join();
    s.waiter.wake.close();
    s.waiter = .{};
    assert(s.waiter.thread == null);
}

/// The waiter's thread for panel driver `P`: each update posted waited for in turn, and
/// told finished, until it's told to stop.
fn wait_each(comptime P: type) fn (i32, *Waiter) void {
    comptime assert(@TypeOf(P.wait) == fn (i32, u32) Waited);
    return struct {
        fn run(fd: i32, w: *Waiter) void {
            assert(fd >= 0);
            var marker = w.next_posted(Waiter.none);
            while (marker != Waiter.stop) {
                w.tell_finished(marker, wait_driver(P, fd, marker));
                marker = w.next_posted(marker);
            }
        }
    }.run;
}

/// Waits for update `marker` on panel `P` until the driver says it finished or failed, a
/// wait a signal cut short made again: whether it finished well.
fn wait_driver(comptime P: type, fd: i32, marker: u32) bool {
    assert(fd >= 0);
    assert(marker >= P.marker_first);
    for (0..interrupts_max) |_| {
        switch (P.wait(fd, marker)) {
            .done => return true,
            .failed => return false,
            .interrupted => {},
        }
    }
    return false;
}

/// Sends refresh `r` of `area` to panel `P`, and returns its marker, for the caller to keep
/// as the one in flight. The rows are printed once sent, so the panel never waits for that.
fn send_area(comptime P: type, comptime S: type, s: *S, area: Area, r: Refresh) SendError!u32 {
    const region = "screen update {d},{d} {d}x{d}";
    const where = .{ area.x, area.y, area.w, area.h };
    check.thatf(area.w > 0, region ++ " has a width", where);
    check.thatf(area.h > 0, region ++ " has a height", where);
    check.thatf(area.x + area.w <= s.width, region ++ " inside the screen's width", where);
    check.thatf(area.y + area.h <= s.height, region ++ " inside the screen's height", where);
    check.thatf(s.in_flight == null, region ++ " sent with none in flight", where);
    const marker = s.next_marker;
    assert(marker >= P.marker_first);
    assert(marker < Waiter.stop);
    s.next_marker += 1;
    s.updates += 1;
    s.sent_us = os.now_us();
    const fd = s.fd orelse {
        print_rows(S, s, area);
        return marker;
    };
    collect_done(P, S, s, fd);
    if (!P.send(fd, area, r, marker)) return error.SendUpdate;
    if (s.waiter.thread != null) s.waiter.post(marker);
    print_rows(S, s, area);
    return marker;
}

/// Keeps the print of each row `area` reaches, as it's sent (`shows_own`).
fn print_rows(comptime S: type, s: *S, area: Area) void {
    assert(area.within(s.width, s.height));
    assert(s.height <= rows_max);
    for (area.y..area.y + area.h) |y| s.row_prints[y] = row_print(S, s, @intCast(y));
}

/// Whether every row of the framebuffer is as noface last sent it (`Screen.shows_own`).
fn shows_own_rows(comptime S: type, s: *const S) bool {
    assert(s.height <= rows_max);
    for (0..s.height) |y| {
        if (s.row_prints[y] != row_print(S, s, @intCast(y))) return false;
    }
    return true;
}

/// The print of a row never sent, which no row's pixels have.
const no_print: u32 = 0;

/// Row `y`'s pixels' print, by a hash of 32-bit steps alone: a 32-bit core takes several
/// instructions for each of a 64-bit hash's.
fn row_print(comptime S: type, s: *const S, y: u32) u32 {
    assert(y < s.height);
    const row = s.pixels[y * s.stride ..][0..s.width];
    const result = std.hash.XxHash32.hash(y, row) | 1;
    assert(result != no_print);
    return result;
}

/// Collects the markers the driver keeps of updates finished, once as many have as a collect
/// takes: one made sooner could wait for an update to finish (docs/ARCHITECTURE.md).
fn collect_done(comptime P: type, comptime S: type, s: *S, fd: i32) void {
    assert(fd >= 0);
    assert(s.in_flight == null);
    if (s.done_unread < P.done_kept_max) return;
    if (!P.keeps_done(fd)) return;
    const count = P.collect(fd) catch |err| {
        log.info("screen: updates done not collected: {s}", .{@errorName(err)});
        return;
    };
    assert(count <= P.done_kept_max);
    count_collected(S, s, .{ .count = count, .emptied = count < P.done_kept_max });
}

/// Lowers the count of updates done by what was collected, or to none with the queue empty:
/// nothing else lowers it, as what isn't collected stays queued.
fn count_collected(comptime S: type, s: *S, collected: Collected) void {
    const before = s.done_unread;
    s.done_unread = if (collected.emptied) 0 else before -| collected.count;
    assert(s.done_unread <= before);
}

/// Waits for `marker`, the update in flight, which it no longer is whatever the wait says. It's
/// counted to collect only if the driver, asked with nothing in flight, keeps markers.
fn wait_marker(comptime P: type, comptime S: type, s: *S, marker: u32) WaitError!void {
    assert(marker >= P.marker_first);
    assert(marker < s.next_marker);
    check.thatf(s.in_flight == marker, "screen update {d} waited for in flight", .{marker});
    s.in_flight = null;
    const fd = s.fd orelse return wait_in_memory(S, s);
    const waiter = s.waiter.thread != null;
    const ok = if (waiter) s.waiter.wait_for(marker) else wait_driver(P, fd, marker);
    if (!ok) return error.WaitComplete;
    if (P.keeps_done(fd)) s.done_unread += 1;
}

/// Waits, a bounded time, for what the driver is refreshing, whoever sent it, with nothing
/// of the screen's own in flight, and counts what it collected.
fn wait_driver_idle(comptime P: type, comptime S: type, s: *S) void {
    assert(s.in_flight == null);
    const fd = s.fd orelse return os.sleep_ms(s.memory_driver_us / std.time.us_per_ms);
    count_collected(S, s, P.wait_idle(fd));
}

/// Waits out the time of a screen in memory's update, on noface's clock.
fn wait_in_memory(comptime S: type, s: *const S) void {
    assert(s.fd == null);
    assert(s.in_flight == null);
    const until_us = s.sent_us + s.memory_refresh_us;
    const now = os.now_us();
    if (now >= until_us) return;
    os.sleep_ms(whole_ms(until_us - now));
}

/// The least whole milliseconds that last `duration_us`.
pub fn whole_ms(duration_us: u64) u64 {
    const duration_ms = (duration_us + std.time.us_per_ms - 1) / std.time.us_per_ms;
    assert(duration_ms * std.time.us_per_ms >= duration_us);
    return duration_ms;
}

/// `soon`, drawn already, kept to show soon and sent if the panel is free
/// (`Screen.show_soon`).
fn show_area_soon(comptime P: type, comptime S: type, s: *S, soon: Soon) ShowError!void {
    try keep_area_soon(P, S, s, soon);
    try catch_up_kept(P, S, s);
    if (!s.kept.empty()) assert(s.in_flight != null);
}

/// `soon`, drawn already, kept to show soon, never sent here (`Screen.keep_soon`).
fn keep_area_soon(comptime P: type, comptime S: type, s: *S, soon: Soon) ShowError!void {
    assert(soon.area.w > 0);
    assert(soon.area.h > 0);
    assert(soon.area.within(s.width, s.height));
    if (!s.kept.keep(soon)) {
        try settle_all(P, S, s);
        const kept_alone = s.kept.keep(soon);
        assert(kept_alone);
    }
    assert(!s.kept.empty());
}

/// The first area kept to show soon, sent if the update in flight has finished
/// (`Screen.catch_up`): one, as only one update is in flight at a time.
fn catch_up_kept(comptime P: type, comptime S: type, s: *S) ShowError!void {
    const finished = look_until_woken(S, s);
    const next = s.kept.first() orelse return;
    if (!finished) return;
    if (s.in_flight) |marker| try wait_marker(P, S, s, marker);
    s.in_flight = try send_area(P, S, s, next.area, next.refresh);
    s.kept.drop_first();
    assert(s.in_flight != null);
}

/// Noface's update in flight waited for, then the driver's, whatever noface's own wait said,
/// every row printed as the panel then shows it, and only then what's kept sent.
fn settle_driver_first(comptime P: type, comptime S: type, s: *S) ShowError!void {
    const own: WaitError!void = if (s.in_flight) |marker| wait_marker(P, S, s, marker) else {};
    assert(s.in_flight == null);
    wait_driver_idle(P, S, s);
    print_rows(S, s, .{ .x = 0, .y = 0, .w = s.width, .h = s.height });
    try own;
    try settle_all(P, S, s);
    assert(s.kept.empty());
}

/// The update in flight waited for, then each area kept sent and waited for in turn: let go
/// of only once sent, so one that fails is sent again by the next settle or catch up.
fn settle_all(comptime P: type, comptime S: type, s: *S) ShowError!void {
    if (s.in_flight) |marker| try wait_marker(P, S, s, marker);
    for (0..Kept.kinds_count) |_| {
        const next = s.kept.first() orelse break;
        const marker = try send_area(P, S, s, next.area, next.refresh);
        s.in_flight = marker;
        s.kept.drop_first();
        try wait_marker(P, S, s, marker);
    }
    assert(s.in_flight == null);
    assert(s.kept.empty());
}

/// Whether the update in flight has finished. The waiter's pipe is emptied before the look:
/// an update that finishes after it still ends the next poll of `wake_fd`.
fn look_until_woken(comptime S: type, s: *S) bool {
    if (s.waiter.thread != null) s.waiter.wake.drain();
    return in_flight_done(S, s);
}

/// Whether the update in flight has finished, or none is: never blocks.
fn in_flight_done(comptime S: type, s: *const S) bool {
    const marker = s.in_flight orelse return true;
    if (s.fd == null) return os.now_us() -| s.sent_us >= s.memory_refresh_us;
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
    try s.show(r);
    const queued_us = os.now_us();
    ahead.begin(work);
    for (0..work.steps_max) |_| {
        if (in_flight_done(S, s)) break;
        switch (ahead.step(work)) {
            .piece => {},
            .waits, .none_left => break,
        }
    }
    const ahead_us = os.now_us();
    try s.settle();
    const shown: Shown = .{ .queued_us = queued_us, .ahead_us = ahead_us, .done_us = os.now_us() };
    assert(shown.queued_us <= shown.ahead_us);
    assert(shown.ahead_us <= shown.done_us);
    return shown;
}

/// The whole screen flashed once the driver is done with whatever it's refreshing, each
/// failure logged: it's made on the way out, with nobody left to return one to.
fn flash_screen(comptime P: type, comptime S: type) void {
    var screen = S.open() catch |err| {
        log.info("restore: no screen to flash ({s})", .{@errorName(err)});
        return;
    };
    defer screen.close();
    wait_driver_idle(P, S, &screen);
    screen.show(.flash) catch |err| {
        log.info("restore: flash not sent ({s})", .{@errorName(err)});
        return;
    };
    screen.settle() catch |err| {
        log.info("restore: flash not finished ({s})", .{@errorName(err)});
    };
    assert(screen.fd != null);
}

/// A panel driver that sends nothing, for the tests below: it keeps each update
/// finished for collecting, and its waits can be held until a test lets them go.
const NoPanel = struct {
    pub const marker_first: u32 = 1;
    pub const done_kept_max: u32 = 2;
    /// A descriptor given for the panel's, which nothing here reads.
    const fd_unread: i32 = 0;

    /// While 1, a wait waits: a refresh still running.
    var held: std.atomic.Value(u32) = .init(0);
    /// How many waits from now a signal cuts short at once, the refresh still running.
    var interrupts_left: std.atomic.Value(u32) = .init(0);
    var interrupted: std.atomic.Value(u32) = .init(0);
    var wait_fails = false;
    /// The driver's waits made, whatever they said.
    var waits: std.atomic.Value(u32) = .init(0);
    /// Whether the thread that waited last had the signals that stop noface blocked.
    var waited_unsignalled: std.atomic.Value(bool) = .init(false);
    var idle_waits: u32 = 0;
    /// The updates finished and kept, not yet collected.
    var kept: u32 = 0;
    var collects: u32 = 0;
    var keeps = true;
    var collect_fails = false;
    /// The last update sent: its part of the screen and its refresh.
    var sent_area: Area = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    var sent_refresh: Refresh = .page;
    /// The calls of `wait_idle` made before the last update was sent.
    var idle_waits_at_send: u32 = 0;

    pub fn accepts(name: []const u8) bool {
        return name.len == 0;
    }
    pub fn send(fd: i32, area: Area, r: Refresh, marker: u32) bool {
        _ = .{ fd, marker };
        sent_area = area;
        sent_refresh = r;
        idle_waits_at_send = idle_waits;
        return true;
    }
    pub fn wait(fd: i32, marker: u32) Waited {
        assert(fd >= 0);
        assert(marker >= marker_first);
        const blocked = linux.block_signals();
        linux.restore_signals(blocked);
        waited_unsignalled.store(has_stops(&blocked), .release);
        _ = waits.fetchAdd(1, .acq_rel);
        if (interrupts_left.load(.acquire) > 0) {
            _ = interrupts_left.fetchSub(1, .acq_rel);
            _ = interrupted.fetchAdd(1, .acq_rel);
            linux.futex_wake(&interrupted);
            return .interrupted;
        }
        if (wait_fails) return .failed;
        while (held.load(.acquire) == 1) linux.futex_wait(&held, 1);
        if (keeps) kept += 1;
        return .done;
    }
    pub fn wait_idle(fd: i32) Collected {
        assert(fd >= 0);
        idle_waits += 1;
        if (!keeps) return .{};
        defer kept = 0;
        return .{ .count = kept, .emptied = true };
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

    /// Whether `blocked` has each of the signals that stop noface.
    fn has_stops(blocked: *const linux.SignalMask) bool {
        for ([_]linux.SIG{ .TERM, .INT, .HUP }) |stop| {
            if (!linux.has_signal(blocked, stop)) return false;
        }
        return true;
    }

    /// Every wait from now on lasts until `let_go`.
    fn hold() void {
        held.store(1, .release);
    }
    fn let_go() void {
        held.store(0, .release);
        linux.futex_wake(&held);
    }

    fn reset() void {
        held.store(0, .release);
        interrupts_left.store(0, .release);
        interrupted.store(0, .release);
        wait_fails = false;
        waits.store(0, .release);
        waited_unsignalled.store(false, .release);
        idle_waits = 0;
        kept = 0;
        collects = 0;
        keeps = true;
        collect_fails = false;
        sent_area = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        sent_refresh = .page;
        idle_waits_at_send = 0;
    }
};

const TestScreen = Screen(NoPanel);
const own_width = device.screen(device.target).width_px;
const own_height = device.screen(device.target).height_px;
/// A quarter of the screen's height, for the tests' areas.
const band = own_height / 4;

/// A screen in memory of the size noface is laid out for: ended by `end_test_screen`.
fn memory_screen() !TestScreen {
    return TestScreen.fake(std.testing.allocator, own_width, own_height);
}

/// A screen sent through `NoPanel`, as new, waited for in place until it has a waiter.
fn panel_screen() !TestScreen {
    NoPanel.reset();
    var screen = try memory_screen();
    screen.fd = NoPanel.fd_unread;
    return screen;
}

fn end_test_screen(screen: *TestScreen) void {
    if (screen.waiter.thread != null) stop_screen_waiter(TestScreen, screen);
    std.testing.allocator.free(screen.map);
    NoPanel.reset();
}

/// The area `count` bands high from band `first` on, the whole width across.
fn bands(first: u32, count: u32) Area {
    assert(count > 0);
    assert((first + count) * band <= own_height);
    return .{ .x = 0, .y = first * band, .w = own_width, .h = count * band };
}

fn soon_in(screen: *TestScreen, area: Area, r: Refresh) !void {
    try screen.show_soon(area.x, area.y, area.w, area.h, r);
}

/// A refresh sent and waited for, as each screen of noface does.
fn show_settled(screen: *TestScreen, r: Refresh) !void {
    try screen.show(r);
    try screen.settle();
    assert(screen.in_flight == null);
}

/// Whether `fd` has something to read, waiting up to `timeout_ms` for it, or for as long
/// as it takes (`no_timeout`).
fn readable(fd: i32, timeout_ms: i32) bool {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    return linux.poll(&fds, 1, timeout_ms) == 1;
}
const no_timeout: i32 = -1;

/// The panel's refresh let finish, and the event loop's look once its poll ends for it.
fn finish_and_catch_up(screen: *TestScreen) !void {
    const wake = screen.wake_fd().?;
    try std.testing.expect(!readable(wake, 0));
    NoPanel.let_go();
    try std.testing.expect(readable(wake, no_timeout));
    try screen.catch_up();
}

test "the screen tells its own pixels, as last sent, from another program's" {
    var screen = try memory_screen();
    defer end_test_screen(&screen);
    const sent_nothing = !screen.shows_own();
    try std.testing.expect(sent_nothing);
    try show_settled(&screen, .page);
    try std.testing.expect(screen.shows_own());
    const last_row = own_height - 1;
    screen.pixels[last_row * screen.stride] ^= 1;
    try std.testing.expect(!screen.shows_own());
    try screen.show_region(0, last_row, own_width, 1, .page);
    try screen.settle();
    try std.testing.expect(screen.shows_own());
}

test "what's kept to show soon is sent only once the driver has finished another's refresh" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.show(.page);
    try screen.keep_soon(0, 0, own_width, 1, .clock);
    const others_pixels = 0;
    @memset(screen.pixels, others_pixels);
    try screen.settle_driver();
    try std.testing.expectEqual(@as(u32, 1), NoPanel.idle_waits);
    try std.testing.expectEqual(Refresh.clock, NoPanel.sent_refresh);
    try std.testing.expectEqual(@as(u32, 1), NoPanel.idle_waits_at_send);
}

test "the driver is waited for though the wait for noface's own refresh failed" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.show(.page);
    NoPanel.wait_fails = true;
    try std.testing.expectError(error.WaitComplete, screen.settle_driver());
    try std.testing.expectEqual(@as(u32, 1), NoPanel.idle_waits);
}

test "once the driver is waited for, another program's pixels are told apart only if new" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    const others_pixels = 0;
    @memset(screen.pixels, others_pixels);
    try std.testing.expect(!screen.shows_own());
    try screen.settle_driver();
    try std.testing.expect(screen.shows_own());
    screen.pixels[0] ^= 1;
    try std.testing.expect(!screen.shows_own());
}

test "a screen in memory is refused at a size noface isn't laid out for" {
    const refused = TestScreen.fake(std.testing.allocator, own_height + 1, own_width);
    try std.testing.expectError(error.UnsupportedScreenSize, refused);
}

test "a refresh is in flight until it's settled" {
    var screen = try memory_screen();
    defer end_test_screen(&screen);
    try std.testing.expectEqual(own_width, screen.width);
    try screen.show(.page);
    try std.testing.expect(screen.in_flight != null);
    try screen.settle();
    try std.testing.expectEqual(@as(?u32, null), screen.in_flight);
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
}

test "a refresh whose wait failed is never waited for again, and the next is sent" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.show(.page);
    const first = screen.in_flight.?;
    NoPanel.wait_fails = true;
    try std.testing.expectError(error.WaitComplete, screen.settle());
    try std.testing.expectEqual(@as(?u32, null), screen.in_flight);
    try screen.settle();
    try std.testing.expectEqual(@as(u32, 1), NoPanel.waits.load(.acquire));
    NoPanel.wait_fails = false;
    try screen.show(.page);
    try std.testing.expect(screen.in_flight.? > first);
    try screen.settle();
    try std.testing.expectEqual(@as(u32, 2), NoPanel.waits.load(.acquire));
}

test "the waiter says a refresh is done only once the driver's wait returns" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.start_waiter();
    try std.testing.expect(in_flight_done(TestScreen, &screen));
    NoPanel.hold();
    try screen.show(.page);
    for (0..2) |_| try std.testing.expect(!in_flight_done(TestScreen, &screen));
    NoPanel.let_go();
    try screen.settle();
    try std.testing.expect(in_flight_done(TestScreen, &screen));
    try show_settled(&screen, .screen);
}

test "the waiter has the signals that stop noface blocked, its starter as before" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    const before = linux.block_signals();
    linux.restore_signals(before);
    try screen.start_waiter();
    const after = linux.block_signals();
    linux.restore_signals(after);
    try std.testing.expect(std.meta.eql(before, after));
    try show_settled(&screen, .page);
    try std.testing.expect(NoPanel.waited_unsignalled.load(.acquire));
}

test "a signal cutting the waiter's wait short is never taken for the refresh done" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.start_waiter();
    const signals: u32 = 3;
    NoPanel.hold();
    NoPanel.interrupts_left.store(signals, .release);
    try screen.show(.page);
    while (NoPanel.interrupted.load(.acquire) < signals) {
        linux.futex_wait(&NoPanel.interrupted, NoPanel.interrupted.load(.acquire));
    }
    for (0..2) |_| try std.testing.expect(!in_flight_done(TestScreen, &screen));
    NoPanel.let_go();
    try screen.settle();
}

test "a wait in place is made again after a signal, and fails after signals without end" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    const signals: u32 = 3;
    NoPanel.interrupts_left.store(signals, .release);
    try show_settled(&screen, .page);
    try std.testing.expectEqual(signals, NoPanel.interrupted.load(.acquire));
    try std.testing.expectEqual(signals + 1, NoPanel.waits.load(.acquire));
    NoPanel.interrupts_left.store(interrupts_max, .release);
    try screen.show(.page);
    try std.testing.expectError(error.WaitComplete, screen.settle());
    try std.testing.expectEqual(signals + interrupts_max, NoPanel.interrupted.load(.acquire));
}

test "a wait the driver says failed is not made again" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    NoPanel.wait_fails = true;
    try screen.show(.page);
    try std.testing.expectError(error.WaitComplete, screen.settle());
    try std.testing.expectEqual(@as(u32, 1), NoPanel.waits.load(.acquire));
}

test "the driver is waited for before drawing over what another program sent it" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.show(.page);
    try screen.settle_driver();
    try std.testing.expectEqual(@as(?u32, null), screen.in_flight);
    try std.testing.expectEqual(@as(u32, 1), NoPanel.idle_waits);
    const markers_taken_with_it = screen.done_unread == 0;
    try std.testing.expect(markers_taken_with_it);
}

test "a screen in memory has no driver to wait for" {
    NoPanel.reset();
    var screen = try memory_screen();
    defer end_test_screen(&screen);
    try screen.settle_driver();
    try std.testing.expectEqual(@as(u32, 0), NoPanel.idle_waits);
}

/// Work for the tests below: steps until it has done `steps`, counting them.
const TestWork = struct {
    done: u32 = 0,
    steps: u32,

    fn step(context: *anyopaque) Ahead.Did {
        const w: *TestWork = @ptrCast(@alignCast(context));
        assert(w.done < w.steps);
        w.done += 1;
        return if (w.done < w.steps) .piece else .none_left;
    }

    fn of_steps(w: *TestWork, steps_max: u32) Ahead.Work {
        return .{ .context = w, .step = step, .steps_max = steps_max };
    }
};

test "work ahead of a refresh done at once is all left for after, a step at a time" {
    var screen = try memory_screen();
    defer end_test_screen(&screen);
    var counted: TestWork = .{ .steps = 3 };
    const work = counted.of_steps(5);
    var ahead: Ahead = .{};
    const shown = try screen.show_ahead(.page, &ahead, work);
    try std.testing.expect(shown.queued_us <= shown.done_us);
    try std.testing.expectEqual(@as(u32, 0), counted.done);
    try std.testing.expect(ahead.pending());
    for ([_]Ahead.Did{ .piece, .piece, .none_left }) |did| {
        try std.testing.expectEqual(did, ahead.step(work));
    }
    try std.testing.expect(!ahead.pending());
    try std.testing.expectEqual(@as(u32, 3), counted.done);
}

test "work ahead out of steps is dropped before it's done" {
    var counted: TestWork = .{ .steps = 3 };
    const work = counted.of_steps(1);
    var ahead: Ahead = .{};
    ahead.begin(work);
    try std.testing.expectEqual(Ahead.Did.none_left, ahead.step(work));
    try std.testing.expect(!ahead.pending());
    try std.testing.expectEqual(@as(u32, 1), counted.done);
}

test "the updates done are collected once a collect's worth finished" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    const collects_after_each = [_]u32{ 0, 0, 1, 1 };
    comptime assert(NoPanel.done_kept_max == 2);
    for (collects_after_each) |collects| {
        try show_settled(&screen, .page);
        try std.testing.expectEqual(collects, NoPanel.collects);
    }
}

test "a collect that failed is made again before each next update, until all are read" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    NoPanel.collect_fails = true;
    for (0..NoPanel.done_kept_max + 2) |_| try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 2), NoPanel.collects);
    NoPanel.collect_fails = false;
    const taking_all_it_can = 1;
    const taking_the_rest = 1;
    for (0..taking_all_it_can + taking_the_rest) |_| try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 4), NoPanel.collects);
    try std.testing.expectEqual(@as(u32, 2), NoPanel.kept);
}

test "a driver keeping no markers is never collected from, and is once it keeps them" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    NoPanel.keeps = false;
    for (0..2 * NoPanel.done_kept_max) |_| try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 0), NoPanel.collects);
    NoPanel.keeps = true;
    const updates_to_collect_before = NoPanel.done_kept_max;
    for (0..updates_to_collect_before + 1) |_| try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 1), NoPanel.collects);
}

test "updates finished while the driver kept no markers are never collected once it does" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    NoPanel.keeps = false;
    for (0..NoPanel.done_kept_max) |_| try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 0), NoPanel.kept);
    NoPanel.keeps = true;
    try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 0), NoPanel.collects);
}

test "markers queued as the driver's mode turns are collected once it keeps them again" {
    for ([_]bool{ false, true }) |idle_waited| {
        var screen = try panel_screen();
        defer end_test_screen(&screen);
        var queued_after_first: ?u32 = null;
        const rounds = 100;
        for (0..rounds) |_| {
            NoPanel.keeps = true;
            for (0..NoPanel.done_kept_max) |_| try show_settled(&screen, .page);
            NoPanel.keeps = false;
            if (idle_waited) try screen.settle_driver();
            try show_settled(&screen, .page);
            try std.testing.expectEqual(NoPanel.kept, screen.done_unread);
            queued_after_first = queued_after_first orelse NoPanel.kept;
            try std.testing.expect(NoPanel.kept <= queued_after_first.?);
        }
    }
}

test "refreshes asked while one runs are kept, joined, and sent as one once it's done" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.start_waiter();
    NoPanel.hold();
    try soon_in(&screen, bands(0, 1), .page);
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
    try std.testing.expect(screen.kept.empty());
    try std.testing.expect(!readable(screen.wake_fd().?, 0));
    try soon_in(&screen, bands(1, 1), .page);
    try soon_in(&screen, bands(2, 1), .page);
    try screen.catch_up();
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
    try std.testing.expectEqual(bands(1, 2), screen.kept.first().?.area);
    try std.testing.expectEqual(@as(u32, 1), screen.kept.count);
    try finish_and_catch_up(&screen);
    try std.testing.expectEqual(@as(u32, 2), screen.updates);
    try std.testing.expectEqual(bands(1, 2), NoPanel.sent_area);
    try std.testing.expectEqual(Refresh.page, NoPanel.sent_refresh);
    try std.testing.expect(screen.kept.empty());
    try screen.settle();
    try std.testing.expectEqual(@as(?i32, null), screen.wake_fd());
}

test "refreshes of another kind asked while one runs are kept behind, each sent as asked" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.start_waiter();
    NoPanel.hold();
    try soon_in(&screen, bands(0, 1), .page);
    const grays: Soon = .{ .area = bands(1, 1), .refresh = .clock };
    const text: Soon = .{ .area = bands(2, 2), .refresh = .page };
    try soon_in(&screen, grays.area, grays.refresh);
    try soon_in(&screen, bands(2, 1), .page);
    try soon_in(&screen, bands(3, 1), .page);
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
    try std.testing.expectEqual(@as(u32, 2), screen.kept.count);
    try std.testing.expectEqual(grays, screen.kept.first().?);
    try finish_and_catch_up(&screen);
    try std.testing.expectEqual(@as(u32, 2), screen.updates);
    try std.testing.expectEqual(grays.area, NoPanel.sent_area);
    try std.testing.expectEqual(grays.refresh, NoPanel.sent_refresh);
    try std.testing.expectEqual(text, screen.kept.first().?);
    try std.testing.expect(screen.wake_fd() != null);
    try screen.settle();
    try std.testing.expectEqual(@as(u32, 3), screen.updates);
    try std.testing.expectEqual(text.area, NoPanel.sent_area);
    try std.testing.expectEqual(text.refresh, NoPanel.sent_refresh);
    try std.testing.expect(screen.kept.empty());
}

test "a refresh over one area kept shows it, and the others kept are sent first" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.start_waiter();
    NoPanel.hold();
    try soon_in(&screen, bands(0, 1), .page);
    try soon_in(&screen, bands(1, 1), .clock);
    try soon_in(&screen, bands(2, 1), .page);
    NoPanel.let_go();
    try screen.show_region(0, band, own_width, band, .screen);
    try std.testing.expectEqual(@as(u32, 3), screen.updates);
    try std.testing.expectEqual(Refresh.screen, NoPanel.sent_refresh);
    try std.testing.expect(screen.kept.empty());
    try screen.settle();
}

/// An area of each kind of refresh kept, each in a strip of its own from the top down.
fn kept_of_every_kind() Kept {
    var kept: Kept = .{};
    for (std.enums.values(Refresh), 0..) |r, i| {
        const kept_beside = kept.keep(.{ .area = strips(@intCast(i), 1), .refresh = r });
        assert(kept_beside);
    }
    return kept;
}
const strip = own_height / Kept.kinds_count;
fn strips(first: u32, count: u32) Area {
    return .{ .x = 0, .y = first * strip, .w = own_width, .h = count * strip };
}

test "what's kept to show soon holds one area of each kind, sent in the order first asked" {
    const nothing: Kept = .{};
    try std.testing.expectEqual(@as(?Soon, null), nothing.first());
    const kinds = std.enums.values(Refresh);
    var kept = kept_of_every_kind();
    try std.testing.expectEqual(Kept.kinds_count, kept.count);
    for (kinds) |r| {
        try std.testing.expectEqual(r, kept.first().?.refresh);
        kept.drop_first();
    }
    try std.testing.expect(kept.empty());
}

test "an area joins its kind's, and isn't kept where that reaches over part of another's" {
    const kinds = std.enums.values(Refresh);
    const last = kinds[kinds.len - 1];
    var kept = kept_of_every_kind();
    const last_strip = strips(kinds.len - 1, 1);
    var upper_half = last_strip;
    upper_half.h = strip / 2;
    try std.testing.expect(kept.keep(.{ .area = upper_half, .refresh = last }));
    try std.testing.expectEqual(Kept.kinds_count, kept.count);
    var over_one_before = last_strip;
    over_one_before.y -= strip / 2;
    try std.testing.expect(!kept.keep(.{ .area = over_one_before, .refresh = last }));
    try std.testing.expectEqual(last_strip, kept.areas[kinds.len - 1].area);
    try std.testing.expectEqual(kinds[0], kept.first().?.refresh);
}

test "a refresh lets go of the areas kept that it covers, and of no other" {
    const kinds = std.enums.values(Refresh);
    var kept = kept_of_every_kind();
    kept.drop_first();
    kept.drop_covered(strips(1, 1));
    try std.testing.expectEqual(Kept.kinds_count - 2, kept.count);
    try std.testing.expectEqual(kinds[2], kept.first().?.refresh);
    kept.drop_covered(.{ .x = 0, .y = 0, .w = own_width, .h = own_height });
    try std.testing.expect(kept.empty());
}

test "an area of a new kind is shown by another kind's it's inside, kept for one it covers" {
    var kept: Kept = .{};
    const page: Soon = .{ .area = bands(0, 2), .refresh = .page };
    try std.testing.expect(kept.keep(page));
    const inside: Area = .{ .x = 0, .y = band, .w = own_width / 2, .h = band };
    try std.testing.expect(kept.keep(.{ .area = inside, .refresh = .clock }));
    try std.testing.expectEqual(@as(u32, 1), kept.count);
    try std.testing.expectEqual(page, kept.first().?);
    const across_its_end = bands(1, 2);
    try std.testing.expect(!kept.keep(.{ .area = across_its_end, .refresh = .clock }));
    try std.testing.expectEqual(page, kept.first().?);
    try std.testing.expect(kept.keep(.{ .area = bands(2, 1), .refresh = .clock }));
    try std.testing.expectEqual(@as(u32, 2), kept.count);
    const over_both: Soon = .{ .area = bands(0, 3), .refresh = .screen };
    try std.testing.expect(kept.keep(over_both));
    try std.testing.expectEqual(@as(u32, 1), kept.count);
    try std.testing.expectEqual(over_both, kept.first().?);
}

test "a strip inside a page kept behind a refresh is never waited for, shown by the page" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.start_waiter();
    NoPanel.hold();
    try soon_in(&screen, bands(3, 1), .screen);
    const page: Soon = .{ .area = bands(0, 2), .refresh = .page };
    try soon_in(&screen, page.area, page.refresh);
    try screen.show_soon(0, 0, own_width, band / 2, .clock);
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
    try std.testing.expectEqual(@as(u32, 1), screen.kept.count);
    try std.testing.expectEqual(page, screen.kept.first().?);
    try finish_and_catch_up(&screen);
    try std.testing.expectEqual(@as(u32, 2), screen.updates);
    try std.testing.expectEqual(page.area, NoPanel.sent_area);
    try std.testing.expectEqual(page.refresh, NoPanel.sent_refresh);
    try std.testing.expect(screen.kept.empty());
    try screen.settle();
}

test "text whose join would reach over a strip kept is shown after it, never over it" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.start_waiter();
    NoPanel.hold();
    try soon_in(&screen, bands(3, 1), .screen);
    const text_above: Area = .{ .x = 0, .y = 0, .w = own_width / 2, .h = band };
    const text_below: Area = .{ .x = 0, .y = 2 * band, .w = own_width / 2, .h = band };
    try soon_in(&screen, text_above, .page);
    try soon_in(&screen, bands(1, 1), .clock);
    try std.testing.expectEqual(@as(u32, 2), screen.kept.count);
    NoPanel.let_go();
    try soon_in(&screen, text_below, .page);
    try std.testing.expectEqual(@as(u32, 4), screen.updates);
    try std.testing.expectEqual(Refresh.page, NoPanel.sent_refresh);
    try std.testing.expectEqual(text_below, NoPanel.sent_area);
    try std.testing.expect(screen.kept.empty());
    try screen.settle();
    try std.testing.expectEqual(@as(u32, 4), screen.updates);
}

/// A refresh of the top band sent, and one of the band under it kept behind it, the panel
/// then let finish the first.
fn keep_one_behind(screen: *TestScreen) !void {
    NoPanel.hold();
    try soon_in(screen, bands(0, 1), .page);
    try soon_in(screen, bands(1, 1), .page);
    NoPanel.let_go();
}

test "settling sends what was kept" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.start_waiter();
    try keep_one_behind(&screen);
    try screen.settle();
    try std.testing.expectEqual(@as(u32, 2), screen.updates);
    try std.testing.expectEqual(@as(?u32, null), screen.in_flight);
    try std.testing.expect(screen.kept.empty());
}

test "a refresh of another area is sent after what was kept" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.start_waiter();
    try keep_one_behind(&screen);
    try screen.show_region(0, 2 * band, own_width, band, .flash);
    try std.testing.expectEqual(@as(u32, 3), screen.updates);
    try std.testing.expectEqual(Refresh.flash, NoPanel.sent_refresh);
    try screen.settle();
}

test "a whole new screen shows what was kept, never sent on its own" {
    var screen = try panel_screen();
    defer end_test_screen(&screen);
    try screen.start_waiter();
    try keep_one_behind(&screen);
    try screen.show(.screen);
    try std.testing.expectEqual(@as(u32, 2), screen.updates);
    try std.testing.expectEqual(Refresh.screen, NoPanel.sent_refresh);
    try std.testing.expect(screen.kept.empty());
    try screen.settle();
}

test "a screen in memory takes its refresh's time on noface's clock" {
    var screen = try memory_screen();
    defer end_test_screen(&screen);
    const start_us: u64 = 1_000_000;
    os.fake_us = start_us;
    defer os.fake_us = null;
    screen.memory_refresh_us = device.refreshes(device.target).quickest_ms * std.time.us_per_ms;
    try soon_in(&screen, bands(0, 1), .page);
    try soon_in(&screen, bands(1, 1), .page);
    try screen.catch_up();
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
    os.fake_us = start_us + screen.memory_refresh_us;
    try screen.catch_up();
    try std.testing.expectEqual(@as(u32, 2), screen.updates);
    try screen.settle();
    try std.testing.expectEqual(start_us + 2 * screen.memory_refresh_us, os.now_us());
}

test "a wait in milliseconds is never shorter than the time asked for" {
    try std.testing.expectEqual(@as(u64, 0), whole_ms(0));
    try std.testing.expectEqual(@as(u64, 1), whole_ms(1));
    try std.testing.expectEqual(@as(u64, 1), whole_ms(1000));
    try std.testing.expectEqual(@as(u64, 2), whole_ms(1001));
}
