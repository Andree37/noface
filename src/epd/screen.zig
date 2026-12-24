//! The screen noface draws on, on any e-ink reader: pixels in memory the framebuffer
//! maps, and refreshes asked of its panel by what they're for (`Refresh`). How a refresh
//! is sent, and which waveform does it, is the panel driver's (`P`, a module in
//! src/panels/ conforming to platform/contracts.zig `Panel`); src/platform.zig picks it.
//!
//! The screen owns the one update in flight, and is the only one that knows it: a
//! refresh sent hands back nothing to wait on, and whoever sent it waits with `settle`.
//! Each is waited for before the next is sent, as two at once can collide in the driver
//! and wedge it until the device restarts. One thread, started with the screen, waits
//! for each (`Waiter`), so whoever sent it can do other work meanwhile and look whether
//! it has finished (`show_ahead`).
//!
//! A refresh asked while one is in flight need not wait for it (`show_soon`): what was
//! drawn is in the framebuffer at once, and the part it covers is kept, joined with any
//! of the same kind asked after it, to send once the one in flight has finished
//! (`catch_up`), so typing faster than the panel refreshes shows the newest text in one
//! refresh, never two at once. One of another kind is kept behind it, each sent by its
//! own refresh in turn (`Kept`). The waiter says each refresh finished down a pipe too
//! (`wake_fd`), which the event loop's wait listens to while a refresh is kept.
//!
//! The framebuffer is shared with the device's own software, which may draw into it as
//! the device locks or wakes. The screen keeps a print of each row as noface last sent
//! it (`row_prints`), so it can tell its own pixels from another's (`shows_own`).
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

/// Part of the screen a refresh covers, in its pixels: the rectangle drawn, as the
/// screens have it.
pub const Area = geometry.Rect;

/// How a driver's wait for an update ended: the update finished; a signal cut the wait
/// short, the update perhaps still running, so it's waited for again; or the driver
/// said it failed.
pub const Waited = enum { done, interrupted, failed };

/// The most times a wait for one update is made again after a signal cut it short. The
/// waiter blocks every signal, so its waits are never cut short; only a wait on the main
/// thread is, by the few stop signals (TERM, INT, HUP) a person or the system sends.
/// Past this, signals without end, the wait is said to have failed.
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

/// What was asked to be shown soon and not sent yet: at most one area of each kind of
/// refresh, in the order each kind was first asked for. An area of a kind already kept
/// is joined with it, as the framebuffer holds both, and sent with it as one. One of
/// another kind is never joined: either refresh sent over both would show one of them by
/// a waveform it wasn't asked for (a strip of grays by the page's, which blinks them
/// black), so it's kept behind, and each is sent by its own refresh in turn, one update
/// in flight at a time. The order asked is the order sent: what was drawn first is
/// shown first, and an area joined is sent at its kind's place. No area kept reaches
/// over one of another kind: the one sent first would show the other by its waveform,
/// and before its turn. An area wholly inside another kind's kept is shown by that one's
/// refresh, as the framebuffer holds it, so nothing more is kept for it; one that covers
/// another kind's whole is kept in its place, and shows it, as a refresh over an area
/// kept does (`Screen.show_region`). Only one that, alone or joined with its kind's,
/// would reach over part of another kind's isn't kept (`keep`), and whoever asked shows
/// what's kept first.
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

    /// `soon` kept: nothing more where it lies inside an area of another kind kept,
    /// which shows it; else joined with the area of its kind, if one is, and kept in
    /// place of the first area it covers, every one it covers let go of (its kind's
    /// among them), or after the rest for none. Whether it was: never when the area it
    /// would be kept as, joined or alone, reaches over part of an area of another kind
    /// (`reaches_part_of_other`), all left as they were.
    fn keep(k: *Kept, soon: Soon) bool {
        k.invariants();
        assert(soon.area.w > 0);
        assert(soon.area.h > 0);
        if (k.inside_other(soon.area, soon.refresh)) return true; // Shown by that one's
        const own: ?Soon = for (k.areas[0..k.count]) |kept| {
            if (kept.refresh == soon.refresh) break kept;
        } else null;
        const area = if (own) |kept| kept.area.joined(soon.area) else soon.area;
        if (k.reaches_part_of_other(area, soon.refresh)) return false;
        const place = k.first_covered(area); // Its kind's, joined, is covered by it
        k.drop_covered(area);
        assert(place <= k.count);
        assert(k.count < kinds_count); // Its kind's let go of, or none: there's room
        std.mem.copyBackwards(Soon, k.areas[place + 1 .. k.count + 1], k.areas[place..k.count]);
        k.areas[place] = .{ .area = area, .refresh = soon.refresh };
        k.count += 1;
        k.invariants();
        return true;
    }

    /// Whether `area`, sent by `refresh`, reaches over part of an area kept of another
    /// kind: over it without covering it whole.
    fn reaches_part_of_other(k: *const Kept, area: Area, refresh: Refresh) bool {
        assert(area.w > 0);
        assert(area.h > 0);
        for (k.areas[0..k.count]) |other| {
            if (other.refresh == refresh) continue;
            if (area.overlaps(other.area) and !covers(area, other.area)) return true;
        }
        return false;
    }

    /// Whether `area` lies wholly inside an area kept of another kind than `refresh`:
    /// shown by that one's refresh, as the framebuffer holds it.
    fn inside_other(k: *const Kept, area: Area, refresh: Refresh) bool {
        assert(area.w > 0);
        assert(area.h > 0);
        for (k.areas[0..k.count]) |other| {
            if (other.refresh != refresh and covers(other.area, area)) return true;
        }
        return false;
    }

    /// Where the first area kept that `area` covers is, in the order they're sent: past
    /// the last for none.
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

    /// Every area `area` covers let go of, the rest kept in order: shown by the refresh
    /// of `area`, as the framebuffer holds them, never sent on their own over pixels
    /// drawn since.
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

    /// At most one area of each kind, each with something to show, and none reaching
    /// over another, as each other is of another kind.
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

