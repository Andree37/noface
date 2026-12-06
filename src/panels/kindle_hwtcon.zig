//! The e-ink driver of every Kindle since 2021 (MediaTek hwtcon_v2): which waveform does
//! each refresh, and the update and wait the driver takes. Struct layout and ioctl
//! numbers are the driver's userspace interface, from the hwtcon_v2 headers in the Linux
//! kernel source Amazon publishes. Conforms to platform/contracts.zig `Panel`.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const failed = os.failed;
const epd = @import("../epd/screen.zig");
const fb = @import("../epd/fb.zig");

const Refresh = epd.Refresh;
const Area = epd.Area;

const Waveform = enum(u32) {
    du = 1,
    gc16 = 2,
    gl16 = 3,
    reagl = 4,
    a2 = 6,
    du4 = 7,
};

const UpdateMode = enum(u32) { partial = 0, full = 1 };

/// How this panel does a refresh.
const How = struct { waveform: Waveform, mode: UpdateMode };

/// The waveform and mode for refresh `r`: MediaTek's table, on the Paperwhite 12.
fn on_this_panel(r: Refresh) How {
    const how: How = switch (r) {
        .page => .{ .waveform = .reagl, .mode = .partial },
        // From black and white back to grays: GC16 settles them without a flash
        .clean => .{ .waveform = .gc16, .mode = .partial },
        .screen => .{ .waveform = .gc16, .mode = .partial },
        .flash => .{ .waveform = .gc16, .mode = .full },
        // DU is a little slower than A2 but leaves no ghost of where things were
        .quick => .{ .waveform = .du, .mode = .partial },
        // A2, about half again DU's updates a second, for a slider: clean only between
        // black and white, which its strip is made first, A2 leaving any gray it meets
        .slide => .{ .waveform = .a2, .mode = .partial },
        .clock => .{ .waveform = .gl16, .mode = .partial },
    };
    // Only a flash is asked to flash: every other refresh must not
    assert((how.mode == .full) == (r == .flash));
    // Following a finger needs the fastest waveform that leaves no ghost; a slider, the
    // fastest there is
    if (r == .quick) assert(how.waveform == .du);
    if (r == .slide) assert(how.waveform == .a2);
    return how;
}

const Rect = extern struct { top: u32, left: u32, width: u32, height: u32 };

const AltBuffer = extern struct {
    phys_addr: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    region: Rect = .{ .top = 0, .left = 0, .width = 0, .height = 0 },
};

const UpdateData = extern struct {
    region: Rect,
    waveform: u32,
    update_mode: u32,
    marker: u32,
    temp: i32 = temp_use_ambient,
    flags: u32 = 0,
    dither_mode: i32 = 0,
    quant_bit: i32 = 0,
    alt: AltBuffer = .{},
    swipe_direction: u32 = 0,
    swipe_steps: u32 = 0,
    hist_bw_waveform: u32 = 0,
    hist_gray_waveform: u32 = 0,
    ts_pxp: u32 = 0,
    ts_epdc: u32 = 0,
};

const MarkerData = extern struct { marker: u32, collision_test: u32 = 0 };

const temp_use_ambient = 0x1000;
const send_update: u32 = 0x4060462E; // _IOW('F', 0x2E, 96 bytes)
const ioctl_wait_complete: u32 = 0xC008462F; // _IOWR('F', 0x2F, 8 bytes)
/// MXCFB_WAIT_FOR_ANY_UPDATE_COMPLETE: hands back the markers of updates done, from the
/// driver's queue of them. Its size says one marker, but the driver writes up to
/// `done_kept_max`. Given FLAG_CHECK (all ones) in the first marker instead, it only
/// says which REAGL features the driver has, the same answer every time: nothing of
/// whether any are queued, so it can't tell a collect whether it would wait.
const ioctl_collect_done: u32 = 0xC0044637; // _IOWR('F', 0x37, 4 bytes)
/// MXCFB_GET_UPDATE_FLAGS: the driver's fast-mode flags, set by the device's own
/// software, which reads them back.
const ioctl_update_flags: u32 = 0xC004463C; // _IOWR('F', 0x3C, 4 bytes)
/// In those flags: fast mode, in which the driver keeps no markers of updates done.
const update_flags_fast: u32 = 1;
/// The framebuffer's grayscale mode in the device's night mode, inverted: the driver
/// keeps no markers of updates done in it either.
const grayscale_inverted: u32 = 2;

/// The most markers a collect takes at once: the driver's MAX_NUM_PENDING_UPDATES.
/// Collecting once this many have finished keeps its queue (512, which it warns about
/// past half) far from full.
pub const done_kept_max: u32 = 64;

/// The first marker sent: any number the driver isn't using itself.
pub const marker_first: u32 = 0x7000;

/// The start of the framebuffer driver's own name.
const driver_prefix = "hwtcon";

/// The size an ioctl request number carries, in bits 16 to 29.
fn ioctl_size(request: u32) u32 {
    return (request >> 16) & 0x3fff;
}

comptime {
    // The driver's structs, to the byte, as its ioctl numbers say
    assert(@sizeOf(Rect) == 16);
    assert(@sizeOf(UpdateData) == 96);
    assert(ioctl_size(send_update) == @sizeOf(UpdateData));
    assert(ioctl_size(ioctl_wait_complete) == @sizeOf(MarkerData));
    assert(ioctl_size(ioctl_collect_done) == @sizeOf(u32));
    assert(ioctl_size(ioctl_update_flags) == @sizeOf(u32));
}

