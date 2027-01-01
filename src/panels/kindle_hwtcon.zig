//! The e-ink driver of every Kindle since 2021 (MediaTek hwtcon_v2): which waveform does
//! each refresh, and the update and wait the driver takes. Its structs and requests are its
//! userspace interface, from the hwtcon_v2 headers in the Linux kernel source Amazon
//! publishes. Conforms to platform/contracts.zig `Panel`.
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

/// The driver's waveforms, by its own numbers. What each does is measured on a device: any
/// of them blinks a gray that comes or goes black first.
const Waveform = enum(u32) {
    /// Black and white, a little slower than A2, with no ghost of where things were.
    du = 1,
    /// Every gray, settled.
    gc16 = 2,
    gl16 = 3,
    reagl = 4,
    /// Black and white alone, about half again DU's updates a second: a gray it meets is
    /// left on the panel.
    a2 = 6,
    du4 = 7,
};

const UpdateMode = enum(u32) { partial = 0, full = 1 };

/// How this panel does a refresh.
const How = struct { waveform: Waveform, mode: UpdateMode };

/// The waveform and mode for refresh `r`.
fn on_this_panel(r: Refresh) How {
    const how: How = switch (r) {
        .page => .{ .waveform = .reagl, .mode = .partial },
        .clean => .{ .waveform = .gc16, .mode = .partial },
        .screen => .{ .waveform = .gc16, .mode = .partial },
        .flash => .{ .waveform = .gc16, .mode = .full },
        .quick => .{ .waveform = .du, .mode = .partial },
        .slide => .{ .waveform = .a2, .mode = .partial },
        .clock => .{ .waveform = .gl16, .mode = .partial },
    };
    assert((how.mode == .full) == (r == .flash));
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
/// Which way an ioctl's argument goes, as the kernel's `_IOW` and `_IOWR` say it.
const Direction = enum(u32) { write = 1, write_and_read = 3 };

/// The kernel's number for request `number` of a framebuffer's, given a `T`.
fn request_of(comptime direction: Direction, comptime number: u8, comptime T: type) u32 {
    comptime assert(@sizeOf(T) < 1 << 14);
    return @backingInt(direction) << 30 | @sizeOf(T) << 16 | @as(u32, 'F') << 8 | number;
}

const send_update = request_of(.write, 0x2E, UpdateData);
const ioctl_wait_complete = request_of(.write_and_read, 0x2F, MarkerData);
/// MXCFB_WAIT_FOR_ANY_UPDATE_COMPLETE: hands back markers of updates done. Its number says
/// one, and the driver writes up to `done_kept_max`.
const ioctl_collect_done = request_of(.write_and_read, 0x37, u32);
/// MXCFB_GET_UPDATE_FLAGS: the driver's fast-mode flags, set by the device's own software.
const ioctl_update_flags = request_of(.write_and_read, 0x3C, u32);
/// In those flags: fast mode, in which the driver keeps no markers of updates done.
const update_flags_fast: u32 = 1;
/// The framebuffer's grayscale mode in the device's night mode, inverted, in which the
/// driver keeps no markers of updates done.
const grayscale_inverted: u32 = 2;

/// The most markers a collect takes at once: the driver's MAX_NUM_PENDING_UPDATES.
pub const done_kept_max: u32 = 64;

/// The first marker sent: any number the driver isn't using itself.
pub const marker_first: u32 = 0x7000;

/// The start of the framebuffer driver's own name.
const driver_prefix = "hwtcon";

/// Whether the framebuffer's driver, by the name it gives, is this one.
pub fn accepts(name: []const u8) bool {
    return std.mem.startsWith(u8, name, driver_prefix);
}

/// Nothing to set: a Kindle's framebuffer is a byte a pixel and upright, as noface draws.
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

/// Waits for update `marker` on `fd` to finish, or for a signal to cut the wait short, with
/// the refresh perhaps still running.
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

/// The collects that empty a full queue.
const collects_to_empty = done_queue_max / done_kept_max;

comptime {
    assert(done_queue_max % done_kept_max == 0);
    assert(collects_to_empty > 0);
    const driver_warns_past = done_queue_max / 2;
    assert(done_kept_max < driver_warns_past);
}

/// Waits, a bounded time, for the update the driver is refreshing now, whoever sent it.
pub fn wait_idle(fd: i32) epd.Collected {
    assert(fd >= 0);
    var driver: Driver = .{ .fd = fd };
    return wait_idle_on(Driver, &driver);
}

/// A collect that took this long waited for an update to finish, where any other is a call
/// into the driver, microseconds: half the quickest refresh the panel does.
const collect_waited_us_min: u64 = refreshes.quickest_ms * std.time.us_per_ms / 2;

/// The longest full refresh: whatever the driver was refreshing has finished by then.
const refresh_us_max: u64 = refreshes.full_ms_max * std.time.us_per_ms;

const refreshes = device.refreshes(device.target);

comptime {
    assert(collect_waited_us_min > 0);
    assert(collect_waited_us_min < refresh_us_max);
}

/// Waits for driver `driver`, of type `D`, to finish what it's refreshing, by emptying its
/// queue of updates done, each collect timed (docs/ARCHITECTURE.md): what those took.
fn wait_idle_on(comptime D: type, driver: *D) epd.Collected {
    var collected: epd.Collected = .{};
    if (!driver.keeps_markers()) {
        wait_refresh_longest(D, driver);
        return collected;
    }
    const collects_to_find_empty = collects_to_empty + 1;
    for (0..collects_to_find_empty) |_| {
        const started_us = driver.now_us();
        const taken = driver.collect_markers();
        const found_empty = driver.now_us() - started_us >= collect_waited_us_min;
        const count = taken orelse {
            collected.emptied = found_empty;
            return collected;
        };
        assert(count <= done_kept_max);
        collected.count += count;
        collected.emptied = found_empty or count < done_kept_max;
        if (found_empty or count == 0) return collected;
        if (collected.emptied) {
            wait_refresh_longest(D, driver);
            return collected;
        }
    }
    return collected;
}

/// Waits the longest a full refresh takes, a sleep a signal cut short made again.
fn wait_refresh_longest(comptime D: type, driver: *D) void {
    const until_us = driver.now_us() + refresh_us_max;
    for (0..epd.interrupts_max) |_| {
        const now_us = driver.now_us();
        if (now_us >= until_us) return;
        assert(until_us - now_us <= refresh_us_max);
        driver.sleep_us(until_us - now_us);
    }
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
        os.sleep_ms(epd.whole_ms(duration_us));
    }
};

