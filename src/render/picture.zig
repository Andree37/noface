//! A page's pictures (ISO 32000-1, 8.9): image XObjects and inline images, their samples
//! made no more grays than they're drawn at, then drawn through the transform that places
//! them, each pixel the box mean of the samples its footprint covers (gfx/box_mean.zig).
//! How, and what becomes of one damaged or too large, is in docs/ARCHITECTURE.md.
const std = @import("std");
const assert = std.debug.assert;
const Budget = @import("../gfx/work_budget.zig").Budget;
const box_mean = @import("../gfx/box_mean.zig");
const Side = box_mean.Side;
const pdf_document = @import("../pdf/document.zig");
const pdf_content = @import("../pdf/content.zig");
const pdf_object = @import("../pdf/object.zig");
const pdf_filters = @import("../pdf/filters.zig");
const inline_keys = @import("../pdf/inline_keys.zig");
const ccitt = @import("../pdf/ccitt.zig");
const jbig2 = @import("../pdf/jbig2.zig");
const sample = pdf_filters.sample;
const workspace = @import("../gfx/workspace.zig");
const image = @import("../gfx/image.zig");
const jpx = @import("../gfx/jpx.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const Page = @import("../gfx/page.zig").Page;
const luma = @import("../gfx/decoded.zig").luma;
const lumas = @import("../gfx/decoded.zig").lumas;
const image_pixels_max = @import("../gfx/decoded.zig").pixels_max;
const placeholder_gray = @import("../gfx/decoded.zig").placeholder_gray;
const ColourReading = @import("../gfx/decoded.zig").ColourReading;
const color = @import("color.zig");
const painter_mod = @import("painter.zig");
const xref = @import("../pdf/xref.zig");
const Kept = @import("picture_kept.zig").Kept;
const raster = @import("../gfx/raster.zig");
const page_work = @import("page_work.zig");
const shading = @import("shading.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;
const Matrix = @import("../pdf/matrix.zig").Matrix;
const Box = @import("../pdf/matrix.zig").Box;
const Painter = painter_mod.Painter;
const Paint = painter_mod.Paint;
const Laying = painter_mod.Laying;
const Error = pdf_document.Error;

/// The most bytes a picture's codec's data, or a row of its samples, may take unpacked
/// (page_work.zig's share): its samples are read a row at a time, never held whole.
const unpacked_bytes_max: u32 = page_work.picture_unpacked_bytes_max;
/// The most samples a picture may have across or down: as many as its bytes hold at a
/// bit a sample.
const side_max: u32 = unpacked_bytes_max * 8;
/// The most grays a picture's samples are made into (page_work.zig's share).
const grays_max: u32 = page_work.picture_grays_max;
/// The most samples a side a gray's square may take (`Unpacking`): a run of the lightest
/// grays as long adds up in 32 bits (`add_squares`).
const step_max: u32 = std.math.maxInt(u32) / std.math.maxInt(u8);

comptime {
    const inline_picture_bytes_max = pdf_content.operands_bytes_max;
    assert(inline_picture_bytes_max <= unpacked_bytes_max);
    const screen_of_grays = page_work.device_pixels_most;
    assert(grays_max >= screen_of_grays);
    const most_grays_work = grays_max * gray_work;
    assert(most_grays_work <= page_work.page_work_max);
    const step_of_the_largest = div_ceil(u32, side_max, std.math.sqrt(grays_max));
    assert(step_of_the_largest <= step_max);
}

/// The work making each of a picture's grays takes, as many as it's reduced to, past
/// reading its samples.
const gray_work = 60;
/// The work decoding a JPEG takes besides, for each gray made of it.
const jpeg_gray_work = 50;
/// The work reading a pixel's samples takes: bytes read through a table, or RGB's
/// (`samples`); of any other depth or space, for the pixel and for each component.
const byte_pixel_work = 7;
const pixel_work = 60;
const component_work = 60;
/// The work putting an upright picture's pixel takes, stored in a row of them as it is.
const stored_pixel_work = 2;
/// The work putting an upright picture's pixel takes, blended by itself.
const upright_pixel_work = 250;
/// The work putting a turned picture's pixel takes, placed and blended by itself.
const turned_pixel_work = 415;
/// The work reading a sample into the mean of a pixel whose footprint covers it takes.
const footprint_sample_work = 2;

const Gray = struct { pixels: []const u8, width: u32, height: u32 };

/// The work making a picture's grays takes past its samples: a decoder made ready and its
/// tables read.
const picture_work_least = 34_000;
/// The work each byte of a picture's samples read into its rows takes, inflated or as
/// they are.
const unpacked_byte_work = 1;
/// The work each byte Flate reads takes (base/inflate.zig).
const inflated_byte_work = 50;
/// The work each byte another general filter reads takes: LZW, run length, the ASCII ones.
const packed_byte_work = 160;

/// A page's pictures' grays, each made once for all it's drawn alike (`MadeKey`), and the
/// JBIG2 pictures kept from one drawing of the page to the next (picture_kept.zig).
pub const Made = struct {
    grays: std.AutoHashMapUnmanaged(MadeKey, Making) = .empty,
    kept: *Kept,
};

/// What making a picture's grays came to: made; passed over each time it's drawn; or
/// short of the page's memory, as each drawing of it after is too.
const Making = union(enum) { made: Gray, passed_over, short_of_memory };

const MadeKey = struct {
    /// Where its stream's data lies, for as long as the page is drawn.
    data: [*]const u8,
    /// What its grays depend on of the size it's drawn at (`made_for`).
    wanted: u64,
    part: Part,
};

/// What of a picture's data its grays are made of.
const Part = enum {
    picture,
    /// A JPEG 2000's opacity channel (11.6.5.3, `/SMaskInData`): its soft mask.
    opacity,
    /// The samples its colour key leaves out (8.9.6.4): its mask.
    color_key,
};
/// A JPEG is decoded to at most this many times the pixels it's drawn on: twice its
/// drawn width and height, so sampling it down stays smooth, never more than it shows.
const decoded_per_drawn = 4;
const byte_values = raster.byte_values;

/// A picture to draw: an XObject's stream `Do` named, or an inline picture, its data
/// already decrypted with the content stream.
pub const Source = union(enum) { stream: xref.Stream, inline_image: pdf_content.Inline };

/// Draws a picture through `ctm` in `paint`'s clip, one damaged, too large to unpack or past
/// the page's budget passed over. Memory running out goes up.
pub fn draw(
    painter: *Painter,
    made: *Made,
    spaces: *color.Spaces,
    doc: *Document,
    ctm: Matrix,
    paint: *const Paint,
    resources: Dict,
    source: Source,
) Error!void {
    switch (source) {
        .stream => |stream| {
            try draw_image(painter, made, spaces, doc, ctm, paint, resources, stream);
        },
        .inline_image => |inline_image| {
            try draw_inline(painter, doc, ctm, paint, resources, inline_image);
        },
    }
}

/// Draws a picture already decoded to grays, `pixels` `width` by `height`, its first row its
/// top, through `ctm` in `paint`'s clip: an SVG's `<image>`. Memory running out goes up.
pub fn draw_grays(
    painter: *Painter,
    ctm: Matrix,
    paint: *const Paint,
    pixels: []const u8,
    width: u32,
    height: u32,
) error{OutOfMemory}!void {
    assert(width > 0);
    assert(pixels.len == @as(u64, width) * height);
    const gray: Gray = .{ .pixels = pixels, .width = width, .height = height };
    try blit(painter, ctm, paint, gray_info(width, height), gray, null);
}

/// A picture of grays already made, `width` by `height`, a byte each, as they are.
fn gray_info(width: u32, height: u32) Info {
    assert(width > 0);
    assert(height > 0);
    return .{
        .width = width,
        .height = height,
        .samples = .{ .colour = .{ .space = .gray, .bits = 8, .named = true } },
        .inverted = false,
    };
}

/// `draw`, a picture the page's memory can't hold standing as a box of the placeholder's
/// gray where it goes (`placeholder`): its errors have no memory running out.
pub fn draw_or_box(
    painter: *Painter,
    made: *Made,
    spaces: *color.Spaces,
    doc: *Document,
    ctm: Matrix,
    paint: *const Paint,
    resources: Dict,
    source: Source,
) Error!void {
    draw(painter, made, spaces, doc, ctm, paint, resources, source) catch |err| switch (err) {
        error.OutOfMemory => placeholder(painter, ctm, paint),
        error.Malformed, error.Unsupported, error.TooLarge => |damaged| return damaged,
    };
}

/// Draws the picture `Do` named, its stream `stream`, over what's below as its own mask has
/// it (`masking_of`): passed over when its mask is.
fn draw_image(
    painter: *Painter,
    made: *Made,
    spaces: *color.Spaces,
    doc: *Document,
    ctm: Matrix,
    paint: *const Paint,
    resources: Dict,
    stream: xref.Stream,
) Error!void {
    assert(stream.dict.get("Subtype") != null);
    const info = try Info.of(doc, painter.work, spaces, stream.dict, resources);
    const wanted = wanted_of(ctm);
    const gray = try made_gray(painter, made, doc, info, stream, wanted, .picture) orelse return;
    const masked: Masked = .{
        .doc = doc,
        .spaces = spaces,
        .resources = resources,
        .wanted = wanted,
    };
    switch (try masking_of(painter, made, &masked, stream, info)) {
        .none => try blit(painter, ctm, paint, info, gray, null),
        .alpha => |*alpha| try blit(painter, ctm, paint, info, gray, alpha),
        .passed_over => {},
    }
}

/// The grays of the picture in `stream`, made once a page for each size it's wanted at
/// (`Making`): null for one passed over. Memory running out goes up.
fn made_gray(
    painter: *Painter,
    made: *Made,
    doc: *Document,
    info: Info,
    stream: xref.Stream,
    wanted: u64,
    part: Part,
) Error!?Gray {
    assert(wanted > 0);
    const codec = try doc.codec_of(stream.dict);
    if (part == .opacity) assert(codec == .jpx);
    if (part == .color_key) assert(codec == null);
    const data = stream.data.ptr;
    const key: MadeKey = .{ .data = data, .wanted = made_for(info, codec, wanted), .part = part };
    const found = try made.grays.getOrPut(painter.work, key);
    if (!found.found_existing) {
        const until_made: Making = .short_of_memory;
        found.value_ptr.* = until_made;
        const asked: Asked = .{ .wanted = wanted, .part = part };
        const keeping: Keeping = .{ .kept = made.kept, .data = data };
        found.value_ptr.* = try making_of(painter, doc, info, stream, codec, asked, keeping);
    }
    assert(made.grays.count() > 0);
    return switch (found.value_ptr.*) {
        .made => |gray| gray,
        .passed_over => null,
        .short_of_memory => error.OutOfMemory,
    };
}

/// What a picture's grays depend on of the `wanted` it's drawn for: all of it for a codec
/// that decodes to it, the side of its squares (`Unpacking`) for any other.
fn made_for(info: Info, codec: ?pdf_filters.Codec, wanted: u64) u64 {
    assert(wanted > 0);
    if (codec) |scaled| switch (scaled) {
        .dct, .jpx => return wanted,
        .ccitt, .jbig2 => {},
    };
    if (info.width == 0 or info.height == 0) return 0;
    const step = Unpacking.for_wanted(info, wanted).step;
    assert(step >= 1);
    return step;
}

/// What a picture's own mask is read with.
const Masked = struct {
    doc: *Document,
    spaces: *color.Spaces,
    /// Those its picture was named in.
    resources: Dict,
    /// The most grays its picture was made into.
    wanted: u64,
};

/// How much of each of a picture's pixels covers what's below, as its own mask gives it
/// (8.9.6), in grays of the mask's own size read across the picture's unit square.
const Alpha = struct {
    gray: Gray,
    kind: enum {
        /// Its grays are each pixel's share (11.6.5.3).
        soft,
        /// Painted where its gray is 0, and left where it's the most (8.9.6.3).
        stencil,
    },
    /// The gray of a soft mask's `/Matte`: the colour the picture's own were
    /// premultiplied with by its mask (11.6.5.3), taken back out where it's drawn.
    matte: ?f32,

    /// The picture's gray `value` as drawn under its mask, read there over a pixel's
    /// footprint: `at` across and up its unit square, reaching `reach` of it.
    fn applied(alpha: *const Alpha, value: u8, at: [2]f32, reach: [2]f32) Covering {
        const gray = alpha.gray;
        const outside: Covering = .{ .value = value, .share = 0 };
        const columns = columns_at(gray, at[0], reach[0]) orelse return outside;
        const rows = rows_at(gray, at[1], reach[1]) orelse return outside;
        return alpha.covered(value, box_mean.of(gray.pixels, gray.width, columns, rows));
    }

    /// The picture's gray `value` as drawn under its mask where the mask's mean is
    /// `masking`: its matte taken back out, and the share of it that covers what's below.
    fn covered(alpha: *const Alpha, value: u8, masking_gray: u8) Covering {
        const masking = @as(f32, @floatFromInt(masking_gray)) / std.math.maxInt(u8);
        const share: f32 = switch (alpha.kind) {
            .soft => masking,
            .stencil => 1 - masking,
        };
        assert(share >= 0);
        assert(share <= 1);
        const matte = alpha.matte orelse return .{ .value = value, .share = share };
        if (!(share > 0)) return .{ .value = value, .share = 0 };
        // ISO 32000-1, 11.6.5.3
        const unmatted = matte + (@as(f32, @floatFromInt(value)) - matte) / share;
        const most: f32 = std.math.maxInt(u8);
        const whole: u8 = @intFromFloat(@round(std.math.clamp(unmatted, 0, most)));
        return .{ .value = whole, .share = share };
    }
};

/// A picture's gray where it's drawn, and the share of it that covers what's below.
const Covering = struct { value: u8, share: f32 };

/// What a picture's own mask comes to: none, its alpha, or passed over (damaged, too
/// large to unpack, or past the page's budget), its picture with it.
const Masking = union(enum) { none, alpha: Alpha, passed_over };

/// The mask an image XObject's `stream` gives its picture, made as a picture is, the first of:
/// opacity in its data (11.6.5.3), `/SMask`, a colour key (8.9.6.4), an image mask (8.9.6.3).
fn masking_of(
    painter: *Painter,
    made: *Made,
    masked: *const Masked,
    stream: xref.Stream,
    info: Info,
) Error!Masking {
    const dict = stream.dict;
    assert(masked.wanted > 0);
    assert(dict.get("Subtype") != null);
    if (info.samples == .stencil) return .none;
    const doc = masked.doc;
    const work = painter.work;
    if (try opacity_in_data(doc, dict)) |premultiplied| {
        const gray = try made_gray(painter, made, doc, info, stream, masked.wanted, .opacity) orelse
            return .passed_over;
        const black = 0;
        const matte: ?f32 = if (premultiplied) black else null;
        return .{ .alpha = .{ .gray = gray, .kind = .soft, .matte = matte } };
    }
    if (try mask_stream(doc, work, dict, "SMask")) |soft| {
        const soft_info = try Info.of(doc, work, masked.spaces, soft.dict, masked.resources);
        const wanted = masked.wanted;
        const gray = try made_gray(painter, made, doc, soft_info, soft, wanted, .picture) orelse
            return .passed_over;
        const matte = try matte_of(doc, soft.dict, info);
        return .{ .alpha = .{ .gray = gray, .kind = .soft, .matte = matte } };
    }
    if (try doc.deref(dict.get("Mask") orelse .null) == .array) {
        const samples_as_stored = try doc.codec_of(dict) == null;
        if (!samples_as_stored) return .none;
        const wanted = masked.wanted;
        const gray = try made_gray(painter, made, doc, info, stream, wanted, .color_key) orelse
            return .passed_over;
        return .{ .alpha = .{ .gray = gray, .kind = .stencil, .matte = null } };
    }
    const image_mask = try mask_stream(doc, work, dict, "Mask") orelse return .none;
    const mask_info = try Info.of(doc, work, masked.spaces, image_mask.dict, masked.resources);
    if (mask_info.samples != .stencil) return .none;
    const wanted = masked.wanted;
    const gray = try made_gray(painter, made, doc, mask_info, image_mask, wanted, .picture) orelse
        return .passed_over;
    return .{ .alpha = .{ .gray = gray, .kind = .stencil, .matte = null } };
}

/// Whether the opacity a JPEG 2000 picture's own data holds (7.4.9, `/SMaskInData` 1) has its
/// colours premultiplied by it (2): null for none held.
fn opacity_in_data(doc: *Document, dict: Dict) error{OutOfMemory}!?bool {
    const given = try doc.deref(dict.get("SMaskInData") orelse return null);
    const kind = given.number() orelse return null;
    if (kind != 1 and kind != 2) return null;
    if (try doc.codec_of(dict) != .jpx) return null;
    assert(kind >= 1);
    return kind == 2;
}

/// The stream `dict`'s entry `key` names: null for none, for a name (`/None`) or an
/// array (a colour key) in its place, or for a stream that can't be read.
fn mask_stream(
    doc: *Document,
    work: std.mem.Allocator,
    dict: Dict,
    key: []const u8,
) error{OutOfMemory}!?xref.Stream {
    assert(key.len > 0);
    const given = dict.get(key) orelse return null;
    // ISO 32000-1, 7.3.8.1
    if (given != .ref) return null;
    const found = try doc.stream(work, given.ref) orelse return null;
    assert(found.num == given.ref.num);
    return found;
}

/// The gray of a soft mask's `/Matte` (11.6.5.3): a colour in its picture's space, one
/// number a component; null for none, or for one of the wrong count.
fn matte_of(doc: *Document, mask_dict: Dict, info: Info) error{OutOfMemory}!?f32 {
    const given = mask_dict.get("Matte") orelse return null;
    const matte = try doc.deref(given);
    if (matte != .array) return null;
    const colour = switch (info.samples) {
        .stencil => return null,
        .colour => |colour| colour,
    };
    if (matte.array.len != colour.space.components()) return null;
    const gray = color.of(colour.space, matte.array);
    assert(gray <= std.math.maxInt(u8));
    return @floatFromInt(gray);
}

/// An XObject picture's grays made, or passed over: damaged, too large to unpack, or past the
/// page's budget. Memory running out goes up.
fn making_of(
    painter: *Painter,
    doc: *Document,
    info: Info,
    stream: xref.Stream,
    codec: ?pdf_filters.Codec,
    asked: Asked,
    keeping: Keeping,
) Error!Making {
    assert(keeping.data == stream.data.ptr);
    const limit = unpacked_limit(painter) orelse return .passed_over;
    if (codec == null) {
        var reading: pdf_document.Reading = undefined;
        doc.begin_reading(painter.work, stream, limit, &reading) catch |err| {
            try pdf_document.pass_over(err);
            return .passed_over;
        };
        defer reading.end();
        const data: Data = .{ .samples = &reading };
        const gray = switch (asked.part) {
            .picture, .opacity => try gray_of(painter, doc, info, data, asked, keeping),
            .color_key => try key_gray(painter, doc, info, stream.dict, &reading, asked),
        } orelse return .passed_over;
        return .{ .made = gray };
    }
    const unpacked = doc.decoded(painter.work, stream, limit) catch |err| {
        try pdf_document.pass_over(err);
        return .passed_over;
    };
    assert(unpacked.undecoded == codec);
    assert(asked.part != .color_key);
    const data: Data = .{ .coded = unpacked };
    const gray = try gray_of(painter, doc, info, data, asked, keeping) orelse
        return .passed_over;
    return .{ .made = gray };
}

/// What a picture's grays are made of: a codec's data, for its decoder, or samples read
/// a row at a time.
const Data = union(enum) { coded: pdf_document.Decoded, samples: *pdf_document.Reading };

/// Draws an inline picture, its data already decrypted with the content stream. Its spaces
/// are kept for it alone, as the next operators are read into the room its dictionary is in.
fn draw_inline(
    painter: *Painter,
    doc: *Document,
    ctm: Matrix,
    paint: *const Paint,
    resources: Dict,
    inline_image: pdf_content.Inline,
) Error!void {
    var own_spaces: color.Spaces = .empty;
    const info = try Info.of(doc, painter.work, &own_spaces, inline_image.dict, resources);
    const limit = unpacked_limit(painter) orelse return;
    const data = inline_image.data;
    const unpacked = doc.unfiltered(painter.work, inline_image.dict, data, limit) catch |err| {
        try pdf_document.pass_over(err);
        return;
    };
    const asked: Asked = .{ .wanted = wanted_of(ctm), .part = .picture };
    var none: Kept = .none;
    const keeping: Keeping = .{ .kept = &none, .data = data.ptr };
    var reading: pdf_document.Reading = undefined;
    const given: Data = if (unpacked.undecoded == null) samples: {
        reading = .of_decoded(unpacked);
        break :samples .{ .samples = &reading };
    } else .{ .coded = unpacked };
    const gray = try gray_of(painter, doc, info, given, asked, keeping) orelse return;
    try blit(painter, ctm, paint, info, gray, null);
}

/// The most grays a picture drawn by `ctm` is made into when its codec can make fewer
/// (a JPEG's): a few for each pixel it covers, so sampling it down stays smooth.
fn wanted_of(ctm: Matrix) u64 {
    const wanted = @min(image_pixels_max, drawn_pixels(ctm) * decoded_per_drawn);
    assert(wanted > 0);
    assert(wanted <= image_pixels_max);
    return wanted;
}

/// The most a picture's samples may unpack to on this page, in its memory and in what's left
/// of its budget: null when the page's time is spent.
fn unpacked_limit(painter: *const Painter) ?u32 {
    const bytes_paid = painter.budget.left / unpacked_byte_work;
    const limit: u32 = @intCast(@min(unpacked_bytes_max, bytes_paid));
    assert(limit <= unpacked_bytes_max);
    return if (limit > 0) limit else null;
}

/// What a picture's samples are (8.9.5 and 8.9.6.2): a stencil mask's, or colours'.
const Samples = union(enum) {
    /// A stencil mask: a bit a sample, painted in the fill colour where it's 0.
    stencil,
    colour: Colour,
};

/// Colour samples: each pixel's components in `space`, `bits` deep each, and whether
/// the dictionary named the space, as a JPEG 2000 needn't (7.4.9).
const Colour = struct { space: color.Space, bits: u32, named: bool };

/// The most bits a sample may have (8.9.5.1).
const bits_max = pdf_filters.sample_bits_max;

/// What the dictionary says of the samples, full keys or an inline picture's short ones.
const Info = struct {
    width: u32,
    height: u32,
    samples: Samples,
    /// `/Decode [1 0 ...]`: each component read the other way round (8.9.5.2), an
    /// index from the last, a JPEG's samples as stored as much as any.
    inverted: bool,

    fn of(
        doc: *Document,
        work: std.mem.Allocator,
        spaces: *color.Spaces,
        dict: Dict,
        resources: Dict,
    ) Error!Info {
        const width = (try doc.deref(inline_keys.entry(dict, "Width", "W"))).number() orelse 0;
        const height = (try doc.deref(inline_keys.entry(dict, "Height", "H"))).number() orelse 0;
        const mask = (try doc.deref(inline_keys.entry(dict, "ImageMask", "IM")));
        const decode = try doc.deref(inline_keys.entry(dict, "Decode", "D"));
        const inverted = decode == .array and decode.array.len >= 2 and
            (decode.array[0].number() orelse 0) > (decode.array[1].number() orelse 1);
        const stencil = mask == .boolean and mask.boolean;
        const read: Samples = if (stencil)
            .stencil
        else
            .{ .colour = try colour_of(doc, work, spaces, dict, resources) };
        const info: Info = .{
            .width = if (width >= 1 and width <= side_max) @intFromFloat(width) else 0,
            .height = if (height >= 1 and height <= side_max) @intFromFloat(height) else 0,
            .samples = read,
            .inverted = inverted,
        };
        assert(info.width <= side_max);
        assert(info.height <= side_max);
        return info;
    }

    /// Bits a component: a stencil's one.
    fn bits(info: Info) u32 {
        const count = switch (info.samples) {
            .stencil => 1,
            .colour => |colour| colour.bits,
        };
        assert(count >= 1);
        assert(count <= bits_max);
        return count;
    }

    /// Components a pixel: a stencil's one.
    fn components(info: Info) u32 {
        return switch (info.samples) {
            .stencil => 1,
            .colour => |colour| colour.space.components(),
        };
    }
};

/// A colour picture's space and depth, as its dictionary gives them.
fn colour_of(
    doc: *Document,
    work: std.mem.Allocator,
    spaces: *color.Spaces,
    dict: Dict,
    resources: Dict,
) Error!Colour {
    const bits_given = try doc.deref(inline_keys.entry(dict, "BitsPerComponent", "BPC"));
    const bits = bits_given.number() orelse 8;
    const named = try doc.deref(inline_keys.entry(dict, "ColorSpace", "CS"));
    const space: color.Space = if (named == .name)
        try color.named(doc, work, spaces, resources, named)
    else
        try color.space_of(doc, work, spaces, named);
    const colour: Colour = .{
        .space = space,
        .bits = if (bits >= 1 and bits <= bits_max) @intFromFloat(bits) else 8,
        .named = named != .null,
    };
    assert(colour.bits >= 1);
    assert(colour.bits <= bits_max);
    return colour;
}

/// The picture's grays, each byte read and each gray made work the page's budget pays: null
/// for one that can't be decoded, short of data, or past the budget.
fn gray_of(
    painter: *Painter,
    doc: *Document,
    info: Info,
    data: Data,
    asked: Asked,
    keeping: Keeping,
) error{OutOfMemory}!?Gray {
    assert(info.bits() >= 1);
    assert(info.components() >= 1);
    if (info.width == 0 or info.height == 0) return null;
    const samples_bytes = row_bytes_of(info) * info.height;
    const read_work = switch (data) {
        .coded => |unpacked| unpacked.bytes.len + packed_work(unpacked.packed_data),
        .samples => |reading| samples_bytes * unpacked_byte_work +
            packed_work(reading.packed_data),
    };
    const cost = picture_work_least + read_work;
    if (!painter.budget.spend(cost)) return null;
    const gray: Gray = switch (data) {
        .coded => |unpacked| switch (unpacked.undecoded.?) {
            .dct => try decoded(painter, info, .dct, unpacked.bytes, asked) orelse return null,
            .jpx => try decoded(painter, info, .jpx, unpacked.bytes, asked) orelse return null,
            .ccitt => try ccitt_gray(painter, info, unpacked, asked) orelse return null,
            .jbig2 => try jbig2_gray(painter, doc, info, unpacked, asked, keeping) orelse
                return null,
        },
        .samples => |reading| try samples(painter, info, reading, asked, .grays) orelse
            return null,
    };
    if (asked.part == .opacity) assert(data.coded.undecoded == .jpx);
    assert(gray.pixels.len == @as(u64, gray.width) * gray.height);
    return gray;
}

/// The work a picture's general filters take reading their input, each filter its own:
/// Flate's (`inflated_byte_work`) or another's (`packed_byte_work`) for each byte.
fn packed_work(packed_data: pdf_document.Packed) u64 {
    var work: u64 = 0;
    inline for (comptime std.enums.values(pdf_filters.Filter)) |filter| {
        const bytes = packed_data.bytes.get(filter);
        const byte_work = switch (filter) {
            .flate => inflated_byte_work,
            .lzw, .ascii_hex, .ascii85, .run_length => packed_byte_work,
            .dct, .jpx, .ccitt, .jbig2 => 0,
        };
        if (byte_work == 0) assert(bytes == 0);
        work += bytes * byte_work;
    }
    assert(work >= packed_data.bytes.get(.flate));
    return work;
}

/// A CCITT picture's grays (7.4.6), its rows decoded one at a time (pdf/ccitt.zig): null past
/// the page's budget, or for a colour space or a `/Columns` it can't have.
fn ccitt_gray(
    painter: *Painter,
    info: Info,
    unpacked: pdf_document.Decoded,
    asked: Asked,
) error{OutOfMemory}!?Gray {
    assert(unpacked.undecoded == .ccitt);
    assert(info.width > 0);
    const params = ccitt.Params.of(unpacked.codec_params) orelse return null;
    const ink = ink_of(info, params.black_is_1) orelse return null;
    const unpacking: Unpacking = .for_wanted(info, asked.wanted);
    const out = try grays_begun(painter, unpacking) orelse return null;
    const work = painter.work;
    var decoder: ccitt.Decoder = try .init(work, unpacked.bytes, params);
    defer decoder.deinit(work);
    var rows: CcittRows = .{ .decoder = &decoder };
    const reach = @min(info.width, params.columns);
    const bilevel: Bilevel = .{ .info = info, .reach = reach, .ink = ink, .unpacking = unpacking };
    return bilevel_made(painter, &bilevel, &rows, out);
}

/// Room for a bilevel picture's grays, a square of samples each as `unpacking` has them, their
/// making charged: null once the page's time is spent.
fn grays_begun(painter: *Painter, unpacking: Unpacking) error{OutOfMemory}!?[]u8 {
    const count = unpacking.count();
    assert(count > 0);
    assert(count <= grays_max);
    if (!painter.budget.spend(count * gray_work)) return null;
    return try painter.work.alloc(u8, @intCast(count));
}

/// The bilevel picture whose rows `rows` gives, made in `out`, its grays' room: null, the
/// room given back, once the page's time runs out.
fn bilevel_made(
    painter: *Painter,
    bilevel: *const Bilevel,
    rows: anytype,
    out: []u8,
) error{OutOfMemory}!?Gray {
    const unpacking = bilevel.unpacking;
    assert(out.len == unpacking.count());
    if (!try bilevel_grays(painter, bilevel, rows, out)) {
        painter.work.free(out);
        return null;
    }
    assert(out.len <= grays_max);
    return .{ .pixels = out, .width = unpacking.width, .height = unpacking.height };
}

/// A CCITT picture's rows, decoded one at a time, each with the work its codes
/// took.
const CcittRows = struct {
    decoder: *ccitt.Decoder,

    fn next(rows: *CcittRows) Row {
        const codes_before = rows.decoder.codes;
        const changes = rows.decoder.next();
        const codes = rows.decoder.codes - codes_before;
        assert(codes <= rows.decoder.codes);
        return .{ .changes = changes, .work = codes * ccitt_code_work };
    }
};

/// The work each code a CCITT picture's rows are read by takes, as does each row begun.
const ccitt_code_work = 200;
/// The work each changing element of a row of bits takes found (`changes_of`).
const change_work = 32;
/// The work each square of its grays a bilevel picture's row's black run reaches takes.
const bilevel_square_work = 6;

/// A JBIG2 picture's grays (7.4.7), a black pixel a sample of 0 as the filter gives it: null
/// for one that can't be decoded, past the page's budget, or of a space it can't have.
fn jbig2_gray(
    painter: *Painter,
    doc: *Document,
    info: Info,
    unpacked: pdf_document.Decoded,
    asked: Asked,
    keeping: Keeping,
) error{OutOfMemory}!?Gray {
    assert(unpacked.undecoded == .jbig2);
    assert(info.width > 0);
    const ink = ink_of(info, false) orelse return null;
    var memory: jbig2.Memory = .init(painter.work, unpacked_bytes_max);
    defer memory.deinit();
    const page = try jbig2_page(painter, doc, &memory, unpacked, keeping) orelse return null;
    const unpacking: Unpacking = .for_wanted(info, asked.wanted);
    const out = try grays_begun(painter, unpacking) orelse return null;
    const changes = try painter.work.alloc(u32, page.width + 1);
    defer painter.work.free(changes);
    var rows: Jbig2Rows = .{ .page = &page, .changes = changes };
    const reach = @min(info.width, page.width);
    const bilevel: Bilevel = .{ .info = info, .reach = reach, .ink = ink, .unpacking = unpacking };
    return bilevel_made(painter, &bilevel, &rows, out);
}

/// A JBIG2 picture's page, kept from a drawing before (`keeping`) or decoded in `memory` and
/// kept, charged the same either way: null for one that can't be decoded.
fn jbig2_page(
    painter: *Painter,
    doc: *Document,
    memory: *jbig2.Memory,
    unpacked: pdf_document.Decoded,
    keeping: Keeping,
) error{OutOfMemory}!?jbig2.Page {
    const pieces_left = painter.budget.left / jbig2.Work.piece_work;
    const kept = keeping.kept.get(keeping.data);
    if (kept) |entry| {
        const decoded_whole_here = entry.pieces <= pieces_left;
        if (decoded_whole_here) {
            const done = entry.pieces * jbig2.Work.piece_work;
            spend_lent(painter.budget, .{ .done = done, .overspent = false });
            return entry.page;
        }
    }
    const globals = jbig2_globals(painter, doc, unpacked.codec_params) catch |err| {
        try pdf_document.pass_over(err);
        return null;
    };
    var work: jbig2.Work = .{ .left = pieces_left };
    const decoded_page = try jbig2.decode(memory, globals, unpacked.bytes, &work);
    const done = work.done * jbig2.Work.piece_work;
    spend_lent(painter.budget, .{ .done = done, .overspent = work.spent });
    const page = decoded_page orelse return null;
    if (!work.spent and kept == null) keeping.kept.put(keeping.data, &page, work.done);
    return page;
}

/// What a decoder did of the work lent to it, and whether it asked for more than that.
const Lent = struct { done: u64, overspent: bool };

/// Takes from `budget` what a decoder did, lent no more than was left: overspent once the
/// decoder was.
fn spend_lent(budget: *Budget, lent: Lent) void {
    assert(lent.done <= budget.left);
    const paid = budget.spend(lent.done);
    assert(paid);
    if (lent.overspent) budget.overspend();
}

/// A JBIG2 picture's global segments (7.4.7, table 12): its `/JBIG2Globals` stream's
/// data, that stream's own filters undone; none when its `/DecodeParms` names none.
fn jbig2_globals(painter: *Painter, doc: *Document, codec_params: ?Object) Error![]const u8 {
    const params = codec_params orelse return &.{};
    if (params != .dict) return &.{};
    const given = params.dict.get("JBIG2Globals") orelse return &.{};
    // ISO 32000-1, 7.3.8.1
    if (given != .ref) return error.Malformed;
    const stream = try doc.stream(painter.work, given.ref) orelse return error.Malformed;
    const limit = unpacked_limit(painter) orelse return error.TooLarge;
    const decoded_globals = try doc.decoded(painter.work, stream, limit);
    if (decoded_globals.undecoded != null) return error.Unsupported;
    assert(decoded_globals.bytes.len <= @max(limit, stream.data.len));
    return decoded_globals.bytes;
}

/// A decoded JBIG2 page's rows, one at a time, each read into its changing elements:
/// each byte read and each changing element found work the page's budget pays.
const Jbig2Rows = struct {
    page: *const jbig2.Page,
    /// Room for a row's changing elements: one for each pixel at most.
    changes: []u32,
    y: u32 = 0,

    fn next(rows: *Jbig2Rows) Row {
        const page = rows.page;
        if (rows.y == page.height) return .{ .changes = null, .work = 0 };
        const count = changes_of(page.row(rows.y), page.width, rows.changes);
        rows.y += 1;
        return .{
            .changes = rows.changes[0..count],
            .work = page.stride * unpacked_byte_work + count * change_work,
        };
    }
};

/// The changing elements of a row of `width` bits, the first pixel the highest bit of its
/// byte, 1 black, into `out`: their count. Bytes of one colour are passed a word at a time.
fn changes_of(row: []const u8, width: u32, out: []u32) u32 {
    assert(out.len >= @as(u64, width));
    assert(@as(u64, row.len) * 8 >= width);
    const bytes_count = div_ceil(u32, width, 8);
    var count: u32 = 0;
    var x: u32 = 0;
    assert(width < std.math.maxInt(u32) / 2);
    const runs_and_changes_most = 2 * width;
    for (0..runs_and_changes_most + 1) |_| {
        if (x >= width) break;
        const same: u8 = if (count % 2 == 1) 0xff else 0;
        const differing = (row[x / 8] ^ same) & (@as(u8, 0xff) >> @intCast(x % 8));
        if (differing == 0) {
            const same_word: u32 = @as(u32, same) * 0x0101_0101;
            var next = x / 8 + 1;
            while (next + 4 <= bytes_count) : (next += 4) {
                if (std.mem.readInt(u32, row[next..][0..4], .big) != same_word) break;
            }
            x = next * 8;
            continue;
        }
        x = x / 8 * 8 + @clz(differing);
        if (x >= width) break;
        out[count] = x;
        count += 1;
    } else unreachable;
    assert(count <= width);
    return count;
}

/// A bilevel picture's row as its changing elements, the first to black, as pdf/ccitt.zig
/// gives them (null past its last row), and the work making it took.
const Row = struct { changes: ?[]const u32, work: u64 };

/// What a bilevel picture's grays are made of its rows by: its size, how far its rows
/// reach (white past it), the grays its pixels are, and the squares each gray is.
const Bilevel = struct { info: Info, reach: u32, ink: Ink, unpacking: Unpacking };

/// `out`, the grays `bilevel.unpacking` makes of the rows `rows` gives (`CcittRows`,
/// `Jbig2Rows`, `RawBits`), those past its last white: false when the page's time runs out.
fn bilevel_grays(
    painter: *Painter,
    bilevel: *const Bilevel,
    rows: anytype,
    out: []u8,
) error{OutOfMemory}!bool {
    const unpacking = bilevel.unpacking;
    const info = bilevel.info;
    assert(out.len == unpacking.count());
    const work = painter.work;
    const blacks = try work.alloc(u64, unpacking.width);
    defer work.free(blacks);
    const step = unpacking.step;
    var ended = false;
    for (0..unpacking.height) |square_y| {
        @memset(blacks, 0);
        const top: u32 = @intCast(square_y * step);
        const rows_count = @min(step, info.height - top);
        for (0..rows_count) |_| {
            if (ended) break;
            const row = rows.next();
            const changes = row.changes orelse &.{};
            const reached = add_blacks(blacks, changes, bilevel.reach, step);
            const cost = row.work + reached * bilevel_square_work;
            if (!painter.budget.spend(cost)) return false;
            ended = row.changes == null;
        }
        const line = out[square_y * unpacking.width ..][0..unpacking.width];
        squares_gray(line, blacks, info.width, step, rows_count, bilevel.ink);
    }
    return true;
}

/// One row's black runs, cut at `reach`, added to the squares of `step` samples a side they
/// fall in: the squares the runs reach, counted.
fn add_blacks(blacks: []u64, changes: []const u32, reach: u32, step: u32) u64 {
    assert(step > 0);
    assert(reach <= @as(u64, blacks.len) * step);
    var reached: u64 = 0;
    var index: u32 = 0;
    while (index < changes.len) : (index += 2) {
        const first = changes[index];
        const end = if (index + 1 < changes.len) @min(reach, changes[index + 1]) else reach;
        if (first >= end) break;
        const first_square = first / step;
        const last_square = (end - 1) / step;
        if (first_square == last_square) {
            blacks[first_square] += end - first;
        } else {
            blacks[first_square] += (first_square + 1) * step - first;
            for (blacks[first_square + 1 .. last_square]) |*black| black.* += step;
            blacks[last_square] += end - last_square * step;
        }
        reached += last_square - first_square + 1;
    }
    assert(reached <= changes.len + blacks.len);
    return reached;
}

/// A row of squares' grays: each of `rows` rows and `step` columns (fewer at the
/// picture's right edge), the mean of its samples, `blacks` of them black.
fn squares_gray(
    line: []u8,
    blacks: []const u64,
    width: u32,
    step: u32,
    rows: u32,
    ink: Ink,
) void {
    assert(line.len == blacks.len);
    assert(rows > 0);
    for (line, blacks, 0..) |*gray, black, square| {
        const all_white = black == 0;
        if (all_white) {
            gray.* = ink.white;
            continue;
        }
        const across = @min(step, width - @as(u32, @intCast(square)) * step);
        gray.* = ink.mean(black, @as(u64, across) * rows);
    }
}

/// The grays a bilevel picture's white and black pixels are drawn in.
const Ink = struct {
    white: u8,
    black: u8,

    /// The mean of `samples` pixels, `black` of them black, rounded to a gray as every
    /// box mean is (gfx/box_mean.zig `mean`): a square's samples are each whole.
    fn mean(ink: Ink, black: u64, samples_count: u64) u8 {
        assert(samples_count > 0);
        assert(black <= samples_count);
        const white = samples_count - black;
        const sum = @as(u64, ink.white) * white + @as(u64, ink.black) * black;
        return box_mean.mean(sum, samples_count);
    }
};

/// The grays a bilevel picture's pixels are drawn in, black the sample `black_is_1` says and
/// each read as any picture's sample of a bit is: null for more components than one.
fn ink_of(info: Info, black_is_1: bool) ?Ink {
    if (info.components() != 1) return null;
    const read: Samples = switch (info.samples) {
        .stencil => .stencil,
        .colour => |colour| .{
            .colour = .{ .space = colour.space, .bits = 1, .named = colour.named },
        },
    };
    const both: Info = .{ .width = 2, .height = 1, .samples = read, .inverted = info.inverted };
    const zero_then_one = [1]u8{0b0100_0000};
    var grays: [2]u8 = undefined;
    any_samples(&grays, both, &zero_then_one, &spans_of(both));
    const black = @intFromBool(black_is_1);
    return .{ .white = grays[1 - black], .black = grays[black] };
}

/// A decoder's gray of a stencil mask: painted (0) where its sample is black, else left
/// (255). The decoder read it as `/Decode` says, as it reads every picture's samples.
fn stencil_of_gray(pixels: []u8) void {
    assert(pixels.len > 0);
    const half = byte_values / 2;
    for (pixels) |*pixel| pixel.* = if (pixel.* < half) 0 else std.math.maxInt(u8);
    assert(pixels[0] == 0 or pixels[0] == std.math.maxInt(u8));
}

/// The pixels a picture placed by `ctm` covers, its unit square's area on the page: the most
/// a picture may have for more than those, and for an area that's no number.
fn drawn_pixels(ctm: Matrix) u64 {
    const area = ctm.area();
    if (!(area < @as(f32, @floatFromInt(image_pixels_max)))) return image_pixels_max;
    const pixels: u64 = @intFromFloat(@ceil(area));
    assert(pixels <= image_pixels_max);
    return @max(1, pixels);
}

/// Where a JBIG2 picture decoded whole is kept from drawing to drawing, and where its data
/// lies, which it's kept by.
const Keeping = struct { kept: *Kept, data: [*]const u8 };

/// What a picture's grays are asked for: the most there may be, as `wanted_of` has it,
/// and what of its data they're made of.
const Asked = struct { wanted: u64, part: Part };

/// The JPEG or JPEG 2000 picture in `bytes`, its samples as a PDF stores them (8.9.5.2),
/// decoded to no more than `asked`'s grays: null for one damaged or past the page's budget.
fn decoded(
    painter: *Painter,
    info: Info,
    codec: ScaledCodec,
    bytes: []const u8,
    asked: Asked,
) error{OutOfMemory}!?Gray {
    assert(asked.wanted > 0);
    if (asked.part == .opacity) assert(codec == .jpx);
    const made_work: u64 = switch (codec) {
        .dct => gray_work + jpeg_gray_work,
        .jpx => gray_work,
    };
    const most = @min(asked.wanted, painter.budget.left / made_work);
    if (most == 0) return null;
    // ISO 32000-1, 8.9.5.2, table 89
    const decode_applies = codec == .dct or info.samples == .stencil;
    const colour: ColourReading = if (info.inverted and decode_applies) .inverted else .raw;
    const lent = painter.budget.left -| placing_work(asked.wanted);
    var decoding: Budget = .{ .left = lent };
    const made_or = switch (codec) {
        .dct => image.decode_gray_from(painter.work, painter.decoders, .{
            .bytes = bytes,
            .colour = colour,
        }, most),
        .jpx => image.decode_jpx_gray(painter.work, painter.decoders, bytes, .{
            .colour = colour,
            .components = components_of(info, asked.part),
            .budget = &decoding,
        }, most),
    };
    assert(decoding.left <= lent);
    spend_lent(painter.budget, .{ .done = lent - decoding.left, .overspent = decoding.spent });
    const made = made_or catch |err| switch (err) {
        error.Undecodable => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    assert(made.pixels.len == @as(u64, made.width) * made.height);
    assert(made.pixels.len <= most);
    if (!painter.budget.spend(made.pixels.len * made_work)) return null;
    switch (info.samples) {
        .stencil => stencil_of_gray(made.pixels),
        .colour => {},
    }
    return .{ .pixels = made.pixels, .width = made.width, .height = made.height };
}

/// The codecs that decode a picture to about the size it's drawn at.
const ScaledCodec = enum { dct, jpx };

/// The work making a picture's grays, `wanted` at most, and placing them upright on the
/// pixels it's drawn on takes.
fn placing_work(wanted: u64) u64 {
    assert(wanted > 0);
    const drawn = div_ceil(u64, wanted, decoded_per_drawn);
    const footprint_side_most = 3;
    const footprint_reads = footprint_side_most * footprint_side_most;
    const per_pixel = upright_pixel_work + footprint_reads * footprint_sample_work;
    const work = wanted * gray_work + drawn * per_pixel;
    assert(work >= wanted);
    return work;
}

/// What a JPEG 2000's components are taken as (7.4.9): its opacity alone, a space its
/// dictionary names that it may have, or what the file's own colour says.
fn components_of(info: Info, part: Part) jpx.Components {
    if (part == .opacity) return .opacity;
    const colour = switch (info.samples) {
        .stencil => return .own,
        .colour => |colour| colour,
    };
    if (!colour.named) return .own;
    const components: jpx.Components = switch (colour.space) {
        .gray => .gray,
        .rgb => .rgb,
        .cmyk => .cmyk,
        .indexed => |table| .{ .indexed = table },
        .lab, .tint, .inks, .pattern => .own,
    };
    assert(colour.named);
    return components;
}

/// How a picture's samples are made grays: in squares of `step` samples a side, `width` by
/// `height` of them, each gray the mean of the samples it stands for.
const Unpacking = struct {
    step: u32,
    width: u32,
    height: u32,

    /// The squares `step` samples a side make of `info`'s samples.
    fn at(info: Info, step: u32) Unpacking {
        assert(info.width > 0);
        assert(info.height > 0);
        assert(step >= 1);
        return .{
            .step = step,
            .width = div_ceil(u32, info.width, step),
            .height = div_ceil(u32, info.height, step),
        };
    }

    /// The squares' count: never more as the step grows, as each side's never is, so
    /// the step that gives a count is found by halving (`of`, `for_wanted`).
    fn count(unpacking: Unpacking) u64 {
        return @as(u64, unpacking.width) * unpacking.height;
    }

    /// The fewest steps that make `info`'s samples no more than `most` grays.
    fn of(info: Info, most: u64) Unpacking {
        assert(most > 0);
        var fewest: u32 = 1;
        var most_steps: u32 = @max(info.width, info.height);
        assert(Unpacking.at(info, most_steps).count() <= most);
        for (0..search_turns_max) |_| {
            if (fewest == most_steps) break;
            const middle = fewest + (most_steps - fewest) / 2;
            if (Unpacking.at(info, middle).count() <= most) {
                most_steps = middle;
            } else {
                fewest = middle + 1;
            }
        } else unreachable;
        const unpacking: Unpacking = .at(info, fewest);
        assert(unpacking.count() <= most);
        assert(fewest == 1 or Unpacking.at(info, fewest - 1).count() > most);
        return unpacking;
    }

    /// The squares a picture drawn for `wanted` grays is made of, whatever the page has left
    /// to spend: the largest that leave as many, within `grays_max` and `step_max`.
    fn for_wanted(info: Info, wanted: u64) Unpacking {
        assert(wanted > 0);
        const least = Unpacking.of(info, grays_max).step;
        var most_found: u32 = least;
        var most_steps: u32 = @min(@max(info.width, info.height), step_max);
        assert(least <= most_steps);
        for (0..search_turns_max) |_| {
            if (most_found == most_steps) break;
            const middle = most_steps - (most_steps - most_found) / 2;
            if (Unpacking.at(info, middle).count() >= wanted) {
                most_found = middle;
            } else {
                most_steps = middle - 1;
            }
        } else unreachable;
        const unpacking: Unpacking = .at(info, most_found);
        assert(unpacking.count() <= grays_max);
        assert(most_found == least or unpacking.count() >= wanted);
        assert(unpacking.step <= step_max);
        return unpacking;
    }

    /// The turns a search of steps takes at most: a step is a u32, its range halved each.
    const search_turns_max = @bitSizeOf(u32) + 1;
};

/// The raw samples' grays, or their colour key's, read a row at a time from `reading`, as few
/// as `asked` wants: null for data damaged or short, too long a row, or past the budget.
fn samples(
    painter: *Painter,
    info: Info,
    reading: *pdf_document.Reading,
    asked: Asked,
    sampled: Sampled,
) error{OutOfMemory}!?Gray {
    assert(info.width > 0);
    assert(info.height > 0);
    const row_bytes = row_bytes_of(info);
    if (row_bytes > unpacked_bytes_max) return null;
    const unpacking: Unpacking = .for_wanted(info, asked.wanted);
    const count = unpacking.count();
    if (!painter.budget.spend(count * gray_work)) return null;
    const row = try painter.work.alloc(u8, @intCast(row_bytes));
    defer painter.work.free(row);
    var rows: SampleRows = .{ .reading = reading, .row = row };
    const out = try painter.work.alloc(u8, @intCast(count));
    const made = switch (sampled) {
        .grays => if (info.components() == 1 and info.bits() == 1)
            try raw_bilevel(painter, info, unpacking, &rows, out)
        else
            try raw_squares(painter, info, unpacking, &rows, out, sampled),
        .keyed => try raw_squares(painter, info, unpacking, &rows, out, sampled),
    };
    if (!made or rows.short) {
        painter.work.free(out);
        if (rows.out_of_memory) return error.OutOfMemory;
        return null;
    }
    assert(out.len == count);
    return .{ .pixels = out, .width = unpacking.width, .height = unpacking.height };
}

/// What a picture's samples are made: its grays, or its colour key's (8.9.6.4), the most
/// where every component is within its range as stored, else 0.
const Sampled = union(enum) { grays, keyed: [color.components_max][2]f64 };

/// A picture's rows of samples read one at a time from its data: short once a row
/// doesn't come whole, as damaged or cut-short data ends, and no picture is drawn of it.
const SampleRows = struct {
    reading: *pdf_document.Reading,
    row: []u8,
    short: bool = false,
    /// Memory running out as a row was read, which goes up once the picture's let go.
    out_of_memory: bool = false,

    /// The next row, whole: null once the data doesn't hold it.
    fn next_row(rows: *SampleRows) ?[]const u8 {
        assert(rows.row.len > 0);
        if (rows.short) return null;
        const filled = rows.reading.read(rows.row) catch |err| {
            rows.out_of_memory = err == error.OutOfMemory;
            rows.short = true;
            return null;
        };
        assert(filled <= rows.row.len);
        rows.short = filled < rows.row.len;
        return if (rows.short) null else rows.row;
    }
};

/// A picture of one component a bit deep made grays as a bilevel one's are, a 1 its black:
/// false past the page's time. A row its data doesn't hold leaves `rows` short.
fn raw_bilevel(
    painter: *Painter,
    info: Info,
    unpacking: Unpacking,
    rows: *SampleRows,
    out: []u8,
) error{OutOfMemory}!bool {
    assert(info.bits() == 1);
    assert(info.components() == 1);
    const ink = ink_of(info, true).?;
    const changes = try painter.work.alloc(u32, info.width + 1);
    defer painter.work.free(changes);
    var bits: RawBits = .{ .rows = rows, .width = info.width, .changes = changes };
    const bilevel: Bilevel = .{
        .info = info,
        .reach = info.width,
        .ink = ink,
        .unpacking = unpacking,
    };
    return bilevel_grays(painter, &bilevel, &bits, out);
}

/// A bilevel picture's raw rows, one at a time, each read into its changing elements, whose
/// finding is its work: its bytes are charged with the picture's data (`gray_of`).
const RawBits = struct {
    rows: *SampleRows,
    width: u32,
    changes: []u32,

    fn next(bits: *RawBits) Row {
        const row = bits.rows.next_row() orelse return .{ .changes = null, .work = 0 };
        const count = changes_of(row, bits.width, bits.changes);
        return .{ .changes = bits.changes[0..count], .work = count * change_work };
    }
};

/// Samples of any depth and space made grays (`RowGrays`), each the mean of its square: false
/// past the page's time. A row its data doesn't hold leaves `rows` short.
fn raw_squares(
    painter: *Painter,
    info: Info,
    unpacking: Unpacking,
    rows: *SampleRows,
    out: []u8,
    sampled: Sampled,
) error{OutOfMemory}!bool {
    assert(out.len == unpacking.count());
    assert(unpacking.step >= 1);
    const work = painter.work;
    const read = reading_of(info.samples, info.bits() == 8);
    const each_work = pixel_work + info.components() * component_work;
    const making: u64 = switch (sampled) {
        .grays => switch (read) {
            .table, .rgb => byte_pixel_work,
            .each => |space| each_work + color.work_of(space),
        },
        .keyed => each_work,
    };
    const grays = try work.alloc(u8, info.width);
    defer work.free(grays);
    const sums = try work.alloc(u64, unpacking.width);
    defer work.free(sums);
    const making_row: RowGrays = .of(info, read, sampled);
    const step = unpacking.step;
    for (0..unpacking.height) |square_y| {
        @memset(sums, 0);
        const top: u32 = @intCast(square_y * step);
        const rows_count = @min(step, info.height - top);
        for (0..rows_count) |_| {
            if (!painter.budget.spend(@as(u64, info.width) * making)) return false;
            const row = rows.next_row() orelse return true;
            making_row.made(grays, row);
            add_squares(sums, grays, step);
        }
        const line = out[square_y * unpacking.width ..][0..unpacking.width];
        for (line, sums, 0..) |*mean, sum, square| {
            const across = @min(step, info.width - @as(u32, @intCast(square)) * step);
            mean.* = box_mean.mean(sum, @as(u64, across) * rows_count);
        }
    }
    return true;
}

/// A row's grays added to their squares' sums, `step` across each, the last's as many as are
/// left: a run at a time in 32 bits, an instruction a pixel on the device where 64 take two.
fn add_squares(sums: []u64, grays: []const u8, step: u32) void {
    assert(step >= 1);
    assert(sums.len == div_ceil(u64, grays.len, step));
    assert(step <= step_max);
    const count: u32 = @intCast(grays.len);
    var from: u32 = 0;
    for (sums) |*sum| {
        const to = @min(from + step, count);
        var run: u32 = 0;
        for (grays[from..to]) |gray| run += gray;
        sum.* += run;
        from = to;
    }
    assert(from == count);
}

/// How a picture's rows of samples are made grays, a gray a pixel: through a table, as
/// RGB bytes, or each component read (`Reading`); or its colour key's (`Sampled`).
const RowGrays = struct {
    info: Info,
    read: Reading,
    sampled: Sampled,
    spans: [color.components_max][2]f64,
    /// The bits each byte sample is flipped by, all of them where `/Decode [1 0]` makes a
    /// byte the most less itself (8.9.5.2).
    flip: u8,
    /// Each byte's gray, for a table's reading, read through `flip`.
    table: [byte_values]u8,

    fn of(info: Info, read: Reading, sampled: Sampled) RowGrays {
        const flip: u8 = if (info.inverted) std.math.maxInt(u8) else 0;
        const making: RowGrays = .{
            .info = info,
            .read = read,
            .sampled = sampled,
            .spans = spans_of(info),
            .flip = flip,
            .table = switch (read) {
                .table => |space| byte_table(space, flip),
                .rgb, .each => undefined,
            },
        };
        assert(making.info.width > 0);
        if (read == .table) assert(info.components() == 1);
        return making;
    }

    fn made(making: *const RowGrays, grays: []u8, row: []const u8) void {
        assert(grays.len == making.info.width);
        assert(row.len == row_bytes_of(making.info));
        const per = making.info.components();
        switch (making.sampled) {
            .grays => {},
            .keyed => |*ranges| return keyed_samples(grays, making.info, row, ranges[0..per]),
        }
        switch (making.read) {
            .table => through_table(grays, row, &making.table),
            .rgb => rgb_bytes(grays, row, making.flip),
            .each => any_samples(grays, making.info, row, &making.spans),
        }
    }
};

/// The bytes a row of a picture's samples takes, its pixels' components at their depth,
/// padded to a whole byte (8.9.3).
fn row_bytes_of(info: Info) u64 {
    const row_bits = @as(u64, info.width) * info.components() * info.bits();
    const row_bytes = div_ceil(u64, row_bits, 8);
    assert(row_bytes * 8 >= row_bits);
    return row_bytes;
}

/// A colour key mask's grays (8.9.6.4), a stencil's, by the ranges `/Mask` gives in `dict`
/// (`Sampled`): null for a key that isn't a pair of numbers a component, and as `samples`.
fn key_gray(
    painter: *Painter,
    doc: *Document,
    info: Info,
    dict: Dict,
    reading: *pdf_document.Reading,
    asked: Asked,
) error{OutOfMemory}!?Gray {
    assert(info.samples != .stencil);
    assert(asked.part == .color_key);
    const per = info.components();
    assert(per <= color.components_max);
    const given = try doc.deref(dict.get("Mask") orelse return null);
    if (given != .array or given.array.len != 2 * per) return null;
    var ranges: [color.components_max][2]f64 = undefined;
    for (ranges[0..per], 0..) |*range, k| {
        range[0] = (try doc.deref(given.array[2 * k])).number() orelse return null;
        range[1] = (try doc.deref(given.array[2 * k + 1])).number() orelse return null;
    }
    if (info.width == 0 or info.height == 0) return null;
    return samples(painter, info, reading, asked, .{ .keyed = ranges });
}

/// Each sample of a row as `key_gray` reads it: the most where each component's stored
/// sample is within its range of `ranges`, else 0.
fn keyed_samples(
    out: []u8,
    info: Info,
    row: []const u8,
    ranges: []const [2]f64,
) void {
    assert(out.len == info.width);
    assert(ranges.len == info.components());
    const per = info.components();
    const bits = info.bits();
    for (out, 0..) |*keyed, x| {
        var within = true;
        for (ranges, 0..) |range, k| {
            const stored: f64 = @floatFromInt(sample(row, (x * per + k) * bits, bits));
            if (!(stored >= range[0] and stored <= range[1])) within = false;
        }
        keyed.* = if (within) std.math.maxInt(u8) else 0;
    }
}

/// How a picture's samples are made grays: through a table of each byte's gray, as
/// bytes of RGB, or each pixel read and made a gray by its space.
const Reading = union(enum) { table: color.Space, rgb, each: color.Space };

/// How samples are read, `bytewise` when every one is a byte: a stencil's and those of
/// any other depth each, a pixel of one byte through a table.
fn reading_of(read: Samples, bytewise: bool) Reading {
    const space = switch (read) {
        .stencil => return .{ .each = .gray },
        .colour => |colour| colour.space,
    };
    if (!bytewise) return .{ .each = space };
    if (space == .rgb) return .rgb;
    const reading: Reading = if (space.components() == 1) .{ .table = space } else .{
        .each = space,
    };
    if (reading == .table) assert(space.components() == 1);
    return reading;
}

/// The gray of each byte sample of a space of one component, read through `flip`
/// (`RowGrays.flip`), as `any_samples` makes it.
fn byte_table(space: color.Space, flip: u8) [byte_values]u8 {
    assert(space.components() == 1);
    var table: [byte_values]u8 = undefined;
    if (space == .indexed) {
        for (&table, 0..) |*gray, stored| gray.* = space.indexed[@as(u8, @intCast(stored)) ^ flip];
        return table;
    }
    const span = space.range(0);
    const most: f64 = std.math.maxInt(u8);
    for (&table, 0..) |*gray, stored| {
        const value = @as(u8, @intCast(stored)) ^ flip;
        const share = @as(f64, @floatFromInt(value)) / most;
        gray.* = color.of_numbers(space, &.{span[0] + share * (span[1] - span[0])});
    }
    if (space == .gray) assert(table[flip] == 0);
    return table;
}

/// A row of byte samples of one component made `out`'s grays, each the gray `table`
/// gives it.
fn through_table(out: []u8, row: []const u8, table: *const [byte_values]u8) void {
    assert(out.len == row.len);
    assert(out.len > 0);
    for (out, row) |*gray, value| gray.* = table[value];
}

/// A row of RGB byte samples, three a pixel, each read through `flip` (`RowGrays.flip`), made
/// `out`'s grays, each its `luma`: `rgb_lanes` pixels at once, then the rest.
fn rgb_bytes(out: []u8, row: []const u8, flip: u8) void {
    assert(row.len % 3 == 0);
    assert(out.len == row.len / 3);
    const pixels: u32 = @intCast(out.len);
    const whole = pixels - pixels % rgb_lanes;
    var at: u32 = 0;
    while (at < whole) : (at += rgb_lanes) {
        const stored: @Vector(3 * rgb_lanes, u8) = row[at * 3 ..][0 .. 3 * rgb_lanes].*;
        const bytes = stored ^ @as(@Vector(3 * rgb_lanes, u8), @splat(flip));
        const red = @shuffle(u8, bytes, undefined, rgb_part(0));
        const green = @shuffle(u8, bytes, undefined, rgb_part(1));
        const blue = @shuffle(u8, bytes, undefined, rgb_part(2));
        out[at..][0..rgb_lanes].* = lumas(rgb_lanes, red, green, blue);
    }
    for (out[whole..], whole..) |*gray, index| {
        const rgb = row[index * 3 ..][0..3];
        gray.* = luma(rgb[0] ^ flip, rgb[1] ^ flip, rgb[2] ^ flip);
    }
}

/// The pixels `rgb_bytes` makes gray at once: as many bytes as the target's vector
/// registers hold.
const rgb_lanes = std.simd.suggestVectorLength(u8) orelse 1;

/// Where component `k` (red 0, green 1, blue 2) of each of `rgb_lanes` pixels is among
/// their bytes, red, green and blue in turn: the mask that parts them out.
fn rgb_part(comptime k: u32) @Vector(rgb_lanes, i32) {
    comptime assert(k < 3);
    var places: [rgb_lanes]i32 = undefined;
    for (&places, 0..) |*place, pixel| place.* = @intCast(pixel * 3 + k);
    return places;
}

/// Each component's range a sample's value is spread across: an index's its own bits'
/// (8.9.5.2), a stencil's 0 to 1, any other its space's.
fn spans_of(info: Info) [color.components_max][2]f64 {
    const per = info.components();
    assert(per <= color.components_max);
    const most: f64 = @floatFromInt((@as(u32, 1) << @intCast(info.bits())) - 1);
    var spans: [color.components_max][2]f64 = @splat(.{ 0, 1 });
    switch (info.samples) {
        .stencil => {},
        .colour => |colour| for (spans[0..per], 0..) |*span, k| {
            const space = colour.space;
            span.* = if (space == .indexed) .{ 0, most } else space.range(@intCast(k));
        },
    }
    assert(per >= 1);
    return spans;
}

/// A row of samples of any depth and colour space made `out`'s grays, a gray a pixel: each
/// component a share of the most it can be, or what's left of that, across its span.
fn any_samples(
    out: []u8,
    info: Info,
    row: []const u8,
    spans: *const [color.components_max][2]f64,
) void {
    assert(out.len == info.width);
    assert(row.len == row_bytes_of(info));
    const per = info.components();
    const bits = info.bits();
    const most_value = (@as(u32, 1) << @intCast(bits)) - 1;
    const most: f64 = @floatFromInt(most_value);
    var components: [color.components_max]f64 = undefined;
    for (out, 0..) |*gray, x| {
        for (0..per) |k| {
            const stored = sample(row, (x * per + k) * bits, bits);
            const value = if (info.inverted) most_value - stored else stored;
            const unit = @as(f64, @floatFromInt(value)) / most;
            components[k] = spans[k][0] + unit * (spans[k][1] - spans[k][0]);
        }
        gray.* = switch (info.samples) {
            .stencil => if (components[0] == 0) 0 else std.math.maxInt(u8),
            .colour => |colour| color.of_numbers(colour.space, components[0..per]),
        };
    }
}

/// The picture drawn through `ctm`, under its own mask when it has one, each pixel and each
/// sample it reads work the page's budget pays.
fn blit(
    painter: *Painter,
    ctm: Matrix,
    paint: *const Paint,
    info: Info,
    gray: Gray,
    alpha: ?*const Alpha,
) error{OutOfMemory}!void {
    assert(gray.width > 0);
    assert(gray.height > 0);
    assert(gray.pixels.len == @as(u64, gray.width) * gray.height);
    if (alpha != null) assert(info.samples != .stencil);
    const placed = placed_of(painter, ctm, paint.clip) orelse return;
    var laying: Laying = .of(painter.surface, paint.fill_alpha, paint);
    var read = footprint_samples(gray, placed.reach);
    if (alpha) |masking| read += footprint_samples(masking.gray, placed.reach);
    if (ctm.b == 0 and ctm.c == 0) {
        if (laying.laid_opaque() and alpha == null and info.samples != .stencil) {
            if (!blit_paid(painter, placed, stored_pixel_work, read)) return;
            return blit_stored(painter, gray, placed);
        }
        if (!blit_paid(painter, placed, laying.put_work(upright_pixel_work), read)) return;
        return blit_upright(painter, &laying, paint, info, gray, alpha, placed);
    }
    if (!blit_paid(painter, placed, laying.put_work(turned_pixel_work), read)) return;
    blit_each(&laying, paint, info, gray, alpha, placed);
}

/// Whether the page's budget pays for a picture's pixels, taken from it when it does:
/// each `putting` work to put, and `read` samples read.
fn blit_paid(
    painter: *Painter,
    placed: Placed,
    putting: u64,
    read: u64,
) bool {
    assert(putting >= stored_pixel_work);
    const held = placed.held;
    assert(held.x0 < held.x1);
    assert(held.y0 < held.y1);
    const area = @as(u64, held.x1 - held.x0) * (held.y1 - held.y0);
    return painter.budget.spend(area * (putting + read * footprint_sample_work));
}

/// What stands where a picture the page's memory can't hold goes: a picture of one gray, the
/// placeholder's, placed and blended as any is, in none of the page's memory.
fn placeholder(painter: *Painter, ctm: Matrix, paint: *const Paint) void {
    const placed = placed_of(painter, ctm, paint.clip) orelse return;
    const gray: Gray = .{ .pixels = &placeholder_pixels, .width = 1, .height = 1 };
    var laying: Laying = .of(painter.surface, paint.fill_alpha, paint);
    const read = placeholder_pixels.len;
    if (!blit_paid(painter, placed, laying.put_work(turned_pixel_work), read)) return;
    blit_each(&laying, paint, placeholder_info, gray, null, placed);
}

/// The placeholder as a picture: one sample of its gray.
const placeholder_pixels = [1]u8{placeholder_gray};
const placeholder_info: Info = gray_info(placeholder_pixels.len, 1);

/// Where a picture lands on the page.
const Placed = struct {
    /// From the page back into the picture's unit square.
    inverse: Matrix,
    /// The pixels inside its clip's rectangle its unit square's corners bound.
    held: raster.Box,
    /// How far a pixel's footprint reaches from its centre across and up the square.
    reach: [2]f32,
};

/// The square every picture fills, its last row at the bottom (8.9.4).
const unit_square: Box = .{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 };

/// Where a picture placed by `ctm` lands: null when it lands on none, or is squashed to
/// nothing.
fn placed_of(painter: *Painter, ctm: Matrix, clip: painter_mod.Clip) ?Placed {
    if (!(ctm.area() > squashed_area)) return null;
    const inverse = ctm.inverted().?;
    const bounds = ctm.bounds(unit_square);
    const width = painter.page.width;
    const height = painter.page.height;
    const low: [2]f32 = .{ bounds.x0, bounds.y0 };
    const covered = raster.covering_box(low, .{ bounds.x1, bounds.y1 }, width, height);
    const held = clip.box().intersection(covered);
    if (held.x0 >= held.x1 or held.y0 >= held.y1) return null;
    assert(held.x1 <= width);
    assert(held.y1 <= height);
    const reach: [2]f32 = .{
        (@abs(inverse.a) + @abs(inverse.c)) / 2,
        (@abs(inverse.b) + @abs(inverse.d)) / 2,
    };
    return .{ .inverse = inverse, .held = held, .reach = reach };
}

/// The picture blended onto the pixels it lands on, each the mean of the samples its
/// footprint covers through the inverse, by its mask's share there when it has one.
fn blit_each(
    laying: *Laying,
    paint: *const Paint,
    info: Info,
    gray: Gray,
    alpha: ?*const Alpha,
    placed: Placed,
) void {
    const held = placed.held;
    assert(held.x0 < held.x1);
    assert(held.y0 < held.y1);
    for (held.y0..held.y1) |y| {
        for (held.x0..held.x1) |x| {
            const across = placed.inverse.apply(centre(@intCast(x)), centre(@intCast(y)));
            const columns = columns_at(gray, across[0], placed.reach[0]) orelse continue;
            const rows = rows_at(gray, across[1], placed.reach[1]) orelse continue;
            const value = box_mean.of(gray.pixels, gray.width, columns, rows);
            const covering: Covering = if (alpha) |masking|
                masking.applied(value, across, placed.reach)
            else
                .{ .value = value, .share = 1 };
            put_sample(laying, paint, info, .{ @intCast(x), @intCast(y) }, covering);
        }
    }
}

/// An upright picture, opaque, unmasked and no stencil, inside the clip's rectangle: each
/// pixel stored as it is, as `blit_upright` lays it with nothing to blend.
fn blit_stored(painter: *Painter, gray: Gray, placed: Placed) error{OutOfMemory}!void {
    const held = placed.held;
    assert(held.x0 < held.x1);
    assert(held.y1 <= painter.page.height);
    const work = painter.work;
    var picture: Upright = try .init(work, gray, placed);
    defer picture.deinit(work);
    const inside = picture.inside;
    if (inside.first == inside.end) return;
    const means = picture.means[inside.first..inside.end];
    const any_x = centre(held.x0);
    for (held.y0..held.y1) |y| {
        const up = placed.inverse.apply(any_x, centre(@intCast(y)))[1];
        picture.reduce(rows_at(gray, up, placed.reach[1]) orelse continue);
        painter.surface.set_grays(held.x0 + inside.first, @intCast(y), means);
    }
}

/// The picture upright (neither turned nor slanted), laid as `blit_each` lays it, a row of
/// pixels' box means at a time (`Upright`).
fn blit_upright(
    painter: *Painter,
    laying: *Laying,
    paint: *const Paint,
    info: Info,
    gray: Gray,
    alpha: ?*const Alpha,
    placed: Placed,
) error{OutOfMemory}!void {
    const held = placed.held;
    assert(held.x0 < held.x1);
    assert(held.y1 <= painter.page.height);
    const work = painter.work;
    var picture: Upright = try .init(work, gray, placed);
    defer picture.deinit(work);
    var mask: ?Upright = if (alpha) |masking| try .init(work, masking.gray, placed) else null;
    defer if (mask) |*masking| masking.deinit(work);
    const any_x = centre(held.x0);
    for (held.y0..held.y1) |y| {
        const up = placed.inverse.apply(any_x, centre(@intCast(y)))[1];
        picture.reduce(rows_at(gray, up, placed.reach[1]) orelse continue);
        if (mask) |*masking| {
            masking.reduce(rows_at(masking.gray, up, placed.reach[1]) orelse continue);
        }
        for (picture.columns, picture.means, held.x0.., 0..) |across, value, x, index| {
            if (across == null) continue;
            const covering: Covering = if (alpha) |masking| covering: {
                const reduced = &mask.?;
                if (reduced.columns[index] == null) continue;
                break :covering masking.covered(value, reduced.means[index]);
            } else .{ .value = value, .share = 1 };
            put_sample(laying, paint, info, .{ @intCast(x), @intCast(y) }, covering);
        }
    }
}

/// An upright picture's samples brought to its pixels a pixel row at a time, each the mean
/// `box_mean.of` gives: the rows its footprint covers added down, then its columns across.
const Upright = struct {
    gray: Gray,
    /// Each pixel column's footprint across, null outside the picture, and its total.
    columns: []?Side,
    totals: []u64,
    /// The footprints across as narrow ones, their shares worked out once a picture, when
    /// every one covers `narrow_samples` at most: null for any other.
    narrows: ?[]box_mean.Narrow,
    /// Each pixel column's mean over the rows reduced last; nothing outside it.
    means: []u8,
    /// Each picture column's grays down the footprint reduced last, each times its share:
    /// 0 outside `from` to before `to`, the columns the pixels' footprints cover.
    down: []u32,
    from: u32,
    to: u32,
    /// The footprint down reduced last, none before any.
    last: ?Side = null,
    /// The pixel columns inside the picture, by index: one run, as an upright picture's
    /// columns fall in order, those outside it at either end.
    inside: struct { first: u32, end: u32 },

    /// `gray` to be brought to the pixel columns of `placed`, in `work`.
    fn init(work: std.mem.Allocator, gray: Gray, placed: Placed) error{OutOfMemory}!Upright {
        const held = placed.held;
        assert(held.x0 < held.x1);
        const columns = try work.alloc(?Side, held.x1 - held.x0);
        const any_y = centre(held.y0);
        const totals = try work.alloc(u64, columns.len);
        var from: u32 = gray.width;
        var to: u32 = 0;
        var first: u32 = @intCast(columns.len);
        var end: u32 = 0;
        for (columns, totals, held.x0.., 0..) |*column, *total, x, index| {
            const across = placed.inverse.apply(centre(@intCast(x)), any_y)[0];
            column.* = columns_at(gray, across, placed.reach[0]);
            total.* = 0;
            if (column.*) |covered| {
                from = @min(from, covered.first);
                to = @max(to, covered.end);
                total.* = covered.total();
                first = @min(first, @as(u32, @intCast(index)));
                end = @intCast(index + 1);
            }
        }
        for (columns[@min(first, end)..end]) |column| assert(column != null);
        const upright: Upright = .{
            .gray = gray,
            .columns = columns,
            .totals = totals,
            .narrows = try narrows_of(work, columns, gray.width),
            .means = try work.alloc(u8, columns.len),
            .down = try work.alloc(u32, gray.width),
            .from = @min(from, to),
            .to = to,
            .inside = .{ .first = @min(first, end), .end = end },
        };
        assert(upright.means.len == upright.columns.len);
        @memset(upright.down, 0);
        return upright;
    }

    fn deinit(upright: *Upright, work: std.mem.Allocator) void {
        assert(upright.means.len == upright.columns.len);
        work.free(upright.down);
        work.free(upright.means);
        if (upright.narrows) |narrows| work.free(narrows);
        work.free(upright.totals);
        work.free(upright.columns);
    }

    /// Each pixel column's mean under the footprint down `rows`.
    fn reduce(upright: *Upright, rows: Side) void {
        assert(rows.end <= upright.gray.height);
        assert(upright.from <= upright.to);
        const single = rows.end - rows.first == 1;
        if (upright.last) |last| {
            const same_row = single and last.end - last.first == 1 and last.first == rows.first;
            if (same_row or std.meta.eql(last, rows)) return;
        }
        upright.last = rows;
        const gray = upright.gray;
        if (single) {
            const line = gray.pixels[rows.first * gray.width ..][0..gray.width];
            if (upright.narrows) |narrows| {
                return box_mean.narrow_means(u8, upright.means, narrows, line, gray.width, 1);
            }
            for (upright.means, upright.columns) |*value, across| {
                const column = across orelse continue;
                value.* = box_mean.across(line, column);
            }
            return;
        }
        const total_down = rows.total();
        if (total_down > down_most) {
            for (upright.means, upright.columns) |*value, across| {
                const column = across orelse continue;
                value.* = box_mean.of(gray.pixels, gray.width, column, rows);
            }
            return;
        }
        const down = upright.down[upright.from..upright.to];
        @memset(down, 0);
        for (rows.first..rows.end) |row| {
            const line = gray.pixels[row * gray.width ..][upright.from..upright.to];
            box_mean.add_down(u32, down, line, rows.share(@intCast(row)));
        }
        if (upright.narrows) |narrows| {
            if (total_down <= box_mean.narrow_down_most) {
                const down_total: u32 = @intCast(total_down);
                const sums = upright.down;
                const means = upright.means;
                return box_mean.narrow_means(u32, means, narrows, sums, gray.width, down_total);
            }
        }
        for (upright.means, upright.columns, upright.totals) |*value, across, total| {
            const column = across orelse continue;
            const sum = box_mean.weighted(u32, upright.down, column);
            value.* = box_mean.mean(sum, total *% total_down);
        }
    }

    /// `columns`, of a picture `width` across, as narrow footprints, in `work`: null when one
    /// inside the picture covers more samples, or the picture is narrower than they reach.
    fn narrows_of(
        work: std.mem.Allocator,
        columns: []const ?Side,
        width: u32,
    ) error{OutOfMemory}!?[]box_mean.Narrow {
        assert(columns.len > 0);
        if (width < narrow_samples) return null;
        for (columns) |across| {
            const column = across orelse continue;
            if (box_mean.Narrow.of(column, width) == null) return null;
        }
        const narrows = try work.alloc(box_mean.Narrow, columns.len);
        for (narrows, columns) |*narrow, across| {
            narrow.* = if (across) |column| box_mean.Narrow.of(column, width).? else .outside;
        }
        assert(narrows.len == columns.len);
        return narrows;
    }

    /// The samples a narrow footprint reaches, in a row.
    const narrow_samples = @typeInfo(@FieldType(box_mean.Narrow, "shares")).array.len;

    /// The most a footprint's shares down may add up to for a column's sums of the
    /// lightest gray to stay in 32 bits: a few hundred thousand of a picture's rows.
    const down_most: u64 = std.math.maxInt(u32) / std.math.maxInt(u8);
};

/// The area in square pixels a picture's unit square is drawn past: squashed to less, it
/// shows nothing, and its transform's inverse is too large for an f32 to place a sample by.
const squashed_area = 1e-9;

/// Pixel `pixel`'s centre, where it's sampled.
fn centre(pixel: u32) f32 {
    return @as(f32, @floatFromInt(pixel)) + 0.5;
}

/// The picture's columns a pixel's footprint covers, its centre at `across` its unit
/// square and reaching `reach` of it either side, each by its share; null outside it.
fn columns_at(gray: Gray, across: f32, reach: f32) ?Side {
    assert(gray.width > 0);
    if (!(across >= 0 and across < 1)) return null;
    const width: f32 = @floatFromInt(gray.width);
    return footprint(gray.width, across * width, reach * width);
}

/// The picture's rows a pixel's footprint covers, its centre at `up` its unit square,
/// the picture's first row at the top; null outside it.
fn rows_at(gray: Gray, up: f32, reach: f32) ?Side {
    assert(gray.height > 0);
    if (!(up >= 0 and up < 1)) return null;
    const height: f32 = @floatFromInt(gray.height);
    return footprint(gray.height, (1 - up) * height, reach * height);
}

/// The samples of a side `count` long a pixel's footprint covers, each by its share: its centre
/// `position` along, reaching `half` samples either way. Null for no width at the far end.
fn footprint(count: u32, position: f32, half: f32) ?Side {
    assert(count > 0);
    assert(position >= 0);
    assert(position <= @as(f32, @floatFromInt(count)));
    return Side.within(position - half, position + half, count);
}

/// The most samples a pixel's footprint reaching `reach` of the unit square covers on
/// `gray`: what each pixel's mean may read.
fn footprint_samples(gray: Gray, reach: [2]f32) u64 {
    assert(gray.width > 0);
    assert(gray.height > 0);
    return side_samples(gray.width, reach[0]) * side_samples(gray.height, reach[1]);
}

/// The most samples of a side `count` long a footprint reaching `reach` of it covers:
/// as many as its length, and one more where its ends fall within two.
fn side_samples(count: u32, reach: f32) u64 {
    assert(count > 0);
    const most: f32 = @floatFromInt(count);
    const covered = @ceil(2 * reach * most) + 1;
    return @intFromFloat(std.math.clamp(covered, 1, most));
}

/// One sample laid by `laying` at `pixel`, the share of it its mask gives covering what's
/// below: a stencil's by `paint`'s fill, whose gray is worked out only inside the clip.
fn put_sample(
    laying: *Laying,
    paint: *const Paint,
    info: Info,
    pixel: [2]u32,
    covering: Covering,
) void {
    const x = pixel[0];
    const y = pixel[1];
    assert(covering.share >= 0);
    assert(covering.share <= 1);
    const value = covering.value;
    const stencil = info.samples == .stencil;
    const painted: f32 = if (stencil) stencil_share(value) else 1;
    const covered = covering.share * painted;
    if (!(covered > 0)) return;
    if (!(paint.clip.coverage(x, y) > 0)) return;
    const ink = if (stencil) paint.fill.at(x, y) orelse return else value;
    laying.put(x, y, covered, ink);
}

/// The share of a pixel a stencil's gray `value` paints: 0 paints it whole.
fn stencil_share(value: u8) f32 {
    const most: f32 = std.math.maxInt(u8);
    return (most - @as(f32, @floatFromInt(value))) / most;
}

/// A painter on `page` for a test that draws no shape: no raster.
fn test_painter(page: Page, work: std.mem.Allocator, budget: *Budget) !Painter {
    assert(page.width > 0);
    const rooms = try work.create(painter_mod.Rooms);
    rooms.* = try .init(work);
    const masks = try work.create(painter_mod.Masks);
    masks.* = .{};
    return .init(.{
        .page = page,
        .raster = undefined,
        .rooms = rooms,
        .masks = masks,
        .work = work,
        .decoders = .{ .parent = work, .limit = workspace.bytes_max },
        .budget = budget,
    });
}

test "a picture lands the same under a clip's mask of every pixel as under its rectangle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const size = 40;
    var pixels: [35]u8 = undefined;
    for (&pixels, 0..) |*pixel, index| pixel.* = @intCast(index * 7);
    const gray: Gray = .{ .pixels = &pixels, .width = 7, .height = 5 };
    const info = gray_info(7, 5);
    const every_pixel = try alloc.alloc(u8, size * size);
    @memset(every_pixel, 255);
    const mask: painter_mod.Mask = .{ .bytes = every_pixel, .x0 = 0, .y0 = 0, .width = size };
    const placements: std.enums.EnumArray(enum {
        uneven,
        flipped_across,
        flipped_down,
        past_the_edges,
        smaller_than_its_samples,
    }, Matrix) = .init(.{
        .uneven = .{ .a = 23.3, .d = 17.9, .e = 3.25, .f = 5.5 },
        .flipped_across = .{ .a = -23.3, .d = 17.9, .e = 31.5, .f = 2.75 },
        .flipped_down = .{ .a = 13.1, .d = -29.7, .e = 1.1, .f = 33.3 },
        .past_the_edges = .{ .a = 60, .d = 60, .e = -9.5, .f = -11.25 },
        .smaller_than_its_samples = .{ .a = 3.3, .d = 2.1, .e = 4.5, .f = 6.25 },
    });
    for (placements.values) |placement| {
        var drawn: [2][size * size]u8 = undefined;
        for (&drawn, [2]?painter_mod.Mask{ null, mask }) |*buffer, clip_mask| {
            @memset(buffer, 0x80);
            const page: Page = .{ .buf = buffer, .width = size, .height = size, .stride = size };
            var budget: Budget = .{ .left = page_work.page_work_max };
            var painter = try test_painter(page, alloc, &budget);
            const clip: painter_mod.Clip = .{
                .x0 = 2,
                .y0 = 1,
                .x1 = size - 3,
                .y1 = size - 2,
                .mask = clip_mask,
            };
            const paint: Paint = .{ .clip = clip };
            try blit(&painter, placement, &paint, info, gray, null);
        }
        try std.testing.expectEqualSlices(u8, &drawn[1], &drawn[0]);
        try std.testing.expect(std.mem.indexOfNone(u8, &drawn[0], &.{0x80}) != null);
    }
}

test "a stencil drawn smaller than its samples paints each pixel the share its stroke covers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const unpainted = 255;
    const painted = 0;
    const stroke_column = 1;
    var pixels: [64]u8 = @splat(unpainted);
    for (0..8) |row| pixels[row * 8 + stroke_column] = painted;
    const gray: Gray = .{ .pixels = &pixels, .width = 8, .height = 8 };
    const info: Info = .{ .width = 8, .height = 8, .samples = .stencil, .inverted = false };
    var buffer: [4]u8 = @splat(255);
    const page: Page = .{ .buf = &buffer, .width = 2, .height = 2, .stride = 2 };
    var budget: Budget = .{ .left = page_work.page_work_max };
    var painter = try test_painter(page, alloc, &budget);
    const clip: painter_mod.Clip = .{ .x0 = 0, .y0 = 0, .x1 = 2, .y1 = 2, .mask = null };
    const paint: Paint = .{ .clip = clip, .fill = .{ .gray = 0 } };
    try blit(&painter, .{ .a = 2, .d = 2 }, &paint, info, gray, null);
    const quarter_black: u8 = @intFromFloat(@round(255.0 * 3.0 / 4.0));
    const expected = [_]u8{ quarter_black, 255, quarter_black, 255 };
    try std.testing.expectEqualSlices(u8, &expected, &buffer);
}

test "a stencil filled with a shading takes none of its work outside the clip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var buffer: [2]u8 = @splat(255);
    const page: Page = .{ .buf = &buffer, .width = 2, .height = 1, .stride = 2 };
    var budget: Budget = .{ .left = page_work.page_work_max };
    var painter = try test_painter(page, alloc, &budget);
    const black: [shading.ramp_size]u8 = @splat(0);
    var ramp: shading.Ramp = .of_grays(&black);
    const axial = shading.padded_axial(.{ 0, 0 }, .{ 2, 0 }, &ramp).?;
    var shading_budget: Budget = .{ .left = 2 * axial.work };
    const shaded: shading.Shaded =
        .of(&axial, .{}, .of_pattern(&axial), &shading_budget, page);
    var left_pixel_alone = [2]u8{ 255, 0 };
    const mask: painter_mod.Mask = .{ .bytes = &left_pixel_alone, .x0 = 0, .y0 = 0, .width = 2 };
    const clip: painter_mod.Clip = .{ .x0 = 0, .y0 = 0, .x1 = 2, .y1 = 1, .mask = mask };
    const paint: Paint = .{ .clip = clip, .fill = .{ .shaded = shaded } };
    const info: Info = .{ .width = 1, .height = 1, .samples = .stencil, .inverted = false };
    const gray: Gray = .{ .pixels = &.{0}, .width = 1, .height = 1 };
    try blit(&painter, .{ .a = 2 }, &paint, info, gray, null);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255 }, &buffer);
    try std.testing.expectEqual(@as(u64, axial.work), shading_budget.left);
}

