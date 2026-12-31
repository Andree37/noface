//! A line of noface's own made from a format: a label, a count, a line of a file. Its
//! buffer is sized for the longest the format can make: checked by the build for numbers
//! alone, and as the line is made with text in it.
const std = @import("std");
const assert = std.debug.assert;
const check = @import("../base/check.zig");

/// `format` of `args`, in `buffer`, a fixed-size array of bytes.
pub fn of(buffer: anytype, comptime format: []const u8, args: anytype) []const u8 {
    const Pointer = @TypeOf(buffer);
    const Buffer = switch (@typeInfo(Pointer)) {
        .pointer => |p| p.child,
        else => @compileError("a line is made in a buffer, given " ++ @typeName(Pointer)),
    };
    if (@typeInfo(Buffer) != .array) {
        @compileError("a line's buffer has a size: " ++ @typeName(Pointer));
    }
    const room = @typeInfo(Buffer).array.len;
    if (comptime longest(format, @TypeOf(args))) |most| {
        comptime if (most > room) @compileError(std.fmt.comptimePrint(
            "a line of \"{s}\" can take {d} bytes, its buffer holds {d}",
            .{ format, most, room },
        ));
    }
    const made = std.fmt.bufPrint(buffer, format, args) catch null;
    check.that(made != null, "a line's buffer holds it");
    return made.?;
}

/// The longest `format` makes of the numbers and bools of `Args`: null with another type
/// among them, or a value fixed where it's written.
fn longest(comptime format: []const u8, comptime Args: type) ?u64 {
    const info = @typeInfo(Args).@"struct";
    for (info.field_attrs) |attrs| if (attrs.@"comptime") return null;
    var widest: Args = undefined;
    inline for (info.field_names, info.field_types) |name, T| {
        @field(widest, name) = switch (@typeInfo(T)) {
            .int => longest_number(T),
            .bool => false,
            else => return null,
        };
    }
    return std.fmt.count(format, widest);
}

/// The number of type `T` that's written longest.
fn longest_number(comptime T: type) T {
    const signed = @typeInfo(T).int.signedness == .signed;
    return if (signed) std.math.minInt(T) else std.math.maxInt(T);
}

test "a line of numbers fits a buffer sized for the largest, and is made whole" {
    var buffer: [24]u8 = undefined;
    const page: u32 = 12;
    const pages: u32 = 300;
    try std.testing.expectEqualStrings("12 of 300", of(&buffer, "{d} of {d}", .{ page, pages }));
    const largest = "4294967295 of 4294967295";
    try std.testing.expect(longest("{d} of {d}", struct { u32, u32 }).? == largest.len);
    try std.testing.expect(longest("{s} left", struct { []const u8 }) == null);
}
