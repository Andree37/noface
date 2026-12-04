//! The screen noface draws on, on any e-ink reader: pixels in memory the framebuffer
//! maps, and refreshes asked of its panel by what they're for (`Refresh`). How a refresh
//! is sent, and which waveform does it, is the panel driver's (`P`, a module in
//! src/panels/ conforming to platform/contracts.zig `Panel`); src/platform.zig picks it.
const std = @import("std");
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
    if (!P.send(fd, area, r, marker)) return error.SendUpdate;
    return marker;
}

fn wait_marker(comptime P: type, comptime S: type, s: *S, marker: u32) WaitError!void {
    // Only a marker of an update already sent can complete
    assert(marker >= P.marker_first);
    assert(marker < s.next_marker);
    const fd = s.fd orelse return; // In memory: nothing to wait for
    if (!P.wait(fd, marker)) return error.WaitComplete;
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