test "a colour key leaves out the samples whose every component is in range before /Decode" {
    const most = std.math.maxInt(u8);
    const pixels = [_][3]u8{
        .{ most, 0, 0 }, .{ 10, 20, 30 }, .{ most, most, most }, .{ most - 1, 0, 0 },
    };
    const bytes = std.mem.sliceAsBytes(&pixels);
    const info: Info = .{
        .width = pixels.len,
        .height = 1,
        .samples = .{ .colour = .{ .space = .rgb, .bits = 8, .named = true } },
        .inverted = true,
    };
    const full_red_whatever_the_rest = [_][2]f64{ .{ most, most }, .{ 0, most }, .{ 0, most } };
    var out: [pixels.len]u8 = undefined;
    keyed_samples(&out, info, bytes, &full_red_whatever_the_rest);
    const left_out = most;
    const painted = 0;
    const expected = [_]u8{ left_out, painted, left_out, painted };
    try std.testing.expectEqualSlices(u8, &expected, &out);
}

test "a colour key reads each sample at its depth" {
    const four_bits: Info = .{
        .width = 2,
        .height = 1,
        .samples = .{ .colour = .{ .space = .gray, .bits = 4, .named = true } },
        .inverted = false,
    };
    const three_then_twelve = [1]u8{0x3c};
    const three_to_five = [_][2]f64{.{ 3, 5 }};
    var out: [2]u8 = undefined;
    keyed_samples(&out, four_bits, &three_then_twelve, &three_to_five);
    const left_out = std.math.maxInt(u8);
    const painted = 0;
    try std.testing.expectEqualSlices(u8, &.{ left_out, painted }, &out);
}