/// Work done ahead of the reader while a refresh is in flight, such as the pages either
/// side of the one shown: as many steps as fit before the refresh finishes
/// (`Screen.show_ahead`), so they never hold it up by more than the one step running as
/// it ends, and the rest one a tick, by the screen whose work it is (`step`), until the
/// work says it's done or its steps run out. Owned by that screen.
pub const Ahead = struct {
    steps_left: u32 = 0,

    /// What a step does: one piece of the work, and what's left after it (`Did`); and
    /// the most pieces the work takes, after which it's dropped.
    pub const Work = struct {
        context: *anyopaque,
        step: *const fn (context: *anyopaque) Did,
        steps_max: u32,
    };

    /// What a step did: a piece of the work, more maybe left (`piece`); nothing, as the
    /// piece is being done beside the event loop (sys/worker.zig), the next step taking
    /// it back once it's done (`waits`), which counts no step, as the piece it waits
    /// for is bounded and counted as it's taken back; or nothing, none left (`none_left`).
    pub const Did = enum { piece, waits, none_left };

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

    /// One step of `work`, if any are left, and what it did: `none_left` once it's done,
    /// or out of steps.
    pub fn step(ahead: *Ahead, work: Work) Did {
        if (ahead.steps_left == 0) return .none_left;
        const did = work.step(work.context);
        switch (did) {
            .piece => ahead.steps_left -= 1,
            .waits => assert(ahead.steps_left > 0), // Still pending: taken back by a step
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

/// When each part of a refresh shown with work ahead ended (`Screen.show_ahead`): its
/// update queued, the work done meanwhile, and the refresh finished.
pub const Shown = struct { queued_us: u64, ahead_us: u64, done_us: u64 };

/// The rows of the screen this build is laid out for, one print each (`row_prints`).
const rows_max = device.screen(device.target).height_px;

/// The one thread that waits for the panel's refreshes, so the screen can tell whether
/// the one in flight has finished without waiting for it (`in_flight_done`): the driver
/// only has a wait that blocks. Started once, before memory is sealed, as a thread's
/// stack is memory asked of the system; it lives as long as noface. Each update sent is
/// posted to it by its marker, and it says when each finished, in two words a futex
/// sleeps on, and a byte down its pipe (`wake`), for a wait that polls.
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
    /// A byte written to it each time an update finishes, after `finished`, so a poll
    /// on its read end ends as one does. Made with the thread, and only emptied by the
    /// screen (`Screen.catch_up`).
    wake: WakePipe = .none,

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

/// What the screen needs of panel driver `P`'s numbers.
fn panel_invariants(comptime P: type) void {
    comptime assert(P.marker_first > Waiter.none); // Never a marker the driver keeps for none
    comptime assert(P.done_kept_max > 0); // A collect takes at least one
}

/// The screen, its refreshes sent by panel driver `P`.
pub fn Screen(comptime P: type) type {
    comptime panel_invariants(P);
    return struct {
        const S = @This();
        const refreshing = Refreshing(P, S);
        const settling = Settling(P, S);

        fd: ?i32, // The display's device; null for a screen in memory only
        map: []align(4096) u8,
        pixels: []u8, // The visible page only
        width: u32,
        height: u32,
        stride: u32,
        next_marker: u32 = P.marker_first,
        in_flight: ?u32 = null, // The update sent and not yet waited for (`send_area`)
        kept: Kept = .{}, // Drawn since it was sent, to show after it (`show_soon`)
        sent_us: u64 = 0, // When the update in flight was sent
        memory_refresh_us: u64 = 0, // In memory: each update's time on noface's clock
        memory_driver_us: u64 = 0, // In memory: a wait for the driver's time (`settle_driver`)
        done_unread: u32 = 0, // Finished since the driver's were collected (`collect_done`)
        waiter: Waiter = .{}, // Its thread holds its address: the screen never moves
        updates: u32 = 0, // Updates sent: a scenario test checks what was redrawn
        /// Each row's print as noface last sent it (`send_area`): none sent yet is 0,
        /// which no row's print is taken for (`row_print`).
        row_prints: [rows_max]u32 = @splat(0),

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

        /// Whether the framebuffer holds, row for row, what noface last sent: false
        /// once another program (the device's own, locking or waking) has drawn into
        /// it, where noface never sent a row, or where it drew and keeps to show soon.
        pub fn shows_own(s: *const S) bool {
            return shows_own_rows(S, s);
        }

        /// The whole screen flashed, from none held: for the launcher handing it back.
        pub fn flash_whole() void {
            flash_screen(P, S);
        }
    };
}

/// How screen `S` refreshes through panel driver `P`: the screen's own (`Screen`), one
/// update in flight at a time, and what's asked to be shown soon kept until it's done.
fn Refreshing(comptime P: type, comptime S: type) type {
    return struct {
        /// Queue a whole-screen refresh of the kind asked for: in flight until `settle`.
        pub fn show(s: *S, r: Refresh) ShowError!void {
            return show_region(s, 0, 0, s.width, s.height, r);
        }

        /// Queue a refresh of part of the screen: in flight until `settle`. Whatever
        /// the screen has in flight is waited for first, and what's kept to show soon
        /// shown first, unless this refresh covers it: then it's shown by this one, as
        /// the framebuffer holds it, never sent on its own over pixels drawn since.
        pub fn show_region(s: *S, left: u32, top: u32, w: u32, h: u32, r: Refresh) ShowError!void {
            const area: Area = .{ .x = left, .y = top, .w = w, .h = h };
            assert(area.within(s.width, s.height));
            s.kept.drop_covered(area);
            try settle_all(P, S, s);
            s.in_flight = try send_area(P, S, s, area, r);
        }

        /// Refresh `r` of part of the screen, already drawn in the framebuffer: sent at
        /// once if the panel is free, else kept, joined with what's kept of its kind, and
        /// sent once the updates before it have finished (`catch_up`): waited for only
        /// where it would reach over part of what's kept of another kind (`Kept`). Only
        /// ever one update in flight.
        pub fn show_soon(s: *S, left: u32, top: u32, w: u32, h: u32, r: Refresh) ShowError!void {
            const area: Area = .{ .x = left, .y = top, .w = w, .h = h };
            return show_area_soon(P, S, s, .{ .area = area, .refresh = r });
        }

        /// Part of the screen, drawn already, kept to be sent by whatever sends what's
        /// kept next (a `show_soon` of kind `r`, joined with it as one, a catch up or a
        /// settle): never sent here, unless it would reach over part of what's kept of
        /// another kind, which is shown first.
        pub fn keep_soon(s: *S, left: u32, top: u32, w: u32, h: u32, r: Refresh) ShowError!void {
            const area: Area = .{ .x = left, .y = top, .w = w, .h = h };
            return keep_area_soon(P, S, s, .{ .area = area, .refresh = r });
        }

        /// What was kept to show soon, sent if the update in flight has finished: never
        /// waits. The event loop calls it each turn, before it waits, with `wake_fd`.
        pub fn catch_up(s: *S) ShowError!void {
            return catch_up_kept(P, S, s);
        }

        /// What ends the event loop's wait once the update in flight finishes, while a
        /// refresh is kept to send after it or the one sent hasn't finished: null when
        /// the panel has nothing left to do, or with no waiter. Null is also what lets a
        /// test run's idle line say the panel's refresh is done (input/idle.zig).
        pub fn wake_fd(s: *const S) ?i32 {
            if (s.waiter.thread == null) return null; // In memory: done as time passes
            if (s.kept.empty() and in_flight_done(S, s)) return null;
            return s.waiter.wake.read_end();
        }
    };
}

/// How screen `S` waits for what it sent through panel driver `P`, and for the driver.
fn Settling(comptime P: type, comptime S: type) type {
    return struct {
        /// How many updates have been sent so far, counting up: two reads say whether
        /// any was sent between them.
        pub fn sent(s: *const S) u32 {
            assert(s.next_marker - P.marker_first == s.updates); // One marker each
            return s.updates;
        }

        /// Waits for the update in flight, if any, and then sends whatever was kept to
        /// show soon and waits for that too: the only way to, as only it knows them.
        pub fn settle(s: *S) ShowError!void {
            return settle_all(P, S, s);
        }

        /// Waits, bounded, for the driver to finish what any program sent
        /// (`wait_driver_idle`), and only then sends what's kept to show soon, so none
        /// goes out over another program's refresh (`settle_driver_first`).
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
    s.waiter.wake = try .open(); // Before the thread, which writes to it
    errdefer s.waiter.wake.close();
    // A signal on the waiter would cut the driver's wait short while the refresh still
    // runs, and the screen would send the next over it: the waiter starts with every
    // one blocked, as a thread takes its starter's, so none reaches it even before its
    // first instruction; they go to the main thread, which handles them, set back as
    // they were once it's started
    const before = linux.block_signals();
    defer linux.restore_signals(before);
    s.waiter.thread = try std.Thread.spawn(config, wait_each(P), .{ fd, &s.waiter });
    assert(s.waiter.wake.read_end() >= 0);
}

/// Ends the waiter, once nothing is in flight: for a test, as noface's lives as long.
fn stop_screen_waiter(comptime S: type, s: *S) void {
    assert(s.in_flight == null); // Nothing left for it to wait for
    const thread = s.waiter.thread.?;
    s.waiter.post(Waiter.stop);
    thread.join();
    s.waiter.wake.close();
    s.waiter = .{};
    assert(s.waiter.thread == null);
}

/// The waiter's loop, on its own thread, for panel driver `P`: each update posted
/// waited for in turn, and said finished, until it's told to stop.
fn wait_each(comptime P: type) fn (i32, *Waiter) void {
    comptime assert(@TypeOf(P.wait) == fn (i32, u32) Waited);
    return struct {
        fn run(fd: i32, w: *Waiter) void {
            assert(fd >= 0);
            // Every signal blocked from its start (`start_screen_waiter`)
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
                w.finished_ok.store(wait_driver(P, fd, marker), .monotonic);
                w.finished.store(marker, .release);
                linux.futex_wake(&w.finished);
                w.wake.signal();
            }
        }
    }.run;
}

/// Waits for update `marker` on panel `P` until the driver says it finished or failed:
/// a wait a signal cut short is made again, as the refresh may still be running, and
/// taking it for finished would send the next over it.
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
    return false; // Cut short without end: a failure, said as one
}

/// Sends refresh `r` of `area` to panel `P`, as the next marker, which it returns.
/// Sets nothing in flight itself: `show_region` does, the one place that keeps it.
fn send_area(comptime P: type, comptime S: type, s: *S, area: Area, r: Refresh) SendError!u32 {
    const region = "screen update {d},{d} {d}x{d}";
    const where = .{ area.x, area.y, area.w, area.h };
    check.thatf(area.w > 0, region ++ " has a width", where);
    check.thatf(area.h > 0, region ++ " has a height", where);
    check.thatf(area.x + area.w <= s.width, region ++ " inside the screen's width", where);
    check.thatf(area.y + area.h <= s.height, region ++ " inside the screen's height", where);
    // Never two at once: the one before was waited for by whoever sent it
    check.thatf(s.in_flight == null, region ++ " sent with none in flight", where);
    const marker = s.next_marker;
    assert(marker >= P.marker_first);
    assert(marker < Waiter.stop);
    s.next_marker += 1;
    s.updates += 1;
    s.sent_us = os.now_us();
    // In memory: nothing to send, but waited for all the same
    const fd = s.fd orelse {
        print_rows(S, s, area);
        return marker;
    };
    collect_done(P, S, s, fd);
    if (!P.send(fd, area, r, marker)) return error.SendUpdate;
    if (s.waiter.thread != null) s.waiter.post(marker);
    // Printed once sent, while the panel refreshes, so the panel never waits for it:
    // noface draws nothing into the framebuffer till this returns. Another program may:
    // drawn in the moment between the send and the print, its pixels are printed as
    // noface's, and its screen may be kept to put back after a lock. Never a refresh
    // sent over another's, as every lock and wake waits for the driver whatever the
    // prints say (screens/lock.zig `settle_stock`)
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
/// A row drawn and kept to show soon, not sent yet, isn't: told apart from one another
/// program drew over, it may be either, so it's taken for not noface's.
fn shows_own_rows(comptime S: type, s: *const S) bool {
    assert(s.height <= rows_max);
    for (0..s.height) |y| {
        if (s.row_prints[y] != row_print(S, s, @intCast(y))) return false;
    }
    return true;
}

/// Row `y`'s pixels' print: never 0, which says no print was kept (`row_prints`).
/// XxHash32: 32-bit multiplies and rotates alone, which a 32-bit ARM core does in a
/// cycle or two, where a 64-bit hash's wide multiplies take several instructions each.
fn row_print(comptime S: type, s: *const S, y: u32) u32 {
    assert(y < s.height);
    const row = s.pixels[y * s.stride ..][0..s.width];
    const result = std.hash.XxHash32.hash(y, row) | 1;
    assert(result != 0);
    return result;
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
        log.info("screen: updates done not collected: {s}", .{@errorName(err)});
        return;
    };
    assert(collected <= P.done_kept_max);
    // A collect that took as many as it can may have left more: the next takes them,
    // once a collect's worth is unread again. Those it took are read, so a next collect
    // never waits out the driver's time on a queue this one emptied
    if (collected < P.done_kept_max) {
        s.done_unread = 0;
    } else {
        s.done_unread -= @min(collected, s.done_unread);
    }
}

/// Waits for `marker`, the update in flight, once: it's no longer in flight whatever
/// the wait says, as the driver has nothing more to say of it.
fn wait_marker(comptime P: type, comptime S: type, s: *S, marker: u32) WaitError!void {
    assert(marker >= P.marker_first);
    assert(marker < s.next_marker);
    check.thatf(s.in_flight == marker, "screen update {d} waited for in flight", .{marker});
    s.in_flight = null;
    const fd = s.fd orelse return wait_in_memory(S, s); // Its time, on noface's clock
    // The waiter's word, or the driver's own without one (a program that only flashes)
    const waiter = s.waiter.thread != null;
    const ok = if (waiter) s.waiter.wait_for(marker) else wait_driver(P, fd, marker);
    if (!ok) return error.WaitComplete;
    s.done_unread += 1;
}

/// Waits, a bounded time, for what the driver is refreshing, with nothing of the
/// screen's own in flight: for drawing over a screen the device's own software may
/// still be refreshing (`Screen.settle_driver`), or flashing it as noface ends.
fn wait_driver_idle(comptime P: type, comptime S: type, s: *S) void {
    assert(s.in_flight == null);
    // In memory: nothing to wait for, but its time waited out on noface's clock
    const fd = s.fd orelse return os.sleep_ms(s.memory_driver_us / std.time.us_per_ms);
    P.wait_idle(fd);
    s.done_unread = 0; // Every marker the driver kept was taken with it
}

/// A screen in memory waits out its update's time (`memory_refresh_us`), on the clock
/// noface reads: a scenario's test clock moves on by it.
fn wait_in_memory(comptime S: type, s: *const S) void {
    assert(s.fd == null);
    assert(s.in_flight == null); // Let go of by `wait_marker`
    const until_us = s.sent_us + s.memory_refresh_us;
    const now = os.now_us();
    if (now >= until_us) return;
    // Rounded up: a wait a little long, never one that ends before the update does
    os.sleep_ms(@divFloor(until_us - now + std.time.us_per_ms - 1, std.time.us_per_ms));
}

/// `soon`, drawn already, kept to show soon and sent if the panel is free
/// (`Screen.show_soon`).
fn show_area_soon(comptime P: type, comptime S: type, s: *S, soon: Soon) ShowError!void {
    try keep_area_soon(P, S, s, soon);
    try catch_up_kept(P, S, s);
    // Sent, or kept behind the one in flight
    if (!s.kept.empty()) assert(s.in_flight != null);
}

/// `soon`, drawn already, kept to show soon, never sent here (`Screen.keep_soon`).
fn keep_area_soon(comptime P: type, comptime S: type, s: *S, soon: Soon) ShowError!void {
    assert(soon.area.w > 0);
    assert(soon.area.h > 0);
    assert(soon.area.within(s.width, s.height));
    if (!s.kept.keep(soon)) {
        // Kept, alone or joined, it would reach over part of another kind's area: what's
        // kept shown first, each by its own refresh, then it's kept alone
        try settle_all(P, S, s);
        const kept_alone = s.kept.keep(soon);
        assert(kept_alone);
    }
    assert(!s.kept.empty());
}

/// The first of what was kept to show soon, sent once the update in flight has
/// finished (`Screen.catch_up`): one, as one update is in flight at a time, the rest
/// each by a catch up once the one before it has finished. The waiter's pipe is emptied
/// before the look, so a byte written after it, its update finished since, ends the
/// next wait.
fn catch_up_kept(comptime P: type, comptime S: type, s: *S) ShowError!void {
    drain_wake(S, s);
    const next = s.kept.first() orelse return;
    if (!in_flight_done(S, s)) return;
    // Finished: let go of at once, nothing left to wait for
    if (s.in_flight) |marker| try wait_marker(P, S, s, marker);
    s.in_flight = try send_area(P, S, s, next.area, next.refresh);
    s.kept.drop_first();
    assert(s.in_flight != null);
}

/// Noface's update in flight waited for, then the driver's, whoever sent it, and only
/// then what's kept to show soon sent and waited for (`Screen.settle_driver`). The
/// driver's wait has no error of its own, and runs whatever noface's own wait said.
/// Once the driver is done, the panel shows the framebuffer as it is, another
/// program's pixels among them: every row is printed so (`shows_own`), and one drawn
/// over again after this is told apart.
fn settle_driver_first(comptime P: type, comptime S: type, s: *S) ShowError!void {
    const own: WaitError!void = if (s.in_flight) |marker| wait_marker(P, S, s, marker) else {};
    assert(s.in_flight == null); // Let go of whatever the wait said
    wait_driver_idle(P, S, s);
    print_rows(S, s, .{ .x = 0, .y = 0, .w = s.width, .h = s.height });
    try own;
    try settle_all(P, S, s);
    assert(s.kept.empty());
}

/// The update in flight waited for, then each area kept to show soon sent and waited
/// for in turn (`Screen.settle`). Each is kept until it's sent, so a send that fails is
/// sent again by the next settle or catch up.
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

/// Empties the waiter's pipe of the bytes each finished update wrote: none with no
/// waiter (a screen in memory).
fn drain_wake(comptime S: type, s: *S) void {
    if (s.waiter.thread == null) return;
    s.waiter.wake.drain();
}

/// Whether the update in flight has finished, or none is: never blocks.
fn in_flight_done(comptime S: type, s: *const S) bool {
    const marker = s.in_flight orelse return true;
    // In memory: done once its time has passed on noface's clock
    if (s.fd == null) return os.now_us() -| s.sent_us >= s.memory_refresh_us;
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
    try s.show(r);
    const queued_us = os.now_us();
    ahead.begin(work);
    // As many steps as the refresh's time allows, each looked at once it's done: the
    // rest are the screen's, a tick at a time
    for (0..work.steps_max) |_| {
        if (in_flight_done(S, s)) break;
        // A piece being done beside leaves nothing to do here: the refresh waited for
        switch (ahead.step(work)) {
            .piece => {},
            .waits, .none_left => break,
        }
    }
    const ahead_us = os.now_us();
    try s.settle();
    const shown: Shown = .{ .queued_us = queued_us, .ahead_us = ahead_us, .done_us = os.now_us() };
    assert(shown.queued_us <= shown.ahead_us); // The monotonic clock, read in turn
    assert(shown.ahead_us <= shown.done_us);
    return shown;
}

/// Each failure is said, not returned: on the way out there's nothing to do but go on.
/// What the driver is refreshing is waited for first, a bounded time: noface's last
/// update if it ended in the middle of one, or the device's own redrawing itself.
fn flash_screen(comptime P: type, comptime S: type) void {
    var screen = S.open() catch |err| {
        log.info("restore: no screen to flash ({s})", .{@errorName(err)});
        return;
    };
    defer screen.close();
    wait_driver_idle(P, S, &screen); // Opened just now: nothing of its own in flight
    screen.show(.flash) catch |err| {
        log.info("restore: flash not sent ({s})", .{@errorName(err)});
        return;
    };
    screen.settle() catch |err| {
        log.info("restore: flash not finished ({s})", .{@errorName(err)});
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
    /// How many waits from now a signal cuts short at once, the refresh still running;
    /// and how many it has, for a test to watch.
    var interrupts_left: std.atomic.Value(u32) = .init(0);
    var interrupted: std.atomic.Value(u32) = .init(0);
    var wait_fails = false;
    /// The driver's waits made, whatever they said: the screen's own count of them.
    var waits: std.atomic.Value(u32) = .init(0);
    var idle_waits: u32 = 0;
    /// The updates finished and kept, not yet collected.
    var kept: u32 = 0;
    var collects: u32 = 0;
    var keeps = true;
    var collect_fails = false;
    /// The last update sent: its part of the screen and its refresh.
    var sent_area: Area = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    var sent_refresh: Refresh = .page;
    /// The driver's waits for whatever it refreshes (`wait_idle`) made before the last
    /// update was sent.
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
        _ = waits.fetchAdd(1, .acq_rel);
        if (interrupts_left.load(.acquire) > 0) {
            _ = interrupts_left.fetchSub(1, .acq_rel);
            _ = interrupted.fetchAdd(1, .acq_rel);
            linux.futex_wake(&interrupted);
            return .interrupted;
        }
        if (wait_fails) return .failed;
        // Bounded by the test letting it go
        while (held.load(.acquire) == 1) linux.futex_wait(&held, 1);
        if (keeps) kept += 1;
        return .done;
    }
    pub fn wait_idle(fd: i32) void {
        assert(fd >= 0);
        idle_waits += 1;
        kept = 0; // Every marker kept taken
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
        interrupts_left.store(0, .release);
        interrupted.store(0, .release);
        wait_fails = false;
        waits.store(0, .release);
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

/// Test screens: a refresh sent and waited for, as each screen of noface does.
fn show_settled(screen: *Screen(NoPanel), r: Refresh) !void {
    try screen.show(r);
    try screen.settle();
    assert(screen.in_flight == null);
}

test "the screen tells its own pixels, as last sent, from another program's" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    try std.testing.expect(!screen.shows_own()); // Nothing sent yet
    try show_settled(&screen, .page);
    try std.testing.expect(screen.shows_own());
    // A row of another's, drawn into the framebuffer the device's software shares
    const last_row = (own.height_px - 1) * screen.stride;
    screen.pixels[last_row] ^= 1;
    try std.testing.expect(!screen.shows_own());
    // Noface's own drawn over it and sent, part of the screen alone: its own again
    try screen.show_region(0, own.height_px - 1, own.width_px, 1, .page);
    try screen.settle();
    try std.testing.expect(screen.shows_own());
}

test "what's kept to show soon is sent only once the driver has finished another's refresh" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    defer screen.fd = null;
    NoPanel.reset();
    defer NoPanel.reset();
    screen.fd = 0; // NoPanel reads nothing from it, and is waited for in place
    try screen.show(.page);
    // Drawn while that one runs, kept behind it; then the device's own software draws
    try screen.keep_soon(0, 0, own.width_px, 1, .clock);
    @memset(screen.pixels, 0);
    try screen.settle_driver();
    try std.testing.expectEqual(@as(u32, 1), NoPanel.idle_waits);
    try std.testing.expectEqual(Refresh.clock, NoPanel.sent_refresh); // The kept one, sent
    try std.testing.expectEqual(@as(u32, 1), NoPanel.idle_waits_at_send); // After the wait
    // Noface's own wait failing: the driver's is waited for all the same
    try screen.show(.page);
    NoPanel.wait_fails = true;
    try std.testing.expectError(error.WaitComplete, screen.settle_driver());
    try std.testing.expectEqual(@as(u32, 2), NoPanel.idle_waits);
}

test "a screen in memory is refused at a size noface isn't laid out for" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    const refused = Screen(NoPanel).fake(allocator, own.height_px + 1, own.width_px);
    try std.testing.expectError(error.UnsupportedScreenSize, refused);
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    try std.testing.expectEqual(own.width_px, screen.width);
    try screen.show(.page);
    try std.testing.expect(screen.in_flight != null);
    try screen.settle();
    try std.testing.expectEqual(@as(?u32, null), screen.in_flight);
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
}

test "a refresh is waited for once, by the screen alone, even when its wait failed" {
    // A marker held anywhere but the screen outlives its word on it (a wait that
    // failed), and was once waited on twice, which panics: the screen keeps the one in
    // flight and lets go of it as it's waited for, whatever the wait says
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    defer screen.fd = null;
    NoPanel.reset();
    defer NoPanel.reset();
    screen.fd = 0; // NoPanel reads nothing from it, and is waited for in place
    try screen.show(.page);
    const first = screen.in_flight.?;
    NoPanel.wait_fails = true;
    try std.testing.expectError(error.WaitComplete, screen.settle());
    try std.testing.expectEqual(@as(?u32, null), screen.in_flight);
    // Nothing in flight now: settling again waits on nothing, the failed one forgotten
    try screen.settle();
    try std.testing.expectEqual(@as(u32, 1), NoPanel.waits.load(.acquire));
    // The next refresh is sent, as one at a time allows, by a marker of its own
    NoPanel.wait_fails = false;
    try screen.show(.page);
    try std.testing.expect(screen.in_flight.? > first);
    try screen.settle();
    try std.testing.expectEqual(@as(u32, 2), NoPanel.waits.load(.acquire));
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
    try screen.show(.page);
    try std.testing.expect(!in_flight_done(Screen(NoPanel), &screen));
    try std.testing.expect(!in_flight_done(Screen(NoPanel), &screen));
    NoPanel.held.store(0, .release);
    linux.futex_wake(&NoPanel.held);
    try screen.settle();
    try std.testing.expect(in_flight_done(Screen(NoPanel), &screen));
    // The next one, waited for without being asked about first
    try show_settled(&screen, .screen);
}

test "a signal cutting the driver's wait short is never taken for the refresh done" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    defer screen.fd = null;
    NoPanel.reset();
    defer NoPanel.reset();
    screen.fd = 0; // NoPanel reads nothing from it
    try screen.start_waiter();
    // Three signals while the driver still refreshes: the waiter waits again each time
    const signals: u32 = 3;
    NoPanel.held.store(1, .release);
    NoPanel.interrupts_left.store(signals, .release);
    try screen.show(.page);
    // Bounded: the waiter's waits are cut short at once, `signals` times
    while (NoPanel.interrupted.load(.acquire) < signals) {
        linux.futex_wait(&NoPanel.interrupted, NoPanel.interrupted.load(.acquire));
    }
    try std.testing.expect(!in_flight_done(Screen(NoPanel), &screen));
    try std.testing.expect(!in_flight_done(Screen(NoPanel), &screen));
    NoPanel.held.store(0, .release);
    linux.futex_wake(&NoPanel.held);
    try screen.settle(); // Finished well, not failed
    stop_screen_waiter(Screen(NoPanel), &screen);
    // Waited for in place, as on the main thread: the same, and signals without end
    // are a failure, said as one, as is the driver's own
    NoPanel.interrupts_left.store(signals, .release);
    try show_settled(&screen, .page);
    try std.testing.expectEqual(2 * signals, NoPanel.interrupted.load(.acquire));
    NoPanel.interrupts_left.store(interrupts_max, .release);
    try screen.show(.page);
    try std.testing.expectError(error.WaitComplete, screen.settle());
    NoPanel.wait_fails = true;
    try screen.show(.page);
    try std.testing.expectError(error.WaitComplete, screen.settle());
    const all = 2 * signals + interrupts_max; // The failure's wait never made again
    try std.testing.expectEqual(all, NoPanel.interrupted.load(.acquire));
}

