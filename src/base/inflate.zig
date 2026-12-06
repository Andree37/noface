//! Raw deflate data inflated to exactly the size its container gave: an EPUB's deflated
//! file, or a picture a book keeps deflated. One reader for both, so a file that makes
//! more or fewer bytes than its size says is corrupt wherever it's read.
const std = @import("std");
const assert = std.debug.assert;
const flate = std.compress.flate;

pub const Error = error{Corrupt};

/// Inflates `compressed`, raw deflate, into `out`, which it must fill exactly. The
/// output holds every byte the inflater looks back into, so it needs no window of its
/// own: nothing on the stack, whatever the size.
pub fn exact(compressed: []const u8, out: []u8) Error!void {
    assert(compressed.len <= std.math.maxInt(u32));
    assert(out.len <= std.math.maxInt(u32));
    var input: std.Io.Reader = .fixed(compressed);
    var inflater: flate.Decompress = .init(&input, .raw, &.{});
    var writer: std.Io.Writer = .fixed(out);
    // More than `out` holds fails the write; fewer is counted short
    const inflated_size = inflater.reader.streamRemaining(&writer) catch return error.Corrupt;
    if (inflated_size != out.len) return error.Corrupt;
    assert(writer.end == out.len);
}

/// `data` as deflate's stored blocks: its bytes as they are, after a block header.
fn test_stored(comptime data: []const u8) [data.len + 5]u8 {
    const length: u16 = data.len;
    const bytes: [2]u8 = @bitCast(std.mem.nativeToLittle(u16, length));
    return .{ 1, bytes[0], bytes[1], ~bytes[0], ~bytes[1] } ++ data.*;
}

test "deflate data inflates only to exactly its size" {
    const stored = test_stored("abcdef");
    var out: [8]u8 = undefined;
    try exact(&stored, out[0..6]);
    try std.testing.expectEqualStrings("abcdef", out[0..6]);
    // More than the size given, or fewer, is corrupt: never the start of it kept
    try std.testing.expectError(error.Corrupt, exact(&stored, out[0..3]));
    try std.testing.expectError(error.Corrupt, exact(&stored, out[0..7]));
    try std.testing.expectError(error.Corrupt, exact("not deflate", out[0..6]));
}

test "compressed data that looks back over its own output inflates whole" {
    const alloc = std.testing.allocator;
    var text: [20_000]u8 = undefined;
    const phrase = "the quick brown fox ";
    for (&text, 0..) |*byte, index| {
        byte.* = phrase[index % phrase.len] ^ @as(u8, @intCast(index / 4000));
    }
    // The compressor asks for room to write into from the start
    var compressed: std.Io.Writer.Allocating = try .initCapacity(alloc, text.len);
    defer compressed.deinit();
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    var compress: flate.Compress = try .init(&compressed.writer, window, .raw, .default);
    try compress.writer.writeAll(&text);
    try compress.finish();
    // Repeats, so most of it is copies back over what came out before
    try std.testing.expect(compressed.written().len * 10 < text.len);
    const out = try alloc.alloc(u8, text.len);
    defer alloc.free(out);
    try exact(compressed.written(), out);
    try std.testing.expectEqualSlices(u8, &text, out);
    try std.testing.expectError(error.Corrupt, exact(compressed.written(), out[0 .. text.len - 1]));
}