/// A collect, made again each time a signal cuts it short: how many it took, or null when
/// it failed, none queued in the driver's time among that.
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

/// Whether the driver keeps the markers of updates done now, as it does in neither its night
/// mode nor its fast mode (hwtcon_extra_feature.c `store_completed_markers`). Never waits.
pub fn keeps_done(fd: i32) bool {
    assert(fd >= 0);
    return !is_inverted(fd) and !is_fast(fd);
}

/// Whether the driver is in its night mode: not, as by default, when it can't be read.
fn is_inverted(fd: i32) bool {
    const info = fb.read_info(fd) catch return false;
    return info.grayscale == grayscale_inverted;
}

/// Whether the driver is in its fast mode: not, as by default, when it can't be read.
fn is_fast(fd: i32) bool {
    var flags: u32 = 0;
    const rc = linux.ioctl(fd, ioctl_update_flags, @intFromPtr(&flags));
    if (failed(rc)) return false;
    return flags & update_flags_fast != 0;
}

/// A collect failed, none queued in the driver's time among that, or a signal cut it short.
pub const CollectError = error{ CollectFailed, Interrupted };

/// Collects markers of updates done, and returns how many: up to `done_kept_max`, waiting
/// until one is queued, two seconds at most.
pub fn collect(fd: i32) CollectError!u32 {
    assert(fd >= 0);
    var done: [done_kept_max]u32 = @splat(0);
    const rc = linux.ioctl(fd, ioctl_collect_done, @intFromPtr(&done));
    if (os.interrupted(rc)) return error.Interrupted;
    if (failed(rc)) return error.CollectFailed;
    const bytes_written = rc;
    const count: u32 = @intCast(bytes_written / @sizeOf(u32));
    return count;
}

test "only MediaTek's display driver is taken" {
    try std.testing.expect(accepts("hwtcon_v2"));
    try std.testing.expect(!accepts("mxc_epdc_fb"));
    try std.testing.expect(!accepts(""));
}

test "the requests are the numbers the driver's headers give" {
    try std.testing.expectEqual(@as(u32, 0x4060462E), send_update);
    try std.testing.expectEqual(@as(u32, 0xC008462F), ioctl_wait_complete);
    try std.testing.expectEqual(@as(u32, 0xC0044637), ioctl_collect_done);
    try std.testing.expectEqual(@as(u32, 0xC004463C), ioctl_update_flags);
}

test "only a flash flashes, and following a finger leaves no ghost" {
    for (std.enums.values(Refresh)) |r| _ = on_this_panel(r);
    try std.testing.expectEqual(UpdateMode.full, on_this_panel(.flash).mode);
}