test "the driver is waited for before drawing over what another program sent it" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    defer screen.fd = null;
    NoPanel.reset();
    defer NoPanel.reset();
    // In memory: nothing to wait for
    try screen.settle_driver();
    try std.testing.expectEqual(@as(u32, 0), NoPanel.idle_waits);
    screen.fd = 0; // NoPanel reads nothing from it
    try screen.show(.page);
    try screen.settle_driver(); // Its own first, then the driver's
    try std.testing.expectEqual(@as(?u32, null), screen.in_flight);
    try std.testing.expectEqual(@as(u32, 1), NoPanel.idle_waits);
    // Every marker kept was taken with it: none is collected for a while
    try std.testing.expectEqual(@as(u32, 0), screen.done_unread);
}

/// Work for the test below: steps until it has done `steps`, counting them.
const TestWork = struct {
    done: u32 = 0,
    steps: u32,

    fn step(context: *anyopaque) Ahead.Did {
        const w: *TestWork = @ptrCast(@alignCast(context));
        assert(w.done < w.steps);
        w.done += 1;
        return if (w.done < w.steps) .piece else .none_left;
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
    try std.testing.expectEqual(Ahead.Did.piece, ahead.step(as_work));
    try std.testing.expectEqual(Ahead.Did.piece, ahead.step(as_work));
    try std.testing.expectEqual(Ahead.Did.none_left, ahead.step(as_work)); // Its last
    try std.testing.expect(!ahead.pending());
    try std.testing.expectEqual(@as(u32, 3), work.done);
    // Out of steps before the work is done: dropped all the same
    work = .{ .steps = 3 };
    var one_step = as_work;
    one_step.steps_max = 1;
    ahead.begin(one_step);
    try std.testing.expectEqual(Ahead.Did.none_left, ahead.step(as_work));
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
    try show_settled(&screen, .page);
    try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 0), NoPanel.collects);
    // As many as it takes: collected before the next, which then finishes too
    try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 1), NoPanel.collects);
    try std.testing.expectEqual(@as(u32, 1), NoPanel.kept);
    // Those it took are read: the next isn't collected from a queue it emptied, which
    // on the device waits out the driver's time
    try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 1), NoPanel.collects);
    // A collect that fails is made again before each next update, not latched off
    NoPanel.collect_fails = true;
    try show_settled(&screen, .page);
    try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 3), NoPanel.collects);
    NoPanel.collect_fails = false;
    try show_settled(&screen, .page); // Takes as many as it can
    try show_settled(&screen, .page); // And the rest after
    try std.testing.expectEqual(@as(u32, 5), NoPanel.collects);
    try std.testing.expectEqual(@as(u32, 2), NoPanel.kept);
    // A driver that keeps none (its night or fast modes) is never collected from,
    // which would wait out its time; once it keeps them again, they're collected
    NoPanel.keeps = false;
    for (0..2 * NoPanel.done_kept_max) |_| try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 5), NoPanel.collects);
    NoPanel.keeps = true;
    for (0..NoPanel.done_kept_max) |_| try show_settled(&screen, .page);
    try std.testing.expectEqual(@as(u32, 6), NoPanel.collects);
}