test "a colour key drawn small leaves out of each square the share of its samples keyed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const key = 9;
    const bytes = [_]u8{ key, 1, key, key, 0, 0 } ++ [_]u8{ 2, 3, 4, key, 0, 0 };
    const info: Info = .{
        .width = 6,
        .height = 2,
        .samples = .{ .colour = .{ .space = .gray, .bits = 8, .named = true } },
        .inverted = false,
    };
    var page_pixels: [1]u8 = undefined;
    const page: Page = .{ .buf = &page_pixels, .width = 1, .height = 1, .stride = 1 };
    var budget: Budget = .{ .left = page_work.page_work_max };
    var painter = try test_painter(page, alloc, &budget);
    var reading: pdf_document.Reading = .of_decoded(test_decoded(&bytes));
    var ranges: [color.components_max][2]f64 = undefined;
    ranges[0] = .{ key, key };
    const asked: Asked = .{ .wanted = 3, .part = .color_key };
    const gray = (try samples(&painter, info, &reading, asked, .{ .keyed = ranges })).?;
    const square_side = 2;
    const square_samples = square_side * square_side;
    try std.testing.expectEqual(info.width / square_side, gray.width);
    const most = std.math.maxInt(u8);
    const one_keyed = box_mean.mean(most, square_samples);
    const three_keyed = box_mean.mean(3 * most, square_samples);
    const shares = [_]u8{ one_keyed, three_keyed, 0 };
    try std.testing.expectEqualSlices(u8, &shares, gray.pixels);
}

