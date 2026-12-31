//! A picture shown in the picture viewer (screens/reader/picture.zig), zoomed in or out and
//! moved about: quick while a finger moves it (`nearest`), smooth once it settles.
const std = @import("std");
const assert = std.debug.assert;
const Page = @import("page.zig").Page;
const decoded = @import("decoded.zig");
const Size = @import("rows.zig").Size;
const box_mean = @import("box_mean.zig");
const Side = box_mean.Side;
const Gray = decoded.Gray;

/// The scaler's blending weights, whole numbers out of this, and two multiplied.
const weight_bits = 8;
const weight_whole: u32 = 1 << weight_bits;
const weight_squared: u32 = weight_whole * weight_whole;
/// The widest view `nearest` and `smooth` draw, as long as their column tables, which the
/// picture viewer checks against each model's screen.
pub const view_width_max = 2048;

/// A view into a picture: `zoom` screen pixels per picture pixel, picture point
/// (`centre_x`, `centre_y`) at the middle of a box `size`, white past the picture's edge.
pub const View = struct {
    centre_x: f32,
    centre_y: f32,
    zoom: f32,
    size: Size,

    /// Whether `page` and the tables hold the view.
    fn fits(view: *const View, page: Page) bool {
        assert(view.zoom > 0);
        assert(page.holds_rows());
        const tall = view.size.height <= page.height;
        return tall and view.size.width <= page.width and view.size.width <= view_width_max;
    }
};

/// The view settled: blown up, each screen pixel blends the four picture pixels nearest it;
/// shrunk, it averages all it covers, so thin lines aren't skipped.
pub fn smooth(picture: Gray, page: Page, view: View) void {
    assert(view.fits(page));
    picture.invariants();
    if (view.zoom > 1) return blended(picture, page, view);
    if (view.zoom < 1) return averaged(picture, page, view);
    nearest(picture, page, view);
}

/// The view as a finger moves it: each screen pixel the picture pixel nearest it, quick
/// enough to follow.
pub fn nearest(picture: Gray, page: Page, view: View) void {
    assert(view.fits(page));
    picture.invariants();
    const half_width: f32 = @as(f32, @floatFromInt(view.size.width)) / 2;
    const half_height: f32 = @as(f32, @floatFromInt(view.size.height)) / 2;
    const picture_width: f32 = @floatFromInt(picture.width);
    const picture_height: f32 = @floatFromInt(picture.height);
    const past_the_edge = -1;
    var columns: [view_width_max]i32 = undefined;
    const columns_count = view.size.width;
    for (0..columns_count) |x| {
        const across = (@as(f32, @floatFromInt(x)) + 0.5 - half_width) / view.zoom;
        const picture_x = view.centre_x + across;
        const outside = picture_x < 0 or picture_x >= picture_width;
        columns[x] = if (outside) past_the_edge else @intFromFloat(picture_x);
    }
    for (0..view.size.height) |y| {
        const row = page.buf[y * page.stride ..][0..columns_count];
        const down = (@as(f32, @floatFromInt(y)) + 0.5 - half_height) / view.zoom;
        const picture_y = view.centre_y + down;
        if (picture_y < 0 or picture_y >= picture_height) {
            @memset(row, decoded.paper_gray);
            continue;
        }
        const at = @as(u32, @intFromFloat(picture_y)) * picture.width;
        const picture_row = picture.pixels[at..][0..picture.width];
        for (row, columns[0..columns_count]) |*pixel, column| {
            const outside = column == past_the_edge;
            pixel.* = if (outside) decoded.paper_gray else picture_row[@intCast(column)];
        }
    }
}

/// The footprint of the pixel `screen` pixels from the start of a view centred on `centre`,
/// `half` its length, over a picture `length` pixels long. Null past the picture's edge.
fn covered(screen: u32, centre: f32, half: f32, zoom: f32, length: u32) ?Side {
    assert(zoom > 0);
    assert(length > 0);
    const start = centre + (@as(f32, @floatFromInt(screen)) - half) / zoom;
    const end = centre + (@as(f32, @floatFromInt(screen + 1)) - half) / zoom;
    return Side.within(start, end, length);
}