/// Whether `fd` has something to read, waiting up to `timeout_ms` for it.
fn readable(fd: i32, timeout_ms: i32) bool {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    return linux.poll(&fds, 1, timeout_ms) == 1;
}

test "refreshes asked while one runs are kept, joined, and sent as one once it's done" {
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
    const band = own.height_px / 4;
    // The panel free: the first is sent at once, and nothing is kept
    NoPanel.held.store(1, .release);
    try screen.show_soon(0, 0, own.width_px, band, .page);
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
    try std.testing.expect(screen.kept.empty());
    // Nothing kept, but the wait still ends as it finishes: idle only once it has
    try std.testing.expect(!readable(screen.wake_fd().?, 0));
    // Two while it runs, as keys typed faster than the panel: drawn, kept, joined
    try screen.show_soon(0, band, own.width_px, band, .page);
    try screen.show_soon(0, 2 * band, own.width_px, band, .page);
    try screen.catch_up();
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
    const joined: Area = .{ .x = 0, .y = band, .w = own.width_px, .h = 2 * band };
    try std.testing.expectEqual(joined, screen.kept.first().?.area);
    try std.testing.expectEqual(@as(u32, 1), screen.kept.count); // One of its kind
    const wake = screen.wake_fd().?;
    try std.testing.expect(!readable(wake, 0));
    // The panel done: the wake says so, and the next look sends the two as one
    NoPanel.held.store(0, .release);
    linux.futex_wake(&NoPanel.held);
    try std.testing.expect(readable(wake, -1)); // Bounded: the waiter writes as it's let go
    try screen.catch_up();
    try std.testing.expectEqual(@as(u32, 2), screen.updates);
    try std.testing.expectEqual(joined, NoPanel.sent_area);
    try std.testing.expectEqual(Refresh.page, NoPanel.sent_refresh);
    try std.testing.expect(screen.kept.empty());
    try screen.settle();
    try std.testing.expectEqual(@as(?i32, null), screen.wake_fd()); // Nothing kept
}