/// Samples given as they are, no filter undoing them.
fn test_decoded(bytes: []const u8) pdf_document.Decoded {
    return .{ .bytes = bytes, .undecoded = null, .codec_params = null, .packed_data = .none };
}

test "byte samples of gray, an index and RGB read through tables as the general path does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x70696374);
    var indexed: [byte_values]u8 = undefined;
    prng.random().bytes(&indexed);
    var page_pixels: [1]u8 = undefined;
    const page: Page = .{ .buf = &page_pixels, .width = 1, .height = 1, .stride = 1 };
    for ([_]color.Space{ .gray, .rgb, .{ .indexed = &indexed } }) |space| {
        const per = space.components();
        const width = byte_values;
        const height = 3;
        const bytes = try alloc.alloc(u8, width * height * per);
        prng.random().bytes(bytes);
        const every_value = bytes[0..byte_values];
        for (every_value, 0..) |*byte, value| byte.* = @intCast(value);
        const info: Info = .{
            .width = width,
            .height = height,
            .samples = .{ .colour = .{ .space = space, .bits = 8, .named = true } },
            .inverted = false,
        };
        var budget: Budget = .{ .left = page_work.page_work_max };
        var painter = try test_painter(page, alloc, &budget);
        var reading: pdf_document.Reading = .of_decoded(test_decoded(bytes));
        const asked: Asked = .{ .wanted = width * height, .part = .picture };
        const fast = (try samples(&painter, info, &reading, asked, .grays)).?;
        const general = try alloc.alloc(u8, width * height);
        const row_bytes = width * per;
        for (0..height) |y| {
            const line = general[y * width ..][0..width];
            any_samples(line, info, bytes[y * row_bytes ..][0..row_bytes], &spans_of(info));
        }
        try std.testing.expectEqualSlices(u8, general, fast.pixels);
    }
}