/// A driver for the tests below, on a clock of its own, whose collect waits as the panel's
/// does with none queued: until the update running finishes, or for the driver's time.
const TestDriver = struct {
    keeps: bool = true,
    queued: u32 = 0,
    /// What's left of the update running, if one is.
    running_us: ?u64 = null,
    clock_us: u64 = 0,
    collects: u32 = 0,
    /// Whether its collect fails at once, having taken none.
    fails: bool = false,
    /// The collects that waited out the driver's time.
    timeouts: u32 = 0,

    /// How long the driver's collect waits for an update to finish, at most.
    const driver_time_us = 2 * std.time.us_per_s;

    fn keeps_markers(d: *const TestDriver) bool {
        return d.keeps;
    }

    fn collect_markers(d: *TestDriver) ?u32 {
        d.collects += 1;
        if (d.fails) return null;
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

const test_refresh_us = 300 * std.time.us_per_ms;

test "a collect that waited for the update running ends the wait for the driver" {
    var running: TestDriver = .{ .running_us = test_refresh_us };
    const taken = wait_idle_on(TestDriver, &running);
    try std.testing.expectEqual(epd.Collected{ .count = 1, .emptied = true }, taken);
    try std.testing.expectEqual(@as(u32, 1), running.collects);
    try std.testing.expectEqual(@as(u64, test_refresh_us), running.clock_us);
    try std.testing.expectEqual(@as(u32, 0), running.timeouts);
}

test "a queue emptied without waiting is followed by the longest refresh, not a collect" {
    const queued_count = 2 * done_kept_max + 2;
    var queued: TestDriver = .{ .queued = queued_count, .running_us = test_refresh_us };
    const taken = wait_idle_on(TestDriver, &queued);
    try std.testing.expectEqual(epd.Collected{ .count = queued_count, .emptied = true }, taken);
    try std.testing.expectEqual(@as(u32, 3), queued.collects);
    try std.testing.expectEqual(refresh_us_max, queued.clock_us);
    try std.testing.expectEqual(@as(u32, 0), queued.timeouts);
}

test "with nothing queued nor running the wait is the driver's time, once" {
    var empty: TestDriver = .{};
    const taken = wait_idle_on(TestDriver, &empty);
    try std.testing.expectEqual(epd.Collected{ .emptied = true }, taken);
    try std.testing.expectEqual(@as(u32, 1), empty.collects);
    try std.testing.expectEqual(@as(u32, 1), empty.timeouts);
    try std.testing.expectEqual(@as(u64, TestDriver.driver_time_us), empty.clock_us);
}

test "an update caught at its very end is taken for none, and the longest refresh waited" {
    var ending: TestDriver = .{ .running_us = 1 };
    const taken = wait_idle_on(TestDriver, &ending);
    try std.testing.expectEqual(epd.Collected{ .count = 1, .emptied = true }, taken);
    try std.testing.expectEqual(@as(u32, 1), ending.collects);
    try std.testing.expectEqual(@as(u32, 0), ending.timeouts);
    try std.testing.expectEqual(1 + refresh_us_max, ending.clock_us);
}

test "a refresh already finished adds no driver's time to the wait" {
    comptime assert(refresh_us_max < TestDriver.driver_time_us);
    var finished: TestDriver = .{ .queued = 1 };
    const taken = wait_idle_on(TestDriver, &finished);
    try std.testing.expectEqual(epd.Collected{ .count = 1, .emptied = true }, taken);
    try std.testing.expectEqual(@as(u32, 1), finished.collects);
    try std.testing.expectEqual(@as(u32, 0), finished.timeouts);
    try std.testing.expectEqual(refresh_us_max, finished.clock_us);
}

test "a queue nearly full of updates done is emptied, never waiting out the driver's time" {
    var many: TestDriver = .{ .queued = done_queue_max - 1 };
    const taken = wait_idle_on(TestDriver, &many);
    const all: epd.Collected = .{ .count = done_queue_max - 1, .emptied = true };
    try std.testing.expectEqual(all, taken);
    try std.testing.expectEqual(collects_to_empty, many.collects);
    try std.testing.expectEqual(@as(u32, 0), many.timeouts);
    try std.testing.expectEqual(refresh_us_max, many.clock_us);
}

test "a collect that fails at once doesn't say the queue is empty" {
    var failing: TestDriver = .{ .queued = 1, .fails = true };
    const taken = wait_idle_on(TestDriver, &failing);
    try std.testing.expectEqual(epd.Collected{}, taken);
}

test "a driver keeping no markers is given its longest full refresh, never collected from" {
    var dark: TestDriver = .{ .keeps = false, .queued = 3, .running_us = 1 };
    const taken = wait_idle_on(TestDriver, &dark);
    try std.testing.expectEqual(epd.Collected{}, taken);
    try std.testing.expectEqual(@as(u32, 0), dark.collects);
    try std.testing.expectEqual(refresh_us_max, dark.clock_us);

    const longest_us = @as(u64, device.refreshes(device.target).full_ms_max) * std.time.us_per_ms;
    try std.testing.expectEqual(longest_us, dark.clock_us);
}
