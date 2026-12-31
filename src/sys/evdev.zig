//! The kernel's input events: what a touch panel or a key sends, and how a device
//! is opened and asked about its range.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("calls.zig");
const os = @import("os.zig");
const failed = os.failed;

const log = std.log.scoped(.evdev);

/// One event as the kernel hands it over.
pub const InputEvent = extern struct { sec: u32, usec: u32, kind: u16, code: u16, value: i32 };

/// The ioctl request that takes a device's events for noface alone.
pub const eviocgrab: u32 = 0x40044590;
/// The ioctl request that sets which clock stamps a device's events.
pub const eviocsclockid: u32 = 0x400445a0;
/// The ioctl request for an axis's range, less the axis's code.
const eviocgabs: u32 = 0x80184540;
pub const eviocgabs_x: u32 = eviocgabs + abs_mt_x;
pub const eviocgabs_y: u32 = eviocgabs + abs_mt_y;
/// The ioctl request for each touch slot's value of an axis (`SlotValues`).
pub const eviocgmtslots: u32 = 0x800c450a;

/// The kind of event that ends a packet of them.
pub const ev_syn = 0;
pub const ev_key = 1;
pub const ev_abs = 3;
pub const key_power = 116;
/// The key held while a finger is down, which the stock screens wait for.
pub const btn_touch = 0x14a;
pub const abs_mt_slot = 0x2f;
/// A contact's size.
pub const abs_mt_touch_major = 0x30;
pub const abs_mt_x = 0x35;
pub const abs_mt_y = 0x36;
pub const abs_mt_tracking = 0x39;

/// What `eviocgabs` fills.
const AxisInfo = extern struct {
    value: i32 = 0,
    minimum: i32 = 0,
    maximum: i32 = 0,
    fuzz: i32 = 0,
    flat: i32 = 0,
    resolution: i32 = 0,
};
/// What `eviocgmtslots` is given an axis's code in, and fills.
const SlotValues = extern struct { code: u32, values: [2]i32 = .{ 0, 0 } };

/// The bytes an ioctl request says its argument takes.
fn argument_bytes(request: u32) u32 {
    const size_shift = 16;
    const size_mask = 0x3fff;
    return (request >> size_shift) & size_mask;
}

comptime {
    const kernel_event_bytes = 16;
    assert(@sizeOf(InputEvent) == kernel_event_bytes);
    assert(argument_bytes(eviocgabs) == @sizeOf(AxisInfo));
    assert(argument_bytes(eviocgmtslots) == @sizeOf(SlotValues));
    assert(abs_mt_slot < abs_mt_x);
    assert(abs_mt_x < abs_mt_y);
    assert(abs_mt_y < abs_mt_tracking);
    assert(ev_key != ev_abs);
}

pub fn open_input(path: [*:0]const u8) !i32 {
    assert(path[0] == '/');
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (failed(rc)) return error.InputOpen;
    const fd: i32 = @intCast(rc);
    assert(fd >= 0);
    const clock_of_now_us: i32 = @backingInt(std.os.linux.CLOCK.MONOTONIC);
    if (failed(linux.ioctl(fd, eviocsclockid, @intFromPtr(&clock_of_now_us)))) {
        log.info("{s}: its events keep the time of another clock", .{path});
    }
    return fd;
}

/// The end of an axis's range, `axis_max_least` for a device that doesn't say.
pub fn axis_max(fd: i32, request: u32) i32 {
    assert(fd >= 0);
    assert(request == eviocgabs_x or request == eviocgabs_y);
    var info: AxisInfo = .{};
    if (failed(linux.ioctl(fd, request, @intFromPtr(&info)))) return axis_max_least;
    return @max(info.maximum, axis_max_least);
}

/// The end of the shortest range a touch can be placed in.
const axis_max_least = 1;

/// Current position of a multitouch axis in both slots: zero in each, as with no touch,
/// for a device that doesn't say.
pub fn slot_values(fd: i32, code: u32) [2]i32 {
    assert(fd >= 0);
    assert(code == abs_mt_x or code == abs_mt_y);
    var slots: SlotValues = .{ .code = code };
    if (failed(linux.ioctl(fd, eviocgmtslots, @intFromPtr(&slots)))) return .{ 0, 0 };
    return slots.values;
}
