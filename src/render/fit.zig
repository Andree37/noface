//! A PDF page fitted whole into an area of pixels: its crop box turned as `/Rotate`
//! asks, scaled to fit, and centred. For the reader's pages and the library's covers.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;

/// The pixels `page` takes fitted into `width` by `height`, turned as it asks: the
/// whole area along one side, at least a pixel along the other.
pub fn size(page: pdf_document.Page, width: u32, height: u32) struct { w: u32, h: u32 } {
    assert(width > 0);
    assert(height > 0);
    const shown_w, const shown_h = page.shown_size();
    const w_px: f32 = @floatFromInt(width);
    const h_px: f32 = @floatFromInt(height);
    assert(shown_w > 0); // As every page's box is
    assert(shown_h > 0);
    const scale = @min(w_px / shown_w, h_px / shown_h);
    const fitted_width: u32 = @intFromFloat(std.math.clamp(@round(shown_w * scale), 1, w_px));
    const fitted_height: u32 = @intFromFloat(std.math.clamp(@round(shown_h * scale), 1, h_px));
    assert(fitted_width <= width);
    assert(fitted_height <= height);
    return .{ .w = fitted_width, .h = fitted_height };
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

test "a page is fitted whole and centred, turned as it asks" {
    const box: pdf_document.Box = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 200 };
    const upright: pdf_document.Page = .{
        .dict = .{},
        .media = box,
        .crop = box,
        .rotate = .none,
        .resources = .{},
    };
    const upright_matrix = into(upright, 100, 100);
    // Half the height fits: 50 wide, centred, its top-left corner at (25, 0)
    const top_left = upright_matrix.apply(0, 200);
    try std.testing.expectApproxEqAbs(@as(f32, 25), top_left[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), top_left[1], 0.01);
    var turned = upright;
    turned.rotate = .quarter;
    const turned_matrix = into(turned, 200, 100);
    // Turned: 200 wide, 100 high, filling the area; the page's bottom-left at the top-left
    const corner = turned_matrix.apply(0, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0), corner[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), corner[1], 0.01);
}