test "refreshes of another kind asked while one runs are kept behind, each sent as asked" {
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
    const band = own.height_px / 4;
    NoPanel.held.store(1, .release);
    try screen.show_soon(0, 0, own.width_px, band, .page);
    // A strip of grays while it runs, then text typed twice: the strip kept first, never
    // joined with the text, which joins with itself behind it
    try screen.show_soon(0, band, own.width_px, band, .clock);
    try screen.show_soon(0, 2 * band, own.width_px, band, .page);
    try screen.show_soon(0, 3 * band, own.width_px, band, .page);
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
    try std.testing.expectEqual(@as(u32, 2), screen.kept.count);
    const strip: Area = .{ .x = 0, .y = band, .w = own.width_px, .h = band };
    const text: Area = .{ .x = 0, .y = 2 * band, .w = own.width_px, .h = 2 * band };
    try std.testing.expectEqual(Soon{ .area = strip, .refresh = .clock }, screen.kept.first().?);
    // The panel done: the strip next, by its own refresh, the text still kept
    NoPanel.held.store(0, .release);
    linux.futex_wake(&NoPanel.held);
    try std.testing.expect(readable(screen.wake_fd().?, -1)); // Bounded: written as let go
    try screen.catch_up();
    try std.testing.expectEqual(@as(u32, 2), screen.updates);
    try std.testing.expectEqual(strip, NoPanel.sent_area);
    try std.testing.expectEqual(Refresh.clock, NoPanel.sent_refresh);
    try std.testing.expectEqual(Soon{ .area = text, .refresh = .page }, screen.kept.first().?);
    // The wait still ends while the text is kept; settling sends it after the strip
    try std.testing.expect(screen.wake_fd() != null);
    try screen.settle();
    try std.testing.expectEqual(@as(u32, 3), screen.updates);
    try std.testing.expectEqual(text, NoPanel.sent_area);
    try std.testing.expectEqual(Refresh.page, NoPanel.sent_refresh);
    try std.testing.expect(screen.kept.empty());
    // Kept again, both kinds, then a refresh over the strip alone: the strip's shown by
    // it, never sent on its own, and the text sent first, by its own refresh
    NoPanel.held.store(1, .release);
    try screen.show_soon(0, 0, own.width_px, band, .page);
    try screen.show_soon(0, band, own.width_px, band, .clock);
    try screen.show_soon(0, 2 * band, own.width_px, band, .page);
    NoPanel.held.store(0, .release);
    linux.futex_wake(&NoPanel.held);
    try screen.show_region(0, band, own.width_px, band, .screen);
    try std.testing.expectEqual(@as(u32, 6), screen.updates);
    try std.testing.expectEqual(Refresh.screen, NoPanel.sent_refresh);
    try std.testing.expect(screen.kept.empty());
    try screen.settle();
}