test "a picture of more samples than a page's grays is made its squares' means, never failing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const side = 6000;
    const row_bytes = side / 8;
    const bytes = try alloc.alloc(u8, row_bytes * side);
    const band_bytes = 8;
    const band = band_bytes * 8;
    for (bytes, 0..) |*byte, index| {
        const in_black_band = index % row_bytes % (2 * band_bytes) < band_bytes;
        byte.* = if (in_black_band) 0 else 0xff;
    }
    const info: Info = .{
        .width = side,
        .height = side,
        .samples = .{ .colour = .{ .space = .gray, .bits = 1, .named = true } },
        .inverted = false,
    };
    var page_pixels: [1]u8 = undefined;
    const page: Page = .{ .buf = &page_pixels, .width = 1, .height = 1, .stride = 1 };
    var budget: Budget = .{ .left = page_work.page_work_max };
    var painter = try test_painter(page, alloc, &budget);
    var reading: pdf_document.Reading = .of_decoded(test_decoded(bytes));
    const asked: Asked = .{ .wanted = side * side, .part = .picture };
    const gray = (try samples(&painter, info, &reading, asked, .grays)).?;
    try std.testing.expect(gray.pixels.len <= grays_max);
    try std.testing.expect(gray.width < side);
    const unpacking: Unpacking = .of(info, grays_max);
    try std.testing.expectEqual(unpacking.width, gray.width);
    for (0..gray.width) |column| {
        const first = column * unpacking.step;
        const end = @min(side, first + unpacking.step);
        var sum: u64 = 0;
        for (first..end) |x| sum += if (x % (2 * band) < band) 0 else 255;
        const want = box_mean.mean(sum, end - first);
        try std.testing.expectEqual(want, gray.pixels[column]);
    }
}

