//! A PDF page fitted whole into an area of pixels: its crop box turned as `/Rotate`
//! asks, scaled to fit, and centred. For the reader's pages and the library's covers.
const std = @import("std");
const assert = std.debug.assert;
const Box = @import("../pdf/matrix.zig").Box;
const pdf_document = @import("../pdf/document.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;
const Size = @import("../gfx/rows.zig").Size;

/// The pixels `page` takes fitted into `width` by `height`, turned as it asks: the
/// whole area along one side, at least a pixel along the other.
pub fn size(page: pdf_document.Page, width: u32, height: u32) Size {
    assert(width > 0);
    assert(height > 0);
    const shown_width, const shown_height = page.shown_size();
    const width_px: f32 = @floatFromInt(width);
    const height_px: f32 = @floatFromInt(height);
    assert(shown_width > 0);
    assert(shown_height > 0);
    const scale = @min(width_px / shown_width, height_px / shown_height);
    const fitted_width = std.math.clamp(@round(shown_width * scale), 1, width_px);
    const fitted_height = std.math.clamp(@round(shown_height * scale), 1, height_px);
    const fitted: Size = .{
        .width = @intFromFloat(fitted_width),
        .height = @intFromFloat(fitted_height),
    };
    assert(fitted.width <= width);
    assert(fitted.height <= height);
    return fitted;
}

/// The matrix taking the page's units to pixels: its crop box turned as `/Rotate` asks,
/// scaled to fit `width` by `height` whole, and centred.
pub fn into(page: pdf_document.Page, width: u32, height: u32) Matrix {
    assert(width > 0);
    assert(height > 0);
    const crop_width = page.crop.width();
    const crop_height = page.crop.height();
    const shown_w, const shown_h = page.shown_size();
    const w_px: f32 = @floatFromInt(width);
    const h_px: f32 = @floatFromInt(height);
    const scale = @min(w_px / shown_w, h_px / shown_h);
    const offset_x = (w_px - shown_w * scale) / 2;
    const offset_y = (h_px - shown_h * scale) / 2;
    const turn = page.rotate.shown(.{
        .scale = scale,
        .width = crop_width,
        .height = crop_height,
        .x = offset_x,
        .y = offset_y,
    });
    const to_origin: Matrix = .{ .e = -page.crop.x0, .f = -page.crop.y0 };
    return to_origin.then(turn);
}

/// A page whose crop box is `box`, all of it, turned as `rotate` asks.
fn test_page(box: Box, rotate: @FieldType(pdf_document.Page, "rotate")) pdf_document.Page {
    return .{ .dict = .{}, .media = box, .crop = box, .rotate = rotate, .resources = .{} };
}

test "a page twice as high as it's wide is fitted to a square's height, centred across it" {
    const box: Box = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 200 };
    const top_left = into(test_page(box, .none), 100, 100).apply(0, 200);
    try std.testing.expectApproxEqAbs(@as(f32, 25), top_left[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), top_left[1], 0.01);
}

test "a page turned a quarter fills an area as wide as it's high, its bottom left at the top" {
    const box: Box = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 200 };
    const bottom_left = into(test_page(box, .quarter), 200, 100).apply(0, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0), bottom_left[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), bottom_left[1], 0.01);
}