test "what's kept to show soon holds one area of each kind, in the order first asked" {
    const own = device.screen(device.target);
    const kinds = std.enums.values(Refresh);
    const band = own.height_px / Kept.kinds_count; // A band for each kind
    var kept: Kept = .{};
    try std.testing.expectEqual(@as(?Soon, null), kept.first());
    // Every kind, each kept once, in turn, each in a band of its own
    for (kinds, 0..) |r, i| {
        const top: u32 = @intCast(i * band);
        const area: Area = .{ .x = 0, .y = top, .w = own.width_px, .h = band };
        try std.testing.expect(kept.keep(.{ .area = area, .refresh = r }));
    }
    try std.testing.expectEqual(Kept.kinds_count, kept.count);
    // One more of a kind kept already joins it, at its place: no room is taken
    const last_top: u32 = @intCast((kinds.len - 1) * band);
    const last_half: Area = .{ .x = 0, .y = last_top, .w = own.width_px, .h = band / 2 };
    try std.testing.expect(kept.keep(.{ .area = last_half, .refresh = kinds[kinds.len - 1] }));
    try std.testing.expectEqual(Kept.kinds_count, kept.count);
    // One whose join would reach over part of the band before is kept by none
    const half: Area = .{ .x = 0, .y = last_top - band / 2, .w = own.width_px, .h = band };
    try std.testing.expect(!kept.keep(.{ .area = half, .refresh = kinds[kinds.len - 1] }));
    const last = kept.areas[kinds.len - 1];
    try std.testing.expectEqual(last_top, last.area.y); // As it was
    try std.testing.expectEqual(band, last.area.h);
    try std.testing.expectEqual(kinds[0], kept.first().?.refresh);
    // Sent in the order asked
    kept.drop_first();
    try std.testing.expectEqual(kinds[1], kept.first().?.refresh);
    // A refresh of the second band covers the second kind's alone
    kept.drop_covered(.{ .x = 0, .y = band, .w = own.width_px, .h = band });
    try std.testing.expectEqual(Kept.kinds_count - 2, kept.count);
    try std.testing.expectEqual(kinds[2], kept.first().?.refresh);
    // A refresh of the whole screen covers every one
    kept.drop_covered(.{ .x = 0, .y = 0, .w = own.width_px, .h = own.height_px });
    try std.testing.expect(kept.empty());
}