test "a picture drawn small is made the means of its squares, as few as it's drawn at" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var page_pixels: [1]u8 = undefined;
    const page: Page = .{ .buf = &page_pixels, .width = 1, .height = 1, .stride = 1 };
    var prng = std.Random.DefaultPrng.init(0x6d65616e);
    for ([_]u32{ 1, 8 }) |bits| {
        const width = 37;
        const height = 23;
        const info: Info = .{
            .width = width,
            .height = height,
            .samples = .{ .colour = .{ .space = .gray, .bits = bits, .named = true } },
            .inverted = false,
        };
        const row_bytes = row_bytes_of(info);
        const bytes = try alloc.alloc(u8, @intCast(row_bytes * height));
        prng.random().bytes(bytes);
        var budget: Budget = .{ .left = page_work.page_work_max };
        var painter = try test_painter(page, alloc, &budget);
        var reading: pdf_document.Reading = .of_decoded(test_decoded(bytes));
        const asked: Asked = .{ .wanted = 60, .part = .picture };
        const gray = (try samples(&painter, info, &reading, asked, .grays)).?;
        const unpacking: Unpacking = .for_wanted(info, asked.wanted);
        try std.testing.expect(unpacking.step > 1);
        try std.testing.expectEqual(unpacking.width, gray.width);
        for (0..unpacking.height) |square_y| {
            for (0..unpacking.width) |square_x| {
                var sum: u64 = 0;
                var count: u64 = 0;
                const step = unpacking.step;
                for (square_y * step..@min(height, (square_y + 1) * step)) |y| {
                    const row = bytes[@intCast(y * row_bytes)..][0..@intCast(row_bytes)];
                    for (square_x * step..@min(width, (square_x + 1) * step)) |x| {
                        const value = sample(row, x * bits, bits);
                        const white_when_set = value * 255;
                        sum += if (bits == 1) white_when_set else value;
                        count += 1;
                    }
                }
                const at = square_y * unpacking.width + square_x;
                try std.testing.expectEqual(box_mean.mean(sum, count), gray.pixels[at]);
            }
        }
    }
}

