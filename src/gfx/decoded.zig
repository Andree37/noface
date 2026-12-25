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

/// How a picture's components are read into its gray, by the JPEG and JPEG 2000
/// decoders alike.
pub const ColourReading = enum {
    /// As pictures outside a PDF are, as stb_image read them: a CMYK picture's inks
    /// stored turned round, as Adobe's programs write them; four components with no
    /// Adobe marker, the first alone.
    adobe,
    /// As a PDF stores them (ISO 32000-1, 8.9.5.2, as pdf.js reads them): each
    /// component its colour space's own, a CMYK picture's inks as they are, four
    /// components with no Adobe marker CMYK.
    raw,
    /// As `raw`, each component turned round, as a PDF's `/Decode [1 0 ...]` maps it.
    inverted,
};

/// The panel shows this many grays, black to white, evenly apart: steps of this. Also
/// the tour's GIF's palette (tools/tour/gif.zig), which shows what the panel showed.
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

/// How much smaller than its own size a picture is decoded: by a half, a quarter and so
/// on each way, a side rounded up, or whole. A format decodes as small as it may itself
/// (a JPEG to an eighth, from its blocks' coarsest coefficients; a JPEG 2000 by leaving
/// out its finest levels), and smaller than that its rows are scaled down as they come
/// (image.zig `decoded_as`), so a picture drawn small is never decoded larger than it
/// shows by more than the format's own least.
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
    // Every scale a JPEG decodes at has blocks of whole samples, at least one
    assert(Scale.eighth.side() == 1);
    for (0..@backingInt(Scale.eighth) + 1) |index| {
        const scale: Scale = @fromBackingInt(@intCast(index));
        assert(scale.side() * scale.divisor() == block_side);
    }
}

/// Red's, green's and blue's shares of a colour's gray, out of `luma_whole`: the
/// weights stb_image used, near NTSC's luminance (0.3, 0.59, 0.11). Every colour noface
/// makes gray is made gray by them, a picture's and a PDF page's alike.
pub const luma_weights = [3]u32{ 77, 150, 29 };
const luma_shift = 8;
const luma_whole = 1 << luma_shift;

comptime {
    // The weights add up to the whole, so the gray of white is white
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
    // The weights add up to the whole: the gray of the lightest colour is the lightest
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

/// The gray of a CMYK colour from its inks' lights, each 255 less its ink (as an Adobe
/// JPEG stores them): cyan's, magenta's and yellow's each under black's
/// (`under_black`), made gray as red, green and blue, as stb_image made it. A JPEG's
/// samples, a PDF picture's and a PDF page's colours alike.
///
/// Inks that multiply, not ISO 32000's sum (10.3.5: gray = 1 - min(1, 0.3c + 0.59m +
/// 0.11y + k)): pdf.js draws DeviceCMYK, its pictures and colours alike, through a
/// polynomial fitted to a press's inks, as CoreGraphics does through its profile, and
/// the product is near them (a mean of 12 grays from pdf.js's, where the sum is 33
/// off): the sum makes half of each ink black, where pdf.js shows a dark gray.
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
/// over the white page: its ink, all that isn't white, as much of it as its alpha lets
/// through (`under_black`).
pub fn over_white(own: u8, alpha: u8) u8 {
    const shown = paper_gray - under_black(paper_gray - own, alpha);
    assert(shown >= own);
    if (alpha == std.math.maxInt(u8)) assert(shown == own);
    return shown;
}

/// A colour's light under black ink's, how ink over ink darkens: their product, over
/// 255 and rounded to the nearest.
pub fn under_black(light: u8, black_light: u8) u8 {
    // As Blinn divides by 255: by 256, after adding a 256th of the product and a half
    const byte_shift = @bitSizeOf(u8);
    const product = @as(u32, light) * black_light + (1 << (byte_shift - 1));
    const shown = (product + (product >> byte_shift)) >> byte_shift;
    assert(shown <= light);
    assert(shown <= black_light);
    return @intCast(shown);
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