test "an area of a new kind is shown by another kind's it's inside, kept for one it covers" {
    const own = device.screen(device.target);
    const band = own.height_px / 4;
    var kept: Kept = .{};
    // A page kept over the top half, then a clock inside it: shown by the page's, which
    // the framebuffer holds it for, nothing more kept
    const page: Area = .{ .x = 0, .y = 0, .w = own.width_px, .h = 2 * band };
    try std.testing.expect(kept.keep(.{ .area = page, .refresh = .page }));
    const clock: Area = .{ .x = 0, .y = band, .w = own.width_px / 2, .h = band };
    try std.testing.expect(kept.keep(.{ .area = clock, .refresh = .clock }));
    try std.testing.expectEqual(@as(u32, 1), kept.count);
    try std.testing.expectEqual(Soon{ .area = page, .refresh = .page }, kept.first().?);
    // One reaching over part of it is kept by none, the page as it was
    const across: Area = .{ .x = 0, .y = band, .w = own.width_px, .h = 2 * band };
    try std.testing.expect(!kept.keep(.{ .area = across, .refresh = .clock }));
    try std.testing.expectEqual(Soon{ .area = page, .refresh = .page }, kept.first().?);
    // One beside it, reaching over none, is kept behind it
    const below: Area = .{ .x = 0, .y = 2 * band, .w = own.width_px, .h = band };
    try std.testing.expect(kept.keep(.{ .area = below, .refresh = .clock }));
    try std.testing.expectEqual(@as(u32, 2), kept.count);
    // A screen over both, covering each whole: kept in the place of the first, alone
    const whole: Area = .{ .x = 0, .y = 0, .w = own.width_px, .h = 3 * band };
    try std.testing.expect(kept.keep(.{ .area = whole, .refresh = .screen }));
    try std.testing.expectEqual(@as(u32, 1), kept.count);
    try std.testing.expectEqual(Soon{ .area = whole, .refresh = .screen }, kept.first().?);
}

