//! A PDF page fitted whole into an area of pixels: its crop box turned as `/Rotate`
//! asks, scaled to fit, and centred. For the reader's pages and the library's covers.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const Matrix = @import("../pdf/text_state.zig").Matrix;

/// The pixels page `p` takes fitted into `width` by `height`, turned as it asks: the
/// whole area along one side, at least a pixel along the other.
pub fn size(p: pdf_document.Page, width: u32, height: u32) struct { w: u32, h: u32 } {
    assert(width > 0);
    assert(height > 0);
    const turned = p.rotate == 90 or p.rotate == 270;
    const shown_w = if (turned) p.crop.height() else p.crop.width();
    const shown_h = if (turned) p.crop.width() else p.crop.height();
    const w_px: f32 = @floatFromInt(width);
    const h_px: f32 = @floatFromInt(height);
    // A page of no size, or a NaN, takes the whole area
    if (!(shown_w > 0 and shown_h > 0)) return .{ .w = width, .h = height };
    const s = @min(w_px / shown_w, h_px / shown_h);
    const w: u32 = @intFromFloat(std.math.clamp(@round(shown_w * s), 1, w_px));
    const h: u32 = @intFromFloat(std.math.clamp(@round(shown_h * s), 1, h_px));
    assert(w <= width);
    assert(h <= height);
    return .{ .w = w, .h = h };
}

/// The matrix taking the page's units to pixels: its crop box turned as `/Rotate` asks,
/// scaled to fit `width` by `height` whole, and centred.
pub fn into(p: pdf_document.Page, width: u32, height: u32) Matrix {
    assert(width > 0);
    assert(height > 0);
    const w = p.crop.width();
    const h = p.crop.height();
    const turned = p.rotate == 90 or p.rotate == 270;
    const shown_w = if (turned) h else w;
    const shown_h = if (turned) w else h;
    const w_px: f32 = @floatFromInt(width);
    const h_px: f32 = @floatFromInt(height);
    const s = @min(w_px / shown_w, h_px / shown_h);
    const ox = (w_px - shown_w * s) / 2;
    const oy = (h_px - shown_h * s) / 2;
    const turn: Matrix = switch (p.rotate) {
        90 => .{ .a = 0, .b = s, .c = s, .d = 0, .e = ox, .f = oy },
        180 => .{ .a = -s, .b = 0, .c = 0, .d = s, .e = ox + s * w, .f = oy },
        270 => .{ .a = 0, .b = -s, .c = -s, .d = 0, .e = ox + s * h, .f = oy + s * w },
        else => .{ .a = s, .b = 0, .c = 0, .d = -s, .e = ox, .f = oy + s * h },
    };
    const to_origin: Matrix = .{ .e = -p.crop.x0, .f = -p.crop.y0 };
    return to_origin.then(turn);
}

test "a page is fitted whole and centred, turned as it asks" {
    const box: pdf_document.Box = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 200 };
    const upright: pdf_document.Page = .{
        .dict = .{},
        .media = box,
        .crop = box,
        .rotate = 0,
        .resources = .{},
    };
    const m = into(upright, 100, 100);
    // Half the height fits: 50 wide, centred, its top-left corner at (25, 0)
    const top_left = m.apply(0, 200);
    try std.testing.expectApproxEqAbs(@as(f32, 25), top_left[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), top_left[1], 0.01);
    var turned = upright;
    turned.rotate = 90;
    const t = into(turned, 200, 100);
    // Turned: 200 wide, 100 high, filling the area; the page's bottom-left at the top-left
    const corner = t.apply(0, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0), corner[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), corner[1], 0.01);
}
