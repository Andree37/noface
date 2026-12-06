//! The screen noface draws on, on any e-ink reader: pixels in memory the framebuffer
//! maps, and refreshes asked of its panel by what they're for (`Refresh`). How a refresh
//! is sent, and which waveform does it, is the panel driver's (`P`, a module in
//! src/panels/ conforming to platform/contracts.zig `Panel`); src/platform.zig picks it.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const check = @import("../base/check.zig");
const fb = @import("fb.zig");
const linux = @import("../sys/calls.zig");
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

/// A refresh waited for apart from the caller, on a thread of its own, so the caller
/// can work while the panel changes and look between pieces of that work whether it
/// has finished: the driver only has a wait that blocks. Made in place by
/// `Screen.wait_apart`, as the thread holds its address, and owned by the caller, who
/// must `finish` it before it goes: the thread is only joined there.
pub const Apart = struct {
    done: std.atomic.Value(bool) = .init(false),
    /// Whether the driver said it finished, written by the waiter before `done`.
    finished_ok: bool = false,
    waiter: ?std.Thread = null,

    /// Whether the refresh has finished: never blocks.
    pub fn is_done(w: *const Apart) bool {
        return w.done.load(.acquire);
    }

    /// Waits for the refresh to finish, if it hasn't, and lets the waiter go.
    pub fn finish(w: *Apart) WaitError!void {
        if (w.waiter) |thread| thread.join();
        w.waiter = null;
        assert(w.is_done()); // Joined, or waited for in place
        if (!w.finished_ok) return error.WaitComplete;
    }

    /// The refresh finished, as the driver said: the last the waiter touches.
    fn set_done(w: *Apart, ok: bool) void {
        assert(!w.is_done()); // Once per refresh
        w.finished_ok = ok;
        w.done.store(true, .release);
        assert(w.is_done()); // Seen by the caller from now on, `finished_ok` with it
    }
};

/// The waiter's stack: the standard library's own size. It makes one call to the driver,
/// but a C library's threads also hold its thread-local storage on the stack, and refuse
/// a stack smaller than that and its own least (glibc refused 64 KiB in a test binary);
/// the size is only reserved, the waiter touching a few pages of it.
const waiter_stack_bytes = std.Thread.SpawnConfig.default_stack_size;

