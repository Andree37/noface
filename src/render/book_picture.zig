//! A book's picture made into grays, whatever it is: an SVG drawn (svg.zig), a JPEG, PNG
//! or JPEG 2000 decoded (gfx/image.zig). The one place a picture's kind decides which,
//! told by its book (model/book.zig `Image.svg`), or by a cover's own bytes.
const std = @import("std");
const assert = std.debug.assert;
const decoded = @import("../gfx/decoded.zig");
const rows = @import("../gfx/rows.zig");
const book = @import("../model/book.zig");
const memory = @import("../base/memory.zig");
const image = @import("../gfx/image.zig");
const decoder_memory = @import("../gfx/decoder_memory.zig");
const workspace = @import("../gfx/workspace.zig");
const svg_header = @import("../gfx/svg_header.zig");
const svg = @import("svg.zig");

/// `picture` at `size`, whatever its shape, dithered for the panel, ready to copy onto
/// pages (image.zig `prepare_from`). The caller owns the result.
pub fn prepare(
    alloc: std.mem.Allocator,
    picture: *const book.Image,
    size: rows.Size,
) image.Error![]u8 {
    assert(size.width > 0);
    assert(size.height > 0);
    if (!picture.svg) {
        const encoded: image.Encoded = .{ .bytes = picture.data, .inflate_to = picture.inflate_to };
        return image.prepare_from(alloc, encoded, size);
    }
    const pixels = try svg.draw(alloc, decoder_memory.lent(), &.of(picture), size);
    errdefer alloc.free(pixels);
    try image.dither(alloc, pixels, size.width);
    assert(pixels.len == @as(u64, size.width) * size.height);
    return pixels;
}

/// `picture` at its own size, or as large as `pixels_max` pixels, and an SVG's drawing's
/// memory, hold in its shape, its grays as they are. The caller owns the pixels.
pub fn whole(
    alloc: std.mem.Allocator,
    picture: *const book.Image,
    pixels_max: u64,
) image.Error!decoded.Gray {
    assert(pixels_max > 0);
    if (!picture.svg) {
        const encoded: image.Encoded = .{ .bytes = picture.data, .inflate_to = picture.inflate_to };
        return image.decode_gray_from(alloc, decoder_memory.lent(), encoded, pixels_max);
    }
    const own: rows.Size = .{ .width = picture.width, .height = picture.height };
    const decoders = decoder_memory.lent();
    const size = within(own, pixels_max, svg.width_most(decoders.limit));
    const pixels = try svg.draw(alloc, decoders, &.of(picture), size);
    const gray: decoded.Gray = .{ .pixels = pixels, .width = size.width, .height = size.height };
    gray.invariants();
    return gray;
}

/// A cover's bytes as large as fits `box` in its own shape, its grays as they are,
/// decoded or drawn in `decoders`. The caller owns the pixels.
pub fn fitted(
    alloc: std.mem.Allocator,
    decoders: workspace.Memory,
    bytes: []const u8,
    box: rows.Size,
) image.Error!decoded.Gray {
    assert(box.width > 0);
    assert(box.height > 0);
    if (!svg_header.is_svg(bytes)) {
        return image.decode_fitted(alloc, decoders, .{ .bytes = bytes }, box);
    }
    const own = svg_header.size(bytes) orelse return error.Undecodable;
    const size = rows.fitted(own, box);
    const pixels = try svg.draw(alloc, decoders, &.{ .bytes = bytes }, size);
    const gray: decoded.Gray = .{ .pixels = pixels, .width = size.width, .height = size.height };
    gray.invariants();
    return gray;
}

/// `own`, scaled down where it's past `pixels_max` pixels or `width_max` wide to be
/// within both, its shape kept, a pixel each way at least.
fn within(own: rows.Size, pixels_max: u64, width_max: u32) rows.Size {
    assert(own.width > 0);
    assert(own.height > 0);
    assert(width_max > 0);
    const pixels = @as(u64, own.width) * own.height;
    if (pixels <= pixels_max and own.width <= width_max) return own;
    const by_pixels = @sqrt(@as(f64, @floatFromInt(pixels_max)) / @as(f64, @floatFromInt(pixels)));
    const by_width = @as(f64, @floatFromInt(width_max)) / @as(f64, @floatFromInt(own.width));
    const scale = @min(1, by_pixels, by_width);
    const width: f64 = @floor(@as(f64, @floatFromInt(own.width)) * scale);
    const height: f64 = @floor(@as(f64, @floatFromInt(own.height)) * scale);
    const size: rows.Size = .{
        .width = @intFromFloat(@max(1, width)),
        .height = @intFromFloat(@max(1, height)),
    };
    assert(@as(u64, size.width) * size.height <= @max(pixels_max, size.width + size.height));
    assert(size.width <= width_max);
    return size;
}

test "an SVG is drawn where a picture would be decoded, and a cover's bytes told apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var decoders: memory.Budget = .{ .name = "decoders", .child = alloc, .limit = 256 << 20 };
    decoder_memory.use(&decoders);
    defer decoder_memory.stop_using(&decoders);
    const bytes = "<svg width='400' height='200'><rect width='200' height='200'/></svg>";
    const picture: book.Image = .{ .data = bytes, .width = 400, .height = 200, .svg = true };
    const ready = try prepare(alloc, &picture, .{ .width = 40, .height = 20 });
    const in_black_half = 10 * 40 + 5;
    const beside_it = 10 * 40 + 35;
    try std.testing.expectEqual(@as(u8, 0), ready[in_black_half]);
    try std.testing.expectEqual(@as(u8, 255), ready[beside_it]);
    const shown = try whole(alloc, &picture, 800);
    try std.testing.expectEqual(@as(u32, 40), shown.width);
    try std.testing.expectEqual(@as(u32, 20), shown.height);
    const square: rows.Size = .{ .width = 100, .height = 100 };
    const cover = try fitted(alloc, decoder_memory.lent(), bytes, square);
    try std.testing.expectEqual(@as(u32, 100), cover.width);
    try std.testing.expectEqual(@as(u32, 50), cover.height);
    const box: rows.Size = .{ .width = 10, .height = 10 };
    const neither = fitted(alloc, decoder_memory.lent(), "neither", box);
    try std.testing.expectError(error.Undecodable, neither);
}

test "an SVG shown whole is drawn no wider than its drawing's memory holds, its shape kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var decoders: memory.Budget = .{ .name = "decoders", .child = alloc, .limit = 256 << 20 };
    decoder_memory.use(&decoders);
    defer decoder_memory.stop_using(&decoders);
    const width_most = svg.width_most(decoder_memory.lent().limit);
    const wide = width_most + width_most / 10;
    const bytes = try std.fmt.allocPrint(alloc, "<svg width='{d}' height='300'/>", .{wide});
    const picture: book.Image = .{ .data = bytes, .width = wide, .height = 300, .svg = true };
    const shown = try whole(alloc, &picture, 24 << 20);
    try std.testing.expect(shown.width <= width_most);
    try std.testing.expect(shown.height < 300);
    try std.testing.expect(shown.height > 0);
}