/// Whether the framebuffer's driver, by the name it gives, is this one: only it
/// understands the updates `send` sends.
pub fn accepts(name: []const u8) bool {
    return std.mem.startsWith(u8, name, driver_prefix);
}

/// Sends refresh `r` of `area` to the driver on `fd`, as update `marker`.
pub fn send(fd: i32, area: Area, r: Refresh, marker: u32) bool {
    assert(fd >= 0);
    assert(marker >= marker_first);
    const how = on_this_panel(r);
    var data = UpdateData{
        .region = .{
            .top = area.top,
            .left = area.left,
            .width = area.width,
            .height = area.height,
        },
        .waveform = @backingInt(how.waveform),
        .update_mode = @backingInt(how.mode),
        .marker = marker,
    };
    return !failed(linux.ioctl(fd, send_update, @intFromPtr(&data)));
}

/// Waits for update `marker` on `fd` to finish. A signal cuts the wait short with the
/// refresh perhaps still running: said apart from a failure, for the wait to be made
/// again (epd/screen.zig `wait_driver`).
pub fn wait(fd: i32, marker: u32) epd.Waited {
    assert(fd >= 0);
    assert(marker >= marker_first);
    var data = MarkerData{ .marker = marker };
    const rc = linux.ioctl(fd, ioctl_wait_complete, @intFromPtr(&data));
    if (!failed(rc)) return .done;
    return if (os.interrupted(rc)) .interrupted else .failed;
}

/// The driver's queue of markers of updates done: its KFIFO's size.
const done_queue_max: u32 = 512;

/// The most collects that empty a full queue, `done_kept_max` at a time.
const collects_to_empty = done_queue_max / done_kept_max;

/// Waits, a bounded time, for the update the driver is refreshing now, whoever sent it.
/// The driver can't be asked whether it's busy, nor which update it runs, so its queue
/// of markers of updates done is emptied, and one more collect waits for the next to
/// finish: the update running, if any, else none for the driver's time (two seconds),
/// which bounds it. A driver keeping no markers (`keeps_done`) has nothing to wait on.
pub fn wait_idle(fd: i32) void {
    assert(fd >= 0);
    if (!keeps_done(fd)) return;
    var emptied = false;
    for (0..collects_to_empty) |_| {
        // None queued in the driver's time: nothing finished, so nothing was running
        const count = collect_waited(fd) orelse return;
        if (count == 0) return;
        if (count < done_kept_max) {
            emptied = true;
            break;
        }
    }
    // The update finishing next is queued alone now: the one running, if any. Ignored
    // when none finished in the driver's time: nothing was running
    if (emptied) _ = collect_waited(fd);
}

/// A collect, made again each time a signal cuts it short (`epd.interrupts_max`): how
/// many it took, or null when none was queued in the driver's time or it failed.
fn collect_waited(fd: i32) ?u32 {
    assert(fd >= 0);
    for (0..epd.interrupts_max) |_| {
        const count = collect(fd) catch |err| switch (err) {
            error.Interrupted => continue,
            error.CollectFailed => return null,
        };
        assert(count <= done_kept_max);
        return count;
    }
    return null;
}

/// Whether the driver keeps the markers of updates done now: not in its night mode
/// (the framebuffer's grayscale inverted) nor in its fast mode, the modes its own queue
/// skips (hwtcon_extra_feature.c `store_completed_markers`). Never waits. A mode that
/// can't be read is taken as keeping them, as the driver does by default.
pub fn keeps_done(fd: i32) bool {
    assert(fd >= 0);
    if (fb.grayscale(fd)) |mode| {
        if (mode == grayscale_inverted) return false;
    }
    var flags: u32 = 0;
    const rc = linux.ioctl(fd, ioctl_update_flags, @intFromPtr(&flags));
    if (failed(rc)) return true;
    return flags & update_flags_fast == 0;
}

/// A collect failed (none queued in the driver's time among them), or a signal cut it
/// short, to be made again.
pub const CollectError = error{ CollectFailed, Interrupted };

comptime {
    assert(done_queue_max % done_kept_max == 0); // Whole collects empty it
    assert(collects_to_empty > 0);
}

/// Collects the markers of updates done that the driver keeps (`keeps_done`), and
/// returns how many. It queues each update's as it finishes, before its waiters wake,
/// unless the update had nothing to change, for the stock window manager to read;
/// that's paused while noface runs (kindle/home.zig), and unread, the queue fills
/// (`done_queue_max`), the driver warning in the kernel's log at every update past
/// half. Waits until one is queued, two seconds at most. A failure is an error, never
/// taken for none queued, and a signal cutting it short one of its own.
pub fn collect(fd: i32) CollectError!u32 {
    assert(fd >= 0);
    var done: [done_kept_max]u32 = @splat(0);
    const rc = linux.ioctl(fd, ioctl_collect_done, @intFromPtr(&done));
    if (os.interrupted(rc)) return error.Interrupted;
    if (failed(rc)) return error.CollectFailed;
    const count: u32 = @intCast(rc / @sizeOf(u32)); // The bytes written
    assert(count <= done_kept_max);
    return count;
}

test "only MediaTek's display driver is taken" {
    try std.testing.expect(accepts("hwtcon_v2"));
    try std.testing.expect(!accepts("mxc_epdc_fb"));
    try std.testing.expect(!accepts(""));
}

test "only a flash flashes, and following a finger leaves no ghost" {
    for (std.enums.values(Refresh)) |r| _ = on_this_panel(r);
    try std.testing.expectEqual(UpdateMode.full, on_this_panel(.flash).mode);
}
