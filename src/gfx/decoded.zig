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

/// The gray of a colour, with the weights stb_image used (77, 150 and 29 out of 256).
pub fn luma(red: u8, green: u8, blue: u8) u8 {
    const sum = @as(u32, red) * 77 + @as(u32, green) * 150 + @as(u32, blue) * 29;
    // The weights add up to 256, so the gray of white is white
    assert(sum >> 8 <= 255);
    comptime assert(77 + 150 + 29 == 256);
    return @intCast(sum >> 8);
}

/// The same for 16-bit samples, kept in 16 bits as stb_image did before dropping the
/// low byte.
pub fn luma16(red: u16, green: u16, blue: u16) u16 {
    const sum = @as(u32, red) * 77 + @as(u32, green) * 150 + @as(u32, blue) * 29;
    assert(sum >> 8 <= std.math.maxInt(u16));
    comptime assert(77 + 150 + 29 == 256);
    return @intCast(sum >> 8);
}
