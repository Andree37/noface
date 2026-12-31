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
/// The most bytes any decoder keeps for a pixel.
const pixel_bytes_max = 4;

comptime {
    assert(side_max <= pixels_max);
    assert(@as(u64, pixels_max) * pixel_bytes_max <= std.math.maxInt(u32) + 1);
}

/// How a picture's components are read into its gray, by the JPEG and JPEG 2000
/// decoders alike.
pub const ColourReading = enum {
    /// As stb_image read them, for pictures outside a PDF: a CMYK picture's inks turned
    /// round, as Adobe's programs store them; four components with no Adobe marker, the first.
    adobe,
    /// As a PDF stores them (ISO 32000-1, 8.9.5.2, as pdf.js reads them): a CMYK picture's
    /// inks as they are, four components with no Adobe marker CMYK.
    raw,
    /// As `raw`, each component turned round, as a PDF's `/Decode [1 0 ...]` maps it.
    inverted,
};

/// The panel shows this many grays, black to white, evenly apart: steps of this. Also
/// the tour's GIF's palette (tools/tour/gif.zig), which shows what the panel showed.
pub const panel_grays = 16;
pub const panel_gray_step = std.math.maxInt(u8) / (panel_grays - 1);

/// The gray of a picture's place, or of the part of one, that can't be shown: one of the
/// panel's own, light.
pub const placeholder_gray = 14 * panel_gray_step;

comptime {
    assert(panel_gray_step * (panel_grays - 1) == std.math.maxInt(u8));
    assert(placeholder_gray < std.math.maxInt(u8));
    assert(placeholder_gray % panel_gray_step == 0);
}

/// How much smaller than its own size a picture is decoded, a side rounded up. Smaller than
/// its format decodes it, its rows are scaled down as they come (image.zig `decoded_as`).
pub const Scale = enum(u3) {
    whole,
    half,
    quarter,
    eighth,
    sixteenth,
    thirty_second,
    sixty_fourth,
    one_twenty_eighth,

    /// What each side is divided by.
    pub fn divisor(scale: Scale) u8 {
        return @as(u8, 1) << @backingInt(scale);
    }

    /// Samples a side of a JPEG's 8 x 8 block decoded at this scale, straight from its
    /// coarsest coefficients: a scale no smaller than a JPEG's least, an eighth.
    pub fn side(scale: Scale) u8 {
        assert(@backingInt(scale) <= @backingInt(Scale.eighth));
        return block_side >> @backingInt(scale);
    }
};

/// A JPEG's block, samples a side at its own size.
const block_side: u8 = 8;

comptime {
    assert(Scale.eighth.side() == 1);
    for (0..@backingInt(Scale.eighth) + 1) |index| {
        const scale: Scale = @fromBackingInt(@intCast(index));
        assert(scale.side() * scale.divisor() == block_side);
    }
}

/// Red's, green's and blue's shares of a colour's gray, out of `luma_whole`: the weights
/// stb_image used, near NTSC's luminance (0.3, 0.59, 0.11).
pub const luma_weights = [3]u32{ 77, 150, 29 };
const luma_shift = 8;
const luma_whole = 1 << luma_shift;

comptime {
    assert(luma_weights[0] + luma_weights[1] + luma_weights[2] == luma_whole);
}

/// The gray of a colour, its fraction dropped as stb_image dropped it: the one gray
/// every colour noface shows takes, a picture's samples and a PDF page's colours alike.
pub fn luma(red: u8, green: u8, blue: u8) u8 {
    const one = lumas(1, .{red}, .{green}, .{blue});
    return one[0];
}

