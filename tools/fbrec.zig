//! Records the framebuffer as a run of small frames, for demo videos and for timing how soon
//! a screen is drawn after a touch, and the touches made meanwhile beside it, without taking
//! them from the app on screen (docs/DEVELOPING.md, "What fbrec and e2e write").
//! Usage: fbrec <seconds> <frames-per-second> <scale> <out-file>
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const e2e = @import("e2e.zig");
const linux = std.os.linux;
const now_us = core.os.now_us;
const Screen = e2e.Screen;
const row_size_max = e2e.row_size_max;

/// Each frame starts with the time it was taken: a little-endian u64.
const frame_header_size = @sizeOf(u64);
const ev_abs = core.evdev.ev_abs;
const abs_mt_tracking_id = core.evdev.abs_mt_tracking;
/// Reads of the touch panel per frame, each of up to `events_per_read` events: far more
/// than fingers can make in a frame, and what's left is read on the next one.
const touch_reads_max = 64;
const events_per_read = 64;

const InputEvent = core.evdev.InputEvent;

comptime {
    assert(@sizeOf(InputEvent) == 16);
}

/// Where frames are read from and written to, and how they're scaled down.
const Recording = struct {
    screen: Screen,
    out: i32,
    /// The touch panel and the log of its touches, or -1 for either that didn't open.
    touch: i32,
    touches_out: i32,
    scale: u32,
    width_out: u32,
    height_out: u32,
    /// What puts a touch's time, the panel's wall clock, on the frames' monotonic one.
    wall_to_monotonic_us: i64,
};

pub fn main(init: std.process.Init.Minimal) !void {
    const argv = init.args.vector;
    if (argv.len != 5) return error.Usage;
    const seconds = try std.fmt.parseInt(u32, std.mem.sliceTo(argv[1], 0), 10);
    const frames_per_second = try std.fmt.parseInt(u32, std.mem.sliceTo(argv[2], 0), 10);
    const scale = try std.fmt.parseInt(u32, std.mem.sliceTo(argv[3], 0), 10);
    const step_us = try frame_step_us(frames_per_second);

    const screen = try Screen.open();
    const width_out = try scaled_down(screen.width, scale);
    const height_out = try scaled_down(screen.height, scale);

    const rc = linux.open(argv[4], .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (core.os.failed(rc)) return error.CantWrite;
    const out: i32 = @intCast(rc);
    defer core.os.close(out);
    var head: [64]u8 = undefined;
    const header = core.line.of(&head, "FBREC {d} {d}\n", .{ width_out, height_out });
    if (!core.file.write_all(out, header)) return error.CantWrite;

    const touch_flags: linux.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true };
    const found = core.events.find_inputs();
    const touch_rc = linux.open(core.events.touch_path(found), touch_flags, 0);
    const touch: i32 = if (core.os.failed(touch_rc)) -1 else @intCast(touch_rc);
    var touches_path: [std.fs.max_path_bytes]u8 = undefined;
    const out_path = std.mem.sliceTo(argv[4], 0);
    const touches_path_z =
        try std.fmt.bufPrintSentinel(&touches_path, "{s}.touches", .{out_path}, 0);
    const touches_flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
    const touches_rc = linux.open(touches_path_z, touches_flags, 0o644);
    const touches_out: i32 = if (core.os.failed(touches_rc)) -1 else @intCast(touches_rc);
    defer if (touches_out >= 0) core.os.close(touches_out);
    var wall: linux.timespec = undefined;
    const answered = linux.clock_gettime(.REALTIME, &wall);
    assert(!core.os.failed(answered));
    const wall_us: i64 = @as(i64, wall.sec) * 1_000_000 + @divTrunc(@as(i64, wall.nsec), 1000);
    const recording = Recording{
        .screen = screen,
        .out = out,
        .touch = touch,
        .touches_out = touches_out,
        .scale = scale,
        .width_out = width_out,
        .height_out = height_out,
        .wall_to_monotonic_us = @as(i64, @intCast(now_us())) - wall_us,
    };

    const pixels = width_out * height_out;
    const frame = try std.heap.page_allocator.alloc(u8, frame_header_size + pixels);
    const written = try std.heap.page_allocator.alloc(u8, pixels);
    const frames = record(&recording, frame, written, seconds, step_us);
    const said = .{ frames.taken, frames.written, width_out, height_out };
    std.debug.print("fbrec: {d} frames taken, {d} written, of {d}x{d}\n", said);
}

/// How long after a frame the next is taken, for `frames_per_second`: more than one a
/// microsecond is refused.
fn frame_step_us(frames_per_second: u32) error{Usage}!u64 {
    if (frames_per_second == 0) return error.Usage;
    if (frames_per_second > std.time.us_per_s) return error.Usage;
    return std.time.us_per_s / frames_per_second;
}

/// How many of a side's `pixels` are kept, one of every `scale`: a scale that keeps none is
/// refused.
fn scaled_down(pixels: u32, scale: u32) error{Usage}!u32 {
    if (scale == 0) return error.Usage;
    if (scale > pixels) return error.Usage;
    return pixels / scale;
}