test "a strip inside a page kept behind a refresh is never waited for, shown by the page" {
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
    const band = own.height_px / 4;
    NoPanel.held.store(1, .release);
    try screen.show_soon(0, 3 * band, own.width_px, band, .screen); // In flight, held
    // A page band from the top, kept behind it, then the clock's strip inside it: the
    // panel still held, so a wait here would never end; nothing is sent meanwhile
    try screen.show_soon(0, 0, own.width_px, 2 * band, .page);
    try screen.show_soon(0, 0, own.width_px, band / 2, .clock);
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
    try std.testing.expectEqual(@as(u32, 1), screen.kept.count);
    const page: Area = .{ .x = 0, .y = 0, .w = own.width_px, .h = 2 * band };
    try std.testing.expectEqual(Soon{ .area = page, .refresh = .page }, screen.kept.first().?);
    // The panel done: the page sent, the strip shown by it, nothing left
    NoPanel.held.store(0, .release);
    linux.futex_wake(&NoPanel.held);
    try std.testing.expect(readable(screen.wake_fd().?, -1)); // Bounded: written as let go
    try screen.catch_up();
    try std.testing.expectEqual(@as(u32, 2), screen.updates);
    try std.testing.expectEqual(page, NoPanel.sent_area);
    try std.testing.expectEqual(Refresh.page, NoPanel.sent_refresh);
    try std.testing.expect(screen.kept.empty());
    try screen.settle();
}

test "text whose join would reach over a strip kept is shown after it, never over it" {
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
    const band = own.height_px / 4;
    NoPanel.held.store(1, .release);
    try screen.show_soon(0, 3 * band, own.width_px, band, .screen); // In flight
    // Text above a strip of grays, then text below it, each half as wide: joined, the
    // text would reach over part of the strip, so what's kept is shown first, each by
    // its own refresh
    const text_w = own.width_px / 2;
    try screen.show_soon(0, 0, text_w, band, .page);
    try screen.show_soon(0, band, own.width_px, band, .clock);
    try std.testing.expectEqual(@as(u32, 2), screen.kept.count);
    NoPanel.held.store(0, .release);
    linux.futex_wake(&NoPanel.held);
    try screen.show_soon(0, 2 * band, text_w, band, .page);
    // The first, the two kept in turn, then the text below alone, by the page's
    try std.testing.expectEqual(@as(u32, 4), screen.updates);
    try std.testing.expectEqual(Refresh.page, NoPanel.sent_refresh);
    const below: Area = .{ .x = 0, .y = 2 * band, .w = text_w, .h = band };
    try std.testing.expectEqual(below, NoPanel.sent_area);
    try std.testing.expect(screen.kept.empty());
    try screen.settle();
    try std.testing.expectEqual(@as(u32, 4), screen.updates);
}

test "settling, or a refresh of another kind, sends what was kept first" {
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
    const band = own.height_px / 4;
    NoPanel.held.store(1, .release);
    try screen.show_soon(0, 0, own.width_px, band, .page);
    try screen.show_soon(0, band, own.width_px, band, .page);
    NoPanel.held.store(0, .release);
    linux.futex_wake(&NoPanel.held);
    try screen.settle();
    try std.testing.expectEqual(@as(u32, 2), screen.updates);
    try std.testing.expectEqual(@as(?u32, null), screen.in_flight);
    try std.testing.expect(screen.kept.empty());
    // Kept again, then a flash of the band under it: the kept one goes first, never
    // under it
    NoPanel.held.store(1, .release);
    try screen.show_soon(0, 0, own.width_px, band, .page);
    try screen.show_soon(0, band, own.width_px, band, .page);
    NoPanel.held.store(0, .release);
    linux.futex_wake(&NoPanel.held);
    try screen.show_region(0, 2 * band, own.width_px, band, .flash);
    try std.testing.expectEqual(@as(u32, 5), screen.updates);
    try std.testing.expectEqual(Refresh.flash, NoPanel.sent_refresh);
    try screen.settle();
    // Kept again, then a whole new screen over it: shown by the screen's own refresh,
    // never sent on its own first, a blink of pixels the screen has drawn over
    NoPanel.held.store(1, .release);
    try screen.show_soon(0, 0, own.width_px, band, .page);
    try screen.show_soon(0, band, own.width_px, band, .page);
    NoPanel.held.store(0, .release);
    linux.futex_wake(&NoPanel.held);
    try screen.show(.screen);
    try std.testing.expectEqual(@as(u32, 7), screen.updates);
    try std.testing.expectEqual(Refresh.screen, NoPanel.sent_refresh);
    try std.testing.expect(screen.kept.empty());
    try screen.settle();
}

test "a screen in memory takes its refresh's time on noface's clock" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    const start_us: u64 = 1_000_000;
    os.fake_us = start_us;
    defer os.fake_us = null;
    screen.memory_refresh_us = device.refreshes(device.target).quickest_ms * std.time.us_per_ms;
    const band = own.height_px / 4;
    try screen.show_soon(0, 0, own.width_px, band, .page);
    try screen.show_soon(0, band, own.width_px, band, .page); // Kept: the first still runs
    try screen.catch_up();
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
    os.fake_us = start_us + screen.memory_refresh_us;
    try screen.catch_up(); // Its time passed: the kept one sent
    try std.testing.expectEqual(@as(u32, 2), screen.updates);
    try screen.settle(); // Waited out on the clock
    try std.testing.expectEqual(start_us + 2 * screen.memory_refresh_us, os.now_us());
}
