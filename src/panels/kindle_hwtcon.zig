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
const device = @import("../model/device.zig");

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

/// The framebuffer as noface draws it: a Kindle's is a byte a pixel and upright
/// already, so nothing is set.
pub fn prepare(fd: i32) bool {
    assert(fd >= 0);
    return true;
}

/// Sends refresh `r` of `area` to the driver on `fd`, as update `marker`.
pub fn send(fd: i32, area: Area, r: Refresh, marker: u32) bool {
    assert(fd >= 0);
    assert(marker >= marker_first);
    const how = on_this_panel(r);
    var data = UpdateData{
        .region = .{
            .top = area.y,
            .left = area.x,
            .width = area.w,
            .height = area.h,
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
pub fn wait_idle(fd: i32) void {
    assert(fd >= 0);
    var driver: Driver = .{ .fd = fd };
    wait_idle_on(Driver, &driver);
}

/// A collect that took this long waited for an update to finish: one that didn't is a
/// call into the driver, microseconds. Half the quickest refresh the panel does, so
/// one that caught most of a refresh counts; one that caught only its very end is
/// taken for not having waited, and the collect after it waits out the driver's time:
/// time lost, never an update sent over one running.
const collect_waited_us_min: u64 = refreshes.quickest_ms * std.time.us_per_ms / 2;

/// A driver keeping no markers is waited for this long instead: its longest full
/// refresh, so whatever it was refreshing has finished.
const refresh_us_max: u64 = refreshes.full_ms_max * std.time.us_per_ms;

const refreshes = device.refreshes(device.target);

comptime {
    assert(collect_waited_us_min > 0);
    assert(collect_waited_us_min < refresh_us_max);
}

/// Waits for driver `driver` to finish what it's refreshing, its type `D` telling it
/// whether it keeps markers (`keeps_markers`), collecting them (`collect_markers`) and
/// reading and passing its time (`now_us`, `sleep_us`). The driver can't be asked
/// whether it's busy, nor which update it runs, so its queue of markers of updates done
/// is emptied, each collect timed: one that waited (`collect_waited_us_min`) waited for
/// the update running to finish, which ends it. A collect that came back at once with
/// fewer than it takes emptied the queue without waiting: whatever is refreshing now,
/// if anything, is given the longest full refresh (`refresh_us_max`), never another
/// collect, which with nothing running (stock's refresh long finished) would wait out
/// the driver's time, two seconds. A driver keeping none (`keeps_done`) is given its
/// longest full refresh too.
fn wait_idle_on(comptime D: type, driver: *D) void {
    if (!driver.keeps_markers()) {
        wait_refresh_longest(D, driver);
        return;
    }
    // Every full collect, then the one that empties the queue
    for (0..collects_to_empty + 1) |_| {
        const started_us = driver.now_us();
        // None queued in the driver's time: nothing finished, so nothing was running
        const count = driver.collect_markers() orelse return;
        const took_us = driver.now_us() - started_us;
        assert(count <= done_kept_max);
        if (count == 0) return;
        // An update finished as it waited: the one running, done now
        if (took_us >= collect_waited_us_min) return;
        if (count < done_kept_max) {
            // Emptied without waiting: an update may still be running, which takes no
            // longer than the longest full refresh
            wait_refresh_longest(D, driver);
            return;
        }
    }
    // The queue still full after every collect it takes to empty it: given up on, as
    // the driver queues no more than that many
}

/// Waits the longest a full refresh takes, `driver`'s time cut short by a signal
/// slept again.
fn wait_refresh_longest(comptime D: type, driver: *D) void {
    const until_us = driver.now_us() + refresh_us_max;
    for (0..epd.interrupts_max) |_| {
        const now_us = driver.now_us();
        if (now_us >= until_us) return;
        assert(until_us - now_us <= refresh_us_max); // The monotonic clock never goes back
        driver.sleep_us(until_us - now_us);
    }
    // Woken early by a signal every time: what was slept is all the wait there is
}

/// The driver on `fd`, as `wait_idle_on` asks it.
const Driver = struct {
    fd: i32,

    fn keeps_markers(d: *const Driver) bool {
        return keeps_done(d.fd);
    }

    fn collect_markers(d: *const Driver) ?u32 {
        return collect_waited(d.fd);
    }

    fn now_us(_: *const Driver) u64 {
        return os.now_us();
    }

    fn sleep_us(_: *const Driver, duration_us: u64) void {
        assert(duration_us > 0);
        // Rounded up: a sleep a little long, never one that ends before the wait does
        const duration_ms = @divFloor(duration_us + std.time.us_per_ms - 1, std.time.us_per_ms);
        assert(duration_ms * std.time.us_per_ms >= duration_us);
        os.sleep_ms(duration_ms);
    }
};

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
    if (fb.read_info(fd)) |info| {
        if (info.grayscale == grayscale_inverted) return false;
    } else |_| {} // Ignored: a mode that can't be read is the driver's default, above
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

/// A driver for the tests below, on a clock of its own: its queue of markers of updates
/// done, an update running for a while, and a collect that waits as the driver's does,
/// with none queued, until the update running finishes, else for the driver's time.
const TestDriver = struct {
    keeps: bool = true,
    queued: u32 = 0,
    running_us: ?u64 = null, // What's left of the update running, if one is
    clock_us: u64 = 0,
    collects: u32 = 0,
    timeouts: u32 = 0, // Collects that waited out the driver's time

    /// How long the driver's collect waits for an update to finish, at most.
    const driver_time_us = 2 * std.time.us_per_s;

    fn keeps_markers(d: *const TestDriver) bool {
        return d.keeps;
    }

    fn collect_markers(d: *TestDriver) ?u32 {
        d.collects += 1;
        if (d.queued > 0) {
            const taken = @min(d.queued, done_kept_max);
            d.queued -= taken;
            return taken;
        }
        if (d.running_us) |left| {
            d.clock_us += left;
            d.running_us = null;
            return 1;
        }
        d.clock_us += driver_time_us;
        d.timeouts += 1;
        return null;
    }

    fn now_us(d: *const TestDriver) u64 {
        return d.clock_us;
    }

    fn sleep_us(d: *TestDriver, duration_us: u64) void {
        d.clock_us += duration_us;
    }
};

test "the wait for the driver ends as the update running finishes, without its time after" {
    const refresh_us = 300 * std.time.us_per_ms;
    // Nothing queued: the first collect waits for the update running, and that's all
    var running: TestDriver = .{ .running_us = refresh_us };
    wait_idle_on(TestDriver, &running);
    try std.testing.expectEqual(@as(u32, 1), running.collects);
    try std.testing.expectEqual(@as(u64, refresh_us), running.clock_us);
    try std.testing.expectEqual(@as(u32, 0), running.timeouts);
    // Markers queued, more than a collect takes: taken at once, then the longest refresh
    // for the one running, never the driver's time
    var queued: TestDriver = .{ .queued = 2 * done_kept_max + 2, .running_us = refresh_us };
    wait_idle_on(TestDriver, &queued);
    try std.testing.expectEqual(@as(u32, 3), queued.collects);
    try std.testing.expectEqual(refresh_us_max, queued.clock_us);
    try std.testing.expectEqual(@as(u32, 0), queued.timeouts);
    // Nothing running nor queued: the driver's time, once, bounds it
    var empty: TestDriver = .{};
    wait_idle_on(TestDriver, &empty);
    try std.testing.expectEqual(@as(u32, 1), empty.collects);
    try std.testing.expectEqual(@as(u32, 1), empty.timeouts);
    // An update caught at its very end: taken for none waited for, so the longest
    // refresh is waited after it, time lost, never an update sent over one running
    var ending: TestDriver = .{ .running_us = 1 };
    wait_idle_on(TestDriver, &ending);
    try std.testing.expectEqual(@as(u32, 1), ending.collects);
    try std.testing.expectEqual(@as(u32, 0), ending.timeouts);
    try std.testing.expectEqual(1 + refresh_us_max, ending.clock_us);
}

test "stock's refresh already finished adds no driver's time to the wait" {
    // Stock's last update finished long ago, its marker queued: the collect takes it at
    // once, and the wait after it is the longest refresh, never the driver's two seconds
    var finished: TestDriver = .{ .queued = 1 };
    wait_idle_on(TestDriver, &finished);
    try std.testing.expectEqual(@as(u32, 1), finished.collects);
    try std.testing.expectEqual(@as(u32, 0), finished.timeouts);
    try std.testing.expectEqual(refresh_us_max, finished.clock_us);
    try std.testing.expect(finished.clock_us < TestDriver.driver_time_us);
    // A queue nearly full of them, every collect at once: the same
    var many: TestDriver = .{ .queued = done_queue_max - 1 };
    wait_idle_on(TestDriver, &many);
    try std.testing.expectEqual(collects_to_empty, many.collects);
    try std.testing.expectEqual(@as(u32, 0), many.timeouts);
    try std.testing.expectEqual(refresh_us_max, many.clock_us);
}

test "a driver keeping no markers is given its longest full refresh, never collected from" {
    var dark: TestDriver = .{ .keeps = false, .queued = 3, .running_us = 1 };
    wait_idle_on(TestDriver, &dark);
    try std.testing.expectEqual(@as(u32, 0), dark.collects);
    try std.testing.expectEqual(refresh_us_max, dark.clock_us);
    // As long as the longest full refresh the device's profile says
    const longest_us = @as(u64, device.refreshes(device.target).full_ms_max) * std.time.us_per_ms;
    try std.testing.expectEqual(longest_us, dark.clock_us);
}