/// A picture of a bit a sample of DeviceGray, black a 0, and its rows as a PBM keeps them,
/// black a 1.
const TestBilevel = struct {
    pbm: []const u8,
    width: u32,
    height: u32,

    fn info(picture: TestBilevel) Info {
        return .{
            .width = picture.width,
            .height = picture.height,
            .samples = .{ .colour = .{ .space = .gray, .bits = 1, .named = true } },
            .inverted = false,
        };
    }

    /// Whether the sample at `x`, `y` is black: none is past the picture's own.
    fn black_at(picture: TestBilevel, x: u32, y: u32) bool {
        if (x >= picture.width or y >= picture.height) return false;
        const row_bytes = div_ceil(u32, picture.width, 8);
        const rows = picture.pbm[picture.pbm.len - row_bytes * picture.height ..];
        return rows[y * row_bytes + x / 8] >> @intCast(7 - x % 8) & 1 == 1;
    }

    /// Checks that `gray` is `drawn`'s samples in squares of `step` a side, each their mean.
    fn expect_means(picture: TestBilevel, drawn: Info, step: u32, gray: Gray) !void {
        try std.testing.expectEqual(div_ceil(u32, drawn.width, step), gray.width);
        try std.testing.expectEqual(div_ceil(u32, drawn.height, step), gray.height);
        const ink: Ink = .{ .white = 255, .black = 0 };
        for (gray.pixels, 0..) |pixel, at| {
            const square_x: u32 = @intCast(at % gray.width);
            const square_y: u32 = @intCast(at / gray.width);
            var black: u64 = 0;
            var count: u64 = 0;
            for (square_y * step..@min(drawn.height, (square_y + 1) * step)) |y| {
                for (square_x * step..@min(drawn.width, (square_x + 1) * step)) |x| {
                    black += @intFromBool(picture.black_at(@intCast(x), @intCast(y)));
                    count += 1;
                }
            }
            try std.testing.expectEqual(ink.mean(black, count), pixel);
        }
    }
};

/// Text coded as CCITT group 4, its dictionary's `/Columns` the picture's width.
const test_ccitt: TestBilevel = .{
    .pbm = @embedFile("../pdf/testdata/ccitt/text.pbm"),
    .width = 155,
    .height = 29,
};
const test_ccitt_unpacked: pdf_document.Decoded = .{
    .bytes = @embedFile("../pdf/testdata/ccitt/text.g4"),
    .undecoded = .ccitt,
    .codec_params = .{ .dict = .{ .entries = &.{
        .{ .key = "K", .value = .{ .integer = -1 } },
        .{ .key = "Columns", .value = .{ .integer = test_ccitt.width } },
    } } },
    .packed_data = .none,
};

