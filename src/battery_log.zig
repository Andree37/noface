//! Notes the battery level whenever it changes, for how long it will last. Read from
//! sysfs, so it costs a file read, not a program. The log keeps its newest part only.
const std = @import("std");
const assert = std.debug.assert;
const battery = @import("model/battery.zig");
const file = @import("sys/file.zig");
const os = @import("sys/os.zig");
const power_supply = @import("sys/power_supply.zig");
const test_paths = @import("sys/test_paths.zig");

/// Past this the log is cut to its newest half: weeks of changes either way.
const log_bytes_max = 48 * 1024;
/// What's read back of the log: all of it, or its newest part where trims that failed let
/// it grow past this.
const read_bytes_max = log_bytes_max + 4096;

comptime {
    const kept_half = log_bytes_max / 2;
    assert(kept_half + @sizeOf(battery.Line) < log_bytes_max);
    assert(log_bytes_max + @sizeOf(battery.Line) <= read_bytes_max);
}

/// The battery now, or null off a device.
pub fn now() ?battery.Sample {
    const power = power_supply.power() orelse return null;
    const sample: battery.Sample = .{
        .time = os.unix_time(),
        .level = power.level,
        .plugged = power.plugged,
    };
    assert(sample.level == power.level);
    assert(sample.plugged == power.plugged);
    return sample;
}

/// Adds the battery to the log at `path` if it changed since `last`, which it updates: a
/// line that can't be written is one sample fewer.
pub fn note(path: [*:0]const u8, last: *?battery.Sample) void {
    const sample = now() orelse return;
    if (last.*) |previous| {
        if (previous.level == sample.level and previous.plugged == sample.plugged) return;
    }
    last.* = sample;
    assert(last.* != null);
    var line_buffer: battery.Line = undefined;
    const line = battery.format_line(&line_buffer, sample);
    assert(line.len > 0);
    assert(line[line.len - 1] == '\n');
    file.append_file(path, line);
    if (file.size_of(path) > log_bytes_max) note_trim(path);
}

/// Keeps the newest half of the log, from a line start. One that can't be written stays
/// long, and is trimmed at the next sample.
fn note_trim(path: [*:0]const u8) void {
    var buffer: [read_bytes_max]u8 = undefined;
    const all = file.read_end(path, &buffer);
    assert(all.len <= buffer.len);
    const cut = all.len / 2;
    const start = (std.mem.indexOfScalarPos(u8, all, cut, '\n') orelse return) + 1;
    assert(start > cut);
    assert(start <= all.len);
    _ = file.write_small(path, all[start..]);
}

/// The samples in the log, oldest first: the newest of them, as many as `out` holds. Read
/// in one pass, `out` a ring, then turned so its oldest comes first.
pub fn load(path: [*:0]const u8, out: []battery.Sample) []battery.Sample {
    assert(out.len > 0);
    assert(out.len <= std.math.maxInt(u32));
    var buffer: [read_bytes_max]u8 = undefined;
    const all = file.read_end(path, &buffer);
    assert(all.len <= buffer.len);
    const out_count: u32 = @intCast(out.len);
    var count: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, all, '\n');
    while (lines.next()) |line| {
        const sample = battery.parse_line(line) orelse continue;
        out[count % out_count] = sample;
        count += 1;
    }
    assert(count <= all.len);
    if (count <= out_count) return out[0..count];
    const oldest_at = count % out_count;
    std.mem.rotate(battery.Sample, out, oldest_at);
    return out;
}

test "a log grown past all that's read of it gives its newest samples, and is cut to them" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "battery-log");
    defer os.remove(path);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    var written: u32 = 0;
    while (text.items.len <= read_bytes_max) : (written += 1) {
        var line_buffer: battery.Line = undefined;
        const sample: battery.Sample = .{ .time = written, .level = 50, .plugged = false };
        try text.appendSlice(std.testing.allocator, battery.format_line(&line_buffer, sample));
    }
    try std.testing.expect(file.write_small(path, text.items));
    var newest: [3]battery.Sample = undefined;
    for (0..2) |_| {
        const read = load(path, &newest);
        try std.testing.expectEqual(newest.len, read.len);
        for (read, written - newest.len..) |sample, at| {
            try std.testing.expectEqual(at, sample.time);
        }
        note_trim(path);
        try std.testing.expect(file.size_of(path) <= log_bytes_max);
    }
}