/// The screen, its refreshes sent by panel driver `P`.
pub fn Screen(comptime P: type) type {
    comptime assert(P.marker_first > 0); // Never a marker the driver keeps for none
    return struct {
        const S = @This();

        fd: ?i32, // The display's device; null for a screen in memory only
        map: []align(4096) u8,
        pixels: []u8, // The visible page only
        width: u32,
        height: u32,
        stride: u32,
        next_marker: u32 = P.marker_first,
        /// Whether the driver keeps the markers of updates done for collecting, until a
        /// collect finds it kept none (`collect_done`).
        collecting: bool = true,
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

        /// Queue a whole-screen refresh of the kind asked for, and return its marker.
        pub fn show(s: *S, r: Refresh) SendError!u32 {
            return s.show_region(0, 0, s.width, s.height, r);
        }

        /// Queue a refresh of part of the screen, and return its marker.
        pub fn show_region(
            s: *S,
            left: u32,
            top: u32,
            width: u32,
            height: u32,
            r: Refresh,
        ) SendError!u32 {
            const area: Area = .{ .left = left, .top = top, .width = width, .height = height };
            return send_area(P, S, s, area, r);
        }

        pub fn wait_complete(s: *S, marker: u32) WaitError!void {
            return wait_marker(P, S, s, marker);
        }

        /// Waits for refresh `marker` apart from the caller (`Apart`), into `apart`.
        pub fn wait_apart(s: *S, marker: u32, apart: *Apart) void {
            wait_marker_apart(P, S, s, marker, apart);
        }

        /// The whole screen flashed, from no screen held: for the launcher as it hands
        /// the screen back to the device's own software.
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

/// Sends refresh `r` of `area` to panel `P`, as the next marker, which it returns.
fn send_area(comptime P: type, comptime S: type, s: *S, area: Area, r: Refresh) SendError!u32 {
    const region = "screen update {d},{d} {d}x{d}";
    const where = .{ area.left, area.top, area.width, area.height };
    check.thatf(area.width > 0, region ++ " has a width", where);
    check.thatf(area.height > 0, region ++ " has a height", where);
    check.thatf(area.left + area.width <= s.width, region ++ " inside the screen's width", where);
    check.thatf(area.top + area.height <= s.height, region ++ " inside the screen's height", where);
    const marker = s.next_marker;
    s.next_marker += 1;
    assert(marker >= P.marker_first);
    s.updates += 1;
    const fd = s.fd orelse return marker; // In memory: nothing to send
    if (marker > P.marker_first) collect_done(P, S, s, fd);
    if (!P.send(fd, area, r, marker)) return error.SendUpdate;
    return marker;
}

/// Collects the markers the driver keeps of the updates sent before, which have finished:
/// each is waited for before the next is sent. They're kept for whoever reads them, who
/// is paused while noface runs, and unread they fill the driver's queue (P.collect). The
/// collect waits for one to be queued, and the driver queues none in some modes of its
/// own, so a collect that finds none (after the driver's two seconds) is the last.
fn collect_done(comptime P: type, comptime S: type, s: *S, fd: i32) void {
    assert(fd >= 0);
    assert(s.next_marker > P.marker_first + 1); // One sent before the one being sent
    if (!s.collecting) return;
    s.collecting = P.collect(fd) > 0;
    // Said on the device, never in a test, where it would read as a failure
    if (!s.collecting and !builtin.is_test) {
        std.debug.print("screen: the driver keeps no updates done\n", .{});
    }
}

fn wait_marker(comptime P: type, comptime S: type, s: *S, marker: u32) WaitError!void {
    // Only a marker of an update already sent can complete
    assert(marker >= P.marker_first);
    assert(marker < s.next_marker);
    const fd = s.fd orelse return; // In memory: nothing to wait for
    if (!P.wait(fd, marker)) return error.WaitComplete;
}

fn wait_marker_apart(comptime P: type, comptime S: type, s: *S, marker: u32, apart: *Apart) void {
    // Only a marker of an update already sent can complete
    assert(marker >= P.marker_first);
    assert(marker < s.next_marker);
    apart.* = .{};
    const fd = s.fd orelse return apart.set_done(true); // In memory: nothing to wait for
    const config: std.Thread.SpawnConfig = .{ .stack_size = waiter_stack_bytes };
    const wait_into = Waiter(P).wait_into;
    apart.waiter = std.Thread.spawn(config, wait_into, .{ fd, marker, apart }) catch {
        // No thread to spare: waited for here, nothing done while the panel changes
        return wait_into(fd, marker, apart);
    };
}

/// The waiter of panel driver `P`'s refreshes.
fn Waiter(comptime P: type) type {
    // A panel driver's, waiting on markers it counts from its first
    comptime assert(P.marker_first > 0);
    comptime assert(@TypeOf(P.wait) == fn (i32, u32) bool);
    return struct {
        /// The driver's wait for `marker`, said in `apart` once it returns.
        fn wait_into(fd: i32, marker: u32, apart: *Apart) void {
            assert(fd >= 0);
            assert(!apart.is_done());
            apart.set_done(P.wait(fd, marker));
        }
    };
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

/// A panel driver that sends nothing, for the tests below.
const NoPanel = struct {
    pub const marker_first: u32 = 1;
    pub fn accepts(name: []const u8) bool {
        return name.len == 0;
    }
    pub fn send(fd: i32, area: Area, r: Refresh, marker: u32) bool {
        _ = .{ fd, area, r, marker };
        return true;
    }
    pub fn wait(fd: i32, marker: u32) bool {
        _ = .{ fd, marker };
        return true;
    }
    /// Keeps each update done until it's collected, or none once `keeps_none`.
    var keeps_none = false;
    var collected: u32 = 0;
    pub fn collect(fd: i32) u32 {
        _ = fd;
        if (keeps_none) return 0;
        collected += 1;
        return 1;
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
    try screen.wait_complete(marker);
    try std.testing.expectEqual(@as(u32, 1), screen.updates);
}

test "a refresh waited for apart is done once the driver's wait returns" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    var apart: Apart = undefined;
    screen.wait_apart(try screen.show(.screen), &apart);
    try std.testing.expect(apart.is_done()); // A screen in memory: done at once
    try apart.finish();
    // Through the driver, on a thread of its own: done once it's joined
    screen.fd = 0; // NoPanel reads nothing from it
    screen.wait_apart(try screen.show(.screen), &apart);
    try apart.finish();
    try std.testing.expect(apart.is_done());
    screen.fd = null;
}

test "the updates done are collected before each next update, until the driver keeps none" {
    const own = device.screen(device.target);
    const allocator = std.testing.allocator;
    var screen = try Screen(NoPanel).fake(allocator, own.width_px, own.height_px);
    defer allocator.free(screen.map);
    defer screen.fd = null;
    screen.fd = 0; // NoPanel reads nothing from it
    NoPanel.collected = 0;
    NoPanel.keeps_none = false;
    defer NoPanel.keeps_none = false;
    // None sent before the first: nothing of this screen's to collect
    try screen.wait_complete(try screen.show(.page));
    try std.testing.expectEqual(@as(u32, 0), NoPanel.collected);
    try screen.wait_complete(try screen.show(.page));
    try screen.wait_complete(try screen.show(.page));
    try std.testing.expectEqual(@as(u32, 2), NoPanel.collected);
    // A collect that finds none is the last: each would wait out the driver's time
    NoPanel.keeps_none = true;
    try screen.wait_complete(try screen.show(.page));
    try std.testing.expect(!screen.collecting);
    NoPanel.keeps_none = false;
    try screen.wait_complete(try screen.show(.page));
    try std.testing.expectEqual(@as(u32, 2), NoPanel.collected);
}
