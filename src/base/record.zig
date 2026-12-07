//! A file format's fixed records (an `extern struct` laid out as the file lays it out),
//! read from and written to their bytes with the numbers in the format's own byte
//! order, whatever the machine's: a zip's little-endian, a PNG's big-endian.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

/// The record at the start of `bytes`, its numbers read in `endian` order.
pub fn read(comptime Record: type, bytes: []const u8, endian: std.builtin.Endian) Record {
    comptime assert(@typeInfo(Record).@"struct".layout == .@"extern");
    assert(bytes.len >= @sizeOf(Record));
    var record = std.mem.bytesToValue(Record, bytes[0..@sizeOf(Record)]);
    if (endian != builtin.cpu.arch.endian()) std.mem.byteSwapAllFields(Record, &record);
    return record;
}

/// `record`'s bytes as a file keeps them, its numbers in `endian` order: what `read`
/// reads back as the same record.
pub fn bytes_of(
    comptime Record: type,
    record: Record,
    endian: std.builtin.Endian,
) [@sizeOf(Record)]u8 {
    comptime assert(@typeInfo(Record).@"struct".layout == .@"extern");
    var file_order = record;
    if (endian != builtin.cpu.arch.endian()) std.mem.byteSwapAllFields(Record, &file_order);
    const bytes = std.mem.toBytes(file_order);
    assert(std.meta.eql(read(Record, &bytes, endian), record)); // Read back as it was
    return bytes;
}

test "a record's numbers are kept in the order asked, and read back the same" {
    const Record = extern struct { short: u16 align(1), long: u32 align(1), byte: u8 };
    const record: Record = .{ .short = 0x0102, .long = 0x03040506, .byte = 7 };
    const big = bytes_of(Record, record, .big);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7 }, &big);
    const little = bytes_of(Record, record, .little);
    try std.testing.expectEqualSlices(u8, &.{ 2, 1, 6, 5, 4, 3, 7 }, &little);
    try std.testing.expectEqual(record, read(Record, &big, .big));
    // Only its own bytes are read, whatever follows them
    try std.testing.expectEqual(record, read(Record, &(little ++ .{ 9, 9 }), .little));
}