/// Shrinking: each screen pixel the box mean of every picture pixel it covers, as a
/// decoded picture's sink makes its pixels, with each column's footprint worked out once.
fn averaged(picture: Gray, page: Page, view: View) void {
    assert(view.zoom > 0);
    assert(view.zoom < 1);
    var columns: [view_width_max]?Side = undefined;
    const columns_count = @min(view.size.width, columns.len);
    const half_width: f32 = @as(f32, @floatFromInt(view.size.width)) / 2;
    const half_height: f32 = @as(f32, @floatFromInt(view.size.height)) / 2;
    for (columns[0..columns_count], 0..) |*column, x| {
        column.* = covered(@intCast(x), view.centre_x, half_width, view.zoom, picture.width);
    }
    for (0..view.size.height) |y| {
        const row = page.buf[y * page.stride ..][0..columns_count];
        const height = picture.height;
        const rows = covered(@intCast(y), view.centre_y, half_height, view.zoom, height) orelse {
            @memset(row, decoded.paper_gray);
            continue;
        };
        for (row, columns[0..columns_count]) |*pixel, footprint| {
            const column = footprint orelse {
                pixel.* = decoded.paper_gray;
                continue;
            };
            pixel.* = box_mean.of(picture.pixels, picture.width, column, rows);
        }
    }
}

/// A screen column's share of the smooth view: the two picture columns it mixes, the
/// right one's weight out of `weight_whole`, and whether it's on the picture at all.
const Blend = struct { left: u32, right: u32, weight_right: u32, inside: bool };

/// The smooth view: each screen pixel mixes the four picture pixels around it, in
/// whole numbers (weights out of `weight_whole`), with each column's sums worked out once.
fn blended(picture: Gray, page: Page, view: View) void {
    assert(view.zoom > 1);
    assert(picture.width > 0);
    assert(picture.height > 0);
    var columns: [view_width_max]Blend = undefined;
    const columns_count = @min(view.size.width, columns.len);
    const half_width: f32 = @as(f32, @floatFromInt(view.size.width)) / 2;
    const half_height: f32 = @as(f32, @floatFromInt(view.size.height)) / 2;
    const last_x: f32 = @floatFromInt(picture.width - 1);
    const last_y: f32 = @floatFromInt(picture.height - 1);
    for (columns[0..columns_count], 0..) |*column, x| {
        const across = (@as(f32, @floatFromInt(x)) + 0.5 - half_width) / view.zoom;
        const picture_x = view.centre_x + across - 0.5;
        const clamped = std.math.clamp(picture_x, 0, last_x);
        const left: u32 = @intFromFloat(@floor(clamped));
        column.* = .{
            .left = left,
            .right = @min(left + 1, picture.width - 1),
            .weight_right = @intFromFloat((clamped - @floor(clamped)) * weight_whole),
            .inside = picture_x >= -0.5 and picture_x <= last_x + 0.5,
        };
    }
    for (0..view.size.height) |y| {
        const row = page.buf[y * page.stride ..][0..columns_count];
        const down = (@as(f32, @floatFromInt(y)) + 0.5 - half_height) / view.zoom;
        const picture_y = view.centre_y + down - 0.5;
        if (picture_y < -0.5 or picture_y > last_y + 0.5) {
            @memset(row, decoded.paper_gray);
            continue;
        }
        const clamped = std.math.clamp(picture_y, 0, last_y);
        const top: u32 = @intFromFloat(@floor(clamped));
        const bottom = @min(top + 1, picture.height - 1);
        const weight_below: u32 = @intFromFloat((clamped - @floor(clamped)) * weight_whole);
        const above_row = picture.pixels[top * picture.width ..][0..picture.width];
        const below_row = picture.pixels[bottom * picture.width ..][0..picture.width];
        blend_row(row, columns[0..columns_count], above_row, below_row, weight_below);
    }
}