/// The grays of `lanes` colours at once, each as `luma` makes it: for a row of a
/// picture's pixels, in the device's vector registers.
pub fn lumas(
    comptime lanes: u32,
    red: @Vector(lanes, u8),
    green: @Vector(lanes, u8),
    blue: @Vector(lanes, u8),
) @Vector(lanes, u8) {
    const Wide = @Vector(lanes, u32);
    const sum = @as(Wide, red) * @as(Wide, @splat(luma_weights[0])) +
        @as(Wide, green) * @as(Wide, @splat(luma_weights[1])) +
        @as(Wide, blue) * @as(Wide, @splat(luma_weights[2]));
    const shifted = sum >> @splat(luma_shift);
    assert(@reduce(.Max, shifted) <= std.math.maxInt(u8));
    return @intCast(shifted);
}

/// The same for 16-bit samples, kept in 16 bits as stb_image did before dropping the
/// low byte.
pub fn luma16(red: u16, green: u16, blue: u16) u16 {
    const sum = @as(u32, red) * luma_weights[0] + @as(u32, green) * luma_weights[1] +
        @as(u32, blue) * luma_weights[2];
    assert(sum >> luma_shift <= std.math.maxInt(u16));
    return @intCast(sum >> luma_shift);
}

/// The gray of a CMYK colour from its inks' lights, each 255 less its ink, multiplied as
/// pdf.js and CoreGraphics show inks, near enough, not summed (ISO 32000-1, 10.3.5).
pub fn cmyk_gray(lights: [4]u8) u8 {
    const black = lights[3];
    const red = under_black(lights[0], black);
    const shown = luma(red, under_black(lights[1], black), under_black(lights[2], black));
    assert(shown <= black);
    return shown;
}

/// What shows where a picture is transparent: the page's white.
pub const paper_gray = std.math.maxInt(u8);

/// The gray a picture's pixel of gray `own` shows at `alpha` (0 none of it, 255 all)
/// over the white page: as much of its ink as its alpha lets through (`under_black`).
pub fn over_white(own: u8, alpha: u8) u8 {
    const shown = paper_gray - under_black(paper_gray - own, alpha);
    assert(shown >= own);
    if (alpha == std.math.maxInt(u8)) assert(shown == own);
    return shown;
}

/// A colour's light under black ink's, how ink over ink darkens: their product, over
/// 255 and rounded to the nearest.
pub fn under_black(light: u8, black_light: u8) u8 {
    const byte_shift = @bitSizeOf(u8);
    const half = 1 << (byte_shift - 1);
    const product_and_half = @as(u32, light) * black_light + half;
    const shown = (product_and_half + (product_and_half >> byte_shift)) >> byte_shift;
    assert(shown <= light);
    assert(shown <= black_light);
    return @intCast(shown);
}

test "a light under black is their product over 255, to the nearest, for every two" {
    for (0..256) |light| {
        for (0..256) |black| {
            const nearest = (light * black + 127) / 255;
            const shown = under_black(@intCast(light), @intCast(black));
            try std.testing.expectEqual(@as(u8, @intCast(nearest)), shown);
        }
    }
}

test "half of each CMYK ink shows a dark gray, where the inks' sum is black" {
    const halves = cmyk_gray(.{ 127, 127, 127, 127 });
    try std.testing.expectEqual(@as(u8, 63), halves);
    try std.testing.expectEqual(@as(u8, 0), cmyk_gray(.{ 255, 255, 255, 0 }));
}
test "the grays of colours made at once are each colour's made alone" {
    const lanes = 16;
    var prng = std.Random.DefaultPrng.init(0x6c756d61);
    const random = prng.random();
    for (0..64) |_| {
        var rgb: [3][lanes]u8 = undefined;
        for (&rgb) |*part| random.bytes(part);
        const grays: [lanes]u8 = lumas(lanes, rgb[0], rgb[1], rgb[2]);
        for (grays, 0..) |made, k| {
            const sum = @as(u32, rgb[0][k]) * luma_weights[0] +
                @as(u32, rgb[1][k]) * luma_weights[1] + @as(u32, rgb[2][k]) * luma_weights[2];
            try std.testing.expectEqual(@as(u8, @intCast(sum >> luma_shift)), made);
        }
    }
}
