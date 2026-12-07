//! Small files the kernel writes about devices (sysfs), read whole and trimmed, and the
//! folders they're listed in. Under the scenario tests' fake (process.zig `Fake`) the
//! pretend device answers instead, as it does every command: nothing of the computer's
//! own devices is read.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("file.zig");
const calls = @import("calls.zig");
const process = @import("process.zig");

/// Calls `each` with every name in folder `dir`, as calls.zig `each_entry` does; how
/// much of it was listed.
pub fn each_entry(
    dir: [*:0]const u8,
    context: anytype,
    comptime each: fn (@TypeOf(context), []const u8, bool) void,
) calls.Listing {
    assert(dir[0] == '/');
    const f = process.fake orelse return calls.each_entry(dir, context, each);
    const names = f.list(f.ctx, std.mem.span(dir));
    for (names) |name| each(context, name, false);
    return .whole;
}

/// A small sysfs file's contents, trimmed, at the path `format` makes of `arguments`.
pub fn read(comptime format: []const u8, arguments: anytype, buffer: []u8) []const u8 {
    comptime assert(format[0] == '/');
    assert(buffer.len > 0);
    var path_buffer: [96]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, format, arguments, 0) catch return "";
    const read_now = if (process.fake) |f|
        buffer[0..(f.read(f.ctx, path, buffer) orelse 0)]
    else
        file.read_system(path, buffer);
    const text = std.mem.trim(u8, read_now, " \n");
    assert(text.len <= buffer.len);
    return text;
}
