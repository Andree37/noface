//! What the picture decoders hand back: one gray byte per pixel, row after row.
const std = @import("std");
const assert = std.debug.assert;
const gray = @import("../base/gray.zig");

/// A decoded picture. The pixels belong to the allocator the decoder was given.
pub const Gray = gray.Gray;

/// The longest side a decoder accepts: stb_image's limit, kept so that the same
/// pictures open as before.
pub const side_max = 1 << 24;

/// The most pixels a decoder accepts, so that every size it works out fits 32 bits.
pub const pixels_max = 1 << 30;

comptime {
    assert(side_max <= pixels_max);
    // Four bytes a pixel, the most any decoder keeps, still fit 32 bits
    assert(@as(u64, pixels_max) * 4 <= std.math.maxInt(u32) + 1);
}

/// The panel shows this many grays, black to white, evenly apart: steps of this.
pub const panel_grays = 16;
pub const panel_gray_step = std.math.maxInt(u8) / (panel_grays - 1);

/// The gray of a picture's place, or of the part of one, that can't be shown: one of the
/// panel's own, light. An EPUB's picture that can't be drawn stands as a box of it
/// (image.zig `placeholder`), a PDF's short of memory too (render/picture.zig), and a
/// JPEG cut off is this below the rows its data reached (jpeg.zig).
pub const placeholder_gray = 14 * panel_gray_step;

comptime {
    assert(panel_gray_step * (panel_grays - 1) == std.math.maxInt(u8)); // White a step
    assert(placeholder_gray < std.math.maxInt(u8));
    assert(placeholder_gray % panel_gray_step == 0);
}

/// How much smaller than its own size a picture is decoded: by a half, a quarter or an
/// eighth each way, a side rounded up, or whole.
pub const Scale = enum(u2) {
    whole,
    half,
    quarter,
    eighth,

    /// What each side is divided by.
    pub fn divisor(scale: Scale) u8 {
        return @as(u8, 1) << @backingInt(scale);
    }

    /// Samples a side of a JPEG's 8 x 8 block decoded at this scale, straight from its
    /// coarsest coefficients.
    pub fn side(scale: Scale) u8 {
        return block_side >> @backingInt(scale);
    }
};

/// A JPEG's block, samples a side at its own size.
const block_side: u8 = 8;

comptime {
    // Every scale's block is whole samples, at least one
    assert(Scale.eighth.side() == 1);
    for (std.enums.values(Scale)) |scale| assert(scale.side() * scale.divisor() == block_side);
}

/// Red's, green's and blue's shares of a colour's gray, out of `luma_whole`: the
/// weights stb_image used, near NTSC's luminance (0.3, 0.59, 0.11). Every colour noface
/// makes gray is made gray by them, a picture's and a PDF page's alike.
pub const luma_weights = [3]u32{ 77, 150, 29 };
const luma_shift = 8;
pub const luma_whole = 1 << luma_shift;

comptime {
    // The weights add up to the whole, so the gray of white is white
    assert(luma_weights[0] + luma_weights[1] + luma_weights[2] == luma_whole);
}

/// The gray of a colour.
pub fn luma(red: u8, green: u8, blue: u8) u8 {
    const sum = @as(u32, red) * luma_weights[0] + @as(u32, green) * luma_weights[1] +
        @as(u32, blue) * luma_weights[2];
    assert(sum >> luma_shift <= std.math.maxInt(u8));
    return @intCast(sum >> luma_shift);
}

/// The same for 16-bit samples, kept in 16 bits as stb_image did before dropping the
/// low byte.
pub fn luma16(red: u16, green: u16, blue: u16) u16 {
    const sum = @as(u32, red) * luma_weights[0] + @as(u32, green) * luma_weights[1] +
        @as(u32, blue) * luma_weights[2];
    assert(sum >> luma_shift <= std.math.maxInt(u16));
    return @intCast(sum >> luma_shift);
}
