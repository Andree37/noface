//! Small files the kernel writes about devices (sysfs), read whole and trimmed.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("file.zig");

/// A small sysfs file's contents, trimmed, at the path `format` makes of `arguments`.
pub fn read(comptime format: []const u8, arguments: anytype, buffer: []u8) []const u8 {
    comptime assert(format[0] == '/');
    assert(buffer.len > 0);
    var path_buffer: [96]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, format, arguments, 0) catch return "";
    const text = std.mem.trim(u8, file.read_system(path, buffer), " \n");
    assert(text.len <= buffer.len);
    return text;
}