/// One row of the smooth view, from the picture's rows above and below it.
fn blend_row(
    row: []u8,
    columns: []const Blend,
    above_row: []const u8,
    below_row: []const u8,
    weight_below: u32,
) void {
    assert(row.len == columns.len);
    assert(weight_below <= weight_whole);
    for (row, columns) |*pixel, column| {
        if (!column.inside) {
            pixel.* = decoded.paper_gray;
            continue;
        }
        const weight_left = weight_whole - column.weight_right;
        const above = @as(u32, above_row[column.left]) * weight_left +
            @as(u32, above_row[column.right]) * column.weight_right;
        const below = @as(u32, below_row[column.left]) * weight_left +
            @as(u32, below_row[column.right]) * column.weight_right;
        const half = weight_squared / 2;
        const mixed = above * (weight_whole - weight_below) + below * weight_below + half;
        pixel.* = @intCast(mixed >> 2 * weight_bits);
    }
}

/// Where the middle of a view can sit so the picture covers it where it can: centred
/// on an axis where the picture is smaller than the view.
pub fn clamp_centre(c: f32, picture: f32, view: f32, zoom: f32) f32 {
    assert(zoom > 0);
    assert(view > 0);
    const half = view / zoom / 2;
    if (picture <= 2 * half) return picture / 2;
    return std.math.clamp(c, half, picture - half);
}

test "a view's middle is kept where the picture covers the view" {
    const wide = 1000;
    const view = 500;
    try std.testing.expectEqual(@as(f32, 250), clamp_centre(0, wide, view, 1));
    try std.testing.expectEqual(@as(f32, 750), clamp_centre(990, wide, view, 1));
    try std.testing.expectEqual(@as(f32, 600), clamp_centre(600, wide, view, 1));
}

test "a picture smaller than the view is centred in it" {
    try std.testing.expectEqual(@as(f32, 50), clamp_centre(10, 100, 500, 1));
}

/// A picture of 2 x 2 pixels.
const test_four = [_]u8{ 10, 20, 30, 40 };

/// `test_four` drawn by `draw`, its middle at that of a page of 4 x 4 pixels.
fn test_drawn(draw: *const fn (Gray, Page, View) void, zoom: f32) [16]u8 {
    assert(zoom > 0);
    var pixels = test_four;
    var drawn: [16]u8 = undefined;
    const picture: Gray = .{ .pixels = &pixels, .width = 2, .height = 2 };
    const page: Page = .{ .buf = &drawn, .width = 4, .height = 4, .stride = 4 };
    const size: Size = .{ .width = page.width, .height = page.height };
    draw(picture, page, .{ .centre_x = 1, .centre_y = 1, .zoom = zoom, .size = size });
    return drawn;
}

test "a picture drawn quickly at twice its size has each pixel four times" {
    const doubled = [_]u8{ 10, 10, 20, 20, 10, 10, 20, 20, 30, 30, 40, 40, 30, 30, 40, 40 };
    try std.testing.expectEqualSlices(u8, &doubled, &test_drawn(nearest, 2));
}

test "a view past the picture's edge is white there" {
    const drawn = test_drawn(nearest, 1);
    try std.testing.expectEqual(@as(u8, 0xff), drawn[0]);
    try std.testing.expectEqual(@as(u8, 10), drawn[5]);
}

test "a picture drawn smooth at twice its size is blended between its corners" {
    const drawn = test_drawn(smooth, 2);
    try std.testing.expectEqual(@as(u8, 10), drawn[0]);
    try std.testing.expectEqual(@as(u8, 40), drawn[15]);
    try std.testing.expect(drawn[1] > 10);
    try std.testing.expect(drawn[1] < 20);
}

test "a line a pixel wide is averaged into a view at half the size, not skipped" {
    const line_at = 3;
    var src_px: [64]u8 = @splat(0xff);
    for (0..8) |y| src_px[y * 8 + line_at] = 0;
    const src = Gray{ .pixels = &src_px, .width = 8, .height = 8 };
    var buf: [16]u8 = undefined;
    const page = Page{ .buf = &buf, .width = 4, .height = 4, .stride = 4 };
    const four = Size{ .width = 4, .height = 4 };
    smooth(src, page, .{ .centre_x = 4, .centre_y = 4, .zoom = 0.5, .size = four });
    for (0..4) |y| try std.testing.expect(buf[y * 4 + line_at / 2] < 0xc0);
    try std.testing.expectEqual(@as(u8, 0xff), buf[0]);
}