test "a scale past the screen's side, or frames faster than the clock, are refused" {
    const side = core.style.screen.width_px;
    try std.testing.expectEqual(1, try scaled_down(side, side));
    try std.testing.expectError(error.Usage, scaled_down(side, side + 1));
    try std.testing.expectError(error.Usage, scaled_down(side, 0));
    try std.testing.expectEqual(1, try frame_step_us(std.time.us_per_s));
    try std.testing.expectError(error.Usage, frame_step_us(std.time.us_per_s + 1));
    try std.testing.expectError(error.Usage, frame_step_us(0));
}

/// How many frames a recording took, and how many of them it wrote: the others were the
/// same as the one written before them.
const Frames = struct { taken: u32 = 0, written: u32 = 0 };

/// Takes frames for `seconds`, one every `step_us`, and writes each that differs from the one
/// written before it, kept in `written`, and the last.
fn record(
    recording: *const Recording,
    frame: []u8,
    written: []u8,
    seconds: u32,
    step_us: u64,
) Frames {
    assert(step_us > 0);
    assert(frame.len == frame_header_size + written.len);
    var row: [row_size_max]u8 = undefined;
    const end_us = now_us() + @as(u64, seconds) * 1_000_000;
    var next_us = now_us();
    var frames: Frames = .{};
    var last_taken_is_unwritten = false;
    var last_taken_us: u64 = 0;
    var touches_logged = true;
    while (now_us() < end_us) {
        const taking_us = now_us();
        if (!record_frame(recording, frame, &row, taking_us)) {
            std.debug.print("fbrec: stopped, the screen couldn't be read\n", .{});
            break;
        }
        last_taken_us = taking_us;
        frames.taken += 1;
        const shown_already = frames.written > 0 and
            std.mem.eql(u8, frame[frame_header_size..], written);
        last_taken_is_unwritten = shown_already;
        if (!shown_already) {
            if (!core.file.write_all(recording.out, frame)) {
                std.debug.print("fbrec: stopped, the frame wasn't written\n", .{});
                break;
            }
            @memcpy(written, frame[frame_header_size..]);
            frames.written += 1;
        }
        if (touches_logged and recording.touch >= 0 and recording.touches_out >= 0) {
            const wall = recording.wall_to_monotonic_us;
            touches_logged = log_touches(recording.touch, recording.touches_out, wall);
            if (!touches_logged) std.debug.print("fbrec: touches no longer logged\n", .{});
        }
        next_us += step_us;
        const now = now_us();
        if (next_us > now) core.os.sleep_ms((next_us - now) / 1000);
    }
    if (last_taken_is_unwritten and write_again(recording.out, last_taken_us, written)) {
        frames.written += 1;
    }
    assert(frames.written <= frames.taken);
    return frames;
}

/// Writes the frame of `pixels`, the last written, again at `time_us`, the recording's end:
/// whether it was written whole.
fn write_again(out: i32, time_us: u64, pixels: []const u8) bool {
    assert(time_us > 0);
    assert(pixels.len > 0);
    var header: [frame_header_size]u8 = undefined;
    std.mem.writeInt(u64, &header, time_us, .little);
    return core.file.write_all(out, &header) and core.file.write_all(out, pixels);
}

/// Fills `frame` with the time and every `scale`-th pixel of every `scale`-th row, of the
/// screen shown as it starts. One that fails leaves `frame` holding part of a screen.
fn record_frame(
    recording: *const Recording,
    frame: []u8,
    row: *[row_size_max]u8,
    time_us: u64,
) bool {
    const screen = &recording.screen;
    assert(recording.scale > 0);
    assert(recording.width_out * recording.scale <= screen.width);
    assert(recording.height_out * recording.scale <= screen.height);
    const width_out = recording.width_out;
    std.mem.writeInt(u64, frame[0..frame_header_size], time_us, .little);
    const first = screen.top();
    for (0..recording.height_out) |y| {
        if (!screen.read_row(row, first, @as(u32, @intCast(y)) * recording.scale)) return false;
        const target = frame[frame_header_size + y * width_out ..][0..width_out];
        for (target, 0..) |*pixel, x| pixel.* = row[x * recording.scale];
    }
    return true;
}

/// Writes a line for each finger landing or lifting since last time: false when one
/// couldn't be written.
fn log_touches(touch: i32, out: i32, wall_to_monotonic_us: i64) bool {
    assert(touch >= 0);
    assert(out >= 0);
    var events: [events_per_read]InputEvent = undefined;
    for (0..touch_reads_max) |_| {
        const n = linux.read(touch, @ptrCast(&events), @sizeOf(@TypeOf(events)));
        const none_yet = core.os.failed(n) or n < @sizeOf(InputEvent);
        if (none_yet) return true;
        for (events[0 .. n / @sizeOf(InputEvent)]) |event| {
            if (event.kind != ev_abs or event.code != abs_mt_tracking_id) continue;
            const time_us = @as(i64, event.sec) * 1_000_000 + event.usec + wall_to_monotonic_us;
            const finger = if (event.value >= 0) "down" else "up";
            var line: [48]u8 = undefined;
            const text = std.fmt.bufPrint(&line, "{s} {d}\n", .{ finger, time_us }) catch continue;
            if (!core.file.write_all(out, text)) return false;
        }
    }
    return true;
}