/// What jbig2enc coded as a generic region.
const test_jbig2: TestBilevel = .{
    .pbm = @embedFile("../pdf/testdata/jbig2/blocks.pbm"),
    .width = 300,
    .height = 160,
};
const test_jbig2_unpacked: pdf_document.Decoded = .{
    .bytes = @embedFile("../pdf/testdata/jbig2/blocks.generic"),
    .undecoded = .jbig2,
    .codec_params = null,
    .packed_data = .none,
};

test "a CCITT picture's grays are the means of its squares, a sample a gray when it may" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const info = test_ccitt.info();
    const samples_count = info.width * info.height;
    var page_pixels: [1]u8 = undefined;
    const page: Page = .{ .buf = &page_pixels, .width = 1, .height = 1, .stride = 1 };
    for ([_]u64{ samples_count, 1000, 400 }, [_]u32{ 1, 2, 3 }) |wanted, coarsest_step| {
        var budget: Budget = .{ .left = page_work.page_work_max };
        var painter = try test_painter(page, alloc, &budget);
        const asked: Asked = .{ .wanted = wanted, .part = .picture };
        const gray = (try ccitt_gray(&painter, info, test_ccitt_unpacked, asked)).?;
        try test_ccitt.expect_means(info, coarsest_step, gray);
    }
}

test "a CCITT picture's rows and columns past its data's are white" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var page_pixels: [1]u8 = undefined;
    const page: Page = .{ .buf = &page_pixels, .width = 1, .height = 1, .stride = 1 };
    var budget: Budget = .{ .left = page_work.page_work_max };
    var painter = try test_painter(page, arena.allocator(), &budget);
    var larger = test_ccitt.info();
    larger.width += 40;
    larger.height += 10;
    const asked: Asked = .{ .wanted = larger.width * larger.height, .part = .picture };
    const gray = (try ccitt_gray(&painter, larger, test_ccitt_unpacked, asked)).?;
    try test_ccitt.expect_means(larger, 1, gray);
}

test "a JBIG2 picture's grays are the means of its page's squares, black a JBIG2 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const info = test_jbig2.info();
    const samples_count = info.width * info.height;
    var page_pixels: [1]u8 = undefined;
    const page: Page = .{ .buf = &page_pixels, .width = 1, .height = 1, .stride = 1 };
    var doc_of_no_globals: Document = undefined;
    const doc = &doc_of_no_globals;
    const unpacked = test_jbig2_unpacked;
    for ([_]u64{ samples_count, 12_000, 5_000 }, [_]u32{ 1, 2, 3 }) |wanted, coarsest_step| {
        var budget: Budget = .{ .left = page_work.page_work_max };
        var painter = try test_painter(page, alloc, &budget);
        const asked: Asked = .{ .wanted = wanted, .part = .picture };
        var none: Kept = .none;
        const keeping: Keeping = .{ .kept = &none, .data = unpacked.bytes.ptr };
        const gray = (try jbig2_gray(&painter, doc, info, unpacked, asked, keeping)).?;
        try test_jbig2.expect_means(info, coarsest_step, gray);
    }
}

test "a JBIG2 picture is charged alike decoded or kept, and past the budget is passed over" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const info = test_jbig2.info();
    var page_pixels: [1]u8 = undefined;
    const page: Page = .{ .buf = &page_pixels, .width = 1, .height = 1, .stride = 1 };
    var doc_of_no_globals: Document = undefined;
    const doc = &doc_of_no_globals;
    const unpacked = test_jbig2_unpacked;
    const asked: Asked = .{ .wanted = info.width * info.height, .part = .picture };
    var room: [64 << 10]u8 = undefined;
    var kept: Kept = .{ .room = &room };
    const keeping: Keeping = .{ .kept = &kept, .data = unpacked.bytes.ptr };
    var left: [2]u64 = undefined;
    for (&left, 0..) |*budget_left, kept_before| {
        try std.testing.expectEqual(kept_before == 1, kept.get(keeping.data) != null);
        var budget: Budget = .{ .left = page_work.page_work_max };
        var painter = try test_painter(page, alloc, &budget);
        const gray = (try jbig2_gray(&painter, doc, info, unpacked, asked, keeping)).?;
        try test_jbig2.expect_means(info, 1, gray);
        budget_left.* = budget.left;
    }
    try std.testing.expect(left[0] < page_work.page_work_max);
    try std.testing.expectEqual(left[0], left[1]);
    var spent: Budget = .{ .left = 1000 };
    var painter = try test_painter(page, alloc, &spent);
    var none: Kept = .none;
    for ([_]*Kept{ &none, &kept }) |kept_or_none| {
        spent.left = 1000;
        const from: Keeping = .{ .kept = kept_or_none, .data = keeping.data };
        try std.testing.expect(try jbig2_gray(&painter, doc, info, unpacked, asked, from) == null);
    }
}

test "a page whose picture's decoder asked for more than it was lent has no time left" {
    var budget: Budget = .{ .left = 100 };
    spend_lent(&budget, .{ .done = 40, .overspent = false });
    try std.testing.expectEqual(@as(u64, 60), budget.left);
    spend_lent(&budget, .{ .done = 40, .overspent = true });
    try std.testing.expect(!budget.spend(1));
    budget.give_back(1);
    try std.testing.expectEqual(@as(u64, 0), budget.left);
}

test "a bilevel row's changing elements, found a byte or a change at a time" {
    var prng = std.Random.DefaultPrng.init(0x6a62);
    const random = prng.random();
    var row: [9]u8 = undefined;
    var found: [72]u32 = undefined;
    var expected: [72]u32 = undefined;
    for (0..500) |_| {
        const width = random.intRangeAtMost(u32, 1, 72);
        var colour: u8 = 0;
        for (&row) |*byte| {
            if (random.boolean()) colour = ~colour;
            byte.* = if (random.uintLessThan(u8, 4) == 0) random.int(u8) else colour;
        }
        const past_the_width_0 = row.len * 8;
        for (width..past_the_width_0) |x| row[x / 8] &= ~(@as(u8, 0x80) >> @intCast(x % 8));
        var count: u32 = 0;
        var black = false;
        for (0..width) |x| {
            const pixel = row[x / 8] >> @intCast(7 - x % 8) & 1 == 1;
            if (pixel == black) continue;
            expected[count] = @intCast(x);
            count += 1;
            black = pixel;
        }
        const found_count = changes_of(&row, width, &found);
        try std.testing.expectEqualSlices(u32, expected[0..count], found[0..found_count]);
    }
}

test "a bilevel picture's ink is its samples' through /Decode, black as /BlackIs1 says" {
    const gray = gray_info(1, 1);
    try std.testing.expectEqual(Ink{ .white = 255, .black = 0 }, ink_of(gray, false).?);
    try std.testing.expectEqual(Ink{ .white = 0, .black = 255 }, ink_of(gray, true).?);
    var turned = gray;
    turned.inverted = true;
    try std.testing.expectEqual(Ink{ .white = 0, .black = 255 }, ink_of(turned, false).?);
    const stencil: Info = .{ .width = 1, .height = 1, .samples = .stencil, .inverted = false };
    try std.testing.expectEqual(Ink{ .white = 255, .black = 0 }, ink_of(stencil, false).?);
    var rgb = gray;
    rgb.samples.colour.space = .rgb;
    try std.testing.expect(ink_of(rgb, false) == null);
}

test "a decoder's stencil is painted where black, the decoder reading it through /Decode" {
    var stencil = [_]u8{ 0, 100, 200 };
    stencil_of_gray(&stencil);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255 }, &stencil);
}

test "/Decode turns each component round for every space, an index counted from the last" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var table: [byte_values]u8 = undefined;
    for (&table, 0..) |*gray, index| gray.* = @intCast(index);
    const spaces = [_]color.Space{ .gray, .rgb, .cmyk, .{ .indexed = &table } };
    for (spaces) |space| {
        const per = space.components();
        const least = try alloc.alloc(u8, per);
        @memset(least, 0);
        const most = try alloc.alloc(u8, per);
        @memset(most, std.math.maxInt(u8));
        const info: Info = .{
            .width = 1,
            .height = 1,
            .samples = .{ .colour = .{ .space = space, .bits = 8, .named = true } },
            .inverted = true,
        };
        var turned: [1]u8 = undefined;
        any_samples(&turned, info, least, &spans_of(info));
        var plain_info = info;
        plain_info.inverted = false;
        var plain: [1]u8 = undefined;
        any_samples(&plain, plain_info, most, &spans_of(plain_info));
        try std.testing.expectEqual(plain[0], turned[0]);
    }
}

test "a picture's squares are found by halving the steps, the same as a step at a time" {
    const linear = struct {
        fn of(info: Info, most: u64) Unpacking {
            for (1..@max(info.width, info.height) + 1) |step| {
                const unpacking: Unpacking = .at(info, @intCast(step));
                if (unpacking.count() <= most) return unpacking;
            } else unreachable;
        }

        fn for_wanted(info: Info, wanted: u64) Unpacking {
            var unpacking = of(info, grays_max);
            for (0..@max(info.width, info.height)) |_| {
                const coarser: Unpacking = .at(info, unpacking.step + 1);
                if (coarser.count() < wanted) break;
                unpacking = coarser;
            }
            return unpacking;
        }
    };
    var prng = std.Random.DefaultPrng.init(0x68616c76);
    const random = prng.random();
    const small_side = 40;
    const side_past_the_grays_of_a_page = 20_000;
    comptime assert(side_past_the_grays_of_a_page * side_past_the_grays_of_a_page > grays_max);
    for (0..4000) |turn| {
        const side_most: u32 = if (turn < 2000) small_side else side_past_the_grays_of_a_page;
        const info: Info = .{
            .width = random.intRangeAtMost(u32, 1, side_most),
            .height = random.intRangeAtMost(u32, 1, side_most),
            .samples = .stencil,
            .inverted = false,
        };
        const samples_count = @as(u64, info.width) * info.height;
        const most = random.intRangeAtMost(u64, 1, samples_count + 2);
        try std.testing.expectEqual(linear.of(info, most), Unpacking.of(info, most));
        const wanted = random.intRangeAtMost(u64, 1, samples_count + 2);
        const want = linear.for_wanted(info, wanted);
        const found: Unpacking = .for_wanted(info, wanted);
        try std.testing.expectEqual(want.width, found.width);
        try std.testing.expectEqual(want.height, found.height);
        const longer_side = @max(info.width, info.height);
        try std.testing.expectEqual(@min(want.step, longer_side), found.step);
    }
}

test "a tall, thin picture drawn small takes squares no longer than a run's sum holds" {
    const info: Info = .{
        .width = 1,
        .height = side_max,
        .samples = .{ .colour = .{ .space = .gray, .bits = 8, .named = true } },
        .inverted = false,
    };
    const unpacking: Unpacking = .for_wanted(info, 1);
    try std.testing.expectEqual(step_max, unpacking.step);
    try std.testing.expectEqual(div_ceil(u32, side_max, step_max), unpacking.height);
    const lightest = try std.testing.allocator.alloc(u8, step_max);
    defer std.testing.allocator.free(lightest);
    @memset(lightest, std.math.maxInt(u8));
    var sums: [1]u64 = .{0};
    add_squares(&sums, lightest, step_max);
    try std.testing.expectEqual(@as(u64, step_max) * std.math.maxInt(u8), sums[0]);
}

test "a row's grays are added up square by square to what the sums held" {
    var prng = std.Random.DefaultPrng.init(0x73717561);
    const random = prng.random();
    var grays: [97]u8 = undefined;
    random.bytes(&grays);
    for (1..grays.len + 2) |step_count| {
        const step: u32 = @intCast(step_count);
        const held_before = 7;
        var sums: [grays.len]u64 = @splat(held_before);
        var want: [grays.len]u64 = @splat(held_before);
        const squares: u32 = @intCast(div_ceil(u64, grays.len, step));
        for (grays, 0..) |gray, x| want[x / step] += gray;
        add_squares(sums[0..squares], &grays, step);
        try std.testing.expectEqualSlices(u64, want[0..squares], sums[0..squares]);
    }
}

test "a row of RGB bytes made gray at once is each pixel's luma" {
    var prng = std.Random.DefaultPrng.init(0x726762);
    const random = prng.random();
    var row: [3 * 101]u8 = undefined;
    random.bytes(&row);
    comptime assert(row.len / 3 > 2 * rgb_lanes);
    for (0..row.len / 3 + 1) |pixels| {
        var out: [row.len / 3]u8 = undefined;
        rgb_bytes(out[0..pixels], row[0 .. 3 * pixels], 0);
        for (out[0..pixels], 0..) |gray, x| {
            try std.testing.expectEqual(luma(row[3 * x], row[3 * x + 1], row[3 * x + 2]), gray);
        }
    }
    const white = [3]u8{ 255, 255, 255 };
    var one: [1]u8 = undefined;
    rgb_bytes(&one, &white, 0);
    try std.testing.expectEqual(@as(u8, 255), one[0]);
}

test "a picture's bytes read through a table or as RGB are its samples read each" {
    var prng = std.Random.DefaultPrng.init(0x666c6970);
    const random = prng.random();
    const width = 37;
    var row: [3 * width]u8 = undefined;
    random.bytes(&row);
    for ([_]bool{ false, true }) |inverted| {
        for ([_]color.Space{ .rgb, .gray }) |space| {
            const info: Info = .{
                .width = width,
                .height = 1,
                .samples = .{ .colour = .{ .space = space, .bits = 8, .named = true } },
                .inverted = inverted,
            };
            const bytes = row[0..@intCast(row_bytes_of(info))];
            const making: RowGrays = .of(info, reading_of(info.samples, true), .grays);
            var fast: [width]u8 = undefined;
            making.made(&fast, bytes);
            var each: [width]u8 = undefined;
            any_samples(&each, info, bytes, &making.spans);
            try std.testing.expectEqualSlices(u8, &each, &fast);
        }
    }
}
